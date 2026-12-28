//! 웹 OSR sidecar 관리(W3b, docs/plans/web-osr-backend.md) — 앱 하나에 `maru-web-host` 하나. 창들이 나눠 쓴다.
//!
//! **Zig 가 직접 띄운다**(사용자 결정 2026-09-24 — `lsp_process.zig` 선례): fork·execve 로 띄우고, 비차단 파이프를 창
//! tick 에서 비운다. Mermaid helper 는 Swift 가 띄우는데 그 이유(Security.framework 서명 검증)는 배포(W7) 때 필요하다.
//!
//! **켜는 법**: 설정 `browser.engine = auto`(기본)·`chromium`(W4d — `maru-chromium` 설치가 있어야 한다, 앱을 다시 시작해야 적용)
//! 또는 개발용 `MARU_WEB_OSR_DIR=<설치 디렉터리>`(`zig build web-sidecar` 의 `zig-out/web-sidecar` — 환경변수가 먼저).
//!
//! 수명: 첫 OSR 탭이 보이면 띄우고, 마지막 브라우저가 파괴되면 내린다. 죽으면 다시 띄워 살아 있던 탭을 다시 만든다 —
//! 60 초 안에 세 번 죽으면 멈추고 안내한다(Mermaid 와 같은 예산). 같은 프로필을 다른 maru 가 쓰면(`profile_in_use`)
//! 다시 띄우지 않는다. **메인 스레드 전용**(창 tick 과 ABI 가 모두 메인). 띄우기 전 설치·서명 확인만 작업 스레드다(`web_osr_prepare.zig`).

const array_repeat = @import("array_repeat");

const std = @import("std");
const builtin = @import("builtin");
const maru = @import("maru");
const lsp_process = @import("lsp_process.zig");
const install = @import("web_osr_install.zig");
const web_osr_prepare = @import("web_osr_prepare.zig");
const ring_receiver = @import("web_sidecar/ring_receiver.zig");
const iosurface = @import("web_sidecar/iosurface.zig");

const ws = maru.session.web_sidecar;
const web_downloads = @import("web_downloads.zig");
const web_upload_stage = @import("web_upload_stage.zig"); // W9c③: 업로드 사본 — 이 실행이 처음 프로필을 잡을 때 지난 실행의 것을 지운다
pub const Kick = @import("web_cdp_kick.zig").Kick;
/// W10b: 세션(app_session/web.zig)이 다운로드 「매번 묻기」를 다룬다.
pub const downloads = web_downloads;
const plan = maru.session.web_osr_plan;
const mailbox = ws.mailbox;
const osr_input = maru.session.web_osr_input;
const dialog_cause = maru.session.web_osr_dialog_cause;
const download_rule = maru.session.web_osr_download; // 2026-11-17: 다운로드를 「몬」 시각의 규칙(사람·에이전트 같은 규칙)
const console_ring = maru.session.web_osr_console;
const net_ring = maru.session.web_osr_network;
const block_mod = maru.session.web_osr_block; // W9d③: 요청 막기 규칙·엄격 모드
const mock_mod = maru.session.web_osr_mock; // W9d④: 가짜 응답 규칙·본문·엄격 모드
const emu_mod = maru.session.web_osr_emulate; // W9e①: 기기 흉내(탭에 하나 — 주인 pane·사이트·세대)
const mock_pump_mod = maru.session.web_osr_mock_pump; // W9d④: 본문을 sidecar 로 보내는 창

/// 링 하나(W3c): 받은 IOSurface 셋·제어 페이지와, View 가 보는 세대·mailbox 워드.
pub const AppRing = struct {
    generation: u32,
    control: *mailbox.Control,
    width: u32,
    height: u32,
    ring: ring_receiver.Ring,

    fn release(self: AppRing) void {
        self.ring.release();
    }
};

const RingView = maru.session.web_osr_view.View(AppRing);

/// 그릴 front 하나(창 좌표는 호출자가 안다).
pub const Front = struct {
    surface: iosurface.Ref,
    width: u32,
    height: u32,
};
const Message = ws.message.Message;
const FailureCode = ws.message.FailureCode;

pub const State = enum { off, starting, running, failed };

/// 창이 사용자에게 보일 안내. 표시 문구는 창이 i18n 으로 만든다(여기는 코드만).
pub const Notice = enum { gpu_unavailable, profile_in_use, start_failed, crashed_repeatedly, version_mismatch, unverified };

pub const NavUpdate = struct {
    surface_id: u64,
    url: []const u8,
    can_go_back: bool,
    can_go_forward: bool,
    /// 오류 페이지면 그 net 오류 번호(음수), 아니면 0 — 주소와 한 번에 낸다(2026-11-20 「더하기」 — list 의 주소와 표시가 tick 하나 어긋나지 않게).
    net_error: i32 = 0,
    /// 그 오류 페이지가 막기 규칙 때문이면 그 규칙 번호(아니면 0).
    blocked_rule: u32 = 0,
};

const restart_window_ms: i64 = 60_000;
const restart_budget = 3;
const handshake_timeout_ms: i64 = 15_000;
const shutdown_wait_ms: i64 = 3_000;
/// 앱이 끝날 때 띄우기 전 준비가 멈추기를 기다리는 한도 — 보통 곧바로 멈춘다(`web_osr_prepare.Handle.abandon`).
const prepare_quit_wait_ms: u32 = 1_000;
/// 준비가 이보다 오래 걸렸으면 기록에 남긴다(보통 수십 ms).
const slow_prepare_ms: i64 = 2_000;

const Surface = struct {
    record: plan.Record,
    /// sidecar 가 이 브라우저를 만들었다고 답했다(그 전 명령은 CEF 가 모르는 id 라 보내지 않고 쥔다).
    created: bool = false,
    /// 마지막으로 이동시킨 주소 — sidecar 가 다시 뜨면 이 주소로 되살린다. 이동을 CEF 가 끝내면 `url` 이 된다.
    last_url: ?[]u8 = null,
    url: ?[]u8 = null,
    /// `url` 이 옛 것이다(W9d① 적대 리뷰 4 회차 C3) — 주 프레임에 새 문서가 섰는데(`page_started`) 그 주소가 아직 오지 않았다. CEF 는 새 문서마다
    /// `page_started` 뒤 `url_changed` 를 보내지만(판정 `R9d4-nav-order(obs)`) 32 KiB 를 넘는 주소는 `url_changed` 가 없다(sidecar 가 자른 주소를
    /// 보내지 않는다 — `R9d4-long-url-no-url-changed(obs)`). 네트워크 판정은 옛 주소의 호스트를 쓰지 않는다(`netKnownUrl` — 덮지 않는 쪽으로).
    url_stale: bool = false,
    /// `last_url` 로 보낸 이동이 오류 페이지(접속 거부·DNS·막기 규칙 — sidecar 의 `error_page`)로 끝났다. 새 이동을 보낼 때 내린다. 저장할 주소를
    /// 고를 때 쓴다(`requestFacts` — 주소를 한 번도 받지 못한 탭이 보이려던 주소를 잃지 않게). 문서 없이 끝난 이동(다운로드·204 — CEF 의
    /// `ERR_ABORTED`)은 `error_page` 가 오지 않아 세우지 않는다.
    request_failed: bool = false,
    /// 주소창에 보일 실패한 주소(사용자 결정 2026-11-18 「사람이 친 주소」 — Chrome 처럼 오류 페이지면 가려던 주소). sidecar 의
    /// `error_page.url`(wire 29 — 주 프레임이 정말 그 주소의 오류 페이지가 되었을 때만) 가운데 http(s)·`failed_url_cap` 안의 것만(`setFailedUrl`):
    /// 다른 스킴은 저장되면 다음 실행에 브라우저가 시작한 이동이 되고(`file:`·`chrome:` — 계획 공격 5), 상한을 넘으면 그 탭이 저장되지 않는다
    /// (공격 7) — 그때는 옛 주소를 그대로 보인다. 새 문서(`page_started`)·주소 확정(`url_changed`)·새 브라우저(`browser_created`)가 지운다. **보이는
    /// 주소일 뿐**이다 — 확정된 문서 주소(`url` — grant 호스트·쿠키 op·네트워크 판정)는 바꾸지 않는다(오류 페이지는 그 주소의 문서가 아니다).
    failed_url: ?[]u8 = null,
    /// 이 탭이 오류 페이지를 보이는가 — 그 net 오류 번호(sidecar 의 `error_page.error_code`, 늘 음수; 0 = 아님. 2026-11-20 「더하기」 — `browser.list`·
    /// `getUrl` 의 `error_page`). `failed_url` 과 따로 세운다: 실패 주소를 받지 않은 오류 페이지(빈 글 — 프레임 주소가 달랐다, http(s) 밖, 상한 넘음)도
    /// 오류 페이지다(그때 주소창은 앞 주소다 — 계획 공격 1). `failed_url` 과 같은 때 지운다(`endErrorPage`).
    error_page_code: i32 = 0,
    /// 그 오류 페이지를 막기 규칙이 세웠으면 그 번호(서비스 워커 길로 막히면 번호가 -2 라 번호만으로는 막힘을 가르지 못한다 — 계획 공격 3).
    error_page_rule: u32 = 0,
    can_go_back: bool = false,
    can_go_forward: bool = false,
    /// 사람의 ⌘←(거짓)·⌘→(참)를 페이지도 칸도 쓰지 않았다(`history_key`) — 창의 tick 이 가져가 뒤로·앞으로 보낸다.
    history_key: ?bool = null,
    /// 이 탭에 붙은 DevTools 화면의 번호(0 = 없음). 화면도 이 표에 제 기록을 둔다(`devtools_of` 가 이 탭) — 탭이 아니라 이 탭 본문의 한 겹이다.
    devtools: u64 = 0,
    /// 화면을 별도 창으로 분리했다 — 화면은 그 창(줄인 세션)의 유일한 웹 Term 이고, 이 탭에는 틀(`devtools_frame` — 휴대폰 화면의 크기 도구)이 깔린다.
    /// 틀은 화면이 처음 분리될 때 열려 다시 붙여도 남는다(다시 분리하면 화면이 그것을 또 쓴다).
    devtools_detached: bool = false,
    devtools_frame: u64 = 0,
    /// 화면이 앞으로 나오려 한다(요소를 골랐다·멈췄다) — 그 창이 한 번 꺼내 간다.
    devtools_raise: bool = false,
    devtools_of: u64 = 0,
    /// 화면이 정한 페이지 자리(본문 왼쪽 위에서 잰 DIP). 화면이 알리기 전에는 null — 페이지가 본문을 다 쓰고 밑에 깔 겹은 그리지 않는다.
    devtools_page: ?ws.message.Rect = null,
    /// 키가 페이지가 아니라 밑에 깔린 겹으로 간다(대상 탭의 기록에 둔다 — 마지막으로 누른 쪽, 열면 화면).
    devtools_focus: bool = false,
    /// 인쇄 창을 기다리는 PDF 의 번호(`print_ready`) — 창이 하나씩 가져간다. 페이지가 되풀이해 불러도 이만큼만 쌓고 나머지는 버린다.
    prints: [max_prints]u32 = undefined,
    prints_len: usize = 0,
    /// 사람이 청한 인쇄를 sidecar 가 PDF 로 만들지 못했다 — 창이 한 번 알린다.
    print_failed: bool = false,
    /// 렌더러가 죽은 뒤 아직 새 이동이 없다 — 키를 넣어도 돌아오지 않는다(실측), ⌘← 는 묻지 않고 뒤로 간다.
    renderer_dead: bool = false,
    /// 죽은 페이지를 스스로 다시 부르는 차례와 그것을 마지막으로 한 때(`recoverDeadPage`).
    dead_page: enum { none, pending, reloading } = .none,
    dead_reload_ms: ?i64 = null,
    /// Chromium 이 이 탭을 불러오는 중인가(`nav_state.loading` — 이동이 막 시작된 것도 참이다, W9b①b 의 wait --load).
    loading: bool = false,
    nav_dirty: bool = false,
    gpu_notice_pending: bool = false,
    /// 엔진이 멈췄다는 안내(`latched`)를 이 탭의 창이 아직 안 보였다 — 멈출 때 열려 있던 탭과 멈춘 뒤 새로 연 탭에 한 번씩
    /// 건다(W7a1 7 차 적대 검증 — 앱 전체 안내 하나는 Chromium 탭과 무관한 창에 한 번만 떴고, 새 탭은 빈 채 단서가 없었다).
    stopped_notice_pending: bool = false,
    /// 보일 링 고르기(W3c) — 새 링의 첫 프레임까지 옛 장, GPU 소비자 규칙.
    view: RingView = .{},
    /// 마지막으로 이 front 를 그린 창(AppSession 주소). 프레임 세대는 창마다 따로 세므로 다른 창의 세대와 비교하지 않는다.
    drawn_by: usize = 0,
    /// 페이지가 원하는 커서(W4b). sidecar 는 같은 커서를 다시 보내지 않으므로 maru 가 기억한다 — 포인터가 나갔다 다시
    /// 들어와도 이 값을 쓴다. 세대는 바뀔 때마다 올라, 창이 hover 중인 탭의 커서가 바뀐 것을 안다.
    cursor: ws.message.WebCursor = .arrow,
    cursor_generation: u32 = 0,
    /// 키 포커스를 줘야 하는가(W4c — 창이 정한 키 대상). sidecar 가 다시 떠 브라우저를 새로 만들면 이 값으로 되살린다.
    focused: bool = false,
    /// 포커스를 준 창(AppSession 주소) — 탭이 다른 창으로 옮긴 뒤 옛 창의 늦은 「포커스 놓기」가 새 창의 포커스를 덮지 않게.
    focus_owner: usize = 0,
    /// 페이지에 조합이 열려 있다고 보는가(W4c). maru 가 보낸 조합 메시지로 세고, 페이지가 조합을 끝내는 자리(이동·포커스
    /// 잃음·브라우저 재생성)에서 푼다. **조합이 없을 때의 조합 취소는 선택한 글을 지운다**(Chromium — 판정자
    /// `input-ime-cancel-idle`) — 그래서 취소는 이 값이 참일 때만 보낸다. CEF 는 조합이 끝날 때 알려 주지 않는다(실측).
    composing: bool = false,
    /// 마지막 IME 조합 사각형(view DIP — `ime_range`). 후보창 위치(`firstRect`)에 쓴다.
    ime_bounds: ?ws.message.Rect = null,
    /// 열린 팝업 위젯(`<select>` 목록 등)의 view DIP 사각형(W6a — D4). 닫혔으면 null. 그리기는 W6a②.
    popup_bounds: ?ws.message.Rect = null,
    /// 열린 팝업의 링 첫 세대 — 이보다 작은 세대의 팝업 링은 닫히기 직전 팝업의 것이다(W6a②). **그릴 때** 거른다 — 링(mach)이
    /// 보임 알림(파이프)보다 한 tick 먼저 올 수 있어, 받을 때 거르면 다시 알리지 않는 첫 링을 잃는다(W6a① 적대 검증 3 차).
    /// 링 크기가 사각형 × scale(±1)인지도 본다 — 열린 A 위로 B 가 열릴 때 A 의 늦은 그림이 B 의 첫 세대로 실려도 A 와 B 의
    /// 크기가 다르면 걸러진다(같은 크기는 못 거른다 — CEF 154 에서 관측되지 않았다. sidecar 의 `popup_open` 은 A 의 닫힘과 B 의
    /// 열림 사이에 온 그림만 막는다. W6a① 적대 검증 5~7 차 — 판정 `popup-frame` 이 쓰는 조건). 브라우저가 닫혀도(`browser_closed`)
    /// 닫힘 알림은 오지 않는다 — 그때도 지운다(`dropPopup`).
    popup_first_generation: u32 = 0,
    /// 페이지의 지금 툴팁 글(W6b — 비었으면 null)과 바뀔 때마다 오르는 세대. 창이 세대로 바뀐 것을 안다(꺼내 가지 않는다 — 창이
    /// 여럿이어도 한 창이 먹어 버리지 않게).
    tooltip_text: ?[]u8 = null,
    tooltip_generation: u32 = 0,
    /// sidecar 가 알린 우클릭 메뉴(W6c② — 하나). 그 탭이 보이는 창의 tick 이 가져가 macOS 메뉴로 띄운다.
    context_menu: ?ContextMenu = null,
    /// 페이지의 제안 목록(W6m② — `datalist_show`, 하나). 닫히면(`datalist_hide`·고름·Esc·브라우저·sidecar 가 사라짐) null.
    /// 바뀔 때마다 새 세대를 받는다(`nextDatalistGeneration` — 앱 전체에서 겹치지 않는다) — 창이 강조를 처음으로 되돌리고 띄운 목록을
    /// 다시 싣는다.
    datalist: ?Datalist = null,
    datalist_generation: u32 = 0,
    /// 마지막으로 이 탭에 보낸 사용자 입력(누름·키·조합·편집 명령 — 단조 ms). 제안 목록은 그 뒤 `datalist_user_window_ms` 안에서만
    /// 받는다 — 대리 스크립트도 사용자 사건에만 보이기를 보내지만, 페이지가 그 경로를 흉내 내도(알림용 `send` 가 남은 첫 문서·
    /// `execCommand` 의 `input`) 사용자가 손대지 않은 네이티브 창이 뜨지 않게(W6m② 적대 검증 4 차).
    last_user_input_ms: i64 = std.math.minInt(i64) / 2,
    /// 주 프레임에 새 문서가 마지막으로 커밋된 때(W10a — `page_started`) — 그 전의 누름은 새 문서가 시작한 다운로드의 「사용자
    /// 동작」이 아니다(누른 링크가 연 페이지가 3 초 안에 실행 파일을 받게 하면 보류를 비켜 갔다 — 적대 리뷰 1 회차). 주소 알림
    /// (`url_changed`)으로 세우면 32 KiB 를 넘는 주소는 알림이 없어 비켜 갔고(2 회차), pushState 도 이동으로 쳤다.
    last_nav_ms: i64 = std.math.minInt(i64) / 2,
    /// 다운로드만의 사용자 동작(W10a) — 주소창 이동·연 탭에서 물려받은 누름. 페이지 입력(`last_user_input_ms`)과 따로 둔다: 그쪽은
    /// 제안 목록 막음(W6m②)도 쓰는데, 주소창으로 연 페이지·팝업이 손대지 않은 채 목록을 띄울 수 있게 됐다(적대 리뷰 4 회차).
    download_gesture_ms: i64 = std.math.minInt(i64) / 2,
    /// 연 탭에서 물려받은 **에이전트의** 다운로드 동작 시각(2026-11-17 — 사용자 결정 「실행 파일 다운로드 보류 없애기」). 에이전트가 누른
    /// `target=_blank` 첨부는 팝업 브라우저의 다운로드인데, 그 팝업이 에이전트 탭 표에 붙는 것(창 tick)보다 다운로드가 먼저 올 수 있다 —
    /// 사람 쪽 `download_gesture_ms` 와 같은 자리에서 물려준다. 이 탭 자신의 에이전트 동작은 `agent_input_ms` 다.
    agent_download_ms: i64 = std.math.minInt(i64) / 2,
    /// W9c②: 에이전트가 이 탭에 마지막으로 한 「움직이는」 일(누름·키·이동·스크립트·닫기·대화상자 답 — 단조 ms, `noteAgentInput`). 대화상자가
    /// 오면 가족의 이 값과 사용자 값으로 누가 띄웠는지 정한다(`dialog_cause`). 스냅숏·기다림·주소 읽기는 세지 않는다(페이지를 움직이지 않는다).
    agent_input_ms: i64 = std.math.minInt(i64) / 2,
    /// W9c②: 사용자가 이 탭을 움직인 때 — 페이지 입력 모두(같은 자리 hover·앱이 만든 leave 등은 빼고)·주소창 이동·뒤로·앞으로·새로고침·
    /// 알림 누름·권한·대화상자 sheet 의 답·끌기·datalist 고르기(`noteUserAction`). 페이지
    /// 입력(`last_user_input_ms`)에 섞지 않는다: 그 값은 제안 목록(W6m②)·다운로드(W10a)의 「사용자가 손댔다」 이기도 해, 주소창 이동으로
    /// 세우면 손대지 않은 새 문서가 목록을 띄울 수 있게 된다(W6m② 적대 리뷰 4 회차가 그래서 둘을 갈랐다).
    user_action_ms: i64 = std.math.minInt(i64) / 2,
    /// 마지막으로 보낸 포인터 이동 자리 — 같은 자리 hover(수식 키·다시 그리기)는 사용자 입력으로 찍지 않는다(W9c② 적대 리뷰 2 회차).
    last_move_point: ?ws.message.Point = null,
    /// 밖에서 끌어 온 것이 이 탭 본문에 들어와 sidecar 에 enter 를 보냈고 아직 leave·drop 하지 않았다(W6d①). sidecar 가 다시 뜨거나
    /// 브라우저가 닫히면 푼다 — 새 sidecar 는 그 끌기를 모른다.
    drag_entered: bool = false,
    /// 이 끌기에서 페이지가 받아들이는 동작(`drag_operation` — 0 이면 놓아도 받지 않는다). enter 에서 0 으로 시작한다.
    drag_operation: u32 = 0,
    /// 페이지가 시작한 끌기(W6d② — `drag_out`). 조각을 모으다가 `drag_out` 이 오면 창이 가져가 macOS 끌기 세션으로 돌린다.
    drag_out: ?DragOut = null,
    /// 팝업 링의 보일 장 고르기(W6a②) — 본문과 같은 규칙(GPU 소비자 규칙·기대 크기 = 사각형 × scale). 닫혀도 곧바로
    /// 비우지 않는다: A 닫힘 알림을 처리하기 전에 B 의 링이 먼저 와 있을 수 있어, 닫힐 때 다 놓으면 다시 알리지 않는 B 의
    /// 링을 잃는다(1 차). 닫힐 때 보이던 링만 GPU 가 끝난 뒤 놓는다(`popup_release_generation` — 4 차).
    popup_view: RingView = .{},
    /// 닫힐 때 보이던 팝업 링의 세대(0 = 없음) — 그 링이 아직 보이는 링이고 기다리는 링이 없으면 GPU 가 끝난 뒤 놓는다.
    popup_release_generation: u32 = 0,
    /// 팝업 front 를 마지막으로 그린 창(본문의 `drawn_by` 와 따로 — 본문만 그린 다른 창의 세대와 비교하지 않게).
    popup_drawn_by: usize = 0,
    /// 팝업이 열리거나 닫혔다 — 새 프레임이 없어도 창을 다시 그린다(정적 페이지에서 닫힌 목록이 남거나, 링이 알림보다 먼저
    /// 와 첫 장을 이미 꺼낸 뒤 열린 목록이 안 보이지 않게 — W6a② 적대 검증 1 차). `pollFrame` 이 소비한다.
    popup_redraw: bool = false,
    /// 답을 기다리는 대화상자·파일 선택(W5a)·권한 요청(W5b) — 온 차례대로.
    dialogs: std.ArrayList(Dialog) = .empty,
    /// 아직 maru 알림으로 내보내지 않은 웹 알림(W5c) — 온 차례대로, 탭마다 `max_notes_per_surface` 까지(넘치면 오래된 것부터 버린다).
    notes: std.ArrayList(WebNote) = .empty,
    /// 페이지가 연 새 탭(W6e — `open_tab`) — 온 차례대로, `max_new_tabs` 까지. 그 탭이 있는 창의 tick 이 하나씩 꺼내 간다.
    new_tabs: std.ArrayList(NewTab) = .empty,
    /// 그 팝업을 연 탭(W6f② — 페이지가 닫으면 그 탭으로 돌아간다. Chrome 처럼).
    popup_opener: u64 = 0,
    /// 팝업 가족(W9b③ 적대 리뷰 3 회차) — 이 팝업 사슬을 처음 연 탭의 id(0 이면 이 탭이 뿌리). 같은 가족은 렌더러를 나눌 수 있어 한 탭의
    /// JS 대화상자가 다른 탭의 DevTools 호출까지 멈춘다(실측: 같은 출처 팝업의 alert 에 연 탭의 click 이 30 초 시한). 가운데 탭이 닫혀도
    /// 이어지게 만들 때 적어 둔다(`popup_opener` 사슬을 따라가지 않는다).
    popup_family: u64 = 0,
    /// 대화상자가 떠 있어 보내지 못한 원격 객체 묶음 놓기(`Runtime.releaseObjectGroup`) — 대화상자가 사라지면 보낸다(3 회차:
    /// 그대로 버려 묶음이 이동 전까지 남았다. 실측: 대화상자 중 놓기는 답하지 않는다). W9c③ 적대 리뷰 4 회차: 업로드가 답을 낸 뒤의 정리(듣는 이
    /// 떼기·묶음 놓기 — `devtoolsCleanup`)도 같은 줄에 선다 — 들어온 차례대로 보내므로 떼기가 놓기보다 먼저 간다. `max_deferred_calls` 까지.
    deferred_calls: std.ArrayList(DeferredCall) = .empty,
    /// 이 줄에서 보낸 호출 가운데 아직 자리를 쥔 것의 번호(0 = 없음) — 그것이 풀릴 때까지 다음 것을 보내지 않는다(W9c③ 적대 리뷰 4 회차 N3:
    /// 바쁘거나 옮겨 가는 페이지에서 떼기·놓기가 둘 다 붙잡혀 그 탭의 DevTools 자리 둘을 다 쥐었다).
    deferred_in_flight: u32 = 0,
    /// 페이지가 그 브라우저를 닫았다(maru 가 닫지 않았다 — `window.close`) — 그 탭이 있는 창이 꺼내 가 탭을 닫는다(`takePageClosed`).
    page_closed: bool = false,
    /// 새 탭 한 장(W6e) — maru 가 이 탭에 보낸 누름·Esc 아닌 키 누름, 또는 메뉴의 「새 탭에서 링크 열기」·「새 탭에서 이미지 열기」(W6h①) 답이 준다. sidecar 의 `open_tab`
    /// 하나가 쓴다 — sidecar 도 같은 규칙을 지키지만 maru 는 sidecar 가 보낸 것을 그대로 믿지 않는다(W6e 적대 검증 2 차).
    new_tab_credits: ws.new_tab.Credits = .{},
    /// 에이전트의 누름이 준 장(W9b③ — 에이전트가 연 탭, 2026-11-17 부터 사용자 탭도). 사람의 장과 따로 세고 시각으로 고른다(`takeCredit`).
    agent_new_tab_credits: ws.new_tab.Credits = .{},
    /// 마지막으로 에이전트의 장을 준 pane(2026-11-17 A3) — 그 장으로 열린 새 탭은 그 pane 의 에이전트 탭이 된다(연 탭이 다른 pane 의 에이전트 탭이면
    /// 그 탭의 주인이 먼저 — `insertNewTab`). 5 초 안에 두 pane 이 누르면 마지막 pane(장의 시각 짐작과 같은 거칠기).
    agent_credit_pane: u64 = 0,
    /// 새 창 한 장(W6h①) — 메뉴 「새 창에서 링크 열기」 답만 준다(그때의 단조 시각 ms, 0 은 없음). 자리가 `new_window` 인 `open_tab`
    /// 하나가 쓴다 — 페이지 입력의 새 탭 장으로는 새 창을 받지 않는다(sidecar 가 새 창 자리를 보내도). 한 칸이다 — sidecar 의 답이 오기
    /// 전에 같은 탭에서 또 고르면 앞 것은 쓰지 못한다(드물다 — W6h① 적대 검증에서 받아들임).
    new_window_credit_ms: i64 = 0,
    /// 사용자의 닫기를 페이지에 물었다(W6j — `askClose`). 창이 `takeCloseAsk` 로 결과를 꺼내 그 탭을 닫거나 둔다.
    close_ask: CloseAsk = .none,
    /// 물은(떠나기를 고른 뒤에는 그) 단조 시각 ms — 질문도 닫힘도 없이 `close_ask_wait_ms` 가 지나면 강제로 닫는다.
    close_ask_since_ms: i64 = 0,
    /// 물은 닫기를 닫기 대신 about:blank 이동으로 보냈다(W10c — 받던 다운로드가 있다. 닫으면 Chromium 이 받기를 끊는다). 떠나기
    /// 확인은 이동에도 같게 온다 — 새 문서(`page_started`)가 오면 닫힌 것으로 본다. 탭이 사라지면 브라우저는 숨겨 남긴다(`parked`).
    close_park: bool = false,
    /// 페이지가 연 탭(W10c — 이어 받은 팝업·`open_tab` 의 새 탭). 문서 없이(주소가 없거나 about:blank) 다운로드만 하면 창이 그 탭을
    /// 닫는다(Chrome 처럼).
    page_opened: bool = false,
    /// 문서도 사용자 입력도 없이 다운로드만 한 페이지가 연 탭(W10c) — 그 탭이 있는 창이 꺼내 가 닫는다(`takeDownloadBlank`).
    download_blank: bool = false,
    /// 빈 페이지가 아닌 주소의 불러오기가 끝난 횟수(W9b③ — `browser.open` 이 첫 불러오기를 기다린다). `nav_state` 의 「불러오는 중
    /// 아님」 — 직전에 불러오는 중이었거나 지난번에 센 뒤 주소가 바뀌었으면(빠른 이동은 「참」 없이 「거짓」 한 번으로 묶여 왔다 — 스모크
    /// 실측) — 을 센다. 실패한 이동도 센다(오류 페이지로 바뀌어도 불러오기는 끝난다).
    page_loads: u32 = 0,
    /// 지난번에 센 주소의 해시(같은 주소의 「거짓」 되풀이를 다시 세지 않게).
    page_loads_url_hash: u64 = 0,
    /// maru 가 이동을 보냈고 그 끝을 아직 세지 않았다 — 그 뒤 「불러오는 중」 을 봤으면 다음 「거짓」 을 주소와 상관없이 센다. 실패한
    /// 이동(접속 거부·DNS)은 오류 페이지로 바뀌어도 `url_changed` 가 없어 주소가 about:blank 그대로였다(적대 리뷰 1 회차 — open 이
    /// 25 초를 다 기다렸다). 보내기 전의 about:blank 는 세지 않는다.
    nav_pending: bool = false,
    nav_saw_loading: bool = false,
    /// 만들어진 브라우저의 첫 about:blank 불러오기가 아직 끝나지 않았다 — 그 `load_finished` 는 이동의 끝이 아니다. 실패한 이동은 앱에서
    /// 「불러오는 중=참」 없이 끝(`load_finished`·「거짓」)만 왔다(적대 리뷰 1 회차 스모크 — 닫힌 포트를 열면 25 초).
    initial_load_pending: bool = false,
    /// 그 물은 닫기는 에이전트가 했다(W9b③ — `browser.close`). 창의 마지막 탭이 됐어도 창·앱 닫기로 번지지 않는다.
    close_ask_agent: bool = false,
    /// W9a: 에이전트의 `browser.navigate` 가 기다리는 이동(`agentNavigate`) — 끝을 이벤트로 가른다(`AgentNav`).
    agent_nav: AgentNav = .{},
    /// W9a 적대 리뷰 4·5 회차: 주 프레임 이동이 시작됐는데 새 문서·끝이 아직 없다(`navigationUncommitted`).
    nav_uncommitted: bool = false,
    /// W9c①: 페이지의 콘솔(sidecar 의 `console_message`) — 늘 켜 둔다. 탭과 함께 사라지고 sidecar 가 다시 떠도 남는다. 문서 경계는
    /// `page_started`·`error_page`.
    console: console_ring.Ring = .{},
    /// W9d①: 네트워크 기록(sidecar 의 `net_*`) — `browser_network` grant 가 있는 동안만 적는다(`net_on`). 마지막 grant 가 사라지면 지운다.
    network: net_ring.Ring = .{},
    /// W9d①: 이 탭을 지켜본다(grant 가 있다) — sidecar 에 `net_watch` 를 켜 두고 오는 `net_*` 를 적는다.
    net_on: bool = false,
    /// W9d①: sidecar 에 마지막으로 보낸 지켜보기(같으면 다시 보내지 않는다 — 브라우저가 새로 만들어지면 지운다).
    net_sent: ?NetWatchKey = null,
    /// W9d① 적대 리뷰 2 회차 N3: 어느 호스트든 grant 가 있는 탭을 사용자가 처음 몬 때의 사이트(에이전트가 마지막으로 혼자 둔 사이트) — 설정이
    /// 꺼지면(그때든 나중이든) 그 grant 를 이리로 좁힌다.
    net_drove_host: ?maru.session.control_pane_grant.GrantHost = null,
    /// W9d②: 응답 본문 기록을 켜 두었다(`browser.networkRecord on` — 그 탭에 본문 grant 가 있는 동안만). 끄기·마지막 본문 grant 의 철회·네트워크
    /// 기록의 끝·탭 닫힘에 내린다.
    rec_on: bool = false,
    /// 켤 때마다 새로 매기는 세션(`net_record.session`, 0 = 꺼짐) — sidecar 가 돌려주는 본문 frame 이 싣는다.
    rec_session: u32 = 0,
    /// 이 탭에 매긴 가장 최근 세션 — 그보다 큰 세션의 frame 은 받지 않는다(끈 뒤에 오는 옛 세션의 끝은 받는다).
    rec_last_session: u32 = 0,
    /// W9d② 적대 리뷰 1 회차 LOW-2: 본문을 지웠을 때(마지막 본문 grant 의 철회·설정 끔·네트워크 기록의 끝)의 가장 최근 세션 — 이것 이하 세션의
    /// frame 은 받지 않는다. 지우기 전에 이미 관·sidecar 의 줄에 있던 본문(2 MiB 까지)이 지운 뒤에 들어앉지 않게(`bodyFrameAccepted`).
    rec_floor: u32 = 0,
    /// sidecar 가 알린 기록 상태(`net_record_state` — 켜짐을 아직 모르면 `off`).
    rec_status: ws.message.NetRecordStatus = .off,
    /// 마지막으로 sidecar 에 보낸 켬 세션(0 = 끔이거나 보낸 적 없음) — 브라우저가 새로 만들어지면 다시 보낸다.
    rec_sent: u32 = 0,
    /// W9d③: 요청 막기 규칙·엄격 모드(pane 마다 주인 — `web_osr_block`). 세대가 바뀌면 sidecar 에 통째로(`sendNetBlock`).
    /// 사용자에게 알릴 것(사용자가 마지막으로 몬 탭의 주 프레임 이동이 막혔다·규칙이 있는 탭을 처음 몰았다)은 그 안에 걸린다(`wantsNotice`·
    /// `takeNotice` — 탭이 비면 거둔다, 3 차 검증 N-B3-c) — 창이 꺼내 간다.
    block: block_mod.Tab = .{},
    /// W9d④: 가짜 응답 규칙·본문·엄격 모드(pane 마다 주인 — `web_osr_mock`). 세대가 바뀌면 sidecar 에 규칙을 하나씩 보내고 맺는다(`sendNetMock`).
    mock: mock_mod.Tab = .{},
    /// W9d④: 사용자에게 알릴 것이 있다(사용자가 마지막으로 몬 탭의 주 프레임 문서가 가짜였다·규칙이 있는 탭을 처음 몰았다).
    mock_notice_pending: bool = false,
    /// W9e①: 기기 흉내(탭에 하나 — `web_osr_emulate`). 세대가 바뀌면 sidecar 에 전체 상태를 보낸다(`sendEmulation`).
    emu: emu_mod.Tab = .{},
    /// W9e①: 사용자가 흉내 중인 에이전트 탭을 처음 몰았다(탭·세대마다 한 번) — 창이 꺼내 보인다.
    emu_notice_pending: bool = false,
    /// W9e②: 사람이 그 탭을 몰아 sidecar 가 CPU·네트워크 조건을 풀었다 — 한 번 알린다(PLAN v2 §3).
    cond_notice_pending: bool = false,
    /// W9e①: 흉내가 바뀌었다(설정·지움·sidecar 의 상태) — 그 탭이 있는 창이 다시 짓는다(제목의 ◫·맞춤 바깥의 어둡게). 웹 프레임만으로는
    /// 세대만 올라 탭 줄·덧그림을 다시 짓지 않는다(실제 앱 스크린샷이 잡았다 — ◫ 도 어둡게도 없었다).
    emu_redraw: bool = false,
    /// P0-2: 이 탭의 지금 찾기 번호(0 = 없음 — 멈췄거나, 브라우저가 새로 만들어졌다). 번호는 앱 전역에서 겹치지 않는다(`next_find_request`) —
    /// 그래서 창이 둘이어도 번호 하나로 「이 창이 낸 찾기인가」를 가른다(탭을 다른 창으로 옮긴 뒤 옛 창의 멈춤이 새 창의 찾기를 지우지 않게).
    find_request: u32 = 0,
    /// 그 번호의 마지막 답(sidecar 의 `find_result`)과 받을 때마다 오르는 세대 — 창이 세대로 새 답을 안다(꺼내 가지 않는다).
    find_answer: ?FindAnswer = null,
    find_generation: u32 = 0,
};

/// P0-2: 찾기의 답 — 일치 수와 지금 차례(1 부터, 없으면 0).
pub const FindAnswer = struct { request: u32, count: u32, active: u32, final: bool, generation: u32 };

/// P0-2: 찾기를 보낸 결과 — 보냈다(번호), 아직 보낼 수 없다(탭의 브라우저가 아직 없다 — 다음 tick 에 다시), 보낼 수 없는 글(제어 문자 등 — 다시 해도 같다).
pub const FindSend = union(enum) { sent: u32, not_ready, refused };

/// W9d①: 보낸 `net_watch` 의 값 — 켬·설정·어느 호스트든·grant 호스트(넷까지).
const NetWatchKey = struct {
    on: bool = false,
    full: bool = false,
    any_host: bool = false,
    count: u8 = 0,
    hosts: [ws.message.max_net_watch_hosts]maru.session.control_pane_grant.GrantHost = @splat(.{}),

    fn eql(a: *const NetWatchKey, b: *const NetWatchKey) bool {
        if (a.on != b.on or a.full != b.full or a.any_host != b.any_host or a.count != b.count) return false;
        for (a.hosts[0..a.count], b.hosts[0..b.count]) |*x, *y| if (!x.eql(y)) return false;
        return true;
    }
};

/// W9a: 에이전트가 보낸 이동의 끝(계획 공격 3 회차 실측 — sidecar 가 보내는 차례):
/// - 보통의 불러오기: 불러오는 중 → `page_started` → `url_changed` → `load_finished`(200·404·500 …) → 불러오는 중 아님. 다른 호스트로의
///   리다이렉트도 같다(마지막 주소만 온다).
/// - 앞 문서를 불러오는 중에 보낸 이동: 새 `page_started` 뒤 앞 문서의 `load_finished` -3(끊김) 이 먼저 온다 — 음수는 넘긴다.
/// - 실패한 이동(접속 거부·DNS): `load_finished` 0, `page_started`·`url_changed` 없음(주소는 앞 문서 그대로). about:blank 도 0 이지만
///   `page_started` 가 온다 — 그것은 불러온 것이다.
/// - 204·다운로드·같은 문서 안 이동(#·pushState)·떠나기 확인에 머묾: 문서 없이 불러오는 중 → 아님 — 불러오지 않은 끝.
/// - 떠나기 확인(`before_unload`)이 뜨면 사용자가 답할 때까지 아무것도 오지 않는다 — op 이 곧 끝낸다.
pub const AgentNav = struct {
    active: bool = false,
    /// 새 문서가 시작됐다(이 이동 뒤의 `page_started`).
    saw_started: bool = false,
    /// 이 이동 뒤 「불러오는 중」 을 봤다(보낼 때 이미 불러오는 중이었으면 참으로 시작한다).
    saw_loading: bool = false,
    done: bool = false,
    loaded: bool = false,
    before_unload: bool = false,
    /// W9d③: 막기 규칙이 그 이동을 막았다(`error_page.blocked_rule` — 탭 길 -20·서비스 워커 길 -2 모두, 실패 주소의 해시로 sidecar 가 짝지었다).
    blocked_rule: u32 = 0,
    /// W9d④: 그 이동의 주 프레임 문서를 가짜 규칙이 줬다(기록의 주 프레임 문서 끝 — `net_end.flags.mocked`).
    mocked_rule: u32 = 0,
    /// 2026-11-20 「붙이기」: 지켜보는 동안 온 `error_page` 의 net 오류 번호(음수, 0 = 없음). 새 문서(`page_started`)가 지운다 — 앞 이동이 늦게 세운
    /// 오류 페이지를 이번 이동 탓으로 내지 않게(계획 공격 1). navigate 결과는 이것과 탭이 **지금** 오류 페이지인지(`errorPage`)를 함께 본다.
    net_error: i32 = 0,
};

/// 페이지에 물은 닫기의 진행(W6j).
const CloseAsk = enum {
    none,
    /// 물었다 — 질문(`before_unload`)이나 닫힘을 기다린다(시한이 있다).
    asking,
    /// 페이지가 물었다 — 사용자가 답할 때까지 기다린다(시한이 없다).
    asked,
    /// 닫혔다(묻지 않는 페이지·떠나기) — 창이 그 탭을 닫는다.
    closed,
    /// 머물렀다 — 창이 한 번 본다(보고).
    stayed,
};

/// 창이 꺼내는 결과(W6j — `takeCloseAsk`).
pub const CloseAskOutcome = enum { none, waiting, closed, timed_out, stayed };

/// 물은 뒤 질문도 닫힘도 없을 때 기다리는 시간(W6j). 묻지 않는 페이지는 수 ms 안에 닫히고(실측 1~14 ms) 떠나기 확인은 곧바로 온다 —
/// 떠나기 확인 처리기가 멈춘 페이지는 CEF 가 끝없이 기다려(실측 20 초 처리기에 20 초) maru 가 강제로 닫는다.
pub const close_ask_wait_ms: i64 = 2000;

/// 페이지가 연 새 탭 하나(W6e). 주소는 걸렀다(`new_tab.urlAllowed`) — 꺼내 간 쪽이 놓는다.
pub const NewTab = struct {
    url: []u8,
    placement: ws.message.NewTabPlacement,
    arrived_ms: i64,
    /// 0 이 아니면 이미 도는 팝업 브라우저(W6f② — 그 번호로 탭을 붙인다, 주소는 싣지 않는다). 붙이지 못하면 `abandonPopup`.
    adopt: u64 = 0,
    /// 에이전트의 누름이 준 장으로 열렸다(W9b③) — 그때만 뒤쪽·상한·에이전트 소유. 사람의 누름·메뉴로 연 새 탭은 사람의 탭이다(적대 리뷰
    /// 2 회차: 사람이 에이전트 탭에서 연 탭이 상한에 걸려 사라지거나 에이전트 것이 됐다).
    by_agent: bool = false,
    /// `by_agent` 면 그 장을 준 pane(2026-11-17 A3 — 사용자 탭에서 에이전트가 누른 새 탭의 주인). 0 은 모름.
    agent_pane: u64 = 0,
};

// ── W6f②: 팝업 이어 받기 ─────────────────────────────────────────────────────────────────────────────────
// sidecar 가 돌면 쓰지 않은 번호를 `popup_reserve_target` 개 맡겨 둔다(창 tick 이 앱 전역 발급기에서 떼어 준다). 그 번호의 링이
// `popup_created` 보다 먼저 오면 쥐어 둔다 — 링은 다시 알려지지 않는다(W6f① 적대 검증). 팝업이 오면 그 번호의 기록을 「만들어짐」으로
// 두고 연 탭의 새 탭 줄에 붙일 번호로 넣는다. 붙이지 못한 팝업(만료·연 탭 사라짐·창이 못 만듦)은 `orphan_popups` 로 미뤄 pump 가
// 닫는다(표를 도는 중에 지우지 않게).
const popup_reserve_target = 2;
const ReservedPopup = struct { id: u64, ring: ?AppRing = null };
var popup_reserved: [ws.message.max_popup_reserve]ReservedPopup = undefined;
var popup_reserved_len: usize = 0;
var orphan_popups: std.ArrayList(u64) = .empty;

/// 탭마다 쥐는 새 탭 상한 — sidecar 는 사용자 입력 하나에 하나만 보내므로 넘칠 일이 없다. 넘치면 새 것을 버린다.
const max_new_tabs = 4;
/// 이 안에 아무 창도 꺼내 가지 않으면 버린다 — 연 탭이 사라졌거나 창이 멈췄다. 한참 뒤 탭이 갑자기 생기지 않게.
const new_tab_pickup_ms = 5_000;

pub const Cursor = struct { cursor: ws.message.WebCursor, generation: u32 };

/// 답을 기다리는 JS 대화상자·파일 선택(W5a)·권한 요청(W5b) — C6. 글은 복사해 쥔다(sidecar 가 보낸 frame 은 곧 사라진다).
pub const DialogKind = enum(u32) {
    alert = 0,
    confirm = 1,
    prompt = 2,
    before_unload = 3,
    file_open = 10,
    file_open_multiple = 11,
    file_open_folder = 12,
    file_save = 13,
    permission = 20,

    pub fn isFile(self: DialogKind) bool {
        return @backingInt(self) >= 10 and @backingInt(self) <= 13;
    }

    /// W9c②: 컨트롤 플레인이 싣는 종류 이름 — 파일 선택은 모두 `file`(모드·경로는 싣지 않는다).
    pub fn wireName(self: DialogKind) []const u8 {
        return if (self.isFile()) "file" else @tagName(self);
    }
};

pub const Dialog = struct {
    /// maru 가 매기는 번호(프로세스 전체에서 한 번씩) — 창·Swift 는 이것으로 짝을 찾는다. sidecar 의 요청 번호는 sidecar 가
    /// 다시 뜨면 1 부터 다시 매겨 옛 창의 늦은 답이 새 요청에 붙을 수 있다(적대 검증).
    token: u64,
    request: ws.message.RequestId,
    kind: DialogKind,
    origin: []u8,
    message: []u8,
    /// `prompt` 의 기본 글, 파일 선택이면 처음 고를 경로.
    default_text: []u8,
    /// 파일 선택이 받을 형식(`image/*,.png`).
    accept: []u8,
    /// 이 페이지가 이동 없이 두 번째 이상 띄운 대화상자 — 「더 띄우지 못하게」를 보인다.
    offer_suppress: bool = false,
    /// 권한 요청(W5b)이 청한 종류 — 둘 중 하나만 찬다(`ws.message.PermissionRequest`).
    permission_kinds: u32 = 0,
    permission_media: u8 = 0,
    /// W5b2: 사용자가 이미 허용한 출처의 위치 요청 — sheet 없이 좌표만 구해 답한다(`nextLocation`). 초점·창 sheet 와 무관하다.
    remembered: bool = false,
    /// W5b2: 답을 기다리는 사이 사용자가 그 출처의 위치를 차단했다 — 허용으로 답하지 않는다(`revokeLocationOrigin`).
    revoked: bool = false,
    /// 띄운 창(AppSession 주소) — 0 이면 아직 안 띄웠다.
    shown_by: usize = 0,
    /// 에이전트가 이 권한 요청을 허용했다(`agentAnswerPermission`). 허용은 사람의 허용 단추와 같은 Swift 길(macOS 권한·위치 좌표)을 탄다 —
    /// `allow_pending` 은 아직 아무 창도 맡지 않았고, `allow_taken` 은 `agent_by` 창이 맡아 답을 내는 중이다. 사람의 sheet 는 거둔다(`tickOsrDialog`).
    agent: AgentAllow = .none,
    agent_by: usize = 0,
    /// W9c②: 누가 띄웠나 — 도착할 때 한 번 정한다(`dialog_cause.classify`). 답할 때 다시 재지 않는다(시간이 지나며 판정이 바뀌지 않게).
    cause: dialog_cause.Cause = .unknown,
    /// W9c②: 도착한 단조 ms — 그 뒤 사용자가 그 탭에 손댔는지 본다.
    arrived_ms: i64 = 0,

    fn free(self: Dialog, gpa: std.mem.Allocator) void {
        gpa.free(self.origin);
        gpa.free(self.message);
        gpa.free(self.default_text);
        gpa.free(self.accept);
    }
};

/// 한 브라우저가 동시에 기다리게 하는 상한. JS 대화상자는 페이지가 멈춰 하나씩이고 파일 선택도 하나씩이라 넉넉하다 —
/// 넘으면 곧바로 취소로 답한다(sidecar 가 쥔 콜백이 쌓이지 않게).
const max_dialogs_per_surface = 4;

/// 웹 알림 한 건(W5c). 글은 sidecar 가 대화상자 글 규칙으로 다듬었다 — maru 알림 경로가 한 번 더 다듬는다.
pub const WebNote = struct {
    /// maru 가 매긴 번호 — 알림(배너 userInfo·목록)이 들고 있다가 누르면 이것으로 짝을 찾는다. 시작값이 무작위라 옛 프로세스의
    /// 배너가 새 프로세스의 다른 알림을 누르지 못한다.
    token: u64,
    surface_id: u64,
    /// sidecar 가 매긴 번호(누를 때 돌려준다). 0 이면 누를 수 없는 알림.
    notification: u32,
    origin: []u8,
    title: []u8,
    body: []u8,

    pub fn free(self: WebNote, gpa: std.mem.Allocator) void {
        gpa.free(self.origin);
        gpa.free(self.title);
        gpa.free(self.body);
    }
};
const max_notes_per_surface = 8;
var next_note_token: u64 = 0;
/// 내보낸 알림 → (탭, sidecar 번호) — 누를 때 찾는다. 최근 64 개.
const ShownNote = struct { token: u64, surface_id: u64, notification: u32 };
var shown_notes: [64]?ShownNote = @as([64]?ShownNote, @splat(null));
var shown_notes_next: usize = 0;

fn queueNote(gpa: std.mem.Allocator, v: ws.message.WebNotification) void {
    const s = surfaces.getPtr(v.browser) orelse return;
    if (s.notes.items.len >= max_notes_per_surface) s.notes.orderedRemove(0).free(gpa);
    if (next_note_token == 0) {
        arc4random_buf(@ptrCast(&next_note_token), @sizeOf(u64));
        next_note_token |= 1;
    }
    const origin = gpa.dupe(u8, v.origin) catch return;
    const title = gpa.dupe(u8, v.title) catch {
        gpa.free(origin);
        return;
    };
    const body = gpa.dupe(u8, v.body) catch {
        gpa.free(origin);
        gpa.free(title);
        return;
    };
    const note: WebNote = .{ .token = next_note_token, .surface_id = v.browser, .notification = v.notification, .origin = origin, .title = title, .body = body };
    next_note_token +%= 1;
    if (next_note_token == 0) next_note_token = 1;
    s.notes.append(gpa, note) catch note.free(gpa);
}

/// 그 탭의 다음 웹 알림(소유권은 호출자 — `WebNote.free`). 내보낸 것으로 적는다(누를 수 있게).
pub fn takeWebNotification(surface_id: u64) ?WebNote {
    const s = surfaces.getPtr(surface_id) orelse return null;
    if (s.notes.items.len == 0) return null;
    const note = s.notes.orderedRemove(0);
    if (note.notification != 0) {
        shown_notes[shown_notes_next] = .{ .token = note.token, .surface_id = surface_id, .notification = note.notification };
        shown_notes_next = (shown_notes_next + 1) % shown_notes.len;
    }
    return note;
}

/// 사용자가 maru 알림을 눌렀다 — 그 탭의 그 알림이면 sidecar 에 알린다(페이지의 `onclick`). 모르는 번호·다른 탭이면 무동작.
pub fn clickWebNotification(gpa: std.mem.Allocator, surface_id: u64, token: u64) void {
    if (token == 0) return;
    for (shown_notes) |slot| {
        const note = slot orelse continue;
        if (note.token != token or note.surface_id != surface_id) continue;
        const s = surfaces.getPtr(surface_id) orelse return;
        s.user_action_ms = monotonicNow(); // 페이지의 onclick 이 대화상자를 띄울 수 있다(W9c② 적대 리뷰 1 회차)
        if (s.created) send(gpa, .{ .web_notification_click = .{ .browser = surface_id, .notification = note.notification } });
        return;
    }
}

fn dropNotes(gpa: std.mem.Allocator, s: *Surface) void {
    for (s.notes.items) |n| n.free(gpa);
    s.notes.clearRetainingCapacity();
}
var next_dialog_token: u64 = 1;

/// W5b2: 이 실행 동안 사용자가 **maru 의 sheet 에서** 위치를 허용한 (탭, 출처). sidecar 의 `remembered` 는 믿지 않는다 —
/// sidecar 는 신뢰할 수 없는 웹의 뿌리라, 그 표시 하나로 sheet 를 건너뛰면 장악된 sidecar 가 Maru 의 macOS 위치 권한으로 좌표를
/// 조용히 빼 갈 수 있다(적대 검증). 출처만이 아니라 허용한 **탭**에 묶는다 — 장악된 sidecar 가 다른 탭 번호로 그 출처를 흉내 내도
/// sheet 로 묻는다(2 차 적대 검증). 탭이 닫히면 그 탭의 기록이 지워지고, 차단하면 그 출처의 기록을 모든 탭에서 뺀다. 앱을 다시
/// 띄우면 비어 첫 요청은 다시 묻는다. 키는 `<탭 번호>\x00<출처>`.
var location_allowed: std.StringArrayHashMapUnmanaged(void) = .empty;
const max_location_allowed = 256;

fn locationKey(buf: []u8, surface_id: u64, origin: []const u8) ?[]const u8 {
    if (origin.len == 0) return null;
    return std.fmt.bufPrint(buf, "{d}\x00{s}", .{ surface_id, origin }) catch null;
}

fn locationAllowed(surface_id: u64, origin: []const u8) bool {
    var buf: [ws.fields.max_origin_bytes + 32]u8 = undefined;
    const key = locationKey(&buf, surface_id, origin) orelse return false;
    return location_allowed.contains(key);
}

fn allowLocation(gpa: std.mem.Allocator, surface_id: u64, origin: []const u8) void {
    var buf: [ws.fields.max_origin_bytes + 32]u8 = undefined;
    const key = locationKey(&buf, surface_id, origin) orelse return;
    if (location_allowed.contains(key) or location_allowed.count() >= max_location_allowed) return;
    const owned = gpa.dupe(u8, key) catch return;
    location_allowed.put(gpa, owned, {}) catch gpa.free(owned);
}

/// 차단 — 그 출처의 기록을 모든 탭에서 뺀다(Chromium 도 출처 단위로 차단을 기억한다).
fn forgetLocationOrigin(gpa: std.mem.Allocator, origin: []const u8) void {
    var i: usize = 0;
    while (i < location_allowed.count()) {
        const key = location_allowed.keys()[i];
        const sep = std.mem.indexOfScalar(u8, key, 0) orelse unreachable;
        if (std.mem.eql(u8, key[sep + 1 ..], origin)) {
            location_allowed.swapRemoveAt(i);
            gpa.free(key);
        } else i += 1;
    }
}

/// 탭이 사라졌다 — 그 탭의 기록을 뺀다(탭 번호가 다시 쓰여도 옛 허용이 붙지 않게).
fn forgetLocationSurface(gpa: std.mem.Allocator, surface_id: u64) void {
    var prefix_buf: [32]u8 = undefined;
    const prefix = std.fmt.bufPrint(&prefix_buf, "{d}\x00", .{surface_id}) catch return;
    var i: usize = 0;
    while (i < location_allowed.count()) {
        const key = location_allowed.keys()[i];
        if (std.mem.startsWith(u8, key, prefix)) {
            location_allowed.swapRemoveAt(i);
            gpa.free(key);
        } else i += 1;
    }
}

/// 사용자가 그 출처의 위치를 차단했다 — 답을 기다리던 같은 출처의 위치 요청(좌표를 구하는 중인 허용 포함)은 허용으로 답하지
/// 않는다. 늦게 온 허용이 나중의 차단을 덮어쓰지 않게(Chromium 의 저장값은 마지막 답이다 — 2 차 적대 검증).
fn revokeLocationOrigin(origin: []const u8, except_token: u64) void {
    for (surfaces.values()) |*s| {
        for (s.dialogs.items) |*d| if (d.token != except_token and d.kind == .permission and
            d.permission_kinds & ws.message.PermissionKind.geolocation.bit() != 0 and std.mem.eql(u8, d.origin, origin))
        {
            d.revoked = true;
        };
    }
}

/// 시험용 — 기록한 출처를 모두 비운다.
fn forgetAllLocations(gpa: std.mem.Allocator) void {
    for (location_allowed.keys()) |key| gpa.free(key);
    location_allowed.deinit(gpa);
    location_allowed = .empty;
}

var gpa_ref: ?std.mem.Allocator = null;
var state: State = .off;
var process: ?lsp_process.Process = null;
/// shutdown 을 보내고 끝나기를 기다리는 옛 sidecar(마지막 탭을 닫았다). tick 이 거두고, 기한을 넘으면 죽인다 — 탭을 닫는
/// 메인 스레드를 막지 않는다(처음엔 최대 3 초 막았다 — 적대 검증).
var retiring: ?lsp_process.Process = null;
var retiring_since_ms: i64 = 0;
/// 그 sidecar 들이 도는 실행 사본(W7a2) — 프로세스를 거둔 뒤에 놓는다(물러나는 sidecar 의 사본을 새 sidecar 가 지우지 않게).
var run_copy: ?install.RunCopy = null;
var retiring_copy: ?install.RunCopy = null;
/// 띄우기 전 준비(설치 검사·실행 사본·서명 확인)가 작업 스레드에서 돌고 있다 — 그동안 `state` 는 `starting`, `process` 는 null 이다.
/// 끝나면 `pump` 이 띄운다(`launch`).
var preparing: ?web_osr_prepare.Handle = null;
var decoder: ws.stream.StreamingDecoder = .init(.to_maru);
var inbox: std.ArrayList(u8) = .empty;
var outbox_pending: std.ArrayList(u8) = .empty; // handshake 전 명령(인코딩된 frame)
var surfaces: std.AutoArrayHashMapUnmanaged(u64, Surface) = .empty;
/// 탭은 닫혔지만 받던 다운로드가 끝나지 않아 숨겨 남긴 브라우저(W10c — 주차). 그 페이지는 about:blank 로 보냈다(소리·스크립트가
/// 멈춘다). maru 에는 그 탭이 없으니 그 브라우저의 대화상자·권한·새 탭·다운로드는 「모르는 브라우저」로 곧바로 거절된다(떠나기
/// 확인은 떠나기). 다운로드가 모두 끝나면 `releaseParked` 가 닫는다. sidecar 를 잃으면 비운다(다운로드도 함께 끝났다).
var parked: std.AutoArrayHashMapUnmanaged(u64, Parked) = .empty;
/// 주차한 날의 기록(W10c 적대 리뷰 4 회차). 주차하며 보낸 about:blank 가 열리면(첫 새 문서 표지 — about:blank 에서 다시 about:blank
/// 로 보내도 온다, 판정 `dl-park`) 감시를 켠다. 그 뒤 다른 문서가 오면(연 페이지가 쥔 팝업을 다른 주소로 보냈다 — 숨은 채 스크립트·
/// 소리·네트워크가 돌았다) 곧바로 닫는다(받기는 끊긴다). about:blank 가 `park_arm_wait_ms` 안에 열리지 않으면(떠나기 처리기가 멈춘
/// 페이지·막힌 렌더러) 그것도 닫는다.
const Parked = struct {
    since_ms: i64,
    armed: bool = false,
};
/// 주차 상한 — sidecar 의 브라우저 표(32)를 주차가 다 차지해 새 웹 탭을 막지 않게. 넘으면 가장 오래된 것부터 닫는다(받기는 끊긴다).
const max_parked = 8;
const park_arm_wait_ms: i64 = 10_000;
/// 주차가 다 비었다(내쫓음·감시) — `releaseParked` 가 sidecar 를 내릴지 본다(`apply` 안에서는 내리지 않는다).
var parked_emptied = false;
/// 페이지가 연 새 탭으로 만들 번호(W10c — `open_tab` 의 새 탭은 배치가 와야 기록이 생긴다. 생기면 `page_opened` 로 옮긴다).
var page_opened_pending: [16]u64 = @splat(0);
var page_opened_next: usize = 0;
/// 에이전트가 연 탭의 콘솔을 묶을 읽는 쪽(W9c① 3 회차 F1 — `consoleBirthReader`). 기록이 아직 없는 탭 — 에이전트 탭의 페이지가 연 새 탭
/// 중 이어 받은 팝업이 아닌 것(`open_tab` — noopener 등)은 배치가 와야 기록이 생긴다 — 생기면 그 링을 묶는다. 빈 자리부터 쓰고, 다 찼으면
/// 가장 먼저 넣은 자리를 덮는다(덮인 탭은 확인 모달로 허락한 탭처럼 첫 읽기부터 본다 — 더 숨기는 쪽). `seq` 는 넣은 차례.
const ConsoleBirth = struct { surface_id: u64 = 0, who: u64 = 0, seq: u64 = 0 };
var console_birth_pending: [16]ConsoleBirth = @splat(.{});
var console_birth_seq: u64 = 0;
/// W9d①: app 이 마지막으로 알린 `browser_network` grant 들(`networkSync`) — 기록이 아직 없는 탭(첫 배치 전)도 첫 배치에 맞춘다. 사용자가 몬
/// 탭의 좁히기(적대 리뷰 2 회차 N2)는 app 이 grant 표에 옮기기 전에 여기를 먼저 고친다 — `narrowed` 가 「app 이 아직 옮기지 않았다」 표지다
/// (3 회차 P1d: 전에는 64 칸 줄에 따로 남겨 넘치면 잃었고, 다음 동기화가 옛 「어느 호스트든」 으로 되돌렸다. 이제 이 사본 자체가 남긴 것이라 잃을
/// 자리가 없다 — `networkSync` 는 app 이 다 가져간 뒤에만 부른다).
const NetGrantCopy = struct { tab: u64, who: u64, host: maru.session.control_pane_grant.GrantHost, birth: bool, any_host: bool, pane: u64, narrowed: bool = false };
var net_grants: [maru.session.control_pane_grant.capacity]NetGrantCopy = undefined;
var net_grant_count: usize = 0;
/// W9d①: 네트워크 기록의 앱 전체 예산(32 MiB — 탭들이 함께 쓴다). W9d②: 본문도 따로 32 MiB(같은 구조체).
var net_budget: net_ring.Budget = .{};
/// W9d②: app 이 마지막으로 알린 `browser_network_body` grant 들(`networkBodySync`) — 기록이 아직 없는 탭은 첫 배치가 맞춘다.
var body_grants: [maru.session.control_pane_grant.capacity]NetGrantCopy = undefined;
var body_grant_count: usize = 0;
/// W9d②: 다음 본문 기록 세션(앱 전체에서 오른다 — 0 은 쓰지 않는다).
var rec_next_session: u32 = 1;
/// W9d①: 설정 `browser.agent-network-full`(켜짐이 기본 — 사용자 결정 2026-10-15). 앱 전체 하나 — 마지막으로 읽은 창의 값.
var net_full: bool = true;
/// W9d① 적대 리뷰 1 회차 F5: 설정이 꺼졌을 때 사용자가 몬 탭 — 그 탭의 어느 호스트든 grant 를 그때의 사이트로 좁히라고 app 에 알린다
/// (`takeNetworkNarrows` — app 이 다음 grant 동기화·control 요청 앞에서 grant 표를 고친다. 2 회차 N2 부터 지켜보기는 몰 때 곧 좁힌다).
pub const NetworkNarrow = struct { tab: u64, host: maru.session.control_pane_grant.GrantHost };
var hello_nonce: u64 = 0;
var started_ms: i64 = 0;
var failures: [restart_budget]?i64 = @splat(null);
/// 띄울 때마다 오른다 — 파이프를 비우는 도중 sidecar 가 죽어 다시 띄우면(받은 바이트를 지운다) 비우던 쪽이 멈춘다.
var process_generation: u64 = 0;
var failure_head: usize = 0;
/// 픽셀 링을 받는 mach port(W3c). sidecar 가 바뀌어도 하나를 계속 쓴다 — 기대 pid 와 pid 버전 고정만 새로 한다.
var receiver: ?ring_receiver.Receiver = null;
/// 받은 링 알림 중 거절한 수(관측점 — 이름은 비밀이 아니라 아무나 넣을 수 있다).
var rejected_rings: u64 = 0;
var latched: ?Notice = null;

/// 엔진 결정(W4d — 프로세스에 한 번, 재시작 후 적용). 첫 창이 설정을 읽은 뒤 `decide` 로 정한다. 개발용 환경변수
/// 엔진 — 첫 창의 설정으로 프로세스에 한 번 정한다(`decide`). 개발용 `MARU_WEB_OSR_DIR` 가 먼저다.
var decided: ?bool = null;
const Engine = maru.config.theme.BrowserEngine;
/// 정할 때 설정이 청한 값과 그렇게 정한 까닭 — 설정 화면이 「지금은 …」 으로 보인다.
var requested: Engine = .auto;
var decided_reason: Reason = .chosen;
/// 마지막으로 본 설정 값 — 같은 값을 다시 알리지 않는다(`engineChangeNotice`).
var last_seen: ?Engine = null;
/// 첫 결정이 남긴 안내(한 번). `chromium` 을 직접 고른 사람에게는 곧바로, 「자동」의 것(`mismatch`·`hint`)은 브라우저 탭을 처음 볼 때 띄운다.
pub const InstallNotice = enum { none, not_installed, os_too_old, mismatch, hint };
var install_notice_pending: InstallNotice = .none;
/// VoiceOver·스위치 제어·음성 명령 가운데 하나가 켜져 있다(Swift 가 알린다 — `setAssistive`).
var assistive_on: bool = false;
var assistive_notice: enum { quiet, pending, told } = .quiet;
var install_buf: [512]u8 = undefined;
var install_len: usize = 0;
/// `findInstall` 이 찾은 설치의 brew prefix.
var install_prefix_buf: [512]u8 = undefined;
var install_prefix_len: usize = 0;

/// `maru-chromium` formula 설치 위치 후보(`$(brew --prefix)/opt/maru-chromium/libexec` — 계획 문서 「배포·배치」).
/// 개발 판은 `HOMEBREW_PREFIX` 가 있으면 그 prefix 를 먼저 본다(brew shellenv 가 세운다 — 스모크도 이것으로 가짜 설치를 가리킨다).
/// 릴리스 판(hardened runtime)은 이 두 후보만 본다(W7a2 — `findInstallFor`).
const install_candidates = [_][]const u8{
    "/opt/homebrew",
    "/usr/local",
};

/// 왜 그 엔진인가.
pub const Reason = enum { dev_build, chosen, installed, not_installed, os_too_old, assistive, mismatch };
pub const Decision = struct { chromium: bool, reason: Reason, dir: ?[]const u8 = null };
/// 정할 때 본 이 Mac 의 사정.
pub const Facts = struct {
    env_dir: ?[]const u8 = null,
    installed_dir: ?[]const u8 = null,
    os_supported: bool = true,
    assistive: bool = false,
    /// 설치가 이 maru 와 말이 통하는가(`install.fitsThisMaru`).
    fits: bool = true,
};

/// `maru-chromium` 이 도는 가장 낮은 macOS — formula 의 `depends_on macos: :ventura`(CEF 156)와 같다.
pub const min_macos_major: u32 = 13;

/// 엔진 결정 규칙(순수 — 시험한다). 개발용 환경변수가 먼저다. `webkit`·`chromium` 은 사람이 고른 것이라 그대로 따른다 — `chromium` 을 청했어도 이
/// macOS 가 `min_macos_major` 보다 낮거나 설치가 없으면 WebKit + 안내다(낮은 macOS 에서는 설치를 권하지 않는다 — formula 가 거절한다).
/// `auto`(기본 — 사용자 결정 2026-12-24)는 쓸 수 있으면 Chromium 이고, 아니면 조용히 WebKit 이다: Chromium 탭은 아직 VoiceOver 에 읽히지 않으므로
/// (W8) 보조 기능을 켠 사람은 WebKit 을 쓰고, 이 maru 와 버전이 맞지 않는 설치로 정해 탭이 비는 일도 없다.
pub fn decideFrom(want: Engine, facts: Facts) Decision {
    if (facts.env_dir) |dir| return .{ .chromium = true, .reason = .dev_build, .dir = dir };
    if (want == .webkit) return .{ .chromium = false, .reason = .chosen };
    if (!facts.os_supported) return .{ .chromium = false, .reason = .os_too_old };
    if (want == .auto and facts.assistive) return .{ .chromium = false, .reason = .assistive };
    const dir = facts.installed_dir orelse return .{ .chromium = false, .reason = .not_installed };
    if (want == .auto and !facts.fits) return .{ .chromium = false, .reason = .mismatch };
    return .{ .chromium = true, .reason = if (want == .auto) .installed else .chosen, .dir = dir };
}

/// 판 글(`kern.osproductversion` — `"12.7.6"`)의 주 번호가 `min_macos_major` 이상인가. 못 읽으면 true(막지 않는다 — 띄워 보고
/// 실패하면 그 안내가 뜬다).
pub fn osVersionSupported(version: []const u8) bool {
    var it = std.mem.splitScalar(u8, version, '.');
    const major = std.fmt.parseInt(u32, it.next() orelse return true, 10) catch return true;
    return major >= min_macos_major;
}

/// 이 Mac 이 Chromium 엔진을 돌릴 수 있는 macOS 인가. 개발 판은 `MARU_WEB_OSR_TEST_OS_VERSION` 으로 판을 바꿔 본다(스모크 — 릴리스
/// 판은 `HOMEBREW_PREFIX` 처럼 무시한다).
pub fn chromiumOsSupported() bool {
    if (builtin.os.tag != .macos) return true;
    if (!install.hardenedRuntime()) if (std.c.getenv("MARU_WEB_OSR_TEST_OS_VERSION")) |v| return osVersionSupported(std.mem.span(v));
    var buf: [32]u8 = undefined;
    var len: usize = buf.len;
    if (std.c.sysctlbyname("kern.osproductversion", &buf, &len, null, 0) != 0) return true;
    return osVersionSupported(std.mem.sliceTo(buf[0..@min(len, buf.len)], 0));
}

/// 시험 전용 — 엔진 결정을 바꾸고 이전 값을 돌려준다(되돌릴 때 같은 함수로).
pub fn setDecidedForTest(value: ?bool) ?bool {
    if (!builtin.is_test) @compileError("setDecidedForTest is test-only");
    const old = decided;
    decided = value;
    return old;
}

/// 지금 이 Mac 에서 그 설정이면 어느 엔진인가.
fn evaluate(want: Engine) Decision {
    var facts: Facts = .{ .env_dir = envDir(), .assistive = assistiveOn() };
    if (facts.env_dir == null and want != .webkit) {
        facts.os_supported = chromiumOsSupported();
        if (facts.os_supported) facts.installed_dir = findInstall();
        if (facts.installed_dir) |dir| facts.fits = install.fitsThisMaru(dir);
    }
    return decideFrom(want, facts);
}

/// 첫 창이 설정을 읽은 뒤 부른다(두 번째부터는 무동작).
pub fn decide(want: Engine) void {
    if (decided != null) return;
    requested = want;
    last_seen = want;
    const d = evaluate(want);
    // 환경변수 경로는 복사하지 않는다(`installDir` 가 그대로 읽는다 — 길이 제한 없이). 설치 경로는 findInstall 이 상한 안에서 만든다.
    if (d.reason != .dev_build) if (d.dir) |dir| setInstall(dir);
    decided = d.chromium;
    decided_reason = d.reason;
    const log = std.log.scoped(.web_osr);
    if (d.chromium) log.info("browser engine: chromium ({s})", .{installDir() orelse "?"}) else log.info("browser engine: webkit ({s}: {s})", .{ @tagName(want), @tagName(d.reason) });
    if (want == .chromium) {
        // 청했는데 설치가 없다·이 macOS 에서는 돌지 않는다 — 한 번 안내하고 WebKit 으로.
        install_notice_pending = switch (d.reason) {
            .not_installed => .not_installed,
            .os_too_old => .os_too_old,
            else => .none,
        };
        if (d.reason == .not_installed) log.warn("browser.engine = chromium but maru-chromium is not installed — using WebKit", .{});
        if (d.reason == .os_too_old) log.warn("browser.engine = chromium but the Chromium engine needs macOS {d} or later — using WebKit", .{min_macos_major});
    } else install_notice_pending = switch (d.reason) {
        .mismatch => .mismatch,
        .not_installed => .hint,
        else => .none,
    };
    // WebKit 으로 정했다 — 남겨 둔 실행 사본을 지운다(W7a2 적대 검증 1 차: 청소할 기회가 영영 없었다). Chromium 이면 띄울 때 작업 스레드가 옛것만 지운다.
    if (!builtin.is_test and decided == false) {
        var cache_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (install.runCacheRoot(&cache_buf, install.hardenedRuntime())) |root| install.sweepRunCopies(root);
    }
}

test "retiring the sidecar ends its downloads instead of leaving them active (W10a)" {
    web_downloads.testReset();
    defer web_downloads.testReset();
    try web_downloads.testAddActive(1, 7);
    try std.testing.expectEqual(@as(usize, 1), web_downloads.activeTotal());
    retire(std.testing.allocator, 0); // sidecar 를 내린다(W10c 부터 받는 탭·주차가 없을 때만 — 여기서는 프로세스가 없다, 상태만)
    try std.testing.expectEqual(@as(usize, 0), web_downloads.activeTotal());
}

/// 시험 전용 — 돌고 있는(`running`) 채 프로세스 없이 보낸 것을 outbox 에 쌓는다(`sentFrames` 로 본다).
var test_record_sends = false;

fn testSurfaces(gpa: std.mem.Allocator, ids: []const u64) !void {
    for (ids) |id| try surfaces.put(gpa, id, .{ .record = .{ .surface_id = id, .size = .{ .width = 300, .height = 200, .scale = 2 }, .hidden = false }, .created = true });
}

fn testTeardown(gpa: std.mem.Allocator) void {
    for (surfaces.values()) |*s| freeSurface(gpa, s);
    surfaces.deinit(gpa);
    surfaces = .empty;
    parked.deinit(gpa);
    parked = .empty;
    outbox_pending.clearAndFree(gpa);
    state = .off;
    test_record_sends = false;
    net_grant_count = 0; // W9d①
    body_grant_count = 0; // W9d②
    block_grant_count = 0; // W9d③
    mock_grant_count = 0; // W9d④
    browser_grant_count = 0;
    emu_grant_count = 0; // W9e①
    mock_budget = .{};
    mock_pump.deinit(gpa);
    net_full = true;
    // W9e②: trace 의 자리·결과 칸·답.
    dropTraceRun(gpa);
    dropKeptFor(gpa, 0, 0);
    trace_kept.clearAndFree(gpa);
    for (trace_answers.items) |x| gpa.free(x.json);
    trace_answers.clearAndFree(gpa);
    trace_redraw = 0;
    agent_outcomes = @splat(.{}); // 에이전트 권한 답의 끝
    agent_outcome_next = 0;
}

test "closing a tab that is still downloading hides it on about:blank and closes it once the downloads end (W10c)" {
    const gpa = std.testing.allocator;
    web_downloads.testReset();
    defer web_downloads.testReset();
    state = .starting; // 보낸 frame 을 outbox 에 쌓게(sidecar 없이)
    defer testTeardown(gpa);
    try testSurfaces(gpa, &.{ 7, 8 });
    try web_downloads.testAddActive(1, 7);
    destroy(gpa, 7);
    destroy(gpa, 8); // 받는 것이 없는 탭은 곧바로 닫는다
    var sent: [8]Message = undefined;
    var n = sentFrames(&sent);
    try std.testing.expectEqual(@as(usize, 4), n);
    try std.testing.expectEqual(@as(u64, 7), sent[0].set_focus.browser);
    try std.testing.expect(!sent[0].set_focus.value);
    try std.testing.expect(sent[1].set_hidden.browser == 7 and sent[1].set_hidden.value);
    try std.testing.expect(sent[2].navigate.browser == 7 and std.mem.eql(u8, sent[2].navigate.url, "about:blank"));
    try std.testing.expectEqual(@as(u64, 8), sent[3].destroy_browser);
    // 탭이 하나도 없어도 sidecar 를 내리지 않는다 — 내리면 받던 것이 끊긴다.
    try std.testing.expectEqual(@as(usize, 1), parkedCount());
    try std.testing.expectEqual(State.starting, state);
    try std.testing.expectEqual(@as(usize, 1), web_downloads.activeTotal());
    releaseParked(gpa, 0); // 아직 받는다 — 그대로
    try std.testing.expectEqual(@as(usize, 1), parkedCount());
    outbox_pending.clearRetainingCapacity();
    web_downloads.testFinish(1);
    releaseParked(gpa, 0);
    n = sentFrames(&sent);
    try std.testing.expect(n >= 1);
    try std.testing.expectEqual(@as(u64, 7), sent[0].destroy_browser);
    try std.testing.expectEqual(@as(usize, 0), parkedCount());
    try std.testing.expectEqual(State.off, state); // 마지막이었다 — sidecar 를 내렸다
}

test "a parked browser that gets another document is closed, and one that never reaches about:blank is closed after a while (W10c)" {
    const gpa = std.testing.allocator;
    web_downloads.testReset();
    defer web_downloads.testReset();
    state = .starting;
    defer testTeardown(gpa);
    try testSurfaces(gpa, &.{ 7, 8, 9, 10 });
    for ([_]u64{ 7, 8, 9 }, 1..) |id, key| try web_downloads.testAddActive(key, id);
    destroy(gpa, 7);
    destroy(gpa, 8);
    destroy(gpa, 9);
    try std.testing.expectEqual(@as(usize, 3), parkedCount());
    outbox_pending.clearRetainingCapacity();
    var sent: [8]Message = undefined;
    // 7: 감시를 켜기 전의 옛 페이지 알림은 본다 — 닫지 않는다. about:blank 가 열리면(첫 새 문서) 켠다.
    apply(gpa, .{ .url_changed = .{ .browser = 7, .url = "https://old.example/pushed" } }, 0);
    apply(gpa, .{ .page_started = 7 }, 0);
    apply(gpa, .{ .url_changed = .{ .browser = 7, .url = "about:blank" } }, 0);
    try std.testing.expectEqual(@as(usize, 3), parkedCount());
    try std.testing.expectEqual(@as(usize, 0), sentFrames(&sent));
    // 연 페이지가 쥔 팝업을 다른 주소로 보냈다 — 닫는다.
    apply(gpa, .{ .url_changed = .{ .browser = 7, .url = "https://evil.example/miner" } }, 0);
    try std.testing.expectEqual(@as(usize, 2), parkedCount());
    try std.testing.expectEqual(@as(usize, 1), sentFrames(&sent));
    try std.testing.expectEqual(@as(u64, 7), sent[0].destroy_browser);
    // 8: 주소 알림 없이(32 KiB 넘는 주소) 둘째 새 문서가 왔다 — 닫는다.
    apply(gpa, .{ .page_started = 8 }, 0);
    apply(gpa, .{ .page_started = 8 }, 0);
    try std.testing.expectEqual(@as(usize, 1), parkedCount());
    // 9: about:blank 가 열리지 않은 채 시한이 지났다 — 닫는다. 주차가 비고 탭(10)이 남았으니 sidecar 는 그대로.
    outbox_pending.clearRetainingCapacity();
    releaseParked(gpa, monotonicNow() + park_arm_wait_ms + 1);
    try std.testing.expectEqual(@as(usize, 0), parkedCount());
    try std.testing.expectEqual(@as(usize, 1), sentFrames(&sent));
    try std.testing.expectEqual(@as(u64, 9), sent[0].destroy_browser);
    try std.testing.expectEqual(State.starting, state);
    // 마지막 탭도 닫으면(받는 것 없음) sidecar 를 내린다. 감시가 비운 뒤 탭 없이 남은 경우도 `releaseParked` 가 내린다.
    destroy(gpa, 10);
    try std.testing.expectEqual(State.off, state);
}

test "parking answers what the page was waiting for, ends held rows, and a full park closes the oldest (W10c)" {
    const gpa = std.testing.allocator;
    web_downloads.testReset();
    defer web_downloads.testReset();
    state = .starting;
    defer testTeardown(gpa);
    try testSurfaces(gpa, &.{ 7, 6 });
    try web_downloads.testAddActive(1, 7);
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 3, .kind = .alert, .origin = "", .message = "a" } }, 0);
    apply(gpa, .{ .file_dialog = .{ .browser = 7, .request = 4, .mode = .open } }, 0);
    outbox_pending.clearRetainingCapacity();
    destroy(gpa, 7);
    var sent: [8]Message = undefined;
    const n = sentFrames(&sent);
    try std.testing.expectEqual(@as(usize, 5), n);
    try std.testing.expect(sent[0].dialog_reply.request == 3 and !sent[0].dialog_reply.accept); // alert — 취소
    try std.testing.expect(sent[1].file_dialog_reply.request == 4 and !sent[1].file_dialog_reply.accept);
    try std.testing.expectEqual(@as(u64, 7), sent[4].navigate.browser); // 그다음 주차
    // 보류만 남은 탭은 주차하지 않는다 — 보류는 끝나고(탭이 닫혀 멈춤) 브라우저는 닫힌다.
    try web_downloads.testAddRow(2, 6, .held);
    outbox_pending.clearRetainingCapacity();
    destroy(gpa, 6);
    try std.testing.expectEqual(@as(usize, 1), sentFrames(&sent));
    try std.testing.expectEqual(@as(u64, 6), sent[0].destroy_browser);
    try std.testing.expectEqual(web_downloads.State.tab_closed, web_downloads.testState(2).?);
    // 상한: 여덟이 차면 아홉째가 가장 오래된 것(7)을 닫는다.
    for (20..27) |id| {
        try testSurfaces(gpa, &.{id});
        try web_downloads.testAddActive(100 + id, id);
        destroy(gpa, id);
    }
    try std.testing.expectEqual(@as(usize, max_parked), parkedCount());
    try testSurfaces(gpa, &.{30});
    try web_downloads.testAddActive(130, 30);
    outbox_pending.clearRetainingCapacity();
    destroy(gpa, 30);
    try std.testing.expectEqual(@as(usize, max_parked), parkedCount());
    _ = sentFrames(&sent);
    try std.testing.expectEqual(@as(u64, 7), sent[0].destroy_browser);
}

test "when the watch closes the last parked browser and no tab is left, the sidecar goes too (W10c)" {
    const gpa = std.testing.allocator;
    web_downloads.testReset();
    defer web_downloads.testReset();
    state = .starting;
    defer testTeardown(gpa);
    try testSurfaces(gpa, &.{7});
    try web_downloads.testAddActive(1, 7);
    destroy(gpa, 7); // 마지막 탭 — 주차한다(sidecar 는 그대로)
    try std.testing.expectEqual(State.starting, state);
    apply(gpa, .{ .page_started = 7 }, 0);
    apply(gpa, .{ .page_started = 7 }, 0); // 둘째 문서 — 감시가 닫는다(`apply` 안에서는 내리지 않는다)
    try std.testing.expectEqual(@as(usize, 0), parkedCount());
    try std.testing.expectEqual(State.starting, state);
    releaseParked(gpa, monotonicNow()); // 다음 pump 끝 — 탭도 주차도 없다
    try std.testing.expectEqual(State.off, state);
}

test "a page that closes itself while downloading keeps its browser: the tab closes and parks, a parked or unknown one is handled (W10d)" {
    const gpa = std.testing.allocator;
    web_downloads.testReset();
    defer web_downloads.testReset();
    state = .starting;
    defer testTeardown(gpa);
    try testSurfaces(gpa, &.{ 7, 8, 9 });
    try web_downloads.testAddActive(1, 7);
    try web_downloads.testAddActive(2, 9);
    apply(gpa, .{ .page_close_kept = 7 }, 0);
    try std.testing.expect(takePageClosed(7)); // 창이 그 탭을 닫는다
    try std.testing.expect(browserLive(7)); // 브라우저는 살아 있다 — 닫힌 것으로 보지 않는다
    // 물은 닫기 중이었으면 그 닫기가 끝난 것이다.
    surfaces.getPtr(8).?.close_ask = .asking;
    apply(gpa, .{ .page_close_kept = 8 }, 0);
    try std.testing.expectEqual(CloseAskOutcome.closed, takeCloseAsk(8, 0));
    // 주차한 번호(연 페이지가 쥔 팝업을 닫았다)는 그대로 둔다 — 받기를 잇는다.
    destroy(gpa, 9);
    try std.testing.expectEqual(@as(usize, 1), parkedCount());
    outbox_pending.clearRetainingCapacity();
    apply(gpa, .{ .page_close_kept = 9 }, 0);
    try std.testing.expectEqual(@as(usize, 1), parkedCount());
    var sent: [4]Message = undefined;
    try std.testing.expectEqual(@as(usize, 0), sentFrames(&sent));
    // 모르는 번호(maru 가 이미 닫았다)는 닫으라고 한다.
    apply(gpa, .{ .page_close_kept = 42 }, 0);
    try std.testing.expectEqual(@as(usize, 1), sentFrames(&sent));
    try std.testing.expectEqual(@as(u64, 42), sent[0].destroy_browser);
}

test "losing the sidecar forgets parked browsers with their downloads (W10c)" {
    const gpa = std.testing.allocator;
    web_downloads.testReset();
    defer web_downloads.testReset();
    state = .starting;
    defer testTeardown(gpa);
    try testSurfaces(gpa, &.{7});
    try web_downloads.testAddActive(1, 7);
    destroy(gpa, 7);
    try std.testing.expectEqual(@as(usize, 1), parkedCount());
    forgetSidecar(gpa); // 죽었다 — 그 브라우저도 다운로드도 사라졌다(새 sidecar 에 옛 번호의 닫기를 보내지 않게)
    try std.testing.expectEqual(@as(usize, 0), parkedCount());
    try std.testing.expectEqual(@as(usize, 0), web_downloads.activeTotal());
}

test "a page-asked close of a downloading tab goes to about:blank and closes on the new document unless the user stays (W10c)" {
    const gpa = std.testing.allocator;
    web_downloads.testReset();
    defer web_downloads.testReset();
    state = .running; // 물을 수 있는 상태(보낼 프로세스는 없다 — 보낸 것은 outbox 에 쌓는다)
    test_record_sends = true;
    defer testTeardown(gpa);
    try testSurfaces(gpa, &.{7});
    try web_downloads.testAddActive(1, 7);
    // 처리기 없는 페이지 — 이동이 곧바로 새 문서를 연다.
    try std.testing.expect(askClose(gpa, 7, 0));
    try std.testing.expect(surfaces.getPtr(7).?.close_park);
    var sent: [4]Message = undefined;
    try std.testing.expectEqual(@as(usize, 1), sentFrames(&sent)); // 닫기(`close_asking`) 대신 about:blank 로
    try std.testing.expect(sent[0].navigate.browser == 7 and std.mem.eql(u8, sent[0].navigate.url, "about:blank"));
    outbox_pending.clearRetainingCapacity();
    try std.testing.expectEqual(CloseAskOutcome.waiting, takeCloseAsk(7, 10));
    apply(gpa, .{ .page_started = 7 }, 0);
    try std.testing.expectEqual(CloseAskOutcome.closed, takeCloseAsk(7, 10));
    // 떠나기 확인 — 머무르면 탭을 두고, 그 뒤의 새 문서(사용자가 다른 곳으로 감)는 닫기가 아니다.
    try std.testing.expect(askClose(gpa, 7, 0));
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 3, .kind = .before_unload, .origin = "", .message = "" } }, 0);
    const d = nextDialog(7).?;
    replyDialog(gpa, 7, d.token, false, "", false, .program);
    try std.testing.expectEqual(CloseAskOutcome.stayed, takeCloseAsk(7, 10));
    try std.testing.expect(!surfaces.getPtr(7).?.close_park);
    apply(gpa, .{ .page_started = 7 }, 0);
    try std.testing.expectEqual(CloseAskOutcome.none, takeCloseAsk(7, 10));
    // 떠나기를 고르면 새 문서가 닫는다.
    try std.testing.expect(askClose(gpa, 7, 0));
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 4, .kind = .before_unload, .origin = "", .message = "" } }, 0);
    replyDialog(gpa, 7, nextDialog(7).?.token, true, "", false, .program);
    try std.testing.expectEqual(CloseAskOutcome.waiting, takeCloseAsk(7, 10));
    apply(gpa, .{ .page_started = 7 }, 0);
    try std.testing.expectEqual(CloseAskOutcome.closed, takeCloseAsk(7, 10));
    // 받는 것이 없으면 예전처럼 페이지에 닫기를 묻는다.
    web_downloads.testFinish(1);
    outbox_pending.clearRetainingCapacity();
    try std.testing.expect(askClose(gpa, 7, 0));
    try std.testing.expect(!surfaces.getPtr(7).?.close_park);
    try std.testing.expectEqual(@as(usize, 1), sentFrames(&sent));
    try std.testing.expectEqual(@as(u64, 7), sent[0].close_asking);
    apply(gpa, .{ .page_started = 7 }, 0);
    try std.testing.expectEqual(CloseAskOutcome.waiting, takeCloseAsk(7, 10)); // 새 문서로는 닫지 않는다(`browser_closed` 를 기다린다)
}

test "a page-opened tab that only downloaded is closed, one with a document or a click is kept (W10c)" {
    const gpa = std.testing.allocator;
    web_downloads.testReset();
    defer web_downloads.testReset();
    state = .starting;
    defer testTeardown(gpa);
    try testSurfaces(gpa, &.{ 7, 8, 9, 10 });
    surfaces.getPtr(7).?.page_opened = true; // 페이지가 열고 곧바로 받았다
    surfaces.getPtr(8).?.page_opened = true;
    surfaces.getPtr(8).?.url = try gpa.dupe(u8, "https://a.example/landing"); // 문서가 있었다(「곧 받기가 시작됩니다」 쪽)
    surfaces.getPtr(7).?.url = try gpa.dupe(u8, "about:blank"); // 처음 만들 때의 빈 문서(새 문서 표지도 왔다)
    surfaces.getPtr(7).?.last_nav_ms = 5;
    surfaces.getPtr(9).?.page_opened = true;
    surfaces.getPtr(9).?.last_user_input_ms = 5; // 그 탭에서 눌렀다(document.write 로 쓴 팝업 등)
    // 10 — 사용자가 연 탭(주소창에 친 파일 주소)
    web_downloads.setAsk(true); // 사용자 동작 없는 행은 보류 — 시험이 `~/Downloads` 에 경로를 만들지 않게
    for ([_]u64{ 7, 8, 9, 10 }, 1..) |id, dl| apply(gpa, .{ .download_begin = .{ .browser = id, .download = @intCast(dl), .url = "https://a.example/f", .name = "f.txt", .mime = "text/plain", .total = 10 } }, 0);
    try std.testing.expect(takeDownloadBlank(7));
    try std.testing.expect(!takeDownloadBlank(7)); // 한 번
    // 「매번 묻기」에서 누른 다운로드 — 저장 창이 뜰 때(맡을 때)까지 탭을 닫지 않는다(그 탭이 저장 창을 띄운다).
    try testSurfaces(gpa, &.{11});
    const s11 = surfaces.getPtr(11).?;
    s11.page_opened = true;
    s11.download_gesture_ms = monotonicNow(); // 연 탭의 누름을 물려받았다
    apply(gpa, .{ .download_begin = .{ .browser = 11, .download = 9, .url = "https://a.example/f", .name = "g.txt", .mime = "text/plain", .total = 10 } }, 0);
    try std.testing.expectEqual(web_downloads.State.asking, web_downloads.at(web_downloads.count() - 1).?.state);
    try std.testing.expect(!takeDownloadBlank(11));
    try std.testing.expect(web_downloads.claimAskFor(11) != null);
    try std.testing.expect(takeDownloadBlank(11));
    // 미루는 사이 사용자가 그 탭을 썼다 — 닫지 않는다(3 회차).
    try testSurfaces(gpa, &.{12});
    const s12 = surfaces.getPtr(12).?;
    s12.page_opened = true;
    s12.download_gesture_ms = monotonicNow();
    apply(gpa, .{ .download_begin = .{ .browser = 12, .download = 10, .url = "https://a.example/f", .name = "h.txt", .mime = "text/plain", .total = 10 } }, 0);
    try std.testing.expect(!takeDownloadBlank(12)); // 저장 창을 기다린다
    surfaces.getPtr(12).?.last_user_input_ms = monotonicNow();
    _ = web_downloads.claimAskFor(12);
    try std.testing.expect(!takeDownloadBlank(12));
    try std.testing.expect(!takeDownloadBlank(8));
    try std.testing.expect(!takeDownloadBlank(9));
    try std.testing.expect(!takeDownloadBlank(10));
    // `open_tab` 의 새 탭은 기록이 생길 때 표지를 받는다.
    notePageOpened(42);
    try std.testing.expect(takePageOpened(42));
    try std.testing.expect(!takePageOpened(42));
}

test "ask mode: a clicked download asks, one per tab, the rest are held, and the list's take asks again (W10b)" {
    const gpa = std.testing.allocator;
    web_downloads.testReset();
    defer web_downloads.testReset();
    state = .starting;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        outbox_pending.clearAndFree(gpa);
        state = .off;
    }
    try surfaces.put(gpa, 7, .{ .record = .{ .surface_id = 7, .size = .{ .width = 300, .height = 200, .scale = 2 }, .hidden = false }, .created = true });
    try surfaces.put(gpa, 8, .{ .record = .{ .surface_id = 8, .size = .{ .width = 300, .height = 200, .scale = 2 }, .hidden = false }, .created = true });
    web_downloads.setAsk(true);
    const now = monotonicNow();
    surfaces.getPtr(7).?.last_user_input_ms = now; // 탭 7 에서 눌렀다, 탭 8 은 손대지 않았다
    var surface: u64 = 0;
    const show_before = web_downloads.showRequest(&surface);
    apply(gpa, .{ .download_begin = .{ .browser = 7, .download = 1, .url = "https://a.example/x", .name = "a.txt", .mime = "text/plain", .total = 10 } }, now);
    apply(gpa, .{ .download_begin = .{ .browser = 7, .download = 2, .url = "https://a.example/y", .name = "b.txt", .mime = "text/plain", .total = 10 } }, now);
    apply(gpa, .{ .download_begin = .{ .browser = 8, .download = 3, .url = "https://b.example/z", .name = "c.txt", .mime = "text/plain", .total = 10 } }, now);
    try std.testing.expectEqual(@as(usize, 3), web_downloads.count());
    try std.testing.expectEqual(web_downloads.State.asking, web_downloads.at(0).?.state); // 누른 것 — 묻는다
    try std.testing.expectEqual(web_downloads.State.held, web_downloads.at(1).?.state); // 그 탭에 이미 묻는 것이 있다 — 보류
    try std.testing.expectEqual(web_downloads.State.held, web_downloads.at(2).?.state); // 사용자 동작 없음 — 보통 파일도 보류
    // 묻는 행은 목록 창을 내지 않는다 — 보류 둘만큼만 올랐다.
    try std.testing.expectEqual(show_before +% 2, web_downloads.showRequest(&surface));
    // 목록의 받기는 묻기로(시각은 새로), 묻는 행의 취소는 받지 않음.
    try std.testing.expect(web_downloads.act(web_downloads.at(2).?.key, .accept));
    try std.testing.expectEqual(web_downloads.State.asking, web_downloads.at(2).?.state);
    try std.testing.expectEqual(@as(i64, 0), web_downloads.at(2).?.ask_since_ms);
    try std.testing.expect(web_downloads.act(web_downloads.at(0).?.key, .cancel));
    try std.testing.expectEqual(web_downloads.State.canceled, web_downloads.at(0).?.state);
}

test "a click counts as the user starting a download only until the page moves on (W10a)" {
    const gpa = std.testing.allocator;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        outbox_pending.clearAndFree(gpa);
    }
    try surfaces.put(gpa, 7, .{ .record = .{ .surface_id = 7, .size = .{ .width = 300, .height = 200, .scale = 2 }, .hidden = false }, .created = true });
    const now = monotonicNow();
    try std.testing.expect(!recentUserInput(7, 3000, now)); // 손대지 않았다
    surfaces.getPtr(7).?.last_user_input_ms = now;
    try std.testing.expect(recentUserInput(7, 3000, now + 10));
    try std.testing.expect(!recentUserInput(7, 3000, now + 3001)); // 창 밖
    // 같은 문서 안의 주소 바꾸기(pushState)는 이동이 아니다 — 누른 뒤 라우터가 주소를 바꾸고 받는 흔한 길.
    apply(gpa, .{ .url_changed = .{ .browser = 7, .url = "https://example.test/next" } }, 0);
    try std.testing.expect(recentUserInput(7, 3000, now + 10));
    // 누른 링크가 다른 문서를 열었다 — 그 문서가 시작한 다운로드는 사용자 동작이 아니다.
    apply(gpa, .{ .page_started = 7 }, 0);
    try std.testing.expect(!recentUserInput(7, 3000, monotonicNow()));
    surfaces.getPtr(7).?.last_user_input_ms = monotonicNow() + 1; // 새 페이지에서 다시 눌렀다
    try std.testing.expect(recentUserInput(7, 3000, monotonicNow() + 1));
    // 주소창에 친 주소는 다운로드의 사용자 동작이다(문서를 열면 `page_started` 가 지운다) — 제안 목록 막음의 입력 시각은 그대로다.
    // 페이지가 연 탭이어도 이제 사용자의 탭이다(W10c — 빈 다운로드 탭으로 닫지 않는다).
    surfaces.getPtr(7).?.page_opened = true;
    // (시각은 정해 둔다 — 같은 밀리초 안의 순서에 기대지 않게.)
    const s7 = surfaces.getPtr(7).?;
    s7.last_user_input_ms = 100;
    s7.last_nav_ms = 200;
    noteUserNavigation(7);
    try std.testing.expect(recentUserInput(7, 3000, monotonicNow()));
    try std.testing.expect(!surfaces.getPtr(7).?.page_opened);
    try std.testing.expectEqual(@as(i64, 100), s7.last_user_input_ms);
    s7.last_nav_ms = monotonicNow() + 5; // 친 주소가 문서를 열었다(그 뒤)
    try std.testing.expect(!recentUserInput(7, 3000, monotonicNow() + 5));
    try std.testing.expect(!recentUserInput(8, 3000, now)); // 모르는 탭
}

// 사용자 결정 2026-11-17 「실행 파일 다운로드 보류 없애기」: 에이전트가 몬 다운로드(에이전트 탭이거나 에이전트의 최근 동작)는 실행 파일이어도
// 보류하지 않는다. 이 시험은 실제 `apply(download_begin)` → `web_downloads.onBegin` 길로 갈래마다 처음 상태를 본다(순수 판정은
// `web_osr_download.zig` 가 따로 잰다 — 여기서는 그 판정이 **그 자리에서 그 값으로** 불리는지). 경로는 시험 폴더에만 만든다.
test "에이전트가 몬 실행 파일 다운로드는 받는다 — 에이전트 탭·에이전트 동작(새 문서 전까지)·그것을 이어 받은 팝업, 아무도 몰지 않은 것은 보류(2026-11-17)" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer w9b3r3Cleanup(gpa);
    web_downloads.testReset();
    defer web_downloads.testReset();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [1024]u8 = undefined;
    web_downloads.test_downloads_dir = dir_buf[0..try tmp.dir.realPath(std.testing.io, &dir_buf)];
    defer web_downloads.test_downloads_dir = null;
    const saved_known = web_downloads.agent_tab_known;
    defer web_downloads.agent_tab_known = saved_known;
    web_downloads.agent_tab_known = null;
    try testSurfaces(gpa, &.{ 7, 8, 9 });
    const Begin = struct {
        var next: u32 = 1;
        fn on(g: std.mem.Allocator, browser: u64, name: []const u8) web_downloads.State {
            const n = next;
            next += 1;
            apply(g, .{ .download_begin = .{ .browser = browser, .download = n, .url = "https://a.example/f", .name = name, .mime = "application/octet-stream", .total = 4 } }, 0);
            return web_downloads.at(web_downloads.count() - 1).?.state;
        }
    };
    // 아무도 몰지 않은 실행 파일 — 보류(전과 같다). 보통 파일은 받는다.
    try std.testing.expect(!recentAgentInput(7, 3000, monotonicNow()));
    try std.testing.expectEqual(web_downloads.State.held, Begin.on(gpa, 7, "a.command"));
    try std.testing.expectEqual(web_downloads.State.preparing, Begin.on(gpa, 7, "a.txt"));
    // 에이전트가 그 탭을 움직였다(누름·이동·스크립트 — `noteAgentInput`) — 실행 파일도 받는다.
    noteAgentInput(7);
    try std.testing.expect(recentAgentInput(7, 3000, monotonicNow()));
    try std.testing.expectEqual(web_downloads.State.preparing, Begin.on(gpa, 7, "b.command"));
    // 목록 창 — 에이전트가 받은 실행 파일은 사람에게 보인다(예전의 보류처럼).
    var shown_surface: u64 = 0;
    const shown_before = web_downloads.showRequest(&shown_surface);
    try std.testing.expectEqual(web_downloads.State.preparing, Begin.on(gpa, 7, "c.pkg"));
    try std.testing.expectEqual(shown_before +% 1, web_downloads.showRequest(&shown_surface));
    try std.testing.expectEqual(@as(u64, 7), shown_surface);
    // 같은 문서 안의 주소 바꾸기는 이동이 아니다.
    apply(gpa, .{ .url_changed = .{ .browser = 7, .url = "https://a.example/next" } }, 0);
    try std.testing.expect(recentAgentInput(7, 3000, monotonicNow()));
    // 창 밖 — 오래된 동작은 몬 것이 아니다.
    try std.testing.expect(!recentAgentInput(7, 3000, monotonicNow() + 3001));
    // …실제 다운로드 길에서도(부르는 자리가 3 초 창을 넘긴다 — 적대 검증 변이 L4-5: 그 자리에 1 시간을 넘겨도 초록이었다). 새 문서 없이 3.5 초 전의
    // 에이전트 동작은 몬 것이 아니다 — 보류.
    const fresh_agent_ms = surfaces.getPtr(7).?.agent_input_ms;
    surfaces.getPtr(7).?.agent_input_ms = monotonicNow() - 3_500;
    try std.testing.expectEqual(web_downloads.State.held, Begin.on(gpa, 7, "stale.command"));
    surfaces.getPtr(7).?.agent_input_ms = fresh_agent_ms;
    // 에이전트가 연 문서가 스스로 받는 것은 그 동작의 다운로드가 아니다(사람과 같은 규칙) — 사용자 탭이면 보류.
    apply(gpa, .{ .page_started = 7 }, 0);
    try std.testing.expect(!recentAgentInput(7, 3000, monotonicNow()));
    try std.testing.expectEqual(web_downloads.State.held, Begin.on(gpa, 7, "d.command"));
    // 에이전트 탭(◈ — 표가 출처, 콜백)이면 페이지가 스스로 받은 것도 받는다. 표에 없는 탭은 그대로 보류.
    const Known = struct {
        fn f(tab: u64) bool {
            return tab == 8;
        }
    };
    web_downloads.agent_tab_known = Known.f;
    try std.testing.expectEqual(web_downloads.State.preparing, Begin.on(gpa, 8, "e.command"));
    try std.testing.expectEqual(web_downloads.State.held, Begin.on(gpa, 9, "f.command"));
    // 묻기를 켰으면 에이전트가 몬 것도 사람의 것처럼 묻는다(사용자 결정 2026-11-17 「저장 창 띄우기」) — 같은 탭의 둘째는 보류(한 탭에 하나씩),
    // 아무도 몰지 않은 탭은 보류. 묻는 행은 곧바로 목록 창을 내지 않고, 그 탭을 보이는 창이 맡지 않으면 1 초 뒤 `nudgeAsking` 이 낸다(숨은 에이전트
    // 탭의 길 — 목록의 「저장할 곳 고르기」). 그 탭을 보이는 창은 `claimAskFor` 로 맡아 저장 창을 띄운다.
    web_downloads.setAsk(true);
    const before_ask = web_downloads.showRequest(&shown_surface);
    try std.testing.expectEqual(web_downloads.State.asking, Begin.on(gpa, 8, "g.command"));
    const asking_key = web_downloads.at(web_downloads.count() - 1).?.key;
    try std.testing.expectEqual(before_ask, web_downloads.showRequest(&shown_surface)); // 곧바로는 내지 않는다
    try std.testing.expectEqual(web_downloads.State.held, Begin.on(gpa, 8, "g2.command"));
    try std.testing.expectEqual(web_downloads.State.held, Begin.on(gpa, 9, "g3.command"));
    const t_ask = monotonicNow();
    web_downloads.nudgeAsking(t_ask); // 묻기 시작 시각을 적는다
    const after_held = web_downloads.showRequest(&shown_surface);
    web_downloads.nudgeAsking(t_ask + 999);
    try std.testing.expectEqual(after_held, web_downloads.showRequest(&shown_surface));
    web_downloads.nudgeAsking(t_ask + 1000); // 아무 창도 맡지 않았다 — 목록 창
    try std.testing.expectEqual(after_held +% 1, web_downloads.showRequest(&shown_surface));
    try std.testing.expectEqual(@as(u64, 8), shown_surface);
    const claimed = web_downloads.claimAskFor(8) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(asking_key, claimed.key);
    try std.testing.expect(web_downloads.claimAskFor(8) == null); // 한 번만 맡는다
    web_downloads.setAsk(false);
    // 에이전트의 누름이 연 팝업 — 연 탭의 **유효한** 에이전트 시각을 물려받는다(표에 붙기 전에 다운로드가 와도).
    noteAgentInput(9);
    surfaces.getPtr(9).?.agent_new_tab_credits.grant(monotonicNow());
    reservePopupId(gpa, 200);
    applyD(gpa, .{ .popup_created = .{ .opener = 9, .browser = 200, .placement = .foreground, .url = "https://a.example/dl" } });
    try std.testing.expect(surfaces.getPtr(200) != null);
    try std.testing.expect(recentAgentInput(200, 3000, monotonicNow()));
    try std.testing.expectEqual(web_downloads.State.preparing, Begin.on(gpa, 200, "h.command"));
    // 연 탭의 동작이 이미 새 문서로 무효면 물려주지 않는다.
    apply(gpa, .{ .page_started = 9 }, 0);
    surfaces.getPtr(9).?.agent_new_tab_credits.grant(monotonicNow());
    reservePopupId(gpa, 201);
    applyD(gpa, .{ .popup_created = .{ .opener = 9, .browser = 201, .placement = .foreground, .url = "https://a.example/dl" } });
    try std.testing.expect(surfaces.getPtr(201) != null);
    try std.testing.expect(!recentAgentInput(201, 3000, monotonicNow()));
    try std.testing.expectEqual(web_downloads.State.held, Begin.on(gpa, 201, "i.command"));
    try std.testing.expect(!recentAgentInput(4242, 3000, monotonicNow())); // 모르는 탭
    // 작업 스레드가 시험 폴더에 임시 파일을 다 만들 때까지(폴더를 지우기 전에) 기다린다.
    var waited: usize = 0;
    while (waited < 300) : (waited += 1) {
        web_downloads.reapPrepared();
        var busy = false;
        for (0..web_downloads.count()) |i| busy = busy or web_downloads.at(i).?.state == .preparing;
        if (!busy) break;
        const ts: std.c.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
        _ = std.c.nanosleep(&ts, null);
    }
    for (0..web_downloads.count()) |i| try std.testing.expect(web_downloads.at(i).?.state != .preparing);
}

test "datalist is owned per surface, replaced by a newer list, closed only by its own list, picked once (W6m②)" {
    const gpa = std.testing.allocator;
    // `.starting` — 보내는 것이 outbox 에 남아 frame 으로 본다.
    state = .starting;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        outbox_pending.clearAndFree(gpa);
        state = .off;
    }
    try surfaces.put(gpa, 7, .{ .record = .{ .surface_id = 7, .size = .{ .width = 300, .height = 200, .scale = 2 }, .hidden = false }, .created = true });
    const items = "\x00\x05apple\x00\x00";
    // 사용자가 손대지 않은 탭의 목록은 받지 않는다(적대 검증 4 차).
    apply(gpa, .{ .datalist_show = .{ .browser = 7, .list = 2, .field = .{ .x = 0, .y = 0, .width = 300, .height = 40 }, .count = 1, .items = items } }, 0);
    try std.testing.expect(datalist(7) == null);
    surfaces.getPtr(7).?.last_user_input_ms = monotonicNow();
    apply(gpa, .{ .datalist_show = .{ .browser = 7, .list = 3, .field = .{ .x = 0, .y = 0, .width = 300, .height = 40 }, .count = 1, .items = items } }, 0);
    const first = datalist(7).?;
    try std.testing.expectEqual(@as(u32, 3), first.d.list);
    const gen = first.generation;
    apply(gpa, .{ .datalist_show = .{ .browser = 7, .list = 4, .field = .{ .x = 0, .y = 0, .width = 300, .height = 40 }, .count = 1, .items = items } }, 0);
    try std.testing.expectEqual(@as(u32, 4), datalist(7).?.d.list);
    try std.testing.expect(datalist(7).?.generation != gen);
    // 옛 목록의 닫기는 지금 목록을 닫지 않는다.
    apply(gpa, .{ .datalist_hide = .{ .browser = 7, .list = 3 } }, 0);
    try std.testing.expect(datalist(7) != null);
    // 옛 번호·범위 밖 고르기는 보내지 않는다, 맞는 고르기는 한 번만.
    try std.testing.expect(!datalistPick(gpa, 7, 3, 0));
    try std.testing.expect(!datalistPick(gpa, 7, 4, 1));
    try std.testing.expect(datalistPick(gpa, 7, 4, 0));
    try std.testing.expect(datalist(7) == null);
    var frames: [8]Message = undefined;
    const sent = frames[0..sentFrames(&frames)];
    try std.testing.expectEqual(@as(usize, 1), sent.len);
    try std.testing.expectEqual(@as(u32, 4), sent[0].datalist_pick.list);
    try std.testing.expectEqual(@as(u16, 0), sent[0].datalist_pick.index);
    try std.testing.expect(!datalistPick(gpa, 7, 4, 0));
    // 렌더러가 죽으면 닫힌다, 0 번 닫기는 어느 목록이든.
    apply(gpa, .{ .datalist_show = .{ .browser = 7, .list = 5, .field = .{ .x = 0, .y = 0, .width = 300, .height = 40 }, .count = 1, .items = items } }, 0);
    apply(gpa, .{ .renderer_gone = .{ .browser = 7, .reason = .crashed } }, 0);
    try std.testing.expect(datalist(7) == null);
    apply(gpa, .{ .datalist_show = .{ .browser = 7, .list = 6, .field = .{ .x = 0, .y = 0, .width = 300, .height = 40 }, .count = 1, .items = items } }, 0);
    apply(gpa, .{ .datalist_hide = .{ .browser = 7, .list = 0 } }, 0);
    try std.testing.expect(datalist(7) == null);
}

test "a page click inside the datalist field keeps the list, outside closes it (W6m②)" {
    const r: ws.message.Rect = .{ .x = 10, .y = 20, .width = 100, .height = 30 };
    try std.testing.expect(pointInRect(.{ .x = 10, .y = 20 }, r));
    try std.testing.expect(pointInRect(.{ .x = 109, .y = 49 }, r));
    try std.testing.expect(!pointInRect(.{ .x = 110, .y = 20 }, r));
    try std.testing.expect(!pointInRect(.{ .x = 10, .y = 50 }, r));
    try std.testing.expect(!pointInRect(.{ .x = 9, .y = 30 }, r));
}

test "tooltip text is owned per surface, cleared by an empty text, and each change bumps the generation (W6b)" {
    const gpa = std.testing.allocator;
    var s: Surface = .{ .record = .{ .surface_id = 1, .size = .{ .width = 10, .height = 10, .scale = 1 }, .hidden = false } };
    var source = "A tip\nline2".*;
    setTooltip(gpa, &s, &source);
    source[0] = 'X'; // 받은 글은 복사해 둔다(디코더 버퍼는 다음 frame 에 덮인다)
    try std.testing.expectEqualStrings("A tip\nline2", s.tooltip_text.?);
    try std.testing.expectEqual(@as(u32, 1), s.tooltip_generation);
    setTooltip(gpa, &s, "B");
    try std.testing.expectEqualStrings("B", s.tooltip_text.?);
    setTooltip(gpa, &s, ""); // 빈 글이면 없앤다(렌더러 죽음·sidecar 잃음·브라우저 닫힘도 이 길)
    try std.testing.expect(s.tooltip_text == null);
    try std.testing.expectEqual(@as(u32, 3), s.tooltip_generation);
    setTooltip(gpa, &s, "C");
    if (s.tooltip_text) |t| gpa.free(t); // 테스트 할당자가 새는 것을 잡는다(freeSurface 의 해제와 같은 몫)
}

test "engine decision: what a person picks is kept; auto takes Chromium when it can work here and WebKit quietly when it cannot" {
    const dir = "/opt/homebrew/opt/maru-chromium/libexec";
    // 개발용 환경변수는 무엇보다 먼저다.
    for ([_]Engine{ .auto, .webkit, .chromium }) |want| {
        const d = decideFrom(want, .{ .env_dir = "/dev/build", .os_supported = false, .assistive = true, .fits = false });
        try std.testing.expect(d.chromium and d.reason == .dev_build);
        try std.testing.expectEqualStrings("/dev/build", d.dir.?);
    }
    const Row = struct { want: Engine, facts: Facts, reason: Reason, chromium: bool = false };
    for ([_]Row{
        .{ .want = .webkit, .facts = .{ .installed_dir = dir }, .reason = .chosen },
        .{ .want = .chromium, .facts = .{ .installed_dir = dir }, .reason = .chosen, .chromium = true },
        .{ .want = .chromium, .facts = .{ .installed_dir = dir, .assistive = true }, .reason = .chosen, .chromium = true }, // 고른 것은 보조 기능보다 먼저다
        .{ .want = .chromium, .facts = .{ .installed_dir = dir, .fits = false }, .reason = .chosen, .chromium = true }, // 띄울 때 버전 안내가 뜬다
        .{ .want = .chromium, .facts = .{}, .reason = .not_installed },
        // 설치가 있어도(손으로 옮긴 것) 낮은 macOS 면 쓰지 않는다 — formula 와 같은 경계.
        .{ .want = .chromium, .facts = .{ .installed_dir = dir, .os_supported = false }, .reason = .os_too_old },
        .{ .want = .auto, .facts = .{ .installed_dir = dir }, .reason = .installed, .chromium = true },
        .{ .want = .auto, .facts = .{}, .reason = .not_installed },
        .{ .want = .auto, .facts = .{ .installed_dir = dir, .os_supported = false }, .reason = .os_too_old },
        .{ .want = .auto, .facts = .{ .installed_dir = dir, .assistive = true }, .reason = .assistive },
        .{ .want = .auto, .facts = .{ .assistive = true }, .reason = .assistive }, // 설치가 없어도 까닭은 보조 기능이다 — 설치를 권하지 않는다
        .{ .want = .auto, .facts = .{ .installed_dir = dir, .fits = false }, .reason = .mismatch },
    }) |row| {
        const d = decideFrom(row.want, row.facts);
        try std.testing.expect(d.chromium == row.chromium and d.reason == row.reason and (d.dir != null) == row.chromium);
    }
}

test "engine decision: below macOS 13 is told by the version alone" {
    for ([_][]const u8{ "11.7.10", "12.7.6", "12", "10.15.7" }) |old| try std.testing.expect(!osVersionSupported(old));
    for ([_][]const u8{ "13.0", "13.7.8", "14.6.1", "15.5", "26.1", "", "x.y", "999999999999.1" }) |ok| try std.testing.expect(osVersionSupported(ok));
}

test "W9d② 재검증 9 차: a hardened (release) build does not pass the sidecar's test and diagnostic env vars to the host" {
    const gpa = std.testing.allocator;
    const env = [_:null]?[*:0]const u8{ "HOME=/Users/x", "MARU_WEB_TEST_SW_LOSE=lose1", "MARU_WEB_TEST_BODY_LOG=1", "MARU_WEB_SW_CDP=0", "MARU_WEB_SW_CDPX=1", "MARU_WEB_OSR_DIR=/dev", "PATH=/usr/bin", "MARU_WEB_TESTX=1" };
    var list: std.ArrayList(?[*:0]const u8) = .empty;
    defer list.deinit(gpa);
    const out = (try hostEnv(gpa, &list, &env)).?;
    var kept: std.ArrayList([]const u8) = .empty;
    defer kept.deinit(gpa);
    var i: usize = 0;
    while (out[i]) |e| : (i += 1) try kept.append(gpa, std.mem.span(e));
    // 재검증 13 차(LOW-H1): 앞머리 `MARU_WEB_SW_` 전부를 빼므로 `MARU_WEB_SW_CDPX` 도 빠진다(9 차는 `MARU_WEB_SW_CDP=` 이름 하나였다).
    try std.testing.expectEqual(@as(usize, 4), kept.items.len);
    try std.testing.expectEqualStrings("HOME=/Users/x", kept.items[0]);
    try std.testing.expectEqualStrings("MARU_WEB_OSR_DIR=/dev", kept.items[1]);
    try std.testing.expectEqualStrings("PATH=/usr/bin", kept.items[2]);
    try std.testing.expectEqualStrings("MARU_WEB_TESTX=1", kept.items[3]);
}

test "W9d② 재검증 13 차(LOW-H1): a hardened (release) build drops every env knob the sidecar reads — the 12th-revision MARU_WEB_SW_* knobs and any name found in the sidecar sources" {
    const gpa = std.testing.allocator;
    // 12 차 손잡이 넷(검증 v20r-B 14 회차의 재현 — 9 차 규칙은 넷을 모두 넘겼다)과 그 밖의 앞머리 아래 이름.
    const env = [_:null]?[*:0]const u8{ "HOME=/Users/x", "MARU_WEB_SW_WAIT=0", "MARU_WEB_SW_WAIT_FILTER=sw", "MARU_WEB_SW_WAIT_STOPDETACH=0", "MARU_WEB_SW_KEEP=0", "MARU_WEB_SW_FUTURE_KNOB=1", "PATH=/usr/bin" };
    var list: std.ArrayList(?[*:0]const u8) = .empty;
    defer list.deinit(gpa);
    const out = (try hostEnv(gpa, &list, &env)).?;
    var kept: std.ArrayList([]const u8) = .empty;
    defer kept.deinit(gpa);
    var i: usize = 0;
    while (out[i]) |e| : (i += 1) try kept.append(gpa, std.mem.span(e));
    try std.testing.expectEqual(@as(usize, 2), kept.items.len);
    try std.testing.expectEqualStrings("HOME=/Users/x", kept.items[0]);
    try std.testing.expectEqualStrings("PATH=/usr/bin", kept.items[1]);
    // sidecar 소스가 `getenv("…")` 로 읽는 이름은 모두 릴리스 판에서 빠져야 한다 — 이름을 목록에 더하는 것을 잊어도(12 차의 꼴) 여기서 걸린다.
    // 효과로 본다: 그 이름의 `NAME=1` 을 `hostEnv` 에 넣어 남지 않는지(이름을 하나도 못 찾으면 실패 — 조용히 지나가지 않게).
    const sources = [_][]const u8{
        @embedFile("web_sidecar/net_body.zig"),
        @embedFile("web_sidecar/browsers.zig"),
        @embedFile("web_sidecar/new_tab.zig"),
        @embedFile("web_sidecar/context_menu.zig"),
        @embedFile("web_sidecar/devtools.zig"),
        @embedFile("web_sidecar/blocking.zig"), // W9d③ — `MARU_WEB_TEST_BLOCK_LOG`(판정자의 막기 사건 줄), W9d④ — `MARU_WEB_TEST_MOCK_LOG`(몸짓·예외 줄)
        @embedFile("web_sidecar/mocking.zig"), // W9d④ — `MARU_WEB_TEST_MOCK_LOG`·`MARU_WEB_TEST_MOCK_INJECT_SET_COOKIE`(판정자의 쿠키 필터 훅)
        @embedFile("web_sidecar/emulation.zig"), // W9e① — `MARU_WEB_TEST_EMU_LOG`(판정자의 흉내 CDP·사이트 갈림 줄)
        @embedFile("web_sidecar/permissions.zig"), // W9e① — `MARU_WEB_TEST_EMU_LOG`(위치 대신 허용·되돌림 줄)
        @embedFile("web_sidecar/tracing.zig"), // W9e② — `MARU_WEB_TEST_TRACE_LOG`(판정자의 trace CDP·답·사건 줄)
    };
    var names: usize = 0;
    for (sources) |src| {
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, src, at, "getenv(\"")) |k| {
            const name_at = k + "getenv(\"".len;
            const name_end = std.mem.indexOfScalarPos(u8, src, name_at, '"') orelse break;
            at = name_end;
            const name = src[name_at..name_end];
            if (!std.mem.startsWith(u8, name, "MARU_")) continue;
            names += 1;
            var buf: [128]u8 = undefined;
            const entry = try std.fmt.bufPrintSentinel(&buf, "{s}=1", .{name}, 0);
            const one = [_:null]?[*:0]const u8{entry.ptr};
            var l2: std.ArrayList(?[*:0]const u8) = .empty;
            defer l2.deinit(gpa);
            const o2 = (try hostEnv(gpa, &l2, &one)).?;
            if (o2[0] != null) {
                std.debug.print("sidecar env knob passed to the release host: {s}\n", .{name});
                return error.TestUnexpectedResult;
            }
        }
    }
    // 오늘 이 열 파일이 `getenv` 로 읽는 자리는 스물여섯이다(이름 열아홉 — `MARU_WEB_TEST_CPU_PAINT` 가 두 곳, W9d③ 의 `MARU_WEB_TEST_BLOCK_LOG` 가
    // 네 곳, W9d④ 의 `MARU_WEB_TEST_MOCK_LOG` 가 두 곳(blocking·mocking)과 `MARU_WEB_TEST_MOCK_INJECT_SET_COOKIE` 한 곳, W9e① 의 `MARU_WEB_TEST_EMU_LOG`
    // 가 세 곳(emulation 하나·permissions 둘), W9e② 의 `MARU_WEB_TEST_TRACE_LOG` 가 한 곳(tracing); 제품 코드에서 `getenv` 를 부르는 sidecar 파일은 이 열뿐 — 나머지 `getenv` 는 시험 블록의 퍼즈
    // 손잡이). 줄면 훑기가 소스를 못 읽은 것이다.
    try std.testing.expect(names >= 26);
}

test "a hardened (release) build ignores the development env overrides" {
    const allocator = std.testing.allocator;
    const Saved = struct {
        name: [:0]const u8,
        value: ?[:0]u8,
    };
    var saved = [_]Saved{ .{ .name = "MARU_WEB_OSR_DIR", .value = null }, .{ .name = "HOMEBREW_PREFIX", .value = null } };
    for (&saved) |*e| e.value = if (std.c.getenv(e.name)) |v| try allocator.dupeSentinel(u8, std.mem.span(v), 0) else null;
    defer for (saved) |e| {
        if (e.value) |v| {
            _ = setenv(e.name, v, 1);
            allocator.free(v);
        } else _ = unsetenv(e.name);
    };
    // 가짜 prefix 에 실행 파일이 있는 설치(모양만 — 검사는 `start` 에서).
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_base = if (std.c.getenv("TMPDIR")) |t| std.mem.trimEnd(u8, std.mem.span(t), "/") else "/tmp";
    const template = try std.fmt.bufPrintSentinel(&tmp_buf, "{s}/maru-prefix-{d}-XXXXXX", .{ if (tmp_base.len > 0 and tmp_base[0] == '/') tmp_base else "/tmp", std.c.getpid() }, 0);
    const made = std.mem.span(mkdtemp(template.ptr) orelse return error.NoTemp);
    defer {
        var rm_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.fmt.bufPrintSentinel(&rm_buf, "{s}/opt/maru-chromium/libexec/maru-web-host", .{made}, 0)) |f| _ = std.c.unlink(f) else |_| {}
        for ([_][]const u8{ "/opt/maru-chromium/libexec", "/opt/maru-chromium", "/opt", "" }) |rel| {
            if (std.fmt.bufPrintSentinel(&rm_buf, "{s}{s}", .{ made, rel }, 0)) |d| _ = std.c.rmdir(d) else |_| {}
        }
    }
    var host_buf: [std.fs.max_path_bytes]u8 = undefined;
    const libexec = try std.fmt.bufPrint(&host_buf, "{s}/opt/maru-chromium/libexec", .{made});
    try std.testing.expect(mkdirs(libexec));
    var host_z_buf: [std.fs.max_path_bytes]u8 = undefined;
    const host = try std.fmt.bufPrintSentinel(&host_z_buf, "{s}/maru-web-host", .{libexec}, 0);
    const fd = std.c.open(host, .{ .ACCMODE = .WRONLY, .CREAT = true }, @as(std.c.mode_t, 0o755));
    try std.testing.expect(fd >= 0);
    _ = std.c.close(fd);
    const made_z = try allocator.dupeSentinel(u8, made, 0);
    defer allocator.free(made_z);
    try std.testing.expectEqual(@as(c_int, 0), setenv("MARU_WEB_OSR_DIR", "/dev/build", 1));
    try std.testing.expectEqual(@as(c_int, 0), setenv("HOMEBREW_PREFIX", made_z, 1));
    try std.testing.expectEqualStrings("/dev/build", envDirFor(false).?);
    try std.testing.expect(envDirFor(true) == null);
    try std.testing.expectEqualStrings(libexec, findInstallFor(false).?);
    if (findInstallFor(true)) |dir| try std.testing.expect(!std.mem.startsWith(u8, dir, made)); // 실제 설치가 있으면 그것
}

test "a rejected install shows a version notice only for a control-channel mismatch" {
    try std.testing.expectEqual(Notice.version_mismatch, rejectedNotice(.version_mismatch));
    try std.testing.expectEqual(Notice.start_failed, rejectedNotice(.bad_manifest));
    try std.testing.expectEqual(Notice.start_failed, rejectedNotice(.not_owned));
    try std.testing.expectEqual(Notice.start_failed, rejectedNotice(.clone_failed));
    try std.testing.expectEqual(Notice.unverified, rejectedNotice(.signature_unverified)); // 깨졌다는 뜻이 아니다 — 다시 설치하라고 하지 않는다
}

/// 시험용 실행 사본 — 임시 디렉터리(빈 `src`)를 그 아래 `cache` 로 복제한다. 뿌리는 처음 한 번만 만든다(부를 때마다 만들면
/// `cleanup` 이 마지막 것만 지워 남았다 — W7a2 4 차 적대 검증).
const TestCopy = struct {
    root_buf: [std.fs.max_path_bytes]u8 = undefined,
    root: []const u8 = "",

    fn make(self: *TestCopy) !install.RunCopy {
        if (self.root.len == 0) {
            const tmp_base = if (std.c.getenv("TMPDIR")) |t| std.mem.trimEnd(u8, std.mem.span(t), "/") else "/tmp";
            var template_buf: [std.fs.max_path_bytes]u8 = undefined;
            const template = try std.fmt.bufPrintSentinel(&template_buf, "{s}/maru-runcopy-{d}-XXXXXX", .{ if (tmp_base.len > 0 and tmp_base[0] == '/') tmp_base else "/tmp", std.c.getpid() }, 0);
            const made = mkdtemp(template.ptr) orelse return error.NoTemp;
            self.root = std.mem.span(std.c.realpath(made, &self.root_buf) orelse return error.NoTemp);
        }
        var src_buf: [std.fs.max_path_bytes]u8 = undefined;
        const src = try std.fmt.bufPrint(&src_buf, "{s}/src", .{self.root});
        try std.testing.expect(mkdirs(src));
        const fd = install.openDevSource(src) orelse return error.NoSource;
        defer _ = std.c.close(fd);
        var cache_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cache = try std.fmt.bufPrint(&cache_buf, "{s}/cache", .{self.root});
        return switch (install.cloneForRun(fd, cache)) {
            .ok => |c| c,
            .bad => error.CloneFailed,
        };
    }

    fn exists(path: []const u8) bool {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return false;
        return std.c.access(z, std.c.F_OK) == 0;
    }

    fn cleanup(self: *const TestCopy) void {
        if (self.root.len == 0) return;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        for ([_][]const u8{ "/src", "/cache", "" }) |rel| {
            if (std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ self.root, rel }, 0)) |d| _ = std.c.rmdir(d) else |_| {}
        }
    }
};

test "a run copy lives as long as its sidecar: kept while it retires, removed once it is reaped or stopped for good" {
    const gpa = std.testing.allocator;
    gpa_ref = gpa;
    try std.testing.expectEqual(@as(usize, 0), surfaces.count());
    var tc: TestCopy = .{};
    defer tc.cleanup();
    defer {
        latched = null;
        state = .off;
    }
    // 마지막 탭을 닫았다 — 물러나는 동안 사본은 남고, 기한 뒤 거두면 지워진다.
    run_copy = try tc.make();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const first = try std.fmt.bufPrint(&dir_buf, "{s}", .{run_copy.?.dir()});
    process = try lsp_process.spawn(gpa, "/bin/sleep", &.{"30"}, "/", null);
    retire(gpa, 1_000);
    try std.testing.expect(run_copy == null and retiring_copy != null);
    try std.testing.expect(TestCopy.exists(first));
    reapRetiring(gpa, 1_000 + shutdown_wait_ms);
    try std.testing.expect(retiring == null and retiring_copy == null);
    try std.testing.expect(!TestCopy.exists(first));
    // 다시 띄워도 같은 불일치 — 멈출 때도 지운다.
    run_copy = try tc.make();
    var second_buf: [std.fs.max_path_bytes]u8 = undefined;
    const second = try std.fmt.bufPrint(&second_buf, "{s}", .{run_copy.?.dir()});
    process = try lsp_process.spawn(gpa, "/bin/sleep", &.{"30"}, "/", null);
    stopWith(gpa, .version_mismatch);
    try std.testing.expect(process == null and run_copy == null);
    try std.testing.expect(!TestCopy.exists(second));
    // 띄우지 못한 채 남은 사본도 멈출 때 지운다.
    run_copy = try tc.make();
    var third_buf: [std.fs.max_path_bytes]u8 = undefined;
    const third = try std.fmt.bufPrint(&third_buf, "{s}", .{run_copy.?.dir()});
    stop(gpa);
    try std.testing.expect(run_copy == null and !TestCopy.exists(third));
}

/// 시험용 — 가짜 설치(개발용 `MARU_WEB_OSR_DIR`)와 임시 홈. host 는 죽일 때까지 도는 스크립트이고, 서명 확인 도구는 시험이 고른다.
const TestStart = struct {
    fake: install.Fake = .{},
    home_buf: [std.fs.max_path_bytes]u8 = undefined,
    cache_buf: [std.fs.max_path_bytes]u8 = undefined,
    saved_home: ?[:0]u8 = null,
    saved_failures: @TypeOf(failures) = undefined,
    saved_head: usize = 0,

    fn begin(self: *TestStart, gpa: std.mem.Allocator, tool: [*:0]const u8, timeout_ms: u32) !void {
        try std.testing.expectEqual(@as(usize, 0), surfaces.count());
        try std.testing.expect(state == .off and process == null and preparing == null and install_len == 0);
        latched = null; // 앞선 앱 시험이 남긴 멈춤(`testForget` 은 놓지 않는다) — 그대로면 띄우지 않는다
        self.saved_failures = failures;
        self.saved_head = failure_head;
        if (std.c.getenv("HOME")) |h| self.saved_home = try gpa.dupeSentinel(u8, std.mem.span(h), 0);
        try self.fake.make(ws.wire.version);
        try self.fake.sh(&.{ "/bin/sh", "-c", "printf '#!/bin/sh\\nexec sleep 60\\n' > maru-web-host" }, self.fake.libexec);
        const home = try std.fmt.bufPrintSentinel(&self.home_buf, "{s}/home", .{self.fake.root}, 0);
        try std.testing.expectEqual(@as(c_int, 0), setenv("HOME", home, 1));
        const dir = try std.fmt.bufPrintSentinel(&self.cache_buf, "{s}", .{self.fake.libexec}, 0);
        try std.testing.expectEqual(@as(c_int, 0), setenv("MARU_WEB_OSR_DIR", dir, 1));
        web_osr_prepare.test_limits = .{ .check = .{ .tool = tool, .timeout_ms = timeout_ms }, .gap_ms = 10 };
    }

    fn open(gpa: std.mem.Allocator, id: u64) void {
        ensure(gpa, .{ .surface_id = id, .width_px = 10, .height_px = 10, .visible = true }, 1000, monotonicNow());
    }

    /// 준비가 끝날 때까지 tick 을 돌린다.
    fn settle(gpa: std.mem.Allocator) !void {
        const until = monotonicNow() + 20_000;
        while (preparing != null) : (sleepMs(2)) {
            if (monotonicNow() > until) return error.TimedOut;
            pump(gpa, monotonicNow());
        }
    }

    /// 이번만 쓰는 실행 사본이 하나도 없다(확인을 마쳐 남겨 둔 것은 있어도 된다).
    fn noCopies(self: *TestStart) !void {
        try web_osr_prepare.testQuiet();
        try self.fake.sh(&.{ "/bin/sh", "-c", "[ -z \"$(ls -A home/Library/Caches/maru/web-osr-run 2>/dev/null | grep -v '^keep-')\" ]" }, self.fake.root);
    }

    fn end(self: *TestStart, gpa: std.mem.Allocator) void {
        stopWith(gpa, .start_failed);
        dropPreparing(prepare_quit_wait_ms);
        web_osr_prepare.testQuiet() catch {};
        web_osr_prepare.test_limits = null;
        _ = unsetenv("MARU_WEB_OSR_DIR");
        if (self.saved_home) |h| {
            _ = setenv("HOME", h, 1);
            gpa.free(h);
        } else _ = unsetenv("HOME");
        self.fake.cleanup();
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        inbox.deinit(gpa);
        inbox = .empty;
        outbox_pending.deinit(gpa);
        outbox_pending = .empty;
        if (receiver) |*r| r.close();
        receiver = null;
        failures = self.saved_failures;
        failure_head = self.saved_head;
        latched = null;
        state = .off;
    }
};

test "the first tab only hands the checks over: the sidecar starts on a later tick, with what was sent meanwhile kept for it" {
    const gpa = std.testing.allocator;
    var t: TestStart = .{};
    defer t.end(gpa);
    try t.begin(gpa, "/usr/bin/true", 20_000);
    TestStart.open(gpa, 7);
    try std.testing.expect(state == .starting and process == null and preparing != null);
    const kept = outbox_pending.items.len;
    try std.testing.expect(kept > 0); // 만들라는 명령
    try TestStart.settle(gpa);
    try std.testing.expect(state == .starting and process != null and run_copy != null); // 띄웠다 — 이제 handshake
    try std.testing.expectEqual(kept, outbox_pending.items.len);
    try std.testing.expect(latched == null);
    // 죽으면 다시 뒤에서 확인하고 띄운다 — 탭도 다시 만든다.
    const first = process.?.pid;
    const copy = try gpa.dupeSentinel(u8, run_copy.?.dir(), 0);
    defer gpa.free(copy);
    failures = @splat(null);
    crashed(gpa, monotonicNow());
    try std.testing.expect(state == .starting and process == null and preparing != null and outbox_pending.items.len > 0);
    try TestStart.settle(gpa);
    try std.testing.expect(process != null and process.?.pid != first);
    try std.testing.expectEqualStrings(copy, run_copy.?.dir()); // 같은 사본을 다시 쓴다
    // 세 번째 죽음 — 다시 띄우지 않고, 그 사본도 버린다(상한 사본이면 다시 켜도 낫지 않는다).
    crashed(gpa, monotonicNow());
    try TestStart.settle(gpa);
    try std.testing.expect(TestCopy.exists(copy));
    crashed(gpa, monotonicNow());
    try std.testing.expect(state == .failed and run_copy == null and !TestCopy.exists(copy));
    try t.noCopies();
}

test "closing the last tab or quitting while the checks run starts nothing and leaves no run copy" {
    const gpa = std.testing.allocator;
    var t: TestStart = .{};
    defer t.end(gpa);
    try t.begin(gpa, "/usr/bin/yes", 60_000); // 끝나지 않는 확인
    TestStart.open(gpa, 7);
    try std.testing.expect(preparing != null);
    const started = monotonicNow();
    destroy(gpa, 7);
    try std.testing.expect(monotonicNow() - started < 5_000);
    try std.testing.expect(state == .off and preparing == null and process == null and outbox_pending.items.len == 0);
    pump(gpa, monotonicNow());
    try std.testing.expect(state == .off and process == null);
    try t.noCopies();
    // 다시 열면 처음부터 — 이번에는 앱을 끝낸다.
    TestStart.open(gpa, 8);
    try std.testing.expect(state == .starting and preparing != null and latched == null);
    stop(gpa);
    try std.testing.expect(state == .off and preparing == null and process == null);
    try t.noCopies();
}

test "a refused install and one that could not be checked stop the engine with different notices" {
    const gpa = std.testing.allocator;
    var t: TestStart = .{};
    defer t.end(gpa);
    try t.begin(gpa, "/usr/bin/false", 20_000); // 서명이 깨졌다
    TestStart.open(gpa, 7);
    try TestStart.settle(gpa);
    try std.testing.expect(state == .failed and process == null and outbox_pending.items.len == 0);
    try std.testing.expectEqual(@as(?Notice, .start_failed), takeStoppedNotice(7));
    try t.noCopies();
    latched = null;
    state = .off;
    web_osr_prepare.test_limits.?.check = .{ .tool = "/usr/bin/yes", .timeout_ms = 50 }; // 기한 안에 끝나지 않는다
    TestStart.open(gpa, 8);
    try TestStart.settle(gpa);
    try std.testing.expectEqual(State.failed, state);
    try std.testing.expectEqual(@as(?Notice, .unverified), takeStoppedNotice(8));
    TestStart.open(gpa, 9); // 멈춘 뒤 연 탭도 같은 까닭을 듣는다
    try std.testing.expectEqual(@as(?Notice, .unverified), takeStoppedNotice(9));
    try t.noCopies();
}

test "a sidecar whose channel ended but which is still alive is killed and reaped, not left a zombie" {
    const gpa = std.testing.allocator;
    gpa_ref = gpa;
    try std.testing.expectEqual(@as(usize, 0), surfaces.count()); // 크래시 경로가 실제 sidecar 를 띄우지 않게
    const saved_failures = .{ failures, failure_head };
    defer {
        failures = saved_failures[0];
        failure_head = saved_failures[1];
        latched = null;
        state = .off;
    }
    process = try lsp_process.spawn(gpa, "/bin/sleep", &.{"30"}, "/", null);
    const pid = process.?.pid;
    crashed(gpa, 1_000);
    try std.testing.expect(process == null);
    // 거뒀다 — 그 pid 는 이제 이 프로세스의 자식이 아니다(좀비면 waitpid 가 거둘 수 있다).
    var status: c_int = 0;
    try std.testing.expectEqual(@as(std.c.pid_t, -1), std.c.waitpid(pid, &status, std.c.W.NOHANG));
    try std.testing.expectEqual(@as(c_int, @backingInt(std.c.E.CHILD)), std.c._errno().*);
}

test "a sidecar whose writes stalled (pending cap or out of memory) is treated as crashed — later commands are not dropped silently" {
    const gpa = std.testing.allocator;
    gpa_ref = gpa;
    try std.testing.expectEqual(@as(usize, 0), surfaces.count()); // 크래시 경로가 실제 sidecar 를 띄우지 않게
    const saved_failures = .{ failures, failure_head };
    defer {
        failures = saved_failures[0];
        failure_head = saved_failures[1];
        latched = null;
        state = .off;
    }
    process = try lsp_process.spawn(gpa, "/bin/sleep", &.{"30"}, "/", null);
    const pid = process.?.pid;
    state = .running;
    process.?.stalled = true;
    pump(gpa, 1_000);
    try std.testing.expect(process == null);
    var status: c_int = 0;
    try std.testing.expectEqual(@as(std.c.pid_t, -1), std.c.waitpid(pid, &status, std.c.W.NOHANG));
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;
extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;

fn saveEngineForTest() struct { ?bool, Engine, Reason, ?Engine, InstallNotice, bool, @TypeOf(assistive_notice) } {
    return .{ decided, requested, decided_reason, last_seen, install_notice_pending, assistive_on, assistive_notice };
}

fn restoreEngineForTest(v: anytype) void {
    decided, requested, decided_reason, last_seen, install_notice_pending, assistive_on, assistive_notice = v;
}

test "the engine is latched by the first decision (restart-only)" {
    const saved = saveEngineForTest();
    defer restoreEngineForTest(saved);
    if (envDir() != null) return error.SkipZigTest; // 개발용 환경변수가 걸린 셸이면 결정이 달라진다
    decided = null;
    decide(.webkit);
    try std.testing.expect(!enabled() and engineStatus().?.reason == .chosen);
    decide(.chromium); // 두 번째 창 — 무동작
    try std.testing.expect(!enabled() and requested == .webkit);
}

test "auto's notices wait for a browser tab, and the install hint shows once ever" {
    const saved = saveEngineForTest();
    defer restoreEngineForTest(saved);
    install_notice_pending = .not_installed; // 직접 고른 사람에게는 곧바로
    try std.testing.expect(takeInstallNotice(false) == .not_installed and takeInstallNotice(true) == .none);
    install_notice_pending = .mismatch;
    try std.testing.expect(takeInstallNotice(false) == .none and takeInstallNotice(true) == .mismatch and takeInstallNotice(true) == .none);
    var template = "/tmp/maru-hint-XXXXXX".*;
    const dir = std.mem.span(mkdtemp(@ptrCast(&template)) orelse return error.NoTempDir);
    hint_dir_for_test = dir;
    defer {
        hint_dir_for_test = null;
        var b: [64]u8 = undefined;
        _ = std.c.unlink(std.fmt.bufPrintSentinel(&b, "{s}/chromium-hint", .{dir}, 0) catch unreachable);
        _ = std.c.rmdir(@ptrCast(&template));
    }
    install_notice_pending = .hint;
    try std.testing.expect(takeInstallNotice(false) == .none and takeInstallNotice(true) == .hint);
    install_notice_pending = .hint; // 다음 실행
    try std.testing.expect(takeInstallNotice(true) == .none and install_notice_pending == .none);
}

test "turning an assistive feature on after auto chose Chromium asks once for a restart" {
    const saved = saveEngineForTest();
    defer restoreEngineForTest(saved);
    assistive_on = false;
    assistive_notice = .quiet;
    decided = true;
    for ([_]Reason{ .chosen, .dev_build }) |reason| { // 직접 고른 Chromium·개발 판에는 묻지 않는다
        decided_reason = reason;
        setAssistive(true);
        try std.testing.expect(!takeAssistiveNotice());
        setAssistive(false);
    }
    decided_reason = .installed;
    setAssistive(true);
    try std.testing.expect(takeAssistiveNotice() and !takeAssistiveNotice());
    setAssistive(false);
    setAssistive(true);
    try std.testing.expect(!takeAssistiveNotice());
}

test "a sidecar of another control-channel version stops with a version notice instead of a restart loop" {
    const gpa = std.testing.allocator;
    gpa_ref = gpa;
    try std.testing.expectEqual(@as(usize, 0), surfaces.count()); // 크래시 경로가 실제 sidecar 를 띄우지 않게
    const saved_failures = .{ failures, failure_head };
    defer {
        failures = saved_failures[0];
        failure_head = saved_failures[1];
        inbox.deinit(gpa);
        inbox = .empty;
        outbox_pending.deinit(gpa);
        outbox_pending = .empty;
        decoder = .init(.to_maru);
        latched = null;
        state = .off;
    }
    // 따로 설치된 sidecar 가 제 버전으로 보낸 hello_ack(머리만 다르다). handshake 전에 쥔 명령도 있다.
    try outbox_pending.appendSlice(gpa, "queued");
    var frame: [64]u8 = undefined;
    const len = try ws.codec.encode(.{ .hello_ack = .{ .instance = 0, .nonce = 0 } }, &frame);
    std.mem.writeInt(u16, frame[ws.wire.prefix_len + ws.wire.magic.len ..][0..2], ws.wire.version + 1, .big);
    state = .starting;
    try inbox.appendSlice(gpa, frame[0..len]);
    drainInbox(gpa, 0);
    try std.testing.expectEqual(State.failed, state);
    try std.testing.expectEqual(@as(?Notice, .version_mismatch), latched);
    try std.testing.expectEqual(@as(usize, 0), outbox_pending.items.len); // 보낼 곳이 없다 — 버린다
    // handshake 중이라도 버전이 아닌 위반(깨진 magic)은 규칙 위반(죽이고 다시 띄우는 쪽) — 버전 안내가 아니다.
    decoder = .init(.to_maru);
    inbox.clearRetainingCapacity();
    latched = null;
    state = .starting;
    var broken = frame;
    std.mem.writeInt(u16, broken[ws.wire.prefix_len + ws.wire.magic.len ..][0..2], ws.wire.version, .big);
    broken[ws.wire.prefix_len] = 'X';
    try inbox.appendSlice(gpa, broken[0..len]);
    drainInbox(gpa, 0);
    try std.testing.expect(latched != Notice.version_mismatch);
    // handshake 뒤의 버전 위반도 규칙 위반 — 버전 안내가 아니다.
    decoder = .init(.to_maru);
    inbox.clearRetainingCapacity();
    latched = null;
    state = .running;
    try inbox.appendSlice(gpa, frame[0..len]);
    drainInbox(gpa, 0);
    try std.testing.expect(latched != Notice.version_mismatch);
}

test "stopping for good also drops what the dead sidecar held — dialogs, queued notifications, clickable records" {
    const gpa = std.testing.allocator;
    gpa_ref = gpa;
    try std.testing.expectEqual(@as(usize, 0), surfaces.count());
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        outbox_pending.deinit(gpa);
        outbox_pending = .empty;
        latched = null;
        state = .off;
    }
    state = .running;
    try surfaces.put(gpa, 7, .{ .record = .{ .surface_id = 7, .size = .{ .width = 10, .height = 10, .scale = 1 }, .hidden = false }, .created = true });
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .alert, .origin = "", .message = "" } }, 0);
    apply(gpa, .{ .web_notification = .{ .browser = 7, .notification = 2, .origin = "https://a.b", .title = "t" } }, 0);
    try std.testing.expect(nextDialog(7) != null);
    // 실행 중에 온 `profile_in_use` 처럼 — 다시 띄우지 않는 멈춤. 답할 콜백이 사라졌으니 요청·알림을 남기지 않는다.
    stopWith(gpa, .profile_in_use);
    try std.testing.expect(nextDialog(7) == null);
    try std.testing.expect(takeWebNotification(7) == null);
    try std.testing.expectEqual(@as(?Notice, .profile_in_use), takeStoppedNotice(7));
}

test "a stopped engine is announced once in every Chromium tab's window, including tabs opened after it stopped" {
    const gpa = std.testing.allocator;
    gpa_ref = gpa;
    try std.testing.expectEqual(@as(usize, 0), surfaces.count());
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        latched = null;
        state = .off;
    }
    const size: ws.message.ViewSize = .{ .width = 10, .height = 10, .scale = 1 };
    try surfaces.put(gpa, 7, .{ .record = .{ .surface_id = 7, .size = size, .hidden = false } });
    try surfaces.put(gpa, 8, .{ .record = .{ .surface_id = 8, .size = size, .hidden = true } });
    fail(.version_mismatch);
    // 열려 있던 두 탭 모두 — 각자 한 번.
    try std.testing.expectEqual(@as(?Notice, .version_mismatch), takeStoppedNotice(7));
    try std.testing.expectEqual(@as(?Notice, null), takeStoppedNotice(7));
    try std.testing.expectEqual(@as(?Notice, .version_mismatch), takeStoppedNotice(8));
    // 멈춘 뒤 새로 연 탭도 안내를 받는다(엔진은 띄우지 않는다).
    ensure(gpa, .{ .surface_id = 9, .width_px = 10, .height_px = 10, .visible = true }, 1000, 0);
    try std.testing.expectEqual(State.failed, state);
    try std.testing.expect(process == null);
    try std.testing.expectEqual(@as(?Notice, .version_mismatch), takeStoppedNotice(9));
    try std.testing.expectEqual(@as(?Notice, null), takeStoppedNotice(9));
}

test "an exit seen before the last frame is read still reads it, so a version mismatch is not counted as a crash" {
    const gpa = std.testing.allocator;
    gpa_ref = gpa;
    try std.testing.expectEqual(@as(usize, 0), surfaces.count()); // 크래시 경로가 실제 sidecar 를 띄우지 않게
    const saved_failures = .{ failures, failure_head };
    defer {
        failures = saved_failures[0];
        failure_head = saved_failures[1];
        if (process) |*p| {
            lsp_process.kill(p, .KILL);
            lsp_process.reapBlocking(p);
            p.deinit(gpa);
        }
        process = null;
        inbox.deinit(gpa);
        inbox = .empty;
        outbox_pending.deinit(gpa);
        outbox_pending = .empty;
        decoder = .init(.to_maru);
        latched = null;
        state = .off;
    }
    // 이미 끝났지만 아직 거두지 않은 자식(`waitid` 의 WNOWAIT — 거두지 않고 끝나기만 기다린다).
    var child = try lsp_process.spawn(gpa, "/usr/bin/true", &.{}, "/", null);
    var handed_over = false;
    defer if (!handed_over) {
        lsp_process.reapBlocking(&child);
        child.deinit(gpa);
    };
    try std.testing.expect(lsp_process.testWaitExitedNoReap(child.pid)); // 거두지 않고 끝나기만 기다린다
    // 그 자식이 끝나기 직전에 쓴 것처럼, 아직 안 읽은 버전이 다른 `hello_ack` 가 파이프에 있다.
    var fds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    var fds_owned = true; // `child` 에 넘기기 전에 실패하면 닫는다
    defer if (fds_owned) {
        _ = std.c.close(fds[0]);
        _ = std.c.close(fds[1]);
    };
    // 운영의 `out_fd` 처럼 비차단·exec 에 안 넘김 — 다른 시험이 띄운 자식이 쓰기 끝을 물려받으면 EOF 가 영영 안 와 샤드가
    // 멈춘다(W7a1 5 차 적대 검증).
    for (fds) |fd| _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
    _ = std.c.fcntl(fds[0], std.c.F.SETFL, @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true })));
    var frame: [64]u8 = undefined;
    const len = try ws.codec.encode(.{ .hello_ack = .{ .instance = 0, .nonce = 0 } }, &frame);
    std.mem.writeInt(u16, frame[ws.wire.prefix_len + ws.wire.magic.len ..][0..2], ws.wire.version + 1, .big);
    try std.testing.expectEqual(@as(isize, @intCast(len)), std.c.write(fds[1], &frame, len));
    _ = std.c.close(fds[1]);
    _ = std.c.close(child.out_fd);
    child.out_fd = fds[0];
    fds_owned = false;
    // 실제 순서처럼 먼저 거둔다(`pump` 의 `reapIfExited`) — 그 뒤 멈출 때 거둔 pid 를 다시 죽이거나 기다리지 않는다.
    try std.testing.expect(lsp_process.reapIfExited(&child));
    process = child;
    handed_over = true;
    state = .starting;
    onExited(gpa, 0, process_generation);
    try std.testing.expectEqual(@as(?Notice, .version_mismatch), latched);
    try std.testing.expect(process == null); // 멈췄다 — 다시 띄우지 않는다
    try std.testing.expectEqual(saved_failures[1], failure_head); // 크래시로 세지 않았다
}

test "engine change notice: only when a restart changes the engine or the pick cannot work, once per new value" {
    const chromium: Decision = .{ .chromium = true, .reason = .installed };
    try std.testing.expectEqual(ChangeNotice.restart, changeNotice(.webkit, true, .{ .chromium = false, .reason = .chosen }));
    try std.testing.expectEqual(ChangeNotice.restart, changeNotice(.auto, false, chromium));
    try std.testing.expectEqual(ChangeNotice.none, changeNotice(.auto, true, chromium)); // chromium → auto, 둘 다 Chromium
    try std.testing.expectEqual(ChangeNotice.none, changeNotice(.auto, false, .{ .chromium = false, .reason = .not_installed })); // webkit → auto, 설치가 없다
    try std.testing.expectEqual(ChangeNotice.not_installed, changeNotice(.chromium, false, .{ .chromium = false, .reason = .not_installed }));
    try std.testing.expectEqual(ChangeNotice.os_too_old, changeNotice(.chromium, false, .{ .chromium = false, .reason = .os_too_old }));

    const saved = saveEngineForTest();
    defer restoreEngineForTest(saved);
    decided = true; // 개발 판 — 설정만 견준다
    decided_reason = .dev_build;
    requested = .auto;
    last_seen = .auto;
    try std.testing.expectEqual(ChangeNotice.none, engineChangeNotice(.auto));
    try std.testing.expectEqual(ChangeNotice.restart, engineChangeNotice(.webkit));
    try std.testing.expectEqual(ChangeNotice.none, engineChangeNotice(.webkit)); // 같은 값 — 다시 안 알린다
    try std.testing.expectEqual(ChangeNotice.none, engineChangeNotice(.auto)); // 되돌림 — 적용 중인 값과 같다
    try std.testing.expectEqual(ChangeNotice.restart, engineChangeNotice(.webkit)); // 다시 바꾸면 다시 알린다
}

/// 설정의 엔진이 바뀌었을 때 알릴 것 — 다시 시작하면 엔진이 바뀐다, 골라도 쓸 수 없다(설치가 없다·이 macOS 에서는 돌지 않는다), 바뀌는 것이 없다.
pub const ChangeNotice = enum { none, restart, not_installed, os_too_old };

/// 설정의 엔진이 바뀌었다(파일 reload·설정 화면). 값이 바뀐 때에만 한 번 답한다. 개발용 환경변수로 도는 판은 설정만 견준다(엔진은 늘 그 빌드다).
pub fn engineChangeNotice(want: Engine) ChangeNotice {
    const now = decided orelse return .none;
    if (last_seen == want) return .none;
    last_seen = want;
    if (want == requested) return .none;
    if (decided_reason == .dev_build) return if ((want == .webkit) != (requested == .webkit)) .restart else .none;
    return changeNotice(want, now, evaluate(want));
}

fn changeNotice(want: Engine, now: bool, next: Decision) ChangeNotice {
    if (want == .chromium) switch (next.reason) {
        .not_installed => return .not_installed,
        .os_too_old => return .os_too_old,
        else => {},
    };
    return if (next.chromium != now) .restart else .none;
}

/// 지금 도는 엔진과 그 까닭(아직 정하지 않았으면 null).
pub fn engineStatus() ?struct { chromium: bool, reason: Reason } {
    return .{ .chromium = decided orelse return null, .reason = decided_reason };
}

/// 첫 결정의 안내를 꺼낸다(한 번). `on_tab` 은 지금 브라우저 탭을 보고 있는가 — 「자동」의 안내는 그때만 준다(앱을 켤 때 띄우지 않는다).
pub fn takeInstallNotice(on_tab: bool) InstallNotice {
    const v = install_notice_pending;
    if (!on_tab and (v == .mismatch or v == .hint)) return .none;
    install_notice_pending = .none;
    return if (v == .hint and !claimHint()) .none else v;
}

/// 설치를 권한 적이 있는가를 적는 파일 — `~/Library/Application Support/maru/web/chromium-hint`. 있으면 다시 권하지 않는다.
var hint_dir_for_test: ?[]const u8 = null;
fn hintDir(buf: []u8) ?[]const u8 {
    if (hint_dir_for_test) |dir| return dir;
    if (builtin.is_test) return null;
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = install.homeDir(&home_buf, install.hardenedRuntime()) orelse return null;
    return std.fmt.bufPrint(buf, "{s}/Library/Application Support/maru/web", .{home}) catch null;
}

/// 처음이면 적고 true. 적을 수 없으면 true — 이번 실행에 한 번은 보인다.
fn claimHint() bool {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = hintDir(&dir_buf) orelse return true;
    _ = mkdirs(dir);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/chromium-hint", .{dir}, 0) catch return true;
    const fd = std.c.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return std.c._errno().* != @backingInt(std.c.E.EXIST);
    _ = std.c.close(fd);
    return true;
}

/// 보조 기능이 켜졌는가를 Swift 가 알린다(세션을 만들기 전과 바뀔 때). 「자동」이 Chromium 으로 정한 뒤 켜졌으면 다시 시작하라고 한 번 알린다 — 다시
/// 시작하면 VoiceOver 가 읽을 수 있는 WebKit 으로 연다.
pub fn setAssistive(on: bool) void {
    const turned_on = on and !assistive_on;
    assistive_on = on;
    if (turned_on and assistive_notice == .quiet and (decided orelse false) and decided_reason == .installed) assistive_notice = .pending;
}

/// 개발 판은 `MARU_WEB_OSR_TEST_ASSISTIVE` 로 켠 것처럼 본다(스모크 — 사용자의 VoiceOver 를 켜지 않는다).
fn assistiveOn() bool {
    return assistive_on or (!install.hardenedRuntime() and std.c.getenv("MARU_WEB_OSR_TEST_ASSISTIVE") != null);
}

pub fn takeAssistiveNotice() bool {
    if (assistive_notice != .pending) return false;
    assistive_notice = .told;
    return true;
}

/// 이 모듈이 쓰는 할당자(첫 `pump` 이후) — 다른 모듈이 `devtoolsCall` 을 부를 때 같은 할당자를 넘기게(W9b①: 알림 줄과
/// 보낼 frame 을 이 할당자로 잡고 놓는다). 아직 없으면 sidecar 도 없다.
pub fn gpaRef() ?std.mem.Allocator {
    return gpa_ref;
}

/// 시험 전용 — 할당자(곧 「sidecar 가 돈 적이 있는가」)를 바꾸고 이전 값을 돌려준다.
pub fn setGpaRefForTest(value: ?std.mem.Allocator) ?std.mem.Allocator {
    if (!builtin.is_test) @compileError("setGpaRefForTest is test-only");
    const old = gpa_ref;
    gpa_ref = value;
    return old;
}

/// OSR 백엔드가 켜져 있는가. 결정 전(첫 창 설정 전)에는 개발용 환경변수만 본다.
pub fn enabled() bool {
    return decided orelse (envDir() != null);
}

fn envDir() ?[]const u8 {
    return envDirFor(install.hardenedRuntime());
}

/// W9d② 재검증 9 차(LOW-C·E1): sidecar 의 판정자·진단 전용 환경 변수(`MARU_WEB_TEST_*` — 본문 맞추기 로그·서비스 워커 응답 버리기·CPU 그리기·
/// 판정자 클립보드 등, `MARU_WEB_SW_CDP` — 워커 CDP 끄기). sidecar 는 앱의 환경을 물려받아(`lsp_process.spawn` 의 `envp` null) 그 변수가 든
/// 셸에서 띄운 릴리스 maru 의 sidecar 에서도 켜졌다(서비스 워커 본문을 잃는다 — 틀린 본문은 아니다). `MARU_WEB_OSR_DIR` 처럼 릴리스 판은 넘기지 않는다.
/// 재검증 13 차(LOW-H1): 이름 하나가 아니라 **앞머리** `MARU_WEB_SW_` 전부를 뺀다 — 12 차가 더한 대조 손잡이 넷(`MARU_WEB_SW_WAIT`·`_WAIT_FILTER`·
/// `_WAIT_STOPDETACH`·`_KEEP`)이 이름 목록에 없어 릴리스 host 로 넘어갔다(`MARU_WEB_SW_WAIT_FILTER=sw` 면 기록하는 탭의 전용 워커가 시작하지 않았다).
/// sidecar 가 읽는 손잡이는 모두 이 두 앞머리 아래에 둔다 — 새 손잡이도 이름을 더하지 않고 빠진다(시험이 sidecar 소스의 `getenv` 이름을 모두 본다).
pub const dev_only_host_env_prefixes = [_][]const u8{ "MARU_WEB_TEST_", "MARU_WEB_SW_" };

fn devOnlyHostEnv(entry: []const u8) bool {
    for (dev_only_host_env_prefixes) |prefix| if (std.mem.startsWith(u8, entry, prefix)) return true;
    return false;
}

/// 릴리스 판의 sidecar 환경 — `environ` 에서 `devOnlyHostEnv` 를 뺀 것(null 로 끝난다, `list` 가 쥔다 — 띄운 뒤 놓는다).
fn hostEnv(gpa: std.mem.Allocator, list: *std.ArrayList(?[*:0]const u8), environ: [*:null]const ?[*:0]const u8) !?[*:null]const ?[*:0]const u8 {
    var i: usize = 0;
    while (environ[i]) |entry| : (i += 1) {
        if (devOnlyHostEnv(std.mem.span(entry))) continue;
        try list.append(gpa, entry);
    }
    try list.append(gpa, null);
    const z: [:null]const ?[*:0]const u8 = list.items[0 .. list.items.len - 1 :null];
    return z.ptr;
}

/// 릴리스 판(hardened runtime)은 환경변수로 실행 파일을 고르지 않는다(W7a2 — `web_osr_install.zig`).
fn envDirFor(hardened: bool) ?[]const u8 {
    if (hardened) return null;
    const dir = std.c.getenv("MARU_WEB_OSR_DIR") orelse return null;
    const s = std.mem.span(dir);
    return if (s.len == 0) null else s;
}

fn findInstall() ?[]const u8 {
    return findInstallFor(install.hardenedRuntime());
}

fn findInstallFor(hardened: bool) ?[]const u8 {
    const S = struct {
        var dir_buf: [512]u8 = undefined;
    };
    var path_buf: [600]u8 = undefined;
    const env_prefix: ?[]const u8 = if (hardened) null else if (std.c.getenv("HOMEBREW_PREFIX")) |p| std.mem.span(p) else null;
    const prefixes = [_]?[]const u8{ env_prefix, install_candidates[0], install_candidates[1] };
    for (prefixes) |maybe| {
        const prefix = maybe orelse continue;
        if (prefix.len == 0) continue;
        const dir = std.fmt.bufPrint(&S.dir_buf, "{s}/opt/maru-chromium/libexec", .{prefix}) catch continue;
        const host = std.fmt.bufPrintSentinel(&path_buf, "{s}/maru-web-host", .{dir}, 0) catch continue;
        if (std.c.access(host, std.c.X_OK) == 0) {
            // 띄울 때 그 prefix 의 keg 인지 본다(`start` → `install.openBrewSource`).
            const n = @min(prefix.len, install_prefix_buf.len);
            @memcpy(install_prefix_buf[0..n], prefix[0..n]);
            install_prefix_len = n;
            return dir;
        }
    }
    return null;
}

fn setInstall(dir: []const u8) void {
    const n = @min(dir.len, install_buf.len);
    @memcpy(install_buf[0..n], dir[0..n]);
    install_len = n;
}

pub fn currentState() State {
    return state;
}

/// 이 surface 를 OSR 이 들고 있는가(control-plane 이 「이 엔진은 아직 지원하지 않는다」로 답할 때).
/// 시험 전용(W6i): sidecar 없이 탭 기록 하나를 두고 Chromium 엔진을 켠 것으로 친다 — 창 정리가 그 기록을 놓는지 본다.
/// 되돌리기는 `testForget`.
pub fn testHold(gpa: std.mem.Allocator, surface_id: u64) !void {
    if (!builtin.is_test) @compileError("test only");
    gpa_ref = gpa;
    decided = true;
    try surfaces.put(gpa, surface_id, .{ .record = .{ .surface_id = surface_id, .size = .{ .width = 10, .height = 10, .scale = 1 }, .hidden = false } });
}

/// 시험 전용(W6j): 엔진이 돌고 그 탭의 브라우저가 만들어진 것으로 친다 — 보낸 것은 버려진다(sidecar 없음). 되돌리기는 `testForget`.
pub fn testRunning(surface_id: u64) void {
    if (!builtin.is_test) @compileError("test only");
    state = .running;
    if (surfaces.getPtr(surface_id)) |s| s.created = true;
}

/// 시험 전용(P0-1): 엔진이 멈춘 것으로 친다(`fail` 과 같은 래치 — 시작 실패·거듭 크래시·프로필 사용 중·버전 불일치). null 이면
/// 되돌린다(`testForget` 은 래치를 놓지 않는다 — 다음 시험의 `ensure` 가 멈춘 채 남지 않게 부른 시험이 defer 로 되돌린다).
pub fn testLatch(notice: ?Notice) void {
    if (!builtin.is_test) @compileError("test only");
    if (notice) |n| fail(n) else {
        state = .off;
        latched = null;
    }
}

/// 시험 전용(W10c): 다시 뜬 sidecar 가 그 탭을 처음 불러올 주소.
pub fn testLastUrl(surface_id: u64) ?[]const u8 {
    if (!builtin.is_test) @compileError("test only");
    const s = surfaces.getPtr(surface_id) orelse return null;
    return s.last_url;
}

/// 시험 전용(P0-2): 돌고 있는(`running`) 채 프로세스 없이 보낸 frame 을 쌓는다(`testSent` 로 본다). 끄면 쌓인 것도 버린다.
pub fn testRecordSends(gpa: std.mem.Allocator, on: bool) void {
    if (!builtin.is_test) @compileError("test only");
    test_record_sends = on;
    if (!on) outbox_pending.clearAndFree(gpa);
}

/// 시험 전용(P0-2): 쌓인 frame 을 풀어 `out` 에(앞에서부터) — 돌려준 메시지의 글은 쌓인 바이트를 빌린다(`testClearSent` 전까지).
pub fn testSent(out: []Message) usize {
    if (!builtin.is_test) @compileError("test only");
    return sentFrames(out);
}

/// 시험 전용(P0-2): 쌓인 frame 을 비운다.
pub fn testClearSent() void {
    if (!builtin.is_test) @compileError("test only");
    outbox_pending.clearRetainingCapacity();
}

/// 시험 전용(W10c): sidecar 의 메시지 하나를 적용한다.
pub fn testApply(gpa: std.mem.Allocator, message: Message) void {
    if (!builtin.is_test) @compileError("test only");
    apply(gpa, message, 0);
}

/// 시험 전용(W9d②): 그 탭의 본문 기록 세션(0 = 꺼짐).
pub fn testRecordSession(surface_id: u64) u32 {
    if (!builtin.is_test) @compileError("test only");
    const s = surfaces.getPtr(surface_id) orelse return 0;
    return s.rec_session;
}

/// 시험 전용(W9a): `child` 를 `root` 의 팝업 가족으로 둔다.
pub fn testSetPopupFamily(child: u64, root: u64) void {
    if (!builtin.is_test) @compileError("test only");
    if (surfaces.getPtr(child)) |s| s.popup_family = root;
}

/// 시험 전용(W9c②): 그 탭의 사용자·에이전트 시각을 모두 `ago_ms` 전으로(오래전에 만졌다).
pub fn testAgeStamps(surface_id: u64, ago_ms: i64) void {
    if (!builtin.is_test) @compileError("test only");
    const s = surfaces.getPtr(surface_id) orelse return;
    const t = monotonicNow() - ago_ms;
    s.user_action_ms = t;
    s.last_user_input_ms = t;
    s.agent_input_ms = t;
}

/// 시험 전용(W9c②): 그 탭의 사용자 시각.
pub fn testUserActionMs(surface_id: u64) i64 {
    if (!builtin.is_test) @compileError("test only");
    return (surfaces.getPtr(surface_id) orelse return 0).user_action_ms;
}

/// 시험 전용(W9b③): 그 탭의 첫 대화상자 번호.
pub fn testDialogToken(surface_id: u64) ?u64 {
    if (!builtin.is_test) @compileError("test only");
    const s = surfaces.getPtr(surface_id) orelse return null;
    if (s.dialogs.items.len == 0) return null;
    return s.dialogs.items[0].token;
}

/// 시험 전용(W9c②): 그 탭의 마지막 에이전트 입력 시각.
pub fn testAgentInputMs(surface_id: u64) i64 {
    if (!builtin.is_test) @compileError("test only");
    const s = surfaces.getPtr(surface_id) orelse return 0;
    return s.agent_input_ms;
}

/// 시험 전용(W9b③): 지금 시각으로 적용한다(지금 받은 새 탭 장과 견준다).
pub fn testApplyNow(gpa: std.mem.Allocator, message: Message) void {
    if (!builtin.is_test) @compileError("test only");
    apply(gpa, message, monotonicNow());
}

/// 시험 전용(W9c③ 적대 리뷰 4 회차): 그 탭이 답을 기다리는(버리지 않은) DevTools 호출 하나 — 번호와 시한까지 남은 ms.
pub fn testDevtoolsWaiting(surface_id: u64) ?struct { call: u32, left_ms: i64 } {
    if (!builtin.is_test) @compileError("test only");
    for (devtools_pending) |p| if (p) |v| if (v.surface == surface_id and v.sink != null) return .{ .call = v.call, .left_ms = v.deadline_ms - monotonicNow() };
    return null;
}

/// 시험 전용(W9c③ 적대 리뷰 4 회차): 지금부터 `after_ms` 뒤의 시각으로 DevTools 시한을 본다(`pump` 의 `expireDevtools` — sidecar 없는 시험의
/// `pump` 는 거기까지 가지 않는다). 알림은 다음 `pump` 가.
pub fn testExpireDevtoolsAfter(gpa: std.mem.Allocator, after_ms: i64) void {
    if (!builtin.is_test) @compileError("test only");
    expireDevtools(gpa, monotonicNow() + after_ms);
}

/// 시험 전용(W9c③ 적대 리뷰 4 회차): 그 탭의 자리(버린 자리 포함) 수.
pub fn testDevtoolsSlots(surface_id: u64) usize {
    if (!builtin.is_test) @compileError("test only");
    var n: usize = 0;
    for (devtools_pending) |p| if (p) |v| if (v.surface == surface_id) {
        n += 1;
    };
    return n;
}

/// 시험 전용(W9c③ 적대 리뷰 4 회차): sidecar 가 그 호출에 답했다(버린 자리면 풀기만 한다). 알림은 다음 `pump` 가.
pub fn testDevtoolsAnswer(gpa: std.mem.Allocator, surface_id: u64, call: u32, status: ws.message.DevtoolsStatus) void {
    if (!builtin.is_test) @compileError("test only");
    apply(gpa, .{ .devtools_result = .{ .browser = surface_id, .call = call, .status = status, .size = 0 } }, 0);
}

/// 시험 전용(W9c③ 적대 리뷰 4 회차): sidecar 가 그 호출에 `ok` 와 결과 바이트로 답했다. 알림은 다음 `pump` 가.
pub fn testDevtoolsAnswerOk(gpa: std.mem.Allocator, surface_id: u64, call: u32, bytes: []const u8) void {
    if (!builtin.is_test) @compileError("test only");
    apply(gpa, .{ .devtools_result_data = .{ .browser = surface_id, .call = call, .bytes = bytes } }, 0);
    apply(gpa, .{ .devtools_result = .{ .browser = surface_id, .call = call, .status = .ok, .size = @intCast(bytes.len) } }, 0);
}

/// 시험 전용(W9c③ 적대 리뷰 4 회차): 미룬 줄을 한 번 보낸다(`pump` 의 그 자리 — sidecar 없는 시험의 `pump` 는 거기까지 가지 않는다).
pub fn testFlushDeferredCalls(gpa: std.mem.Allocator) void {
    if (!builtin.is_test) @compileError("test only");
    flushDeferredCalls(gpa);
}

/// 시험 전용(W9c③ 적대 리뷰 4 회차): 그 탭의 미룬 줄의 길이.
pub fn testDeferredCalls(surface_id: u64) usize {
    if (!builtin.is_test) @compileError("test only");
    const s = surfaces.getPtr(surface_id) orelse return 0;
    return s.deferred_calls.items.len;
}

/// 시험 전용(W9c③ 적대 리뷰 4 회차): DevTools 자리·알림 줄을 비우고 그 메모리를 놓는다(앱 시험이 실제 `devtoolsCall` 을 쓴 뒤).
pub fn testDevtoolsReset(gpa: std.mem.Allocator) void {
    if (!builtin.is_test) @compileError("test only");
    for (&devtools_pending) |*p| if (p.*) |*v| {
        v.result.deinit(gpa);
        p.* = null;
    };
    for (devtools_done.items) |*d| d.result.deinit(gpa);
    devtools_done.clearAndFree(gpa);
}

pub fn testForget(gpa: std.mem.Allocator) void {
    if (!builtin.is_test) @compileError("test only");
    net_grant_count = 0; // W9d①
    body_grant_count = 0; // W9d②
    net_full = true;
    destroyed_ids = @splat(0);
    decided = null;
    dropPreparing(prepare_quit_wait_ms);
    state = .off;
    parked.deinit(gpa); // W10c: 받는 중인 탭을 닫으면 주차한다
    parked = .empty;
    mock_pump.deinit(gpa); // W9d④: 보낼 본문의 줄·비행
    mock_budget = .{};
    orphan_popups.deinit(gpa); // 붙이지 않은 팝업의 줄
    orphan_popups = .empty;
    forgetReserved(); // 창 tick 이 맡긴 번호
    if (surfaces.count() == 0) {
        surfaces.deinit(gpa);
        surfaces = .empty;
    }
    // 위치 허용 기록의 표도(탭이 닫히면 그 탭의 줄은 빠지지만 표의 자리는 남는다 — W9e② v20c N3 시험이 sheet 로 위치를 허용한 뒤 그 자리가
    // 시험 할당자에 남았다, main 위로 옮길 때 찾음). 남은 줄이 있으면 그 시험의 몫이라 두지 않는다.
    forgetAllLocations(gpa);
}

pub fn owns(surface_id: u64) bool {
    return surfaces.contains(surface_id);
}

/// W9a③ 적대 리뷰 3 회차: DevTools 를 부를 수 없는 탭이 왜 그런가 — 닫혔다(maru 가 닫아 기록이 지워졌거나, 페이지·에이전트가 닫아 브라우저만
/// 사라졌다), 한 번도 보이지 않았다(기록이 생긴 적이 없다), 그 밖(엔진이 다시 뜨는 중·브라우저를 만드는 중). surface 번호는 다시 쓰지 않는다.
pub const Unavailable = enum { closed, not_shown, not_ready };

pub fn unavailable(surface_id: u64) Unavailable {
    if (surfaces.getPtr(surface_id)) |s| return if (s.close_ask == .closed or s.page_closed) .closed else .not_ready;
    for (destroyed_ids) |id| if (id == surface_id) return .closed;
    return .not_shown;
}

/// 최근에 지운 surface 번호(고리) — 기록이 없는 탭이 닫힌 것인지 한 번도 보이지 않은 것인지 가른다.
var destroyed_ids: [64]u64 = @splat(0);
var destroyed_next: usize = 0;

/// 그 탭을 불러오는 중인가(모르는 탭은 거짓) — control-plane 의 `wait --load`(W9b①b).
pub fn isLoading(surface_id: u64) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    return s.loading;
}

/// 그 탭에 페이지를 멈추는 JS 대화상자(alert·confirm·prompt·떠나기 확인)가 떠 있는가 — 그동안 그 페이지로 가는 DevTools 호출은
/// 답하지 않는다(W9b③ 적대 리뷰 1 회차: 떠나기 확인으로 남은 숨은 탭에 보낸 click 이 30 초 시한까지 붙잡혔다). 파일 선택·권한은 아니다.
///
/// 같은 팝업 가족(그 탭이 연 탭·그 탭을 연 탭, `popup_family`)의 대화상자도 친다 — 렌더러를 나눌 수 있어 연 탭의 호출도 멈췄다(W9b③ 적대 리뷰 3
/// 회차 실측: 같은 출처 팝업의 alert 에 연 탭의 click·snapshot 이 30 초 시한). 다른 사이트 팝업은 따로 돌 수도 있지만(실측 0.3 초) 사이트를
/// 가리는 판정은 어림이라 가족 전체를 막는다 — 이유 있는 거절이 30 초 매달림보다 낫다.
/// W9a 적대 리뷰 4 회차: 그 탭 **자신**이 JS 대화상자를 띄웠는가(팝업 가족 말고).
pub fn ownDialogShowing(surface_id: u64) bool {
    return ownJsDialog(surface_id);
}

/// W9a 적대 리뷰 5 회차: 그 탭의 스크립트를 멈추는 terminate 를 보내면 안 되는가 — 그 탭 자신의 대화상자, 또는 **같은 호스트**(같은
/// 렌더러로 본다 — Chromium 은 같은 사이트의 팝업 가족을 한 프로세스에 둔다)인 가족 탭의 대화상자: 그 렌더러는 대화상자에 멈췄다가 사용자가
/// 답하면 스크립트를 이어 간다(5 회차 실측 — 「멈췄다, 다시 하라」 로 답하자 다시 하면 두 번 돌았다). 다른 호스트면 다른 렌더러다(돈다 — 멈춘다).
/// 호스트는 정확히 같아야 같다고 본다(공개 접미사 목록이 없다 — a.example.com 과 b.example.com 은 다르게 본다).
pub fn dialogPausesScript(surface_id: u64) bool {
    if (ownJsDialog(surface_id)) return true;
    if (!jsDialogShowing(surface_id)) return false;
    const me = surfaces.getPtr(surface_id) orelse return true;
    const my_host = hostOf(me.url orelse return true) orelse return true;
    const family = popupFamily(surface_id);
    for (surfaces.keys(), surfaces.values()) |id, *other| {
        if (id == surface_id or popupFamily(id) != family) continue;
        for (other.dialogs.items) |d| switch (d.kind) {
            .alert, .confirm, .prompt, .before_unload => {
                const host = hostOf(d.origin) orelse return true;
                if (std.ascii.eqlIgnoreCase(host, my_host)) return true;
            },
            else => {},
        };
    }
    return false;
}

fn hostOf(url: []const u8) ?[]const u8 {
    const uri = std.Uri.parse(url) catch return null;
    const host = uri.host orelse return null;
    return switch (host) {
        .raw => |r| r,
        .percent_encoded => |p| p,
    };
}

/// W9a 적대 리뷰 4·5 회차: 그 탭이 아직 확정되지 않은 이동 중인가(주 프레임 이동이 시작됐는데 새 문서·끝이 아직 없다 — `main_frame_navigating`)
/// — 그동안 보낸 Runtime.evaluate·스크린샷은 Chromium 이 붙잡아 두었다가 새 문서에서 돌렸다(에이전트는 시한으로 답을 받은 뒤).
pub fn navigationUncommitted(surface_id: u64) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    return s.nav_uncommitted;
}

pub fn jsDialogShowing(surface_id: u64) bool {
    if (!surfaces.contains(surface_id)) return false;
    if (ownJsDialog(surface_id)) return true;
    const family = popupFamily(surface_id);
    for (surfaces.keys()) |id| if (id != surface_id and popupFamily(id) == family and ownJsDialog(id)) return true;
    return false;
}

fn ownJsDialog(surface_id: u64) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    for (s.dialogs.items) |d| switch (d.kind) {
        .alert, .confirm, .prompt, .before_unload => return true,
        else => {},
    };
    return false;
}

/// 그 탭의 팝업 가족(뿌리 탭의 id — 팝업이 아니면 자기 id).
fn popupFamily(surface_id: u64) u64 {
    const s = surfaces.getPtr(surface_id) orelse return surface_id;
    return if (s.popup_family != 0) s.popup_family else surface_id;
}

/// 대화상자 중에도 보내는 호출 — 떼기(keyUp·mouseReleased). 누른 뒤 페이지가 대화상자를 띄우면 떼기를 보내야 페이지가 keyup 을 받고
/// 다음 입력이 눌린 채로 시작하지 않는다(3 회차 실측: 대화상자 중 떼기는 곧 답한다 — 스크린샷·놓기는 답하지 않는다).
fn sendsDuringDialog(gpa: std.mem.Allocator, method: []const u8, params: []const u8) bool {
    const key = std.mem.eql(u8, method, "Input.dispatchKeyEvent");
    if (!key and !std.mem.eql(u8, method, "Input.dispatchMouseEvent")) return false;
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, params, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const t = parsed.value.object.get("type") orelse return false;
    if (t != .string) return false;
    return std.mem.eql(u8, t.string, if (key) "keyUp" else "mouseReleased");
}

/// 탭마다 미뤄 둘 호출의 상한 — 넘으면 오래된 것부터 버린다(그 묶음·듣는 이는 이동 때 사라진다).
const max_deferred_calls = 16;

/// 미뤄 둔 정리 호출 하나(인자 소유) — 대화상자가 없고, 확정되지 않은 이동 중이 아니고, 이 줄에서 앞서 보낸 것이 자리를 놓았을 때 보낸다
/// (`flushDeferredCalls`). 메서드는 미뤄도 되는 둘뿐이다 — 답을 버려도 되는 정리 호출(대화상자 중의 놓기, 업로드가 답한 뒤의 떼기·놓기).
const DeferredCall = struct {
    method: DeferredMethod,
    params: []u8,
    /// wire 30: 그 호출을 보낼 frame 세션(다른 사이트 iframe — 비면 root). 인자 안에 둔다(16 진 64 자까지).
    frame_buf: [ws.message.max_devtools_frame_bytes]u8 = undefined,
    frame_len: u8 = 0,
};

const DeferredMethod = enum {
    /// 원격 객체 묶음 놓기(W9b③ 3 회차).
    release_object_group,
    /// 업로드가 단 듣는 이 떼기(W9c③ 적대 리뷰 3·4 회차 — `devtoolsCleanup`).
    call_function_on,

    fn name(self: DeferredMethod) []const u8 {
        return switch (self) {
            .release_object_group => "Runtime.releaseObjectGroup",
            .call_function_on => "Runtime.callFunctionOn",
        };
    }
};

/// 그 탭의 미룬 호출 줄에 넣는다(넘치면 오래된 것을 버린다). 메모리가 없으면 버린다(best effort — 문서가 죽을 때 함께 사라진다).
fn deferCall(gpa: std.mem.Allocator, s: *Surface, method: DeferredMethod, params: []const u8) void {
    deferCallIn(gpa, s, "", method, params);
}

fn deferCallIn(gpa: std.mem.Allocator, s: *Surface, frame: []const u8, method: DeferredMethod, params: []const u8) void {
    if (frame.len > ws.message.max_devtools_frame_bytes) return;
    if (s.deferred_calls.items.len >= max_deferred_calls) gpa.free(s.deferred_calls.orderedRemove(0).params);
    const copy = gpa.dupe(u8, params) catch return;
    var d: DeferredCall = .{ .method = method, .params = copy, .frame_len = @intCast(frame.len) };
    @memcpy(d.frame_buf[0..frame.len], frame);
    s.deferred_calls.append(gpa, d) catch gpa.free(copy);
}

/// 미룬 호출을 보낸다(답은 버린다) — 대화상자가 없고, 확정되지 않은 이동 중이 아니고, 이 줄에서 앞서 보낸 것이 자리를 놓은 탭만. 자리가 없으면 다음
/// tick 에.
fn flushDeferredCalls(gpa: std.mem.Allocator) void {
    for (surfaces.keys(), surfaces.values()) |id, *s| {
        if (s.deferred_calls.items.len == 0 or jsDialogShowing(id)) continue;
        // W9c③ 적대 리뷰 4 회차 N3: 확정되지 않은 이동 중에 보낸 페이지 호출은 Chromium 이 확정까지 붙잡는다(최대 35 초 — `navigationUncommitted`).
        // 「떠나기」 답 뒤 떼기·놓기가 그렇게 둘 다 붙잡혀 그 탭의 자리 둘을 쥐면 에이전트의 다음 op 이 그동안 Busy 였다 — 확정(또는 끝)까지 둔다.
        if (s.nav_uncommitted) continue;
        // 앞서 보낸 것이 아직 자리를 쥐었다(버린 자리 포함 — sidecar 가 답할 때까지) — 이 줄은 그 탭의 자리를 하나만 쓴다(4 회차 N3·L1: 바쁜
        // 페이지에서는 붙잡힌 정리 둘이 자리 둘을 다 쥐었다).
        if (s.deferred_in_flight != 0) {
            if (devtoolsFind(id, s.deferred_in_flight) != null) continue;
            s.deferred_in_flight = 0;
        }
        // tick 마다 탭에 하나씩 — 몰아 보내면 탭의 DevTools 자리(2)를 차 다음 op 의 첫 호출이 Busy 를 받았다(4 회차).
        const d = &s.deferred_calls.items[0];
        if (devtoolsCallIn(gpa, id, d.frame_buf[0..d.frame_len], d.method.name(), d.params, discard_sink)) |call| {
            s.deferred_in_flight = call;
        } else |e| switch (e) {
            error.Busy, error.DialogShowing => continue, // 다음 tick(대화상자는 위에서 걸렀다 — 여기서 다시 미루면 같은 것을 두 번 담는다)
            else => {}, // 보낼 수 없다(탭이 준비 안 됨 등) — 버린다
        }
        gpa.free(s.deferred_calls.orderedRemove(0).params);
    }
}

var discard_ctx: u8 = 0;
/// 답을 버리는 sink(미룬 놓기).
const discard_sink: DevtoolsSink = .{ .ctx = &discard_ctx, .done = &discardDone };
fn discardDone(_: *anyopaque, _: u32, _: DevtoolsOutcome, _: []const u8) void {}

/// W9c③ 적대 리뷰 4 회차 L1: 답을 기다리지 않는 정리 호출(업로드의 듣는 이 떼기 `Runtime.callFunctionOn`·묶음 놓기 `Runtime.releaseObjectGroup`)
/// — 그 탭의 미룬 줄에 넣는다(`flushDeferredCalls` 가 대화상자·확정되지 않은 이동이 없고 자리가 날 때, 탭마다 하나씩 보낸다 — 답은 버리고 자리는
/// sidecar 가 답할 때까지 센다). 업로드는 답을 낸 **뒤** 이것으로 정리한다: 정리를 기다리면 바쁜 페이지에서 놓기가 붙잡혀 정해진 답이 맨 시한(-32004)이
/// 됐다. 그 밖의 메서드·모르는 탭·엔진이 멈춘 탭은 버린다(정리는 best effort — 묶음·듣는 이는 문서와 함께 사라진다).
pub fn devtoolsCleanup(gpa: std.mem.Allocator, surface_id: u64, method: []const u8, params: []const u8) void {
    devtoolsCleanupIn(gpa, surface_id, "", method, params);
}

/// `devtoolsCleanup` 와 같되 그 frame 세션으로(wire 30 — 다른 사이트 iframe 의 업로드가 그 세션에 단 듣는 이·묶음). sidecar 는 그 세션이 이미 없으면
/// 새로 붙지 않고 버린다(객체는 세션과 함께 사라졌다 — 공격 A1-6).
pub fn devtoolsCleanupIn(gpa: std.mem.Allocator, surface_id: u64, frame: []const u8, method: []const u8, params: []const u8) void {
    const which: DeferredMethod = if (std.mem.eql(u8, method, "Runtime.releaseObjectGroup"))
        .release_object_group
    else if (std.mem.eql(u8, method, "Runtime.callFunctionOn"))
        .call_function_on
    else
        return;
    const s = surfaces.getPtr(surface_id) orelse return;
    if (!s.created or state == .off or state == .failed) return;
    deferCallIn(gpa, s, frame, which, params);
}

/// W9c③ 적대 리뷰 3 회차: 보낸 호출의 시한을 지금부터 `wait_ms` 로 줄인다(늘리지 않는다). 업로드의 넣은 뒤 읽기 — 붙잡혀도(응답이 늦은 이동) 요청
/// 시한보다 먼저 끝나 「넣었다」 로 답하게. 끝난 호출·버린 자리는 그대로.
pub fn devtoolsLimitWait(surface_id: u64, call: u32, wait_ms: i64) void {
    const i = devtoolsFind(surface_id, call) orelse return;
    if (devtools_pending[i]) |*p| if (p.sink != null) {
        p.deadline_ms = @min(p.deadline_ms, monotonicNow() + wait_ms);
    };
}

/// W9a②: 답을 기다리지 않는 호출(`Runtime.terminateExecution` — 시한이 지난 executeScript 를 멈춘다). 대화상자 중에는 `DialogShowing`
/// (보내지 않는다 — 답한 뒤 나머지 스크립트를 죽였다, 계획 공격 3 회차), 자리가 없으면 `Busy`(부른 쪽이 잠깐 뒤 다시).
pub fn devtoolsFireAndForget(gpa: std.mem.Allocator, surface_id: u64, method: []const u8, params: []const u8) DevtoolsCallError!void {
    _ = try devtoolsCall(gpa, surface_id, method, params, discard_sink);
}

/// W9b③: DevTools 로 보내는 진짜 입력이 활성을 주는가(sidecar 와 같은 규칙 — `new_tab.devtoolsInputActivates`).
pub const devtoolsInputActivates = ws.new_tab.devtoolsInputActivates;

/// W9b③: 에이전트가 탭에 진짜 누름·키를 보냈다 — 사람의 입력처럼 새 탭 장 하나(그 페이지가 새 탭을 열 수 있게). 2026-11-17 A3: 사용자 탭에도 —
/// `pane` 은 그 장으로 열린 새 탭의 주인이 될 pane.
pub fn grantNewTabCredit(gpa: std.mem.Allocator, surface_id: u64, pane: u64) void {
    const s = surfaces.getPtr(surface_id) orelse return;
    s.agent_new_tab_credits.grant(monotonicNow());
    s.agent_credit_pane = pane;
    // sidecar 도 장을 쥔다(팝업을 만들지는 sidecar 가 먼저 정한다) — 같은 관이라 뒤따르는 DevTools 입력보다 먼저 닿는다.
    if (s.created and (state == .running or state == .starting)) send(gpa, .{ .new_tab_credit = surface_id });
}

/// 그 탭의 배치를 숨김으로 sidecar 에 보냈는가(기록의 `hidden` — 창의 배치가 매 tick 맞춘다). 기록이 없으면 null(아직 배치되지 않았다).
/// `browser.show` 가 보인 탭의 배치가 sidecar 로 갔는지 볼 때 쓴다 — 곧 이은 op 이 `hidden` 페이지를 보지 않게.
pub fn layoutHidden(surface_id: u64) ?bool {
    const s = surfaces.getPtr(surface_id) orelse return null;
    return s.record.hidden;
}

/// 워크스페이스 저장이 그 탭의 주소를 고르는 데 쓰는 엔진 쪽 사실(규칙은 L2 `workspace.browserTermUrl` 하나 — 여기는 사실만). `open` 은
/// 보낸 이동이 아직 열려 있는가 — 브라우저를 만드는 중(만들어지면 `last_url` 로 보낸다), 진행 중, 오류 페이지로 끝났다. 다운로드·204 처럼
/// 문서 없이 끝난 이동은 거짓(다음 실행마다 그 파일을 다시 받지 않게). 모르는 탭(한 번도 배치되지 않았다)은 null.
pub fn requestFacts(surface_id: u64) ?maru.session.workspace.BrowserUrlFacts.EngineRequest {
    const s = surfaces.getPtr(surface_id) orelse return null;
    return .{ .address = shownOf(s), .requested = s.last_url, .open = !s.created or s.nav_pending or s.request_failed };
}

/// W9b③: 그 탭의 브라우저가 만들어졌고, 빈 페이지가 아닌 주소에서 불러오기를 몇 번 끝냈는가(`browser.open` 이 첫 불러오기를
/// 기다린다). 모르는 탭은 null.
pub fn pageState(surface_id: u64) ?struct { created: bool, loads: u32, url: []const u8 } {
    const s = surfaces.getPtr(surface_id) orelse return null;
    return .{ .created = s.created, .loads = s.page_loads, .url = s.url orelse "" };
}

/// W9b③: 그 탭에 물은 닫기가 어디까지 왔는가 — `asked` 면 페이지가 떠나기 확인으로 물었다(사용자가 그 탭에서 정한다).
pub const CloseAskPhase = enum { none, asking, asked, closed, stayed };
pub fn closeAskPhase(surface_id: u64) CloseAskPhase {
    const s = surfaces.getPtr(surface_id) orelse return .none;
    return switch (s.close_ask) {
        .none => .none,
        .asking => .asking,
        .asked => .asked,
        .closed => .closed,
        .stayed => .stayed,
    };
}

/// W9b③: 에이전트가 묻는 닫기(`browser.close`) — `askClose` 와 같되, 창의 마지막 탭이 돼도 창·앱 닫기로 번지지 않게 표시한다.
pub fn askCloseByAgent(gpa: std.mem.Allocator, surface_id: u64, now_ms: i64) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    // 사람이 이미 묻는 중이면 그 닫기에 끼지 않는다(표시를 덮지 않는다 — 사람의 닫기는 창으로 번질 수 있다).
    if (s.close_ask == .asking or s.close_ask == .asked) return true;
    if (!askClose(gpa, surface_id, now_ms)) return false;
    s.close_ask_agent = true;
    s.agent_input_ms = monotonicNow(); // W9c②: 이 닫기의 떠나기 확인은 에이전트 것이다(그 에이전트가 답할 수 있다)
    return true;
}

/// 그 물은 닫기를 에이전트가 했는가(W9b③).
pub fn closeAskedByAgent(surface_id: u64) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    return s.close_ask_agent;
}

/// 창 배치 하나를 맞춘다(창 tick 의 web 전이 계산에서, OSR 대상 탭마다).
pub fn ensure(gpa: std.mem.Allocator, layout: plan.Layout, scale_milli: u32, now_ms: i64) void {
    gpa_ref = gpa;
    var commands: std.ArrayList(plan.Command) = .empty;
    defer commands.deinit(gpa);
    const existing = surfaces.getPtr(layout.surface_id);
    const fresh = (plan.reconcile(if (existing) |s| &s.record else null, layout, scale_milli, &commands, gpa) catch return) orelse null;
    if (fresh) |record| {
        surfaces.put(gpa, layout.surface_id, .{ .record = record, .stopped_notice_pending = latched != null, .page_opened = takePageOpened(layout.surface_id) }) catch return;
        surfaces.getPtr(layout.surface_id).?.console.latchAtBirth(takeConsoleBirth(layout.surface_id)); // W9c① 3 회차 F1
        reconcileNetwork(gpa, layout.surface_id, surfaces.getPtr(layout.surface_id).?); // W9d①: 기록보다 먼저 온 grant(에이전트 탭의 태어남)
        reconcileBody(gpa, layout.surface_id, surfaces.getPtr(layout.surface_id).?); // W9d②
        // 판정자 전용(`MARU_WEB_OSR_TEST_URL`): 새 탭을 이 주소로 연다 — 스모크가 sidecar 까지의 경로(띄우기·handshake·
        // 생성·이동)를 시험 서버가 받은 요청으로 확인한다. 제품 사용자가 켤 이유는 없다.
        // `MARU_WEB_OSR_TEST_URL_FIRST_ONLY` 면 첫 탭만 — 뒤에 열린 탭의 첫 이동(새 탭 줄의 주소)과 경주하지 않게(소스 보기 단계).
        if (std.c.getenv("MARU_WEB_OSR_TEST_URL")) |test_url| if (std.c.getenv("MARU_WEB_OSR_TEST_URL_FIRST_ONLY") == null or surfaces.count() == 1)
            navigate(gpa, layout.surface_id, std.mem.span(test_url));
    }
    if (commands.items.len == 0) return;
    if (latched != null) return; // 멈췄다 — 새로 띄우지 않는다
    if (state == .off) start(now_ms);
    for (commands.items) |command| {
        // 이 크기로 그리라고 보냈다 — 다른 크기 링(크기 변경 전환 프레임)에서는 꺼내지 않는다(W3c).
        switch (command) {
            .create => |c| if (surfaces.getPtr(c.browser)) |s| s.view.expect(pixels(c.size.width, c.size.scale), pixels(c.size.height, c.size.scale)),
            .resize => |c| if (surfaces.getPtr(c.browser)) |s| s.view.expect(pixels(c.size.width, c.size.scale), pixels(c.size.height, c.size.scale)),
            .set_hidden => {},
        }
        sendCommand(gpa, command);
    }
}

/// DIP × scale — CEF 가 그 크기로 그린 장의 픽셀 수(반올림).
fn pixels(dip: u32, scale: f32) u32 {
    return @intFromFloat(@round(@as(f32, @floatFromInt(dip)) * scale));
}

/// 이동(주소창·복원·링크). 아직 만들어지지 않았으면 만든 뒤 보낸다.
pub fn navigate(gpa: std.mem.Allocator, surface_id: u64, url: []const u8) void {
    navigateAs(gpa, surface_id, url, false);
}

/// `user` — 사용자가 주소창에 친 이동이다(sidecar 가 사람의 탭 사용으로 센다 — `human_use.touchOf`, 흉내의 사람 입력 풀림; 막기·가짜 규칙의 예외는
/// 아니다 — 옛 D2 는 사용자 결정 2026-11-18 「그것까지 넓히기」·「막기도 넓히기」 로 걷었다). 복원·에이전트·재생 이동은 거짓.
fn navigateAs(gpa: std.mem.Allocator, surface_id: u64, url: []const u8, user: bool) void {
    const s = surfaces.getPtr(surface_id) orelse return;
    const owned = gpa.dupe(u8, url) catch return;
    if (s.last_url) |old| gpa.free(old);
    s.last_url = owned;
    s.request_failed = false;
    if (s.created) {
        send(gpa, .{ .navigate = .{ .browser = surface_id, .url = url, .user = user } });
        s.nav_pending = true;
        s.nav_saw_loading = false;
    }
}

/// 사용자가 주소창에서 이 탭을 옮긴다 — 사용자의 몰기를 먼저 적고(`noteUserNavigation` — 설정이 꺼졌으면 네트워크 지켜보기를 그때 좁혀 sidecar 에
/// 보낸다) 그다음 이동을 보낸다(W9d① 적대 리뷰 3 회차 W2: 주소창 길만 이동을 먼저 보내 좁힌 `net_watch` 가 그 뒤에 갔다 — 누름·키·뒤로·끌기는
/// 이미 좁히기가 먼저다).
pub fn userNavigate(gpa: std.mem.Allocator, surface_id: u64, url: []const u8) void {
    noteUserNavigation(surface_id);
    navigateAs(gpa, surface_id, url, true); // 사람의 이동(사람의 탭 사용 — `human_use.touchOf`)
}

/// W9a: 에이전트의 `browser.navigate` — 이동을 보내고 그 끝을 지켜본다(`agentNavState`). 사용자의 이동이 아니다(`noteUserNavigation` 을
/// 부르지 않는다 — 에이전트가 연 다운로드를 사용자의 것으로 치지 않는다). 모르는 탭(한 번도 배치되지 않았다)이면 거짓.
pub fn agentNavigate(gpa: std.mem.Allocator, surface_id: u64, url: []const u8) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    // 브라우저가 아직 없다(페이지가 스스로 닫았다·만들어지는 중) — 보낼 곳이 없어 25 초를 기다렸다(적대 리뷰 1 회차).
    if (!s.created) return false;
    s.agent_nav = .{ .active = true, .saw_loading = s.loading };
    s.agent_input_ms = monotonicNow(); // W9c②: 이동이 부른 떠나기 확인은 에이전트 것이다
    navigate(gpa, surface_id, url);
    return true;
}

/// W9a: 지켜보는 이동의 지금 상태(모르는 탭은 null — 닫혔다).
pub fn agentNavState(surface_id: u64) ?AgentNav {
    const s = surfaces.getPtr(surface_id) orelse return null;
    return s.agent_nav;
}

/// W9a: navigate op 이 끝났다 — 지켜보기를 멈춘다.
pub fn endAgentNav(surface_id: u64) void {
    const s = surfaces.getPtr(surface_id) orelse return;
    s.agent_nav = .{};
}

/// 사용자가 주소창에서 이 탭을 이동시켰다(W10a) — 친 주소가 곧바로 파일이면(문서를 커밋하지 않는다) 사용자가 시작한 다운로드다. 복원·
/// 페이지가 연 새 탭의 이동은 부르지 않는다. 주소가 문서를 열면 `page_started` 가 지운다.
pub fn noteUserNavigation(surface_id: u64) void {
    const s = surfaces.getPtr(surface_id) orelse return;
    s.download_gesture_ms = monotonicNow();
    s.user_action_ms = monotonicNow(); // W9c②: 이동이 부른 떠나기 확인은 사용자 것이다
    s.console.userDrove(); // W9c① 4 회차 D: 사용자가 이 탭으로 다른 곳에 간다 — 태어날 때의 콘솔 묶음을 푼다(첫 읽기 전이면)
    networkUserDrove(surface_id, s); // W9d①: 같은 까닭으로 네트워크의 태어날 때의 시작점도 첫 읽기로 미룬다
    // W10c: 사용자가 이 탭을 쓴다 — 페이지가 연 빈 탭이어도 이제 사용자의 탭이다(주소창에 친 파일 주소에 그 탭이 닫혔다 — 적대
    // 리뷰 2 회차). 미뤄 둔 닫기도 거둔다(3 회차).
    s.page_opened = false;
    s.download_blank = false;
}

/// 사람이 방금 이 페이지를 누르거나 키를 쳤는가 — 누른 링크의 이동이 확정될 만큼의 사이다. 그 뒤에 에이전트가 손댔으면 아니다.
pub fn pressedLately(surface_id: u64, now_ms: i64) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    return s.last_user_input_ms > s.agent_input_ms and now_ms - s.last_user_input_ms <= ws.new_tab.activation_ms;
}

test "service view: 사람이 방금 누른 페이지만 누른 것으로 친다 — 오래됐거나 그 뒤에 에이전트가 손댔으면 아니다" {
    const gpa = std.testing.allocator;
    defer testForget(gpa);
    try testHold(gpa, 7);
    defer _ = surfaces.swapRemove(7);
    try std.testing.expect(!pressedLately(7, 10_000) and !pressedLately(8, 10_000));
    surfaces.getPtr(7).?.last_user_input_ms = 10_000;
    try std.testing.expect(pressedLately(7, 10_000 + ws.new_tab.activation_ms));
    try std.testing.expect(!pressedLately(7, 10_001 + ws.new_tab.activation_ms));
    surfaces.getPtr(7).?.agent_input_ms = 10_500;
    try std.testing.expect(!pressedLately(7, 11_000));
}

/// 이 탭의 다운로드용 사용자 동작 시각 — 페이지 입력과 다운로드만의 것 중 나중 것, 그 뒤로 새 문서가 오지 않았을 때만.
fn downloadGestureMs(s: *const Surface) i64 {
    const t = @max(s.last_user_input_ms, s.download_gesture_ms);
    return if (t > s.last_nav_ms) t else std.math.minInt(i64) / 2;
}

/// 이 탭의 다운로드용 **에이전트** 동작 시각(2026-11-17) — 에이전트가 이 탭을 움직인 때(`agent_input_ms` — 누름·키·이동·스크립트·업로드
/// 넣기·대화상자 답, 읽기는 아니다)와 연 탭에서 물려받은 것 중 나중 것, 그 뒤로 새 문서가 오지 않았을 때만(사람과 같은 규칙).
fn agentDownloadMs(s: *const Surface) i64 {
    const t = @max(s.agent_input_ms, s.agent_download_ms);
    return if (t > s.last_nav_ms) t else std.math.minInt(i64) / 2;
}

/// 사용자의 뒤로·앞으로·새로고침(주소창 단추·⌘←/→/R·마우스 3·4 단추 — 부르는 곳은 모두 사용자 입력이다).
pub fn navAction(gpa: std.mem.Allocator, surface_id: u64, action: ws.message.NavActionKind) void {
    const s = surfaces.getPtr(surface_id) orelse return;
    s.user_action_ms = monotonicNow(); // W9c②: 이것이 부른 떠나기 확인은 사용자 것이다
    s.console.userDrove(); // W9c① 4 회차 D: 뒤로 가면 사용자가 그 탭으로 지나온 곳일 수 있다
    networkUserDrove(surface_id, s); // W9d①
    if (s.created) send(gpa, .{ .nav_action = .{ .browser = surface_id, .action = action, .user = true } }); // 부르는 곳은 모두 사용자다(사람의 탭 사용 — `human_use.touchOf`)
}

/// P0-2: 앱 전역 찾기 번호(0 은 「없음」이라 건너뛴다).
var next_find_request: u32 = 0;

/// P0-2: 그 탭에서 페이지 찾기(사용자의 ⌘F 글·Enter·⌘G — 창이 정했다). 그 탭의 브라우저가 만들어졌을 때만 보낸다 — 아직이면 `not_ready`
/// (창의 tick 이 다음에 다시 낸다 — 쥐었다 늦게 보내지 않는다: 만들어지기 전의 글이 그 사이 바뀔 수 있다). 대소문자 무시, 글이 바뀌었거나
/// 멈춘 뒤면 sidecar(CEF)가 새로 찾는다.
pub fn find(gpa: std.mem.Allocator, surface_id: u64, text: []const u8, forward: bool) FindSend {
    const s = surfaces.getPtr(surface_id) orelse return .not_ready;
    if (!s.created) return .not_ready;
    next_find_request +%= 1;
    if (next_find_request == 0) next_find_request = 1;
    const request = next_find_request;
    if (!trySend(gpa, .{ .find = .{ .browser = surface_id, .request = request, .forward = forward, .text = text } })) return .refused;
    s.find_request = request;
    s.find_answer = null;
    return .{ .sent = request };
}

/// P0-2: 그 탭의 찾기를 멈추고 하이라이트를 지운다 — **그 탭의 지금 찾기가 `request` 일 때만**(다른 창이 낸 찾기를 지우지 않는다).
/// `keep_selection` 이면 지금 일치는 선택으로 남긴다(닫힌 오버레이의 ⌘G).
pub fn findStop(gpa: std.mem.Allocator, surface_id: u64, request: u32, keep_selection: bool) void {
    const s = surfaces.getPtr(surface_id) orelse return;
    if (request == 0 or s.find_request != request) return;
    s.find_request = 0;
    s.find_answer = null;
    if (s.created) send(gpa, .{ .find_stop = .{ .browser = surface_id, .keep_selection = keep_selection } });
}

/// P0-2: 그 번호의 찾기가 그 탭에 아직 살아 있는가 — 브라우저가 새로 만들어졌거나(sidecar 재시작) 멈췄으면 거짓이라 창이 다시 낸다.
pub fn findLive(surface_id: u64, request: u32) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    return request != 0 and s.created and s.find_request == request;
}

/// P0-2: 그 탭의 지금 찾기의 마지막 답(없으면 null).
pub fn findAnswer(surface_id: u64) ?FindAnswer {
    const s = surfaces.getPtr(surface_id) orelse return null;
    return s.find_answer;
}

/// W9c②: 에이전트가 이 탭을 움직였다(앱의 DevTools op 이 누름·키·이동·스크립트를 보낼 때 — `app_host_abi`). 그 뒤 5 초 안의 대화상자는
/// 에이전트 것으로 본다.
pub fn noteAgentInput(surface_id: u64) void {
    const s = surfaces.getPtr(surface_id) orelse return;
    s.agent_input_ms = monotonicNow();
}

/// W9c②: 사용자가 페이지 밖에서 이 탭을 움직였다 — 대화상자 sheet 에 답했다 등(창이 부른다). 페이지 입력 시각은 건드리지 않는다.
pub fn noteUserAction(surface_id: u64) void {
    const s = surfaces.getPtr(surface_id) orelse return;
    s.user_action_ms = monotonicNow();
}

/// W9c① 4 회차 D: 이 입력으로 사용자가 페이지를 몰 수 있는가 — 누름·키·글·편집·조합. 포인터 이동·휠은 지켜보는 일이라 아니다.
fn drivesPage(message: Message) bool {
    return switch (message) {
        .mouse => |m| m.kind != .move and m.kind != .leave,
        .wheel => false,
        else => true,
    };
}

/// 입력(W4b·W4c — 라우팅은 창이 정했다). 만들어졌고 sidecar 가 돌 때만 보낸다 — 입력은 쥐었다가 늦게 보낼 것이 아니다(첫
/// 프레임 전 입력은 렌더러도 버린다 — W4a 실측). 보냈으면 true.
pub fn sendInput(gpa: std.mem.Allocator, message: Message) bool {
    return sendInputAs(gpa, message, true);
}

/// 앱이 스스로 만든 입력(키 대상이 옮겨 갈 때의 조합 마침 등) — 사용자 시각을 찍지 않는다(W9c② 적대 리뷰 3 회차: 에이전트가 연 앞 팝업으로
/// 키가 옮겨 갈 때 보낸 조합 마침이 사용자 입력이 되어 팝업의 alert 가 거절됐다).
pub fn sendAppInput(gpa: std.mem.Allocator, message: Message) bool {
    return sendInputAs(gpa, message, false);
}

fn sendInputAs(gpa: std.mem.Allocator, message: Message, from_user: bool) bool {
    const browser: u64 = switch (message) {
        .mouse => |m| m.browser,
        .wheel => |m| m.browser,
        .key => |m| m.browser,
        .capture_lost, .ime_cancel_composition => |b| b,
        .ime_set_composition => |m| m.browser,
        .ime_commit_text => |m| m.browser,
        .ime_finish_composing => |m| m.browser,
        .edit_command => |m| m.browser,
        else => return false,
    };
    const s = surfaces.getPtr(browser) orelse return false;
    if (!s.created or state != .running) return false;
    // W9c② 적대 리뷰 1 회차: 대화상자의 원인을 가르는 사용자 시각은 입력의 종류를 가리지 않는다 — 스크롤·포인터 이동·떼기도 페이지
    // 처리기(scroll·mouseover·mouseup)가 대화상자를 띄운다(전에는 에이전트 것으로 봐 에이전트가 답했다). `last_user_input_ms`(datalist·
    // 다운로드의 몸짓 판정)는 그대로 둔다. 2 회차: 앱이 스스로 만든 입력은 찍지 않는다 — 수식 키를 누르면 같은 자리로 hover 를 다시
    // 보내고(터미널에 대문자를 치는 사용자), 창이 키를 잃으면 leave 를, 끌기가 끝나면 capture_lost·조합 취소를 보낸다(그래서 에이전트 자신의
    // 대화상자가 거절됐다). 포인터 이동은 자리가 바뀐 것만.
    const user_made = switch (message) {
        .mouse => |m| switch (m.kind) {
            .move => blk: {
                const moved = if (s.last_move_point) |p| p.x != m.point.x or p.y != m.point.y else true;
                s.last_move_point = m.point;
                break :blk moved;
            },
            // 자리는 지우지 않는다 — 창이 키를 잃어 보낸 leave 뒤 수식 키의 같은 자리 hover 를 「움직임」 으로 셌다(3 회차).
            .leave => false,
            else => true,
        },
        .capture_lost, .ime_cancel_composition => false,
        else => true,
    };
    if (from_user and user_made) s.user_action_ms = monotonicNow();
    // W9c① 4 회차 D: 사용자가 페이지를 누르거나 쳤다 — 에이전트가 연 탭이어도 이제 사용자가 몰 수 있다(링크·검색 칸으로 제 사이트에 간다).
    // 첫 읽기 전이면 태어날 때의 콘솔 묶음을 푼다. 포인터 이동·휠은 빼다 — 에이전트가 하는 일을 지켜보는 사용자의 hover·스크롤로는 다른
    // 사이트에 가지 않는데, 풀면 첫 읽기 전에 페이지가 스스로 옮겨 간 앞 문서의 오류가 사라진다(3 회차 F1).
    if (from_user and user_made and drivesPage(message)) {
        s.console.userDrove();
        networkUserDrove(browser, s); // W9d①
    }
    // 앱이 만든 입력은 페이지 입력 시각도 건드리지 않는다 — 조합 마침의 글은 사용자가 칠 때 이미 찍혔다(3 회차).
    const kept_input_ms = s.last_user_input_ms;
    defer if (!from_user) {
        s.last_user_input_ms = kept_input_ms;
    };
    switch (message) {
        .mouse => |m| if (m.kind == .down) {
            s.new_tab_credits.grant(monotonicNow());
            s.last_user_input_ms = monotonicNow();
            // W6m②: 칸 밖 본문 누름은 열린 제안 목록을 닫는다(Chrome 도 팝업 밖 누름에 닫는다) — 대리 스크립트의 닫기에만 기대면
            // 그 처리기를 지운 페이지(`document.open`)의 목록이 남았다(적대 검증 4 차). 칸 안은 두다 — 닫으면 페이지가 다시 보낼
            // 때까지 창이 숨었다 뜨며 깜빡였다(5 차).
            if (s.datalist) |d| if (!pointInRect(m.point, d.field)) dropDatalist(gpa, s);
        },
        .key => |k| {
            s.last_user_input_ms = monotonicNow();
            if (ws.new_tab.grantsActivation(k.kind, k.windows_key_code, k.native_key_code)) s.new_tab_credits.grant(monotonicNow());
        },
        .edit_command => s.last_user_input_ms = monotonicNow(),
        .ime_set_composition => |m| {
            s.last_user_input_ms = monotonicNow();
            if (!s.composing) s.ime_bounds = null; // 새 조합 — 옛 사각형을 쓰지 않는다
            s.composing = m.text.len > 0;
        },
        .ime_commit_text, .ime_finish_composing => {
            s.last_user_input_ms = monotonicNow();
            s.composing = false;
        },
        .ime_cancel_composition => {
            if (!s.composing) return false; // 조합이 없으면 취소는 선택을 지운다 — 보내지 않는다
            s.composing = false;
        },
        else => {},
    }
    send(gpa, message);
    return true;
}

/// ⌘←·⌘→ 를 페이지에 먼저 물을 수 있는가 — 칸 안이면 줄 처음·끝으로 가고, 아무도 안 쓰면 `history_key` 로 돌아온다. 브라우저가 없거나
/// 렌더러가 죽었거나 JS 대화상자로 멈췄거나 `<select>` 목록이 열려 있으면 키가 돌아오지 않는다 — 그때는 묻지 않고 곧바로 이동한다(예전 동작).
pub fn pageTakesKeys(surface_id: u64) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    return s.created and state == .running and !s.renderer_dead and !popupOpen(surface_id) and !jsDialogShowing(surface_id);
}

/// 안 쓴 ⌘←(거짓)·⌘→(참) — 한 번.
pub fn takeHistoryKey(surface_id: u64) ?bool {
    const s = surfaces.getPtr(surface_id) orelse return null;
    defer s.history_key = null;
    return s.history_key;
}

const max_prints = 3;

/// 그 탭을 인쇄한다 — sidecar 가 PDF 로 만들어 `print_ready` 로 답한다. 브라우저가 없거나 렌더러가 죽었거나 JS 대화상자로 멈췄으면 false.
pub fn print(gpa: std.mem.Allocator, surface_id: u64) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    if (!s.created or state != .running or s.renderer_dead or jsDialogShowing(surface_id)) return false;
    noteUserAction(surface_id);
    send(gpa, .{ .print = surface_id });
    return true;
}

/// 인쇄 창으로 띄울 PDF 의 경로(가져간 쪽이 지운다).
pub fn takePrint(surface_id: u64, buf: []u8) ?[]const u8 {
    const s = surfaces.getPtr(surface_id) orelse return null;
    if (s.prints_len == 0) return null;
    const job = s.prints[0];
    s.prints_len -= 1;
    std.mem.copyForwards(u32, s.prints[0..s.prints_len], s.prints[1 .. s.prints_len + 1]);
    return printPath(buf, job);
}

pub const DeadPage = enum { none, reloaded, stopped };

/// 스스로 다시 부른 뒤 이 안에 또 죽으면 되풀이하지 않는다 — 열 때마다 죽는 페이지를 끝없이 부르지 않게.
const dead_reload_gap_ms: i64 = 60_000;
/// 다시 불렀는데 이 안에 새 이동이 시작되지 않으면 살리지 못한 것이다(폼을 보낸 결과 페이지는 Chromium 이 다시 보내기 확인을 거치며 멈춘다).
const dead_reload_wait_ms: i64 = 5_000;

/// 렌더러가 죽은 탭은 마지막 그림에 멈춘 채 누름도 키도 받지 않는다 — 사람이 보는 탭이면 한 번 스스로 다시 부른다. 숨은 탭은 보일 때 한다(아무도
/// 보지 않는 페이지를 뒤에서 다시 돌리지 않는다). 창이 tick 마다 부르고 답을 안내로 띄운다: `reloaded` 는 새 문서가 선 뒤 한 번, `stopped` 는 되풀이해
/// 죽거나 다시 불러도 살아나지 않은 때 한 번 — 그 뒤로는 사람이 부른다.
pub fn recoverDeadPage(gpa: std.mem.Allocator, surface_id: u64, now_ms: i64) DeadPage {
    const s = surfaces.getPtr(surface_id) orelse return .none;
    switch (s.dead_page) {
        .none => return .none,
        .pending => {
            if (!s.created or state != .running or s.record.hidden) return .none;
            if (s.dead_reload_ms) |last| if (now_ms - last < dead_reload_gap_ms) {
                s.dead_page = .none;
                return .stopped;
            };
            s.dead_page = .reloading;
            s.dead_reload_ms = now_ms;
            send(gpa, .{ .nav_action = .{ .browser = surface_id, .action = .reload } }); // 사람이 부른 것이 아니다
            return .none;
        },
        .reloading => {
            if (s.renderer_dead and now_ms - s.dead_reload_ms.? < dead_reload_wait_ms) return .none;
            s.dead_page = .none;
            return if (s.renderer_dead) .stopped else .reloaded;
        },
    }
}

/// 새 이동이 시작됐다 — 렌더러가 다시 산다. 사람이 먼저 움직였으면 스스로 부르지 않는다.
fn pageAlive(s: *Surface) void {
    s.renderer_dead = false;
    if (s.dead_page == .pending) s.dead_page = .none;
}

pub fn takePrintFailed(surface_id: u64) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    defer s.print_failed = false;
    return s.print_failed;
}

fn printPath(buf: []u8, job: u32) ?[:0]const u8 {
    var profile_buf: [std.fs.max_path_bytes]u8 = undefined;
    const profile = profileDir(&profile_buf) orelse return null;
    return std.fmt.bufPrintSentinel(buf, "{s}/{s}/{d}.pdf", .{ profile, ws.message.PrintReady.dir_name, job }, 0) catch null;
}

/// 시험용 — 버린 PDF 의 수(시험은 실제 홈의 파일을 건드리지 않는다).
var test_prints_discarded: usize = 0;

fn discardPrint(job: u32) void {
    if (builtin.is_test) {
        test_prints_discarded += 1;
        return;
    }
    var buf: [std.fs.max_path_bytes + 64]u8 = undefined;
    if (printPath(&buf, job)) |path| _ = std.c.unlink(path);
}

/// 띄우지 못한 PDF 를 버린다 — 탭이 닫혔거나, sidecar 가 새로 떠 번호를 처음부터 다시 매긴다(옛 번호가 새 파일을 가리키지 않게).
fn dropPrints(s: *Surface) void {
    for (s.prints[0..s.prints_len]) |job| discardPrint(job);
    s.prints_len = 0;
}

/// 페이지에 조합이 열려 있다고 보는가.
pub fn composing(surface_id: u64) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    return s.composing;
}

/// 키 포커스(W4c). 원하는 값을 기억하고 만들어졌으면 곧바로 보낸다 — 만들어지기 전이거나 sidecar 가 다시 떠도
/// `browser_created` 에서 되살린다(안 그러면 새 브라우저는 포커스 없이 키를 버린다).
pub fn setFocus(gpa: std.mem.Allocator, surface_id: u64, value: bool, window: usize) void {
    const s = surfaces.getPtr(surface_id) orelse return;
    // 포커스 바뀜은 찍지 않는다 — sheet 가 키를 가져가고·팝업을 앞에 놓고·에이전트가 탭을 닫아도 바뀐다(W9c② 적대 리뷰 2 회차: 에이전트 자신의
    // 후속 alert 가 거절됐다). 사용자가 다른 곳을 눌러 생긴 blur 의 alert 는 놓친다(문서 — 드물다).
    if (value) {
        s.focus_owner = window;
    } else {
        if (s.focus_owner != window) return; // 다른 창이 이미 포커스를 가져갔다
        s.focus_owner = 0;
        s.composing = false; // 포커스를 잃으면 Chromium 이 조합을 확정한다
    }
    s.focused = value;
    if (s.created and state == .running) send(gpa, .{ .set_focus = .{ .browser = surface_id, .value = value } });
}

/// 마지막 IME 조합 사각형(view DIP). 없으면 null.
pub fn imeBounds(surface_id: u64) ?ws.message.Rect {
    const s = surfaces.getPtr(surface_id) orelse return null;
    return s.ime_bounds;
}

/// 이 탭이 원하는 커서와 그 세대(없는 탭이면 null).
pub fn cursor(surface_id: u64) ?Cursor {
    const s = surfaces.getPtr(surface_id) orelse return null;
    return .{ .cursor = s.cursor, .generation = s.cursor_generation };
}

/// 사용자가 닫는 탭 하나를 페이지에 묻는다(W6j — 떠나기 확인). 물을 수 없으면(sidecar 가 돌지 않는다·브라우저가 아직 없다·
/// 페이지가 이미 닫혔다) false — 호출자가 곧바로 닫는다. 이미 묻는 중이면 다시 보내지 않는다(CEF 도 한 번만 묻는다).
pub fn askClose(gpa: std.mem.Allocator, surface_id: u64, now_ms: i64) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    if (state != .running or !s.created or s.page_closed) return false;
    switch (s.close_ask) {
        // 이미 묻는 중 — 사람이 닫기를 골랐으면 사람의 닫기다(창의 마지막 탭이면 창을 닫는다, W9b③).
        .asking, .asked => {
            s.close_ask_agent = false;
            return true;
        },
        .none, .closed, .stayed => {},
    }
    s.close_ask = .asking;
    s.close_ask_agent = false;
    s.close_ask_since_ms = now_ms;
    // W10c: 받던 다운로드가 있으면 닫지 않고 about:blank 로 보낸다(떠나기 확인은 이동에도 온다). 새 문서가 오면 닫힌 것으로 보고, 탭이
    // 사라지면 `destroy` 가 브라우저를 숨겨 남긴다.
    if (web_downloads.unfinishedFor(surface_id) > 0) {
        s.close_park = true;
        send(gpa, .{ .navigate = .{ .browser = surface_id, .url = "about:blank" } });
    } else {
        s.close_park = false;
        send(gpa, .{ .close_asking = surface_id });
    }
    return true;
}

/// 물은 닫기의 결과를 꺼낸다(W6j — 창의 tick). `closed`·`timed_out` 이면 창이 그 탭을 닫는다(강제 — `destroy`), `stayed` 는
/// 보고만 한다. 꺼내면 지운다. sidecar 가 내려갔으면(다시 뜨면 그 페이지를 되살린다) 시한을 기다리지 않는다 — 사용자는 닫기를 골랐다.
pub fn takeCloseAsk(surface_id: u64, now_ms: i64) CloseAskOutcome {
    const s = surfaces.getPtr(surface_id) orelse return .none;
    switch (s.close_ask) {
        .none => return .none,
        .asked => return .waiting,
        .closed => {
            s.close_ask = .none;
            return .closed;
        },
        .stayed => {
            s.close_ask = .none;
            s.close_park = false;
            return .stayed;
        },
        .asking => {
            if (state == .running and now_ms - s.close_ask_since_ms < close_ask_wait_ms) return .waiting;
            s.close_ask = .none;
            return .timed_out;
        },
    }
}

/// 꺼내 간 창이 지금 닫지 못했다(닫기 확인·탭 끌기 중) — 다음 tick 에 다시(W6j).
pub fn markCloseAskClosed(surface_id: u64) void {
    if (surfaces.getPtr(surface_id)) |s| s.close_ask = .closed;
}

/// Term 이 사라졌다 — 브라우저를 파괴한다. 마지막이면 sidecar 도 내린다.
pub fn destroy(gpa: std.mem.Allocator, surface_id: u64) void {
    closeDevtools(gpa, surface_id); // 붙은 화면이 먼저다(sidecar 도 대상 탭이 닫히면 닫는다)
    var kv = surfaces.fetchSwapRemove(surface_id) orelse return;
    destroyed_ids[destroyed_next] = surface_id;
    destroyed_next = (destroyed_next + 1) % destroyed_ids.len;
    // W9-0b: 호출은 끝내되 sidecar 가 살아 있으면 그 답(닫힘의 `detached`·주차면 결과)까지 자리를 쥔다.
    failDevtools(gpa, surface_id, .closed, state == .running or state == .starting);
    traceTabGone(gpa, surface_id, "tab_closed"); // W9e②
    // Term 이 사라졌다 — 다음 프레임부터 그리지 않는다. 이미 GPU 에 올라간 장은 renderer 캐시의 텍스처가 IOSurface 를
    // 쥐고 있어 여기서 놓아도 안전하다.
    for (kv.value.view.clear()) |ring| if (ring) |r| r.release();
    for (kv.value.popup_view.clear()) |ring| if (ring) |r| r.release();
    const live = state == .running or state == .starting;
    web_downloads.closeHeldFor(surface_id); // 보류(받기로 한 적이 없다)는 탭과 함께 끝난다 — 그것만으로는 주차하지 않는다(3 회차)
    // W10c: 받던 다운로드가 있으면 닫지 않고 숨겨 남긴다 — 닫으면 Chromium 이 서버 연결을 끊고 받던 파일을 지운다(실측 — 판정
    // `dl-closed`). about:blank 로 보내 페이지는 끝낸다(숨김·이동만으로 끝까지 받는다 — 판정 `dl-park`).
    const park_it = live and kv.value.created and kv.value.devtools_of == 0 and web_downloads.unfinishedFor(surface_id) > 0;
    // 브라우저가 살아 남는다 — 쌓인 요청에 답한다(버리면 sidecar 가 그 콜백을 끝없이 쥐었다 — 닫을 때는 브라우저와 함께 사라졌다,
    // 적대 리뷰 4 회차).
    if (park_it) settleForPark(gpa, &kv.value);
    freeSurface(gpa, &kv.value);
    if (park_it) {
        park(gpa, surface_id);
    } else if (live) send(gpa, .{ .destroy_browser = surface_id });
    if (surfaces.count() == 0 and parked.count() == 0) retire(gpa, monotonicNow());
}

/// 그 탭에 DevTools 를 붙인다 — 화면의 번호 `id` 는 부른 쪽이 탭 번호 발급기에서 낸다. 키는 화면으로 간다. 탭의 브라우저가 없거나 이미 붙었으면 false.
pub fn openDevtools(gpa: std.mem.Allocator, page: u64, id: u64) bool {
    const s = surfaces.getPtr(page) orelse return false;
    if (state != .running or !s.created or s.renderer_dead or s.devtools != 0 or s.devtools_of != 0 or surfaces.contains(id)) return false;
    const size = s.record.size;
    surfaces.put(gpa, id, .{ .record = .{ .surface_id = id, .size = size, .hidden = false }, .devtools_of = page }) catch return false;
    surfaces.getPtr(id).?.view.expect(pixels(size.width, size.scale), pixels(size.height, size.scale));
    const target = surfaces.getPtr(page).?; // `put` 이 표를 옮겼을 수 있다
    target.devtools = id;
    target.devtools_page = null;
    target.devtools_focus = true;
    send(gpa, .{ .devtools_open = .{ .browser = id, .target = page, .size = size } });
    return true;
}

/// 붙은 화면을 닫는다(없으면 아무 일도 아니다).
pub fn closeDevtools(gpa: std.mem.Allocator, page: u64) void {
    const id = devtoolsOf(page);
    if (id == 0) return;
    const frame = surfaces.getPtr(page).?.devtools_frame;
    forgetDevtools(page);
    if (frame != 0) destroy(gpa, frame);
    destroy(gpa, id);
}

fn forgetDevtools(page: u64) void {
    const s = surfaces.getPtr(page) orelse return;
    s.devtools = 0;
    s.devtools_detached = false;
    s.devtools_frame = 0;
    s.devtools_raise = false;
    s.devtools_page = null;
    s.devtools_focus = false;
}

/// 화면이나 틀이 스스로 사라졌다(화면의 ✕·만들지 못함·화면을 다시 불렀다) — sidecar 에는 이미 없다. 화면이면 틀도 함께 끝난다(sidecar 가 닫는다).
fn devtoolsGone(gpa: std.mem.Allocator, id: u64) void {
    const of = (surfaces.getPtr(id) orelse return).devtools_of;
    if (surfaces.getPtr(of)) |s| {
        if (s.devtools == id) {
            const frame = s.devtools_frame;
            forgetDevtools(of);
            if (frame != 0) dropLayer(gpa, frame);
        } else if (s.devtools_frame == id) {
            s.devtools_frame = 0;
            if (s.devtools_detached) {
                s.devtools_page = null; // 틀 안의 자리였다
                s.devtools_focus = false;
            }
        }
    }
    dropLayer(gpa, id);
}

/// 화면이 붙었거나 분리됐다 — 옛 자리는 뜻이 없다(화면 안의 자리와 틀 안의 자리는 다르다). 분리하면 키는 탭에서는 페이지로, 다시 붙으면 화면으로 간다.
fn placeDevtools(s: *Surface, v: ws.message.DevtoolsDock) void {
    if (s.devtools_detached == v.docked) {
        s.devtools_detached = !v.docked;
        s.devtools_page = null;
        s.devtools_focus = v.docked;
    }
    // 화면이 자리를 다시 재는 사이의 0×0·1×1 은 버린다(페이지가 깜박인다).
    if (v.page.width > 1 and v.page.height > 1) s.devtools_page = v.page;
}

/// 분리한 화면이 연 틀 — 맡긴 번호로 만들었다. 그 탭의 화면이 아니면(그 사이 닫혔다) 닫는다. 크기는 다음 배치가 준다.
fn adoptFrame(gpa: std.mem.Allocator, v: ws.message.DevtoolsFrame) void {
    const reserved = takeReserved(v.browser) orelse {
        if (!surfaces.contains(v.browser)) send(gpa, .{ .destroy_browser = v.browser });
        return;
    };
    const page = tabOf(v.front);
    const size = if (surfaces.getPtr(v.front)) |f| f.record.size else null;
    const known = page != v.front and devtoolsOf(page) == v.front;
    if (known) if (surfaces.put(gpa, v.browser, .{
        .record = .{ .surface_id = v.browser, .size = size.?, .hidden = false },
        .created = true,
        .devtools_of = page,
    })) {
        const s = surfaces.getPtr(page).?;
        const old = s.devtools_frame;
        s.devtools_frame = v.browser;
        if (old != 0) destroy(gpa, old);
        const frame = surfaces.getPtr(v.browser).?;
        frame.view.expect(pixels(size.?.width, size.?.scale), pixels(size.?.height, size.?.scale));
        if (reserved.ring) |ring| if (frame.view.adopt(ring)) |never_drawn| never_drawn.release();
        return;
    } else |_| {};
    if (reserved.ring) |ring| ring.release();
    send(gpa, .{ .destroy_browser = v.browser });
}

/// 그 겹의 기록만 놓는다.
fn dropLayer(gpa: std.mem.Allocator, id: u64) void {
    var kv = surfaces.fetchSwapRemove(id) orelse return;
    for (kv.value.view.clear()) |ring| if (ring) |r| r.release();
    for (kv.value.popup_view.clear()) |ring| if (ring) |r| r.release();
    failDevtools(gpa, id, .closed, false);
    freeSurface(gpa, &kv.value);
}

/// 그 탭에 붙은 화면의 번호(없으면 0).
pub fn devtoolsOf(page: u64) u64 {
    return if (surfaces.getPtr(page)) |s| s.devtools else 0;
}

/// 그 탭 본문 밑에 까는 겹(없으면 0) — 붙었으면 화면, 분리했으면 틀.
pub fn layerOf(page: u64) u64 {
    const s = surfaces.getPtr(page) orelse return 0;
    return if (s.devtools_detached) s.devtools_frame else s.devtools;
}

/// 붙은 화면에 가려 쉬는 틀(없으면 0) — 숨겨 둔다.
pub fn restingFrame(page: u64) u64 {
    const s = surfaces.getPtr(page) orelse return 0;
    return if (s.devtools_detached) 0 else s.devtools_frame;
}

/// 별도 창에 있는 그 탭의 화면(없으면 0).
pub fn detachedDevtools(page: u64) u64 {
    const s = surfaces.getPtr(page) orelse return 0;
    return if (s.devtools_detached) s.devtools else 0;
}

/// 별도 창이 있어야 하는 화면들을 `out` 에 채운다(창을 만들고 거두는 쪽이 tick 마다 맞춘다).
pub fn detachedAll(out: []u64) usize {
    var n: usize = 0;
    for (surfaces.values()) |s| if (s.devtools_detached and s.devtools != 0 and n < out.len) {
        out[n] = s.devtools;
        n += 1;
    };
    return n;
}

/// 그 번호가 별도 창에 있는 화면인가.
pub fn inOwnWindow(id: u64) bool {
    return id != 0 and detachedDevtools(tabOf(id)) == id;
}

/// 별도 창의 화면이 지금 키를 쥐었는가 — 그 탭의 대화상자는 키가 그 창에 있어도 탭에 뜬다.
pub fn windowFocused(page: u64) bool {
    const s = surfaces.getPtr(detachedDevtools(page)) orelse return false;
    return s.focused;
}

/// 그 탭의 화면이 별도 창에 있으면 그 창을 앞으로 부른다(없으면 false).
pub fn raiseDetached(page: u64) bool {
    if (detachedDevtools(page) == 0) return false;
    surfaces.getPtr(page).?.devtools_raise = true;
    return true;
}

/// 별도 창이 앞으로 나와야 하는가(한 번) — 0 아니다, 1 앞으로만, 2 키까지(그 탭의 페이지나 틀이 키를 쥐고 있었다 — 사람이 그 페이지를 쓰는 중이다. 터미널에
/// 치는 동안 페이지가 스스로 멈췄으면 키는 그대로 둔다).
pub fn takeRaise(id: u64) u8 {
    const page = tabOf(id);
    const s = surfaces.getPtr(page) orelse return 0;
    if (!inOwnWindow(id) or !s.devtools_raise) return 0;
    s.devtools_raise = false;
    const on_frame = if (surfaces.getPtr(s.devtools_frame)) |f| f.focused else false;
    return if (s.focused or on_frame) 2 else 1;
}

/// 그 번호를 담은 Term — 별도 창의 화면은 제 Term 이고, 탭 안에 깔린 겹은 그 탭이다.
pub fn termOf(id: u64) u64 {
    return if (inOwnWindow(id)) id else tabOf(id);
}

/// 화면·틀이면 그것이 붙은 탭, 아니면 그 번호 그대로 — 탭을 찾는 자리(새 탭·인쇄)가 쓴다.
pub fn tabOf(id: u64) u64 {
    const s = surfaces.getPtr(id) orelse return id;
    return if (s.devtools_of != 0) s.devtools_of else id;
}

pub fn isDevtools(id: u64) bool {
    return tabOf(id) != id;
}

/// 화면이 정한 페이지 자리(본문 기준 DIP) — 아직 모르면 null.
pub fn devtoolsPage(page: u64) ?ws.message.Rect {
    return if (surfaces.getPtr(page)) |s| s.devtools_page else null;
}

/// 그 탭의 키를 받을 곳 — 밑에 깔린 겹이 있고 마지막으로 그것을 눌렀으면(또는 방금 열었으면) 그 겹.
pub fn keySurface(page: u64) u64 {
    const s = surfaces.getPtr(page) orelse return page;
    const layer = layerOf(page);
    return if (layer != 0 and s.devtools_focus) layer else page;
}

/// 사람이 그 겹을 눌렀다 — 키가 그리로 간다.
pub fn focusLayer(id: u64) void {
    if (inOwnWindow(id)) return;
    const page = tabOf(id);
    if (surfaces.getPtr(page)) |s| s.devtools_focus = page != id;
}

/// 그 탭의 그 자리(페이지 DIP) 요소를 Elements 에서 고른다. 화면이 아직 뜨는 중이면 sidecar 가 뜬 뒤에 고른다.
pub fn inspectDevtools(gpa: std.mem.Allocator, page: u64, point: ws.message.Point) void {
    if (devtoolsOf(page) != 0) send(gpa, .{ .devtools_inspect = .{ .browser = page, .point = point } });
}

/// 주차하는 탭의 쌓인 요청에 답한다 — 떠나기 확인은 떠나기(사용자가 닫았다), JS 대화상자·파일 선택은 취소, 권한은 「못 물음」,
/// 우클릭 메뉴는 취소.
fn settleForPark(gpa: std.mem.Allocator, s: *Surface) void {
    const id = s.record.surface_id;
    for (s.dialogs.items) |d| switch (d.kind) {
        .before_unload => send(gpa, .{ .dialog_reply = .{ .browser = id, .request = d.request, .accept = true } }),
        .alert, .confirm, .prompt => send(gpa, .{ .dialog_reply = .{ .browser = id, .request = d.request, .accept = false } }),
        .permission => send(gpa, .{ .permission_reply = .{ .browser = id, .request = d.request, .result = .ignore } }),
        .file_open, .file_open_multiple, .file_open_folder, .file_save => send(gpa, .{ .file_dialog_reply = .{ .browser = id, .request = d.request, .accept = false } }),
    };
    cancelContextMenu(gpa, s);
}

fn park(gpa: std.mem.Allocator, surface_id: u64) void {
    if (parked.count() >= max_parked) {
        // 가장 오래된 주차를 닫는다(그 받기는 끊긴다 — 목록에 「탭이 닫혀 멈춤」).
        const oldest = parked.keys()[0];
        parked.orderedRemoveAt(0);
        send(gpa, .{ .destroy_browser = oldest });
    }
    parked.put(gpa, surface_id, .{ .since_ms = monotonicNow() }) catch {
        send(gpa, .{ .destroy_browser = surface_id }); // 기록할 수 없다 — 쥐지 못할 브라우저는 닫는다(다운로드는 끊긴다)
        return;
    };
    send(gpa, .{ .set_focus = .{ .browser = surface_id, .value = false } });
    send(gpa, .{ .set_hidden = .{ .browser = surface_id, .value = true } });
    send(gpa, .{ .navigate = .{ .browser = surface_id, .url = "about:blank" } });
    if (testReporting()) std.debug.print("osr-test download-park parked={d}\n", .{parked.count()});
}

/// 판정 모드(스모크 대본 — `MARU_WEB_OSR_TEST_INPUT`)에서만 보고 줄을 남긴다.
fn testReporting() bool {
    return !builtin.is_test and std.c.getenv("MARU_WEB_OSR_TEST_INPUT") != null;
}

/// 주차한 브라우저 중 다운로드가 모두 끝난 것을 닫는다(W10c — `pump`). 마지막이면 sidecar 도 내린다.
fn releaseParked(gpa: std.mem.Allocator, now_ms: i64) void {
    if (parked.count() == 0) {
        if (parked_emptied) {
            parked_emptied = false;
            if (surfaces.count() == 0) retire(gpa, now_ms);
        }
        return;
    }
    var i: usize = 0;
    while (i < parked.count()) {
        const id = parked.keys()[i];
        const p = parked.values()[i];
        // about:blank 가 시한 안에 열리지 않았다(떠나기 처리기가 멈춘 페이지·막힌 렌더러) — 숨은 채 돌게 두지 않는다(받기는 끊긴다).
        const stuck = !p.armed and now_ms - p.since_ms > park_arm_wait_ms;
        if (!stuck and web_downloads.unfinishedFor(id) > 0) {
            i += 1;
            continue;
        }
        parked.orderedRemoveAt(i); // 차례(오래된 것부터)를 지킨다 — 상한이 넘치면 맨 앞을 닫는다
        send(gpa, .{ .destroy_browser = id });
        if (testReporting()) std.debug.print("osr-test download-park released parked={d} tabs={d}\n", .{ parked.count(), surfaces.count() });
    }
    parked_emptied = false;
    if (parked.count() == 0 and surfaces.count() == 0) retire(gpa, now_ms);
}

/// 주차한 브라우저에 새 문서가 왔다(W10c 적대 리뷰 4 회차) — 첫 것은 주차하며 보낸 about:blank 다(감시를 켠다). 그 뒤의 문서는 누가
/// 보냈든(연 페이지가 쥔 팝업을 옮겼다) 숨은 채 돌게 두지 않는다 — 닫는다(받기는 끊긴다).
fn parkedDocument(gpa: std.mem.Allocator, id: u64, url: ?[]const u8) void {
    const p = parked.getPtr(id) orelse return;
    if (url) |u| {
        // 주소 알림 — 감시가 켜진 뒤 about:blank 가 아니면.
        if (!p.armed or std.mem.startsWith(u8, u, "about:blank")) return;
    } else if (!p.armed) {
        p.armed = true;
        return;
    }
    _ = parked.orderedRemove(id);
    send(gpa, .{ .destroy_browser = id });
    if (parked.count() == 0) parked_emptied = true;
    if (testReporting()) std.debug.print("osr-test download-park evicted parked={d}\n", .{parked.count()});
}

/// 그 탭의 브라우저가 sidecar 에 살아 있는가(W10c — 물은 닫기가 about:blank 로 끝나면 브라우저는 그대로다).
pub fn browserLive(surface_id: u64) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    return s.created;
}

/// 주차한 브라우저 수(W10c — 시험·판정).
pub fn parkedCount() usize {
    return parked.count();
}

/// 페이지가 연 새 탭의 번호(W10c — 기록이 아직 없다. 배치가 와 기록이 생기면 `page_opened` 가 선다).
pub fn notePageOpened(surface_id: u64) void {
    page_opened_pending[page_opened_next] = surface_id;
    page_opened_next = (page_opened_next + 1) % page_opened_pending.len;
}

/// W9c① 3 회차 F1: 에이전트가 이 탭을 열었다(grant 가 탭과 함께 생겼다) — 콘솔을 처음부터 `who`(그 grant 로 읽을 때의 읽는 쪽)에 묶는다.
/// 기록은 보통 이미 있다 — `browser.open` 은 탭을 만들며 곧 `ensure` 하고, 이어 받은 팝업은 `popup_created` 에 생긴다. 없으면(에이전트 탭의
/// 페이지가 연 `open_tab` 새 탭 — 첫 배치 전) 기록이 생길 때 묶는다.
pub fn consoleBirthReader(surface_id: u64, who: u64) void {
    if (surfaces.getPtr(surface_id)) |s| return s.console.latchAtBirth(who);
    // 빈 자리(또는 쓴 자리)부터 — 돌아가며 덮기만 하면 다른 자리가 비어 있어도 아직 배치 전인 탭의 묶음을 잃었다(4 회차). 다 찼으면 가장
    // 먼저 넣은 자리 — 빈 자리를 채울 때 돌림 차례를 옮기지 않아 가장 최근의 것을 덮을 수 있었다(5 회차 n3).
    console_birth_seq += 1;
    var slot = &console_birth_pending[0];
    for (&console_birth_pending) |*b| {
        if (b.surface_id == 0) {
            slot = b;
            break;
        }
        if (b.seq < slot.seq) slot = b;
    }
    slot.* = .{ .surface_id = surface_id, .who = who, .seq = console_birth_seq };
}

fn takeConsoleBirth(surface_id: u64) u64 {
    for (&console_birth_pending) |*b| if (b.surface_id == surface_id) {
        const who = b.who;
        b.* = .{};
        return who;
    };
    return 0;
}

fn takePageOpened(surface_id: u64) bool {
    for (&page_opened_pending) |*id| if (id.* == surface_id) {
        id.* = 0;
        return true;
    };
    return false;
}

/// 꺼내 간 창이 지금 닫지 못했다(확인 모달·탭 끌기 중) — 다음 tick 에 다시(W10c).
pub fn markDownloadBlank(surface_id: u64) void {
    if (surfaces.getPtr(surface_id)) |s| s.download_blank = true;
}

/// 문서 없이 다운로드만 한 페이지가 연 탭인가(W10c) — 그 탭이 있는 창이 꺼내 가 닫는다(한 번).
pub fn takeDownloadBlank(surface_id: u64) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    if (!s.download_blank) return false;
    // 「매번 묻기」의 저장 창이 아직 어느 창에도 뜨지 않았다 — 이 탭(활성)이 띄울 차례다. 먼저 닫으면 저장 창이 뜰 탭이 없어 1 초 뒤
    // 목록 창으로 밀렸다(W10c 적대 리뷰 1 회차). 저장 창이 뜨면(맡으면) 닫는다 — 답은 행 번호로 간다.
    if (web_downloads.unclaimedAskFor(surface_id)) return false;
    s.download_blank = false;
    // 미루는 사이 사용자가 그 탭을 쓰기 시작했으면(누름·주소창) 닫지 않는다(3 회차).
    return s.page_opened and s.last_user_input_ms == std.math.minInt(i64) / 2;
}

/// 물은 닫기가 about:blank 로 끝났는데 탭이 남는다(W10c — 마지막 창의 유일한 탭, 종료를 그만둠). 그 브라우저는 about:blank 다 —
/// sidecar 가 다시 뜨면 닫으려던 페이지를 되살리지 않게 처음 주소도 about:blank 로(적대 리뷰 3 회차).
pub fn settleClosedPark(gpa: std.mem.Allocator, surface_id: u64) void {
    const s = surfaces.getPtr(surface_id) orelse return;
    const blank = gpa.dupe(u8, "about:blank") catch return;
    if (s.last_url) |u| gpa.free(u);
    s.last_url = blank;
    s.close_park = false;
}

/// 창이 하나도 없는 동안(W10e — 마지막 셸이 끝나도 다운로드가 끝날 때까지 앱이 남는다) Swift 의 tick 이 부른다. 창의 tick 이
/// 넘겨 주던 할당기는 기억해 둔 것을 쓴다(창이 한 번도 없었으면 할 일이 없다).
pub fn detachedPump() void {
    const gpa = gpa_ref orelse return;
    if (!enabled()) return;
    pump(gpa, monotonicNow());
}

/// 창 tick 마다 부른다 — 파이프를 비우고 알림을 적용하고, 죽었으면 다시 띄운다. 여러 창이 불러도 값싸다.
pub fn pump(gpa: std.mem.Allocator, now_ms: i64) void {
    gpa_ref = gpa;
    defer deliverDevtools(gpa); // W9-0b: 이 tick 에 끝난 DevTools 호출을 알린다(어느 갈래로 끝나도)
    reapRetiring(gpa, now_ms);
    pumpPreparing(gpa, now_ms); // 띄우기 전 준비가 끝났으면 띄운다
    pumpTrace(gpa, now_ms); // W9e②: 거르기가 끝난 trace·시한
    reapConditionOwners(gpa, now_ms, false); // W9e②: 주인 프로세스가 끝난 CPU·네트워크 조건
    const generation = process_generation;
    const p = if (process) |*p| p else {
        // sidecar 가 멈췄어도(실패·프로필 사용 중) 붙이지 못한 팝업의 만료·정리는 한다 — 기록이 앱이 끝날 때까지 남지 않게(W6f② 적대 검증
        // 2 차). 보낼 곳이 없으면 `destroy` 는 보내지 않고 지우기만 한다.
        expireNewTabs(gpa, now_ms);
        closeOrphanPopups(gpa);
        web_downloads.reapPrepared(); // W10a: 내린 뒤 작업 스레드가 만든 임시 파일도 지운다(적대 리뷰 2 회차)
        web_downloads.nudgeAsking(now_ms);
        return;
    };
    _ = lsp_process.flush(p, gpa) catch {};
    pumpMockBodies(gpa); // W9d④: 가짜 본문 — 창(256 KiB) 안에서(handshake 뒤에만 — 시작 중의 줄은 한 번에 쏟아진다)
    // 밀린 쓰기가 상한(`lsp_process.max_pending_bytes`)을 넘었거나 메모리가 모자랐다 — 그 뒤 쓰기는 모두 거절된다(`stalled`). sidecar 가
    // 읽지 않는다는 뜻이라 죽은 것으로 다뤄 다시 띄운다(main 기준 rebase 적대 리뷰 — 그대로 두면 명령이 조용히 버려졌다).
    if (p.stalled) return crashed(gpa, now_ms);
    // 청한 파일 내용을 받는 동안은 한 번에 더 읽는다 — sidecar 는 다 보낼 때까지 CEF 스레드(모든 Chromium 탭)에서 쓰기를 기다린다.
    // tick 마다 256 KiB 면 32 MiB 에 2 초 넘게 탭이 멈췄다(W6d③ 적대 검증 2 차).
    // DevTools 결과(W9-0b — 16 MiB 까지)도 같다.
    const budget: usize = if (fileFetchPending() or devtoolsPending()) 8 * 1024 * 1024 else 256 * 1024;
    const read = lsp_process.readInto(p, gpa, &inbox, budget) catch .eof;
    drainInbox(gpa, now_ms);
    web_downloads.drain(gpa); // W10a: 작업 스레드가 만든 경로·목록 창의 누름을 sidecar 로
    web_downloads.nudgeAsking(now_ms); // W10b: 저장 창이 뜰 곳이 없는 묻는 행은 목록 창으로
    expireContextMenus(gpa, now_ms);
    expireDragOuts(gpa, now_ms);
    expireDevtools(gpa, now_ms);
    flushDeferredCalls(gpa); // 미룬 정리 — 대화상자가 사라졌거나(다른 길 — 이동·닫힘 포함, 3 회차) 이동이 확정됐거나 앞 것이 자리를 놓았을 때(4 회차)
    expireNewTabs(gpa, now_ms);
    receiveRings();
    closeOrphanPopups(gpa);
    // 비우는 사이 sidecar 가 끝났거나(`profile_in_use` 로 멈춤) 다시 떴다 — 위의 `read`·`p` 는 옛 프로세스의 것이다.
    // 처음엔 그대로 이어가 옛 EOF 로 새 sidecar 를 또 죽은 것으로 세거나, 비운 optional 을 읽었다(적대 점검).
    if (process == null or process_generation != generation) return;
    if (read == .eof or lsp_process.reapIfExited(&process.?)) return onExited(gpa, now_ms, generation);
    if (state == .starting and now_ms - started_ms > handshake_timeout_ms) {
        lsp_process.kill(&process.?, .KILL);
        return crashed(gpa, now_ms);
    }
    // W10c: 다운로드가 끝난 주차 브라우저를 닫는다(마지막이면 sidecar 도 내린다 — 내림이 `process` 를 비우므로 맨 끝에서).
    releaseParked(gpa, now_ms);
}

/// sidecar 가 끝났다(EOF 또는 거둠). 읽기와 거두기 사이에 끝났을 수 있다 — 끝나기 직전에 쓴 frame(버전 불일치의 `hello_ack`
/// 등)을 마저 읽고 적용한 뒤 판정한다. 안 읽으면 버전 불일치가 크래시로 세어져 재시작 셋 뒤 「거듭 멈춤」으로 잘못 안내된다
/// (W7a1 적대 검증).
fn onExited(gpa: std.mem.Allocator, now_ms: i64, generation: u64) void {
    if (lsp_process.readInto(&process.?, gpa, &inbox, 256 * 1024)) |_| {} else |_| {}
    drainInbox(gpa, now_ms);
    if (process == null or process_generation != generation) return;
    crashed(gpa, now_ms);
}

/// 이 surface 에 새 프레임이 있으면 front 로 삼는다(W3c). `completed_generation` 은 그 창에서 GPU 가 끝낸 마지막
/// 프레임 세대다 — 지금 front 를 그린 프레임이 안 끝났으면 꺼내지 않는다. 새 프레임이면 true(창을 다시 그린다).
pub fn pollFrame(surface_id: u64, completed_generation: u64, window: usize) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    // 다른 창이 마지막으로 그렸다(탭이 창을 옮겼다) — 그 창의 세대는 이 창의 완료 세대와 셈이 달라 영영 끝나지 않은 것으로
    // 보인다. 옛 창은 이제 이 탭을 그리지 않으니 막지 않는다.
    const completed = if (s.drawn_by == 0 or s.drawn_by == window) completed_generation else std.math.maxInt(u64);
    const polled = s.view.poll(completed);
    for (polled.retired) |ring| if (ring) |r| r.release();
    if (polled.corrupt) rejected_rings += 1;
    const popup_completed = if (s.popup_drawn_by == 0 or s.popup_drawn_by == window) completed_generation else std.math.maxInt(u64);
    const popup = s.popup_view.poll(popup_completed);
    for (popup.retired) |ring| if (ring) |r| r.release();
    if (popup.corrupt) rejected_rings += 1;
    const shown_generation: ?u32 = if (s.popup_view.shown) |r| r.generation else null;
    if (osr_input.popupReleasable(s.popup_bounds != null, s.popup_release_generation, shown_generation, s.popup_view.pending != null, s.popup_view.drawn_generation, popup_completed)) {
        for (s.popup_view.clear()) |ring| if (ring) |r| r.release();
        s.popup_release_generation = 0;
    }
    const redraw = s.popup_redraw;
    s.popup_redraw = false;
    return polled.new_frame or (popup.new_frame and s.popup_bounds != null) or redraw;
}

/// 지금 그릴 front(첫 프레임 전이면 null).
pub fn front(surface_id: u64) ?Front {
    const s = surfaces.getPtr(surface_id) orelse return null;
    if (!s.view.has_frame) return null;
    const shown = s.view.shown orelse return null;
    return .{ .surface = shown.ring.surfaces[s.view.front], .width = shown.ring.width, .height = shown.ring.height };
}

/// 그릴 팝업 위젯(W6a②) — 열려 있고, 그 팝업의 첫 세대 이상인 링의 실제 프레임이 있을 때만. 링은 보임 알림보다 먼저 올
/// 수 있고 닫히기 직전 팝업의 링이 늦게 올 수도 있어 **그릴 때** 첫 세대로 거른다(받을 때 거르면 다시 알리지 않는 첫 링을
/// 잃는다). 크기는 `popup_view.expect`(사각형 × scale ±1)가 거른다.
pub const PopupFront = struct { front: Front, bounds: ws.message.Rect };

pub fn popupFront(surface_id: u64) ?PopupFront {
    const s = surfaces.getPtr(surface_id) orelse return null;
    const shown_generation: ?u32 = if (s.popup_view.shown) |r| r.generation else null;
    if (!osr_input.popupShows(s.popup_bounds != null, s.popup_view.has_frame, shown_generation, s.popup_first_generation)) return null;
    const bounds = s.popup_bounds.?;
    const shown = s.popup_view.shown.?;
    return .{ .front = .{ .surface = shown.ring.surfaces[s.popup_view.front], .width = shown.ring.width, .height = shown.ring.height }, .bounds = bounds };
}

/// 이 프레임(세대)이 그 surface 의 팝업 front 를 그렸다(GPU 소비자 규칙).
pub fn drewPopup(surface_id: u64, frame_generation: u64, window: usize) void {
    const s = surfaces.getPtr(surface_id) orelse return;
    s.popup_view.drew(frame_generation);
    s.popup_drawn_by = window;
}

/// 키 대상 탭에 팝업이 열려 있는가(W6a② — 열린 목록의 키는 입력기를 거치지 않는다).
pub fn popupOpen(surface_id: u64) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    return s.popup_bounds != null;
}

/// 팝업이 닫혔다 — 그리지 않는다(다시 그려 지운다). 그때 보이던 링은 GPU 가 끝난 뒤 놓는다(`popup_release_generation` —
/// 기다리는 다음 팝업의 링은 남긴다, `popup_view` 주석).
fn hidePopup(s: *Surface) void {
    s.popup_bounds = null;
    s.popup_first_generation = 0;
    s.popup_redraw = true;
    s.popup_release_generation = if (s.popup_view.shown) |r| r.generation else 0;
}

/// 브라우저·sidecar 가 사라졌다 — 링까지 곧바로 놓는다. 생산자는 이미 없고(더 덮어쓰지 않는다), GPU 가 읽던 장은 renderer
/// 캐시의 텍스처가 IOSurface 를 쥐고 있어 놓아도 안전하다(`destroy` 와 같은 근거). 새 sidecar·새 브라우저는 세대를 1 부터
/// 세므로 옛 링을 남기면 첫 세대 거르기를 지나 옛 목록이 비친다.
fn dropPopup(s: *Surface) void {
    hidePopup(s);
    for (s.popup_view.clear()) |ring| if (ring) |r| r.release();
    s.popup_release_generation = 0;
}

/// 이 프레임(세대)이 그 surface 의 front 를 그렸다.
pub fn drew(surface_id: u64, frame_generation: u64, window: usize) void {
    const s = surfaces.getPtr(surface_id) orelse return;
    s.view.drew(frame_generation);
    s.drawn_by = window;
}

/// 이 surface 의 새 주소·탐색 상태(있으면 한 번). 창이 자기 surface 에만 부른다.
pub fn takeNavUpdate(surface_id: u64) ?NavUpdate {
    const s = surfaces.getPtr(surface_id) orelse return null;
    if (!s.nav_dirty) return null;
    s.nav_dirty = false;
    return .{ .surface_id = surface_id, .url = shownOf(s) orelse "", .can_go_back = s.can_go_back, .can_go_forward = s.can_go_forward, .net_error = s.error_page_code, .blocked_rule = s.error_page_rule };
}

/// 실패한 주소를 보이는 상한 — 주소창 이동·저장 상한(`app_session.addr_nav_url_cap`)과 같다(넘으면 그 탭이 저장되지 않는다 — app_session 시험이
/// 같은 값인지 본다).
pub const failed_url_cap: usize = 4096;

/// 보이는 주소 — 오류 페이지면 실패한 주소, 아니면 확정된 문서 주소.
fn shownOf(s: *const Surface) ?[]const u8 {
    if (s.failed_url) |u| return u;
    // 「페이지 소스 보기」 탭: CEF 는 소스 보기 문서의 주소를 안쪽 주소(`http://…`)로 알린다(실측 2026-12-22). 마지막으로 보낸 이동이
    // `view-source:` + 그 주소면 그 탭은 소스를 보이고 있다 — 주소창·`browser.list`·저장에는 `view-source:` 주소를 보인다(Chrome 의
    // 주소창과 같다). 보안 판단의 문서 주소(`docUrl`)는 안쪽 주소 그대로다.
    if (s.url) |url| if (s.last_url) |last| {
        if (ws.new_tab.viewSourceAllowed(last) and std.mem.eql(u8, last[ws.new_tab.view_source_prefix.len..], url)) return last;
    };
    return s.url;
}

/// `error_page.url` 을 보이는 실패 주소로 세운다(받지 못하는 주소면 지운다 — 옛 주소를 보인다). 바뀌면 주소창을 다시 낸다.
fn setFailedUrl(gpa: std.mem.Allocator, s: *Surface, url: []const u8) void {
    if (url.len == 0 or url.len > failed_url_cap or !ws.new_tab.urlAllowed(url)) return clearFailedUrl(gpa, s);
    if (s.failed_url) |old| if (std.mem.eql(u8, old, url)) return;
    const owned = gpa.dupe(u8, url) catch return clearFailedUrl(gpa, s);
    if (s.failed_url) |old| gpa.free(old);
    s.failed_url = owned;
    s.nav_dirty = true;
}

fn clearFailedUrl(gpa: std.mem.Allocator, s: *Surface) void {
    const old = s.failed_url orelse return;
    gpa.free(old);
    s.failed_url = null;
    s.nav_dirty = true;
}

/// 오류 페이지가 섰다 — 그 번호·막기 규칙(0 이상 번호는 sidecar 가 -2 로 바꿔 보낸다 — 0 이 와도 오류 페이지로 센다). 바뀌면 주소창·nav 상태를 다시 낸다
/// (같은 실패 주소로 번호만 바뀌어도 — DNS 오류가 접속 거부로, 계획 공격 5).
fn setErrorPage(s: *Surface, code: i32, rule: u32) void {
    const c: i32 = if (code < 0) code else -2;
    if (s.error_page_code == c and s.error_page_rule == rule) return;
    s.error_page_code = c;
    s.error_page_rule = rule;
    s.nav_dirty = true;
}

/// 오류 페이지가 끝났다(새 문서·주소 확정·새 브라우저) — 실패 주소와 번호를 함께 지운다.
fn endErrorPage(gpa: std.mem.Allocator, s: *Surface) void {
    clearFailedUrl(gpa, s);
    if (s.error_page_code == 0 and s.error_page_rule == 0) return;
    s.error_page_code = 0;
    s.error_page_rule = 0;
    s.nav_dirty = true;
}

/// 그 탭의 보이는 주소(주소창·`browser.list`·`get_url` 과 같은 것 — 오류 페이지면 실패한 주소). 모르는 탭은 null.
pub fn shownUrl(surface_id: u64) ?[]const u8 {
    const s = surfaces.getPtr(surface_id) orelse return null;
    return shownOf(s) orelse "";
}

/// 그 탭이 실패한 이동의 오류 페이지를 보이는가. 쿠키·저장소 op 이 곧 실패하는 데 쓴다 — `get_url` 은 실패 주소를 답하는데 그 op 은 앞 문서의
/// 저장소를 만지면 에이전트가 다른 사이트의 저장소를 지운다(적대 검증 B R16). 실패 주소를 받지 않은 오류 페이지도 참이다(2026-11-20 — 문서가 없기는 같다).
pub fn showsErrorPage(surface_id: u64) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    return s.error_page_code != 0;
}

/// 그 탭의 오류 페이지 표시(2026-11-20 「더하기」 — `getUrl`). 오류 페이지가 아니거나 모르는 탭이면 null.
pub const ErrorPage = struct { net_error: i32, blocked_rule: u32 };
pub fn errorPage(surface_id: u64) ?ErrorPage {
    const s = surfaces.getPtr(surface_id) orelse return null;
    if (s.error_page_code == 0) return null;
    return .{ .net_error = s.error_page_code, .blocked_rule = s.error_page_rule };
}

/// 그 탭의 확정된 문서 주소(보안 판단 — collector snapshot 의 `doc_url`, grant 호스트). 모르는 탭은 null, 아직 없으면 빈 글.
pub fn docUrl(surface_id: u64) ?[]const u8 {
    const s = surfaces.getPtr(surface_id) orelse return null;
    return s.url orelse "";
}

/// 이 surface 에 GPU 불가 안내가 걸려 있는가(한 번).
pub fn takeGpuNotice(surface_id: u64) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    defer s.gpu_notice_pending = false;
    return s.gpu_notice_pending;
}

/// 이 탭에 걸린 「엔진이 멈췄다」 안내(탭마다 한 번 — 그 탭의 창이 보인다).
pub fn takeStoppedNotice(surface_id: u64) ?Notice {
    const s = surfaces.getPtr(surface_id) orelse return null;
    if (!s.stopped_notice_pending) return null;
    s.stopped_notice_pending = false;
    return latched;
}

/// 앱 종료 — shutdown 을 보내고 잠시 기다린 뒤 남았으면 죽인다. sidecar 는 부모(maru)가 사라지면 스스로도 끝난다.
pub fn shutdownForExit() void {
    const gpa = gpa_ref orelse return;
    web_downloads.waitFinalizing(2000); // 고른 폴더로 옮기는 중이면 잠깐 기다린다(받은 파일이 숨은 임시 이름으로 남지 않게 — W10d)
    stop(gpa);
    // 받던 다운로드는 sidecar 와 함께 멈췄다 — 덜 받은 임시 파일(격리 표지 없음)을 남기지 않는다(W10a 적대 리뷰 3 회차). 종료 확인이 받는 중인 수를 알렸다(W10c).
    web_downloads.sidecarLost();
    web_downloads.reapPrepared(); // 작업 스레드가 만들었지만 아직 반영하지 않은 임시 파일도(4 회차) — 아직 도는 스레드는 W10d
    web_downloads.waitFinalizing(2000); // 위가 고른 폴더에 맡긴 지우기 스레드도(W10d 리뷰 2 회차)
    if (retiring) |*old| {
        // 앱이 끝난다 — 물러나던 sidecar 도 기한 안에 거둔다(앱 종료는 기다려도 된다).
        var waited: i64 = 0;
        while (waited < shutdown_wait_ms and !lsp_process.reapIfExited(old)) : (waited += 20) sleepMs(20);
        if (waited >= shutdown_wait_ms) {
            lsp_process.kill(old, .KILL);
            lsp_process.reapBlocking(old);
        }
        old.deinit(gpa);
        retiring = null;
    }
    releaseRunCopy(&retiring_copy);
    clearDownloadStaging(profile_held or retiring_profile_held); // W10b: 결정 전에 받아 둔 것 — 물러나던 sidecar 까지 거둔 뒤(5 회차)
    profile_held = false;
    retiring_profile_held = false;
    var it = surfaces.iterator();
    while (it.next()) |entry| {
        for (entry.value_ptr.view.clear()) |ring| if (ring) |r| r.release();
        for (entry.value_ptr.popup_view.clear()) |ring| if (ring) |r| r.release();
        freeSurface(gpa, entry.value_ptr);
    }
    surfaces.deinit(gpa);
    if (receiver) |*r| r.close();
    receiver = null;
    surfaces = .empty;
    inbox.deinit(gpa);
    inbox = .empty;
    outbox_pending.deinit(gpa);
    outbox_pending = .empty;
    mock_pump.deinit(gpa); // W9d④
}

// ── 대화상자·파일 선택(W5a) ────────────────────────────────────────────────────────────────────────────
//
// 창은 자기 창에서 **키보드 초점을 가진** Chromium 탭의 요청만 띄운다(뒤쪽 탭·초점 없는 pane 의 대화상자는 초점이 올 때까지
// 기다린다 — 페이지는 그동안 멈춰 있다). 한 창에 하나씩 — sheet 는 창 전체를 막는다.

/// 요청을 적는다. 모르는 브라우저(파괴 경합)·상한·메모리 부족이면 false — 호출자가 곧바로 기본값으로 답한다.
fn queueDialog(gpa: std.mem.Allocator, browser: u64, request: ws.message.RequestId, kind: DialogKind, origin: []const u8, message_text: []const u8, default_text: []const u8, accept: []const u8, offer_suppress: bool) bool {
    const s = surfaces.getPtr(browser) orelse return false;
    if (s.dialogs.items.len >= max_dialogs_per_surface) return false;
    const origin_owned = gpa.dupe(u8, origin) catch return false;
    const message_owned = gpa.dupe(u8, message_text) catch {
        gpa.free(origin_owned);
        return false;
    };
    const default_owned = gpa.dupe(u8, default_text) catch {
        gpa.free(origin_owned);
        gpa.free(message_owned);
        return false;
    };
    const accept_owned = gpa.dupe(u8, accept) catch {
        gpa.free(origin_owned);
        gpa.free(message_owned);
        gpa.free(default_owned);
        return false;
    };
    const dialog: Dialog = .{ .token = next_dialog_token, .request = request, .kind = kind, .origin = origin_owned, .message = message_owned, .default_text = default_owned, .accept = accept_owned, .offer_suppress = offer_suppress };
    next_dialog_token += 1;
    s.dialogs.append(gpa, dialog) catch {
        dialog.free(gpa);
        return false;
    };
    return true;
}

/// 권한 요청(W5b)을 적는다 — 대화상자와 같은 대기열·상한·토큰.
fn queuePermission(gpa: std.mem.Allocator, v: ws.message.PermissionRequest) bool {
    if (!queueDialog(gpa, v.browser, v.request, .permission, v.origin, "", "", "", false)) return false;
    const s = surfaces.getPtr(v.browser).?;
    const d = &s.dialogs.items[s.dialogs.items.len - 1];
    d.permission_kinds = v.kinds;
    d.permission_media = v.media;
    // sheet 없이 답하는 것은 maru 가 스스로 기록한 (탭, 출처)만 — sidecar 의 표시만으로는 아니다(적대 검증).
    d.remembered = v.remembered and locationAllowed(v.browser, v.origin);
    return true;
}

/// W5b2 좌표. null 이면 「없음」(페이지는 「위치를 알 수 없음」).
pub const Position = struct { latitude: f64, longitude: f64, accuracy: f64 };

fn removeDialog(gpa: std.mem.Allocator, s: *Surface, token: u64) void {
    for (s.dialogs.items, 0..) |d, i| if (d.token == token) {
        d.free(gpa);
        _ = s.dialogs.orderedRemove(i);
        return;
    };
}

// ── 사이트 권한 창(2026-11-18 — 사용자 결정 「만들기」) ───────────────────────────────────────────────────────────────────────
// 사람이 Chromium 이 출처마다 기억한 허용·차단을 보고 지운다(앱 메뉴 「Site Permissions…」 — Swift `SitePermissionsWindow`). 표는 sidecar 가
// 프로필에서 읽어 보낸다(`site_settings.zig` — `profile.content_settings.exceptions`). 사람의 답과 에이전트의 답은 같은 자리에 같은 모양이라 똑같이 보인다.

pub const SitePermState = enum(u32) { idle = 0, waiting = 1, ready = 2, engine_off = 3 };

pub const SitePermRow = struct {
    kind: ws.message.SitePermissionKind,
    setting: ws.message.SitePermissionSetting,
    /// sidecar 가 준 출처(지울 때 그대로 돌려준다).
    origin: []u8,
    /// 보이는 출처 — 기본 포트(`https` 443·`http` 80)를 뗀다.
    display: []const u8,
};

var site_perm_rows: std.ArrayList(SitePermRow) = .empty;
var site_perm_request: u32 = 0;
var site_perm_state: SitePermState = .idle;
var site_perm_generation: u64 = 0;
var site_perm_total: u32 = 0;
var site_perm_unlisted: u32 = 0;

/// 창이 앞으로 왔다 — 지금 목록을 묻는다. 엔진이 꺼져 있으면 띄운다(사이트 권한은 프로필에 있다 — 탭이 없어도 본다).
pub fn sitePermissionsRefresh(gpa: std.mem.Allocator) void {
    sitePermSend(gpa, 0, "", monotonicNow());
}

/// 사람이 그 행의 「지우기」 를 눌렀다 — 행은 (종류, 출처)로 찾는다: 지금 표에 그 행이 없으면(그 사이 목록이 바뀌어 빠졌다) 하지 않는다. 번호·세대로
/// 고르면 창이 키가 되며 다시 묻는 순간(그 누름이 창을 키로 만든다) 세대가 올라 첫 누름이 버려졌다(적대 리뷰 1 회차). 지운 뒤의 목록이 온다.
/// 위치를 지우면 maru 의 (탭, 출처) 기록도 지운다 — 다음 요청은 sheet 로 묻는다.
pub fn sitePermissionReset(gpa: std.mem.Allocator, kind: ws.message.SitePermissionKind, origin: []const u8) bool {
    const row = for (site_perm_rows.items) |r| {
        if (r.kind == kind and std.mem.eql(u8, r.origin, origin)) break r;
    } else return false;
    if (row.kind == .geolocation) forgetLocationOrigin(gpa, row.origin);
    var origin_buf: [ws.fields.max_origin_bytes]u8 = undefined;
    @memcpy(origin_buf[0..row.origin.len], row.origin);
    sitePermSend(gpa, @backingInt(row.kind), origin_buf[0..row.origin.len], monotonicNow());
    return true;
}

fn sitePermSend(gpa: std.mem.Allocator, reset_kind: u8, reset_origin: []const u8, now_ms: i64) void {
    gpa_ref = gpa;
    if (!enabled() or latched != null) return sitePermEngineOff();
    if (state == .off) start(now_ms);
    if (state == .off or state == .failed) return sitePermEngineOff();
    site_perm_request +%= 1;
    if (site_perm_request == 0) site_perm_request = 1;
    if (!trySend(gpa, .{ .site_permissions = .{ .request = site_perm_request, .reset_kind = reset_kind, .reset_origin = reset_origin } })) return sitePermEngineOff();
    site_perm_state = .waiting;
    site_perm_generation +%= 1;
}

fn sitePermEngineOff() void {
    site_perm_state = .engine_off;
    site_perm_generation +%= 1;
}

fn acceptSitePermissions(gpa: std.mem.Allocator, v: *const ws.message.SitePermissionsList) void {
    clearSitePermRows(gpa);
    for (v.slice()) |e| {
        const origin = gpa.dupe(u8, e.origin) catch break;
        site_perm_rows.append(gpa, .{ .kind = e.kind, .setting = e.setting, .origin = origin, .display = displayOrigin(origin) }) catch {
            gpa.free(origin);
            break;
        };
    }
    // 차례: 출처, 그다음 종류(같은 사이트의 결정이 모인다).
    std.mem.sort(SitePermRow, site_perm_rows.items, {}, struct {
        fn less(_: void, a: SitePermRow, b: SitePermRow) bool {
            const o = std.mem.order(u8, a.display, b.display);
            return if (o != .eq) o == .lt else @backingInt(a.kind) < @backingInt(b.kind);
        }
    }.less);
    site_perm_total = v.total;
    site_perm_unlisted = v.unlisted;
    site_perm_state = .ready;
    site_perm_generation +%= 1;
}

fn clearSitePermRows(gpa: std.mem.Allocator) void {
    for (site_perm_rows.items) |r| gpa.free(r.origin);
    site_perm_rows.clearRetainingCapacity();
}

/// 기본 포트를 뗀 출처(순수 — 시험한다). `https://a.example:443` → `https://a.example`, `http://h:80` → `http://h`.
pub fn displayOrigin(origin: []const u8) []const u8 {
    if (std.mem.startsWith(u8, origin, "https://") and std.mem.endsWith(u8, origin, ":443")) return origin[0 .. origin.len - 4];
    if (std.mem.startsWith(u8, origin, "http://") and std.mem.endsWith(u8, origin, ":80")) return origin[0 .. origin.len - 3];
    return origin;
}

pub fn sitePermissionsGeneration() u64 {
    return site_perm_generation;
}

pub fn sitePermissionsState() SitePermState {
    // 기다리는 사이 엔진이 멈췄다(되풀이 실패로 쉼·띄우지 못함) — 답은 오지 않는다.
    if (site_perm_state == .waiting and (state == .failed or state == .off or latched != null)) return .engine_off;
    return site_perm_state;
}

pub fn sitePermissionsRows() []const SitePermRow {
    return site_perm_rows.items;
}

/// 싣지 못한 수 — (상한에 잘린 수, 표에 없는 결정 수).
pub fn sitePermissionsHidden() struct { more: u32, unlisted: u32 } {
    const shown: u32 = @intCast(site_perm_rows.items.len);
    return .{ .more = if (site_perm_total > shown) site_perm_total - shown else 0, .unlisted = site_perm_unlisted };
}

/// 시험 전용 — 표를 비운다.
pub fn testResetSitePermissions(gpa: std.mem.Allocator) void {
    if (!builtin.is_test) @compileError("test only");
    clearSitePermRows(gpa);
    site_perm_rows.deinit(gpa);
    site_perm_rows = .empty;
    site_perm_request = 0;
    site_perm_state = .idle;
    site_perm_total = 0;
    site_perm_unlisted = 0;
}

/// 그 탭에서 다음에 띄울 요청(아직 아무 창도 안 띄운 첫 요청). 앞 요청이 떠 있으면 null — 한 탭은 하나씩. 기억된 위치
/// 요청(W5b2)은 sheet 가 없으니 건너뛴다(`nextLocation`).
pub fn nextDialog(surface_id: u64) ?*const Dialog {
    const s = surfaces.getPtr(surface_id) orelse return null;
    for (s.dialogs.items) |*d| {
        // 에이전트가 허용한 요청도 sheet 가 없다 — 창이 맡아 macOS 권한·좌표를 구해 답한다(`nextAgentAllow`).
        if (d.remembered or d.agent != .none) continue;
        return if (d.shown_by == 0) d else null;
    }
    return null;
}

/// W5b2: 아직 아무 창도 맡지 않은 기억된 위치 요청(모든 탭에서 — 보이지 않는 탭도 sheet 없이 답한다). 맡은 창을 적는다.
pub fn nextLocation(window: usize) ?struct { surface_id: u64, token: u64 } {
    for (surfaces.keys(), surfaces.values()) |surface_id, *s| {
        for (s.dialogs.items) |*d| if (d.remembered and d.shown_by == 0) {
            d.shown_by = window;
            return .{ .surface_id = surface_id, .token = d.token };
        };
    }
    return null;
}

/// 에이전트가 허용한 권한 요청 하나(모든 탭에서 — 보이지 않는 탭도). 맡은 창을 적는다 — 그 창이 사람의 허용 단추와 같은 길로 답한다
/// (`allowOsrPermission` — macOS 권한을 받고, 위치면 좌표를 구한다).
pub fn nextAgentAllow(window: usize) ?struct { surface_id: u64, token: u64, kinds: u32, media: u8 } {
    for (surfaces.keys(), surfaces.values()) |surface_id, *s| {
        for (s.dialogs.items) |*d| if (d.kind == .permission and d.agent == .allow_pending) {
            d.agent = .allow_taken;
            d.agent_by = window;
            return .{ .surface_id = surface_id, .token = d.token, .kinds = d.permission_kinds, .media = d.permission_media };
        };
    }
    return null;
}

/// W5b2: 위치 요청의 답 — `accept` 면 좌표(없으면 「없음」)를 먼저 걸고 허용한다(허용 뒤에 걸면 기다리던 요청이 실패한다 —
/// 실측), 아니면 그 답만. 답했으면 true — 위치 요청이 아니거나 이미 사라졌으면 false.
pub fn replyLocation(gpa: std.mem.Allocator, surface_id: u64, token: u64, position: ?Position, result: ws.message.PermissionResult, by: ReplyBy) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    const d = dialogPending(surface_id, token) orelse return false;
    if (d.kind != .permission or d.permission_kinds & ws.message.PermissionKind.geolocation.bit() == 0) return false;
    const request = d.request;
    // 기다리는 사이 그 출처를 차단했다 — 허용으로 답하지 않는다(늦은 허용이 차단을 덮어쓰지 않게).
    const effective: ws.message.PermissionResult = if (d.revoked and result == .accept) .ignore else result;
    if (d.agent != .none) noteAgentOutcome(token, effective, if (effective == .accept)
        (if (position != null) AgentOutcome.answered else .no_location)
    else if (effective == .ignore)
        (if (d.revoked) AgentOutcome.site_blocked else .macos_blocked)
    else
        .answered);
    // sheet 에서 허용했다 — 이 탭에서 이 출처의 다음 요청(Chromium 은 부를 때마다 묻는다)은 sheet 없이 답한다.
    if (!d.remembered and effective == .accept) allowLocation(gpa, surface_id, d.origin);
    removeDialog(gpa, s, token);
    if (!s.created) return true;
    if (effective == .accept) {
        const geo: ws.message.Geolocation = if (position) |p| .{ .browser = surface_id, .request = request, .available = true, .latitude = p.latitude, .longitude = p.longitude, .accuracy = p.accuracy } else .{ .browser = surface_id, .request = request, .available = false };
        // 규칙(범위·유한)을 못 지나는 좌표는 「없음」으로.
        ws.fields.checkGeolocation(geo) catch {
            send(gpa, .{ .geolocation = .{ .browser = surface_id, .request = request, .available = false } });
            send(gpa, .{ .permission_reply = .{ .browser = surface_id, .request = request, .result = .accept, .user = by == .human } });
            return true;
        };
        send(gpa, .{ .geolocation = geo });
    }
    send(gpa, .{ .permission_reply = .{ .browser = surface_id, .request = request, .result = effective, .user = by == .human } });
    return true;
}

pub fn markDialogShown(surface_id: u64, token: u64, window: usize) void {
    const s = surfaces.getPtr(surface_id) orelse return;
    for (s.dialogs.items) |*d| if (d.token == token) {
        d.shown_by = window;
        return;
    };
}

/// 그 요청이 아직 답을 기다리는가 — 창은 떠 있는 요청이 사라지면(이동·닫힘·sidecar 재시작) 창을 닫는다.
pub fn dialogPending(surface_id: u64, token: u64) ?*const Dialog {
    const s = surfaces.getPtr(surface_id) orelse return null;
    for (s.dialogs.items) |*d| if (d.token == token) return d;
    return null;
}

/// 대화상자·파일 선택·권한 요청에 누가 답했나(W9e② 적대 검증 v20c N3). `human` — 사람이 maru 의 sheet 로 답했다: 사람이 그 탭을 쓴 것이다(사용자
/// 결정 2·7 — 그 탭의 trace 를 버리고 CPU·네트워크 조건을 푼다; prompt 에 친 글이 페이지로 가고 그 화면이 스크린샷에 든다). `program` — 에이전트의
/// `browser.handleDialog`·maru 가 스스로 낸 답(창 닫힘의 취소·기억된 위치 요청·막힌 요청의 자동 답). sidecar 는 둘을 가를 수 없어 답에 싣는다(`user`).
/// `agent` — 에이전트의 `browser.permission`(sidecar 에는 program 과 같다 — `user` 거짓). 답이 부른 다음 대화상자는 에이전트 것이다(`agent_input_ms`).
pub const ReplyBy = enum { human, program, agent };

/// 에이전트가 답한 권한 요청이 어떻게 끝났나(`browser.permission` 의 `outcome`). `answered` — 그 답이 페이지로 갔다. `no_location` — 위치를
/// 허용했지만 maru 가 좌표를 구하지 못했다(페이지는 「위치를 알 수 없음」). `macos_blocked` — macOS 가 Maru 의 장치(카메라·마이크·화면·위치)를
/// 막았다(페이지에는 「못 물음」 — 사람의 허용과 같다). `site_blocked` — 기다리는 사이 사람이 그 출처의 위치를 차단했다.
pub const AgentOutcome = enum { answered, no_location, macos_blocked, site_blocked };
pub const AgentAllow = enum { none, allow_pending, allow_taken };

const AgentOutcomeRecord = struct { token: u64 = 0, result: ws.message.PermissionResult = .ignore, outcome: AgentOutcome = .answered };
/// 에이전트가 답한 요청의 끝(번호 → 답). 탭 run 이 곧 가져간다 — 고리라 가져가지 않은 옛것은 덮인다.
var agent_outcomes: [16]AgentOutcomeRecord = @splat(.{});
var agent_outcome_next: usize = 0;

fn noteAgentOutcome(token: u64, result: ws.message.PermissionResult, outcome: AgentOutcome) void {
    agent_outcomes[agent_outcome_next] = .{ .token = token, .result = result, .outcome = outcome };
    agent_outcome_next = (agent_outcome_next + 1) % agent_outcomes.len;
}

/// 그 요청의 끝을 가져간다(한 번).
pub fn takeAgentOutcome(token: u64) ?struct { result: ws.message.PermissionResult, outcome: AgentOutcome } {
    for (&agent_outcomes) |*r| if (r.token == token and token != 0) {
        r.token = 0;
        return .{ .result = r.result, .outcome = r.outcome };
    };
    return null;
}

/// JS 대화상자의 답. 요청이 없으면(이미 사라졌다) 무동작. `suppress` 면 그 페이지가 이동할 때까지 대화상자를 더 띄우지 못한다.
pub fn replyDialog(gpa: std.mem.Allocator, surface_id: u64, token: u64, accept: bool, text: []const u8, suppress: bool, by: ReplyBy) void {
    const s = surfaces.getPtr(surface_id) orelse return;
    const d = dialogPending(surface_id, token) orelse return;
    if (d.kind.isFile() or d.kind == .permission) return;
    const request = d.request;
    // 답 글은 대화상자 글 규칙(상한·제어 문자)에 맞게 다듬는다 — 글자 경계에서 자르고 줄바꿈·탭 밖의 제어 문자는 공백으로
    // (통째로 버리면 긴 답이 빈 답이 된다 — 적대 검증).
    var buf: [ws.wire.max_text_bytes]u8 = undefined;
    const clamped = ws.text.clampUtf8(text, buf.len);
    @memcpy(buf[0..clamped.len], clamped);
    ws.text.replaceControlKeepLines(buf[0..clamped.len]);
    // 물은 닫기의 떠나기 확인(W6j): 떠나기면 닫힘을 기다린다(시한 — 안 닫히면 강제), 머무르기면 탭을 둔다.
    if (d.kind == .before_unload and s.close_ask == .asked) {
        s.close_ask = if (accept) .asking else .stayed;
        s.close_ask_since_ms = monotonicNow();
    }
    // W9c③ 적대 리뷰 5 회차 N3b: 떠나기 확인에 「떠나기」 — 이동은 이제 시작된다. 그것을 알리는 `main_frame_navigating`(CEF `on_before_browse`)은 이
    // 답 **뒤에** 온다(실측 `t_bu_leave`: 답 → 1 ms 뒤 navigating → 8 ms 뒤 page_started) — 그 전에 아래 flush 가 미룬 정리를 보내면 확정까지 붙잡혀
    // 그 탭의 DevTools 자리를 쥐었다(4 회차 N3 가 막으려던 모양). 지금 「확정되지 않은 이동」 으로 적는다 — 확정·불러오기 끝이 늘 그렇듯 푼다(이동이
    // 시작되지 않아도 불러오기의 끝(`nav_state` 의 「불러오는 중 아님」)이나 탭 닫힘이 푼다).
    if (d.kind == .before_unload and accept) s.nav_uncommitted = true;
    removeDialog(gpa, s, token);
    if (s.created) send(gpa, .{ .dialog_reply = .{ .browser = surface_id, .request = request, .accept = accept, .text = buf[0..clamped.len], .suppress = suppress, .user = by == .human } });
    flushDeferredCalls(gpa); // 답 뒤에 — 대화상자가 풀린 다음 미룬 정리를 보낸다(3 회차 — 「떠나기」 면 위에서 확정까지 둔다)
}

// ── W9c②: 에이전트가 대화상자를 보고 답한다 ────────────────────────────────────────────────────────────────────────

const never_ms: i64 = std.math.minInt(i64) / 2;

/// 도착한 대화상자의 원인(`dialog_cause.classify`) — 팝업 가족 전체의 마지막 에이전트 입력과 마지막 사용자 입력(페이지 입력·페이지 밖
/// 동작 중 나중 것)으로. 가족 탭의 입력도 친다(연 탭의 누름이 팝업의 alert 를 부를 수 있다). 사용자가 고른 닫기를 묻는 중에 온 떠나기
/// 확인은 시각과 무관하게 사용자 것이다(에이전트의 닫기·`closeAskedByAgent` 는 아니다).
fn arrivalCause(surface_id: u64, kind: DialogKind, now_ms: i64) dialog_cause.Cause {
    const me = surfaces.getPtr(surface_id) orelse return .unknown;
    const user_close = kind == .before_unload and (me.close_ask == .asking or me.close_ask == .asked) and !me.close_ask_agent;
    const family = popupFamily(surface_id);
    var agent_ms: i64 = never_ms;
    var user_ms: i64 = never_ms;
    for (surfaces.keys(), surfaces.values()) |id, *s| {
        if (popupFamily(id) != family) continue;
        agent_ms = @max(agent_ms, s.agent_input_ms);
        user_ms = @max(user_ms, @max(s.last_user_input_ms, s.user_action_ms));
    }
    return dialog_cause.classify(agent_ms, user_ms, now_ms, user_close);
}

/// 방금 넣은(마지막) 대화상자에 원인·도착 시각을 적는다.
fn stampArrival(surface_id: u64, cause: dialog_cause.Cause, now_ms: i64) void {
    const s = surfaces.getPtr(surface_id) orelse return;
    if (s.dialogs.items.len == 0) return;
    const d = &s.dialogs.items[s.dialogs.items.len - 1];
    d.cause = cause;
    d.arrived_ms = now_ms;
}

/// 주소의 출처(`scheme://host[:port]` — 주소의 앞 조각). 출처 규칙(`fields.checkOrigin` — 사용자 정보 `@` 등)을 못 지나면 빈 글.
/// 떠나기 확인·파일 선택은 sidecar 가 출처를 싣지 않는다(실측 — 빈 글) — 탭 주소에서 낸다.
pub fn urlOrigin(url: []const u8) []const u8 {
    const sep = std.mem.indexOf(u8, url, "://") orelse return "";
    var end = url.len;
    for (url[sep + 3 ..], sep + 3..) |c, i| if (c == '/' or c == '?' or c == '#') {
        end = i;
        break;
    };
    const origin = url[0..end];
    ws.fields.checkOrigin(origin) catch return "";
    return origin;
}

/// `browser.dialog` 의 한 줄 — 빌린 글은 다음 `apply`·답까지만 유효하다(곧 JSON 으로 옮긴다).
pub const DialogEntry = struct {
    tab: u64,
    token: u64,
    kind: DialogKind,
    message: []const u8,
    origin: []const u8,
    default_text: []const u8,
    /// 누가 띄웠나(정보 — 에이전트가 답해도 되는가는 가르지 않는다, 사용자 결정 2026-11-17).
    cause: dialog_cause.Cause,

    pub fn kindName(self: DialogEntry) []const u8 {
        return self.kind.wireName();
    }
};

fn entryOf(id: u64, s: *const Surface, d: *const Dialog) DialogEntry {
    return .{
        .tab = id,
        .token = d.token,
        .kind = d.kind,
        .message = d.message,
        .origin = if (d.origin.len > 0) d.origin else urlOrigin(s.url orelse ""),
        // 파일 선택의 기본 경로는 싣지 않는다 — 사용자가 마지막에 연 폴더가 샜다(계획 공격 1 회차).
        .default_text = if (d.kind == .prompt) d.default_text else "",
        // 에이전트가 물은 닫기를 사용자가 이어받았으면(⌘W) 그 떠나기 확인은 이제 사용자 것이다(W9c② 적대 리뷰 1 회차: 에이전트가 「머무르기」
        // 로 사용자의 닫기를 무를 수 있었다).
        .cause = if (d.kind == .before_unload and (s.close_ask == .asking or s.close_ask == .asked) and !s.close_ask_agent) .user else d.cause,
    };
}

/// W9c①: 그 탭의 콘솔을 `who`(읽는 쪽 — `web_osr_console.Authorizer`)가 볼 수 있는 만큼 `[{level,text}]` JSON 으로(`out` 이 소유).
/// `gpa` 는 줄을 잡은 할당자(`gpaRef`) — `clear`·새로 묶일 때 줄을 놓는다. 한 번도 배치되지 않은 탭·엔진이 돈 적 없는 탭은 `[]`.
pub fn consoleRead(gpa: std.mem.Allocator, out: std.mem.Allocator, surface_id: u64, who: u64, clear: bool) std.mem.Allocator.Error![]u8 {
    const s = surfaces.getPtr(surface_id) orelse return out.dupe(u8, "[]");
    return s.console.read(gpa, out, who, clear);
}

fn consoleLevel(level: ws.message.ConsoleLevel) console_ring.Level {
    return switch (level) {
        .log => .log,
        .info => .info,
        .warn => .warn,
        .@"error" => .@"error",
        .debug => .debug,
    };
}

// ── W9d①: 네트워크 기록(`browser.network`·`browser.networkRequest`) ─────────────────────────────────────────────────────

/// app 이 아는 `browser_network` grant 하나 — 탭·읽는 쪽(`consoleAuthorizer` 와 같은 값 — grant 마다 다르다)·grant 를 쥔 pane(적대 리뷰 2 회차
/// N6 — 한 읽는 쪽이 grant 를 쥔 탭들을 가른다)·grant 호스트(에이전트가 연 탭의 태어날 때 grant 는 비었다 — 어느 사이트든)·태어날 때의
/// grant 인가. `any_host` — 어느 사이트든 인가하는 grant(에이전트 탭의 태어날 때 grant)다. 거짓이면 `host` 에 묶였다 — 빈 호스트(빈 사이트로
/// 좁혔다)는 아무것도 덮지 않는다(적대 리뷰 3 회차: 전에는 빈 호스트가 「어느 사이트든」 이라 따로 `bound_empty` 를 달아야 했다 — 빠뜨리면 넓어졌다).
pub const NetworkGrant = struct { tab: u64, who: u64, host: []const u8 = "", birth: bool = false, any_host: bool = false, pane: u64 = 0 };

/// W9d①: grant 가 바뀔 때마다 app 이 전체 목록을 알린다 — 탭마다 읽는 쪽을 맞추고, grant 가 있으면 sidecar 에 지켜보기를 켜고(호스트·설정),
/// 마지막 grant 가 사라지면 끄고 기록을 지운다. 넘치는 grant 는 버린다(저장소 상한과 같아 오지 않는다).
pub fn networkSync(grants: []const NetworkGrant) void {
    net_grant_count = 0;
    for (grants) |g| {
        if (net_grant_count == net_grants.len) break;
        net_grants[net_grant_count] = .{ .tab = g.tab, .who = g.who, .host = if (g.any_host) .{} else .init(g.host), .birth = g.birth, .any_host = g.any_host, .pane = g.pane };
        net_grant_count += 1;
    }
    // 엔진이 돈 적 없으면(할당자 없음) 기록도 없다 — 목록만 쥐고, 첫 배치가 기록을 만들 때 맞춘다(`ensure`).
    const gpa = gpa_ref orelse return;
    var it = surfaces.iterator();
    while (it.next()) |e| reconcileNetwork(gpa, e.key_ptr.*, e.value_ptr);
}

/// W9d①: 설정 `browser.agent-network-full` — 바뀌면 지켜보는 탭마다 sidecar 에 다시 알린다(꺼지면 그 뒤로 sidecar 가 값을 덜어 보낸다).
/// 꺼질 때 사용자가 이미 몬 에이전트 탭의 어느 호스트든 grant 는 곧 몰기 전의 사이트로 좁힌다(적대 리뷰 2 회차 N3 — 켜진 동안 몬 탭은 좁히기를
/// 남기지 않아, 꺼진 뒤 다음 몰기가 사용자의 사이트(은행)로 좁혔다).
pub fn setNetworkFull(value: bool) void {
    if (net_full == value) return;
    net_full = value;
    if (!value) {
        var dit = surfaces.iterator();
        while (dit.next()) |e| {
            if (e.value_ptr.net_drove_host) |h| narrowNetwork(e.key_ptr.*, e.value_ptr, h);
            // W9d③ 2 차 검증 NEW-2: 막기의 켬에만 보이는 수(서비스 워커 길·다른 사이트 리다이렉트)도 본문처럼 — 꺼지면 지우고, 꺼진 동안은 적지 않는다
            // (`onHits`). 숨기기만 하면 나중에 켤 때 꺼진 동안의 수가 보였다.
            e.value_ptr.block.forgetFullCounts();
            e.value_ptr.mock.forgetFullCounts(); // W9d④: 가짜의 서비스 워커 수도(main 위로 옮기며 — NEW-2 와 같은 꼴)
        }
    }
    const gpa = gpa_ref orelse return; // 엔진이 돈 적 없다 — 지켜보는 탭이 없다
    var it = surfaces.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.net_on) sendNetWatch(gpa, e.key_ptr.*, e.value_ptr);
        // W9d②: 꺼지면 켜진 동안 받은 본문을 지운다 — 다른 사이트의 본문까지 받던 판의 것이다(그 뒤로 sidecar 는 덮이지 않는 호스트의 본문을
        // 받지 않는다 — `not_covered`). 기록은 새 세션으로 이어 간다(적대 리뷰 1 회차 LOW-2 — 켜진 동안의 세션 frame 은 지운 뒤 받지 않는다).
        if (!value) wipeBodies(gpa, e.key_ptr.*, e.value_ptr);
    }
}

pub fn networkFull() bool {
    return net_full;
}

fn reconcileNetwork(gpa: std.mem.Allocator, id: u64, s: *Surface) void {
    var desired: [maru.session.control_pane_grant.capacity]net_ring.Desired = undefined;
    var n: usize = 0;
    for (net_grants[0..net_grant_count]) |g| if (g.tab == id) {
        desired[n] = .{ .who = g.who, .birth = g.birth };
        n += 1;
    };
    if (n == 0) {
        s.net_drove_host = null;
        if (s.net_on) {
            s.net_on = false;
            s.network.wipe(gpa, &net_budget); // 철회·마지막 grant 가 사라졌다 — 적은 것을 남기지 않는다
            s.rec_floor = s.rec_last_session; // W9d② 적대 리뷰 1 회차 LOW-2: 지운 뒤의 옛 세션 본문은 받지 않는다
        }
        recordOff(gpa, id, s); // W9d②: 본문은 네트워크 기록 위에 선다
        // W9d③: 막기도 네트워크 지켜보기 위에 선다 — sidecar 는 지켜보기를 끄면 그 탭의 규칙을 버린다(보낼 것이 없다).
        if (s.block.clearAll()) s.block.sent_gen = s.block.gen;
        // W9d④: 가짜도(본문도 지운다 — 앱 셈을 돌려준다).
        if (s.mock.clearAll(gpa, &mock_budget)) s.mock.sent_gen = s.mock.gen;
        mock_pump.dropTab(id);
    } else {
        s.network.syncReaders(desired[0..n]);
        s.net_on = true;
    }
    sendNetWatch(gpa, id, s);
}

/// 지금 바라는 지켜보기를 sidecar 에 알린다(브라우저가 있을 때만 — 없으면 `browser_created` 가 부른다). 같은 값이면 다시 보내지 않는다.
fn sendNetWatch(gpa: std.mem.Allocator, id: u64, s: *Surface) void {
    var key: NetWatchKey = .{ .on = s.net_on, .full = s.net_on and net_full };
    if (s.net_on) {
        // 어느 호스트든 grant 와 묶인 grant 를 함께 싣는다 — sidecar 는 둘을 합쳐 덮는다(W9d① 적대 리뷰 3 회차 P1a: 전에는 묶인 호스트만 실려 에이전트
        // 제 사이트의 값까지 덜었다). 읽는 쪽마다의 투영은 maru 가 한다. 묶인 호스트가 넷을 넘으면 그 뒤는 싣지 않는다(덮이지 않는 것으로 —
        // 넓히지 않는다). 빈 사이트로 좁힌 grant 는 아무것도 싣지 않는다 — 빈 목록은 아무것도 덮지 않는다(전의 `invalid` 대신).
        for (net_grants[0..net_grant_count]) |g| {
            if (g.tab != id) continue;
            if (g.any_host) {
                key.any_host = true;
                continue;
            }
            if (g.host.len == 0 or key.count == key.hosts.len) continue;
            const dup = for (key.hosts[0..key.count]) |*h| {
                if (h.eql(&g.host)) break true;
            } else false;
            if (dup) continue;
            ws.net_fields.checkHost(g.host.slice()) catch continue;
            key.hosts[key.count] = g.host;
            key.count += 1;
        }
    }
    if (!s.created) return;
    if (s.net_sent) |*sent| if (sent.eql(&key)) return;
    // 꺼진 적이 없는 탭에 「끔」 을 보내지 않는다(sidecar 는 처음부터 꺼져 있다).
    if (s.net_sent == null and !key.on) return;
    var msg: ws.message.NetWatch = .{ .browser = id, .on = key.on, .full = key.full, .any_host = key.any_host, .host_count = key.count };
    for (key.hosts[0..key.count], 0..) |*h, i| msg.hosts[i] = h.slice();
    send(gpa, .{ .net_watch = msg });
    s.net_sent = key;
    if (std.c.getenv("MARU_WEB_OSR_TEST_INPUT") != null) std.debug.print("osr-test net-watch {d} on={} full={} any_host={} hosts={d}\n", .{ id, key.on, key.full, key.any_host, key.count });
}

/// W9d①: 네트워크를 읽는 쪽 — 읽는 쪽 번호(`consoleAuthorizer`), grant 를 쥔 pane(적대 리뷰 2 회차 N6 — null 은 시험만: 읽는 탭만 제 것이다.
/// `browser_network` 는 cap 으로 발급하지 않아 읽는 쪽은 늘 pane grant 다 — 5 회차 N2), grant 호스트(지금 값 —
/// 좁혀졌으면 좁힌 사이트), 그 grant 가 그 호스트에 묶였는가(모달로 받은 grant·좁힌 태어날 때 grant), 그 읽는 쪽이 이 탭에 쥔 `browser_storage`
/// grant 의 호스트(3 회차 D1 — 쿠키 권한: 자격 증명 값은 그 호스트를 덮을 때만, 없으면 빈 글), 그 쿠키 권한이 어느 호스트든인가(`cookie_any_host` —
/// 전권의 값, A0: 모든 호스트를 덮는다).
pub const NetReader = struct {
    who: u64,
    pane: ?u64 = null,
    grant_host: []const u8 = "",
    host_bound: bool = false,
    cookie_host: []const u8 = "",
    cookie_any_host: bool = false,
    /// W9d②: 그 pane 이 이 탭에 쥔 `browser_network_body` grant 의 읽는 쪽 번호(없으면 null — 본문은 `needs_body_permission`), 그 호스트(어느
    /// 호스트든이면 `body_any_host`).
    body_who: ?u64 = null,
    body_host: []const u8 = "",
    body_any_host: bool = false,

    fn bodyQuery(self: NetReader, want: bool, offset: u32, max: u32) net_ring.BodyQuery {
        return .{ .who = self.body_who, .host = self.body_host, .any_host = self.body_any_host, .want = want, .offset = offset, .max_bytes = max };
    }
};

/// W9d①: 읽기의 관점 — 설정과 grant 호스트(비었으면 탭의 지금 문서 호스트 — 에이전트 탭의 태어날 때 grant).
/// `host_bound` 면 읽는 쪽의 grant 가 `grant_host` 에 묶였다(`top_bound` — 적대 리뷰 1 회차 F2: 그 사이트가 아닐 때의 요청은 숨긴다; 빈 호스트로
/// 좁혀졌으면 모두 숨는다). 아니면(어느 호스트든 grant) 투영은 탭의 지금 호스트로. 설정이 꺼졌으면 이 읽는 쪽(그 pane —
/// `reader.pane`)이 `browser_network` grant 를 쥔 탭들을 `reader_tabs` 에(읽는 탭 `read_tab` 포함), 그 밖의 탭이 지금
/// 보이는 출처(F4·2 회차 N6 — 다른 pane 에게만 허락된 탭도 이 읽는 쪽에게는 허락되지 않은 탭이다)를 `shared` 에 담아 싣는다(`origin_buf` 에 쓴다).
fn netView(s: ?*const Surface, read_tab: u64, reader: NetReader, lists: *NetViewLists, origin_buf: []u8, gpa: std.mem.Allocator) std.mem.Allocator.Error!net_ring.View {
    var host = reader.grant_host;
    if (!reader.host_bound and host.len == 0) if (s) |sp| if (netKnownUrl(sp)) |u| {
        host = maru.session.control_pane_grant.hostOfUrl(u) orelse "";
    };
    var shared_unknown = false;
    if (!net_full) {
        try lists.tabs.append(gpa, read_tab);
        if (reader.pane) |pane| for (net_grants[0..net_grant_count]) |g| if (g.pane == pane and std.mem.indexOfScalar(u64, lists.tabs.items, g.tab) == null) {
            try lists.tabs.append(gpa, g.tab);
        };
        var at: usize = 0;
        var it = surfaces.iterator();
        while (it.next()) |e| {
            if (std.mem.indexOfScalar(u64, lists.tabs.items, e.key_ptr.*) != null) continue;
            // 4 회차 C3: 주소가 옛 것인 탭은 지금 어느 출처인지 모른다 — 어느 출처든 보일 수 있다고 친다(서비스 워커 요청은 수만).
            if (e.value_ptr.url_stale) shared_unknown = true;
            const u = netKnownUrl(e.value_ptr) orelse continue;
            if (at + ws.message.max_net_origin_bytes > origin_buf.len) break; // 넘치면 그 뒤 탭은 요청 때의 표지(`sw_tabs`)만 본다
            const o = ws.net_policy.originOf(u, origin_buf[at..][0..ws.message.max_net_origin_bytes]);
            if (o.len == 0) continue;
            try lists.shared.append(gpa, o);
            at += o.len;
        }
    }
    return .{ .full = net_full, .grant_host = host, .top_bound = reader.host_bound, .shared_sw_origins = lists.shared.items, .shared_sw_unknown = shared_unknown, .reader_tabs = lists.tabs.items, .cookie_host = reader.cookie_host, .cookie_any_host = reader.cookie_any_host };
}

/// W9d① 적대 리뷰 4 회차 C3: 네트워크 판정에 쓸 탭의 지금 주소 — 새 문서의 주소가 아직 오지 않았으면(`url_stale` — 32 KiB 를 넘는 주소는 끝내
/// 오지 않는다) null. 옛 주소의 호스트로 다른 사이트 iframe 안 요청(첫 사이트가 비어 온다)을 그 사이트의 것으로 치면 묶인 읽는 쪽에게 보였다.
fn netKnownUrl(s: *const Surface) ?[]const u8 {
    if (s.url_stale) return null;
    return s.url;
}

/// `netView` 가 채우는 목록 둘(읽는 동안만).
const NetViewLists = struct {
    shared: std.ArrayList([]const u8) = .empty,
    tabs: std.ArrayList(u64) = .empty,

    fn deinit(self: *NetViewLists, gpa: std.mem.Allocator) void {
        self.shared.deinit(gpa);
        self.tabs.deinit(gpa);
    }
};

/// 지켜보지 않는 탭의 출처를 담을 자리(읽을 때 한 번 — 탭이 많으면 앞의 것만).
const net_shared_origin_bytes = 64 * ws.message.max_net_origin_bytes;

/// W9d①: `browser.network` — 그 읽는 쪽이 볼 수 있는 요청 목록 JSON(`out` 소유). 기록이 없는 탭은 빈 목록.
pub fn networkList(out: std.mem.Allocator, surface_id: u64, reader: NetReader, q: net_ring.Query) std.mem.Allocator.Error![]u8 {
    var lists: NetViewLists = .{};
    defer lists.deinit(out);
    const origin_buf = try out.alloc(u8, net_shared_origin_bytes);
    defer out.free(origin_buf);
    const s = surfaces.getPtr(surface_id) orelse {
        var empty: net_ring.Ring = .{};
        return empty.list(out, 0, try netView(null, surface_id, reader, &lists, origin_buf, out), q, reader.bodyQuery(false, 0, 0));
    };
    var patterns: [block_mod.max_rules]net_ring.BlockPattern = undefined;
    var view = try netView(s, surface_id, reader, &lists, origin_buf, out);
    if (reader.pane) |pane| view.block_patterns = s.block.ownerPatterns(pane, &patterns); // W9d③: 패턴은 주인에게만
    var mocks: [mock_mod.max_rules]net_ring.MockRule = undefined;
    if (reader.pane) |pane| view.mock_rules = mockRulesOf(s, pane, &mocks); // W9d④: 패턴·본문은 주인에게만
    var json = try s.network.list(out, reader.who, view, q, reader.bodyQuery(false, 0, 0));
    // W9d②: 기록 상태를 덧붙인다(`recording` — 켜 두었는가·sidecar 가 알린 상태).
    if (s.rec_on and json.len > 1 and json[json.len - 1] == '}') {
        const tail = try std.fmt.allocPrint(out, ",\"recording\":\"{s}\"}}", .{recordStateName(s)});
        defer out.free(tail);
        const grown = try out.realloc(json, json.len - 1 + tail.len);
        @memcpy(grown[grown.len - tail.len ..], tail);
        json = grown;
    }
    // W9d③: 문을 지나지 못해 기록 없이 막은 수(막힌 요청이 목록에 다 보이지 않을 수 있다).
    if (s.block.active() and json.len > 1 and json[json.len - 1] == '}') {
        const tail = try std.fmt.allocPrint(out, ",\"blocked_unrecorded\":{d}}}", .{s.block.unrecorded});
        defer out.free(tail);
        const grown = try out.realloc(json, json.len - 1 + tail.len);
        @memcpy(grown[grown.len - tail.len ..], tail);
        json = grown;
    }
    return json;
}

/// W9d①: `browser.networkRequest` — 그 요청의 자세한 것 JSON(`out` 소유).
pub fn networkDetail(out: std.mem.Allocator, surface_id: u64, reader: NetReader, req: u64, body: BodyRead) net_ring.DetailError![]u8 {
    const s = surfaces.getPtr(surface_id) orelse return error.UnknownRequest;
    var lists: NetViewLists = .{};
    defer lists.deinit(out);
    const origin_buf = try out.alloc(u8, net_shared_origin_bytes);
    defer out.free(origin_buf);
    var patterns: [block_mod.max_rules]net_ring.BlockPattern = undefined;
    var view = try netView(s, surface_id, reader, &lists, origin_buf, out);
    if (reader.pane) |pane| view.block_patterns = s.block.ownerPatterns(pane, &patterns); // W9d③
    var mocks: [mock_mod.max_rules]net_ring.MockRule = undefined;
    if (reader.pane) |pane| view.mock_rules = mockRulesOf(s, pane, &mocks); // W9d④
    return s.network.detail(out, reader.who, view, req, reader.bodyQuery(body.want, body.offset, body.max_bytes));
}

/// W9d②: `browser.networkRequest` 의 본문 인자.
pub const BodyRead = struct { want: bool = false, offset: u32 = 0, max_bytes: u32 = net_ring.default_body_read_bytes };

// ── W9d②: 응답 본문 기록(`browser.networkRecord`) ─────────────────────────────────────────────────────────────

// ── W9d③: 요청 막기(`browser.networkBlock`) ─────────────────────────────────────────────────────────────

/// W9d③: app 이 마지막으로 알린 `browser_network_block` grant 들(`networkBlockSync`).
var block_grants: [maru.session.control_pane_grant.capacity]NetGrantCopy = undefined;
var block_grant_count: usize = 0;

/// W9d③: grant 가 바뀔 때마다 app 이 `browser_network_block` grant 전체 목록을 알린다(`networkSync` 뒤 — 네트워크 grant 가 먼저 맞춰진 뒤) —
/// 주인이 grant 를 잃은 규칙·엄격을 버리고 sidecar 에 다시 보낸다(계획 §2·§10).
pub fn networkBlockSync(grants: []const NetworkGrant) void {
    block_grant_count = 0;
    for (grants) |g| {
        if (block_grant_count == block_grants.len) break;
        block_grants[block_grant_count] = .{ .tab = g.tab, .who = g.who, .host = if (g.any_host) .{} else .init(g.host), .birth = g.birth, .any_host = g.any_host, .pane = g.pane };
        block_grant_count += 1;
    }
    const gpa = gpa_ref orelse return;
    var it = surfaces.iterator();
    while (it.next()) |e| reconcileBlock(gpa, e.key_ptr.*, e.value_ptr);
}

fn reconcileBlock(gpa: std.mem.Allocator, id: u64, s: *Surface) void {
    if (!s.block.active()) return;
    var owners: [maru.session.control_pane_grant.capacity]block_mod.OwnerGrant = undefined;
    var no: usize = 0;
    for (block_grants[0..block_grant_count]) |*g| if (g.tab == id) {
        owners[no] = .{ .pane = g.pane, .any_host = g.any_host, .host = g.host.slice() };
        no += 1;
    };
    var panes: [maru.session.control_pane_grant.capacity]u64 = undefined;
    var np: usize = 0;
    for (net_grants[0..net_grant_count]) |g| if (g.tab == id) {
        panes[np] = g.pane;
        np += 1;
    };
    if (s.block.sync(owners[0..no], panes[0..np])) sendNetBlock(gpa, id, s);
}

/// 지금의 규칙·엄격을 sidecar 에 알린다(브라우저가 있고 지켜볼 때만 — 없으면 `browser_created` 가 부른다, 지켜보기 끔은 sidecar 가 버렸다).
fn sendNetBlock(gpa: std.mem.Allocator, id: u64, s: *Surface) void {
    if (!s.created or !s.net_on or s.block.sent_gen == s.block.gen) return;
    // 만들지 못한 frame 을 보낸 것으로 적지 않는다(20 회 검증 B DEF-2 — 빈 사이트의 frame 을 codec 이 거절해 버렸는데 보낸 세대로 적혀, 그 뒤
    // 모든 바꾸기가 sidecar 에 가지 않았다). 결과에 `failed` 로 보이고 다음 바꾸기가 다시 해 본다.
    if (!trySend(gpa, .{ .net_block = s.block.toWire(id) })) {
        s.block.markUnsendable();
        std.log.warn("web osr: net_block for tab {d} (generation {d}) failed the codec — not sent", .{ id, s.block.gen });
        return;
    }
    s.block.sent_gen = s.block.gen;
    if (std.c.getenv("MARU_WEB_OSR_TEST_INPUT") != null) std.debug.print("osr-test net-block {d} gen={d} rules={d} strict={}\n", .{ id, s.block.gen, s.block.rules.items.len, s.block.strict_on });
}

/// W9d③: `browser.networkBlock` 한 번(인자는 L2 가 정규형으로 풀었다). `grant_host` 는 그 pane 의 block grant 호스트(사용자 탭 — 규칙의 사이트),
/// `any_host` 면 지금 페이지의 호스트가 사이트다(에이전트 탭).
pub const BlockRequest = struct {
    pane: u64,
    any_host: bool,
    grant_host: []const u8 = "",
    action: block_mod.Action,
    patterns: []const []const u8 = &.{},
    types: u32 = 0,
    rules: []const u32 = &.{},
    on: ?bool = null,
};

pub const BlockAnswer = union(enum) { ok: []u8, fail: block_mod.Failure };

pub fn networkBlock(out: std.mem.Allocator, surface_id: u64, req: BlockRequest) std.mem.Allocator.Error!BlockAnswer {
    const s = surfaces.getPtr(surface_id) orelse return .{ .fail = .{ .reason = "needs_network_permission", .message = "this tab is not watched — run maru browser network on this tab first" } };
    const gpa = gpa_ref orelse return .{ .fail = .{ .reason = "needs_network_permission", .message = "the Chromium engine is not running" } };
    // 막기는 네트워크 지켜보기 위에 선다(계획 §2) — 모달 전에 봤지만 그 사이 철회됐을 수 있다.
    if (!s.net_on) return .{ .fail = .{ .reason = "needs_network_permission", .message = "blocking requests needs this tab's network permission first — run maru browser network on this tab" } };
    const page_site: []const u8 = if (netKnownUrl(s)) |u| maru.session.control_pane_grant.hostOfUrl(u) orelse "" else "";
    // 규칙의 사이트 — 에이전트 탭(어느 호스트든)은 지금 페이지의 호스트, 사용자 탭은 grant 호스트(그 사이트를 물어 받았다). 둘 다 http(s) 페이지에서만.
    const site: []const u8 = if (page_site.len == 0) "" else if (req.any_host) page_site else req.grant_host;
    var why: block_mod.Failure = undefined;
    const outcome = s.block.apply(gpa, .{ .owner = req.pane, .action = req.action, .patterns = req.patterns, .types = req.types, .rules = req.rules, .on = req.on, .site = site, .now_ms = monotonicNow() }, &why) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Rejected => return .{ .fail = why },
    };
    if (outcome.changed) sendNetBlock(gpa, surface_id, s);
    return .{ .ok = try s.block.resultJson(out, req.pane, outcome, page_site, net_full, sharedWithUnruledTab(surface_id, s)) };
}

/// 같은 출처를 보이는 다른 탭 중 막기 규칙이 없는 것이 있는가(탭 집합으로 정해진다 — 요청 내용과 무관, §12 P1-8). 주소가 옛 것인 탭은 그 출처일
/// 수 있다고 친다(`tabsShowing`).
fn sharedWithUnruledTab(id: u64, s: *const Surface) bool {
    const u = netKnownUrl(s) orelse return false;
    var ob: [ws.message.max_net_origin_bytes]u8 = undefined;
    const origin = ws.net_policy.originOf(u, &ob);
    var tabs: [64]u64 = undefined;
    for (tabsShowing(origin, id, &tabs)) |other| {
        const o = surfaces.getPtr(other) orelse continue;
        if (!o.block.active()) return true;
    }
    return false;
}

/// W9d③: 그 탭에 막기 규칙·엄격이 있는가(탭 제목 앞 ⊘·`browser.list` 의 `blocking` — 잠든 규칙만 있어도, sidecar 확인 전에도).
pub fn networkBlocking(surface_id: u64) ?struct { rules: usize, strict: bool } {
    const s = surfaces.getPtr(surface_id) orelse return null;
    if (!s.block.active()) return null;
    return .{ .rules = s.block.rules.items.len, .strict = s.block.strict_on };
}

/// W9d③: 그 pane 이 그 탭에 둔 규칙 수와 엄격 모드(Browser Grants 줄 「request blocking (N rules[, strict])」).
pub fn blockSummary(surface_id: u64, pane: u64) struct { rules: u32, strict: bool } {
    const s = surfaces.getPtr(surface_id) orelse return .{ .rules = 0, .strict = false };
    return .{ .rules = @intCast(s.block.ownerRules(pane)), .strict = s.block.strict_on and s.block.strict_owner == pane };
}

/// W9d③: 걸린 막기 알림(한 번 — 그 탭이 있는 창이 꺼내 보인다).
pub fn takeBlockNotice(surface_id: u64) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    // 2 차 검증 N-e: 걸린 뒤 규칙이 모두 사라졌으면(철회) 알릴 것이 없다 — ⊘ 도 관리할 규칙도 없는 탭에 띄우지 않는다. 3 차 검증 N-B3-c: 그 뒤 같은
    // 틱에 다른 pane 이 규칙을 넣어도 옛 알림은 거둔 채다(새 세대는 다음 몸짓이 한 번 알린다).
    return s.block.takeNotice();
}

// ── W9d④: 가짜 응답(`browser.networkMock`) ─────────────────────────────────────────────────────────────

/// W9d④: app 이 마지막으로 알린 `browser_network_mock` grant 들과 `browser` grant 들(가짜는 그 탭의 eval 위에 선다 — §13 P1-4).
var mock_grants: [maru.session.control_pane_grant.capacity]NetGrantCopy = undefined;
var mock_grant_count: usize = 0;
var browser_grants: [maru.session.control_pane_grant.capacity]NetGrantCopy = undefined;
var browser_grant_count: usize = 0;
/// W9d④: 앱 전체의 가짜 본문 셈(32 MiB)과 본문 번호.
var mock_budget: mock_mod.Budget = .{};
/// W9d④: 가짜 본문을 sidecar 로 보내는 창(256 KiB — 실측 M28).
var mock_pump: mock_pump_mod.Pump = .{};

/// W9d④: grant 가 바뀔 때마다 app 이 `browser_network_mock` grant 와 `browser` grant 전체 목록을 알린다(`networkSync` 뒤) — 주인이 grant 를 잃은
/// 규칙·엄격을 버리고 sidecar 에 다시 보낸다(계획 §3·§10).
pub fn networkMockSync(mocks: []const NetworkGrant, browser: []const NetworkGrant) void {
    mock_grant_count = 0;
    for (mocks) |g| {
        if (mock_grant_count == mock_grants.len) break;
        mock_grants[mock_grant_count] = .{ .tab = g.tab, .who = g.who, .host = if (g.any_host) .{} else .init(g.host), .birth = g.birth, .any_host = g.any_host, .pane = g.pane };
        mock_grant_count += 1;
    }
    browser_grant_count = 0;
    for (browser) |g| {
        if (browser_grant_count == browser_grants.len) break;
        browser_grants[browser_grant_count] = .{ .tab = g.tab, .who = g.who, .host = .{}, .birth = g.birth, .any_host = true, .pane = g.pane };
        browser_grant_count += 1;
    }
    const gpa = gpa_ref orelse return;
    var it = surfaces.iterator();
    while (it.next()) |e| reconcileMock(gpa, e.key_ptr.*, e.value_ptr);
}

fn reconcileMock(gpa: std.mem.Allocator, id: u64, s: *Surface) void {
    if (!s.mock.active()) return;
    var owners: [maru.session.control_pane_grant.capacity]mock_mod.OwnerGrant = undefined;
    var no: usize = 0;
    for (mock_grants[0..mock_grant_count]) |*g| if (g.tab == id) {
        owners[no] = .{ .pane = g.pane, .any_host = g.any_host, .host = g.host.slice() };
        no += 1;
    };
    var net_panes: [maru.session.control_pane_grant.capacity]u64 = undefined;
    var nn: usize = 0;
    for (net_grants[0..net_grant_count]) |g| if (g.tab == id) {
        net_panes[nn] = g.pane;
        nn += 1;
    };
    var br_panes: [maru.session.control_pane_grant.capacity]u64 = undefined;
    var nbr: usize = 0;
    for (browser_grants[0..browser_grant_count]) |g| if (g.tab == id) {
        br_panes[nbr] = g.pane;
        nbr += 1;
    };
    if (s.mock.sync(gpa, &mock_budget, owners[0..no], net_panes[0..nn], br_panes[0..nbr])) sendNetMock(gpa, id, s);
}

/// 지금의 규칙·엄격을 sidecar 에 알린다 — 규칙을 하나씩(`net_mock_rule`) 보내고 맺는다(`net_mock_commit`). 브라우저가 있고 지켜볼 때만(없으면
/// `browser_created` 가 부른다). 새 본문은 보내기 줄에 넣고(창 — `pumpMockBodies`), 지운 규칙의 본문은 줄에서 뺀다.
fn sendNetMock(gpa: std.mem.Allocator, id: u64, s: *Surface) void {
    if (!s.created or !s.net_on or s.mock.sent_gen == s.mock.gen) return;
    for (0..s.mock.rules.items.len) |i| send(gpa, .{ .net_mock_rule = s.mock.ruleWire(id, i) });
    send(gpa, .{ .net_mock_commit = s.mock.commitWire(id) });
    s.mock.sent_gen = s.mock.gen;
    // 줄에 남은 이 탭의 본문 중 지금 규칙에 없는 것은 뺀다(규칙을 지움·바꿈 — 보낸 만큼의 확인은 온다).
    var qi: usize = 0;
    while (qi < mock_pump.queue.items.len) {
        const q = mock_pump.queue.items[qi];
        const live = q.tab == id and for (s.mock.rules.items) |r| {
            if (r.body_id == q.body_id) break true;
        } else false;
        if (q.tab == id and !live) _ = mock_pump.queue.orderedRemove(qi) else qi += 1;
    }
    for (s.mock.rules.items) |*r| if (r.body.len != 0 and !r.body_queued) {
        mock_pump.enqueue(gpa, id, r.body_id, @intCast(r.body.len)) catch continue;
        r.body_queued = true;
    };
    if (std.c.getenv("MARU_WEB_OSR_TEST_INPUT") != null) std.debug.print("osr-test net-mock {d} gen={d} rules={d} strict={}\n", .{ id, s.mock.gen, s.mock.rules.items.len, s.mock.strict_on });
}

/// W9d④: 가짜 본문을 창 안에서 보낸다(pump 마다 — handshake 뒤에만: 시작 중의 줄은 handshake 뒤 한꺼번에 쓰여 명령 상자를 넘길 수 있다).
fn pumpMockBodies(gpa: std.mem.Allocator) void {
    if (state != .running) return;
    while (mock_pump.next(gpa) catch null) |c| {
        const s = surfaces.getPtr(c.tab) orelse {
            mock_pump.unsend(c);
            continue;
        };
        const bytes = for (s.mock.rules.items) |r| {
            if (r.body_id == c.body_id) break r.body;
        } else {
            mock_pump.unsend(c); // 그 사이 지웠다 — 보내지 않은 조각을 창에서 되돌린다(확인이 오지 않는다)
            continue;
        };
        send(gpa, .{ .net_mock_body = .{ .browser = c.tab, .body_id = c.body_id, .offset = c.offset, .total = c.total, .bytes = bytes[c.offset..][0..c.len] } });
    }
}

/// W9d④: `browser.networkMock` 한 번(인자는 L2 가 정규형으로 풀고 검사했다). `grant_host` 는 그 pane 의 mock grant 호스트(사용자 탭 — 규칙의
/// 사이트·실행 사이트), `any_host` 면 지금 페이지의 호스트가 사이트다(에이전트 탭 — 실행 사이트는 묻지 않는다).
pub const MockRequest = struct {
    pane: u64,
    any_host: bool,
    grant_host: []const u8 = "",
    action: mock_mod.Action,
    pattern: []const u8 = "",
    types: u32 = 0,
    methods: u8 = 0,
    response: mock_mod.Response = .{},
    rules: []const u32 = &.{},
    on: ?bool = null,
};

/// 시험 전용(W9d④): 그 탭의 `index` 번째 가짜 규칙이 sidecar 에 사람의 누름 예외(`human_nav_real`)를 싣는가 — 2026-11-17 A8 부터 늘 거짓.
pub fn testMockRuleHuman(surface_id: u64, index: usize) ?bool {
    if (!builtin.is_test) @compileError("test only");
    const s = surfaces.getPtr(surface_id) orelse return null;
    if (index >= s.mock.rules.items.len) return null;
    return s.mock.ruleWire(surface_id, index).flags.human_nav_real;
}

pub const MockAnswer = union(enum) { ok: []u8, fail: mock_mod.Failure };

pub fn networkMock(out: std.mem.Allocator, surface_id: u64, req: MockRequest) std.mem.Allocator.Error!MockAnswer {
    const s = surfaces.getPtr(surface_id) orelse return .{ .fail = .{ .reason = "needs_network_permission", .message = "this tab is not watched — run maru browser network on this tab first" } };
    const gpa = gpa_ref orelse return .{ .fail = .{ .reason = "needs_network_permission", .message = "the Chromium engine is not running" } };
    if (!s.net_on) return .{ .fail = .{ .reason = "needs_network_permission", .message = "mocking responses needs this tab's network permission first — run maru browser network on this tab" } };
    const page_site: []const u8 = if (netKnownUrl(s)) |u| maru.session.control_pane_grant.hostOfUrl(u) orelse "" else "";
    const site: []const u8 = if (page_site.len == 0) "" else if (req.any_host) page_site else req.grant_host;
    var why: mock_mod.Failure = undefined;
    const outcome = s.mock.apply(gpa, &mock_budget, .{
        .owner = req.pane,
        .action = req.action,
        .pattern = req.pattern,
        .types = req.types,
        .methods = req.methods,
        .response = req.response,
        .rules = req.rules,
        .on = req.on,
        .site = site,
        .exec_site = if (req.any_host) "" else req.grant_host,
        .now_ms = monotonicNow(),
    }, &why) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Rejected => return .{ .fail = why },
    };
    if (outcome.changed) sendNetMock(gpa, surface_id, s);
    return .{ .ok = try s.mock.resultJson(out, req.pane, outcome, page_site, net_full, mock_budget.app_bytes) };
}

/// W9d④: 그 탭에 가짜 규칙·엄격이 있는가(탭 제목 앞 ▣·`browser.list` 의 `mocking` — 잠든 규칙만 있어도, sidecar 확인 전에도).
pub fn networkMocking(surface_id: u64) ?struct { rules: usize, strict: bool } {
    const s = surfaces.getPtr(surface_id) orelse return null;
    if (!s.mock.active()) return null;
    return .{ .rules = s.mock.rules.items.len, .strict = s.mock.strict_on };
}

/// W9d④: 그 pane 이 그 탭에 둔 가짜 규칙 수와 엄격 모드(Browser Grants 줄 「response mocking (N rules[, strict])」).
pub fn mockSummary(surface_id: u64, pane: u64) struct { rules: u32, strict: bool } {
    const s = surfaces.getPtr(surface_id) orelse return .{ .rules = 0, .strict = false };
    return .{ .rules = @intCast(s.mock.ownerRules(pane)), .strict = s.mock.strict_on and s.mock.strict_owner == pane };
}

/// W9d④: 걸린 가짜 알림(한 번 — 그 탭이 있는 창이 꺼내 보인다).
pub fn takeMockNotice(surface_id: u64) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    defer s.mock_notice_pending = false;
    return s.mock_notice_pending;
}

// ── W9e①: 기기 흉내(`browser.emulate`) ─────────────────────────────────────────────────────────────────

/// W9e①: app 이 마지막으로 알린 `browser_emulation` grant 들(`emulationSync`).
var emu_grants: [maru.session.control_pane_grant.capacity]NetGrantCopy = undefined;
var emu_grant_count: usize = 0;

/// W9e①: grant 가 바뀔 때마다 app 이 `browser_emulation` grant 전체 목록을 알린다 — 주인의 grant 가 사라지거나 다른 호스트로 바뀐 흉내를 지우고
/// sidecar 에 다시 보낸다(계획 §3 — 철회·다른 호스트로 다시 허용하면 곧 풀린다).
pub fn emulationSync(grants: []const NetworkGrant) void {
    emu_grant_count = 0;
    for (grants) |g| {
        if (emu_grant_count == emu_grants.len) break;
        emu_grants[emu_grant_count] = .{ .tab = g.tab, .who = g.who, .host = if (g.any_host) .{} else .init(g.host), .birth = g.birth, .any_host = g.any_host, .pane = g.pane };
        emu_grant_count += 1;
    }
    const gpa = gpa_ref orelse return;
    var it = surfaces.iterator();
    while (it.next()) |e| reconcileEmulation(gpa, e.key_ptr.*, e.value_ptr);
}

fn reconcileEmulation(gpa: std.mem.Allocator, id: u64, s: *Surface) void {
    if (!s.emu.active()) return;
    var owners: [maru.session.control_pane_grant.capacity]emu_mod.OwnerGrant = undefined;
    var no: usize = 0;
    for (emu_grants[0..emu_grant_count]) |*g| if (g.tab == id) {
        owners[no] = .{ .pane = g.pane, .any_host = g.any_host, .host = g.host.slice() };
        no += 1;
    };
    if (s.emu.sync(owners[0..no])) sendEmulation(gpa, id, s);
}

/// 지금의 흉내를 sidecar 에 알린다(브라우저가 있을 때만 — 없으면 `browser_created` 가 부른다). 흉내가 없고 되돌릴 출처도 없으면 처음 브라우저에는
/// 보내지 않는다(빈 상태는 sidecar 의 처음 상태다).
fn sendEmulation(gpa: std.mem.Allocator, id: u64, s: *Surface) void {
    if (!s.created or !s.emu.needsSend()) return;
    s.emu_redraw = true;
    if (s.emu.sent_gen == 0 and !s.emu.active() and !s.emu.restore_next) {
        s.emu.sent(); // 새 브라우저는 흉내가 없다 — 보낼 것이 없다(지운 뒤 다시 뜬 sidecar 포함)
        return;
    }
    send(gpa, .{ .emulation = s.emu.toWire(id) });
    s.emu.sent();
    if (std.c.getenv("MARU_WEB_OSR_TEST_INPUT") != null) std.debug.print("osr-test emulation {d} gen={d} active={}\n", .{ id, s.emu.gen, s.emu.active() });
}

/// W9e①: `browser.emulate` 한 번(인자는 L2 가 이미 풀었다 — 앱이 같은 파서로 다시 풀었다). `grant_host` 는 그 pane 의 emulation grant 호스트(사용자
/// 탭 — 흉내의 사이트), `any_host` 면 어느 호스트든(에이전트 탭 — 사이트에 묶이지 않는다).
pub const EmulateRequest = struct {
    pane: u64,
    any_host: bool,
    grant_host: []const u8 = "",
    birth: bool = false,
    params: *const emu_mod.Params,
    /// W9e②: CPU·네트워크 조건의 주인(앱이 연결의 출처에서 — `control_self_origin.ownerOf`).
    owner: ?maru.session.control_self_origin.Owner = null,
};

pub const EmulateAnswer = union(enum) { ok: []u8, fail: emu_mod.Failure };

pub fn browserEmulate(out: std.mem.Allocator, surface_id: u64, req: EmulateRequest) std.mem.Allocator.Error!EmulateAnswer {
    const s = surfaces.getPtr(surface_id) orelse return .{ .fail = .{ .reason = "needs_grant", .message = "this tab is not a Chromium tab" } };
    const gpa = gpa_ref orelse return .{ .fail = .{ .reason = "needs_grant", .message = "the Chromium engine is not running" } };
    var why: emu_mod.Failure = undefined;
    // 사용자 탭의 흉내는 부를 때 보이는 페이지의 사이트에 묶인다(사용자 결정 2026-11-17 「건 사이트에만 다시 묶기」 — `emu_mod.bindSite`). 막기 규칙의 사이트와
    // 같은 셈 — 이동 중이라 주소가 낡았으면 모른다(빈 글 → `no_site`).
    const page_host: []const u8 = if (netKnownUrl(s)) |u| maru.session.control_pane_grant.hostOfUrl(u) orelse "" else "";
    const outcome = s.emu.apply(.{ .pane = req.pane, .params = req.params, .any_host = req.any_host, .grant_host = req.grant_host, .birth = req.birth, .page_host = page_host, .now_ms = monotonicNow(), .owner = req.owner }, &why) catch return .{ .fail = why };
    s.emu.tab_hidden = s.record.hidden; // W9e②: 숨은 탭의 CPU 경고(배경 우선순위)
    if (outcome.changed) sendEmulation(gpa, surface_id, s);
    // `reload:true` — 걸고 나서 새로고침(첫 문서의 머리·터치 이벤트까지 — 실측 E5·E6). 에이전트의 새로고침이다(사용자 이동이 아니다).
    const reloaded = req.params.reload and req.params.action != .get and s.created;
    if (reloaded) send(gpa, .{ .nav_action = .{ .browser = surface_id, .action = .reload } });
    return .{ .ok = try s.emu.resultJsonFor(out, req.pane, s.record.size.width, s.record.size.height, reloaded, outcome.touch_added) };
}

/// W9e①: 그 탭에 흉내가 설정됐는가(탭 제목 앞 ◫·`browser.list` 의 `emulation` — 사용자 탭이 사이트 밖이라 걸려 있지 않아도). 요약 글은
/// `buf` 에.
pub fn emulation(surface_id: u64, buf: []u8) ?struct { summary: []const u8, active: bool } {
    const s = surfaces.getPtr(surface_id) orelse return null;
    if (!s.emu.active()) return null;
    return .{ .summary = s.emu.summary(buf), .active = s.emu.onSite() };
}

/// W9e①: 그 pane 이 주인인 흉내의 요약(Browser Grants 줄 「device emulation (…)」 — 주인이 아니면 빈 글).
pub fn emulationSummary(surface_id: u64, pane: u64, buf: []u8) []const u8 {
    const s = surfaces.getPtr(surface_id) orelse return buf[0..0];
    if (!s.emu.active() or s.emu.owner != pane) return buf[0..0];
    return s.emu.summary(buf);
}

/// W9e①: W9b 입력 좌표에 곱할 줄임(실측 E3 — CDP 입력 좌표는 Chromium 의 scale 로 나뉜다). 흉내 화면이 걸려 있지 않으면 1.
pub fn emulationInputScale(surface_id: u64) f32 {
    const s = surfaces.getPtr(surface_id) orelse return 1;
    return s.emu.inputScale(s.record.size.width, s.record.size.height);
}

/// W9e①: 사용자가 보는 흉내 화면의 크기(DIP — pane 왼쪽 위). 그 밖을 어둡게 테두리(계획 §11 — 그 밖은 페이지가 아니다, 실측 E1).
pub fn emulationShown(surface_id: u64) ?struct { w: f32, h: f32 } {
    const s = surfaces.getPtr(surface_id) orelse return null;
    if (!s.emu.onSite()) return null;
    const v = s.emu.shownSize(s.record.size.width, s.record.size.height) orelse return null;
    return .{ .w = v.w, .h = v.h };
}

/// W9e①: 흉내가 바뀌어 다시 지어야 하는가(한 번 — 그 탭이 있는 창이 `metal_dirty` 를 세운다).
pub fn takeEmulationRedraw(surface_id: u64) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    defer s.emu_redraw = false;
    return s.emu_redraw;
}

/// W9e②: 사람이 몰아 풀린 조건의 알림(한 번).
pub fn takeConditionsNotice(surface_id: u64) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    defer s.cond_notice_pending = false;
    return s.cond_notice_pending;
}

/// W9e①: 걸린 흉내 알림(한 번 — 그 탭이 있는 창이 꺼내 보인다).
pub fn takeEmulationNotice(surface_id: u64) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    defer s.emu_notice_pending = false;
    return s.emu_notice_pending;
}

// ── W9e②: 성능 trace(`browser.trace`) ──────────────────────────────────────────────────────────────────────
// 브라우저 전체에 trace 하나(Chromium — 실측 t2)라 maru 도 한 번에 하나를 쥔다(`trace_run`). sidecar 가 보낸 gzip 조각·프레임 id 를 모으고, 끝나면
// **주 스레드 밖에서** 거른다(`web_osr_trace.filter` — 30 s trace 를 풀면 100–160 MB). 끝난 결과(요약 + 거른 gzip)는 pane 마다 한 칸, 10 분
// (`trace_kept`). 파일 바이트는 에이전트가 `read` 로 당겨 간다(256 KiB 씩 — 요청마다 인가를 다시 본다). 답을 기다리는 op 은 `trace_answers` 에
// 넣고 앱이 tick 마다 꺼내 끝낸다(`takeTraceAnswer`).

const trace_mod = maru.session.web_osr_trace;

/// 결과 칸의 수명(PLAN v2 §6.3 — 10 분, grant 철회·탭 닫힘이면 먼저 지운다).
const trace_keep_ms: i64 = 10 * 60 * 1000;
/// sidecar 가 답하지 않을 때의 maru 쪽 시한(시작 — sidecar 의 5 s 시한 + 여유, 멈춤 — 길이 + 읽기 30 s + 여유).
const trace_start_timeout_ms: i64 = 12_000;
const trace_stop_slack_ms: i64 = 45_000;

pub const TraceFailure = struct { reason: []const u8, message: []const u8, retry_after_ms: ?u32 = null };
pub const TraceAnswer = union(enum) { ok: []u8, fail: TraceFailure, pending };

const TracePhase = enum { starting, recording, receiving, filtering, done, discarded, failed };

const TraceWorker = struct {
    gz: []u8,
    frames: trace_mod.FrameSet,
    covered_ms: u32,
    /// sidecar 가 gzip 상한 앞에서 잘랐다(A4-1 — 거르기가 덮은 시간을 다시 잰다).
    truncated: bool = false,
    /// sidecar 가 보낸 프레임 집합이 비었다 — 그 탭의 렌더러가 기록 내내 답하지 않았다(V-A1, `trace_mod.Options.renderer_silent`).
    renderer_silent: bool = false,
    /// 기록하는 동안 그 탭의 렌더러 프로세스에 가족 밖의 프레임이 들 수 있었다(sidecar 의 `trace_state.shared_process` — 결정 12).
    shared_process: bool = false,
    result: ?trace_mod.Result = null,
    err: bool = false,
    done: std.atomic.Value(bool) = .init(false),
};

const TraceRun = struct {
    surface: u64,
    pane: u64,
    generation: u32,
    phase: TracePhase = .starting,
    duration_ms: u32,
    screenshots: bool,
    reload: bool,
    hidden: bool,
    /// 보이던 탭이 기록 중에 숨었다(A6-1 — maru 가 `set_hidden` 을 보낼 때 안다; sidecar 는 그때 focus 흉내를 켠다).
    hidden_during: bool = false,
    focus_emulated: bool = false,
    data_loss: bool = false,
    /// sidecar 가 gzip 상한(16 MiB) 앞에서 잘랐다(A4-1).
    truncated: bool = false,
    /// 결정 12: 기록하는 동안 그 탭의 렌더러 프로세스에 가족 밖의 프레임이 들 수 있었다(`done` 의 표시).
    shared_process: bool = false,
    covered_ms: u32 = 0,
    reason: []const u8 = "",
    start_waiter: ?u64 = null,
    stop_waiter: ?u64 = null,
    gz: std.ArrayList(u8) = .empty,
    frames: trace_mod.FrameSet,
    sent_ms: i64,
    started_ms: i64 = 0,
    conditions_json: []u8 = &.{},
    worker: ?*TraceWorker = null,
    thread: ?std.Thread = null,
};

const TraceKept = struct {
    pane: u64,
    surface: u64,
    finished_ms: i64,
    /// stop 의 결과 JSON(요약 — 파일 바이트는 따로).
    json: []u8,
    gz: []u8,
};

var trace_run: ?*TraceRun = null;
var trace_gen: u32 = 0;
var trace_kept: std.ArrayList(TraceKept) = .empty;
var trace_answers: std.ArrayList(struct { async_id: u64, ok: bool, json: []u8 }) = .empty;

fn traceAnswer(gpa: std.mem.Allocator, async_id: ?u64, ok: bool, json: []const u8) void {
    const id = async_id orelse return;
    const copy = gpa.dupe(u8, json) catch return;
    trace_answers.append(gpa, .{ .async_id = id, .ok = ok, .json = copy }) catch gpa.free(copy);
}

fn traceFailJson(buf: []u8, reason: []const u8, message: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "{{\"reason\":\"{s}\",\"message\":\"{s}\"}}", .{ reason, message }) catch "{\"reason\":\"failed\",\"message\":\"trace failed\"}";
}

/// trace 가 시작·끝나 탭 제목(◔)을 다시 지어야 하는 탭(한 번).
var trace_redraw: u64 = 0;

pub fn takeTraceRedraw(surface_id: u64) bool {
    if (trace_redraw != surface_id or surface_id == 0) return false;
    trace_redraw = 0;
    return true;
}

pub fn hasTraceAnswer() bool {
    return trace_answers.items.len > 0;
}

/// 앱이 tick 마다 — 끝난 trace op 하나(그 async_id 를 끝낸다). 글은 부른 쪽이 `gpa` 로 놓는다.
pub fn takeTraceAnswer() ?struct { async_id: u64, ok: bool, json: []u8 } {
    if (trace_answers.items.len == 0) return null;
    const a = trace_answers.orderedRemove(0);
    return .{ .async_id = a.async_id, .ok = a.ok, .json = a.json };
}

pub const TraceRequest = struct {
    pane: u64,
    params: *const trace_mod.Params,
    async_id: u64,
};

/// 그 탭이 trace 중인가(탭 제목의 ⏺·Browser Grants 줄).
pub fn tracing(surface_id: u64) bool {
    const r = trace_run orelse return false;
    return r.surface == surface_id and (r.phase == .starting or r.phase == .recording);
}

/// Browser Grants 줄 「performance trace (recording|ready)」 — 그 pane 의 것만(없으면 빈 글).
pub fn traceSummary(surface_id: u64, pane: u64) []const u8 {
    if (trace_run) |r| if (r.surface == surface_id and r.pane == pane) return switch (r.phase) {
        .starting, .recording => "recording",
        .receiving, .filtering => "finishing",
        .done => "ready",
        .discarded, .failed => "",
    };
    for (trace_kept.items) |k| if (k.surface == surface_id and k.pane == pane) return "ready";
    return "";
}

fn traceElapsed(r: *const TraceRun, now: i64) i64 {
    return if (r.started_ms == 0) 0 else now - r.started_ms;
}

pub fn browserTrace(out: std.mem.Allocator, surface_id: u64, req: TraceRequest) std.mem.Allocator.Error!TraceAnswer {
    const gpa = gpa_ref orelse return .{ .fail = .{ .reason = "engine_not_running", .message = "the Chromium engine is not running" } };
    const s = surfaces.getPtr(surface_id) orelse return .{ .fail = .{ .reason = "not_chromium", .message = "this tab is not a Chromium tab" } };
    const now = monotonicNow();
    expireTraceKept(gpa, now);
    const p = req.params;
    switch (p.action) {
        .start => {
            // 버린 뒤에도 거르기 스레드가 아직 돌면 바쁨이다 — 새 start 가 그 스레드를 join 하며 주 스레드를 세우지 않게(구현 적대 리뷰 M2).
            if (trace_run) |r| if (r.phase == .starting or r.phase == .recording or r.phase == .receiving or r.phase == .filtering or r.thread != null) {
                const left: i64 = @max(1000, @as(i64, r.duration_ms) - traceElapsed(r, now) + 5000);
                return .{ .fail = .{ .reason = "trace_busy", .message = "another performance trace is running in this browser (Chromium records one at a time) — try again after it finishes", .retry_after_ms = @intCast(@min(left, 120_000)) } };
            };
            if (!s.created) return .{ .fail = .{ .reason = "not_ready", .message = "the tab is still starting — try again in a moment" } };
            dropTraceRun(gpa);
            // 그 탭의 옛 결과는 새 start 가 버린다 — 누가 남겼든(2026-11-17 A2: trace 결과는 탭에 하나, start 는 그 탭의 trace 를 바꾸는 호출이라 부른
            // pane 이 주인이 된다; 옛 PLAN v2 §6.3 은 남의 pane 결과를 두었다).
            dropKeptFor(gpa, 0, surface_id);
            trace_gen +%= 1;
            if (trace_gen == 0) trace_gen = 1;
            const r = gpa.create(TraceRun) catch return error.OutOfMemory;
            r.* = .{ .surface = surface_id, .pane = req.pane, .generation = trace_gen, .duration_ms = p.duration_ms, .screenshots = p.screenshots, .reload = p.reload, .hidden = s.record.hidden, .frames = .init(gpa), .sent_ms = now, .start_waiter = req.async_id };
            r.conditions_json = conditionsJson(gpa, s) catch &.{};
            trace_run = r;
            send(gpa, .{ .trace = .{ .browser = surface_id, .generation = r.generation, .action = .start, .duration_ms = p.duration_ms, .screenshots = p.screenshots, .reload = p.reload } });
            if (testReporting()) std.debug.print("osr-test trace start {d} gen={d} hidden={}\n", .{ surface_id, r.generation, s.record.hidden });
            return .pending;
        },
        // stop·status·abort·read 는 그 탭의 trace 를 본다 — 누가 시작했든(사용자 결정 2026-11-17 A2 「에이전트는 사용자와 같은 힘」). 시작하지 않은
        // pane 의 stop 은 그 trace 를 바꾸는 호출이라 그 pane 이 주인이 된다(결과·철회의 대조), status·read 는 옮기지 않는다.
        .stop => {
            if (trace_run) |r| if (r.surface == surface_id) switch (r.phase) {
                .starting, .recording => {
                    if (r.stop_waiter != null) return .{ .fail = .{ .reason = "trace_busy", .message = "a stop is already waiting for this trace", .retry_after_ms = 2000 } };
                    r.pane = req.pane;
                    r.stop_waiter = req.async_id;
                    send(gpa, .{ .trace = .{ .browser = surface_id, .generation = r.generation, .action = .stop } });
                    return .pending;
                },
                .receiving, .filtering => {
                    if (r.stop_waiter != null) return .{ .fail = .{ .reason = "trace_busy", .message = "a stop is already waiting for this trace", .retry_after_ms = 2000 } };
                    r.pane = req.pane;
                    r.stop_waiter = req.async_id;
                    return .pending;
                },
                .done, .discarded, .failed => {},
            };
            for (trace_kept.items) |k| if (k.surface == surface_id) return .{ .ok = try out.dupe(u8, k.json) };
            return .{ .fail = .{ .reason = "not_tracing", .message = "no performance trace on this tab — start one with maru browser trace start" } };
        },
        .status => return .{ .ok = try traceStatusJson(out, surface_id, now) },
        .abort => {
            if (trace_run) |r| if (r.surface == surface_id and r.phase != .done and r.phase != .discarded and r.phase != .failed) {
                send(gpa, .{ .trace = .{ .browser = surface_id, .generation = r.generation, .action = .abort } });
                finishTrace(gpa, r, .discarded, "aborted");
            };
            dropKeptFor(gpa, 0, surface_id);
            return .{ .ok = try out.dupe(u8, "{\"state\":\"aborted\"}") };
        },
        .read => {
            for (trace_kept.items) |k| if (k.surface == surface_id) {
                if (k.gz.len == 0) return .{ .fail = .{ .reason = "no_file", .message = "this trace was not kept as a file (it was discarded or failed)" } };
                if (p.offset > k.gz.len) return .{ .fail = .{ .reason = "offset_invalid", .message = "offset is past the end of the trace file" } };
                const end = @min(k.gz.len, @as(usize, p.offset) + trace_mod.read_chunk_bytes);
                const chunk = k.gz[p.offset..end];
                const enc = std.base64.standard.Encoder;
                const b64 = try out.alloc(u8, enc.calcSize(chunk.len));
                defer out.free(b64);
                _ = enc.encode(b64, chunk);
                return .{ .ok = try std.fmt.allocPrint(out, "{{\"offset\":{d},\"total\":{d},\"eof\":{},\"data\":\"{s}\"}}", .{ p.offset, k.gz.len, end == k.gz.len, b64 }) };
            };
            return .{ .fail = .{ .reason = "not_tracing", .message = "no finished trace on this tab to read — stop one first" } };
        },
    }
}

fn conditionsJson(gpa: std.mem.Allocator, s: *const Surface) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var js: std.json.Stringify = .{ .writer = &aw.writer };
    try js.beginObject();
    if (s.emu.settings.cpu) |r| {
        try js.objectField("cpu");
        try js.print("{d}", .{r});
    }
    if (s.emu.settings.network) |n| {
        try js.objectField("network");
        if (n.offline) try js.write("offline") else if (n.preset) |pr| try js.write(emu_mod.netPresetName(pr)) else try js.print("{{\"latency_ms\":{d},\"download_kbps\":{d},\"upload_kbps\":{d}}}", .{ n.latency_ms, n.download_kbps, n.upload_kbps });
    }
    try js.endObject();
    return aw.toOwnedSlice();
}

/// 진행 중이면 그 단계·경과, 끝났으면 **stop 이 답할 결과 칸 그대로**(요약·파일 크기·sha256, 버림·실패면 이유 — 칸은 지우지 않는다), 칸이 없으면
/// (10 분 지남·철회·탭 닫힘) stop 처럼 남은 것이 없다(`idle`). W9e② 실앱 스모크: 전에는 끝난 `trace_run`(다음 start 까지 남는다)의 단계 이름만
/// `{state:"done",elapsed_ms,…}` 로 내 CLI 가 요약 없는 done 을 `malformed trace result`(종료 1)로 냈다.
fn traceStatusJson(out: std.mem.Allocator, surface_id: u64, now: i64) ![]u8 {
    if (trace_run) |r| if (r.surface == surface_id) switch (r.phase) {
        .starting, .recording, .receiving, .filtering => return std.fmt.allocPrint(out, "{{\"state\":\"{s}\",\"elapsed_ms\":{d},\"auto_stop_ms\":{d},\"hidden\":{},\"focus_emulated\":{}}}", .{ @tagName(r.phase), traceElapsed(r, now), r.duration_ms, r.hidden, r.focus_emulated }),
        .done, .discarded, .failed => {},
    };
    for (trace_kept.items) |k| if (k.surface == surface_id) return out.dupe(u8, k.json);
    return out.dupe(u8, "{\"state\":\"idle\"}");
}

fn dropKeptFor(gpa: std.mem.Allocator, pane: u64, surface: u64) void {
    var i: usize = 0;
    while (i < trace_kept.items.len) {
        const k = trace_kept.items[i];
        if ((pane == 0 or k.pane == pane) and (surface == 0 or k.surface == surface)) {
            gpa.free(k.json);
            gpa.free(k.gz);
            _ = trace_kept.orderedRemove(i);
        } else i += 1;
    }
}

/// 결과 칸의 상한 — 거른 파일(gzip ≤ 16 MiB)이 있는 칸만 센다(버림·실패의 이유만 든 칸은 작고 (pane, 탭)마다 하나다). pane 마다
/// `trace_keep_per_pane` 개: 한 pane 이 제 에이전트 탭 여럿을 10 분 안에 거듭 trace 해도 **다른 pane 이 아직 읽지 않은 결과를 밀어내지 않는다**
/// (W9e② 적대 검증 14 회차 V-14 — 전에는 앱 전체 8 칸을 가장 오래된 것부터 밀어냈다). 앱 전체 `trace_keep_max` 개(메모리 상한 — 128 MiB)를
/// 넘으면 칸을 가장 많이 쥔 pane 의 가장 오래된 것부터(모든 pane 이 하나씩이면 가장 오래된 것).
const trace_keep_max: usize = 8;
const trace_keep_per_pane: usize = 4;

/// 거른 결과를 칸에 넣기 전에 — 그 pane 의 상한, 그다음 앱 전체 상한.
fn capTraceKept(gpa: std.mem.Allocator, pane: u64) void {
    while (keptFiles(pane) >= trace_keep_per_pane) removeKept(gpa, oldestFile(pane) orelse return);
    while (keptFiles(null) >= trace_keep_max) {
        // 칸을 가장 많이 쥔 pane(같으면 가장 오래된 칸을 쥔 쪽).
        var victim: ?usize = null;
        var most: usize = 0;
        for (trace_kept.items) |k| if (k.gz.len > 0) {
            const n = keptFiles(k.pane);
            if (n > most or (n == most and victim != null and k.finished_ms < trace_kept.items[victim.?].finished_ms)) {
                most = n;
                victim = oldestFile(k.pane);
            }
        };
        removeKept(gpa, victim orelse return);
    }
}

/// 파일이 있는 칸의 수(`pane` 이 null 이면 모두).
fn keptFiles(pane: ?u64) usize {
    var n: usize = 0;
    for (trace_kept.items) |k| if (k.gz.len > 0 and (pane == null or k.pane == pane.?)) {
        n += 1;
    };
    return n;
}

fn oldestFile(pane: u64) ?usize {
    var at: ?usize = null;
    for (trace_kept.items, 0..) |k, i| if (k.gz.len > 0 and k.pane == pane) {
        if (at == null or k.finished_ms < trace_kept.items[at.?].finished_ms) at = i;
    };
    return at;
}

fn removeKept(gpa: std.mem.Allocator, i: usize) void {
    const k = trace_kept.orderedRemove(i);
    gpa.free(k.json);
    gpa.free(k.gz);
}

fn expireTraceKept(gpa: std.mem.Allocator, now: i64) void {
    var i: usize = 0;
    while (i < trace_kept.items.len) {
        const k = trace_kept.items[i];
        if (now - k.finished_ms >= trace_keep_ms) {
            gpa.free(k.json);
            gpa.free(k.gz);
            _ = trace_kept.orderedRemove(i);
        } else i += 1;
    }
}

/// 진행 중인 trace 를 버린다(새 start·탭 닫힘·sidecar 가 사라짐) — 기다리던 op 에는 실패로 답한다.
fn dropTraceRun(gpa: std.mem.Allocator) void {
    const r = trace_run orelse return;
    if (r.thread) |t| t.join(); // 거르기는 끝까지 기다린다(그 자료를 놓기 전에)
    if (r.worker) |w| {
        if (w.result) |*res| res.deinit();
        gpa.free(w.gz);
        w.frames.deinit();
        gpa.destroy(w);
    }
    r.gz.deinit(gpa);
    r.frames.deinit();
    if (r.conditions_json.len > 0) gpa.free(r.conditions_json);
    gpa.destroy(r);
    trace_run = null;
}

/// 끝냄 — 버림·실패는 곧 답하고(이유를 늘 싣는다 — 사용자 결정 6) 자리를 둔다(상태를 보이려고). 끝은 거른 뒤 `traceWorkerDone` 이.
fn finishTrace(gpa: std.mem.Allocator, r: *TraceRun, phase: TracePhase, reason: []const u8) void {
    r.phase = phase;
    trace_redraw = r.surface;
    r.reason = reason;
    var jb: [512]u8 = undefined;
    const json = std.fmt.bufPrint(&jb, "{{\"state\":\"{s}\",\"reason\":\"{s}\",\"message\":\"{s}\",\"covered_ms\":{d},\"hidden\":{},\"focus_emulated\":{}}}", .{ @tagName(phase), reason, traceReasonMessage(reason), r.covered_ms, r.hidden, r.focus_emulated }) catch return;
    // start 를 기다리던 op 은 실패로(기록이 시작되지 않았다), stop 을 기다리던 op 은 결과로(버림·실패도 결과다).
    if (r.start_waiter) |id| {
        var fb: [600]u8 = undefined;
        // sidecar 가 아직 앞 trace 를 거두는 중이다(버린 뒤 Chromium 의 완료까지 자리를 쥔다) — maru 의 바쁨과 같은 이름·다시 볼 때로(구현 적대
        // 리뷰 2 회차 L-a: 전에는 `busy` 가 -32602 로 나갔다).
        const busy = std.mem.eql(u8, reason, "busy");
        const fail_json = if (busy)
            (std.fmt.bufPrint(&fb, "{{\"reason\":\"trace_busy\",\"message\":\"{s}\",\"retry_after_ms\":2000}}", .{traceReasonMessage(reason)}) catch traceFailJson(&fb, reason, traceReasonMessage(reason)))
        else
            traceFailJson(&fb, reason, traceReasonMessage(reason));
        traceAnswer(gpa, id, false, fail_json);
        r.start_waiter = null;
    }
    if (r.stop_waiter) |id| {
        traceAnswer(gpa, id, true, json);
        r.stop_waiter = null;
    }
    // 끝난 상태를 결과 칸에도(다음 stop·status 가 이유를 본다 — 파일 없음).
    if (phase == .discarded or phase == .failed) {
        dropKeptFor(gpa, 0, r.surface); // 결과는 탭에 하나(2026-11-17 A2). 이유만 든 칸은 상한에 세지 않는다(V-14)
        const copy = gpa.dupe(u8, json) catch return;
        trace_kept.append(gpa, .{ .pane = r.pane, .surface = r.surface, .finished_ms = monotonicNow(), .json = copy, .gz = &.{} }) catch gpa.free(copy);
    }
}

fn traceReasonMessage(reason: []const u8) []const u8 {
    const table = [_][2][]const u8{
        .{ "mixed_content", "another tab's frame shares this tab's renderer process and showed up in the trace — the whole trace was discarded (it is not shown to you); close the other tab or trace a different site" },
        .{ "human_input", "someone used this tab or a popup of its family (click, key, typing, scrolling, editing, drop, navigation, or answering a dialog, file chooser or permission prompt) while it was being traced — the trace was discarded" },
        .{ "frames_overflow", "the page created more than 65536 frames during the trace — discarded" },
        .{ "aborted", "the trace was aborted" },
        .{ "busy", "another trace is running in this browser" },
        .{ "tab_closed", "the tab closed during the trace" },
        .{ "cdp_error", "Chromium refused the trace" },
        .{ "read_timeout", "the trace data did not arrive in time" },
        .{ "too_large", "the trace was larger than 16 MiB compressed" },
        .{ "start_timeout", "Chromium did not start the trace in time (the page may be busy)" },
        .{ "not_found", "the tab is gone" },
        .{ "sidecar_restarted", "the Chromium engine restarted during the trace" },
        .{ "malformed_trace", "the trace data could not be read" },
        .{ "renderer_unresponsive", "the page did not answer while the trace ran and the trace did not name this tab's frames, so maru could not tell them from other tabs' frames — nothing was kept; trace again once the page responds" },
        .{ "left_agent_control", "this tab is no longer under your control" },
    };
    for (table) |row| if (std.mem.eql(u8, row[0], reason)) return row[1];
    return "the trace ended";
}

fn wireReason(r: ws.message.TraceReason) []const u8 {
    return switch (r) {
        .human_input, .frames_overflow, .aborted, .busy, .tab_closed, .cdp_error, .read_timeout, .too_large, .start_timeout, .not_found => @tagName(r),
        else => "cdp_error",
    };
}

/// sidecar 의 `trace_state`.
fn onTraceState(gpa: std.mem.Allocator, v: ws.message.TraceState) void {
    const r = trace_run orelse return;
    if (r.generation != v.generation or r.surface != v.browser) return; // 옛 trace 의 늦은 답
    if (r.phase == .done or r.phase == .discarded or r.phase == .failed or r.phase == .filtering) return;
    r.focus_emulated = r.focus_emulated or v.focus_emulated;
    switch (v.state) {
        .starting => {},
        .recording => {
            r.phase = .recording;
            r.started_ms = monotonicNow();
            trace_redraw = r.surface;
            if (r.start_waiter) |id| {
                // `own_worker_threads`: 렌더러 스레드 허용 목록(v20c N1)이 그 탭 **자신의** 전용 워커·백그라운드 컴파일·래스터 트랙도 뺀다 —
                // 주인을 가를 수 없어서다. 요약 값은 그대로지만 gzip 을 DevTools 로 열면 그 트랙이 비므로 「워커가 놀았다」 로 읽지 않게 알린다.
                const json = std.fmt.allocPrint(gpa, "{{\"state\":\"recording\",\"auto_stop_ms\":{d},\"hidden\":{},\"focus_emulated\":{},\"conditions\":{s},\"warnings\":{s},\"not_covered\":[\"service_workers\",\"cross_site_iframes\",\"other_renderer_processes\",\"own_worker_threads\"]}}", .{ r.duration_ms, r.hidden, r.focus_emulated, if (r.conditions_json.len > 0) r.conditions_json else "{}", if (r.hidden_during) "[\"hidden_tab_cpu_background\",\"hidden_during_trace\"]" else if (r.focus_emulated or r.hidden) "[\"hidden_tab_cpu_background\"]" else "[]" }) catch return;
                defer gpa.free(json);
                traceAnswer(gpa, id, true, json);
                r.start_waiter = null;
            }
        },
        .receiving => {
            r.phase = .receiving;
            r.covered_ms = v.covered_ms;
            trace_redraw = r.surface;
        },
        .done => {
            r.covered_ms = v.covered_ms;
            r.data_loss = v.data_loss;
            r.truncated = v.truncated;
            r.shared_process = v.shared_process;
            if (r.gz.items.len != v.gz_bytes or r.frames.count() < @min(v.frames, 1)) return finishTrace(gpa, r, .failed, "read_timeout");
            startTraceWorker(gpa, r) catch return finishTrace(gpa, r, .failed, "malformed_trace");
        },
        .discarded => finishTrace(gpa, r, .discarded, wireReason(v.reason)),
        .failed => finishTrace(gpa, r, .failed, wireReason(v.reason)),
    }
}

fn onTraceData(gpa: std.mem.Allocator, v: ws.message.TraceData) void {
    const r = trace_run orelse return;
    if (r.generation != v.generation or r.surface != v.browser or r.phase != .receiving) return;
    if (v.offset != r.gz.items.len) return finishTrace(gpa, r, .failed, "read_timeout"); // 조각이 빠졌다
    r.gz.appendSlice(gpa, v.bytes) catch return finishTrace(gpa, r, .failed, "too_large");
}

/// sidecar 의 `trace_frames` — 가족 프레임 집합에 더한다. sidecar 바이트는 공격 입력이라(`trace_fields` 머리 주석) 합도 maru 가 막는다: 정직한
/// sidecar 는 집합이 `max_trace_frames_total` 을 넘으면 `frames_overflow` 로 버리므로, 그보다 많은 서로 다른 id 는 같은 까닭으로 버린다(W9e② 20 회
/// 검증 v1 R2 — 전에는 한 trace 동안 끝없이 더해 앱 메모리가 늘었다). 거르기에 넘긴 뒤·끝난 뒤의 늦은 것은 버린다(더할 집합이 아니다).
fn onTraceFrames(gpa: std.mem.Allocator, v: ws.message.TraceFrames) void {
    const r = trace_run orelse return;
    if (r.generation != v.generation or r.surface != v.browser) return;
    if (r.phase == .filtering or r.phase == .done or r.phase == .discarded or r.phase == .failed) return;
    for (v.ids[0..v.count]) |id| {
        if (r.frames.count() >= ws.message.max_trace_frames_total and !r.frames.contains(id)) return finishTrace(gpa, r, .discarded, "frames_overflow");
        r.frames.add(id) catch {};
    }
}

fn startTraceWorker(gpa: std.mem.Allocator, r: *TraceRun) !void {
    const w = try gpa.create(TraceWorker);
    errdefer gpa.destroy(w);
    w.* = .{ .gz = try r.gz.toOwnedSlice(gpa), .frames = r.frames, .covered_ms = r.covered_ms, .truncated = r.truncated, .renderer_silent = r.frames.count() == 0, .shared_process = r.shared_process };
    r.frames = .init(gpa); // 넘겼다
    r.worker = w;
    r.phase = .filtering;
    r.thread = std.Thread.spawn(.{}, traceWorkerMain, .{ gpa, w }) catch {
        traceWorkerMain(gpa, w); // 스레드를 못 띄우면 여기서(드물다 — 주 스레드가 잠깐 선다)
        return;
    };
}

fn traceWorkerMain(gpa: std.mem.Allocator, w: *TraceWorker) void {
    w.result = trace_mod.filter(gpa, w.gz, &w.frames, .{ .covered_ms = w.covered_ms, .truncated = w.truncated, .renderer_silent = w.renderer_silent, .shared_process = w.shared_process }) catch null;
    w.err = w.result == null;
    w.done.store(true, .release);
}

/// tick 마다 — 거르기가 끝났으면 결과를 만든다, 시한.
fn pumpTrace(gpa: std.mem.Allocator, now: i64) void {
    expireTraceKept(gpa, now);
    const r = trace_run orelse return;
    // 끝난 거르기는 단계와 상관없이 거둔다 — 거르는 동안 abort·grant 철회·탭 닫힘으로 버렸으면 결과는 버린다(구현 적대 리뷰 M2).
    if (r.worker) |w| if (w.done.load(.acquire)) {
        if (r.thread) |t| t.join();
        r.thread = null;
        if (r.phase == .filtering) return traceWorkerDone(gpa, r, w);
        freeTraceWorker(gpa, r, w);
        return;
    };
    switch (r.phase) {
        .starting => if (now - r.sent_ms > trace_start_timeout_ms) {
            // sidecar 에도 그만두라고 한다(제 시한이 결국 풀지만 그동안 헛일을 한다 — 구현 적대 리뷰 LOW).
            send(gpa, .{ .trace = .{ .browser = r.surface, .generation = r.generation, .action = .abort } });
            finishTrace(gpa, r, .failed, "start_timeout");
        },
        // 기록 시작을 못 받고 받는 중이 먼저 와도(망가진 sidecar) 시한이 걸리게 — 보낸 때를 바탕으로(구현 적대 리뷰 2 회차 L-b).
        .recording, .receiving => if (now - (if (r.started_ms != 0) r.started_ms else r.sent_ms) > @as(i64, r.duration_ms) + trace_stop_slack_ms) {
            send(gpa, .{ .trace = .{ .browser = r.surface, .generation = r.generation, .action = .abort } });
            finishTrace(gpa, r, .failed, "read_timeout");
        },
        else => {},
    }
}

fn freeTraceWorker(gpa: std.mem.Allocator, r: *TraceRun, w: *TraceWorker) void {
    if (w.result) |*res| res.deinit();
    gpa.free(w.gz);
    w.frames.deinit();
    gpa.destroy(w);
    r.worker = null;
}

fn traceWorkerDone(gpa: std.mem.Allocator, r: *TraceRun, w: *TraceWorker) void {
    defer freeTraceWorker(gpa, r, w);
    const res = if (w.result) |*x| x else return finishTrace(gpa, r, .failed, "malformed_trace");
    switch (res.outcome) {
        .mixed_content => {
            if (testReporting()) std.debug.print("osr-test trace discarded mixed_content foreign={s}\n", .{res.foreign});
            return finishTrace(gpa, r, .discarded, "mixed_content");
        },
        .malformed => return finishTrace(gpa, r, .failed, "malformed_trace"),
        // V-A1: 그 탭의 프레임을 알 수 없었다(sidecar 의 물음에 답하지 않았고 trace 에도 그 탭의 프레임이 없다) — 남의 것이 섞였다는 틀린 이유 대신
        // 실패의 까닭을 그대로(막혔어도 프레임을 알면 결정 12 대로 가를 수 없는 것만 빼고 남긴다).
        .renderer_unresponsive => return finishTrace(gpa, r, .failed, "renderer_unresponsive"),
        .kept => {},
    }
    var sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(res.gz, &sha, .{});
    const hex = std.fmt.bytesToHex(sha, .lower);
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var js: std.json.Stringify = .{ .writer = &aw.writer };
    (blk: {
        js.beginObject() catch |e| break :blk e;
        js.objectField("state") catch |e| break :blk e;
        js.write("done") catch |e| break :blk e;
        js.objectField("stopped_by") catch |e| break :blk e;
        js.write(if (r.covered_ms +| 50 < r.duration_ms) "request_or_buffer" else "duration") catch |e| break :blk e;
        js.objectField("hidden") catch |e| break :blk e;
        js.write(r.hidden) catch |e| break :blk e;
        js.objectField("focus_emulated") catch |e| break :blk e;
        js.write(r.focus_emulated) catch |e| break :blk e;
        js.objectField("data_loss") catch |e| break :blk e;
        js.write(r.data_loss) catch |e| break :blk e;
        // A4-1: gzip 상한 앞에서 잘렸다 — 뒷부분이 없다(덮은 시간은 요약의 `covered_ms`).
        js.objectField("truncated") catch |e| break :blk e;
        js.write(r.truncated) catch |e| break :blk e;
        js.objectField("conditions") catch |e| break :blk e;
        js.print("{s}", .{if (r.conditions_json.len > 0) r.conditions_json else "{}"}) catch |e| break :blk e;
        js.objectField("summary") catch |e| break :blk e;
        trace_mod.writeSummary(&js, &res.summary) catch |e| break :blk e;
        js.objectField("file") catch |e| break :blk e;
        js.print("{{\"gz_bytes\":{d},\"sha256\":\"{s}\"}}", .{ res.gz.len, &hex }) catch |e| break :blk e;
        js.objectField("not_covered") catch |e| break :blk e;
        // start 의 넷(`own_worker_threads` 는 그 탭 자신의 워커·백그라운드 컴파일·래스터 트랙 — v20c N1 의 허용 목록이 뺀다)에 브라우저·GPU 를 더한 다섯.
        js.write(&[_][]const u8{ "service_workers", "cross_site_iframes", "other_renderer_processes", "own_worker_threads", "browser_and_gpu_threads" }) catch |e| break :blk e;
        js.objectField("warnings") catch |e| break :blk e;
        var warns: [6][]const u8 = undefined;
        var n: usize = 0;
        if (r.focus_emulated or r.hidden) {
            warns[n] = "hidden_tab_cpu_background";
            n += 1;
        }
        if (r.hidden_during) {
            warns[n] = "hidden_during_trace"; // A6-1: 보이는 탭으로 시작해 기록 중에 숨었다 — 앞부분과 뒷부분의 수치가 다르다
            n += 1;
        }
        if (r.data_loss) {
            warns[n] = "buffer_full_data_lost";
            n += 1;
        }
        if (r.truncated) {
            warns[n] = "trace_truncated"; // A4-1
            n += 1;
        }
        if (res.summary.compositor_dropped > 0) {
            // 결정 12: 주 스레드가 기록 내내 막혀 그 프로세스의 컴포지터·프로파일러 이벤트가 누구 것인지 가를 수 없었다 — 그것만 뺐다.
            warns[n] = "compositor_events_dropped";
            n += 1;
        }
        js.write(warns[0..n]) catch |e| break :blk e;
        js.endObject() catch |e| break :blk e;
    }) catch return finishTrace(gpa, r, .failed, "malformed_trace");
    const json = aw.toOwnedSlice() catch return finishTrace(gpa, r, .failed, "malformed_trace");
    const gz = gpa.dupe(u8, res.gz) catch {
        gpa.free(json);
        return finishTrace(gpa, r, .failed, "too_large");
    };
    r.phase = .done;
    dropKeptFor(gpa, 0, r.surface); // 결과는 탭에 하나(2026-11-17 A2)
    capTraceKept(gpa, r.pane);
    trace_kept.append(gpa, .{ .pane = r.pane, .surface = r.surface, .finished_ms = monotonicNow(), .json = json, .gz = gz }) catch {
        gpa.free(json);
        gpa.free(gz);
        return;
    };
    if (r.stop_waiter) |id| {
        traceAnswer(gpa, id, true, json);
        r.stop_waiter = null;
    }
    if (testReporting()) std.debug.print("osr-test trace done {d} kept={d} gz={d}\n", .{ r.surface, res.summary.events_kept, res.gz.len });
}

/// 탭이 닫혔다·sidecar 가 사라졌다 — 진행 중 trace 는 실패로, 결과 칸은(탭 닫힘이면) 지운다.
fn traceTabGone(gpa: std.mem.Allocator, surface_id: u64, reason: []const u8) void {
    if (trace_run) |r| if (surface_id == 0 or r.surface == surface_id) {
        // 탭이 닫혔으면 거르는 중이어도 실패로 — 끝난 거르기의 결과는 `pumpTrace` 가 버린다(닫힌 탭의 결과가 10 분 남지 않게 — 구현 적대 리뷰
        // M2). sidecar 가 다시 뜬 것(`surface_id == 0`)은 이미 다 받은 거르기를 두고 끝내게 한다(2 회차 L-e).
        if (r.phase == .starting or r.phase == .recording or r.phase == .receiving or (r.phase == .filtering and surface_id != 0)) finishTrace(gpa, r, .failed, reason);
    };
    if (surface_id != 0) dropKeptFor(gpa, 0, surface_id);
}

/// grant 가 바뀌었다 — 그 pane 이 그 탭의 trace 권한(네트워크 grant + browser grant — 사용자 탭도, 2026-11-17)을 잃으면 trace 를 버리고 결과를
/// 지운다(PLAN v2 §6.3).
pub const TraceTab = struct { pane: u64, tab: u64 };

pub fn traceSync(allowed: []const TraceTab) void {
    const gpa = gpa_ref orelse return;
    if (trace_run) |r| {
        var still = false;
        for (allowed) |b| if (b.pane == r.pane and b.tab == r.surface) {
            still = true;
        };
        if (!still and r.phase != .done and r.phase != .discarded and r.phase != .failed) {
            send(gpa, .{ .trace = .{ .browser = r.surface, .generation = r.generation, .action = .abort } });
            finishTrace(gpa, r, .discarded, "left_agent_control");
        }
    }
    var i: usize = 0;
    while (i < trace_kept.items.len) {
        const k = trace_kept.items[i];
        var still = false;
        for (allowed) |b| if (b.pane == k.pane and b.tab == k.surface) {
            still = true;
        };
        if (!still) {
            gpa.free(k.json);
            gpa.free(k.gz);
            _ = trace_kept.orderedRemove(i);
        } else i += 1;
    }
}

// ── W9e②: 조건의 주인 ───────────────────────────────────────────────────────────────────────────────────

var owners_checked_ms: i64 = 0;
const owners_interval_ms: i64 = 500;

/// 주인 프로세스가 끝난 CPU·네트워크 조건을 푼다(0.5 s 마다 — 사용자 결정 7, PHASE0_v3 c: pid 와 시작 시각).
fn reapConditionOwners(gpa: std.mem.Allocator, now: i64, force: bool) void {
    if (!force and now - owners_checked_ms < owners_interval_ms) return;
    owners_checked_ms = now;
    const provider = @import("control_self_origin_macos.zig").provider();
    var it = surfaces.iterator();
    while (it.next()) |e| {
        const s = e.value_ptr;
        if (!s.emu.hasOwners()) continue;
        if (s.emu.reapOwners(provider)) {
            if (testReporting()) std.debug.print("osr-test conditions released owner_exited {d}\n", .{e.key_ptr.*});
            sendEmulation(gpa, e.key_ptr.*, s);
        }
    }
}

/// W9d④: 그 pane 의 가짜 규칙(번호·패턴·지금 본문·번호) — 네트워크 기록의 `mock_pattern`·`body_state:"mocked"` 의 본문.
fn mockRulesOf(s: *const Surface, pane: u64, out: []net_ring.MockRule) []net_ring.MockRule {
    var n: usize = 0;
    for (s.mock.rules.items) |*r| {
        if (r.owner != pane or n == out.len) continue;
        out[n] = .{ .id = r.id, .pattern = r.pattern(), .body = r.body, .body_id = r.body_id };
        n += 1;
    }
    return out[0..n];
}

/// W9d②: grant 가 바뀔 때마다 app 이 `browser_network_body` grant 전체 목록을 알린다 — 탭마다 본문 읽는 쪽을 맞추고, 그 탭의 마지막 본문
/// grant 가 사라지면 기록을 끄고 받은 본문을 지운다(사용자 결정 — 메모리에만, 마지막 grant 와 함께 지운다).
pub fn networkBodySync(grants: []const NetworkGrant) void {
    body_grant_count = 0;
    for (grants) |g| {
        if (body_grant_count == body_grants.len) break;
        body_grants[body_grant_count] = .{ .tab = g.tab, .who = g.who, .host = if (g.any_host) .{} else .init(g.host), .birth = g.birth, .any_host = g.any_host, .pane = g.pane };
        body_grant_count += 1;
    }
    const gpa = gpa_ref orelse return;
    var it = surfaces.iterator();
    while (it.next()) |e| reconcileBody(gpa, e.key_ptr.*, e.value_ptr);
}

fn reconcileBody(gpa: std.mem.Allocator, id: u64, s: *Surface) void {
    var desired: [maru.session.control_pane_grant.capacity]net_ring.Desired = undefined;
    var n: usize = 0;
    for (body_grants[0..body_grant_count]) |g| if (g.tab == id) {
        desired[n] = .{ .who = g.who, .birth = g.birth };
        n += 1;
    };
    s.network.syncBodyReaders(desired[0..n]);
    if (n == 0) {
        recordOff(gpa, id, s);
        wipeBodies(gpa, id, s);
    }
}

/// 받은 본문을 지운다(`discarded`) — 끝을 기다리던 것도 끝내고, 지금까지 매긴 세션의 frame 은 더 받지 않는다(W9d② 적대 리뷰 1 회차 LOW-2:
/// 전에는 이미 관이나 sidecar 의 줄에 있던 본문이 지운 뒤에 `captured` 로 들어앉아, 설정을 다시 켜면 읽혔다). 기록이 돌고 있으면(설정 끔) 새
/// 세션으로 이어 간다 — sidecar 는 옛 세션의 남은 것을 `recording_stopped` 로 끝내고(이미 `discarded` 라 버린다) 새 세션의 본문만 보낸다.
/// 쏟아짐 밸브로 멈췄거나 켜지 못한 기록은 그대로 둔다(다시 켜는 것은 에이전트의 몫이다 — 설정 끄기가 몰래 다시 켜지 않는다).
fn wipeBodies(gpa: std.mem.Allocator, id: u64, s: *Surface) void {
    s.network.discardBodies(gpa, &net_budget);
    s.rec_floor = s.rec_last_session;
    if (s.rec_on and s.rec_status != .paused and s.rec_status != .failed) {
        newRecordSession(s);
        sendRecord(gpa, id, s);
    }
}

/// 본문 frame 을 받는가 — 지켜보는 탭이고, 이 탭에 매긴 세션까지(끈 뒤에 오는 옛 세션의 끝도 받는다)이되 지운 때의 세션보다 뒤의 것.
fn bodyFrameAccepted(s: *const Surface, session: u32) bool {
    return s.net_on and session > s.rec_floor and session <= s.rec_last_session;
}

/// 새 기록 세션을 매긴다(sidecar 에 알리는 것은 `sendRecord`).
fn newRecordSession(s: *Surface) void {
    s.rec_session = rec_next_session;
    s.rec_last_session = rec_next_session;
    rec_next_session +%= 1;
    if (rec_next_session == 0) rec_next_session = 1;
    s.rec_status = .off;
}

/// 본문 `need` 바이트가 앱 상한(32 MiB)에 들어갈 자리를 낸다(`evicted`) — 탭 상한은 그 탭의 링이 따로 낸다(`Ring.bodyData`).
/// W9d② 적대 리뷰 1 회차: 전에는 앱 상한도 받는 탭의 것만 버려, 다른 탭들이 상한을 채우면 새 탭의 본문은 모두 버려졌다.
/// W9d② 적대 리뷰 2 회차(작성자 선택): 본문을 가장 많이 쥔 탭(받는 중인 바이트 포함 — `Ring.body_bytes`)의 가장 먼저 받은 본문부터 버린다(같으면
/// 더 먼저 받은 본문의 탭). 바쁜 탭은 다른 탭보다 먼저 제 본문을 버린다 — 1 회차의 「탭과 무관하게 가장 먼저 받은 것부터」 는 바쁜 페이지가
/// 사용자 탭의 본문(대개 더 먼저 받았다)을 밀어냈다.
/// W9d② 적대 리뷰 3 회차: 버릴 본문마다 모든 링을 훑었다(작은 본문이 많으면 버림 수 × 모든 기록). 이제 한 번 훑어 첫째·둘째 링을 고르고, 첫째가
/// 둘째를 앞서는 동안은 그 링 안에서만 다음 것을 찾는다 — 다른 링은 바뀌지 않으니 고르는 차례는 그대로다.
fn makeAppBodyRoom(gpa: std.mem.Allocator, need: usize) void {
    const Pick = struct {
        ring: *net_ring.Ring,
        entry: *net_ring.Entry,
        /// 먼저 버릴 쪽인가 — 본문을 더 많이 쥐었거나, 같으면 더 먼저 받은 본문.
        fn before(a: @This(), b: @This()) bool {
            return a.ring.body_bytes > b.ring.body_bytes or (a.ring.body_bytes == b.ring.body_bytes and a.entry.body_order < b.entry.body_order);
        }
    };
    while (net_budget.body_bytes + need > net_budget.body_cap) {
        var first: ?Pick = null;
        var second: ?Pick = null;
        for (surfaces.values()) |*sp| if (sp.network.oldestBody(null)) |e| {
            const p: Pick = .{ .ring = &sp.network, .entry = e };
            if (first == null or p.before(first.?)) {
                second = first;
                first = p;
            } else if (second == null or p.before(second.?)) second = p;
        };
        var v = first orelse return;
        while (true) {
            v.ring.evictBody(gpa, &net_budget, v.entry);
            if (net_budget.body_bytes + need <= net_budget.body_cap) return;
            v.entry = v.ring.oldestBody(null) orelse break;
            if (second) |o| if (!v.before(o)) break;
        }
    }
}

pub const RecordError = error{ NotWatching, NoBodyPermission };

/// W9d②: `browser.networkRecord` — 켜면 새 세션으로 sidecar 에 `net_record` 를 보낸다(브라우저가 아직 없으면 생길 때). 그 탭을 지켜보는 중이어야
/// 하고(네트워크 grant) 본문 grant 가 하나는 있어야 한다(app 이 인가했지만 그 사이 철회됐을 수 있다).
pub fn networkRecord(surface_id: u64, on: bool) RecordError!void {
    const s = surfaces.getPtr(surface_id) orelse return error.NotWatching;
    const gpa = gpa_ref orelse return error.NotWatching;
    if (!on) return recordOff(gpa, surface_id, s);
    if (!s.net_on) return error.NotWatching;
    const any = for (body_grants[0..body_grant_count]) |g| {
        if (g.tab == surface_id) break true;
    } else false;
    if (!any) return error.NoBodyPermission;
    // 이미 켜져 있으면 그대로 — 다만 sidecar 가 멈췄거나(쏟아짐 밸브) 켜지 못했으면 새 세션으로 다시 켠다.
    if (s.rec_on and s.rec_status != .paused and s.rec_status != .failed) return;
    s.rec_on = true;
    newRecordSession(s);
    sendRecord(gpa, surface_id, s);
}

fn recordOff(gpa: std.mem.Allocator, id: u64, s: *Surface) void {
    if (!s.rec_on and s.rec_sent == 0) return;
    s.rec_on = false;
    s.rec_session = 0;
    s.rec_status = .off;
    if (s.created and s.rec_sent != 0) send(gpa, .{ .net_record = .{ .browser = id, .on = false } });
    s.rec_sent = 0;
}

/// 켜 둔 기록을 sidecar 에 알린다(브라우저가 있을 때만 — 없으면 `browser_created` 가 부른다). 지켜보기(`net_watch`)를 먼저 보낸 뒤다.
fn sendRecord(gpa: std.mem.Allocator, id: u64, s: *Surface) void {
    if (!s.rec_on or !s.created or s.rec_sent == s.rec_session) return;
    send(gpa, .{ .net_record = .{ .browser = id, .on = true, .session = s.rec_session } });
    s.rec_sent = s.rec_session;
}

fn recordStateName(s: *const Surface) []const u8 {
    if (!s.rec_on) return "off";
    return switch (s.rec_status) {
        .off => "starting",
        .on => "on",
        .paused => "paused",
        .failed => "failed",
    };
}

/// W9d②: 그 탭이 본문을 기록하는 중인가(탭 제목 앞의 ◉ — `app_session` 이 묻는다). 켜 두었고 sidecar 가 멈추거나 켜지 못했다고 하지 않았다.
pub fn networkRecording(surface_id: u64) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    return s.rec_on and s.rec_status != .paused and s.rec_status != .failed;
}

/// W9d②: `browser.networkRecord` 의 결과 JSON(`out` 소유) — `{recording, state}`.
pub fn networkRecordResult(out: std.mem.Allocator, surface_id: u64) std.mem.Allocator.Error![]u8 {
    const s = surfaces.getPtr(surface_id) orelse return out.dupe(u8, "{\"recording\":false,\"state\":\"off\"}");
    return std.fmt.allocPrint(out, "{{\"recording\":{},\"state\":\"{s}\"}}", .{ s.rec_on, recordStateName(s) });
}

/// W9d① 적대 리뷰 1 회차 F2·F4: 요청이 들어올 때 app 이 아는 그 탭의 것 — 맨 위 문서 호스트(지금 주소), 서비스 워커 요청이면 같은 출처를
/// 보이는 다른 탭들(그 탭이 보낸 요청일 수 있다 — 읽을 때 읽는 쪽에게 허락된 탭인지 본다, 2 회차 N6). `tabs_buf` 에 쓴다.
fn netBeginContext(s: *const Surface, v: ws.message.NetBegin, tabs_buf: *[net_ring.max_sw_tabs + 1]u64) net_ring.BeginContext {
    const top = if (netKnownUrl(s)) |u| maru.session.control_pane_grant.hostOfUrl(u) orelse "" else ""; // 옛 주소면 모른다(4 회차 C3)
    return .{ .top_host = top, .sw_tabs = if (v.flags.service_worker) tabsShowing(v.initiator, v.browser, tabs_buf) else &.{} };
}

/// `except` 밖의 탭 중 그 출처를 보이는 것들(`out` 이 차면 거기까지 — 하나 넘치면 부른 쪽이 넘침으로 안다).
fn tabsShowing(origin: []const u8, except: u64, out: []u64) []const u64 {
    if (origin.len == 0) return out[0..0];
    var ob: [ws.message.max_net_origin_bytes]u8 = undefined;
    var n: usize = 0;
    var it = surfaces.iterator();
    while (it.next()) |e| {
        if (e.key_ptr.* == except or n == out.len) continue;
        // 주소가 옛 것인 탭(4 회차 C3)은 지금 그 출처일 수 있다 — 든 것으로 친다(더 숨기는 쪽).
        if (!e.value_ptr.url_stale) {
            const u = e.value_ptr.url orelse continue;
            if (!std.ascii.eqlIgnoreCase(ws.net_policy.originOf(u, &ob), origin)) continue;
        }
        out[n] = e.key_ptr.*;
        n += 1;
    }
    return out[0..n];
}

/// W9d①: 사용자가 이 탭을 몰았다(누름·키·주소창·뒤로·끌어 놓기·닫힌 팝업 되살리기). 태어날 때의 시작점을 첫 읽기로 미루고(콘솔과 같다),
/// 그 탭에 어느 호스트든 grant 가 있으면 몰기 전의 사이트를 적는다(처음 것이 이긴다 — 2 회차 N3). 설정이 꺼졌으면 그 grant 를 곧 그 사이트로
/// 좁힌다(적대 리뷰 1 회차 F5 — 켜져 있으면 사용자 결정 「그대로 둠」).
fn networkUserDrove(id: u64, s: *Surface) void {
    s.network.userDrove();
    // W9d③: 규칙·엄격이 있는 탭을 사용자가 몬다 — 탭·규칙 세대마다 한 번 알린다(⊘ 의 뜻과 관리할 자리).
    _ = s.block.wantsNotice();
    // W9d④: 가짜 규칙이 있는 탭도(▣ — 보이는 페이지가 진짜가 아닐 수 있다).
    if (s.mock.wantsNotice()) s.mock_notice_pending = true;
    // W9e①: 흉내 중인 에이전트 탭(◫ — 화면 크기·언어·시간대·위치가 실제와 다를 수 있다). 사용자 탭은 모달이 이미 말했다.
    if (s.emu.wantsNotice()) s.emu_notice_pending = true;
    const any_host = for (net_grants[0..net_grant_count]) |g| {
        if (g.tab == id and g.any_host) break true;
    } else false;
    if (!any_host) return;
    if (s.net_drove_host == null) s.net_drove_host = .init(if (netKnownUrl(s)) |u| maru.session.control_pane_grant.hostOfUrl(u) orelse "" else ""); // 옛 주소면 빈 사이트로(4 회차 C3)
    if (net_full) return;
    narrowNetwork(id, s, s.net_drove_host.?);
}

/// 적대 리뷰 2 회차 N2: 그 탭의 어느 호스트든 grant 를 `host` 로 곧 좁힌다 — web_osr 의 사본을 고치고 sidecar 에 다시 알리며(그때부터 그
/// 사이트 밖의 값을 덜어 낸다 — 전에는 다음 control 요청까지 몇 시간이고 어느 호스트든 지켜보기가 남아 은행의 쿠키 값이 브라우저 프로세스를
/// 나왔다), app 이 grant 표에 옮기도록 남긴다(`takeNetworkNarrows` — 탭마다 처음 것).
fn narrowNetwork(id: u64, s: *Surface, host: maru.session.control_pane_grant.GrantHost) void {
    var changed = false;
    for (net_grants[0..net_grant_count]) |*g| if (g.tab == id and g.any_host) {
        g.any_host = false;
        g.birth = false;
        g.host = host;
        g.narrowed = true; // app 이 grant 표에 옮길 때까지(`takeNetworkNarrows`)
        changed = true;
    };
    if (!changed) return;
    if (gpa_ref) |gpa| sendNetWatch(gpa, id, s);
}

/// W9d① 적대 리뷰 1 회차 F5: 남긴 좁히기를 탭마다 하나씩 `out` 에 옮기고 표지를 지운다(app 이 grant 표에 적용한다). `out` 이 차면 거기까지 —
/// 남은 것은 표지가 남아 다음에 가져간다(app 은 빌 때까지 부른다 — 3 회차 P1d: 넘쳐도 잃지 않는다).
pub fn takeNetworkNarrows(out: []NetworkNarrow) []NetworkNarrow {
    var n: usize = 0;
    for (net_grants[0..net_grant_count]) |*g| {
        if (!g.narrowed) continue;
        const dup = for (out[0..n]) |o| {
            if (o.tab == g.tab) break true;
        } else false;
        if (!dup) {
            if (n == out.len) continue; // 다음에(이 표지는 남는다)
            out[n] = .{ .tab = g.tab, .host = g.host };
            n += 1;
        }
        g.narrowed = false;
    }
    return out[0..n];
}

/// 시험·관측: 그 탭을 지켜보는가.
pub fn networkWatching(surface_id: u64) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    return s.net_on;
}

/// 그 탭의 팝업 가족에 떠 있는 JS 대화상자·파일 선택 — (탭 번호, 도착) 순으로 `out` 에 채운다(넘치면 거기까지). 권한 요청은 싣지 않는다
/// (사용자가 정한다 — W5b).
pub fn dialogList(surface_id: u64, out: []DialogEntry) []DialogEntry {
    if (!surfaces.contains(surface_id)) return out[0..0];
    const family = popupFamily(surface_id);
    var n: usize = 0;
    var last: u64 = 0; // 번호 순으로 — 탭 표의 순서는 넣은 차례다
    while (n < out.len) {
        var next: ?u64 = null;
        for (surfaces.keys()) |id| {
            if (id <= last or popupFamily(id) != family) continue;
            if (next == null or id < next.?) next = id;
        }
        const id = next orelse break;
        last = id;
        const s = surfaces.getPtr(id).?;
        for (s.dialogs.items) |*d| {
            if (d.kind == .permission) continue;
            if (n == out.len) break;
            out[n] = entryOf(id, s, d);
            n += 1;
        }
    }
    return out[0..n];
}

/// 답하는 에이전트가 무엇을 볼 수 있나 — 앱(`app_host_abi`)이 grant 표·에이전트 탭 표로 답한다.
pub const DialogAccess = struct {
    ctx: ?*const anyopaque = null,
    /// 그 탭의 대화상자를 보고 답할 수 있는가(그 탭의 grant — cap 연결은 자기 탭만).
    granted: *const fn (?*const anyopaque, u64) bool,
};

pub const AgentReplyError = error{
    /// 답할 대화상자가 없다 — 번호를 줬으면 그 번호가 없거나 grant 가 없는 탭의 것이다(둘을 가르지 않는다).
    NoDialog,
    /// 파일 선택은 닫기만 — 파일을 넣는 길은 `browser.upload`(정규 파일만·사본·크기 상한·승인 뒤 foreground 다시 보기)다. 이 답에서 파일을 주면 그
    /// 검사를 비켜 간다.
    FileChooser,
};

pub const AgentReplied = struct { kind: DialogKind, continues: bool };

/// W9c②: 에이전트의 답(`browser.handleDialog`). `token` 이 없으면 그 탭 자신의 첫 JS 대화상자(없으면 첫 파일 선택), 있으면 가족에서 그
/// 번호 — grant 가 있는 탭의 것만. 누가 띄웠든(사람·모름도) 답한다 — 사람이 입력한 문서의 떠나기 확인의 「떠나기」 도(사용자 결정 2026-11-17
/// 「에이전트는 사용자와 같은 힘」 — 옛 `dialog_cause.mayAnswer`·`mayLeave` 를 걷었다). 답은 사용자의 답과 같은 길(`replyDialog` — 닫기 묻기·미룬
/// 놓기)로 가고, 떠 있던 sheet 는 창의 다음 tick 이 거둔다(`tickOsrDialog`). 에이전트는 「더 띄우지 못하게」 를 고르지 않는다.
pub fn agentReplyDialog(gpa: std.mem.Allocator, surface_id: u64, token: ?u64, accept: bool, text: []const u8, access: DialogAccess) AgentReplyError!AgentReplied {
    const target: struct { id: u64, s: *Surface, d: *Dialog } = blk: {
        const me = surfaces.getPtr(surface_id) orelse return error.NoDialog;
        if (token) |t| {
            const family = popupFamily(surface_id);
            for (surfaces.keys(), surfaces.values()) |id, *s| {
                if (popupFamily(id) != family) continue;
                for (s.dialogs.items) |*d| if (d.token == t and d.kind != .permission) {
                    if (!access.granted(access.ctx, id)) return error.NoDialog;
                    break :blk .{ .id = id, .s = s, .d = d };
                };
            }
            return error.NoDialog;
        }
        for (me.dialogs.items) |*d| switch (d.kind) {
            .alert, .confirm, .prompt, .before_unload => break :blk .{ .id = surface_id, .s = me, .d = d },
            else => {},
        };
        for (me.dialogs.items) |*d| if (d.kind.isFile()) break :blk .{ .id = surface_id, .s = me, .d = d };
        return error.NoDialog;
    };
    const kind = target.d.kind;
    const tok = target.d.token;
    if (kind.isFile()) {
        if (accept) return error.FileChooser;
        target.s.agent_input_ms = monotonicNow();
        replyFileDialog(gpa, target.id, tok, false, .program);
        return .{ .kind = kind, .continues = false };
    }
    const leaving = kind == .before_unload and accept;
    if (leaving) target.s.agent_nav.before_unload = false; // 떠나기 — 이동은 이어진다(그 navigate op 은 이미 끝났다)
    // 답이 부른 다음 대화상자(confirm 뒤 alert)도 에이전트 것이다.
    target.s.agent_input_ms = monotonicNow();
    replyDialog(gpa, target.id, tok, accept, text, false, .program);
    return .{ .kind = kind, .continues = leaving };
}

/// 권한 요청 한 건(`browser.permissions`). `kinds`·`media` 는 sidecar 가 청한 비트 그대로(이름은 앱이 붙인다).
pub const PermissionEntry = struct {
    tab: u64,
    token: u64,
    origin: []const u8,
    kinds: u32,
    media: u8,
    /// 사람의 sheet 가 맡았다 — 떠 있거나, 위치를 허용해 좌표를 기다린다.
    shown: bool,
    /// 에이전트의 허용이 진행 중이다 — macOS 권한(사람에게 묻는 macOS 창)이나 좌표를 기다린다.
    answering: bool,
};

/// 그 탭의 팝업 가족에 떠 있는 권한 요청 — (탭 번호, 도착) 순으로 `out` 에 채운다(`dialogList` 와 같은 차례). 기억된 위치 요청(W5b2 — sheet 없이
/// maru 가 좌표로 답하는 중)은 싣지 않는다 — 답할 일이 아니다.
pub fn permissionList(surface_id: u64, out: []PermissionEntry) []PermissionEntry {
    if (!surfaces.contains(surface_id)) return out[0..0];
    const family = popupFamily(surface_id);
    var n: usize = 0;
    var last: u64 = 0;
    while (n < out.len) {
        var next: ?u64 = null;
        for (surfaces.keys()) |id| {
            if (id <= last or popupFamily(id) != family) continue;
            if (next == null or id < next.?) next = id;
        }
        const id = next orelse break;
        last = id;
        const s = surfaces.getPtr(id).?;
        for (s.dialogs.items) |*d| {
            if (d.kind != .permission or d.remembered) continue;
            if (n == out.len) break;
            out[n] = .{
                .tab = id,
                .token = d.token,
                .origin = if (d.origin.len > 0) d.origin else urlOrigin(s.url orelse ""),
                .kinds = d.permission_kinds,
                .media = d.permission_media,
                .shown = d.shown_by != 0 and d.agent == .none,
                .answering = d.agent != .none,
            };
            n += 1;
        }
    }
    return out[0..n];
}

/// 에이전트의 답 — 사람의 sheet 단추 셋과 같다: 허용·차단(둘 다 Chromium 이 그 사이트에 기억한다 — 미디어는 기억하지 않는다)·닫기(기억하지 않는다).
pub const PermissionAnswer = enum { allow, block, dismiss };

pub const AgentPermissionError = error{
    /// 답할 요청이 없다 — 번호를 줬으면 그 번호가 없거나 grant 가 없는 탭의 것이다(둘을 가르지 않는다).
    NoRequest,
    /// 에이전트가 이미 그 요청을 허용하는 중이다(macOS 창·좌표를 기다린다) — 차단·닫기로는 덮을 수 있다.
    AlreadyAllowing,
};

pub const AgentPermissionReplied = struct { tab: u64, token: u64, waits: bool };

/// 사용자 결정 2026-11-18(「에이전트는 사용자와 같은 힘」): 에이전트가 권한 요청에 답한다 — 모든 종류, 허용·차단·닫기. `token` 이 없으면 그 탭
/// 자신의 첫 요청(에이전트가 이미 허용하는 중인 것은 건너뛴다), 있으면 가족에서 그 번호(grant 가 있는 탭의 것만). 떠 있던 사람의 sheet 는 창의
/// 다음 tick 이 거둔다. 차단·닫기는 곧 답한다(`replyPermission` — 사람과 같은 길: 위치 차단은 maru 의 기록도 지운다). 허용은 표시만 하고(`allow_pending`)
/// 창이 사람의 허용 단추와 같은 Swift 길로 답한다(`nextAgentAllow`) — 그래서 그 답도 사람의 답처럼 사이트에 기억된다. `waits` 면 끝은
/// `takeAgentOutcome` 으로 온다.
pub fn agentAnswerPermission(gpa: std.mem.Allocator, surface_id: u64, token: ?u64, answer: PermissionAnswer, access: DialogAccess) AgentPermissionError!AgentPermissionReplied {
    const target: struct { id: u64, s: *Surface, d: *Dialog } = blk: {
        const me = surfaces.getPtr(surface_id) orelse return error.NoRequest;
        if (token) |t| {
            const family = popupFamily(surface_id);
            for (surfaces.keys(), surfaces.values()) |id, *s| {
                if (popupFamily(id) != family) continue;
                for (s.dialogs.items) |*d| if (d.token == t and d.kind == .permission and !d.remembered) {
                    if (!access.granted(access.ctx, id)) return error.NoRequest;
                    break :blk .{ .id = id, .s = s, .d = d };
                };
            }
            return error.NoRequest;
        }
        for (me.dialogs.items) |*d| if (d.kind == .permission and !d.remembered and d.agent == .none) break :blk .{ .id = surface_id, .s = me, .d = d };
        return error.NoRequest;
    };
    const tok = target.d.token;
    switch (answer) {
        .allow => {
            if (target.d.agent != .none) return error.AlreadyAllowing;
            target.d.agent = .allow_pending;
            target.s.agent_input_ms = monotonicNow();
            return .{ .tab = target.id, .token = tok, .waits = true };
        },
        .block, .dismiss => {
            _ = replyPermission(gpa, target.id, tok, if (answer == .block) .deny else .dismiss, .agent);
            return .{ .tab = target.id, .token = tok, .waits = false };
        },
    }
}

/// 파일 선택의 경로 하나(여러 개면 여러 번). 경로 규칙을 못 지나면 버린다.
pub fn fileDialogPath(gpa: std.mem.Allocator, surface_id: u64, token: u64, path: []const u8) void {
    const s = surfaces.getPtr(surface_id) orelse return;
    const d = dialogPending(surface_id, token) orelse return;
    if (!d.kind.isFile()) return;
    ws.fields.checkPath(path) catch return;
    if (s.created) send(gpa, .{ .file_dialog_path = .{ .browser = surface_id, .request = d.request, .path = path } });
}

pub fn replyFileDialog(gpa: std.mem.Allocator, surface_id: u64, token: u64, accept: bool, by: ReplyBy) void {
    const s = surfaces.getPtr(surface_id) orelse return;
    const d = dialogPending(surface_id, token) orelse return;
    if (!d.kind.isFile()) return;
    const request = d.request;
    removeDialog(gpa, s, token);
    if (s.created) send(gpa, .{ .file_dialog_reply = .{ .browser = surface_id, .request = request, .accept = accept, .user = by == .human } });
}

/// 권한 요청의 답(W5b). 허용·차단은 Chromium 이 출처별로 기억하고(프롬프트 — 미디어는 기억하지 않는다), 닫기·못 물음은
/// 기억하지 않는다. 답했으면 true — 권한 요청이 아니거나 이미 사라졌으면(이동·닫힘) false.
pub fn replyPermission(gpa: std.mem.Allocator, surface_id: u64, token: u64, result: ws.message.PermissionResult, by: ReplyBy) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    const d = dialogPending(surface_id, token) orelse return false;
    if (d.kind != .permission) return false;
    // 허용 뒤 페이지가 곧 alert 를 띄운다(W9c② 적대 리뷰 1 회차) — 그 대화상자는 답한 쪽의 것이다.
    if (by == .agent) s.agent_input_ms = monotonicNow() else s.user_action_ms = monotonicNow();
    const request = d.request;
    // 에이전트의 허용을 기다리는 탭 run 이 읽는다(그 사이 온 차단·닫기도 — `replaced`). 곧 답한 차단·닫기는 기다리는 이가 없어 적지 않는다.
    if (d.agent != .none) noteAgentOutcome(token, result, if (result == .ignore) .macos_blocked else .answered);
    // 위치를 차단했다 — maru 의 기록에서도 빼고, 같은 출처의 기다리던 허용을 거둔다(Chromium 도 차단을 기억해 다시 묻지 않는다).
    if (result == .deny and d.permission_kinds & ws.message.PermissionKind.geolocation.bit() != 0) {
        forgetLocationOrigin(gpa, d.origin);
        revokeLocationOrigin(d.origin, token);
    }
    removeDialog(gpa, s, token);
    if (s.created) send(gpa, .{ .permission_reply = .{ .browser = surface_id, .request = request, .result = result, .user = by == .human } });
    return true;
}

/// 창이 닫힌다 — 그 창이 띄운 요청은 취소로 답한다(다른 창이 다시 띄우지 않는다). 기억된 위치 요청은 창에 묶이지 않아 맡음만
/// 푼다(다른 창 탭의 요청일 수 있다).
pub fn cancelDialogsShownBy(gpa: std.mem.Allocator, window: usize) void {
    for (surfaces.keys(), surfaces.values()) |surface_id, *s| {
        var i: usize = 0;
        while (i < s.dialogs.items.len) {
            const d = s.dialogs.items[i];
            // 에이전트가 허용한 요청은 창에 묶이지 않는다 — 맡은 창이 닫히면 맡음만 풀어 다른 창이 답하게 한다(그 창이 띄웠던 sheet 는 이미
            // 거뒀다 — 「못 물음」 으로 끝내지 않는다).
            if (d.kind == .permission and d.agent != .none) {
                if (d.agent_by == window) {
                    s.dialogs.items[i].agent = .allow_pending;
                    s.dialogs.items[i].agent_by = 0;
                }
                i += 1;
                continue;
            }
            if (d.shown_by != window) {
                i += 1;
                continue;
            }
            // 권한은 「못 물음」 — 차단은 Chromium 이 그 사이트에 기억하고 닫기는 embargo 를 쌓는다(사용자가 고르지 않았다).
            // 기억된 위치 요청은 창에 묶이지 않는다 — 맡음만 풀어 다른 창이 맡게 한다(다른 창 탭의 요청을 끝내지 않게 — 적대 검증).
            if (d.kind == .permission and d.remembered) {
                s.dialogs.items[i].shown_by = 0;
                i += 1;
                continue;
            }
            if (d.kind.isFile()) replyFileDialog(gpa, surface_id, d.token, false, .program) else if (d.kind == .permission) {
                _ = replyPermission(gpa, surface_id, d.token, .ignore, .program);
            } else replyDialog(gpa, surface_id, d.token, d.kind == .before_unload, "", false, .program);
        }
    }
}

// ── 안 ─────────────────────────────────────────────────────────────────────────────────────────────

/// 탭의 우클릭 메뉴(W6c②). sidecar 가 CEF 메뉴 콜백을 쥐고 답을 기다린다 — 띄웠든 아니든 답은 정확히 한 번 간다(`answerContextMenu`
/// 또는 이 파일의 취소). sidecar 가 먼저 닫으면(이동·탭 닫힘 — `context_menu_closed`) 답하지 않는다.
pub const ContextMenu = struct {
    menu: u32,
    /// 우클릭한 자리(view DIP).
    point: ws.message.Point,
    flags: ws.message.ContextMenuFlags,
    /// 선택한 글(소유 — 비었으면 빈 조각). 「찾기」·음성·서비스가 쓴다.
    selection: []u8,
    arrived_ms: i64,
    /// 창이 가져가 메뉴를 띄웠다.
    shown: bool = false,
    /// sidecar 가 닫았다 — 띄운 창이 다음 tick 에 메뉴를 거둔다(그 뒤 답은 보내지 않는다).
    closed: bool = false,
};

/// 이만큼 지나도 어느 창도 가져가지 않은 메뉴는 취소한다 — 메뉴가 오기 전에 탭을 바꿨다(그 탭이 어느 창에도 보이지 않는다).
/// 쥔 채 두면 sidecar 의 CEF 는 메뉴가 떠 있다고 보고 그 탭의 다음 우클릭을 버린다(W6c① 판정 중 실측).
const context_menu_pickup_ms = 2_000;

fn dropContextMenu(gpa: std.mem.Allocator, s: *Surface) void {
    const m = s.context_menu orelse return;
    gpa.free(m.selection);
    s.context_menu = null;
}

/// 답하지 않은 메뉴를 취소로 끝낸다(sidecar 가 닫지 않았으면 취소를 보낸다).
fn cancelContextMenu(gpa: std.mem.Allocator, s: *Surface) void {
    const m = s.context_menu orelse return;
    if (!m.closed) send(gpa, .{ .context_menu_command = .{ .browser = s.record.surface_id, .menu = m.menu, .command = .cancel } });
    dropContextMenu(gpa, s);
}

fn expireContextMenus(gpa: std.mem.Allocator, now_ms: i64) void {
    for (surfaces.values()) |*s| if (s.context_menu) |m| {
        if (!m.shown and now_ms - m.arrived_ms > context_menu_pickup_ms) cancelContextMenu(gpa, s);
    };
}

/// 그 탭에 아직 띄우지 않은 메뉴가 있으면 띄운 것으로 하고 돌려준다(창이 가져간다 — 한 창만).
pub fn takeContextMenu(surface_id: u64) ?struct { menu: u32, point: ws.message.Point, flags: ws.message.ContextMenuFlags } {
    const s = surfaces.getPtr(surface_id) orelse return null;
    if (s.context_menu == null) return null;
    const held = &s.context_menu.?;
    if (held.shown or held.closed) return null;
    held.shown = true;
    return .{ .menu = held.menu, .point = held.point, .flags = held.flags };
}

/// 띄운 그 메뉴가 아직 열려 있어야 하는가 — sidecar 가 닫았거나(이동·닫힘) 탭이 사라졌으면 false.
pub fn contextMenuOpen(surface_id: u64, menu: u32) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    const m = s.context_menu orelse return false;
    // 띄운 것만 — sidecar 를 다시 띄운 뒤 같은 번호의 새(안 띄운) 메뉴가 옛 NSMenu 를 열어 두지 않게(W6c② 적대 검증 2 차).
    return m.shown and m.menu == menu and !m.closed;
}

// ── W6d①: 밖에서 끌어 놓기 ─────────────────────────────────────────────────────────────────────────
// 창(AppSession)이 끌기 동안 끌어 온 것을 쥐고, 포인터가 Chromium 탭 본문에 들어오면 `dragEnter` 로 조각과 enter 를 보낸다.
// 여기는 탭마다 「enter 를 보냈는가」와 페이지가 받아들이는 동작만 든다.

/// 끌어 온 것(W6d①). 창이 쥔 것을 빌린다.
pub const DragPayload = struct {
    paths: []const []const u8 = &.{},
    text: []const u8 = "",
    html: []const u8 = "",
    url: []const u8 = "",
    url_title: []const u8 = "",
    /// 0 이 아니면 maru 의 Chromium 탭에서 시작한 그 끌기(`drag_out` 번호) — 위 조각 대신 그 데이터를 쓴다(W6d②).
    source: u32 = 0,
};

/// 조각 상한 — sidecar(`drag.max_paths`·`max_text_total`)와 같다. 글·HTML 은 넘으면 글자 경계에서 자른다.
pub const max_drag_paths = 4096;
pub const max_drag_text = 1024 * 1024;

fn forgetDrag(s: *Surface) void {
    s.drag_entered = false;
    s.drag_operation = 0;
}

/// 끌기가 그 탭 본문에 들어왔다 — 조각을 보내고 enter. 탭이 아직 없으면(sidecar 가 만들기 전 — 다시 뜬 sidecar 도) false.
/// 경로 규칙(절대·제어 문자 없음·4 KiB)을 못 지나는 경로와 상한 넘은 경로는 빠진다.
pub fn dragEnter(gpa: std.mem.Allocator, surface_id: u64, payload: DragPayload, point: ws.message.Point, modifiers: ws.message.Modifiers, allowed: u32) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    if (!s.created) return false;
    s.user_action_ms = monotonicNow(); // dragenter 처리기의 대화상자(W9c② 적대 리뷰 1 회차)
    s.console.userDrove(); // W9c① 4 회차 D: 놓은 링크·파일로 사용자가 이 탭을 몰 수 있다
    networkUserDrove(surface_id, s); // W9d①
    // maru 의 Chromium 탭에서 시작한 끌기 — 조각 대신 sidecar 가 쥔 그 끌기 데이터를 고른다(W6d②).
    if (payload.source != 0) {
        send(gpa, .{ .drag_target = .{ .browser = surface_id, .kind = .enter, .point = point, .modifiers = modifiers, .allowed = allowed & ws.message.drag_operation_mask, .source = payload.source } });
        s.drag_entered = true;
        s.drag_operation = 0;
        return true;
    }
    var sent_paths: usize = 0;
    for (payload.paths) |p| {
        if (sent_paths == max_drag_paths) break;
        ws.fields.checkPath(p) catch continue;
        send(gpa, .{ .drag_data = .{ .browser = surface_id, .kind = .path, .bytes = p } });
        sent_paths += 1;
    }
    sendDragText(gpa, surface_id, .text, payload.text);
    sendDragText(gpa, surface_id, .html, payload.html);
    if (payload.url.len != 0) if (ws.fields.checkUrl(payload.url)) |_| {
        send(gpa, .{ .drag_data = .{ .browser = surface_id, .kind = .url, .bytes = payload.url } });
        if (payload.url_title.len != 0) {
            var buf: [ws.wire.max_text_bytes]u8 = undefined;
            const title = cleanDragText(payload.url_title, &buf);
            if (title.len != 0) send(gpa, .{ .drag_data = .{ .browser = surface_id, .kind = .url_title, .bytes = title } });
        }
    } else |_| {};
    send(gpa, .{ .drag_target = .{ .browser = surface_id, .kind = .enter, .point = point, .modifiers = modifiers, .allowed = allowed & ws.message.drag_operation_mask } });
    s.drag_entered = true;
    s.drag_operation = 0;
    return true;
}

/// 글·HTML 을 글자 경계에서 `max_ime_text_bytes` 조각으로 나눠 보낸다 — 탭·줄바꿈 말고 제어 문자는 공백으로, 합계는
/// `max_drag_text` 에서 자른다. UTF-8 이 아니면 보내지 않는다.
fn sendDragText(gpa: std.mem.Allocator, surface_id: u64, kind: ws.message.DragDataKind, text: []const u8) void {
    if (text.len == 0 or !std.unicode.utf8ValidateSlice(text)) return;
    // 검증은 한 번 — 조각은 글자 경계(이어지는 바이트 앞)에서만 자른다. 조각마다 남은 글 전체를 다시 검증하면 1 MiB 글에서
    // enter 한 번에 수십 MB 를 읽었다(W6d① 적대 검증 1 차).
    var rest = text[0..utf8Boundary(text, max_drag_text)];
    var buf: [ws.wire.max_ime_text_bytes]u8 = undefined;
    while (rest.len != 0) {
        const len = utf8Boundary(rest, buf.len);
        if (len == 0) return;
        for (rest[0..len], 0..) |byte, i| buf[i] = cleanByte(byte);
        send(gpa, .{ .drag_data = .{ .browser = surface_id, .kind = kind, .bytes = buf[0..len] } });
        rest = rest[len..];
    }
}

/// 검증된 UTF-8 `text` 의 앞 `limit` 바이트 안에서 가장 긴 글자 경계.
fn utf8Boundary(text: []const u8, limit: usize) usize {
    if (text.len <= limit) return text.len;
    var end = limit;
    while (end > 0 and text[end] & 0xC0 == 0x80) end -= 1;
    return end;
}

fn cleanByte(byte: u8) u8 {
    return if ((byte < 0x20 and byte != '\t' and byte != '\n' and byte != '\r') or byte == 0x7f) ' ' else byte;
}

/// 탭·줄바꿈 말고 제어 문자를 공백으로 바꿔 `buf` 에 옮긴다(넘치면 글자 경계에서 자른다).
fn cleanDragText(text: []const u8, buf: []u8) []const u8 {
    const piece = ws.text.clampUtf8(text, buf.len);
    for (piece, 0..) |byte, i| buf[i] = cleanByte(byte);
    return buf[0..piece.len];
}

/// 끌기가 그 탭 본문 안에서 움직였다(enter 를 보낸 탭에만).
pub fn dragOver(gpa: std.mem.Allocator, surface_id: u64, point: ws.message.Point, modifiers: ws.message.Modifiers, allowed: u32) void {
    const s = surfaces.getPtr(surface_id) orelse return;
    if (!s.drag_entered) return;
    s.user_action_ms = monotonicNow();
    send(gpa, .{ .drag_target = .{ .browser = surface_id, .kind = .over, .point = point, .modifiers = modifiers, .allowed = allowed & ws.message.drag_operation_mask } });
}

/// 끌기가 그 탭을 떠났다.
pub fn dragLeave(gpa: std.mem.Allocator, surface_id: u64) void {
    const s = surfaces.getPtr(surface_id) orelse return;
    if (!s.drag_entered) return;
    forgetDrag(s);
    send(gpa, .{ .drag_target = .{ .browser = surface_id, .kind = .leave } });
}

/// 그 탭에 놓았다. enter 를 보낸 탭이면 drop 을 보내고 true. 받을지는 페이지가 정한다(마지막 동작이 0 이면 CEF 가 나가기로 바꾼다).
pub fn dragDrop(gpa: std.mem.Allocator, surface_id: u64, point: ws.message.Point, modifiers: ws.message.Modifiers) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    if (!s.drag_entered) return false;
    forgetDrag(s);
    s.last_user_input_ms = monotonicNow(); // W6m②: 놓은 글의 `input` 에 따른 제안 목록도 받는다(적대 검증 5 차)
    send(gpa, .{ .drag_target = .{ .browser = surface_id, .kind = .drop, .point = point, .modifiers = modifiers } });
    return true;
}

// ── W6d②: 페이지에서 시작한 끌기 ──────────────────────────────────────────────────────────────────────
// sidecar 가 조각(`drag_out_data`)과 시작(`drag_out`)을 보내면 탭에 모은다. 그 탭이 보이는 창의 tick 이 가져가(`takeDragOut`) 아직
// 누르고 있으면 macOS 끌기 세션을 시작하고, 끝나면(`endDragOut`) sidecar 에 답한다. 아무 창도 가져가지 않으면(떼기를 이미 했거나
// 창이 없다) `drag_out_pickup_ms` 뒤 취소로 답한다 — CEF 는 답이 올 때까지 페이지의 끌기를 붙든다.

pub const drag_out_pickup_ms: i64 = 1_000;
/// 조각 상한 — sidecar(`drag.max_text_total`·`max_out_png`)와 같다.
pub const max_drag_out_text = 1024 * 1024;
pub const max_drag_out_png = 4 * 1024 * 1024;

pub const DragOut = struct {
    drag: u32,
    text: std.ArrayList(u8) = .empty,
    html: std.ArrayList(u8) = .empty,
    url: std.ArrayList(u8) = .empty,
    url_title: std.ArrayList(u8) = .empty,
    png: std.ArrayList(u8) = .empty,
    /// 이미지 끌기면 Chromium 이 정한 파일 이름과 sidecar 가 받아 둔 내용의 크기(W6d③ — 내용은 Finder 가 청할 때 `requestDragFile`).
    file_name: std.ArrayList(u8) = .empty,
    file_size: u32 = 0,
    allowed: u32 = 0,
    point: ws.message.Point = .{ .x = 0, .y = 0 },
    hotspot: ws.message.Point = .{ .x = 0, .y = 0 },
    image_width: u32 = 0,
    image_height: u32 = 0,
    /// `drag_out` 이 왔다(조각이 다 왔다).
    ready: bool = false,
    /// 창이 가져갔다(끌기 세션이 돈다) — 만료로 취소하지 않는다.
    taken: bool = false,
    arrived_ms: i64 = 0,

    fn add(self: *DragOut, gpa: std.mem.Allocator, kind: ws.message.DragOutDataKind, bytes: []const u8) void {
        const list, const cap: usize = switch (kind) {
            .text => .{ &self.text, max_drag_out_text },
            .html => .{ &self.html, max_drag_out_text },
            .url => .{ &self.url, ws.wire.max_url_bytes },
            .url_title => .{ &self.url_title, ws.wire.max_text_bytes },
            .image_png => .{ &self.png, max_drag_out_png },
            .file_name => .{ &self.file_name, ws.wire.max_text_bytes },
            .file_contents => return, // 끌기 조각이 아니다 — `drag_file_request` 의 답(`file_fetch`)
        };
        // 주소·제목·파일 이름은 한 조각이다(마지막 것).
        if (kind == .url or kind == .url_title or kind == .file_name) list.clearRetainingCapacity();
        if (list.items.len + bytes.len > cap) return; // 넘는 조각은 통째로 버린다(조각마다 글자 경계)
        list.appendSlice(gpa, bytes) catch {};
    }

    pub fn deinit(self: *DragOut, gpa: std.mem.Allocator) void {
        self.text.deinit(gpa);
        self.html.deinit(gpa);
        self.url.deinit(gpa);
        self.url_title.deinit(gpa);
        self.png.deinit(gpa);
        self.file_name.deinit(gpa);
    }
};

fn dragOutFor(gpa: std.mem.Allocator, s: *Surface, drag: u32) ?*DragOut {
    if (s.drag_out) |*d| {
        if (d.drag == drag) return d;
        dropDragOut(gpa, s);
    }
    s.drag_out = .{ .drag = drag };
    return &s.drag_out.?;
}

/// 답하지 않고 버린다(sidecar 가 끝냈거나 사라졌다).
fn dropDragOut(gpa: std.mem.Allocator, s: *Surface) void {
    if (s.drag_out) |*d| d.deinit(gpa);
    s.drag_out = null;
}

/// 그 탭에 아직 가져가지 않은 다 온 끌기가 있으면 가져간다(창 하나만).
pub fn takeDragOut(surface_id: u64) ?*const DragOut {
    const s = surfaces.getPtr(surface_id) orelse return null;
    const d = if (s.drag_out) |*d| d else return null;
    if (!d.ready or d.taken) return null;
    d.taken = true;
    return d;
}

// ── W6d③: 끌어낸 이미지의 파일 내용(Finder 가 청할 때만) ─────────────────────────────────────────────────────────────

/// 파일을 받아 둔 마지막 끌기(sidecar 도 그것 하나를 쥔다).
var file_source: ?struct { surface: u64, drag: u32, size: u32 } = null;

pub const FileFetchState = enum { pending, ready, failed };

/// 청한 파일 내용(하나 — Finder 는 놓은 하나를 청한다).
const FileFetch = struct {
    surface: u64,
    drag: u32,
    expected: u32,
    contents: std.ArrayList(u8) = .empty,
    state: FileFetchState = .pending,
};
var file_fetch: ?FileFetch = null;

fn fileFetchPending() bool {
    const f = file_fetch orelse return false;
    return f.state == .pending;
}

/// 그 번호의 파일 내용을 sidecar 에 청한다(이미 청했으면 그대로). 그 끌기가 파일을 받아 두지 않았거나 그 탭이 없으면 false.
/// (sidecar 가 다시 뜨면 `file_source` 를 비운다 — 새 sidecar 는 그 파일을 모른다.)
pub fn requestDragFile(gpa: std.mem.Allocator, drag: u32) bool {
    const src = file_source orelse return false;
    if (src.drag != drag or drag == 0) return false;
    if (file_fetch) |f| if (f.drag == drag and f.state != .failed) return true;
    dropFileFetch(gpa);
    const s = surfaces.getPtr(src.surface) orelse return false;
    if (!s.created or state == .off or state == .failed) return false;
    file_fetch = .{ .surface = src.surface, .drag = drag, .expected = src.size };
    file_fetch.?.contents.ensureTotalCapacityPrecise(gpa, src.size) catch {
        file_fetch = null;
        return false;
    };
    send(gpa, .{ .drag_file_request = .{ .browser = src.surface, .drag = drag } });
    return true;
}

fn fileFetchAdd(gpa: std.mem.Allocator, v: ws.message.DragOutData) void {
    const f = if (file_fetch) |*f| f else return;
    if (f.surface != v.browser or f.drag != v.drag or f.state != .pending) return;
    if (f.contents.items.len + v.bytes.len > f.expected) {
        f.state = .failed; // 알린 크기보다 많다
        return;
    }
    f.contents.appendSlice(gpa, v.bytes) catch {
        f.state = .failed;
    };
}

fn failFileFetch(surface: u64) void {
    if (file_fetch) |*f| if (f.surface == surface and f.state == .pending) {
        f.state = .failed;
    };
    if (file_source) |src| if (src.surface == surface) {
        file_source = null;
    };
}

fn dropFileFetch(gpa: std.mem.Allocator) void {
    if (file_fetch) |*f| f.contents.deinit(gpa);
    file_fetch = null;
}

/// 청한 그 번호의 파일 내용 상태. 다 왔으면 `ready` 와 내용(`releaseDragFile` 이 놓을 때까지 유효).
pub fn dragFile(drag: u32) struct { state: FileFetchState, bytes: []const u8 = "" } {
    const f = file_fetch orelse return .{ .state = .failed };
    if (f.drag != drag) return .{ .state = .failed };
    return .{ .state = f.state, .bytes = if (f.state == .ready) f.contents.items else "" };
}

/// 다 읽었다·실패했다·기다리다 그만뒀다 — 놓는다.
pub fn releaseDragFile(gpa: std.mem.Allocator, drag: u32) void {
    if (file_fetch) |f| if (f.drag == drag) dropFileFetch(gpa);
}

/// 그 번호의 페이지 끌기가 아직 살아 있는가(어느 탭이든 창이 가져간 채) — 원래 탭이 닫혔거나 sidecar 가 다시 떴거나 창이 닫혀
/// 끝났으면 false 다. 그러면 sidecar 도 데이터를 놓았으니 maru 안 놓기는 pasteboard 로 간다(W6d② 적대 검증 2 차).
pub fn dragOutAlive(drag: u32) bool {
    if (drag == 0) return false;
    for (surfaces.values()) |*s| if (s.drag_out) |d| if (d.drag == drag and d.taken) return true;
    return false;
}

/// 가져간 그 끌기(창이 조각을 읽는다). 번호가 다르면 null.
pub fn dragOut(surface_id: u64, drag: u32) ?*const DragOut {
    const s = surfaces.getPtr(surface_id) orelse return null;
    const d = if (s.drag_out) |*d| d else return null;
    return if (d.drag == drag) d else null;
}

/// 그 끌기가 끝났다 — sidecar 에 놓인 자리(view DIP)와 받은 동작을 답하고 버린다. 그 끌기가 아니면(이미 끝났다) false.
pub fn endDragOut(gpa: std.mem.Allocator, surface_id: u64, drag: u32, point: ws.message.Point, operation: u32) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    const d = s.drag_out orelse return false;
    if (d.drag != drag or !d.ready) return false;
    const masked = operation & d.allowed & ws.message.drag_operation_mask;
    const one: u32 = if (masked == 0) 0 else masked & (~masked +% 1);
    s.user_action_ms = monotonicNow(); // 사용자가 다른 앱에 놓았다 — dragend 처리기의 대화상자(W9c② 적대 리뷰 2 회차)
    dropDragOut(gpa, s);
    send(gpa, .{ .drag_source_end = .{ .browser = surface_id, .drag = drag, .point = point, .operation = one } });
    return true;
}

/// maru 가 끌기를 취소로 끝낸다(아무 창도 가져가지 않았다·다른 끌기가 왔다) — 사용자 동작이 아니어서 사용자 시각을 찍지 않는다(W9c② 3 회차).
pub fn cancelDragOutByApp(gpa: std.mem.Allocator, surface_id: u64, drag: u32, point: ws.message.Point) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    const before = s.user_action_ms;
    defer if (surfaces.getPtr(surface_id)) |t| {
        t.user_action_ms = before;
    };
    return endDragOut(gpa, surface_id, drag, point, 0);
}

/// 아무 창도 가져가지 않은 끌기를 취소로 끝낸다.
fn expireDragOuts(gpa: std.mem.Allocator, now_ms: i64) void {
    for (surfaces.values()) |*s| {
        const d = s.drag_out orelse continue;
        if (d.ready and !d.taken and now_ms - d.arrived_ms > drag_out_pickup_ms) _ = cancelDragOutByApp(gpa, s.record.surface_id, d.drag, d.point);
    }
}

/// 그 탭에 보낸 enter 가 살아 있는가 — 창이 enter 한 탭이라도 sidecar 가 다시 떴거나 렌더러가 죽었으면(브라우저를 다시
/// 만들었으면) false 다. 창은 그때 다시 enter 한다(W6d① 적대 검증 1 차 — 안 하면 본문을 나갔다 들어올 때까지 끌기가 멈췄다).
pub fn dragEntered(surface_id: u64) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    return s.drag_entered;
}

/// 이 끌기에서 페이지가 받아들이는 동작(enter 를 보내지 않은 탭이면 0).
pub fn dragOperation(surface_id: u64) u32 {
    const s = surfaces.getPtr(surface_id) orelse return 0;
    return if (s.drag_entered) s.drag_operation else 0;
}

/// 그 메뉴의 선택한 글(없으면 빈 글).
pub fn contextMenuSelection(surface_id: u64, menu: u32) []const u8 {
    const s = surfaces.getPtr(surface_id) orelse return "";
    const m = s.context_menu orelse return "";
    return if (m.menu == menu) m.selection else "";
}

/// 띄운 메뉴의 답(고른 명령, 고르지 않았으면 취소). sidecar 가 이미 닫았으면 보내지 않는다. 그 메뉴가 아니면 무동작.
pub fn answerContextMenu(gpa: std.mem.Allocator, surface_id: u64, menu: u32, command: ws.message.ContextMenuCommandKind) void {
    const s = surfaces.getPtr(surface_id) orelse return;
    const m = s.context_menu orelse return;
    // 띄운 그 메뉴에만 답한다 — sidecar 를 다시 띄운 뒤 같은 번호의 새(아직 안 띄운) 메뉴에 옛 창의 늦은 답이 가지 않게(W6c② 적대 검증).
    if (m.menu != menu or !m.shown) return;
    if (!m.closed) {
        s.last_user_input_ms = monotonicNow(); // W6m②: 메뉴의 붙여넣기·맞춤법 교정이 낸 `input` 의 제안 목록도 받는다(적대 검증 5 차)
        send(gpa, .{ .context_menu_command = .{ .browser = surface_id, .menu = menu, .command = command } });
    }
    // 사용자가 메뉴에서 골랐다(W6e·W6h①) — 그 답이 부를 `open_tab` 하나를 받는다.
    // 그 메뉴가 보인 대로 할 수 있는 명령에만(심층 방어 — 꺼진 항목은 Swift 에서 고를 수 없다, W6h② 적대 검증 3 회차).
    if (!m.closed and ws.message.contextMenuAllows(m.flags, command)) switch (command) {
        .open_link_new_tab, .open_image_new_tab, .open_media_new_tab => s.new_tab_credits.grant(monotonicNow()),
        .open_link_new_window => s.new_window_credit_ms = monotonicNow(),
        else => {},
    };
    dropContextMenu(gpa, s);
}

// ── W6e: 페이지가 연 새 탭 ─────────────────────────────────────────────────────────────────────────────

/// `s` 는 사람이 누른 곳(장을 쥔다), `opener` 는 새 탭이 옆에 설 탭 — DevTools 화면이 연 것만 다르다(화면이 붙은 탭).
fn queueNewTab(gpa: std.mem.Allocator, s: *Surface, opener: *Surface, v: ws.message.OpenTab, now_ms: i64) void {
    if (!ws.new_tab.urlAllowed(v.url) or opener.new_tabs.items.len >= max_new_tabs) return;
    var by_agent = false;
    if (v.placement == .new_window) {
        // 새 창은 메뉴 「새 창에서 링크 열기」를 고른 직후에만(W6h①) — 한 번 쓴다.
        if (!ws.new_tab.creditLive(s.new_window_credit_ms, now_ms)) return;
        s.new_window_credit_ms = 0;
    } else {
        // 이 탭에 보낸 입력이 없다(5 초 안) — sidecar 가 보냈어도 받지 않는다. 에이전트의 장이면 에이전트가 연 새 탭이다(W9b③ — 어느 장인지는
        // 시각으로 짐작한다, 3 회차).
        by_agent = ws.new_tab.takeCredit(&s.new_tab_credits, &s.agent_new_tab_credits, now_ms) orelse return;
    }
    const url = gpa.dupe(u8, v.url) catch return;
    opener.new_tabs.append(gpa, .{ .url = url, .placement = v.placement, .arrived_ms = now_ms, .by_agent = by_agent, .agent_pane = if (by_agent) s.agent_credit_pane else 0 }) catch gpa.free(url);
}

/// 우클릭 메뉴 「…에서 '…' 검색」(W6h①) — maru 가 만든 검색 주소를 그 탭의 새 탭 줄에 앞 탭으로 넣는다(사용자가 maru 의 메뉴에서
/// 골랐다 — 장을 쓰지 않는다). 그 탭이 없거나 주소가 새 탭 규칙에 맞지 않거나 줄이 차면 false.
pub fn queueSearchTab(gpa: std.mem.Allocator, surface_id: u64, url: []const u8) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    if (!ws.new_tab.urlAllowed(url) or s.new_tabs.items.len >= max_new_tabs) return false;
    const owned = gpa.dupe(u8, url) catch return false;
    s.new_tabs.append(gpa, .{ .url = owned, .placement = .foreground, .arrived_ms = monotonicNow() }) catch {
        gpa.free(owned);
        return false;
    };
    return true;
}

/// 「페이지 소스 보기」(우클릭 메뉴·⌥⌘U) — 그 탭의 확정된 문서 주소에 `view-source:` 를 붙여 그 탭의 새 탭 줄에 앞 탭으로 넣는다. 새 탭 줄의
/// 다른 주소와 달리 http·https 가 아니라 `view-source:` + http·https 다(`new_tab.viewSourceAllowed` — 꺼내는 쪽은 주소를 다시 보지 않고
/// `pending_url` 로 싣는다). 문서가 http·https 가 아니거나(빈 탭·이미 소스 보기) 그 탭이 없거나 줄이 차면 false.
pub fn queueViewSourceTab(gpa: std.mem.Allocator, surface_id: u64) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    var buf: [ws.wire.max_url_bytes]u8 = undefined;
    // 보이는 주소로 — 소스 보기 탭은 `view-source:…` 를 보이므로 다시 열지 않는다(CEF 가 알린 안쪽 주소로는 갈리지 않는다).
    const url = ws.new_tab.viewSourceUrl(shownOf(s) orelse return false, &buf) orelse return false;
    if (!ws.new_tab.viewSourceAllowed(url) or s.new_tabs.items.len >= max_new_tabs) return false;
    const owned = gpa.dupe(u8, url) catch return false;
    s.new_tabs.append(gpa, .{ .url = owned, .placement = .foreground, .arrived_ms = monotonicNow() }) catch {
        gpa.free(owned);
        return false;
    };
    return true;
}

fn dropNewTabs(gpa: std.mem.Allocator, s: *Surface) void {
    for (s.new_tabs.items) |t| {
        if (t.adopt != 0) abandonPopup(gpa, t.adopt);
        gpa.free(t.url);
    }
    s.new_tabs.clearRetainingCapacity();
}

/// 붙이지 못한 팝업 — pump 가 닫는다(지금 표를 돌고 있을 수 있다).
pub fn abandonPopup(gpa: std.mem.Allocator, id: u64) void {
    orphan_popups.append(gpa, id) catch {
        // 쥘 곳이 없다(메모리 부족) — 브라우저만이라도 닫는다. 기록은 남는다: sidecar 가 다시 뜨면 Term 없는 브라우저로 되살아나고
        // sidecar 를 내리지 못한다 — 메모리 부족일 때만이다.
        send(gpa, .{ .destroy_browser = id });
    };
}

fn closeOrphanPopups(gpa: std.mem.Allocator) void {
    while (orphan_popups.pop()) |id| {
        if (surfaces.contains(id)) destroy(gpa, id) else if (state == .running or state == .starting) send(gpa, .{ .destroy_browser = id });
    }
}

/// 맡겨 둘 번호가 몇 개 더 필요한가(sidecar 가 돌 때만).
pub fn popupIdsWanted() usize {
    if (state != .running) return 0;
    return popup_reserve_target -| popup_reserved_len;
}

/// 번호 하나를 맡긴다(창 tick 이 앱 전역 발급기에서 떼어 준다 — 쓰이지 않으면 버려진다. 번호는 다시 쓰이지 않는다).
pub fn reservePopupId(gpa: std.mem.Allocator, id: u64) void {
    if (popup_reserved_len == popup_reserved.len or (state != .running and state != .starting)) return;
    popup_reserved[popup_reserved_len] = .{ .id = id };
    popup_reserved_len += 1;
    send(gpa, .{ .popup_reserve = .{ .browser = id } });
}

fn reservedIndex(id: u64) ?usize {
    for (popup_reserved[0..popup_reserved_len], 0..) |r, i| if (r.id == id) return i;
    return null;
}

fn takeReserved(id: u64) ?ReservedPopup {
    const i = reservedIndex(id) orelse return null;
    const r = popup_reserved[i];
    var j = i + 1;
    while (j < popup_reserved_len) : (j += 1) popup_reserved[j - 1] = popup_reserved[j];
    popup_reserved_len -= 1;
    return r;
}

/// sidecar 가 사라졌다 — 맡긴 번호도 사라졌다(새 sidecar 에 다시 맡긴다).
fn forgetReserved() void {
    for (popup_reserved[0..popup_reserved_len]) |r| if (r.ring) |ring| ring.release();
    popup_reserved_len = 0;
}

/// sidecar 가 팝업을 맡긴 번호로 만들었다. 연 탭이 알고 그 탭에 사용자 입력을 보냈으면(장) 그 번호의 기록을 「만들어짐」으로 두고
/// 연 탭의 새 탭 줄에 넣는다 — 아니면 닫는다(페이지에는 팝업이 닫힌 것으로 보인다).
fn adoptPopup(gpa: std.mem.Allocator, v: ws.message.PopupCreated, now_ms: i64) void {
    const reserved = takeReserved(v.browser) orelse {
        // 맡기지 않은 번호 — 이미 있는 탭이면 건드리지 않는다(고장 난 sidecar), 아니면 닫는다.
        if (!surfaces.contains(v.browser)) send(gpa, .{ .destroy_browser = v.browser });
        return;
    };
    var by_agent = false;
    const accepted = blk: {
        const opener = surfaces.getPtr(v.opener) orelse break :blk false;
        if (opener.new_tabs.items.len >= max_new_tabs or !ws.new_tab.popupUrlAllowed(v.url)) break :blk false;
        // 에이전트의 장(W9b③) — 어느 장인지는 시각으로 짐작한다(3 회차 — 사람의 장을 먼저 써 에이전트가 연 팝업이 사람의 앞 탭이 됐다).
        by_agent = ws.new_tab.takeCredit(&opener.new_tab_credits, &opener.agent_new_tab_credits, now_ms) orelse break :blk false;
        break :blk true;
    };
    if (!accepted) {
        if (reserved.ring) |ring| ring.release();
        send(gpa, .{ .destroy_browser = v.browser });
        return;
    }
    const size = surfaces.getPtr(v.opener).?.record.size;
    // 누른 `target=_blank` 링크가 첨부를 돌려주면 다운로드는 이 팝업 브라우저의 것이다 — 연 탭에서 누른 것을 물려받는다(W10a 적대
    // 리뷰 3 회차: 사용자가 누른 실행 파일이 보류됐다). 팝업이 문서를 열면 `page_started` 가 지운다.
    // 연 탭이 그 뒤 다른 문서로 갔다면 그 누름은 이미 무효다 — 무효가 아닌 것만 물려준다(4 회차). 제안 목록 막음은 물려받지 않는다.
    const opener_gesture_ms = downloadGestureMs(surfaces.getPtr(v.opener).?);
    const opener_agent_ms = agentDownloadMs(surfaces.getPtr(v.opener).?); // 2026-11-17: 에이전트의 누름도 같은 자리에서 물려준다
    const queued_url = gpa.dupe(u8, v.url) catch null;
    const last_url = gpa.dupe(u8, v.url) catch null;
    if (queued_url == null or last_url == null) {
        if (queued_url) |u| gpa.free(u);
        if (last_url) |u| gpa.free(u);
        if (reserved.ring) |ring| ring.release();
        send(gpa, .{ .destroy_browser = v.browser });
        return;
    }
    // 그 번호의 기록 — sidecar 는 이미 만들었다(`browser_created` 는 오지 않는다). 다시 띄우면 처음 주소로 보통 탭처럼 되살린다.
    // 주소창은 처음 주소를 미리 보이지 않는다 — 커밋되기 전 빈 문서에 연 페이지가 쓸 수 있다(`w.stop(); w.document.write(…)`):
    // 남의 주소 아래 공격자 글이 보였다(W6f② 적대 검증 4 차 — Chrome 도 그때 대기 주소를 숨긴다). 첫 `url_changed` 가 채운다.
    surfaces.put(gpa, v.browser, .{
        .record = .{ .surface_id = v.browser, .size = size, .hidden = false },
        .created = true,
        .last_url = last_url,
        .popup_opener = v.opener,
        .popup_family = popupFamily(v.opener),
        .download_gesture_ms = opener_gesture_ms,
        .agent_download_ms = opener_agent_ms,
        .page_opened = true,
    }) catch {
        gpa.free(queued_url.?);
        gpa.free(last_url.?);
        if (reserved.ring) |ring| ring.release();
        send(gpa, .{ .destroy_browser = v.browser });
        return;
    };
    // 크기를 맞춘다 — sidecar 는 연 탭의 그때 크기로 만들었고, 그사이 연 탭이 바뀌었으면 배치가 같아 다시 보내지 않았다(W6f② 적대
    // 검증 5 차). 기대 크기도 함께 건다.
    const adopted = surfaces.getPtr(v.browser).?;
    adopted.view.expect(pixels(size.width, size.scale), pixels(size.height, size.scale));
    send(gpa, .{ .resize = .{ .browser = v.browser, .size = size } });
    if (reserved.ring) |ring| if (adopted.view.adopt(ring)) |never_drawn| never_drawn.release();
    // `put` 이 표를 옮겼을 수 있다 — 연 탭을 다시 찾는다.
    const opener = surfaces.getPtr(v.opener).?;
    opener.new_tabs.append(gpa, .{ .url = queued_url.?, .placement = v.placement, .arrived_ms = now_ms, .adopt = v.browser, .by_agent = by_agent, .agent_pane = if (by_agent) opener.agent_credit_pane else 0 }) catch {
        gpa.free(queued_url.?);
        abandonPopup(gpa, v.browser);
    };
}

/// 그 팝업이 아직 탭으로 붙기 전이면 줄에서 뺀다(페이지가 곧바로 닫았다). 뺐으면 true.
fn dropPendingAdopt(gpa: std.mem.Allocator, id: u64) bool {
    for (surfaces.values()) |*s| for (s.new_tabs.items, 0..) |t, i| if (t.adopt == id) {
        gpa.free(s.new_tabs.orderedRemove(i).url);
        return true;
    };
    return false;
}

/// 페이지가 닫은 팝업인데 그 탭을 닫지 않는다(그 pane 의 유일한 탭 — W6f②). 브라우저는 이미 없다 — 그 번호로 빈 보통 탭을 새로
/// 만든다(`about:blank`). 그대로 두면 입력·크기·이동이 죽은 번호로 가고, sidecar 를 내리지 못하고, sidecar 가 다시 뜨면 닫힌 팝업이 처음
/// 주소로 되살아났다(로그인 흐름의 첫 주소 — W6f② 적대 검증 2 차). `by_user` — 사용자가 고른 닫기의 끝이다(아니면 에이전트가 물은
/// 닫기·페이지의 `window.close`).
pub fn revivePageClosed(gpa: std.mem.Allocator, surface_id: u64, by_user: bool) void {
    const s = surfaces.getPtr(surface_id) orelse return;
    s.page_closed = false;
    s.popup_opener = 0; // 이제 보통 탭이다 — 나중에 닫혀도 옛 연 탭으로 가지 않는다
    // W9c① 4 회차 D: 사용자가 쓰는 보통 탭이 된다 — 태어날 때의 콘솔 묶음을 푼다(첫 읽기 전이면). 사용자가 고른 닫기일 때만(5 회차 n2) —
    // 에이전트의 닫기·페이지 스스로의 닫기는 사용자가 몬 것이 아니다. 빈 탭을 사용자가 쓰기 시작하면(주소창 등) 그때 풀린다.
    if (by_user) {
        s.console.userDrove();
        networkUserDrove(surface_id, s); // W9d①
    }
    s.page_opened = false; // W10c: 빈 다운로드 탭으로 닫지 않는다(사용자가 쓰는 보통 탭이다 — 적대 리뷰 2 회차)
    s.download_blank = false;
    // 2026-11-20 적대 검증 A LOW-2: 빈 탭이 된다 — 닫힌 페이지의 오류 페이지 표시도 끝났다(창은 nav 상태를 빈 글로 덮는데 getUrl 이 옛 실패
    // 주소·표시를 답했다).
    endErrorPage(gpa, s);
    s.composing = false; // 닫힌 페이지의 조합은 끝났다(창이 입력기 쪽을 버린다 — `osr_discard_marked`)
    dropDialogs(gpa, s);
    dropDeferredCalls(gpa, s);
    dropNotes(gpa, s);
    for (s.view.clear()) |ring| if (ring) |r| r.release();
    const blank = gpa.dupe(u8, "about:blank") catch null;
    if (s.last_url) |u| gpa.free(u);
    s.last_url = blank;
    s.created = false;
    if (state == .running or state == .starting) sendCommand(gpa, .{ .create = .{ .browser = surface_id, .size = s.record.size, .hidden = s.record.hidden } });
}

/// 그 팝업을 연 탭(없으면 0).
pub fn popupOpener(surface_id: u64) u64 {
    const s = surfaces.getPtr(surface_id) orelse return 0;
    return s.popup_opener;
}

/// 꺼내 간 창이 지금 닫지 못했다(탭을 끄는 중·닫기 확인) — 다음 tick 에 다시.
pub fn markPageClosed(surface_id: u64) void {
    if (surfaces.getPtr(surface_id)) |s| s.page_closed = true;
}

/// 페이지가 이 탭의 팝업을 닫았는가 — 그 탭이 있는 창이 꺼내 가 탭을 닫는다(한 번).
pub fn takePageClosed(surface_id: u64) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    if (!s.page_closed) return false;
    s.page_closed = false;
    return true;
}

fn expireNewTabs(gpa: std.mem.Allocator, now_ms: i64) void {
    for (surfaces.values()) |*s| {
        var i: usize = 0;
        while (i < s.new_tabs.items.len) {
            if (now_ms - s.new_tabs.items[i].arrived_ms > new_tab_pickup_ms) {
                const t = s.new_tabs.orderedRemove(i);
                if (t.adopt != 0) abandonPopup(gpa, t.adopt);
                gpa.free(t.url);
            } else i += 1;
        }
    }
}

/// 그 탭이 연 새 탭이 기다리는가.
pub fn newTabPending(surface_id: u64) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    return s.new_tabs.items.len != 0;
}

/// 그 탭이 연 새 탭 하나를 꺼낸다(온 차례대로). 주소는 꺼낸 쪽이 같은 할당기로 놓는다.
pub fn takeNewTab(surface_id: u64) ?NewTab {
    const s = surfaces.getPtr(surface_id) orelse return null;
    if (s.new_tabs.items.len == 0) return null;
    return s.new_tabs.orderedRemove(0);
}

/// 툴팁 글을 바꾼다(W6b). 빈 글이면 없앤다. 세대는 늘 오른다.
fn setTooltip(gpa: std.mem.Allocator, s: *Surface, text: []const u8) void {
    if (s.tooltip_text) |old| gpa.free(old);
    s.tooltip_text = if (text.len == 0) null else gpa.dupe(u8, text) catch null;
    s.tooltip_generation +%= 1;
}

/// 이 surface 의 지금 툴팁 글과 세대(W6b).
pub fn tooltip(surface_id: u64) ?struct { text: []const u8, generation: u32 } {
    const s = surfaces.getPtr(surface_id) orelse return null;
    return .{ .text = s.tooltip_text orelse "", .generation = s.tooltip_generation };
}

/// 제안 목록 하나(W6m②) — 항목 덩어리는 복사해 쥔다(sidecar 가 보낸 모양은 decode 가 검증했다 — `ws.fields.DatalistItems` 로 읽는다).
pub const Datalist = struct {
    list: u32,
    /// 칸 사각형(그 탭 view DIP).
    field: ws.message.Rect,
    count: u16,
    items: []u8,
};

const datalist_user_window_ms = 1000;

fn pointInRect(p: ws.message.Point, r: ws.message.Rect) bool {
    const px: i64 = p.x;
    const py: i64 = p.y;
    return px >= r.x and py >= r.y and px < @as(i64, r.x) + r.width and py < @as(i64, r.y) + r.height;
}

fn setDatalist(gpa: std.mem.Allocator, s: *Surface, v: ws.message.DatalistShow) void {
    dropDatalist(gpa, s);
    // 사용자가 이 탭에 손댄 직후가 아니면 받지 않는다(옛 목록도 닫힌 채로) — `last_user_input_ms` 참고.
    if (monotonicNow() - s.last_user_input_ms > datalist_user_window_ms) return;
    const items = gpa.dupe(u8, v.items) catch return;
    s.datalist = .{ .list = v.list, .field = v.field, .count = v.count, .items = items };
    s.datalist_generation = nextDatalistGeneration();
}

fn dropDatalist(gpa: std.mem.Allocator, s: *Surface) void {
    const d = s.datalist orelse return;
    gpa.free(d.items);
    s.datalist = null;
    s.datalist_generation = nextDatalistGeneration();
}

/// 목록 세대는 탭마다가 아니라 앱 전체에서 센다 — 키 대상이 한 tick 사이에 다른 탭의 같은 세대 목록으로 바뀌면 Swift 가 띄운 옛
/// 탭의 항목을 새 탭의 목록으로 알고 그 번호를 고를 수 있다(네이티브 창은 세대로만 같은 목록인지 본다). 0 은 쓰지 않는다
/// (「띄우지 않음」).
var datalist_generation_seq: u32 = 0;

fn nextDatalistGeneration() u32 {
    datalist_generation_seq +%= 1;
    if (datalist_generation_seq == 0) datalist_generation_seq = 1;
    return datalist_generation_seq;
}

/// 이 탭의 지금 제안 목록과 세대(W6m②).
pub fn datalist(surface_id: u64) ?struct { d: *const Datalist, generation: u32 } {
    const s = surfaces.getPtr(surface_id) orelse return null;
    if (s.datalist == null) return null;
    return .{ .d = &s.datalist.?, .generation = s.datalist_generation };
}

/// 사용자가 골랐다(W6m②) — 지금 목록이고 번호가 안이면 sidecar 에 보내고 목록을 닫는다(대리 스크립트도 넣은 뒤 닫기를 보낸다 —
/// 먼저 닫아 같은 목록을 두 번 고르지 않게). 보냈으면 true.
pub fn datalistPick(gpa: std.mem.Allocator, surface_id: u64, list: u32, index: usize) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    const d = s.datalist orelse return false;
    if (d.list != list or index >= d.count or !s.created) return false;
    s.user_action_ms = monotonicNow();
    send(gpa, .{ .datalist_pick = .{ .browser = surface_id, .list = list, .index = @intCast(index) } });
    dropDatalist(gpa, s);
    return true;
}

/// maru 쪽에서 닫는다(W6m② — Esc). 페이지에는 알리지 않는다 — Chrome 도 Esc 는 목록만 닫고 페이지에 키를 보내지 않는다(§7 실측).
/// 대리 스크립트는 그 칸을 쥔 채라 다음 ↓·글자에 다시 보낸다(Chrome 과 같다).
pub fn datalistDismiss(gpa: std.mem.Allocator, surface_id: u64) void {
    const s = surfaces.getPtr(surface_id) orelse return;
    dropDatalist(gpa, s);
}

fn freeSurface(gpa: std.mem.Allocator, s: *Surface) void {
    forgetLocationSurface(gpa, s.record.surface_id);
    dropDeferredCalls(gpa, s);
    s.deferred_calls.deinit(gpa);
    dropNewTabs(gpa, s);
    s.new_tabs.deinit(gpa);
    if (s.tooltip_text) |t| gpa.free(t);
    s.tooltip_text = null;
    dropDatalist(gpa, s);
    dropContextMenu(gpa, s);
    dropDragOut(gpa, s);
    if (s.last_url) |u| gpa.free(u);
    if (s.url) |u| gpa.free(u);
    if (s.failed_url) |u| gpa.free(u);
    s.last_url = null;
    s.url = null;
    s.failed_url = null;
    dropDialogs(gpa, s);
    dropPrints(s);
    s.dialogs.deinit(gpa);
    dropNotes(gpa, s);
    s.notes.deinit(gpa);
    s.console.deinit(gpa);
    s.network.deinit(gpa, &net_budget);
    s.block.deinit(gpa); // W9d③
    mock_pump.dropTab(s.record.surface_id); // W9d④: 남은 본문은 보내지 않는다(보낸 만큼의 확인은 온다)
    s.mock.deinit(gpa, &mock_budget);
}

/// 답을 기다리던 요청을 모두 버린다 — 답을 보내지 않는다(sidecar 가 죽었거나 브라우저가 사라져 콜백이 없다). 떠 있던
/// 창은 그 창의 tick 이 요청이 사라진 것을 보고 닫는다.
fn dropDialogs(gpa: std.mem.Allocator, s: *Surface) void {
    for (s.dialogs.items) |d| d.free(gpa);
    s.dialogs.clearRetainingCapacity();
}

/// 미룬 호출을 버린다 — 그 문서·렌더러가 사라졌다(sidecar 가 죽었다·페이지를 새로 띄운다).
fn dropDeferredCalls(gpa: std.mem.Allocator, s: *Surface) void {
    for (s.deferred_calls.items) |d| gpa.free(d.params);
    s.deferred_calls.clearRetainingCapacity();
    s.deferred_in_flight = 0;
}

fn installDir() ?[]const u8 {
    if (install_len > 0) return install_buf[0..install_len];
    return envDir();
}

/// `~/Library/Application Support/maru/web/<번들 ID>/profile` — 개발 빌드와 설치본이 갈리게(C7).
fn profileDir(buf: []u8) ?[]const u8 {
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = install.homeDir(&home_buf, install.hardenedRuntime()) orelse return null; // 실행 사본과 같은 홈(W7a2)
    var id_buf: [256]u8 = undefined;
    const bundle = bundleIdentifier(&id_buf) orelse "dev.maru.unbundled";
    return std.fmt.bufPrint(buf, "{s}/Library/Application Support/maru/web/{s}/profile", .{ home, bundle }) catch null;
}

extern "c" fn CFBundleGetMainBundle() ?*anyopaque;
extern "c" fn CFBundleGetIdentifier(bundle: *anyopaque) ?*anyopaque;
extern "c" fn CFStringGetCString(string: *anyopaque, buffer: [*]u8, size: isize, encoding: u32) u8;

fn bundleIdentifier(buf: []u8) ?[]const u8 {
    const bundle = CFBundleGetMainBundle() orelse return null;
    const id = CFBundleGetIdentifier(bundle) orelse return null;
    if (CFStringGetCString(id, buf.ptr, @intCast(buf.len), 0x0800_0100) == 0) return null; // kCFStringEncodingUTF8
    const s = std.mem.sliceTo(buf, 0);
    // 경로 조각으로 쓰므로 번들 ID 문자(영숫자·점·하이픈)만 받는다.
    for (s) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '-')) return null;
    return if (s.len == 0) null else s;
}

fn mkdirs(path: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len >= buf.len) return false;
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i != path.len and path[i] != '/') continue;
        @memcpy(buf[0..i], path[0..i]);
        buf[i] = 0;
        const z: [*:0]const u8 = @ptrCast(&buf);
        // 프로필과 그 위(maru/web/<번들 ID>)는 소유자 전용 — sidecar 가 프로필 권한을 검사한다(0700).
        if (std.c.mkdir(z, 0o700) != 0 and std.c._errno().* != @backingInt(std.c.E.EXIST)) return false;
    }
    return true;
}

/// sidecar 를 띄우기 시작한다 — 띄우기 전 준비(설치 검사·실행 사본·서명 확인)는 작업 스레드가 하고(`web_osr_prepare` — 메인에서 하면 바쁜 Mac 에서
/// 앱이 멈췄다), 끝나면 `pump` 이 `launch` 로 띄운다. 그동안 보낸 명령은 handshake 전처럼 쥔다(`state` 가 이미 `starting` 이다).
fn start(now_ms: i64) void {
    std.debug.assert(run_copy == null and preparing == null);
    profile_held = false; // 새 sidecar — 첫 browser_created 가 세운다(W10b)
    const source = installDir() orelse return fail(.start_failed);
    var cache_buf: [std.fs.max_path_bytes]u8 = undefined;
    // 준비를 맡기지 못했다(메모리·스레드가 없다) — 설치가 깨진 것이 아니다.
    preparing = web_osr_prepare.start(.{
        .source = source,
        .prefix = install_prefix_buf[0..install_prefix_len],
        .cache_root = install.runCacheRoot(&cache_buf, install.hardenedRuntime()) orelse "",
        .dev = install_len == 0,
    }) orelse return fail(.unverified);
    state = .starting;
    started_ms = now_ms;
}

/// 준비가 끝났는가 — 띄우거나, 거절된 까닭을 남기고 멈춘다.
fn pumpPreparing(gpa: std.mem.Allocator, now_ms: i64) void {
    const handle = preparing orelse return;
    const result = handle.take() orelse return;
    preparing = null;
    const log = std.log.scoped(.web_osr);
    if (now_ms - started_ms >= slow_prepare_ms) log.warn("checking maru-chromium before start took {d} ms", .{now_ms - started_ms});
    switch (result) {
        .ready => |copy| {
            run_copy = copy;
            launch(gpa, now_ms);
        },
        .rejected => |problem| {
            log.warn("maru-chromium install rejected before start: {s}", .{@tagName(problem)});
            stopWith(gpa, rejectedNotice(problem));
        },
        .no_copy => stopWith(gpa, .start_failed),
    }
}

/// 준비를 그만둔다(마지막 탭을 닫음·앱 종료) — 만든 사본도 지워지고, 띄우면 보내려던 명령도 버린다(다음 sidecar 가 닫은 탭을 만들지 않게).
/// `wait_ms` 까지는 멈추기를 기다린다. `state` 는 부른 쪽이 내린다.
fn dropPreparing(wait_ms: u32) void {
    const handle = preparing orelse return;
    preparing = null;
    outbox_pending.clearRetainingCapacity();
    handle.abandon(wait_ms);
}

/// 검사를 마친 사본(개발 판에서 사본을 못 만들었으면 설치 자리)에서 sidecar 를 띄운다. 실패하면 사본을 놓고 쥐던 명령도 버린다(`stopWith` — 사본을 두면
/// 그 세션 내내 사본과 잠금이 남았다, W7a2 적대 검증 2 차).
fn launch(gpa: std.mem.Allocator, now_ms: i64) void {
    const dir = if (run_copy) |*copy| copy.dir() else installDir() orelse return stopWith(gpa, .start_failed);
    var host_buf: [std.fs.max_path_bytes]u8 = undefined;
    const host_path = std.fmt.bufPrint(&host_buf, "{s}/maru-web-host", .{dir}) catch return stopWith(gpa, .start_failed);
    var profile_buf: [std.fs.max_path_bytes]u8 = undefined;
    const profile = profileDir(&profile_buf) orelse return stopWith(gpa, .start_failed);
    if (!mkdirs(profile)) return stopWith(gpa, .start_failed);
    var arg_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    const arg = std.fmt.bufPrint(&arg_buf, "--profile-dir={s}", .{profile}) catch return stopWith(gpa, .start_failed);
    if (receiver == null) receiver = ring_receiver.Receiver.open() catch return stopWith(gpa, .start_failed);
    // W9d② 재검증 9 차(LOW-C·E1): 릴리스 판은 판정자·진단 전용 환경 변수를 sidecar 에 넘기지 않는다(`hostEnv`).
    var env_list: std.ArrayList(?[*:0]const u8) = .empty;
    defer env_list.deinit(gpa);
    const envp = if (install.hardenedRuntime()) hostEnv(gpa, &env_list, std.c.environ) catch return stopWith(gpa, .start_failed) else null;
    const spawned = lsp_process.spawn(gpa, host_path, &.{arg}, dir, envp) catch return stopWith(gpa, .start_failed);
    process = spawned;
    // 새 sidecar 의 pid 만 받는다. pid 버전은 그 첫 알림에서 다시 고정한다(옛 sidecar 의 고정값은 버린다).
    receiver.?.expected_pid = spawned.pid;
    receiver.?.pinned_pid_version = null;
    decoder = .init(.to_maru);
    inbox.clearRetainingCapacity();
    started_ms = now_ms;
    process_generation += 1;
    arc4random_buf(@ptrCast(&hello_nonce), @sizeOf(u64));
    var frame: [ws.wire.max_frame_bytes]u8 = undefined;
    const len = ws.codec.encode(.{ .hello = .{ .instance = @intCast(std.c.getpid()), .nonce = hello_nonce } }, &frame) catch return stopWith(gpa, .start_failed);
    if (!(lsp_process.write(&process.?, gpa, frame[0..len]) catch false)) return crashed(gpa, now_ms);
}

/// 띄우기 전 검사가 거절한 이유를 안내로 — 제어 채널 버전이 다르면 버전 불일치, 확인하지 못했을 뿐이면 그대로 말하고, 그 밖은 시작 실패(다시 설치).
fn rejectedNotice(problem: install.Problem) Notice {
    return switch (problem) {
        .version_mismatch => .version_mismatch,
        .signature_unverified => .unverified,
        else => .start_failed,
    };
}

fn releaseRunCopy(copy: *?install.RunCopy) void {
    if (copy.*) |*c| c.release();
    copy.* = null;
}

fn monotonicNow() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
}

/// 마지막 브라우저가 사라졌다 — shutdown 을 보내고 기다리지 않는다(`reapRetiring` 이 거둔다). 이미 물러나는 옛
/// sidecar 가 있으면 그것은 바로 죽인다(둘을 쌓지 않는다).
fn retire(gpa: std.mem.Allocator, now_ms: i64) void {
    failDevtools(gpa, 0, .sidecar_gone, false); // W9-0b: 남은 것은 닫은 탭의 버린 자리뿐이다 — 내리는 sidecar 는 답하지 않는다
    parked.clearRetainingCapacity(); // W10c: 주차한 것이 남았으면(부른 쪽은 남지 않았을 때만 부른다 — 방어) sidecar 와 함께 끝난다
    web_downloads.sidecarRetired(); // 받던 다운로드는 멈춘다 — 내리는 sidecar 의 알림은 읽지 않는다(W10a 적대 리뷰 1 회차)
    // 내리는 sidecar 에 맡긴 번호(W6f②) — 다음 sidecar 에 다시 맡긴다(안 잊으면 남은 칸 때문에 다시 맡기지 않아, 첫 내림 뒤로 팝업
    // 이어 받기가 앱이 끝날 때까지 꺼졌다 — W6f② 적대 검증).
    forgetReserved();
    dropPreparing(0); // 아직 띄우지 않았다 — 준비만 그만둔다(메인은 기다리지 않는다)
    var p = process orelse {
        state = .off;
        return;
    };
    if (retiring) |*old| {
        lsp_process.kill(old, .KILL);
        lsp_process.reapBlocking(old);
        old.deinit(gpa);
    }
    releaseRunCopy(&retiring_copy);
    var frame: [64]u8 = undefined;
    if (ws.codec.encode(.shutdown, &frame)) |len| {
        _ = lsp_process.write(&p, gpa, frame[0..len]) catch false;
    } else |_| {}
    retiring = p;
    retiring_profile_held = profile_held;
    profile_held = false;
    retiring_since_ms = now_ms;
    retiring_copy = run_copy;
    run_copy = null;
    process = null;
    state = .off;
    outbox_pending.clearRetainingCapacity();
}

fn reapRetiring(gpa: std.mem.Allocator, now_ms: i64) void {
    const p = if (retiring) |*p| p else return;
    _ = lsp_process.flush(p, gpa) catch {};
    if (!lsp_process.reapIfExited(p)) {
        if (now_ms - retiring_since_ms < shutdown_wait_ms) return;
        lsp_process.kill(p, .KILL);
        lsp_process.reapBlocking(p);
    }
    p.deinit(gpa);
    retiring = null;
    // 거뒀다 — 지금 sidecar 가 없으면 그 sidecar 가 받아 둔 것을 비운다(8 회차: 마지막 탭을 닫아 내린 뒤 엔진을 WebKit 으로 돌리면 계속
    // 남았다). 지금 sidecar 가 있으면 그것이 시작하며 이미 비웠다. 플래그는 내린다(다음 sidecar 가 막혀 끝날 때 남의 것을 비우지 않게 — 7 회차).
    if (retiring_profile_held and process == null) clearDownloadStaging(true);
    retiring_profile_held = false;
    releaseRunCopy(&retiring_copy);
}

fn stop(gpa: std.mem.Allocator) void {
    // W9-0b: 앱이 끝난다 — 기다리는 호출을 끝내고 곧바로 알린다(다음 tick 이 없다).
    failDevtools(gpa, 0, .sidecar_gone, false);
    deliverDevtools(gpa);
    devtools_done.clearAndFree(gpa);
    parked.clearRetainingCapacity(); // W10c: 주차한 브라우저도 함께 끝난다(종료 확인이 받는 중인 다운로드 수를 알렸다)
    dropPreparing(prepare_quit_wait_ms); // 만들던 사본을 남기지 않게 잠깐 기다린다
    var p = process orelse {
        releaseRunCopy(&run_copy); // 띄우지 못한 사본이 남았더라도
        state = .off;
        return;
    };
    var frame: [64]u8 = undefined;
    if (ws.codec.encode(.shutdown, &frame)) |len| {
        _ = lsp_process.write(&p, gpa, frame[0..len]) catch false;
        _ = lsp_process.flush(&p, gpa) catch false;
    } else |_| {}
    // sidecar 는 열린 브라우저를 닫고 끝난다(감시견 10 초). 앱이 그만큼 멈추지 않게 짧게만 기다린 뒤 죽인다.
    var waited: i64 = 0;
    while (waited < shutdown_wait_ms and !lsp_process.reapIfExited(&p)) : (waited += 20) sleepMs(20);
    if (waited >= shutdown_wait_ms) {
        lsp_process.kill(&p, .KILL);
        lsp_process.reapBlocking(&p);
    }
    p.deinit(gpa);
    process = null;
    releaseRunCopy(&run_copy);
    state = .off;
    outbox_pending.clearRetainingCapacity();
    forgetReserved(); // 내린 sidecar 에 맡긴 번호(W6f②)
    var it = surfaces.iterator();
    while (it.next()) |entry| entry.value_ptr.created = false;
}

extern "c" fn arc4random_buf(buf: [*]u8, len: usize) void;
extern "c" fn nanosleep(rqtp: *const std.c.timespec, rmtp: ?*std.c.timespec) c_int;

fn sleepMs(ms: i64) void {
    const ts: std.c.timespec = .{ .sec = 0, .nsec = @intCast(ms * std.time.ns_per_ms) };
    _ = nanosleep(&ts, null);
}

fn fail(notice: Notice) void {
    state = .failed;
    latched = notice;
    for (surfaces.values()) |*s| {
        s.stopped_notice_pending = true;
        // W9d② 적대 리뷰 3 회차 B2: 엔진이 다시 뜨지 않는다 — 켜 둔 본문 기록은 돌지 않는다(◉·`recording` 이 꺼지고 상태는 `failed`). 켤 뜻은
        // 남긴다: 엔진을 다시 띄워 브라우저가 만들어지면 새 세션으로 다시 켠다(`browser_created` — 멈춘 기록이 아니다).
        if (s.rec_on) s.rec_status = .failed;
        s.rec_sent = 0;
    }
}

/// W10b: 지금 sidecar 가 프로필을 잡았다(첫 `browser_created` — 초기화·잠금 뒤에만 온다). sidecar 마다 — 한 번 잡았다고
/// 다음 sidecar(같은 프로필의 다른 maru 에 막힌)가 죽을 때 남의 받아 둔 것을 비우지 않게(6 회차). 물러나는 sidecar 는 따로.
var profile_held = false;
var retiring_profile_held = false;

/// W10b: 프로필의 `download-staging`(sidecar 가 결정 전 다운로드를 받아 두는 곳 — `web_sidecar/preferences.zig`)과 `print`(인쇄 창에 띄우지 못한
/// PDF — `web_sidecar/print.zig`)의 파일을 지운다.
/// sidecar 가 없을 때만 부른다(죽었거나 끝났다 — 다시 뜨면 sidecar 도 비운다).
/// W10d: 지난 실행이 받는 중에 죽어 남긴 임시 파일을 지운다 — 이 실행에서 처음 프로필을 잡았을 때 한 번(같은 프로필의 다른 maru 가
/// 받는 중이면 잡지 못해 여기 오지 않는다). 기록은 프로필 안(`maru-download-parts`) — 작업 스레드가 임시 파일을 만들 때마다 적는다.
var parts_swept = false;

fn sweepLeftoverParts() void {
    if (builtin.is_test or parts_swept) return;
    parts_swept = true;
    var profile_buf: [std.fs.max_path_bytes]u8 = undefined;
    const profile = profileDir(&profile_buf) orelse return;
    var path_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/maru-download-parts", .{profile}) catch return;
    web_downloads.setPartJournal(path);
    web_downloads.startSweep(); // 작업 스레드 — 기록에 망·외장 볼륨 경로가 있을 수 있다(W10d 리뷰 1 회차)
}

/// W9c③: 에이전트 업로드의 사본(`<프로필>/upload-staging` — `app_host_abi` 가 만든다)을 지운다 — 이 실행이 **처음** 프로필을 잡을 때 한 번
/// (그 프로필을 잡은 maru 만 사본을 만든다 — Chromium 탭이 그 maru 에만 있다). sidecar 가 다시 떠도 지우지 않는다(그 사이 탭이 살아 있는 실행
/// 중이다). 지난 실행이 남긴 사본은 그 탭과 함께 이미 쓸모가 없다.
var upload_staging_swept = false;

fn sweepUploadStaging() void {
    if (builtin.is_test or upload_staging_swept) return;
    upload_staging_swept = true;
    var profile_buf: [std.fs.max_path_bytes]u8 = undefined;
    const profile = profileDir(&profile_buf) orelse return;
    web_upload_stage.wipeRoot(profile);
}

/// W9c③: 업로드 사본의 뿌리를 둘 곳(프로필 — 0700, 백업에서 빠진다). 프로필을 정하지 못하면 null.
pub fn uploadStagingBase(buf: []u8) ?[]const u8 {
    return profileDir(buf);
}

fn clearDownloadStaging(held: bool) void {
    // 시험은 실제 홈의 프로필을 건드리지 않는다(5 회차). 끝난 sidecar 가 프로필을 잡지 않았으면(잠금에 막혔다 — 같은 프로필의 다른
    // maru 가 받아 두는 중일 수 있다) 비우지 않는다.
    if (builtin.is_test or !held) return;
    var profile_buf: [std.fs.max_path_bytes]u8 = undefined;
    const profile = profileDir(&profile_buf) orelse return;
    var dir_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    for ([_][]const u8{ "download-staging", ws.message.PrintReady.dir_name }) |name| {
        const dir = std.fmt.bufPrintSentinel(&dir_buf, "{s}/{s}", .{ profile, name }, 0) catch return;
        // 순회하며 지우면 항목을 건너뛸 수 있다 — 지운 것이 있으면 몇 번 더 돈다(9 회차).
        var pass: u8 = 0;
        while (pass < 4) : (pass += 1) {
            if (clearDirOnce(dir) == 0) break;
        }
    }
}

fn clearDirOnce(dir: [:0]const u8) usize {
    var removed: usize = 0;
    const handle = std.c.opendir(dir) orelse return 0;
    defer _ = std.c.closedir(handle);
    while (std.c.readdir(handle)) |entry| {
        const name = entry.name[0..@min(entry.namlen, entry.name.len)];
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or entry.type == 4) continue;
        var file_buf: [std.fs.max_path_bytes + 300]u8 = undefined;
        const file = std.fmt.bufPrintSentinel(&file_buf, "{s}/{s}", .{ dir, name }, 0) catch continue;
        if (std.c.unlink(file) == 0) removed += 1;
    }
    return removed;
}

// ── W9-0b: DevTools 호출 ─────────────────────────────────────────────────────────────────────────────────────
// 그 Chromium 탭의 프로세스 안 DevTools 에 메서드 하나를 부르고 결과(JSON)를 받는다 — 에이전트용 브라우저 제어(W9b~)의 바닥.
// 인자는 조각으로 보내고(`devtools_call` + `devtools_call_data`), 결과는 조각으로 모은다(`devtools_result_data` + `devtools_result`).
// 결과는 sidecar 가 보낸 바이트라 공격 입력으로 다룬다 — 크기 상한·알린 크기 대조·JSON 검사를 지나야 `ok`·`cdp_error` 다.

pub const DevtoolsOutcome = enum {
    /// 결과는 CDP 의 `result` 객체.
    ok,
    /// 결과는 CDP 의 `error` 객체(`code`·`message`).
    cdp_error,
    unknown_browser,
    invalid_request,
    too_large,
    detached,
    send_failed,
    busy,
    expired,
    /// sidecar 가 죽었다·다시 떴다.
    sidecar_gone,
    /// 그 탭이 닫혔다(maru 가 닫았다·페이지가 닫았다).
    closed,
    /// `devtools_timeout_ms` 안에 답이 없었다.
    timeout,
    /// sidecar 의 답이 규칙에 맞지 않았다(알린 크기와 받은 양이 다르다·JSON 이 아니다).
    protocol,
    /// 페이지가 JS 대화상자를 띄워 멈췄다 — 그 탭의 호출은 답하지 않는다(W9b③ 적대 리뷰 2 회차). 보냈을 수는 있다.
    dialog,
};

/// 끝나면 메인 스레드에서 한 번 부른다 — 끝난 그 자리(탭 닫기·sidecar 정리·알림 적용 한가운데)가 아니라 그 tick 의 `pump` 끝에서
/// (`deliverDevtools` — 콜백이 탭을 닫거나 새로 불러도 진행 중인 상태 전이를 깨지 않게, W9-0b 적대 리뷰 2 회차). `result` 는 부르는
/// 동안만 유효하다. 앱이 끝날 때는 `sidecar_gone` 으로 곧바로 부른다.
pub const DevtoolsSink = struct {
    ctx: *anyopaque,
    done: *const fn (ctx: *anyopaque, call: u32, outcome: DevtoolsOutcome, result: []const u8) void,
};

const DevtoolsPending = struct {
    surface: u64,
    call: u32,
    /// 이미 끝낸 호출(시한·maru 가 탭을 닫음)이면 null — sidecar 의 답이 올 때까지 자리와 읽기 예산만 쥔다. 늦은 큰 결과가 256 KiB
    /// 예산으로 모든 Chromium 탭을 멈추지 않게, 탭마다 상한이 sidecar 와 어긋나지 않게(W9-0b 적대 리뷰).
    sink: ?DevtoolsSink,
    result: std.ArrayList(u8) = .empty,
    /// 상한을 넘었거나 모으지 못했다 — 끝에서 `too_large`.
    overflow: bool = false,
    /// 끝낼 시각(버린 자리면 그래도 풀 시각).
    deadline_ms: i64,
};

/// control-plane 의 browser op 시한(30 초)과 같다 — sidecar 는 조금 더 길게(`devtools_stale_ms`) 쥐고 `expired` 로 답한다.
pub const devtools_timeout_ms: i64 = 30_000;
/// 버린 자리를 그래도 푸는 시한 — sidecar 는 `devtools_stale_ms` 안에 답한다(어기면 규칙 위반이지만 자리를 영영 쥐지 않게).
const devtools_abandon_ms: i64 = 2 * ws.message.devtools_stale_ms;
var devtools_pending: [ws.message.max_devtools_calls]?DevtoolsPending = @splat(null);
var next_devtools_call: u32 = 0;

const DevtoolsDone = struct {
    sink: DevtoolsSink,
    call: u32,
    outcome: DevtoolsOutcome,
    /// `ok`·`cdp_error` 의 결과(소유 — 부른 뒤 놓는다).
    result: std.ArrayList(u8),
};
/// 끝났지만 아직 알리지 않은 호출. 자리는 호출을 받을 때 잡는다(`devtoolsCall`) — 끝낼 때 메모리가 모자라 알림을 잃지 않게.
var devtools_done: std.ArrayList(DevtoolsDone) = .empty;

pub const DevtoolsCallError = error{ NotReady, Busy, InvalidMethod, InvalidParams, OutOfMemory, DialogShowing };

fn devtoolsPending() bool {
    for (devtools_pending) |p| if (p != null) return true;
    return false;
}

fn devtoolsUsedSlots() usize {
    var n: usize = 0;
    for (devtools_pending) |p| if (p != null) {
        n += 1;
    };
    return n;
}

fn devtoolsFind(surface: u64, call: u32) ?usize {
    for (devtools_pending, 0..) |p, i| if (p) |v| if (v.surface == surface and v.call == call) return i;
    return null;
}

/// JSON 객체 하나인가(인자·결과 검사 — sidecar 는 인자를 그대로 이어 붙여 CDP 메시지를 만든다).
fn isJsonObject(gpa: std.mem.Allocator, bytes: []const u8) bool {
    const first = std.mem.trimStart(u8, bytes, " \t\r\n");
    if (first.len == 0 or first[0] != '{') return false;
    return std.json.validate(gpa, bytes) catch false;
}

/// 그 탭의 DevTools 에 `method` 를 부른다. `params` 는 JSON 객체(빈 것 = 인자 없음). 돌려준 번호로 `sink.done` 이 한 번 온다
/// (곧바로 실패하면 오지 않고 오류를 돌려준다). 브라우저가 아직 없으면(한 번도 배치되지 않은 탭·sidecar 가 뜨는 중) `NotReady`,
/// 그 탭이나 전체가 상한이면 `Busy`(끝낸 호출도 sidecar 가 답할 때까지 센다).
pub fn devtoolsCall(gpa: std.mem.Allocator, surface_id: u64, method: []const u8, params: []const u8, sink: DevtoolsSink) DevtoolsCallError!u32 {
    return devtoolsCallIn(gpa, surface_id, "", method, params, sink);
}

/// `devtoolsCall` 와 같되 그 frame 의 세션으로(wire 30 — 사용자 결정 2026-11-20: 다른 사이트 iframe 의 칸; sidecar 가 그 세션을 붙인다). 빈 글이면 root.
pub fn devtoolsCallIn(gpa: std.mem.Allocator, surface_id: u64, frame: []const u8, method: []const u8, params: []const u8, sink: DevtoolsSink) DevtoolsCallError!u32 {
    ws.fields.checkDevtoolsMethod(method) catch return error.InvalidMethod;
    ws.fields.checkDevtoolsFrame(frame) catch return error.InvalidParams;
    if (params.len > ws.message.max_devtools_params_bytes) return error.InvalidParams;
    if (params.len != 0 and (!isJsonObject(gpa, params) or !ws.fields.jsonDepthWithin(params, ws.message.max_devtools_params_depth))) return error.InvalidParams;
    const s = surfaces.getPtr(surface_id) orelse return error.NotReady;
    if (!s.created or state == .off or state == .failed) return error.NotReady;
    // 페이지가 JS 대화상자로 멈췄다 — 보내면 답이 없다(사용자가 그 탭에서 답해야 한다, W9b③ 적대 리뷰 2 회차). 떼기는 보낸다(3 회차),
    // 묶음 놓기는 대화상자가 사라진 뒤로 미룬다(3 회차 — 버리면 묶음이 이동 전까지 남았다). 부른 쪽에는 그대로 DialogShowing.
    // W9a 적대 리뷰 4 회차: 팝업 가족의 **다른** 탭이 대화상자를 띄웠으면 이 탭의 스크립트는 다른 렌더러에서 돈다 — 멈추기는 보낸다.
    const terminate_ok = std.mem.eql(u8, method, "Runtime.terminateExecution") and !dialogPausesScript(surface_id);
    if (jsDialogShowing(surface_id) and !terminate_ok and !sendsDuringDialog(gpa, method, params)) {
        if (std.mem.eql(u8, method, "Runtime.releaseObjectGroup")) deferCallIn(gpa, s, frame, .release_object_group, params); // 그 세션의 묶음(root 로 미루면 frame 세션 묶음이 남았다 — 9 회차)
        return error.DialogShowing;
    }
    var of_surface: usize = 0;
    for (devtools_pending) |p| if (p) |v| if (v.surface == surface_id) {
        of_surface += 1;
    };
    if (of_surface >= ws.message.max_devtools_calls_per_browser) return error.Busy;
    const slot = for (&devtools_pending) |*p| {
        if (p.* == null) break p;
    } else return error.Busy;
    // 끝날 때의 알림 자리 — 알리지 않은 것 + 기다리는 것 + 이 호출.
    devtools_done.ensureTotalCapacity(gpa, devtools_done.items.len + devtoolsUsedSlots() + 1) catch return error.OutOfMemory;
    var call = next_devtools_call;
    while (true) {
        call +%= 1;
        if (call != 0 and devtoolsFind(surface_id, call) == null) break;
    }
    next_devtools_call = call;
    slot.* = .{ .surface = surface_id, .call = call, .sink = sink, .deadline_ms = monotonicNow() + devtools_timeout_ms };
    send(gpa, .{ .devtools_call = .{ .browser = surface_id, .call = call, .method = method, .params_size = @intCast(params.len), .frame = frame } });
    var off: usize = 0;
    while (off < params.len) {
        const n = @min(ws.message.devtools_chunk_bytes, params.len - off);
        send(gpa, .{ .devtools_call_data = .{ .browser = surface_id, .call = call, .bytes = params[off..][0..n] } });
        off += n;
    }
    return call;
}

/// 숨은 탭을 깨우는 작은 스크린샷(W9b②-3 — 사용자 결정 A). 숨긴 OSR 탭은 프레임을 그리지 않아 `Accessibility.queryAXTree` 가 답하지
/// 않고(실측 40 초+ — 보이게 하면 그때 답한다), `mouseMoved` 는 5 초 걸리고, rAF·애니메이션으로 나타나는 요소가 생기지 않는다. 주 호출
/// **바로 뒤에** 1×1 스크린샷을 보내면 프레임 하나를 강제해 풀린다(실측: 숨은 탭 5 천 요소 질의 0.16 초, 0–300 ms 뒤에 숨겨도 240/240,
/// 순서가 바뀌어 10–30 ms 넘게 먼저 가면 매달린다). Chromium 내부 동작에 기댄다 — 판정자(`devtools_check`)가 CEF 를 올릴 때 본다.
/// wire 상수(kick 시한 — app_host_abi 의 재시도 상한 검사가 본다).
pub const ws_message = ws.message;
/// wire 의 주소 상한(`web_cdp_page.max_url_bytes` 와 같아야 한다 — `app_host_abi` 가 컴파일 때 본다).
pub const max_url_bytes = ws.wire.max_url_bytes;
pub const kick_method = ws.message.devtools_kick_method;
pub const kick_params = ws.message.devtools_kick_params;

/// `devtoolsCall` 과 같되(`.none` 이면 그것 그대로) 바로 뒤에 kick 을 함께 보낸다 — 그 탭과 전체에 두 자리가 다 비어 있을 때만. 없으면
/// `.required` 는 `Busy`(주 호출도 보내지 않는다: kick 없이 간 질의가 숨은 탭에서 30 초 매달리지 않게), `.best_effort` 는 주 호출만 보낸다(kick 없이도
/// 답하는 호출 — 적대 리뷰 3 회차). kick 은 처음부터 버린 자리다(답을 기다리지 않고 알리지 않는다 — 주 호출의 op 이 끝난 뒤에 와도
/// 된다). 이동하는 순간에 보낸 kick 은 답이 오지 않을 수 있다 — sidecar 가 `devtools_kick_stale_ms` 에 `expired` 로 놓아 자리가 풀린다.
/// 보이는 탭의 비용은 GPU 약 3 ms·페이지 멈춤 0(실측).
pub fn devtoolsCallKick(gpa: std.mem.Allocator, surface_id: u64, method: []const u8, params: []const u8, sink: DevtoolsSink, kick_kind: Kick) DevtoolsCallError!u32 {
    return devtoolsCallKickIn(gpa, surface_id, "", method, params, sink, kick_kind);
}

/// `devtoolsCallKick` 와 같되 frame 세션으로(wire 30). frame 호출은 kick 을 싣지 않는다(업로드의 차례는 kick 을 쓰지 않는다 — 주 호출만).
pub fn devtoolsCallKickIn(gpa: std.mem.Allocator, surface_id: u64, frame: []const u8, method: []const u8, params: []const u8, sink: DevtoolsSink, kick_kind: Kick) DevtoolsCallError!u32 {
    if (frame.len > 0) return devtoolsCallIn(gpa, surface_id, frame, method, params, sink);
    if (kick_kind == .none) return devtoolsCall(gpa, surface_id, method, params, sink);
    const s = surfaces.getPtr(surface_id) orelse return error.NotReady;
    if (!s.created or state == .off or state == .failed) return error.NotReady;
    var of_surface: usize = 0;
    for (devtools_pending) |p| if (p) |v| if (v.surface == surface_id) {
        of_surface += 1;
    };
    if (of_surface + 2 > ws.message.max_devtools_calls_per_browser or devtoolsUsedSlots() + 2 > ws.message.max_devtools_calls) {
        if (kick_kind.optional()) return devtoolsCall(gpa, surface_id, method, params, sink);
        return error.Busy;
    }
    // W9a②: 둘째 자리는 비워 둔다(terminate 몫) — kick 없이 주 호출만.
    if (kick_kind == .reserve) return devtoolsCall(gpa, surface_id, method, params, sink);
    const call = try devtoolsCall(gpa, surface_id, method, params, sink);
    // 자리는 위에서 셌다 — 이 둘째 자리는 남아 있다.
    const slot = for (&devtools_pending) |*p| {
        if (p.* == null) break p;
    } else unreachable;
    var kick = next_devtools_call;
    while (true) {
        kick +%= 1;
        if (kick != 0 and devtoolsFind(surface_id, kick) == null) break;
    }
    next_devtools_call = kick;
    slot.* = .{ .surface = surface_id, .call = kick, .sink = null, .deadline_ms = monotonicNow() + devtools_abandon_ms };
    send(gpa, .{ .devtools_call = .{ .browser = surface_id, .call = kick, .method = kick_method, .params_size = @intCast(kick_params.len) } });
    send(gpa, .{ .devtools_call_data = .{ .browser = surface_id, .call = kick, .bytes = kick_params } });
    return call;
}

/// 그 자리의 호출을 끝내 알림 줄에 넣는다 — 자리를 비우거나(`keep` 거짓) 버린 자리로 바꾼다(`keep` — sidecar 의 답을 기다린다).
/// 이미 버린 자리면 알리지 않고 비우기만 한다(`keep` 이면 그대로). 콜백은 여기서 부르지 않는다(`deliverDevtools`).
fn devtoolsFinish(gpa: std.mem.Allocator, index: usize, outcome: DevtoolsOutcome, keep: bool, now_ms: i64) void {
    const p = if (devtools_pending[index]) |*v| v else return;
    const sink = p.sink orelse {
        if (!keep) {
            p.result.deinit(gpa);
            devtools_pending[index] = null;
        }
        return;
    };
    const call = p.call;
    var result = p.result;
    if (keep) {
        p.* = .{ .surface = p.surface, .call = p.call, .sink = null, .deadline_ms = now_ms + devtools_abandon_ms };
    } else {
        devtools_pending[index] = null;
    }
    if (outcome != .ok and outcome != .cdp_error) result.clearAndFree(gpa);
    // 자리는 `devtoolsCall` 이 잡아 두었다(알리지 않은 것 + 기다리는 것).
    devtools_done.appendAssumeCapacity(.{ .sink = sink, .call = call, .outcome = outcome, .result = result });
}

/// 끝난 호출을 알린다(`pump` 끝 — 콜백이 탭을 닫거나 새로 불러도 된다. 그 사이 끝난 것도 이어서 알린다).
fn deliverDevtools(gpa: std.mem.Allocator) void {
    while (devtools_done.items.len > 0) {
        var d = devtools_done.orderedRemove(0);
        defer d.result.deinit(gpa);
        d.sink.done(d.sink.ctx, d.call, d.outcome, d.result.items);
    }
}

fn devtoolsData(gpa: std.mem.Allocator, v: ws.message.DevtoolsData) void {
    // 모르는 호출(이미 비운 자리)의 늦은 조각은 버린다. 버린 자리는 모으지 않는다.
    const i = devtoolsFind(v.browser, v.call) orelse return;
    const p = &devtools_pending[i].?;
    if (p.sink == null or p.overflow) return;
    if (p.result.items.len + v.bytes.len > ws.message.max_devtools_result_bytes) {
        p.overflow = true;
        p.result.clearAndFree(gpa);
        return;
    }
    p.result.appendSlice(gpa, v.bytes) catch {
        p.overflow = true;
        p.result.clearAndFree(gpa);
    };
}

/// 짝 없는 UTF-16 서로게이트 이스케이프(`\uD83D` 하나만)를 `\uFFFD` 로 바꾼다(같은 길이 — 제자리). Chromium 의 DevTools JSON 은
/// 페이지 글의 짝 없는 서로게이트를 그대로 싣는데(실측 — 이모지를 잘못 자른 글의 접근성 트리), Zig 의 JSON 검사는 그것을 문법
/// 오류로 거부해 그 페이지의 snapshot 이 통째로 실패했다(W9b①b-1 적대 리뷰 2 회차). 문자열 밖의 `\` 는 JSON 에 없다.
fn sanitizeLoneSurrogates(bytes: []u8) void {
    var i: usize = 0;
    while (i + 1 < bytes.len) {
        if (bytes[i] != '\\') {
            i += 1;
            continue;
        }
        if (bytes[i + 1] != 'u' or i + 6 > bytes.len) {
            i += 2; // 다른 이스케이프(`\\`·`\"` 등) — 다음 바이트를 건너뛴다
            continue;
        }
        const unit = std.fmt.parseInt(u16, bytes[i + 2 .. i + 6], 16) catch {
            i += 2;
            continue;
        };
        const is_high = unit >= 0xD800 and unit <= 0xDBFF;
        const is_low = unit >= 0xDC00 and unit <= 0xDFFF;
        if (is_high and i + 12 <= bytes.len and bytes[i + 6] == '\\' and bytes[i + 7] == 'u') {
            const next = std.fmt.parseInt(u16, bytes[i + 8 .. i + 12], 16) catch 0;
            if (next >= 0xDC00 and next <= 0xDFFF) {
                i += 12; // 짝이 맞는 쌍
                continue;
            }
        }
        if (is_high or is_low) @memcpy(bytes[i + 2 .. i + 6], "FFFD");
        i += 6;
    }
}

test "짝 없는 서로게이트 이스케이프만 FFFD 로 — 짝 맞는 쌍·다른 이스케이프는 그대로, 결과는 JSON 검사를 지난다" {
    var buf = "{\"a\":\"x\\ud83dy\",\"b\":\"\\ud83d\\ude00\",\"c\":\"\\\\ud800\",\"d\":\"\\udc00\"}".*;
    try std.testing.expect(!(try std.json.validate(std.testing.allocator, &buf)));
    sanitizeLoneSurrogates(&buf);
    try std.testing.expectEqualStrings("{\"a\":\"x\\uFFFDy\",\"b\":\"\\ud83d\\ude00\",\"c\":\"\\\\ud800\",\"d\":\"\\uFFFD\"}", &buf);
    try std.testing.expect(try std.json.validate(std.testing.allocator, &buf));
}

fn devtoolsResult(gpa: std.mem.Allocator, v: ws.message.DevtoolsResult) void {
    const i = devtoolsFind(v.browser, v.call) orelse return;
    const p = &devtools_pending[i].?;
    sanitizeLoneSurrogates(p.result.items);
    const outcome: DevtoolsOutcome = switch (v.status) {
        .ok, .cdp_error => blk: {
            if (p.overflow) break :blk .too_large;
            if (p.result.items.len != v.size or !isJsonObject(gpa, p.result.items)) break :blk .protocol;
            break :blk if (v.status == .ok) .ok else .cdp_error;
        },
        .unknown_browser => .unknown_browser,
        .invalid_request => .invalid_request,
        .too_large => .too_large,
        .detached => .detached,
        .send_failed => .send_failed,
        .busy => .busy,
        .expired => .expired,
    };
    devtoolsFinish(gpa, i, outcome, false, 0); // 버린 자리면 콜백 없이 푼다
}

/// 그 탭(0 이면 모든 탭)의 호출을 끝낸다. 자리마다 **지금** 값을 다시 읽는다(처음엔 콜백을 여기서 불러, 콜백이 탭을 닫으면 배열
/// 복사본을 돌던 루프가 비운 자리를 다시 풀었다 — W9-0b 적대 리뷰 1 회차. 지금은 콜백을 미루지만 읽기 규칙은 그대로 둔다).
fn failDevtools(gpa: std.mem.Allocator, surface: u64, outcome: DevtoolsOutcome, keep: bool) void {
    const now_ms = monotonicNow();
    for (0..devtools_pending.len) |i| {
        const v = devtools_pending[i] orelse continue;
        if (surface != 0 and v.surface != surface) continue;
        if (keep and v.sink == null) continue;
        devtoolsFinish(gpa, i, outcome, keep, now_ms);
    }
}

fn expireDevtools(gpa: std.mem.Allocator, now_ms: i64) void {
    for (0..devtools_pending.len) |i| {
        const v = devtools_pending[i] orelse continue;
        if (now_ms < v.deadline_ms) continue;
        // 기다리던 호출은 시한으로 끝내고 sidecar 의 답을 기다린다. 버린 자리가 그래도 남았으면 푼다.
        devtoolsFinish(gpa, i, .timeout, v.sink != null, now_ms);
    }
}

/// 죽은 sidecar 가 쥐던 것을 버린다. 대화상자 콜백은 사라졌다 — 기다리던 요청을 버린다(떠 있는 창은 그 창이 닫는다). 알림
/// 번호도 새 sidecar 에서 다시 매겨지므로 아직 내보내지 않은 알림과 누를 수 있던 기록을 지운다(옛 번호가 새 알림을 누르지
/// 않게 — 적대 검증).
fn forgetSidecar(gpa: std.mem.Allocator) void {
    // 붙어 있던 DevTools 는 되살리지 않는다 — 죽은 sidecar 의 세션이었다(사람이 다시 연다).
    var i: usize = surfaces.count();
    while (i > 0) {
        i -= 1;
        if (i < surfaces.count() and surfaces.values()[i].devtools_of != 0) devtoolsGone(gpa, surfaces.keys()[i]); // 화면을 놓으면 그 틀도 빠진다
    }
    for (surfaces.values()) |*s| {
        s.nav_uncommitted = false; // 그 이동은 새 sidecar 에서 다시 시작한다(그때 다시 알린다)
        s.dead_page = .none; // 새 sidecar 가 그 주소를 다시 연다
        dropDialogs(gpa, s);
        dropPrints(s);
        dropDeferredCalls(gpa, s); // 그 렌더러의 묶음은 함께 사라졌다
        dropNotes(gpa, s);
        setTooltip(gpa, s, ""); // 죽은 sidecar 의 툴팁은 끝났다(W6b)
        dropDatalist(gpa, s); // 제안 목록도 — 고르기를 받을 문서가 없다(W6m②)
        dropContextMenu(gpa, s); // 그 메뉴의 콜백도 사라졌다 — 답하지 않는다(W6c②)
        dropPopup(s); // 닫힘 알림은 오지 않는다 — 다시 뜬 sidecar 의 브라우저에 옛 팝업이 남지 않게. 새 sidecar 는 세대를 1 부터 세므로 옛 링도 놓는다
        forgetDrag(s); // 새 sidecar 는 그 끌기를 모른다 — enter 없이 drop 을 보내지 않게(W6d①)
        dropDragOut(gpa, s); // 페이지 끌기도 — 답할 곳이 없다(W6d②)
        failFileFetch(s.record.surface_id); // 청한 파일 내용도 오지 않는다(W6d③)
        // W9d② 적대 리뷰 3 회차 B2: 받던 본문의 끝은 오지 않는다 — 곧 `detached` 로 끝내고 바이트를 놓는다(다시 뜨지 않아도).
        s.network.abandonBodies(gpa, &net_budget);
        // W9d④: 새 sidecar 는 가짜 본문을 모른다 — 브라우저가 다시 만들어지면 새 번호로 처음부터 보낸다(창도 처음으로 — 아래 `mock_pump.reset`).
        s.mock.sent_gen = 0;
        s.mock.acked_gen = 0;
        // 물은 닫기(W6j) — 답할 곳이 없다. 사용자는 닫기를 골랐다(떠나기 확인도 함께 사라졌다) — 창이 닫는다. 에이전트가 물은 닫기는 아니다 —
        // 떠나기 확인은 사용자가 그 탭에서 정한다(결정 ③): 탭을 남기고 에이전트에게는 「kept open」(W9b③ 적대 리뷰 5 회차).
        if (s.close_ask == .asking or s.close_ask == .asked) {
            s.close_ask = if (s.close_ask_agent) .none else .closed;
            s.close_ask_agent = false;
        }
    }
    failDevtools(gpa, 0, .sidecar_gone, false); // W9-0b: 답은 오지 않는다 — 버린 자리도 푼다(알림은 pump 끝에)
    traceTabGone(gpa, 0, "sidecar_restarted"); // W9e②: trace 는 sidecar 와 함께 사라졌다
    mock_pump.reset(); // W9d④: 새 관 — 옛 상자의 바이트는 없다
    forgetReserved(); // 맡긴 번호도 새 sidecar 는 모른다(W6f②) — 붙은 팝업은 새 sidecar 에서 보통 탭으로 되살아난다
    parked.clearRetainingCapacity(); // W10c: 주차한 브라우저도 sidecar 와 함께 사라졌다(다시 만들지 않는다 — 탭이 없다)
    web_downloads.sidecarLost(); // 받던 다운로드는 끝났다(W10a) — 임시 파일을 지우고 새 sidecar 의 번호와 섞이지 않게
    clearDownloadStaging(profile_held); // W10b: 죽은 sidecar 가 결정 전에 받아 둔 것(다시 뜨지 않으면 다음 실행까지 남았다 — 4 회차)
    profile_held = false;
    shown_notes = @as([shown_notes.len]?ShownNote, @splat(null));
}

/// sidecar 가 죽었다 — 예산 안이면 다시 띄워 살아 있던 브라우저를 되살린다.
fn crashed(gpa: std.mem.Allocator, now_ms: i64) void {
    if (process) |*p| {
        // 채널이 끝났어도 프로세스는 아직 살아 있을 수 있다 — 끝내고 거둔다(안 거두면 좀비로 남는다 — W7a1 적대 검증 5 차).
        if (!lsp_process.reapIfExited(p)) {
            lsp_process.kill(p, .KILL);
            lsp_process.reapBlocking(p);
        }
        p.deinit(gpa);
    }
    process = null;
    state = .off;
    outbox_pending.clearRetainingCapacity();
    failures[failure_head] = now_ms;
    failure_head = (failure_head + 1) % restart_budget;
    var recent: usize = 0;
    for (failures) |at| {
        const t = at orelse continue;
        if (now_ms - t < restart_window_ms) recent += 1;
    }
    // 거듭 죽었으면 사본도 버린다 — 사본이 상해 그랬다면 다음 실행이 새 사본으로 낫는다(남겨 두면 다시 켜도 낫지 않는다).
    if (recent >= restart_budget) if (run_copy) |*c| {
        c.discard();
        run_copy = null;
    };
    releaseRunCopy(&run_copy);
    forgetSidecar(gpa);
    if (recent >= restart_budget) return fail(.crashed_repeatedly);
    if (surfaces.count() == 0) return;
    // 모든 브라우저를 처음부터 다시 만든다(기록을 「안 만들어짐」으로 돌리고 create 를 다시 보낸다).
    start(now_ms);
    var it = surfaces.iterator();
    while (it.next()) |entry| {
        const s = entry.value_ptr;
        s.created = false;
        sendCommand(gpa, .{ .create = .{ .browser = entry.key_ptr.*, .size = s.record.size, .hidden = s.record.hidden } });
    }
}

/// 받는 port 에 쌓인 링 알림을 모두 받아 그 브라우저의 View 에 넘긴다. 모르는 브라우저의 링은 바로 놓는다.
fn receiveRings() void {
    const r = if (receiver) |*r| r else return;
    var budget: usize = 64; // 한 tick 에 받는 상한 — 누가 넘치게 넣어도 tick 이 붙잡히지 않게
    while (budget > 0) : (budget -= 1) {
        const received = (r.receive(0) catch return) orelse return;
        switch (received) {
            .rejected => rejected_rings += 1,
            .ring => |ring| {
                const app_ring: AppRing = .{ .generation = ring.generation, .control = @ptrFromInt(ring.control_address), .width = ring.width, .height = ring.height, .ring = ring };
                const s = surfaces.getPtr(ring.browser) orelse {
                    // 맡긴 번호의 팝업 링이 `popup_created` 보다 먼저 왔다(W6f②) — 쥐어 둔다(다시 알려지지 않는다).
                    if (!ring.popup) if (reservedIndex(ring.browser)) |i| {
                        if (popup_reserved[i].ring) |old| old.release();
                        popup_reserved[i].ring = app_ring;
                        continue;
                    };
                    app_ring.release();
                    continue;
                };
                // 팝업 위젯의 링(W6a②)은 따로 고른다. 닫혀 있어도 받아 둔다 — 링(mach)이 보임 알림(파이프)보다 먼저 올 수 있고,
                // 옛 팝업의 늦은 링은 그릴 때 첫 세대로 거른다(`popupFront`).
                const view = if (ring.popup) &s.popup_view else &s.view;
                if (view.adopt(app_ring)) |never_drawn| never_drawn.release();
            },
        }
    }
}

fn sendCommand(gpa: std.mem.Allocator, command: plan.Command) void {
    switch (command) {
        .create => |c| send(gpa, .{ .create_browser = .{ .browser = c.browser, .size = c.size, .hidden = c.hidden, .url = "about:blank" } }),
        .resize => |c| send(gpa, .{ .resize = .{ .browser = c.browser, .size = c.size } }),
        .set_hidden => |c| {
            traceHiddenChanged(c.browser, c.value);
            send(gpa, .{ .set_hidden = .{ .browser = c.browser, .value = c.value } });
        },
    }
}

/// W9e② A6-1: 기록 중(또는 시작 중)인 탭이 숨으면 결과의 `hidden` 과 경고에 싣는다 — 전에는 시작 때 값만 실어 숨은 채 잰 trace 가 「보이는
/// 탭」 결과로 나왔다(sidecar 는 같은 `set_hidden` 으로 그때 focus 흉내를 켠다 — 사용자 결정 5 「측정하는 동안」).
fn traceHiddenChanged(surface_id: u64, hidden: bool) void {
    const r = trace_run orelse return;
    if (!hidden or r.surface != surface_id or r.hidden) return;
    if (r.phase != .starting and r.phase != .recording) return;
    r.hidden = true;
    r.hidden_during = true;
}

/// 보낸다 — handshake 전이면 쥐었다가 hello_ack 에 보낸다.
/// 다운로드(W10a — `web_downloads`)가 sidecar 로 보낸다.
pub fn sendToSidecar(gpa: std.mem.Allocator, message: Message) void {
    send(gpa, message);
}

/// 이 탭에 `window_ms` 안에 사용자 입력(누름·키·조합·편집 명령·메뉴 답·끌어 놓기)을 보냈고 그 뒤로 주 프레임에 새 문서가 오지 않았는가
/// (W10a — 사용자 동작으로 시작한 다운로드). 첨부 응답은 문서를 커밋하지 않아 「눌러서 받기」는 그대로다. 교차 출처 iframe 이 위 문서의
/// 누름으로 시작한 다운로드는 가르지 못한다(문서마다의 사용자 활성화는 Chromium 안에 있다).
pub fn recentUserInput(surface_id: u64, window_ms: i64, now_ms: i64) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    return download_rule.gestureLive(@max(s.last_user_input_ms, s.download_gesture_ms), s.last_nav_ms, now_ms, window_ms);
}

/// 이 탭에 `window_ms` 안에 **에이전트가** 움직이는 op 를 보냈고(또는 연 탭에서 물려받았고) 그 뒤로 주 프레임에 새 문서가 오지 않았는가
/// (2026-11-17 — 사용자 결정 「실행 파일 다운로드 보류 없애기」: 에이전트가 몬 다운로드는 실행 파일이어도 보류하지 않는다). 규칙은 사람의
/// `recentUserInput` 과 같다(`web_osr_download.gestureLive`) — 에이전트가 연 다른 문서가 몇 초 뒤 스스로 받는 것은 그 동작의 다운로드가 아니다.
pub fn recentAgentInput(surface_id: u64, window_ms: i64, now_ms: i64) bool {
    const s = surfaces.getPtr(surface_id) orelse return false;
    return download_rule.gestureLive(@max(s.agent_input_ms, s.agent_download_ms), s.last_nav_ms, now_ms, window_ms);
}

/// 시험 전용(W9e② v20c N3): 마지막으로 보낸 대화상자·파일·권한 답의 `user` — app_session 의 sheet 진입(`osrDialogReply` 등)이 답을 사람의 것으로
/// 싣는지 본다(sidecar 가 없는 시험에서 보낸 frame 은 버려진다).
pub var test_last_reply_user: ?bool = null;

fn send(gpa: std.mem.Allocator, message: Message) void {
    _ = trySend(gpa, message);
}

/// 보낸다 — 만든 값이 codec 규칙을 어겨 frame 을 만들지 못했으면 거짓(보내지 않았다). 엔진이 내려가 있어 버린 것은 참이다(다시 뜨면
/// `browser_created` 가 지금 상태를 다시 보낸다).
fn trySend(gpa: std.mem.Allocator, message: Message) bool {
    if (builtin.is_test) switch (message) {
        .dialog_reply => |v| test_last_reply_user = v.user,
        .file_dialog_reply => |v| test_last_reply_user = v.user,
        .permission_reply => |v| test_last_reply_user = v.user,
        else => {},
    };
    var frame: [ws.wire.max_frame_bytes]u8 = undefined;
    const len = ws.codec.encode(message, &frame) catch return false; // maru 가 만든 값이 codec 규칙을 어기면 보내지 않는다
    switch (state) {
        .starting => outbox_pending.appendSlice(gpa, frame[0..len]) catch {},
        .running => if (process) |*p| {
            _ = lsp_process.write(p, gpa, frame[0..len]) catch false;
        } else if (builtin.is_test and test_record_sends) outbox_pending.appendSlice(gpa, frame[0..len]) catch {},
        .off, .failed => return true, // 엔진이 내려가 버린 것 — 다시 뜨면 `browser_created` 가 지금 상태를 보낸다(사람 입력의 풂도 하지 않는다)
    }
    // W9e② 12 회차: 사람이 그 탭을 건드리는 메시지(sidecar 가 그것으로 조건을 푼다 — `human_use.touchOf`)면 maru 의 설정에서도 곧 푼다 — sidecar 가
    // 풀고 그 알림을 maru 가 읽기 전에 죽어도 다시 뜬 sidecar 에 옛 조건을 재생하지 않게. 그 입력 뒤에 무리를 뺀 상태를 보낸다(차례 그대로).
    if (ws.human_use.touchOf(message)) |b| {
        if (surfaces.getPtr(b)) |s| if (s.emu.releaseByHuman()) {
            s.cond_notice_pending = true;
            s.emu_redraw = true;
            sendEmulation(gpa, b, s);
        };
        // W9e② v20c N4: 같은 팝업 가족(그 탭을 연 탭·그 탭이 연 탭 — 렌더러 프로세스를 함께 쓴다)의 CPU 조건도 푼다. CPU 는 프로세스 전체에 걸려
        // 에이전트 탭의 조건이 그 팝업을 몰기 시작한 사람도 느리게 했다(sidecar 도 같은 판단으로 푼다 — `emulation.humanInput`). 네트워크 조건은 그
        // 탭의 요청만이라 그대로 둔다.
        const family = popupFamily(b);
        for (surfaces.keys(), surfaces.values()) |id, *o| {
            if (id == b or popupFamily(id) != family or !o.emu.releaseCpuByHuman()) continue;
            o.cond_notice_pending = true;
            o.emu_redraw = true;
            sendEmulation(gpa, id, o);
        }
    }
    return true;
}

/// 받은 바이트를 decoder 에 넣고 frame 을 적용한다. decoder 는 가장 큰 frame 하나만큼만 받으므로(W1a) frame 을 비우며
/// 조금씩 넣는다. 적용 중 채널이 끝나거나 다시 띄워지면(`process_generation`) 곧바로 멈춘다 — 그때 inbox 는 비워졌다.
fn drainInbox(gpa: std.mem.Allocator, now_ms: i64) void {
    const generation = process_generation;
    var consumed: usize = 0;
    while (true) {
        while (decoder.next() catch |err| return decodeFailed(gpa, now_ms, err)) |message| {
            apply(gpa, message, now_ms);
            if (process == null or process_generation != generation) return;
        }
        if (consumed == inbox.items.len) break;
        const fed = decoder.feed(inbox.items[consumed..]) catch |err| return decodeFailed(gpa, now_ms, err);
        if (fed == 0) return protocolBroken(gpa, now_ms); // frame 을 비웠는데 한 바이트도 못 넣는다 — 불변식이 깨졌다
        consumed += fed;
    }
    inbox.clearRetainingCapacity();
}

/// 받은 바이트가 frame 으로 풀리지 않는다. handshake 중에 버전이 다르면(따로 설치된 `maru-chromium` 이 이 maru 와 다른
/// 제어 채널 버전 — `wire.version`) 다시 띄워도 같으므로 멈추고 안내한다. 그 밖은 규칙 위반이라 죽인다.
fn decodeFailed(gpa: std.mem.Allocator, now_ms: i64, err: ws.wire.Error) void {
    if (err == error.UnsupportedVersion and state == .starting) return stopWith(gpa, .version_mismatch);
    protocolBroken(gpa, now_ms);
}

/// 다시 띄워도 같은 실패 — sidecar 를 끝내고 멈춘 뒤 안내한다. handshake 전에 쥔 명령도, 죽은 sidecar 가 쥐던 대화상자·알림
/// 기록도 버린다(보낼 곳·답할 곳이 없다 — 크래시 경로와 같게, W7a1 7 차 적대 검증).
fn stopWith(gpa: std.mem.Allocator, notice: Notice) void {
    if (process) |*p| {
        lsp_process.kill(p, .KILL);
        lsp_process.reapBlocking(p);
        p.deinit(gpa);
    }
    process = null;
    releaseRunCopy(&run_copy);
    outbox_pending.clearRetainingCapacity();
    forgetSidecar(gpa);
    fail(notice);
}

fn protocolBroken(gpa: std.mem.Allocator, now_ms: i64) void {
    if (process) |*p| lsp_process.kill(p, .KILL);
    crashed(gpa, now_ms);
}

fn apply(gpa: std.mem.Allocator, message: Message, now_ms: i64) void {
    switch (message) {
        .hello_ack => |ack| {
            if (state != .starting or ack.nonce != hello_nonce) return protocolBroken(gpa, now_ms);
            state = .running;
            // 받는 port 이름과 토큰은 제어 채널로만 건넨다(C3). 브라우저 생성보다 먼저 — 첫 그리기부터 링을 알린다.
            if (receiver) |*r| send(gpa, .{ .frame_channel = .{ .service = r.serviceName(), .token = r.token } });
            if (process) |*p| _ = lsp_process.write(p, gpa, outbox_pending.items) catch false;
            outbox_pending.clearRetainingCapacity();
            // 사이트 권한 창이 목록을 기다리는 중에 sidecar 가 다시 떴다 — 옛 sidecar 의 답은 오지 않는다. 지금 묻는다(지우기는 다시 내지 않는다 —
            // 사람이 목록을 보고 다시 고른다).
            if (site_perm_state == .waiting) sitePermSend(gpa, 0, "", now_ms);
        },
        .browser_created => |id| if (blk: {
            // W10b: 브라우저가 만들어졌다 — CEF 초기화(프로필 잠금)가 끝났다는 뜻이라 이 sidecar 가 프로필을 잡았다. handshake 는
            // 초기화 전에도 답한다 — hello_ack 로 세우면 잠금에 막힌 sidecar 가 같은 프로필의 다른 maru 가 받아 둔 것을 비웠다(7 회차).
            profile_held = true;
            sweepLeftoverParts();
            sweepUploadStaging();
            break :blk surfaces.getPtr(id);
        }) |s| {
            s.created = true;
            s.initial_load_pending = true;
            endErrorPage(gpa, s); // 새 브라우저(처음이거나 엔진이 다시 떴다) — 옛 오류 페이지는 없다
            dropPopup(s);
            // P0-2: 새 브라우저(처음이거나 sidecar 가 다시 떴다)에는 찾기가 없다 — 창이 `findLive` 로 알고 지금 검색어로 다시 낸다.
            s.find_request = 0;
            s.find_answer = null;
            // W9d①: 새 브라우저(처음이거나 sidecar 가 다시 떴다)는 지켜보기를 모른다 — 첫 이동보다 **먼저** 알린다(그 이동의 문서 요청부터 적게).
            // 옛 브라우저에서 진행 중이던 요청의 끝은 오지 않는다 — 끝난 것으로 치고 번호 표를 비운다(적대 리뷰 3 회차 T2: 새 프로세스가 같은 이동
            // 요청 번호를 다시 써 그 응답이 옛 기록에 붙었다).
            s.network.abandonLive(gpa, &net_budget);
            s.net_sent = null;
            sendNetWatch(gpa, id, s);
            // W9d②: 켜 둔 본문 기록도 새 브라우저에 다시(새 세션 — 옛 sidecar 의 늦은 frame 과 섞이지 않게). 지켜보기 뒤에. 쏟아짐 밸브로 멈춘
            // 기록은 그대로 둔다 — 다시 켜는 것은 에이전트다(W9d② 적대 리뷰 3 회차 F1: 전에는 sidecar 가 다시 뜨면 묻지 않고 켜졌다; 설정 끔의
            // `wipeBodies` 와 같은 규칙). 켜지 못했던 기록(`failed` — 엔진이 내려간 때 포함)은 새 브라우저에서 다시 해 본다.
            s.rec_sent = 0;
            if (s.rec_on and s.rec_status != .paused) {
                newRecordSession(s);
                sendRecord(gpa, id, s);
            }
            // W9d③: 막기 규칙·엄격 모드도 재생 이동보다 **먼저**(§12 P2-9 — 새 브라우저의 첫 이동 전에 규칙이 서야 새지 않는다). 수는 maru 가
            // 누적했다(새 sidecar 는 0 부터 차이를 보낸다).
            s.block.resend();
            sendNetBlock(gpa, id, s);
            // W9d④: 가짜 규칙도 재생 이동보다 **먼저**(§13 P2-5) — 본문은 새 번호로 뒤에(창 — 본문 전의 맞음은 sidecar 가 붙잡는다).
            mock_pump.dropTab(id);
            s.mock.resendAll(&mock_budget);
            sendNetMock(gpa, id, s);
            // W9e①: 기기 흉내도 재생 이동보다 **먼저**(about:blank → 흉내 → navigate — 실측 E5: 그래야 문서 요청부터 흉내다). 옛 sidecar 가 대신
            // 허용한 위치 출처의 되돌림도 같은 frame 에(계획 §13 P2-6).
            s.emu.browserRecreated();
            reapConditionOwners(gpa, monotonicNow(), true); // W9e②: 재생 frame 을 짓기 직전 — 그 사이 끝난 주인의 조건은 다시 걸지 않는다
            sendEmulation(gpa, id, s);
            if (s.last_url) |u| {
                send(gpa, .{ .navigate = .{ .browser = id, .url = u } });
                s.nav_pending = true;
                s.nav_saw_loading = false;
            }
            if (s.focused) send(gpa, .{ .set_focus = .{ .browser = id, .value = true } });
            s.composing = false;
        },
        .browser_closed => |id| if (surfaces.getPtr(id)) |s| {
            if (s.devtools_of != 0) return devtoolsGone(gpa, id); // 화면의 ✕, 또는 대상 탭의 브라우저가 닫혔다
            // maru 가 닫지 않았는데 닫혔다(maru 가 닫은 탭은 이미 표에 없다) — 페이지가 `window.close` 했다(이어 받은 팝업, 또는 기록이 하나뿐이라 스크립트가 닫을 수 있는
            // 탭 — Blink 규칙). 붙기 전이면 줄에서 빼고, 아니면 창이 그 탭을 닫는다(유일한 탭이면 빈 탭으로 새로). 그대로 두면 죽은 번호의
            // 탭이 남았다(W6f② 적대 검증 4 차).
            s.created = false; // 그 브라우저는 없다 — 입력·이동·포커스를 죽은 번호로 보내지 않는다(W6f② 적대 검증 5 차)
            // 사용자가 닫기를 물었던 탭이면(W6j) 그 닫기가 끝났다 — 창이 그 탭을 닫는다(페이지가 닫은 것으로 보지 않는다: 유일한 탭이어도
            // 빈 탭으로 되살리지 않는다).
            if (s.close_ask == .asking or s.close_ask == .asked) {
                s.close_ask = .closed;
            } else if (dropPendingAdopt(gpa, id)) abandonPopup(gpa, id) else s.page_closed = true;
            dropPopup(s); // 닫힘 알림 없이 사라진다(W6a②)
            setTooltip(gpa, s, ""); // 툴팁도(W6b — 방어)
            dropDatalist(gpa, s); // 제안 목록도(W6m② — sidecar 는 브라우저가 닫히면 알리지 않는다)
            dropContextMenu(gpa, s); // 브라우저가 닫히며 CEF 가 메뉴를 거뒀다(W6c② — 닫힘 알림은 sidecar 가 보내지 않는다)
            forgetDrag(s); // 끌기도(W6d①)
            dropDragOut(gpa, s); // sidecar 가 그 끌기를 놓았다(W6d②)
            failFileFetch(id); // 받아 둔 파일도(W6d③)
            failDevtools(gpa, id, .closed, false); // W9-0b: sidecar 가 먼저 `detached` 로 답한다 — 남은 것(버린 자리도)은 푼다
        },
        .drag_operation => |v| if (surfaces.getPtr(v.browser)) |s| {
            if (s.drag_entered) s.drag_operation = v.operation;
        },
        // 페이지 끌기의 조각 — 새 번호면 앞 것을 버린다(sidecar 가 앞 끌기를 끝냈다).
        // 청한 파일 내용의 조각(W6d③) — 끌기와 따로 모은다(끌기는 이미 끝났을 수 있다).
        .drag_out_data => |v| if (v.kind == .file_contents) fileFetchAdd(gpa, v) else if (surfaces.getPtr(v.browser)) |s| {
            const d = dragOutFor(gpa, s, v.drag) orelse return;
            if (d.ready) return; // `drag_out` 뒤 조각은 규칙 위반이 아니지만 쓰지 않는다
            d.add(gpa, v.kind, v.bytes);
        },
        .drag_out => |v| if (surfaces.getPtr(v.browser)) |s| {
            const d = dragOutFor(gpa, s, v.drag) orelse return;
            if (d.ready) return;
            d.ready = true;
            d.allowed = v.allowed;
            d.point = v.point;
            d.hotspot = v.hotspot;
            d.image_width = v.image_width;
            d.image_height = v.image_height;
            d.file_size = v.file_size;
            d.arrived_ms = now_ms;
            // 파일을 받아 둔 끌기 — sidecar 는 다음 끌기까지 쥐므로 maru 도 그 번호를 기억한다(끌기가 끝난 뒤 Finder 가 청한다).
            if (v.file_size != 0) file_source = .{ .surface = v.browser, .drag = v.drag, .size = v.file_size };
        },
        .devtools_result_data => |v| devtoolsData(gpa, v),
        .devtools_result => |v| devtoolsResult(gpa, v),
        .drag_file_ready => |v| if (file_fetch) |*f| if (f.surface == v.browser and f.drag == v.drag and f.state == .pending) {
            f.state = if (v.ok and v.size == f.expected and f.contents.items.len == f.expected) .ready else .failed;
        },
        // W6e: 새 탭 — maru 가 주소를 다시 거른다(sidecar 도 걸렀다). 모르는 탭이면 버린다.
        .open_tab => |v| if (surfaces.getPtr(v.browser)) |s| queueNewTab(gpa, s, surfaces.getPtr(tabOf(v.browser)) orelse s, v, now_ms),
        // W6f②: 맡긴 번호로 만든 팝업 — 붙이거나 닫는다(`adoptPopup`).
        .popup_created => |v| adoptPopup(gpa, v, now_ms),
        .url_changed => |v| if (surfaces.getPtr(v.browser)) |s| {
            const owned = gpa.dupe(u8, v.url) catch return;
            if (s.url) |old| gpa.free(old);
            s.url = owned;
            s.url_stale = false;
            s.nav_dirty = true;
            endErrorPage(gpa, s); // 주소가 확정됐다 — 오류 페이지가 아니다(판정 `af-flag-holds` — 오류 페이지 뒤에는 오지 않는다)
            // 다른 사이트로 옮기면 Chromium 이 렌더러를 바꾸고 새 렌더러는 포커스를 모른다 — 키는 닿아도 페이지 `focus`
            // 가 안 오고 입력기 조합이 버려졌다(W4c 실측). 포커스를 줘야 하는 탭이면 다시 준다.
            if (s.focused and s.created) send(gpa, .{ .set_focus = .{ .browser = v.browser, .value = true } });
            s.composing = false; // 이동하면 페이지의 조합은 사라진다
        } else parkedDocument(gpa, v.browser, v.url),
        // W10d: 페이지가 스스로(또는 연 페이지가) 닫으려 했는데 받는 중이라 sidecar 가 남겼다 — 브라우저는 살아 있다(`created` 그대로).
        // 닫힌 것처럼 그 탭을 닫는다(창이 꺼내 가 — `destroy` 가 주차한다). 주차한 번호면(연 페이지가 쥔 팝업을 닫았다) 그대로 둔다.
        // 모르는 번호(이미 닫았다)면 닫으라고 한다(maru 가 닫는 것은 그대로 닫힌다).
        .page_close_kept => |id| if (surfaces.getPtr(id)) |s| {
            if (s.close_ask == .asking or s.close_ask == .asked) {
                s.close_ask = .closed; // 물은 닫기 중이었다(그 사이 받기가 시작됐다)
                s.close_park = false;
            } else if (dropPendingAdopt(gpa, id)) abandonPopup(gpa, id) else s.page_closed = true;
        } else if (!parked.contains(id)) send(gpa, .{ .destroy_browser = id }),
        .page_started => |id| if (surfaces.getPtr(id)) |s| {
            pageAlive(s);
            endErrorPage(gpa, s); // 새 문서 — 오류 페이지의 실패 주소는 끝났다(판정 `af-back`)
            s.last_nav_ms = monotonicNow();
            s.url_stale = true; // 4 회차 C3: 이 문서의 주소가 오기 전까지(32 KiB 를 넘으면 오지 않는다)
            s.console.newDocument(); // W9c①: 묶이지 않은 쪽은 이 문서의 줄부터 본다
            s.block.newDocument(); // W9d③: 「적용 안 됨」 표시는 문서마다
            s.mock.newDocument(); // W9d④: 서비스 워커 다스림 표시도
            s.nav_uncommitted = false;
            // P0-2 후속: 새 문서에는 앞 문서의 찾기가 없다 — 그 탭의 찾기를 비워 창이(오버레이가 열려 있으면) 지금 검색어로 다시 낸다(`findLive`
            // 거짓 — `browser_created` 와 같은 길). 첫 문서로 옮겨 가는 사이에 부른 찾기는 Chromium 이 마지막 부름에 답하지 않고 앞 부름의 identifier
            // 로 다시 찾아 답했다 — sidecar 가 그 답을 버려 상자가 끝내 빈칸이었다(실앱 실측, 여섯에 하나꼴). **멈춤도 함께 보낸다**: CEF 는 같은 글의
            // 다시 냄을 「다음 일치」로 받아 새 문서의 첫 일치가 아니라 둘째·셋째에서 시작했다(실앱 실측 — 글을 치는 동안 문서가 섰다). 멈춘 뒤 같은
            // 글은 처음부터 찾는다(판정자 `find-stop`), Chromium 이 앞 identifier 로 다시 찾던 것도 멈춘다.
            if (s.find_request != 0) {
                s.find_request = 0;
                s.find_answer = null;
                send(gpa, .{ .find_stop = .{ .browser = id } });
            }
            // W9a: 만들어진 직후의 about:blank 문서는 에이전트 이동의 문서가 아니다.
            if (s.agent_nav.active and !s.agent_nav.done and !s.initial_load_pending) s.agent_nav.saw_started = true;
            s.agent_nav.net_error = 0; // 2026-11-20: 새 문서 — 앞의 실패는 이 이동의 것이 아니다
            // (아래 `else` — 주차한 브라우저의 새 문서는 `parkedDocument` 가 본다.)
            // W10c: 닫기 대신 보낸 about:blank 가 열렸다(떠나기 확인이 없었거나 떠나기) — 창이 그 탭을 닫는다.
            if (s.close_park and (s.close_ask == .asking or s.close_ask == .asked)) {
                s.close_park = false;
                s.close_ask = .closed;
            }
        } else parkedDocument(gpa, id, null),
        .nav_state => |v| if (surfaces.getPtr(v.browser)) |s| {
            s.can_go_back = v.can_go_back;
            s.can_go_forward = v.can_go_forward;
            if (v.loading and s.nav_pending) s.nav_saw_loading = true;
            // W9a 적대 리뷰 5 회차: 시작은 주 프레임 이동(`main_frame_navigating`)으로만 — 탭 전체의 「불러오는 중」 은 iframe 도 세고 이미 불러오는
            // 중에 시작된 이동을 놓쳤다. 불러오기가 다 끝나면(204·다운로드처럼 확정 없이 끝난 이동도) 푼다.
            if (!v.loading) s.nav_uncommitted = false;
            // W9a: 문서 없이 불러오기가 끝났다(204·다운로드·#·pushState·떠나기 확인에 머묾) — 불러오지 않은 끝. 불러온 이동은 이보다 먼저
            // `load_finished` 로 끝났다.
            if (s.agent_nav.active and !s.agent_nav.done) {
                if (v.loading) s.agent_nav.saw_loading = true else if (s.agent_nav.saw_loading) {
                    s.agent_nav.done = true;
                    s.agent_nav.loaded = false;
                }
            }
            if (!v.loading) {
                var counted = false;
                if (s.url) |u| if (!std.mem.eql(u8, u, "about:blank")) {
                    const h = std.hash.Wyhash.hash(0, u);
                    if (s.loading or h != s.page_loads_url_hash) counted = true;
                    s.page_loads_url_hash = h;
                };
                if (!counted and s.nav_pending and s.nav_saw_loading) counted = true;
                if (counted) {
                    s.page_loads +%= 1;
                    s.nav_pending = false;
                    s.nav_saw_loading = false;
                }
            }
            s.loading = v.loading;
            s.nav_dirty = true;
        },
        .failure => |f| switch (f.code) {
            .gpu_unavailable => if (surfaces.getPtr(f.browser)) |s| {
                s.gpu_notice_pending = true;
            },
            // 다른 maru 가 같은 프로필을 쓴다 — 다시 띄워도 같다. 멈추고 안내한다.
            .profile_in_use => stopWith(gpa, .profile_in_use),
            .cef_initialize_failed, .protocol_violation => protocolBroken(gpa, now_ms),
            // 맡긴 번호로 팝업을 등록하지 못했다(W6f① — sidecar 가 닫았다) — 그 번호는 쓰였다고 보고 거둔다(다시 맡긴다).
            .browser_create_failed => if (isDevtools(f.browser)) devtoolsGone(gpa, f.browser) else if (takeReserved(f.browser)) |r| if (r.ring) |ring| ring.release(),
            .unknown_browser, .duplicate_browser, .frame_channel_failed => {},
        },
        // W9b③: 이동을 보낸 뒤의 주 프레임 불러오기 끝 — 실패한 이동(오류 페이지)도 온다. 만들어진 뒤 첫 about:blank 의 끝은 넘긴다.
        .load_finished => |v| if (surfaces.getPtr(v.browser)) |s| {
            const absorbed = s.initial_load_pending;
            if (s.initial_load_pending) {
                s.initial_load_pending = false;
            } else if (s.nav_pending) {
                s.page_loads +%= 1;
                s.nav_pending = false;
                s.nav_saw_loading = false;
            }
            // 주 프레임의 끝(오류 페이지 0 포함) — 확정되지 않은 이동이 아니다. 음수(앞 문서가 끊김)는 새 이동 중일 수 있어 두다.
            if (v.http_status >= 0) s.nav_uncommitted = false;
            // W9a: 에이전트 이동의 끝(`AgentNav`) — 만들어진 직후 about:blank 의 끝(위에서 지웠다)은 아니다. 음수는 앞 문서가 끊긴 것,
            // 양수는 새 문서가 시작된 뒤에만(앞 문서가 늦게 끝난 것을 넘긴다). 0 은 실패한 이동 — about:blank 만 불러온 것이다.
            if (s.agent_nav.active and !s.agent_nav.done and !absorbed and v.http_status >= 0) {
                if (v.http_status > 0) {
                    if (s.agent_nav.saw_started) {
                        s.agent_nav.done = true;
                        s.agent_nav.loaded = true;
                    }
                } else {
                    s.agent_nav.done = true;
                    s.agent_nav.loaded = s.agent_nav.saw_started and if (s.url) |u| std.mem.eql(u8, u, "about:blank") else false;
                }
            }
        },
        .title_changed => {},
        // W9c①: 콘솔 줄 — 버린 수가 실려 오면 그 줄 앞에 표지(버림은 그 줄보다 먼저 일어났다). 앞 문서의 줄을 버린 수는 그 줄이 나온 문서의
        // 표지로(4 회차 A — 처음 읽는 쪽에게는 보이지 않는다).
        .console_message => |v| if (surfaces.getPtr(v.browser)) |s| {
            if (v.dropped_errors != 0 or v.dropped_other != 0) s.console.addDropped(gpa, v.dropped_errors, v.dropped_other) catch {};
            if (v.dropped_old != 0) s.console.addDroppedOld(gpa, v.dropped_old, v.dropped_old_back) catch {};
            if (v.has_entry) s.console.add(gpa, consoleLevel(v.level), v.text, v.docs_back) catch {};
        },
        // W9c①: 실패한 이동이 오류 페이지로 옛 문서를 바꿨다(`page_started` 가 없다) — 콘솔의 문서 경계로만 쓴다. 다운로드의 몸짓(`last_nav_ms`)·
        // 에이전트 이동(`agent_nav`)은 건드리지 않는다 — 그쪽 판정은 `load_finished` 가 한다.
        .error_page => |v| if (surfaces.getPtr(v.browser)) |s| {
            s.request_failed = true; // 보낸 이동이 열리지 않았다 — 그 주소는 그 탭이 보이려던 주소로 남는다(`requestFacts`)
            // 사용자 결정 2026-11-18 「사람이 친 주소」: 주소창은 실패한 주소(Chrome 과 같다 — 막힘·접속 거부·DNS 모두). CEF 는 실패한 주 프레임
            // 이동에 주소를 알리지 않는다(`url_changed` 가 없다 — 판정 `af-no-address`) — sidecar 가 `error_page` 에 싣는다(wire 29).
            setFailedUrl(gpa, s, v.url);
            // 2026-11-20 「더하기」: 오류 페이지 표시는 실패 주소를 받지 않았어도 세운다(그 탭에는 문서가 없다).
            setErrorPage(s, v.error_code, v.blocked_rule);
            // 2026-11-20 「붙이기」: 에이전트가 지켜보는 이동이면 그 번호(navigate 결과의 `error_page` — `setErrorPage` 와 같은 0 → -2 규칙, 같은 번호로
            // 다시 실패해도 적는다).
            if (s.agent_nav.active and !s.agent_nav.done) s.agent_nav.net_error = if (v.error_code < 0) v.error_code else -2;
            s.console.newDocument();
            s.block.newDocument();
            s.mock.newDocument();
            // W9d③: 막기 규칙이 이 이동을 막았다(실패 주소의 해시로 sidecar 가 짝지었다 — 탭 길 -20·서비스 워커 길 -2). 에이전트의 navigate 는 그
            // 규칙으로 끝나고, 사용자가 마지막으로 몬 탭이면 알린다 — Chromium 의 페이지는 「Chromium 이 막았다」 고 말하고 주소창은 막힌 주소다(위 —
            // 2026-11-18; 전에는 옛 주소 — J-B4).
            if (v.blocked_rule != 0) {
                if (s.agent_nav.active and !s.agent_nav.done) {
                    s.agent_nav.done = true;
                    s.agent_nav.loaded = false;
                    s.agent_nav.blocked_rule = v.blocked_rule;
                }
                // 알림은 탭·규칙 세대마다 한 번(작성자 선택 11 — 20 회 검증 B N5: 막힌 주 프레임마다 떴다; 사용자가 몬 때 이미 알렸으면 다시 띄우지 않는다).
                if (s.user_action_ms > s.agent_input_ms) _ = s.block.wantsNotice();
            }
        },
        // W9d③: 막기의 답과 수.
        .net_block_state => |v| if (surfaces.getPtr(v.browser)) |s| s.block.onState(v),
        .net_block_hits => |v| if (surfaces.getPtr(v.browser)) |s| s.block.onHits(v, net_full),
        // W9d④: 가짜의 답·수·본문 확인(확인은 탭과 무관하게 창을 연다 — 지운 탭의 본문도 보낸 만큼은 확인이 온다).
        .net_mock_state => |v| if (surfaces.getPtr(v.browser)) |s| s.mock.onState(v),
        .net_mock_hits => |v| if (surfaces.getPtr(v.browser)) |s| s.mock.onHits(v, net_full),
        // W9e①: 흉내의 상태(걸림·실패·사이트 안팎·렌더러·줄임·대신 허용한 위치 출처).
        .emulation_state => |v| if (surfaces.getPtr(v.browser)) |s| {
            // W9e②: sidecar 가 혼자 푼 무리(사람이 몸·CPU 를 나누는 남의 프레임) — 지우고 그 무리를 뺀 상태를 보낸다(풀림 회차가 끝난다).
            if (s.emu.onState(v)) {
                if (v.cpu_release == .human_input or v.network_release == .human_input) s.cond_notice_pending = true;
                sendEmulation(gpa, v.browser, s);
            }
            s.emu_redraw = true;
        },
        // W9e②: 성능 trace.
        .trace_state => |v| onTraceState(gpa, v),
        .trace_data => |v| onTraceData(gpa, v),
        .trace_frames => |v| onTraceFrames(gpa, v),
        .net_mock_ack => |v| mock_pump.ack(v.body_id, v.received),
        // W9d①: 지켜보는 탭의 요청 기록 — 지켜보기를 끈 뒤에 늦게 온 것은 버린다(끌 때 지웠다).
        .net_begin => |v| if (surfaces.getPtr(v.browser)) |s| if (s.net_on) {
            var sw_tabs: [net_ring.max_sw_tabs + 1]u64 = undefined;
            s.network.begin(gpa, &net_budget, v, netBeginContext(s, v, &sw_tabs)) catch {};
        },
        .net_redirect => |v| if (surfaces.getPtr(v.browser)) |s| if (s.net_on) s.network.redirect(gpa, &net_budget, v) catch {},
        .net_response => |v| if (surfaces.getPtr(v.browser)) |s| if (s.net_on) s.network.response(gpa, &net_budget, v) catch {},
        .net_end => |v| if (surfaces.getPtr(v.browser)) |s| if (s.net_on) {
            // W9d④: 가짜였던 요청 — 끝날 때의 본문 번호를 적고(본문은 maru 의 원본에서), 주 프레임 문서면 에이전트 이동의 결과(`mocked`)와 사용자
            // 알림(사용자가 마지막으로 몬 탭 — 주소창은 진짜 주소를 보인다, 실측 M10).
            if (v.flags.mocked) {
                // 본문 번호는 sidecar 가 실제로 준 것(v2 R11 곁 — maru 가 지금 쥔 번호를 찍으면 그 사이 바뀐 응답·맺지 못한 세대 뒤의 옛 본문 대신 새
                // 본문이 기록에 붙었다). 지금 번호와 다르면 기록은 본문을 보이지 않는다(`rule_changed` — 잃는 쪽).
                s.network.stampMockBody(v.request, v.mock_body_id);
                if (s.network.isMainDocument(v.request)) {
                    if (s.agent_nav.active) s.agent_nav.mocked_rule = v.rule_id;
                    if (s.user_action_ms > s.agent_input_ms) s.mock_notice_pending = true;
                }
            }
            s.network.end(v);
        },
        .net_dropped => |v| if (surfaces.getPtr(v.browser)) |s| if (s.net_on) s.network.addDroppedKinds(gpa, &net_budget, v.count, v.sw_inflight_cap) catch {},
        // W9d②: 본문 — 이 탭에 매긴 세션의 것만(끈 뒤에 오는 옛 세션의 끝도 받는다 — 기다리던 기록의 상태를 정한다).
        // 지운 뒤(`rec_floor`)의 옛 세션 frame 은 받지 않는다(W9d② 적대 리뷰 1 회차 LOW-2). 앱 상한은 본문을 가장 많이 쥔 탭부터 낸다
        // (`makeAppBodyRoom`) — 링이 받을 조각(기다리는 기록·이어지는 오프셋·본문 상한 안)일 때만: 받지 않을 조각 때문에 다른 탭의 본문을 버리지
        // 않는다(W9d② 적대 리뷰 2 회차 — 전에는 오프셋·크기를 보기 전에 버렸다).
        .net_body_data => |v| if (surfaces.getPtr(v.browser)) |s| if (bodyFrameAccepted(s, v.session)) {
            if (s.network.acceptsBodyData(v)) makeAppBodyRoom(gpa, v.bytes.len);
            s.network.bodyData(gpa, &net_budget, v) catch {};
        },
        .net_body_end => |v| if (surfaces.getPtr(v.browser)) |s| {
            if (bodyFrameAccepted(s, v.session)) {
                s.network.bodyEnd(gpa, &net_budget, v);
            } else if (s.net_on and v.session != 0 and v.session <= s.rec_floor) {
                // 지운 뒤에 온 옛 세션의 끝 — 지운 뒤 sidecar 가 새 세션을 받기 전에 시작한 요청은 옛 세션의 후보라 그 끝만 온다. 기다리는
                // 기록이면 `discarded` 로 끝낸다(본문은 받지 않는다 — 끝이 없으면 영영 `pending` 이다).
                s.network.discardPending(gpa, &net_budget, v.request);
            }
        },
        .net_record_state => |v| if (surfaces.getPtr(v.browser)) |s| if (s.rec_on and v.session == s.rec_session) {
            // W9d② 20 회 검증 D2: 쏟아짐 밸브로 멈춘 세션은 그대로 멈춰 있다 — 그 뒤 같은 세션의 알림(sidecar 의 DevTools 떨어짐 `failed` 등)이
            // 멈춤을 덮으면 다음 `browser_created` 가 묻지 않고 다시 켰다(3 회차 F1 의 규칙: 다시 켜는 것은 에이전트다 — 새 세션만 멈춤을 푼다).
            if (s.rec_status == .paused) return;
            s.rec_status = v.status;
            if (v.status == .off) s.rec_status = .failed; // 켜 둔 세션에 꺼짐이 왔다 — sidecar 가 내렸다
        },
        // W9a 적대 리뷰 5 회차: 주 프레임 이동이 시작된다 — 확정·끝·불러오기 끝까지 「확정되지 않은 이동 중」.
        .main_frame_navigating => |id| if (surfaces.getPtr(id)) |s| {
            s.nav_uncommitted = true;
            pageAlive(s);
        },
        // 렌더러가 죽으면 그 페이지의 툴팁도 끝났다(CEF 가 빈 글을 부르지 않을 수 있다).
        .history_key => |v| if (surfaces.getPtr(v.browser)) |s| {
            s.history_key = v.value;
        },
        // 화면이 페이지 자리를 정했다 — 다음 배치(tick)가 그 크기로 페이지를 맞춘다.
        .devtools_dock => |v| if (surfaces.getPtr(tabOf(v.browser))) |s| if (s.devtools == v.browser) placeDevtools(s, v),
        .devtools_frame => |v| adoptFrame(gpa, v),
        .devtools_raise => |id| if (surfaces.getPtr(tabOf(id))) |s| if (s.devtools == id) {
            s.devtools_raise = true;
        },
        .print_ready => |v| if (surfaces.getPtr(v.browser)) |s| {
            if (v.job == 0) {
                s.print_failed = true;
            } else if (s.prints_len == max_prints) {
                discardPrint(v.job);
            } else {
                s.prints[s.prints_len] = v.job;
                s.prints_len += 1;
            }
        } else if (v.job != 0) discardPrint(v.job),
        .renderer_gone => |v| if (surfaces.getPtr(v.browser)) |s| {
            if (s.devtools_of != 0) return closeDevtools(gpa, s.devtools_of); // 죽은 화면은 닫는다 — 페이지는 그대로다(세션은 sidecar 가 뗀다)
            s.renderer_dead = true;
            s.dead_page = .pending;
            setTooltip(gpa, s, ""); // 메뉴는 sidecar 가 닫음을 보낸다(W6c①)
            dropDatalist(gpa, s); // sidecar 도 닫기를 보내지만(W6m①) 먼저 닫는다
            // sidecar 도 그 끌기를 잊었다 — 남겨 두면 죽은 페이지의 옛 동작을 돌려주고 놓기를 받았다고 답했다(W6d① 적대 검증 1 차).
            // 창은 다음 움직임에 다시 enter 한다(`dragEntered`).
            forgetDrag(s);
        },
        .tooltip_changed => |v| if (surfaces.getPtr(v.browser)) |s| setTooltip(gpa, s, v.text),
        // 사이트 권한 창(2026-11-18): 마지막에 낸 번호의 답만(늦게 온 옛 목록이 새 목록을 덮지 않게).
        .site_permissions_list => |*v| if (v.request != 0 and v.request == site_perm_request) acceptSitePermissions(gpa, v),
        // P0-2: 그 탭의 지금 찾기의 답만(멈춘 뒤·다시 낸 뒤의 늦은 답은 번호가 다르다).
        .find_result => |v| if (surfaces.getPtr(v.browser)) |s| if (v.request != 0 and v.request == s.find_request) {
            s.find_generation +%= 1;
            s.find_answer = .{ .request = v.request, .count = v.count, .active = v.active, .final = v.final, .generation = s.find_generation };
        },
        .cursor_changed => |v| if (surfaces.getPtr(v.browser)) |s| {
            s.cursor = v.cursor;
            s.cursor_generation +%= 1;
        },
        .ime_range => |v| if (surfaces.getPtr(v.browser)) |s| {
            s.ime_bounds = v.bounds;
        },
        .popup_changed => |v| if (surfaces.getPtr(v.browser)) |s| {
            if (v.visible) {
                s.popup_bounds = v.bounds;
                s.popup_first_generation = v.first_generation;
                s.popup_view.expect(pixels(v.bounds.width, s.record.size.scale), pixels(v.bounds.height, s.record.size.scale));
                s.popup_redraw = true;
                s.popup_release_generation = 0; // 남은 옛 링은 이 팝업의 첫 장이 꺼낼 때(poll 의 retire), 장 없이 닫히면 그 닫힘이 놓는다
            } else hidePopup(s);
        },
        .js_dialog => |v| {
            const kind: DialogKind = switch (v.kind) {
                .alert => .alert,
                .confirm => .confirm,
                .prompt => .prompt,
                .before_unload => .before_unload,
            };
            // W9c②: 누가 띄웠나 — 가족의 op 호출을 끝내기(아래 `failDevtools`) 전에, 도착한 이 순간의 시각으로 한 번.
            const cause = arrivalCause(v.browser, kind, now_ms);
            if (!queueDialog(gpa, v.browser, v.request, kind, v.origin, v.message, v.default_text, "", v.offer_suppress)) {
                send(gpa, .{ .dialog_reply = .{ .browser = v.browser, .request = v.request, .accept = kind == .before_unload } });
            } else {
                stampArrival(v.browser, cause, now_ms);
                // 페이지가 멈췄다 — 그 탭의 DevTools 호출은 답하지 않는다: 곧 끝낸다(자리는 sidecar 의 답까지 쥔다). op 이 정한다 —
                // 누름을 보냈으면 동작의 결과로, 아니면 실패로(W9b③ 적대 리뷰 2 회차: click 뒤 alert 면 30 초 뒤 답 없이 끊겼다).
                // 같은 팝업 가족의 탭도 멈췄다 — 그 호출들도 곧 끝낸다(3 회차).
                const family = popupFamily(v.browser);
                for (surfaces.keys()) |id| if (popupFamily(id) == family) failDevtools(gpa, id, .dialog, true);
                if (kind == .before_unload) if (surfaces.getPtr(v.browser)) |s| {
                    // 물은 닫기에 페이지가 떠나기 확인으로 답했다(W6j) — 사용자가 답할 때까지 시한 없이 기다린다.
                    if (s.close_ask == .asking) s.close_ask = .asked;
                    // W9a: 에이전트의 이동에 페이지가 떠나기 확인으로 물었다 — op 이 곧 끝낸다(사용자가 그 탭에서 정한다).
                    if (s.agent_nav.active and !s.agent_nav.done) s.agent_nav.before_unload = true;
                };
            }
        },
        .file_dialog => |v| {
            const kind: DialogKind = switch (v.mode) {
                .open => .file_open,
                .open_multiple => .file_open_multiple,
                .open_folder => .file_open_folder,
                .save => .file_save,
            };
            const cause = arrivalCause(v.browser, kind, now_ms);
            if (!queueDialog(gpa, v.browser, v.request, kind, "", v.title, v.default_path, v.accept, false)) {
                send(gpa, .{ .file_dialog_reply = .{ .browser = v.browser, .request = v.request, .accept = false } });
            } else stampArrival(v.browser, cause, now_ms);
        },
        // 받지 못하면(상한·모르는 탭) 「못 물음」으로 답한다 — 차단은 Chromium 이 기억하고 닫기는 embargo 를 쌓는다.
        // maru 가 허용을 기록한 기억된 위치 요청은 허용과 「없음」으로(되풀이된 못 물음이 embargo 를 만들지 않게) — sidecar 의
        // 표시만이면 못 물음.
        .permission_request => |v| if (!queuePermission(gpa, v)) {
            const allowed = v.remembered and locationAllowed(v.browser, v.origin);
            if (allowed) send(gpa, .{ .geolocation = .{ .browser = v.browser, .request = v.request, .available = false } });
            send(gpa, .{ .permission_reply = .{ .browser = v.browser, .request = v.request, .result = if (allowed) .accept else .ignore } });
        },
        .web_notification => |v| queueNote(gpa, v),
        // W6m②: 제안 목록 — 그 탭이 키 대상인 창이 그린다. 닫기는 그 목록 번호일 때만(0 이면 어느 것이든).
        .datalist_show => |v| if (surfaces.getPtr(v.browser)) |s| setDatalist(gpa, s, v),
        // W10a: 다운로드 — 경로는 maru 가 정한다(`web_downloads`). 받아들일 수 없으면 곧바로 받지 않는다고 답한다.
        .download_begin => |v| if (surfaces.getPtr(v.browser) == null or !web_downloads.onBegin(v, monotonicNow())) {
            send(gpa, .{ .download_decide = .{ .browser = v.browser, .download = v.download, .path = "" } });
        } else if (surfaces.getPtr(v.browser)) |s| {
            // W10c: 페이지가 연 탭이 문서도 사용자 입력도 없이 다운로드만 했다(`target=_blank` 첨부·`window.open` 파일) — 빈 탭으로
            // 남기지 않는다(창이 닫고, 받던 것은 `destroy` 가 숨겨 이어 받는다). 사용자가 그 탭에서 누른 것이면 문서가 있던 탭이다.
            // 문서는 주소로 가른다 — 다운로드가 된 이동은 주소를 바꾸지 않는다. 새 문서 표지(`page_started`)로 가르면 주소로 연 새 탭이
            // 처음 만들어질 때의 about:blank 가 「문서」로 세어져 닫히지 않았다(스모크가 잡았다).
            const untouched = std.math.minInt(i64) / 2;
            const no_document = if (s.url) |u| std.mem.eql(u8, u, "about:blank") else true;
            if (s.page_opened and no_document and s.last_user_input_ms == untouched) s.download_blank = true;
        },
        .download_update => |v| web_downloads.onUpdate(v),
        .datalist_hide => |v| if (surfaces.getPtr(v.browser)) |s| if (s.datalist) |d| if (v.list == 0 or v.list == d.list) dropDatalist(gpa, s),
        // W6c②: 우클릭 메뉴 — 그 탭이 보이는 창이 가져가 띄운다. 모르는 탭이거나 담을 항목이 없으면(DevTools 화면의 빈 곳) 곧바로 취소한다.
        // 앞 메뉴가 남았으면(생기지 않는다 — CEF 는 메뉴가 떠 있는 동안 새 메뉴를 만들지 않는다) 그것은 취소로 끝낸다.
        .context_menu => |v| {
            const s = surfaces.getPtr(v.browser) orelse {
                send(gpa, .{ .context_menu_command = .{ .browser = v.browser, .menu = v.menu, .command = .cancel } });
                return;
            };
            cancelContextMenu(gpa, s);
            const selection = gpa.dupe(u8, v.selection) catch null;
            if (selection == null or maru.session.web_osr_context_menu.build(v.flags, true, isDevtools(v.browser)).len == 0) {
                if (selection) |b| gpa.free(b);
                send(gpa, .{ .context_menu_command = .{ .browser = v.browser, .menu = v.menu, .command = .cancel } });
                return;
            }
            s.context_menu = .{ .menu = v.menu, .point = v.point, .flags = v.flags, .selection = selection.?, .arrived_ms = now_ms };
        },
        // 띄운 메뉴면 닫혔다고 적어 창이 거두게 하고, 아직 안 띄웠으면 지운다(답은 보내지 않는다 — sidecar 가 끝냈다).
        .context_menu_closed => |v| if (surfaces.getPtr(v.browser)) |s| if (s.context_menu) |m| if (m.menu == v.menu) {
            if (m.shown) s.context_menu.?.closed = true else dropContextMenu(gpa, s);
        },
        .dialog_closed => |v| if (surfaces.getPtr(v.browser)) |s| {
            for (s.dialogs.items) |d| if (d.request == v.request) {
                // 물은 닫기의 떠나기 확인이 답 없이 치워졌다(W6j) — 그사이 사용자가 그 탭을 옮겨 가게 했거나(sidecar 가 이동·새로고침 전에
                // 머무르기로 답한다 — `cancelFor`) 렌더러가 죽었다. 닫기는 그만둔다(탭을 둔다) — 시한으로 강제하면 사용자가 고르지 않은
                // 떠나기가 되고 이동을 잃었다(적대 검증). 브라우저가 그래도 닫히면 페이지가 닫은 탭으로 처리된다.
                if (d.kind == .before_unload and s.close_ask == .asked) s.close_ask = .stayed;
                removeDialog(gpa, s, d.token);
                break;
            };
        },
        // 방향이 다른 tag 는 decoder 가 이미 거절했다.
        .hello, .create_browser, .destroy_browser, .resize, .set_hidden, .set_focus, .navigate, .shutdown, .frame_channel, .nav_action, .mouse, .wheel, .key, .ime_set_composition, .ime_commit_text, .ime_finish_composing, .ime_cancel_composition, .edit_command, .capture_lost, .dialog_reply, .file_dialog_path, .file_dialog_reply, .permission_reply, .geolocation, .web_notification_click, .context_menu_command, .drag_data, .drag_target, .drag_source_end, .drag_file_request, .popup_reserve, .close_asking, .new_tab_credit, .net_watch, .net_record, .net_block, .net_mock_rule, .net_mock_body, .net_mock_commit, .emulation, .trace, .find, .find_stop, .print, .devtools_open, .devtools_inspect, .site_permissions, .datalist_pick, .download_decide, .download_control, .devtools_call, .devtools_call_data => unreachable,
    }
}

/// 시험용 — 쌓인 frame(handshake 전 outbox)을 풀어 돌려준다.
fn sentFrames(out: []Message) usize {
    var n: usize = 0;
    var rest = outbox_pending.items;
    while (rest.len >= 4 and n < out.len) {
        const len = 4 + std.mem.readInt(u32, rest[0..4], .big);
        out[n] = ws.codec.decodeExact(rest[0..len]) catch unreachable;
        n += 1;
        rest = rest[len..];
    }
    return n;
}

test "dialogs queue per tab, show one at a time, and each answer goes out exactly once" {
    const gpa = std.testing.allocator;
    state = .starting; // 보낸 frame 을 outbox 에 쌓게(sidecar 없이)
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        outbox_pending.deinit(gpa);
        outbox_pending = .empty;
        state = .off;
    }
    try surfaces.put(gpa, 7, .{ .record = .{ .surface_id = 7, .size = .{ .width = 10, .height = 10, .scale = 1 }, .hidden = false }, .created = true });
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .alert, .origin = "https://a.b", .message = "하나" } }, 0);
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 2, .kind = .prompt, .origin = "", .message = "둘", .default_text = "기본" } }, 0);
    const first = nextDialog(7).?;
    try std.testing.expectEqual(@as(u32, 1), first.request);
    const first_token = first.token;
    // 떠 있는 동안 다음 요청은 나오지 않는다(한 탭에 하나씩).
    markDialogShown(7, first_token, 11);
    try std.testing.expect(nextDialog(7) == null);
    replyDialog(gpa, 7, first_token, true, "", false, .program);
    replyDialog(gpa, 7, first_token, true, "", false, .program); // 두 번째 답은 무동작
    const second = nextDialog(7).?;
    const second_token = second.token;
    try std.testing.expect(second_token != first_token);
    try std.testing.expectEqual(DialogKind.prompt, second.kind);
    try std.testing.expectEqualStrings("기본", second.default_text);
    // 페이지가 옮겨 가 요청이 사라지면 답을 보내지 않는다.
    apply(gpa, .{ .dialog_closed = .{ .browser = 7, .request = 2 } }, 0);
    try std.testing.expect(dialogPending(7, second_token) == null);
    // 상한을 넘은 요청은 곧바로 기본값으로 답한다(떠나기 확인은 떠나기).
    for (3..7) |r| apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = @intCast(r), .kind = .confirm, .origin = "", .message = "" } }, 0);
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 9, .kind = .before_unload, .origin = "", .message = "" } }, 0);
    for (surfaces.getPtr(7).?.dialogs.items) |d| try std.testing.expect(d.request != 9);
    // 모르는 탭의 요청도 곧바로 답한다(sidecar 가 콜백을 쥔 채 남지 않게).
    apply(gpa, .{ .file_dialog = .{ .browser = 99, .request = 10, .mode = .open } }, 0);
    // 창이 닫히면 그 창이 띄운 요청만 취소로 답한다.
    const third = nextDialog(7).?.token;
    const fourth = surfaces.getPtr(7).?.dialogs.items[1].token;
    markDialogShown(7, third, 11);
    cancelDialogsShownBy(gpa, 11);
    try std.testing.expect(dialogPending(7, third) == null);
    try std.testing.expect(dialogPending(7, fourth) != null);

    var frames: [16]Message = undefined;
    const n = sentFrames(&frames);
    try std.testing.expectEqual(@as(usize, 4), n);
    try std.testing.expect(frames[0].dialog_reply.request == 1 and frames[0].dialog_reply.accept);
    try std.testing.expect(frames[1].dialog_reply.request == 9 and frames[1].dialog_reply.accept);
    try std.testing.expect(frames[2].file_dialog_reply.request == 10 and !frames[2].file_dialog_reply.accept);
    try std.testing.expect(frames[3].dialog_reply.request == 3 and !frames[3].dialog_reply.accept);
}

test "W6j: a close asked of the page closes, stays or is forced after the wait — never mistaken for a page that closed itself" {
    const gpa = std.testing.allocator;
    gpa_ref = gpa;
    try std.testing.expectEqual(@as(usize, 0), surfaces.count());
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        outbox_pending.deinit(gpa);
        outbox_pending = .empty;
        state = .off;
    }
    state = .running; // 보낸 것은 버려진다(sidecar 없음) — 상태만 본다
    const size: ws.message.ViewSize = .{ .width = 10, .height = 10, .scale = 1 };
    try surfaces.put(gpa, 7, .{ .record = .{ .surface_id = 7, .size = size, .hidden = false }, .created = true });
    try surfaces.put(gpa, 8, .{ .record = .{ .surface_id = 8, .size = size, .hidden = false } });
    // 브라우저가 아직 없거나 모르는 탭이면 묻지 않는다(호출자가 곧바로 닫는다).
    try std.testing.expect(!askClose(gpa, 8, 0));
    try std.testing.expect(!askClose(gpa, 99, 0));

    // 묻지 않는 페이지 — 닫힘이 오면 창이 닫는다. 페이지가 닫은 것(`window.close` — 유일한 탭이면 빈 탭으로 되살림)으로 보지 않는다.
    try std.testing.expect(askClose(gpa, 7, 0));
    try std.testing.expectEqual(CloseAskOutcome.waiting, takeCloseAsk(7, 100));
    apply(gpa, .{ .browser_closed = 7 }, 0);
    try std.testing.expect(!takePageClosed(7));
    try std.testing.expectEqual(CloseAskOutcome.closed, takeCloseAsk(7, 100));
    try std.testing.expectEqual(CloseAskOutcome.none, takeCloseAsk(7, 100));
    // 닫힌 브라우저에는 다시 묻지 않는다.
    try std.testing.expect(!askClose(gpa, 7, 0));
    surfaces.getPtr(7).?.created = true;

    // 떠나기 확인 — 질문이 오면 시한 없이 기다리고, 머무르기면 둔다(한 번 보고).
    var t = monotonicNow();
    try std.testing.expect(askClose(gpa, 7, t));
    try std.testing.expect(askClose(gpa, 7, t)); // 묻는 중 — 다시 보내지 않는다
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 5, .kind = .before_unload, .origin = "", .message = "" } }, 0);
    try std.testing.expectEqual(CloseAskOutcome.waiting, takeCloseAsk(7, t + close_ask_wait_ms * 10));
    replyDialog(gpa, 7, nextDialog(7).?.token, false, "", false, .program);
    try std.testing.expectEqual(CloseAskOutcome.stayed, takeCloseAsk(7, t));
    try std.testing.expectEqual(CloseAskOutcome.none, takeCloseAsk(7, t));

    // 떠나기 — 닫힘을 기다리고, 시한 안에 안 오면 강제로.
    t = monotonicNow();
    try std.testing.expect(askClose(gpa, 7, t));
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 6, .kind = .before_unload, .origin = "", .message = "" } }, 0);
    replyDialog(gpa, 7, nextDialog(7).?.token, true, "", false, .program);
    t = monotonicNow();
    try std.testing.expectEqual(CloseAskOutcome.waiting, takeCloseAsk(7, t));
    try std.testing.expectEqual(CloseAskOutcome.timed_out, takeCloseAsk(7, t + close_ask_wait_ms + 1));

    // 질문이 답 없이 치워지면(사용자가 이동하게 함·렌더러가 죽음) 닫기를 그만둔다 — 강제하지 않는다.
    try std.testing.expect(askClose(gpa, 7, 0));
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 7, .kind = .before_unload, .origin = "", .message = "" } }, 0);
    apply(gpa, .{ .dialog_closed = .{ .browser = 7, .request = 7 } }, 0);
    try std.testing.expectEqual(CloseAskOutcome.stayed, takeCloseAsk(7, monotonicNow() + close_ask_wait_ms * 10));

    // 떠나기 뒤 닫힘이 오면 닫힌다.
    try std.testing.expect(askClose(gpa, 7, 0));
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 8, .kind = .before_unload, .origin = "", .message = "" } }, 0);
    replyDialog(gpa, 7, nextDialog(7).?.token, true, "", false, .program);
    apply(gpa, .{ .browser_closed = 7 }, 0);
    try std.testing.expect(!takePageClosed(7));
    try std.testing.expectEqual(CloseAskOutcome.closed, takeCloseAsk(7, 0));
    surfaces.getPtr(7).?.created = true;

    // 창이 닫히며 띄운 질문을 떠나기로 답하면(`cancelDialogsShownBy`) 닫힘을 기다린다.
    try std.testing.expect(askClose(gpa, 7, 0));
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 9, .kind = .before_unload, .origin = "", .message = "" } }, 0);
    markDialogShown(7, nextDialog(7).?.token, 11);
    cancelDialogsShownBy(gpa, 11);
    t = monotonicNow();
    try std.testing.expectEqual(CloseAskOutcome.waiting, takeCloseAsk(7, t));
    try std.testing.expectEqual(CloseAskOutcome.timed_out, takeCloseAsk(7, t + close_ask_wait_ms + 1));

    // 질문도 닫힘도 없으면(처리기가 멈춤) 시한 뒤 강제로.
    try std.testing.expect(askClose(gpa, 7, 1000));
    try std.testing.expectEqual(CloseAskOutcome.waiting, takeCloseAsk(7, 1000 + close_ask_wait_ms - 1));
    try std.testing.expectEqual(CloseAskOutcome.timed_out, takeCloseAsk(7, 1000 + close_ask_wait_ms));

    // sidecar 가 죽으면 묻던 닫기는 닫힌다(답할 곳이 없다 — 사용자는 닫기를 골랐다).
    try std.testing.expect(askClose(gpa, 7, 0));
    forgetSidecar(gpa);
    try std.testing.expectEqual(CloseAskOutcome.closed, takeCloseAsk(7, 0));
    // 엔진이 돌지 않으면 시한을 기다리지 않는다.
    try std.testing.expect(askClose(gpa, 7, 0));
    state = .off;
    try std.testing.expectEqual(CloseAskOutcome.timed_out, takeCloseAsk(7, 0));
    try std.testing.expect(!askClose(gpa, 7, 0));
}

test "permission requests share the dialog queue: one answer each, other answers cannot close them, a closing window dismisses" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        outbox_pending.deinit(gpa);
        outbox_pending = .empty;
        state = .off;
    }
    try surfaces.put(gpa, 7, .{ .record = .{ .surface_id = 7, .size = .{ .width = 10, .height = 10, .scale = 1 }, .hidden = false }, .created = true });
    apply(gpa, .{ .permission_request = .{ .browser = 7, .request = 1, .origin = "https://meet.example", .media = 0b11 } }, 0);
    const asked = nextDialog(7).?;
    try std.testing.expectEqual(DialogKind.permission, asked.kind);
    try std.testing.expectEqual(@as(u8, 0b11), asked.permission_media);
    try std.testing.expectEqualStrings("https://meet.example", asked.origin);
    const token = asked.token;
    // JS 대화상자·파일 선택의 답은 권한 요청을 닫지 못한다.
    replyDialog(gpa, 7, token, true, "", false, .program);
    replyFileDialog(gpa, 7, token, true, .program);
    try std.testing.expect(dialogPending(7, token) != null);
    try std.testing.expect(replyPermission(gpa, 7, token, .accept, .program));
    try std.testing.expect(!replyPermission(gpa, 7, token, .deny, .program)); // 두 번째 답은 무동작
    try std.testing.expect(dialogPending(7, token) == null);
    // 권한 답은 대화상자를 닫지 못한다.
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 2, .kind = .confirm, .origin = "", .message = "" } }, 0);
    const confirm = nextDialog(7).?.token;
    try std.testing.expect(!replyPermission(gpa, 7, confirm, .accept, .program));
    try std.testing.expect(dialogPending(7, confirm) != null);
    replyDialog(gpa, 7, confirm, false, "", false, .program);
    // 창이 닫히면 그 창이 띄운 권한 요청은 「못 물음」으로(차단은 기억되고 닫기는 embargo 를 쌓는다), 상한을 넘은 요청·모르는
    // 탭도 「못 물음」으로.
    apply(gpa, .{ .permission_request = .{ .browser = 7, .request = 3, .origin = "", .kinds = ws.message.PermissionKind.notifications.bit() } }, 0);
    const notif = nextDialog(7).?;
    try std.testing.expectEqual(ws.message.PermissionKind.notifications.bit(), notif.permission_kinds);
    markDialogShown(7, notif.token, 11);
    cancelDialogsShownBy(gpa, 11);
    for (4..9) |r| apply(gpa, .{ .permission_request = .{ .browser = 7, .request = @intCast(r), .origin = "", .kinds = 1 } }, 0);
    apply(gpa, .{ .permission_request = .{ .browser = 99, .request = 10, .origin = "", .kinds = 1 } }, 0);
    // 페이지가 옮겨 가 요청이 사라지면 답을 보내지 않는다.
    apply(gpa, .{ .dialog_closed = .{ .browser = 7, .request = 4 } }, 0);

    var frames: [16]Message = undefined;
    const n = sentFrames(&frames);
    try std.testing.expectEqual(@as(usize, 5), n);
    try std.testing.expect(frames[0].permission_reply.request == 1 and frames[0].permission_reply.result == .accept);
    try std.testing.expect(frames[1].dialog_reply.request == 2 and !frames[1].dialog_reply.accept);
    try std.testing.expect(frames[2].permission_reply.request == 3 and frames[2].permission_reply.result == .ignore);
    try std.testing.expect(frames[3].permission_reply.request == 8 and frames[3].permission_reply.result == .ignore);
    try std.testing.expect(frames[4].permission_reply.request == 10 and frames[4].permission_reply.result == .ignore);
    try std.testing.expectEqual(@as(usize, 3), surfaces.getPtr(7).?.dialogs.items.len);
}

test "remembered location requests skip the sheet only for origins the user allowed in maru, take coordinates before the allow" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        outbox_pending.deinit(gpa);
        outbox_pending = .empty;
        forgetAllLocations(gpa);
        state = .off;
    }
    try surfaces.put(gpa, 7, .{ .record = .{ .surface_id = 7, .size = .{ .width = 10, .height = 10, .scale = 1 }, .hidden = false }, .created = true });
    const geo = ws.message.PermissionKind.geolocation.bit();
    const site = "https://maps.example";
    // sidecar 가 「기억된 허용」이라 해도 maru 가 기록하지 않은 출처면 sheet 로 묻는다(적대 검증 — 장악된 sidecar).
    apply(gpa, .{ .permission_request = .{ .browser = 7, .request = 1, .origin = site, .kinds = geo, .remembered = true } }, 0);
    try std.testing.expect(nextLocation(11) == null);
    const asked = nextDialog(7).?;
    try std.testing.expect(!asked.remembered);
    // sheet 에서 허용하면 좌표를 먼저 걸고 허용한다 — 그 출처가 기록된다.
    try std.testing.expect(replyLocation(gpa, 7, asked.token, .{ .latitude = 37.5, .longitude = 127, .accuracy = 30 }, .accept, .program));
    try std.testing.expect(!replyLocation(gpa, 7, asked.token, null, .accept, .program)); // 두 번째 답은 무동작
    // 이제 그 출처의 기억된 요청은 sheet 를 건너뛰고 창 하나가 맡는다. 빈 출처·다른 출처는 여전히 sheet.
    apply(gpa, .{ .permission_request = .{ .browser = 7, .request = 2, .origin = site, .kinds = geo, .remembered = true } }, 0);
    apply(gpa, .{ .permission_request = .{ .browser = 7, .request = 3, .origin = "", .kinds = geo, .remembered = true } }, 0);
    const loc = nextLocation(11).?;
    try std.testing.expect(nextLocation(12) == null);
    // (대기열 원소를 가리키는 포인터는 다음 요청이 오면 무효다 — 값으로 떠 둔다.)
    const blank = nextDialog(7).?;
    try std.testing.expect(blank.request == 3 and !blank.remembered);
    const blank_token = blank.token;
    // 범위를 벗어난 좌표는 「없음」으로.
    try std.testing.expect(replyLocation(gpa, 7, loc.token, .{ .latitude = 91, .longitude = 0, .accuracy = 5 }, .accept, .program));
    // 맡은 창이 닫히면 기억된 요청은 끝내지 않고 맡음만 푼다 — 다른 창이 맡는다.
    apply(gpa, .{ .permission_request = .{ .browser = 7, .request = 4, .origin = site, .kinds = geo, .remembered = true } }, 0);
    const held = nextLocation(11).?;
    cancelDialogsShownBy(gpa, 11);
    try std.testing.expectEqual(held.token, nextLocation(12).?.token);
    // 다른 탭(8)이 같은 출처를 「기억된 허용」으로 청해도 sheet 로 — 허용은 허용한 탭에 묶인다(장악된 sidecar 가 탭 번호를 흉내 내도).
    try surfaces.put(gpa, 8, .{ .record = .{ .surface_id = 8, .size = .{ .width = 10, .height = 10, .scale = 1 }, .hidden = false }, .created = true });
    apply(gpa, .{ .permission_request = .{ .browser = 8, .request = 8, .origin = site, .kinds = geo, .remembered = true } }, 0);
    const other_tab = nextDialog(8).?;
    try std.testing.expect(!other_tab.remembered);
    const other_tab_token = other_tab.token;
    // 차단하면 기록에서 빠지고, 좌표를 기다리던 같은 출처의 허용(탭 8)은 늦게 와도 허용이 되지 않는다(못 물음).
    try std.testing.expect(replyPermission(gpa, 7, blank_token, .deny, .program));
    apply(gpa, .{ .permission_request = .{ .browser = 7, .request = 5, .origin = site, .kinds = geo } }, 0);
    try std.testing.expect(replyPermission(gpa, 7, nextDialog(7).?.token, .deny, .program));
    try std.testing.expect(replyLocation(gpa, 8, other_tab_token, .{ .latitude = 1, .longitude = 1, .accuracy = 1 }, .accept, .program));
    try std.testing.expect(!locationAllowed(8, site));
    apply(gpa, .{ .permission_request = .{ .browser = 7, .request = 6, .origin = site, .kinds = geo, .remembered = true } }, 0);
    try std.testing.expect(!nextDialog(7).?.remembered);
    apply(gpa, .{ .permission_request = .{ .browser = 99, .request = 7, .origin = site, .kinds = geo, .remembered = true } }, 0);

    var frames: [16]Message = undefined;
    const n = sentFrames(&frames);
    try std.testing.expectEqual(@as(usize, 8), n);
    try std.testing.expect(frames[0].geolocation.request == 1 and frames[0].geolocation.available and frames[0].geolocation.latitude == 37.5);
    try std.testing.expect(frames[1].permission_reply.request == 1 and frames[1].permission_reply.result == .accept);
    try std.testing.expect(frames[2].geolocation.request == 2 and !frames[2].geolocation.available);
    try std.testing.expect(frames[3].permission_reply.request == 2 and frames[3].permission_reply.result == .accept);
    try std.testing.expect(frames[4].permission_reply.request == 3 and frames[4].permission_reply.result == .deny);
    try std.testing.expect(frames[5].permission_reply.request == 5 and frames[5].permission_reply.result == .deny);
    try std.testing.expect(frames[6].permission_reply.request == 8 and frames[6].permission_reply.result == .ignore);
    // 모르는 탭(99)은 maru 가 기록하지 않았으니 sidecar 의 표시만으로는 못 물음.
    try std.testing.expect(frames[7].permission_reply.request == 7 and frames[7].permission_reply.result == .ignore);
}

test "web notifications queue per tab, drop the oldest past the cap, and a click reaches only its own tab" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        outbox_pending.deinit(gpa);
        outbox_pending = .empty;
        shown_notes = @as([shown_notes.len]?ShownNote, @splat(null));
        state = .off;
    }
    try surfaces.put(gpa, 7, .{ .record = .{ .surface_id = 7, .size = .{ .width = 10, .height = 10, .scale = 1 }, .hidden = false }, .created = true });
    try surfaces.put(gpa, 8, .{ .record = .{ .surface_id = 8, .size = .{ .width = 10, .height = 10, .scale = 1 }, .hidden = false }, .created = true });
    for (1..11) |i| apply(gpa, .{ .web_notification = .{ .browser = 7, .notification = @intCast(i), .origin = "https://chat.example", .title = "t", .body = "b" } }, 0);
    apply(gpa, .{ .web_notification = .{ .browser = 99, .notification = 1, .origin = "https://a.b", .title = "t" } }, 0); // 모르는 탭
    // 상한 8 — 오래된 둘(1·2)은 버려졌다.
    const first = takeWebNotification(7).?;
    defer first.free(gpa);
    try std.testing.expectEqual(@as(u32, 3), first.notification);
    try std.testing.expectEqualStrings("https://chat.example", first.origin);
    // 다른 탭(8)의 이름으로 누르거나 모르는 번호로 누르면 무동작, 제 탭으로 누르면 sidecar 번호로 간다.
    clickWebNotification(gpa, 8, first.token);
    clickWebNotification(gpa, 7, first.token +% 12345);
    clickWebNotification(gpa, 7, first.token);
    var frames: [4]Message = undefined;
    try std.testing.expectEqual(@as(usize, 1), sentFrames(&frames));
    try std.testing.expectEqual(@as(u32, 3), frames[0].web_notification_click.notification);
    // sidecar 가 죽으면(`crashed` 가 부르는 그 정리) 옛 번호로는 누르지 못하고, 아직 내보내지 않은 알림도 사라진다(새
    // sidecar 의 같은 번호를 누르지 않게).
    const second = takeWebNotification(7).?;
    defer second.free(gpa);
    forgetSidecar(gpa);
    clickWebNotification(gpa, 7, first.token);
    clickWebNotification(gpa, 7, second.token);
    try std.testing.expectEqual(@as(usize, 1), sentFrames(&frames)); // 앞의 그 하나뿐 — 새로 나간 것이 없다
    try std.testing.expect(takeWebNotification(7) == null);
}

test "context menus wait for a window, are answered exactly once, and a menu nobody picks up or that has no items is cancelled (W6c②)" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        outbox_pending.deinit(gpa);
        outbox_pending = .empty;
        state = .off;
    }
    try surfaces.put(gpa, 7, .{ .record = .{ .surface_id = 7, .size = .{ .width = 10, .height = 10, .scale = 1 }, .hidden = false }, .created = true });
    var frames: [8]Message = undefined;
    // 오면 기다린다 — 답은 아직 없다. 창이 가져가 고르면 그 명령이 한 번 간다(두 번째 답은 무동작).
    apply(gpa, .{ .context_menu = .{ .browser = 7, .menu = 4, .point = .{ .x = 1, .y = 2 }, .flags = .{ .editable = true, .can_select_all = true } } }, 0);
    try std.testing.expectEqual(@as(usize, 0), sentFrames(&frames));
    const taken = takeContextMenu(7).?;
    try std.testing.expectEqual(@as(u32, 4), taken.menu);
    try std.testing.expect(takeContextMenu(7) == null); // 한 창만
    try std.testing.expect(contextMenuOpen(7, 4));
    answerContextMenu(gpa, 7, 4, .select_all);
    answerContextMenu(gpa, 7, 4, .cancel);
    try std.testing.expectEqual(@as(usize, 1), sentFrames(&frames));
    try std.testing.expectEqual(ws.message.ContextMenuCommandKind.select_all, frames[0].context_menu_command.command);
    // 띄운 뒤 sidecar 가 닫으면 열려 있지 않고, 그 뒤 답은 보내지 않는다.
    apply(gpa, .{ .context_menu = .{ .browser = 7, .menu = 5, .point = .{ .x = 1, .y = 2 }, .flags = .{} } }, 0);
    _ = takeContextMenu(7).?;
    apply(gpa, .{ .context_menu_closed = .{ .browser = 7, .menu = 5 } }, 0);
    try std.testing.expect(!contextMenuOpen(7, 5));
    answerContextMenu(gpa, 7, 5, .reload);
    try std.testing.expectEqual(@as(usize, 1), sentFrames(&frames));
    // 아무 창도 가져가지 않으면 2 초 뒤 취소, 항목이 없으면(DevTools 화면의 빈 곳) 곧바로 취소, 모르는 탭도 곧바로 취소.
    apply(gpa, .{ .context_menu = .{ .browser = 7, .menu = 6, .point = .{ .x = 1, .y = 2 }, .flags = .{ .selection = true, .can_copy = true }, .selection = "글" } }, 1_000);
    try std.testing.expectEqualStrings("글", contextMenuSelection(7, 6));
    expireContextMenus(gpa, 2_500);
    try std.testing.expectEqual(@as(usize, 1), sentFrames(&frames));
    expireContextMenus(gpa, 3_100);
    try std.testing.expectEqual(@as(usize, 2), sentFrames(&frames));
    try std.testing.expectEqual(ws.message.ContextMenuCommandKind.cancel, frames[1].context_menu_command.command);
    try surfaces.put(gpa, 20, .{ .record = .{ .surface_id = 20, .size = .{ .width = 10, .height = 10, .scale = 1 }, .hidden = false }, .created = true, .devtools_of = 7 });
    apply(gpa, .{ .context_menu = .{ .browser = 20, .menu = 7, .point = .{ .x = 1, .y = 2 }, .flags = .{ .can_go_back = true } } }, 0);
    apply(gpa, .{ .context_menu = .{ .browser = 99, .menu = 8, .point = .{ .x = 1, .y = 2 }, .flags = .{} } }, 0);
    try std.testing.expectEqual(@as(usize, 4), sentFrames(&frames));
    try std.testing.expectEqual(@as(u32, 7), frames[2].context_menu_command.menu);
    try std.testing.expectEqual(@as(u32, 8), frames[3].context_menu_command.menu);
    try std.testing.expect(takeContextMenu(7) == null);
    // 아직 안 띄운 메뉴를 sidecar 가 닫으면 지운다(답 없음).
    apply(gpa, .{ .context_menu = .{ .browser = 7, .menu = 9, .point = .{ .x = 1, .y = 2 }, .flags = .{} } }, 0);
    apply(gpa, .{ .context_menu_closed = .{ .browser = 7, .menu = 9 } }, 0);
    try std.testing.expect(takeContextMenu(7) == null);
    try std.testing.expectEqual(@as(usize, 4), sentFrames(&frames));
    // 아직 안 띄운 메뉴는 열려 있지 않고 답도 가지 않는다 — sidecar 를 다시 띄운 뒤 같은 번호가 오면 옛 NSMenu 를 거둬야 한다.
    apply(gpa, .{ .context_menu = .{ .browser = 7, .menu = 10, .point = .{ .x = 1, .y = 2 }, .flags = .{} } }, 0);
    try std.testing.expect(!contextMenuOpen(7, 10));
    answerContextMenu(gpa, 7, 10, .reload);
    try std.testing.expectEqual(@as(usize, 4), sentFrames(&frames));
    _ = takeContextMenu(7).?;
    try std.testing.expect(contextMenuOpen(7, 10));
}

test "drags send their pieces before enter, split long text at character boundaries, drop bad paths, and are forgotten when the sidecar or browser goes (W6d①)" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        outbox_pending.deinit(gpa);
        outbox_pending = .empty;
        state = .off;
    }
    try surfaces.put(gpa, 7, .{ .record = .{ .surface_id = 7, .size = .{ .width = 10, .height = 10, .scale = 1 }, .hidden = false } });
    var frames: [32]Message = undefined;
    const at: ws.message.Point = .{ .x = 3, .y = 4 };
    // 아직 만들어지지 않은 탭은 받지 않는다.
    try std.testing.expect(!dragEnter(gpa, 7, .{ .paths = &.{"/a"} }, at, .{}, 1));
    surfaces.getPtr(7).?.created = true;
    // 상대·제어 문자 경로는 빠지고, 글은 조각마다 상한 안·글자 경계(3 바이트 「가」)로 나뉘며 제어 문자는 공백이 된다.
    const long = array_repeat.repeat("가", (ws.wire.max_ime_text_bytes / 3 + 1));
    try std.testing.expect(dragEnter(gpa, 7, .{ .paths = &.{ "/ok", "rel", "/bad\nname" }, .text = long ++ "\x07끝", .url = "https://a.b/", .url_title = "제목\x1b" }, at, .{}, 0xFF));
    const n = sentFrames(&frames);
    try std.testing.expectEqual(@as(usize, 6), n);
    try std.testing.expectEqualStrings("/ok", frames[0].drag_data.bytes);
    try std.testing.expectEqual(ws.message.DragDataKind.text, frames[1].drag_data.kind);
    try std.testing.expect(frames[1].drag_data.bytes.len <= ws.wire.max_ime_text_bytes and frames[1].drag_data.bytes.len % 3 == 0);
    try std.testing.expect(std.mem.endsWith(u8, frames[2].drag_data.bytes, "가 끝"));
    try std.testing.expectEqual(long.len + 4, frames[1].drag_data.bytes.len + frames[2].drag_data.bytes.len);
    try std.testing.expectEqualStrings("https://a.b/", frames[3].drag_data.bytes);
    try std.testing.expectEqualStrings("제목 ", frames[4].drag_data.bytes);
    try std.testing.expectEqual(ws.message.DragTargetKind.enter, frames[5].drag_target.kind);
    try std.testing.expectEqual(ws.message.drag_operation_mask, frames[5].drag_target.allowed); // 쓰지 않는 비트는 떼고 보낸다
    // 페이지가 알린 동작은 그 끌기에만 — 놓으면 drop 이 가고 더는 over·drop 을 보내지 않는다.
    apply(gpa, .{ .drag_operation = .{ .browser = 7, .operation = 1 } }, 0);
    try std.testing.expectEqual(@as(u32, 1), dragOperation(7));
    dragOver(gpa, 7, at, .{}, 1);
    try std.testing.expect(dragDrop(gpa, 7, at, .{}));
    try std.testing.expect(!dragDrop(gpa, 7, at, .{}));
    dragOver(gpa, 7, at, .{}, 1);
    try std.testing.expectEqual(@as(u32, 0), dragOperation(7));
    try std.testing.expectEqual(@as(usize, 8), sentFrames(&frames));
    try std.testing.expectEqual(ws.message.DragTargetKind.over, frames[6].drag_target.kind);
    try std.testing.expectEqual(ws.message.DragTargetKind.drop, frames[7].drag_target.kind);
    // enter 뒤 렌더러가 죽으면 잊는다(sidecar 도 잊었다 — 옛 동작을 돌려주거나 놓기를 받았다고 하지 않게), sidecar 가 다시
    // 떠도, 브라우저가 닫혀도.
    try std.testing.expect(dragEnter(gpa, 7, .{}, at, .{}, 1));
    apply(gpa, .{ .drag_operation = .{ .browser = 7, .operation = 1 } }, 0);
    apply(gpa, .{ .renderer_gone = .{ .browser = 7, .reason = .crashed } }, 0);
    try std.testing.expect(!dragEntered(7));
    try std.testing.expectEqual(@as(u32, 0), dragOperation(7));
    try std.testing.expect(!dragDrop(gpa, 7, at, .{}));
    try std.testing.expect(dragEnter(gpa, 7, .{}, at, .{}, 1));
    forgetSidecar(gpa);
    try std.testing.expect(!dragDrop(gpa, 7, at, .{}));
    dragLeave(gpa, 7);
    try std.testing.expect(dragEnter(gpa, 7, .{}, at, .{}, 1));
    apply(gpa, .{ .browser_closed = 7 }, 0);
    try std.testing.expect(!dragDrop(gpa, 7, at, .{}));
    try std.testing.expectEqual(@as(usize, 11), sentFrames(&frames)); // enter 세 번뿐
}

test "page drags gather their pieces, are taken by one window, answered once with an allowed operation, expire when nobody takes them, and are dropped when the sidecar goes (W6d②)" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        outbox_pending.deinit(gpa);
        outbox_pending = .empty;
        state = .off;
    }
    try surfaces.put(gpa, 7, .{ .record = .{ .surface_id = 7, .size = .{ .width = 10, .height = 10, .scale = 1 }, .hidden = false }, .created = true });
    var frames: [16]Message = undefined;
    // 조각만 온 끌기는 아직 가져갈 수 없다. 글은 이어 붙고, 주소는 마지막 것.
    apply(gpa, .{ .drag_out_data = .{ .browser = 7, .drag = 3, .kind = .text, .bytes = "ab" } }, 0);
    apply(gpa, .{ .drag_out_data = .{ .browser = 7, .drag = 3, .kind = .text, .bytes = "c" } }, 0);
    apply(gpa, .{ .drag_out_data = .{ .browser = 7, .drag = 3, .kind = .url, .bytes = "https://x/" } }, 0);
    apply(gpa, .{ .drag_out_data = .{ .browser = 7, .drag = 3, .kind = .url, .bytes = "https://y/" } }, 0);
    try std.testing.expect(takeDragOut(7) == null);
    apply(gpa, .{ .drag_out = .{ .browser = 7, .drag = 3, .allowed = 1 | 16, .point = .{ .x = 4, .y = 5 } } }, 100);
    try std.testing.expect(!dragOutAlive(3)); // 아직 아무 창도 안 가져갔다
    // `drag_out` 뒤 조각은 쓰지 않는다.
    apply(gpa, .{ .drag_out_data = .{ .browser = 7, .drag = 3, .kind = .text, .bytes = "late" } }, 0);
    const taken = takeDragOut(7).?;
    try std.testing.expectEqualStrings("abc", taken.text.items);
    try std.testing.expectEqualStrings("https://y/", taken.url.items);
    try std.testing.expect(takeDragOut(7) == null); // 한 창만
    try std.testing.expect(dragOutAlive(3) and !dragOutAlive(4) and !dragOutAlive(0));
    // 가져간 끌기는 만료되지 않는다. 답은 허용 동작 안의 하나로, 한 번만.
    expireDragOuts(gpa, 100 + drag_out_pickup_ms + 1);
    try std.testing.expectEqual(@as(usize, 0), sentFrames(&frames));
    try std.testing.expect(endDragOut(gpa, 7, 3, .{ .x = 1, .y = 2 }, 2 | 16));
    try std.testing.expect(!endDragOut(gpa, 7, 3, .{ .x = 1, .y = 2 }, 1));
    try std.testing.expect(!dragOutAlive(3)); // 끝난 끌기 — maru 안 놓기는 pasteboard 로
    try std.testing.expectEqual(@as(usize, 1), sentFrames(&frames));
    try std.testing.expectEqual(@as(u32, 16), frames[0].drag_source_end.operation); // 링크(2)는 허용 밖이라 빠진다
    // 아무 창도 가져가지 않으면 시작 자리·취소로 답한다.
    apply(gpa, .{ .drag_out = .{ .browser = 7, .drag = 4, .allowed = 1, .point = .{ .x = 9, .y = 8 } } }, 1_000);
    expireDragOuts(gpa, 1_000 + drag_out_pickup_ms);
    try std.testing.expectEqual(@as(usize, 1), sentFrames(&frames));
    expireDragOuts(gpa, 1_000 + drag_out_pickup_ms + 1);
    try std.testing.expectEqual(@as(usize, 2), sentFrames(&frames));
    try std.testing.expectEqual(@as(u32, 0), frames[1].drag_source_end.operation);
    try std.testing.expectEqual(@as(i32, 9), frames[1].drag_source_end.point.x);
    // 새 번호의 조각은 앞 끌기를 버린다(sidecar 가 끝냈다 — 답하지 않는다). sidecar 가 다시 뜨거나 브라우저가 닫히면 버린다.
    apply(gpa, .{ .drag_out = .{ .browser = 7, .drag = 5, .allowed = 1, .point = .{ .x = 0, .y = 0 } } }, 2_000);
    apply(gpa, .{ .drag_out_data = .{ .browser = 7, .drag = 6, .kind = .text, .bytes = "n" } }, 2_000);
    try std.testing.expect(!endDragOut(gpa, 7, 5, .{ .x = 0, .y = 0 }, 1));
    apply(gpa, .{ .drag_out = .{ .browser = 7, .drag = 6, .allowed = 1, .point = .{ .x = 0, .y = 0 } } }, 2_000);
    forgetSidecar(gpa);
    try std.testing.expect(takeDragOut(7) == null);
    apply(gpa, .{ .drag_out = .{ .browser = 7, .drag = 7, .allowed = 1, .point = .{ .x = 0, .y = 0 } } }, 3_000);
    apply(gpa, .{ .browser_closed = 7 }, 3_000);
    expireDragOuts(gpa, 9_000);
    try std.testing.expectEqual(@as(usize, 2), sentFrames(&frames)); // 버린 것에는 답하지 않는다
}

test "new tabs a page opens queue per tab in order, only for http(s), one per user input maru sent, at most four, and expire unpicked (W6e)" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        outbox_pending.deinit(gpa);
        outbox_pending = .empty;
        state = .off;
    }
    try surfaces.put(gpa, 7, .{ .record = .{ .surface_id = 7, .size = .{ .width = 10, .height = 10, .scale = 1 }, .hidden = false }, .created = true });
    try std.testing.expect(!newTabPending(7));
    const s7 = surfaces.getPtr(7).?;
    // maru 가 이 탭에 사용자 입력을 보내지 않았으면 sidecar 가 보낸 새 탭도 받지 않는다.
    apply(gpa, .{ .open_tab = .{ .browser = 7, .placement = .foreground, .url = "https://a.example/0" } }, 0);
    try std.testing.expect(!newTabPending(7));
    state = .running;
    try std.testing.expect(sendInput(gpa, .{ .mouse = .{ .browser = 7, .kind = .move, .point = .{ .x = 1, .y = 1 } } }));
    try std.testing.expect(sendInput(gpa, .{ .key = .{ .browser = 7, .kind = .raw_down, .windows_key_code = 0, .native_key_code = 0x35, .character = 0x1b, .unmodified_character = 0x1b } })); // maru 의 Esc(macOS 코드만)
    try std.testing.expect(!s7.new_tab_credits.any()); // 이동·Esc 는 사용자 활성화가 아니다
    try std.testing.expect(sendInput(gpa, .{ .mouse = .{ .browser = 7, .kind = .down, .point = .{ .x = 1, .y = 1 }, .click_count = 1 } }));
    try std.testing.expect(s7.new_tab_credits.any());
    apply(gpa, .{ .open_tab = .{ .browser = 7, .placement = .foreground, .url = "https://a.example/1" } }, 0);
    apply(gpa, .{ .open_tab = .{ .browser = 9, .placement = .foreground, .url = "https://a.example/x" } }, 0); // 모르는 탭
    // maru 가 다시 거른다 — sidecar 가 걸렀어도.
    apply(gpa, .{ .open_tab = .{ .browser = 7, .placement = .foreground, .url = "https://a.example/again" } }, 0); // 장을 썼다
    s7.new_tab_credits.grant(0);
    apply(gpa, .{ .open_tab = .{ .browser = 7, .placement = .foreground, .url = "about:blank" } }, 0);
    apply(gpa, .{ .open_tab = .{ .browser = 7, .placement = .foreground, .url = "file:///etc/hosts" } }, 0);
    try std.testing.expect(s7.new_tab_credits.any()); // 거른 주소는 장을 쓰지 않는다
    try std.testing.expect(sendInput(gpa, .{ .key = .{ .browser = 7, .kind = .raw_down, .windows_key_code = 'A', .native_key_code = 0, .character = 'a', .unmodified_character = 'a' } }));
    apply(gpa, .{ .open_tab = .{ .browser = 7, .placement = .background, .url = "http://b.example/2" } }, 10);
    try std.testing.expect(newTabPending(7));
    try std.testing.expect(!newTabPending(9));
    var first = takeNewTab(7).?;
    try std.testing.expectEqualStrings("https://a.example/1", first.url);
    try std.testing.expectEqual(ws.message.NewTabPlacement.foreground, first.placement);
    gpa.free(first.url);
    first = takeNewTab(7).?;
    try std.testing.expectEqualStrings("http://b.example/2", first.url);
    try std.testing.expectEqual(ws.message.NewTabPlacement.background, first.placement);
    gpa.free(first.url);
    try std.testing.expect(takeNewTab(7) == null);
    // 넷까지만 쥔다.
    for (0..6) |_| {
        s7.new_tab_credits.grant(100);
        apply(gpa, .{ .open_tab = .{ .browser = 7, .placement = .background, .url = "https://c.example/" } }, 100);
    }
    try std.testing.expectEqual(@as(usize, max_new_tabs), surfaces.getPtr(7).?.new_tabs.items.len);
    // 아무 창도 꺼내 가지 않으면 버린다(새로 온 것은 남는다).
    s7.new_tab_credits.grant(5_100);
    apply(gpa, .{ .open_tab = .{ .browser = 7, .placement = .background, .url = "https://d.example/" } }, 5_100);
    expireNewTabs(gpa, 100 + new_tab_pickup_ms);
    try std.testing.expectEqual(@as(usize, max_new_tabs), surfaces.getPtr(7).?.new_tabs.items.len);
    expireNewTabs(gpa, 101 + new_tab_pickup_ms);
    try std.testing.expectEqual(@as(usize, 0), surfaces.getPtr(7).?.new_tabs.items.len); // 넘친 d 는 처음부터 버렸다
    s7.new_tab_credits.grant(6_000);
    apply(gpa, .{ .open_tab = .{ .browser = 7, .placement = .background, .url = "https://e.example/" } }, 6_000);
    try std.testing.expect(newTabPending(7)); // 탭이 사라지면 freeSurface 가 놓는다(testing allocator 가 샌 것을 잡는다)
}

test "a new window opens only right after the menu's open-link-in-new-window answer, once; page input and the new-tab menu never admit one (W6h①)" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        outbox_pending.deinit(gpa);
        outbox_pending = .empty;
        state = .off;
    }
    try surfaces.put(gpa, 7, .{ .record = .{ .surface_id = 7, .size = .{ .width = 10, .height = 10, .scale = 1 }, .hidden = false }, .created = true });
    state = .running;
    const s7 = surfaces.getPtr(7).?;
    const now = monotonicNow();
    // 페이지 입력의 장으로는 새 창을 받지 않는다.
    try std.testing.expect(sendInput(gpa, .{ .mouse = .{ .browser = 7, .kind = .down, .point = .{ .x = 1, .y = 1 }, .click_count = 1 } }));
    apply(gpa, .{ .open_tab = .{ .browser = 7, .placement = .new_window, .url = "https://a.example/w0" } }, now);
    try std.testing.expect(!newTabPending(7));
    try std.testing.expect(s7.new_tab_credits.any()); // 새 창 자리는 새 탭 장을 쓰지 않는다
    // 메뉴를 받고 띄운 뒤 「새 창에서 링크 열기」로 답한다.
    const link: ws.message.ContextMenuFlags = .{ .link = true, .link_openable = true };
    apply(gpa, .{ .context_menu = .{ .browser = 7, .menu = 3, .point = .{ .x = 1, .y = 1 }, .flags = link } }, now);
    try std.testing.expect(takeContextMenu(7) != null);
    answerContextMenu(gpa, 7, 3, .open_link_new_window);
    try std.testing.expect(s7.new_window_credit_ms != 0);
    apply(gpa, .{ .open_tab = .{ .browser = 7, .placement = .new_window, .url = "file:///etc/hosts" } }, monotonicNow()); // 거른 주소는 장을 쓰지 않는다
    try std.testing.expect(s7.new_window_credit_ms != 0);
    apply(gpa, .{ .open_tab = .{ .browser = 7, .placement = .new_window, .url = "https://a.example/w1" } }, monotonicNow());
    apply(gpa, .{ .open_tab = .{ .browser = 7, .placement = .new_window, .url = "https://a.example/w2" } }, monotonicNow()); // 한 번만
    var got = takeNewTab(7).?;
    try std.testing.expectEqualStrings("https://a.example/w1", got.url);
    try std.testing.expectEqual(ws.message.NewTabPlacement.new_window, got.placement);
    gpa.free(got.url);
    // 새 탭 장 하나는 아직 남았다(새 창이 쓰지 않았다) — 그것을 쓰고 비운다.
    apply(gpa, .{ .open_tab = .{ .browser = 7, .placement = .foreground, .url = "https://a.example/t" } }, monotonicNow());
    got = takeNewTab(7).?;
    gpa.free(got.url);
    try std.testing.expect(!newTabPending(7));
    // 메뉴 「새 탭에서 링크 열기」 답은 새 탭 장이지 새 창 장이 아니다. 오래된 새 창 장은 쓰지 못한다.
    apply(gpa, .{ .context_menu = .{ .browser = 7, .menu = 4, .point = .{ .x = 1, .y = 1 }, .flags = link } }, now);
    _ = takeContextMenu(7);
    answerContextMenu(gpa, 7, 4, .open_link_new_tab);
    apply(gpa, .{ .open_tab = .{ .browser = 7, .placement = .new_window, .url = "https://a.example/w3" } }, monotonicNow());
    try std.testing.expect(!newTabPending(7));
    s7.new_window_credit_ms = 1;
    apply(gpa, .{ .open_tab = .{ .browser = 7, .placement = .new_window, .url = "https://a.example/w4" } }, 1 + ws.new_tab.activation_ms + 1);
    try std.testing.expect(!newTabPending(7));
    // 닫힌 메뉴(sidecar 가 이미 닫았다)의 답은 장을 주지 않는다.
    s7.new_window_credit_ms = 0;
    apply(gpa, .{ .context_menu = .{ .browser = 7, .menu = 6, .point = .{ .x = 1, .y = 1 }, .flags = link } }, now);
    _ = takeContextMenu(7);
    apply(gpa, .{ .context_menu_closed = .{ .browser = 7, .menu = 6 } }, now);
    answerContextMenu(gpa, 7, 6, .open_link_new_window);
    try std.testing.expectEqual(@as(i64, 0), s7.new_window_credit_ms);
    // W6h②: 「새 탭에서 동영상 열기」 답도 새 탭 장을 주고, 그 메뉴가 열 수 없다고 보인 것(표지 꺼짐)에는 주지 않는다(심층 방어).
    s7.new_tab_credits = .{};
    apply(gpa, .{ .context_menu = .{ .browser = 7, .menu = 7, .point = .{ .x = 1, .y = 1 }, .flags = .{ .media = true, .media_video = true, .media_openable = true } } }, now);
    _ = takeContextMenu(7);
    answerContextMenu(gpa, 7, 7, .open_media_new_tab);
    try std.testing.expect(s7.new_tab_credits.any());
    s7.new_tab_credits = .{};
    apply(gpa, .{ .context_menu = .{ .browser = 7, .menu = 8, .point = .{ .x = 1, .y = 1 }, .flags = .{ .media = true, .media_video = true } } }, now);
    _ = takeContextMenu(7);
    answerContextMenu(gpa, 7, 8, .open_media_new_tab);
    try std.testing.expect(!s7.new_tab_credits.any());
    // 메뉴 「새 탭에서 이미지 열기」 답도 새 탭 장을 준다.
    s7.new_tab_credits = .{};
    apply(gpa, .{ .context_menu = .{ .browser = 7, .menu = 5, .point = .{ .x = 1, .y = 1 }, .flags = .{ .image = true, .image_openable = true } } }, now);
    _ = takeContextMenu(7);
    answerContextMenu(gpa, 7, 5, .open_image_new_tab);
    try std.testing.expect(s7.new_tab_credits.any());
    // 검색 탭은 maru 가 넣는다 — 장 없이, 앞 탭, 새 탭 주소 규칙대로.
    s7.new_tab_credits = .{};
    try std.testing.expect(queueSearchTab(gpa, 7, "https://www.google.com/search?q=a"));
    try std.testing.expect(!queueSearchTab(gpa, 7, "javascript:alert(1)"));
    try std.testing.expect(!queueSearchTab(gpa, 9, "https://www.google.com/search?q=a"));
    got = takeNewTab(7).?;
    try std.testing.expectEqual(ws.message.NewTabPlacement.foreground, got.placement);
    try std.testing.expectEqualStrings("https://www.google.com/search?q=a", got.url);
    gpa.free(got.url);
}

test "popups the sidecar made with a reserved id are adopted as tabs of their opener, or closed when they cannot be (W6f②)" {
    const gpa = std.testing.allocator;
    // `.starting` — 보내는 것이 outbox 에 남아 frame 으로 본다.
    state = .starting;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        orphan_popups.deinit(gpa);
        orphan_popups = .empty;
        popup_reserved_len = 0;
        outbox_pending.clearAndFree(gpa);
        state = .off;
    }
    const Frames = struct {
        buf: [64]Message = undefined,
        seen: usize = 0,
        /// 지난번 뒤로 새로 보낸 frame 들.
        fn fresh(self: *@This()) []const Message {
            const n = sentFrames(&self.buf);
            defer self.seen = n;
            return self.buf[self.seen..n];
        }
    };
    var f: Frames = .{};
    try surfaces.put(gpa, 7, .{ .record = .{ .surface_id = 7, .size = .{ .width = 300, .height = 200, .scale = 2 }, .hidden = false }, .created = true });
    reservePopupId(gpa, 100);
    reservePopupId(gpa, 101);
    var out = f.fresh();
    try std.testing.expectEqual(@as(usize, 2), out.len);
    try std.testing.expectEqual(@as(u64, 101), out[1].popup_reserve.browser);
    // 맡기지 않은 번호 — 붙이지 않고 그 번호만 닫는다. 이미 있는 탭의 번호면 닫지도 않는다(고장 난 sidecar 가 남의 탭을 닫지 못하게).
    apply(gpa, .{ .popup_created = .{ .opener = 7, .browser = 555, .placement = .foreground, .url = "https://a.example/" } }, 0);
    apply(gpa, .{ .popup_created = .{ .opener = 555, .browser = 7, .placement = .foreground, .url = "https://a.example/" } }, 0);
    out = f.fresh();
    try std.testing.expectEqual(@as(usize, 1), out.len);
    try std.testing.expectEqual(@as(u64, 555), out[0].destroy_browser);
    try std.testing.expect(surfaces.getPtr(7).?.created and !newTabPending(7));
    // 연 탭에 사용자 입력을 보내지 않았다 — 닫는다(그 번호는 쓰였다).
    apply(gpa, .{ .popup_created = .{ .opener = 7, .browser = 100, .placement = .foreground, .url = "https://a.example/" } }, 0);
    out = f.fresh();
    try std.testing.expect(out.len == 1 and out[0].destroy_browser == 100 and !surfaces.contains(100));
    // 누른 뒤 — 「만들어짐」 기록과 연 탭의 줄. 크기는 연 탭의 것으로 맞춘다(resize). 주소창은 미리 채우지 않는다(위조 — 4 차).
    surfaces.getPtr(7).?.new_tab_credits.grant(0);
    apply(gpa, .{ .popup_created = .{ .opener = 7, .browser = 101, .placement = .background, .url = "https://bank.example/login" } }, 0);
    out = f.fresh();
    try std.testing.expect(out.len == 1 and out[0].resize.browser == 101 and out[0].resize.size.scale == 2);
    const p = surfaces.getPtr(101).?;
    try std.testing.expect(p.created and p.popup_opener == 7 and p.url == null and !p.nav_dirty);
    try std.testing.expect(takeNavUpdate(101) == null);
    try std.testing.expectEqualStrings("https://bank.example/login", p.last_url.?);
    const taken = takeNewTab(7).?;
    try std.testing.expectEqual(@as(u64, 101), taken.adopt);
    try std.testing.expectEqual(ws.message.NewTabPlacement.background, taken.placement);
    gpa.free(taken.url);
    // 붙은 뒤 페이지가 닫았다 — 그 브라우저로 더 보내지 않고, 창이 한 번 꺼내 간다.
    apply(gpa, .{ .browser_closed = 101 }, 0);
    state = .running;
    try std.testing.expect(!sendInput(gpa, .{ .mouse = .{ .browser = 101, .kind = .down, .point = .{ .x = 1, .y = 1 }, .click_count = 1 } }));
    state = .starting;
    try std.testing.expect(takePageClosed(101) and !takePageClosed(101));
    // 유일한 탭이라 남기면 그 번호로 빈 보통 탭을 새로 만든다 — 처음 주소로 되살아나지 않고, 옛 연 탭을 잊는다.
    revivePageClosed(gpa, 101, false);
    const r = surfaces.getPtr(101).?;
    try std.testing.expect(!r.created and r.popup_opener == 0 and !r.page_closed);
    try std.testing.expectEqualStrings("about:blank", r.last_url.?);
    out = f.fresh();
    try std.testing.expect(out.len == 1 and out[0].create_browser.browser == 101);
    // 붙기 전에 닫혔다 — 줄에서 빼고 기록을 지운다.
    reservePopupId(gpa, 102);
    surfaces.getPtr(7).?.new_tab_credits.grant(0);
    apply(gpa, .{ .popup_created = .{ .opener = 7, .browser = 102, .placement = .foreground, .url = "https://a.example/b" } }, 0);
    try std.testing.expect(newTabPending(7));
    apply(gpa, .{ .browser_closed = 102 }, 0);
    try std.testing.expect(!newTabPending(7));
    closeOrphanPopups(gpa);
    try std.testing.expect(!surfaces.contains(102));
    // 아무 창도 붙이지 않으면 만료 — 닫는다.
    reservePopupId(gpa, 103);
    surfaces.getPtr(7).?.new_tab_credits.grant(0);
    apply(gpa, .{ .popup_created = .{ .opener = 7, .browser = 103, .placement = .foreground, .url = "https://a.example/c" } }, 0);
    expireNewTabs(gpa, new_tab_pickup_ms + 1);
    closeOrphanPopups(gpa);
    try std.testing.expect(!surfaces.contains(103) and !newTabPending(7));
    _ = f.fresh();
    // 장은 5 초(+ 전달 1 초) — 지난 장으로는 붙이지 않는다.
    reservePopupId(gpa, 109);
    surfaces.getPtr(7).?.new_tab_credits.grant(0);
    apply(gpa, .{ .popup_created = .{ .opener = 7, .browser = 109, .placement = .foreground, .url = "https://a.example/d" } }, ws.new_tab.activation_ms + ws.new_tab.Credits.transit_ms + 1);
    out = f.fresh();
    try std.testing.expect(out.len == 2 and out[1].destroy_browser == 109 and !surfaces.contains(109));
    // sidecar 를 잃거나 내려도 맡긴 번호를 잊는다(retire 가 잊지 않아 그 뒤로 이어 받기가 꺼졌다 — 2 차).
    reservePopupId(gpa, 104);
    forgetSidecar(gpa);
    state = .running;
    try std.testing.expectEqual(@as(usize, 2), popupIdsWanted());
    reservePopupId(gpa, 107);
    retire(gpa, 0); // 프로세스가 없다 — 상태만 내린다
    state = .running;
    try std.testing.expectEqual(@as(usize, 2), popupIdsWanted());
    // 맡긴 번호의 등록 실패는 그 번호를 거둔다(sidecar 가 닫았다 — 보내지 않는다).
    state = .starting;
    reservePopupId(gpa, 106);
    _ = f.fresh();
    apply(gpa, .{ .failure = .{ .browser = 106, .code = .browser_create_failed, .detail = "popup not adopted" } }, 0);
    try std.testing.expectEqual(@as(usize, 0), popup_reserved_len);
    try std.testing.expectEqual(@as(usize, 0), f.fresh().len);
    // 이어 받지 않은 탭도 maru 가 닫지 않았는데 닫히면(스크립트가 닫을 수 있는 탭) 창이 닫는다 — 죽은 번호로 남지 않게(4 차).
    apply(gpa, .{ .browser_closed = 7 }, 0);
    try std.testing.expect(takePageClosed(7) and !surfaces.getPtr(7).?.created);
    // 연 탭이 사라지면 아직 붙지 않은 팝업도 닫는다.
    surfaces.getPtr(7).?.created = true;
    reservePopupId(gpa, 108);
    surfaces.getPtr(7).?.new_tab_credits.grant(0);
    apply(gpa, .{ .popup_created = .{ .opener = 7, .browser = 108, .placement = .foreground, .url = "https://a.example/e" } }, 0);
    try std.testing.expect(surfaces.contains(108));
    destroy(gpa, 7);
    closeOrphanPopups(gpa);
    try std.testing.expect(!surfaces.contains(108));
}

test "dragged image files are fetched only when asked, gathered apart from the drag, checked against the announced size, and failed when the sidecar or browser goes (W6d③)" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        outbox_pending.deinit(gpa);
        outbox_pending = .empty;
        dropFileFetch(gpa);
        file_source = null;
        state = .off;
    }
    try surfaces.put(gpa, 7, .{ .record = .{ .surface_id = 7, .size = .{ .width = 10, .height = 10, .scale = 1 }, .hidden = false }, .created = true });
    var frames: [8]Message = undefined;
    // 파일을 받아 둔 끌기 — 내용은 아직 오지 않는다. 청하기 전에는 아무것도 보내지 않는다.
    apply(gpa, .{ .drag_out_data = .{ .browser = 7, .drag = 3, .kind = .file_name, .bytes = "cat.png" } }, 0);
    apply(gpa, .{ .drag_out = .{ .browser = 7, .drag = 3, .allowed = 1, .point = .{ .x = 0, .y = 0 }, .file_size = 5 } }, 0);
    try std.testing.expectEqual(@as(u32, 5), surfaces.getPtr(7).?.drag_out.?.file_size);
    try std.testing.expect(!requestDragFile(gpa, 4)); // 다른 번호
    // 끌기가 끝난 뒤에도 청할 수 있다(Finder 는 놓은 뒤 청한다). 청하기는 한 번만 나간다.
    _ = takeDragOut(7);
    try std.testing.expect(endDragOut(gpa, 7, 3, .{ .x = 0, .y = 0 }, 1));
    const before = sentFrames(&frames);
    try std.testing.expect(requestDragFile(gpa, 3));
    try std.testing.expect(requestDragFile(gpa, 3)); // 이미 청했다 — 다시 보내지 않는다
    try std.testing.expectEqual(before + 1, sentFrames(&frames));
    try std.testing.expectEqual(@as(u32, 3), frames[before].drag_file_request.drag);
    try std.testing.expectEqual(FileFetchState.pending, dragFile(3).state);
    // 조각은 끌기가 아니라 청한 것에 모인다. 알린 크기와 맞아야 ready.
    apply(gpa, .{ .drag_out_data = .{ .browser = 7, .drag = 3, .kind = .file_contents, .bytes = "ab" } }, 0);
    apply(gpa, .{ .drag_out_data = .{ .browser = 7, .drag = 3, .kind = .file_contents, .bytes = "cde" } }, 0);
    apply(gpa, .{ .drag_file_ready = .{ .browser = 7, .drag = 3, .size = 5, .ok = true } }, 0);
    try std.testing.expectEqual(FileFetchState.ready, dragFile(3).state);
    try std.testing.expectEqualStrings("abcde", dragFile(3).bytes);
    releaseDragFile(gpa, 3);
    try std.testing.expectEqual(FileFetchState.failed, dragFile(3).state);
    // 크기가 모자라면·넘치면·sidecar 가 실패를 알리면 실패.
    try std.testing.expect(requestDragFile(gpa, 3));
    apply(gpa, .{ .drag_out_data = .{ .browser = 7, .drag = 3, .kind = .file_contents, .bytes = "ab" } }, 0);
    apply(gpa, .{ .drag_file_ready = .{ .browser = 7, .drag = 3, .size = 5, .ok = true } }, 0);
    try std.testing.expectEqual(FileFetchState.failed, dragFile(3).state);
    try std.testing.expect(requestDragFile(gpa, 3)); // 실패한 것은 다시 청할 수 있다
    apply(gpa, .{ .drag_out_data = .{ .browser = 7, .drag = 3, .kind = .file_contents, .bytes = "abcdef" } }, 0);
    try std.testing.expectEqual(FileFetchState.failed, dragFile(3).state); // 알린 크기보다 많다
    try std.testing.expect(requestDragFile(gpa, 3));
    apply(gpa, .{ .drag_file_ready = .{ .browser = 7, .drag = 3, .size = 0, .ok = false } }, 0);
    try std.testing.expectEqual(FileFetchState.failed, dragFile(3).state);
    // 다른 번호의 늦은 조각은 섞이지 않는다.
    try std.testing.expect(requestDragFile(gpa, 3));
    apply(gpa, .{ .drag_out_data = .{ .browser = 7, .drag = 2, .kind = .file_contents, .bytes = "zzzzz" } }, 0);
    try std.testing.expectEqual(@as(usize, 0), file_fetch.?.contents.items.len);
    // 브라우저가 닫히면·sidecar 가 다시 뜨면 실패하고 다시 청할 수 없다.
    apply(gpa, .{ .browser_closed = 7 }, 0);
    try std.testing.expectEqual(FileFetchState.failed, dragFile(3).state);
    try std.testing.expect(!requestDragFile(gpa, 3));
    surfaces.getPtr(7).?.created = true; // 닫힌 브라우저로는 청하지 않는다(W6f②) — 다시 만들어졌다고 둔다
    apply(gpa, .{ .drag_out = .{ .browser = 7, .drag = 5, .allowed = 1, .point = .{ .x = 0, .y = 0 }, .file_size = 5 } }, 0);
    try std.testing.expect(requestDragFile(gpa, 5));
    forgetSidecar(gpa);
    try std.testing.expectEqual(FileFetchState.failed, dragFile(5).state);
    try std.testing.expect(!requestDragFile(gpa, 5)); // 새 sidecar 는 그 파일을 모른다
}

test "file chooser answers: bad paths are dropped, a JS answer cannot close a file request, crash drops everything" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        outbox_pending.deinit(gpa);
        outbox_pending = .empty;
        state = .off;
    }
    try surfaces.put(gpa, 7, .{ .record = .{ .surface_id = 7, .size = .{ .width = 10, .height = 10, .scale = 1 }, .hidden = false }, .created = true });
    apply(gpa, .{ .file_dialog = .{ .browser = 7, .request = 5, .mode = .open_multiple, .accept = ".png" } }, 0);
    const file = nextDialog(7).?;
    try std.testing.expectEqualStrings(".png", file.accept);
    const token = file.token;
    fileDialogPath(gpa, 7, token, "relative/a.png"); // 절대 경로가 아니다 — 버린다
    fileDialogPath(gpa, 7, token, "/a\nb"); // 제어 문자 — 버린다
    fileDialogPath(gpa, 7, token, "/tmp/a.png");
    replyDialog(gpa, 7, token, true, "", false, .program); // JS 답은 파일 요청을 닫지 못한다
    try std.testing.expect(dialogPending(7, token) != null);
    replyFileDialog(gpa, 7, token, true, .program);
    try std.testing.expect(dialogPending(7, token) == null);
    var frames: [8]Message = undefined;
    const n = sentFrames(&frames);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("/tmp/a.png", frames[0].file_dialog_path.path);
    try std.testing.expect(frames[1].file_dialog_reply.accept);
    // sidecar 가 죽으면 기다리던 요청은 답 없이 사라진다(콜백이 없다).
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 6, .kind = .alert, .origin = "", .message = "" } }, 0);
    const dropped = nextDialog(7).?.token;
    forgetSidecar(gpa);
    try std.testing.expect(dialogPending(7, dropped) == null);
    try std.testing.expectEqual(@as(usize, 2), sentFrames(&frames));
    // 다시 뜬 sidecar 가 같은 요청 번호(6)로 새 요청을 보내도 옛 토큰의 답은 붙지 않는다.
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 6, .kind = .confirm, .origin = "", .message = "" } }, 0);
    replyDialog(gpa, 7, dropped, true, "", false, .program);
    try std.testing.expect(nextDialog(7) != null);
    try std.testing.expectEqual(@as(usize, 2), sentFrames(&frames));
}

test "a prompt answer is trimmed to the dialog text rules instead of being dropped, and suppress rides along" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        outbox_pending.deinit(gpa);
        outbox_pending = .empty;
        state = .off;
    }
    try surfaces.put(gpa, 7, .{ .record = .{ .surface_id = 7, .size = .{ .width = 10, .height = 10, .scale = 1 }, .hidden = false }, .created = true });
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .prompt, .origin = "", .message = "", .offer_suppress = true } }, 0);
    const d = nextDialog(7).?;
    try std.testing.expect(d.offer_suppress);
    const long = array_repeat.repeat("가", 2000); // 6000 바이트 — 상한(4 KiB)을 넘는다
    replyDialog(gpa, 7, d.token, true, long ++ "\x1b", true, .program);
    var frames: [2]Message = undefined;
    try std.testing.expectEqual(@as(usize, 1), sentFrames(&frames));
    const r = frames[0].dialog_reply;
    try std.testing.expect(r.accept and r.suppress);
    try std.testing.expect(r.text.len > 4000 and r.text.len <= ws.wire.max_text_bytes);
    try std.testing.expect(std.mem.startsWith(u8, r.text, "가가가"));
}

const DevtoolsRecorder = struct {
    count: usize = 0,
    call: u32 = 0,
    outcome: ?DevtoolsOutcome = null,
    result: [64]u8 = undefined,
    result_len: usize = 0,
    /// 콜백 안에서 할 일 — 새 호출(자리가 먼저 비었는지)·탭 닫기(다른 자리를 비운다).
    action: enum { none, chain, destroy7 } = .none,
    chained: ?u32 = null,
    chain_error: ?DevtoolsCallError = null,

    fn sink(self: *DevtoolsRecorder) DevtoolsSink {
        return .{ .ctx = self, .done = &done };
    }

    fn done(ctx: *anyopaque, call: u32, outcome: DevtoolsOutcome, result: []const u8) void {
        const self: *DevtoolsRecorder = @ptrCast(@alignCast(ctx));
        self.count += 1;
        self.call = call;
        self.outcome = outcome;
        self.result_len = @min(result.len, self.result.len);
        @memcpy(self.result[0..self.result_len], result[0..self.result_len]);
        const action = self.action;
        self.action = .none;
        switch (action) {
            .none => {},
            .chain => self.chained = devtoolsCall(std.testing.allocator, 9, "Page.enable", "", self.sink()) catch |e| blk: {
                self.chain_error = e;
                break :blk null;
            },
            .destroy7 => destroy(std.testing.allocator, 7),
        }
    }

    fn text(self: *const DevtoolsRecorder) []const u8 {
        return self.result[0..self.result_len];
    }
};

/// 알림을 적용하고 이 tick 의 DevTools 알림을 낸다(`pump` 끝과 같다).
fn applyD(gpa: std.mem.Allocator, message: Message) void {
    apply(gpa, message, 0);
    deliverDevtools(gpa);
}

fn devtoolsTestSurface(id: u64, created: bool) !void {
    try surfaces.put(std.testing.allocator, id, .{ .record = .{ .surface_id = id, .size = .{ .width = 10, .height = 10, .scale = 1 }, .hidden = false }, .created = created });
}

fn expireDevtoolsD(gpa: std.mem.Allocator, now_ms: i64) void {
    expireDevtools(gpa, now_ms);
    deliverDevtools(gpa);
}

test "DevTools: opens once on a live tab, its links open beside the page, and a failed, dead or closed front end leaves the page alone" {
    const gpa = std.testing.allocator;
    state = .starting; // 보낸 frame 을 outbox 에 쌓게(sidecar 없이)
    defer testTeardown(gpa);
    try testSurfaces(gpa, &.{ 7, 8 });
    try std.testing.expect(!openDevtools(gpa, 7, 20)); // 엔진이 아직 뜨는 중
    state = .running;
    test_record_sends = true;
    defer test_record_sends = false;
    try std.testing.expect(!openDevtools(gpa, 99, 20) and !openDevtools(gpa, 7, 8)); // 없는 탭·이미 쓰는 번호
    try std.testing.expect(openDevtools(gpa, 7, 20));
    try std.testing.expect(!openDevtools(gpa, 7, 21) and !openDevtools(gpa, 20, 21)); // 이미 붙었다·화면에 또 붙이지 않는다
    try std.testing.expect(keySurface(7) == 20 and keySurface(8) == 8 and tabOf(20) == 7 and tabOf(7) == 7 and isDevtools(20) and !isDevtools(7));
    focusLayer(7);
    try std.testing.expectEqual(@as(u64, 7), keySurface(7));
    focusLayer(20);
    try std.testing.expectEqual(@as(u64, 20), keySurface(7));

    // 화면의 링크 — 사람이 화면을 누른 뒤에만, 새 탭은 페이지 탭의 줄에 선다.
    surfaces.getPtr(20).?.created = true;
    const link: ws.message.OpenTab = .{ .browser = 20, .placement = .foreground, .url = "https://a.example/x" };
    apply(gpa, .{ .open_tab = link }, monotonicNow());
    try std.testing.expect(!newTabPending(7));
    _ = sendInput(gpa, .{ .mouse = .{ .browser = 20, .kind = .down, .point = .{ .x = 1, .y = 1 }, .click_count = 1 } });
    apply(gpa, .{ .open_tab = link }, monotonicNow());
    try std.testing.expect(!newTabPending(20));
    const tab = takeNewTab(7).?;
    defer gpa.free(tab.url);
    try std.testing.expectEqualStrings("https://a.example/x", tab.url);

    // 죽은 화면은 닫는다. 만들지 못한 화면·스스로 닫힌 화면은 기록만 지운다(sidecar 에 없다). 어느 쪽이든 페이지는 산다.
    outbox_pending.clearRetainingCapacity();
    apply(gpa, .{ .renderer_gone = .{ .browser = 20, .reason = .crashed } }, 0);
    var sent: [8]Message = undefined;
    try std.testing.expect(sentFrames(&sent) == 1 and sent[0].destroy_browser == 20);
    try std.testing.expect(devtoolsOf(7) == 0 and owns(7) and !owns(20) and keySurface(7) == 7);
    try std.testing.expect(openDevtools(gpa, 7, 21));
    outbox_pending.clearRetainingCapacity();
    apply(gpa, .{ .failure = .{ .browser = 21, .code = .browser_create_failed, .detail = "" } }, 0);
    try std.testing.expect(devtoolsOf(7) == 0 and !owns(21));
    try std.testing.expect(openDevtools(gpa, 7, 22));
    outbox_pending.clearRetainingCapacity();
    apply(gpa, .{ .browser_closed = 22 }, 0);
    try std.testing.expect(devtoolsOf(7) == 0 and !owns(22) and sentFrames(&sent) == 0);
    // 페이지의 렌더러가 죽으면 화면은 남아 다시 열리기를 기다린다. 죽은 페이지에 새로 붙이지는 않는다.
    try std.testing.expect(openDevtools(gpa, 7, 23));
    apply(gpa, .{ .renderer_gone = .{ .browser = 7, .reason = .crashed } }, 0);
    try std.testing.expectEqual(@as(u64, 23), devtoolsOf(7));
    closeDevtools(gpa, 7);
    try std.testing.expect(!openDevtools(gpa, 7, 24));
    // sidecar 가 사라지면(다시 뜨든 멈추든) 화면은 함께 끝난다 — 옛 그림이 페이지를 가리지 않게.
    try std.testing.expect(openDevtools(gpa, 8, 25));
    forgetSidecar(gpa);
    try std.testing.expect(devtoolsOf(8) == 0 and !owns(25) and owns(7) and owns(8));
}

test "DevTools in its own window: the frame it opens sits under the page, rests while docked and never outlives the front end" {
    const gpa = std.testing.allocator;
    state = .running;
    defer testTeardown(gpa);
    try testSurfaces(gpa, &.{ 7, 8 });
    test_record_sends = true;
    defer test_record_sends = false;
    const none: ws.message.Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 };
    const phone: ws.message.Rect = .{ .x = 350, .y = 67, .width = 400, .height = 613 };
    var sent: [8]Message = undefined;
    try std.testing.expect(openDevtools(gpa, 7, 20));
    for ([_]u64{ 30, 31, 32, 33 }) |id| reservePopupId(gpa, id);

    // 남의 화면의 틀·맡기지 않은 번호는 닫는다.
    outbox_pending.clearRetainingCapacity();
    apply(gpa, .{ .devtools_frame = .{ .front = 8, .browser = 30 } }, 0);
    apply(gpa, .{ .devtools_frame = .{ .front = 20, .browser = 99 } }, 0);
    try std.testing.expect(sentFrames(&sent) == 2 and sent[0].destroy_browser == 30 and sent[1].destroy_browser == 99 and !owns(30) and !owns(99));

    // 분리하면 밑에 깔리는 겹은 틀이다 — 화면은 제 창의 것이다.
    apply(gpa, .{ .devtools_dock = .{ .browser = 20, .docked = false, .page = none } }, 0);
    try std.testing.expect(layerOf(7) == 0 and detachedDevtools(7) == 20 and inOwnWindow(20) and termOf(20) == 20 and tabOf(20) == 7);
    apply(gpa, .{ .devtools_frame = .{ .front = 20, .browser = 31 } }, 0);
    apply(gpa, .{ .devtools_dock = .{ .browser = 20, .docked = false, .page = phone } }, 0);
    try std.testing.expect(layerOf(7) == 31 and termOf(31) == 7 and !inOwnWindow(31) and std.meta.eql(devtoolsPage(7).?, phone));
    try std.testing.expectEqual(@as(u64, 7), keySurface(7));
    focusLayer(31); // 크기 칸을 눌렀다
    try std.testing.expectEqual(@as(u64, 31), keySurface(7));
    focusLayer(20); // 별도 창의 누름은 이 탭의 키를 옮기지 않는다
    try std.testing.expectEqual(@as(u64, 31), keySurface(7));

    // 다시 붙이면 틀은 쉬고, 자리는 새로 받는다.
    apply(gpa, .{ .devtools_dock = .{ .browser = 20, .docked = true, .page = none } }, 0);
    try std.testing.expect(layerOf(7) == 20 and restingFrame(7) == 31 and devtoolsPage(7) == null and keySurface(7) == 20 and !inOwnWindow(20));

    // 화면을 다시 부르면 sidecar 가 옛 틀을 닫는다 — 기록만 지우고 화면은 산다. 새 틀이 그 자리를 잇는다.
    apply(gpa, .{ .devtools_dock = .{ .browser = 20, .docked = false, .page = phone } }, 0);
    outbox_pending.clearRetainingCapacity();
    apply(gpa, .{ .browser_closed = 31 }, 0);
    try std.testing.expect(sentFrames(&sent) == 0 and !owns(31) and devtoolsOf(7) == 20 and layerOf(7) == 0 and devtoolsPage(7) == null);
    apply(gpa, .{ .devtools_frame = .{ .front = 20, .browser = 32 } }, 0);
    try std.testing.expectEqual(@as(u64, 32), layerOf(7));

    // DevTools 가 끝나면 틀도 끝난다 — maru 가 닫든, 화면이 스스로 닫혔든.
    outbox_pending.clearRetainingCapacity();
    closeDevtools(gpa, 7);
    try std.testing.expect(sentFrames(&sent) == 2 and sent[0].destroy_browser == 32 and sent[1].destroy_browser == 20 and !owns(20) and !owns(32) and owns(7));
    try std.testing.expect(openDevtools(gpa, 7, 21));
    apply(gpa, .{ .devtools_dock = .{ .browser = 21, .docked = false, .page = none } }, 0);
    apply(gpa, .{ .devtools_frame = .{ .front = 21, .browser = 33 } }, 0);
    apply(gpa, .{ .browser_closed = 21 }, 0);
    try std.testing.expect(!owns(21) and !owns(33) and devtoolsOf(7) == 0 and detachedDevtools(7) == 0 and layerOf(7) == 0);

    // sidecar 가 죽으면 화면과 틀이 함께 사라진다(표를 돌며 둘을 지워도 넘치지 않는다).
    try std.testing.expect(openDevtools(gpa, 8, 22));
    reservePopupId(gpa, 34);
    apply(gpa, .{ .devtools_dock = .{ .browser = 22, .docked = false, .page = none } }, 0);
    apply(gpa, .{ .devtools_frame = .{ .front = 22, .browser = 34 } }, 0);
    forgetSidecar(gpa);
    try std.testing.expect(!owns(22) and !owns(34) and owns(7) and owns(8));
}

test "printing: finished jobs wait in order up to a cap, and every one not taken is discarded" {
    const gpa = std.testing.allocator;
    state = .running;
    test_prints_discarded = 0;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        state = .off;
    }
    try devtoolsTestSurface(7, true);
    try devtoolsTestSurface(8, false);
    try std.testing.expect(print(gpa, 7));
    try std.testing.expect(!print(gpa, 8) and !print(gpa, 9)); // 브라우저가 아직 없다·없는 탭

    var buf: [4096]u8 = undefined;
    try std.testing.expect(takePrint(7, &buf) == null);
    for (1..6) |job| apply(gpa, .{ .print_ready = .{ .browser = 7, .job = @intCast(job) } }, 0);
    try std.testing.expectEqual(@as(usize, 2), test_prints_discarded); // 셋까지만 쌓는다
    try std.testing.expect(std.mem.endsWith(u8, takePrint(7, &buf).?, "/print/1.pdf"));
    try std.testing.expect(std.mem.endsWith(u8, takePrint(7, &buf).?, "/print/2.pdf"));
    apply(gpa, .{ .print_ready = .{ .browser = 99, .job = 6 } }, 0); // 없는 탭 — 파일만 버린다
    try std.testing.expectEqual(@as(usize, 3), test_prints_discarded);

    // 못 만들었다 — 한 번만 알린다.
    apply(gpa, .{ .print_ready = .{ .browser = 7, .job = 0 } }, 0);
    apply(gpa, .{ .print_ready = .{ .browser = 99, .job = 0 } }, 0);
    try std.testing.expectEqual(@as(usize, 3), test_prints_discarded);
    try std.testing.expect(takePrintFailed(7));
    try std.testing.expect(!takePrintFailed(7) and !takePrintFailed(99));

    // 탭을 닫으면 남은 하나를 버린다.
    var closed = surfaces.fetchSwapRemove(7).?.value;
    freeSurface(gpa, &closed);
    try std.testing.expectEqual(@as(usize, 4), test_prints_discarded);

    // 렌더러가 죽은 탭은 인쇄하지 않는다.
    surfaces.getPtr(8).?.created = true;
    try std.testing.expect(print(gpa, 8));
    apply(gpa, .{ .renderer_gone = .{ .browser = 8, .reason = .crashed } }, 0);
    try std.testing.expect(!print(gpa, 8));
}

test "dead page: 보이는 탭만 한 번 스스로 다시 부르고, 되풀이해 죽거나 살아나지 않으면 멈춰 알린다" {
    const gpa = std.testing.allocator;
    state = .running;
    defer testTeardown(gpa);
    try testSurfaces(gpa, &.{7});
    test_record_sends = true;
    var sent: [4]Message = undefined;
    const s = surfaces.getPtr(7).?;
    const died: Message = .{ .renderer_gone = .{ .browser = 7, .reason = .crashed } };
    try std.testing.expectEqual(DeadPage.none, recoverDeadPage(gpa, 7, 1_000));

    // 숨은 탭은 기다렸다 보일 때 부른다 — 사람이 부른 것으로 세지 않는다.
    s.record.hidden = true;
    apply(gpa, died, 0);
    try std.testing.expectEqual(DeadPage.none, recoverDeadPage(gpa, 7, 2_000));
    try std.testing.expectEqual(@as(usize, 0), sentFrames(&sent));
    s.record.hidden = false;
    try std.testing.expectEqual(DeadPage.none, recoverDeadPage(gpa, 7, 3_000));
    try std.testing.expectEqual(@as(usize, 1), sentFrames(&sent));
    try std.testing.expect(sent[0].nav_action.action == .reload and sent[0].nav_action.browser == 7 and !sent[0].nav_action.user);
    // 새 문서가 선 뒤 한 번 알린다.
    try std.testing.expectEqual(DeadPage.none, recoverDeadPage(gpa, 7, 3_100));
    apply(gpa, .{ .page_started = 7 }, 0);
    try std.testing.expectEqual(DeadPage.reloaded, recoverDeadPage(gpa, 7, 3_200));
    try std.testing.expectEqual(DeadPage.none, recoverDeadPage(gpa, 7, 3_300));

    // 곧 또 죽으면 다시 부르지 않고 한 번 알린다.
    outbox_pending.clearRetainingCapacity();
    apply(gpa, died, 0);
    try std.testing.expectEqual(DeadPage.stopped, recoverDeadPage(gpa, 7, 3_000 + dead_reload_gap_ms - 1));
    try std.testing.expectEqual(DeadPage.none, recoverDeadPage(gpa, 7, 3_000 + dead_reload_gap_ms));
    try std.testing.expectEqual(@as(usize, 0), sentFrames(&sent));

    // 사람이 먼저 다시 불렀으면 할 일이 없다.
    apply(gpa, died, 0);
    apply(gpa, .{ .main_frame_navigating = 7 }, 0);
    try std.testing.expectEqual(DeadPage.none, recoverDeadPage(gpa, 7, 200_000));
    try std.testing.expectEqual(@as(usize, 0), sentFrames(&sent));

    // 한참 뒤면 또 한 번 부른다. 불러도 새 이동이 서지 않으면 기다리다 알린다.
    apply(gpa, died, 0);
    try std.testing.expectEqual(DeadPage.none, recoverDeadPage(gpa, 7, 300_000));
    try std.testing.expectEqual(@as(usize, 1), sentFrames(&sent));
    try std.testing.expectEqual(DeadPage.none, recoverDeadPage(gpa, 7, 300_000 + dead_reload_wait_ms - 1));
    try std.testing.expectEqual(DeadPage.stopped, recoverDeadPage(gpa, 7, 300_000 + dead_reload_wait_ms));
    try std.testing.expectEqual(DeadPage.none, recoverDeadPage(gpa, 7, 301_000 + dead_reload_wait_ms));
    try std.testing.expectEqual(@as(usize, 1), sentFrames(&sent));

    // sidecar 가 사라졌으면 새 sidecar 가 그 주소를 연다 — 겹쳐 부르지 않는다.
    apply(gpa, died, 0);
    forgetSidecar(gpa);
    outbox_pending.clearRetainingCapacity();
    try std.testing.expectEqual(DeadPage.none, recoverDeadPage(gpa, 7, 900_000));
    try std.testing.expectEqual(@as(usize, 0), sentFrames(&sent));
}

test "Cmd+Left/Right: the page is asked only while it can answer, and an unused key comes back once" {
    const gpa = std.testing.allocator;
    state = .running;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        state = .off;
    }
    try devtoolsTestSurface(7, true);
    try devtoolsTestSurface(8, false);
    try std.testing.expect(pageTakesKeys(7));
    try std.testing.expect(!pageTakesKeys(8) and !pageTakesKeys(9)); // 브라우저가 아직 없다·없는 탭

    try std.testing.expect(takeHistoryKey(7) == null);
    apply(gpa, .{ .history_key = .{ .browser = 7, .value = true } }, 0);
    apply(gpa, .{ .history_key = .{ .browser = 99, .value = true } }, 0); // 없는 탭
    try std.testing.expectEqual(true, takeHistoryKey(7).?);
    try std.testing.expect(takeHistoryKey(7) == null);
    apply(gpa, .{ .history_key = .{ .browser = 7, .value = false } }, 0);
    try std.testing.expectEqual(false, takeHistoryKey(7).?);

    // 렌더러가 죽으면 새 이동이 시작될 때까지 묻지 않는다.
    apply(gpa, .{ .renderer_gone = .{ .browser = 7, .reason = .crashed } }, 0);
    try std.testing.expect(!pageTakesKeys(7));
    apply(gpa, .{ .main_frame_navigating = 7 }, 0);
    try std.testing.expect(pageTakesKeys(7));

    // JS 대화상자가 떠 있으면 묻지 않는다.
    try surfaces.getPtr(7).?.dialogs.append(gpa, .{ .token = 1, .request = 1, .kind = .alert, .origin = try gpa.alloc(u8, 0), .message = try gpa.alloc(u8, 0), .default_text = try gpa.alloc(u8, 0), .accept = try gpa.alloc(u8, 0), .offer_suppress = false });
    try std.testing.expect(!pageTakesKeys(7));
    surfaces.getPtr(7).?.dialogs.clearRetainingCapacity();
    state = .failed;
    try std.testing.expect(!pageTakesKeys(7));
}

fn devtoolsUsed() usize {
    var n: usize = 0;
    for (devtools_pending) |p| if (p != null) {
        n += 1;
    };
    return n;
}

test "W9-0b DevTools 호출: 인자는 조각으로 나가고, 결과는 모아 크기·JSON 을 본 뒤 한 번 답한다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer {
        for (&devtools_pending) |*p| if (p.*) |*v| {
            v.result.deinit(gpa);
            p.* = null;
        };
        for (devtools_done.items) |*d| d.result.deinit(gpa);
        devtools_done.clearAndFree(gpa);
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        outbox_pending.deinit(gpa);
        outbox_pending = .empty;
        state = .off;
    }
    try devtoolsTestSurface(7, true);
    try devtoolsTestSurface(8, false);
    var rec: DevtoolsRecorder = .{};
    var frames: [16]Message = undefined;

    // 곧바로 거절 — 메서드 모양·인자 모양(객체 아님·깊은 중첩)·브라우저 없음(배치되지 않은 탭·없는 탭).
    try std.testing.expectError(error.InvalidMethod, devtoolsCall(gpa, 7, "Runtime.evaluate\",\"id\":1", "", rec.sink()));
    try std.testing.expectError(error.InvalidParams, devtoolsCall(gpa, 7, "A.b", "1},\"id\":7", rec.sink()));
    try std.testing.expectError(error.InvalidParams, devtoolsCall(gpa, 7, "A.b", "[1]", rec.sink()));
    try std.testing.expectError(error.InvalidParams, devtoolsCall(gpa, 7, "A.b", "{\"a\":" ++ array_repeat.repeat("[", 65) ++ array_repeat.repeat("]", 65) ++ "}", rec.sink()));
    try std.testing.expectError(error.NotReady, devtoolsCall(gpa, 8, "A.b", "", rec.sink()));
    try std.testing.expectError(error.NotReady, devtoolsCall(gpa, 9, "A.b", "", rec.sink()));
    try std.testing.expectEqual(@as(usize, 0), sentFrames(&frames));

    // 인자 40 000 바이트 — 호출 하나 + 조각 셋(16 KiB·16 KiB·나머지).
    var params: std.ArrayList(u8) = .empty;
    defer params.deinit(gpa);
    try params.appendSlice(gpa, "{\"expression\":\"");
    try params.appendNTimes(gpa, 'x', 40_000 - params.items.len - 2);
    try params.appendSlice(gpa, "\"}");
    const c1 = try devtoolsCall(gpa, 7, "Runtime.evaluate", params.items, rec.sink());
    try std.testing.expectEqual(@as(usize, 4), sentFrames(&frames));
    try std.testing.expectEqualStrings("Runtime.evaluate", frames[0].devtools_call.method);
    try std.testing.expectEqual(@as(u32, 40_000), frames[0].devtools_call.params_size);
    try std.testing.expectEqual(ws.message.devtools_chunk_bytes, frames[1].devtools_call_data.bytes.len);
    try std.testing.expectEqual(@as(usize, 40_000 - 2 * ws.message.devtools_chunk_bytes), frames[3].devtools_call_data.bytes.len);
    try std.testing.expect(devtoolsPending());

    // 결과 조각을 모아 알린 크기와 맞고 JSON 객체면 ok — 한 번만 답한다.
    applyD(gpa, .{ .devtools_result_data = .{ .browser = 7, .call = c1, .bytes = "{\"result\":" } });
    applyD(gpa, .{ .devtools_result_data = .{ .browser = 99, .call = c1, .bytes = "zz" } }); // 다른 탭 — 섞이지 않는다
    applyD(gpa, .{ .devtools_result_data = .{ .browser = 7, .call = c1, .bytes = "{\"value\":2}}" } });
    applyD(gpa, .{ .devtools_result = .{ .browser = 7, .call = c1, .status = .ok, .size = 22 } });
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    try std.testing.expectEqual(c1, rec.call);
    try std.testing.expectEqual(DevtoolsOutcome.ok, rec.outcome.?);
    try std.testing.expectEqualStrings("{\"result\":{\"value\":2}}", rec.text());
    try std.testing.expect(!devtoolsPending());
    applyD(gpa, .{ .devtools_result = .{ .browser = 7, .call = c1, .status = .ok, .size = 0 } }); // 늦은 답 — 버린다
    try std.testing.expectEqual(@as(usize, 1), rec.count);

    // 알린 크기와 받은 양이 다르면·JSON 객체가 아니면 protocol, CDP 오류는 그 객체를 싣는다, 결과 없는 상태는 그대로.
    const c2 = try devtoolsCall(gpa, 7, "A.b", "", rec.sink());
    applyD(gpa, .{ .devtools_result_data = .{ .browser = 7, .call = c2, .bytes = "{}" } });
    applyD(gpa, .{ .devtools_result = .{ .browser = 7, .call = c2, .status = .ok, .size = 3 } });
    try std.testing.expectEqual(DevtoolsOutcome.protocol, rec.outcome.?);
    try std.testing.expectEqualStrings("", rec.text());
    const c3 = try devtoolsCall(gpa, 7, "A.b", "", rec.sink());
    applyD(gpa, .{ .devtools_result_data = .{ .browser = 7, .call = c3, .bytes = "[1]" } });
    applyD(gpa, .{ .devtools_result = .{ .browser = 7, .call = c3, .status = .ok, .size = 3 } });
    try std.testing.expectEqual(DevtoolsOutcome.protocol, rec.outcome.?);
    const c4 = try devtoolsCall(gpa, 7, "A.b", "", rec.sink());
    applyD(gpa, .{ .devtools_result_data = .{ .browser = 7, .call = c4, .bytes = "{\"code\":-32601}" } });
    applyD(gpa, .{ .devtools_result = .{ .browser = 7, .call = c4, .status = .cdp_error, .size = 15 } });
    try std.testing.expectEqual(DevtoolsOutcome.cdp_error, rec.outcome.?);
    try std.testing.expectEqualStrings("{\"code\":-32601}", rec.text());
    const c5 = try devtoolsCall(gpa, 7, "A.b", "", rec.sink());
    applyD(gpa, .{ .devtools_result = .{ .browser = 7, .call = c5, .status = .detached, .size = 0 } });
    try std.testing.expectEqual(DevtoolsOutcome.detached, rec.outcome.?);

    // 결과 상한을 넘으면 모으기를 멈추고 too_large.
    const c6 = try devtoolsCall(gpa, 7, "A.b", "", rec.sink());
    const piece: [ws.message.devtools_chunk_bytes]u8 = @splat(' ');
    for (0..ws.message.max_devtools_result_bytes / piece.len) |_| applyD(gpa, .{ .devtools_result_data = .{ .browser = 7, .call = c6, .bytes = &piece } });
    try std.testing.expect(!devtools_pending[devtoolsFind(7, c6).?].?.overflow); // 상한까지는 모은다
    applyD(gpa, .{ .devtools_result_data = .{ .browser = 7, .call = c6, .bytes = " " } });
    try std.testing.expectEqual(@as(usize, 0), devtools_pending[devtoolsFind(7, c6).?].?.result.capacity);
    applyD(gpa, .{ .devtools_result = .{ .browser = 7, .call = c6, .status = .ok, .size = ws.message.max_devtools_result_bytes } });
    try std.testing.expectEqual(DevtoolsOutcome.too_large, rec.outcome.?);
    try std.testing.expect(!devtoolsPending());
}

test "W9b②-3 kick: 주 호출 바로 뒤에 1×1 스크린샷을 버린 자리로 보낸다, 두 자리가 다 비어야 둘 다 보낸다, kick 의 답은 알리지 않는다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer {
        for (&devtools_pending) |*p| if (p.*) |*v| {
            v.result.deinit(gpa);
            p.* = null;
        };
        for (devtools_done.items) |*d| d.result.deinit(gpa);
        devtools_done.clearAndFree(gpa);
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        outbox_pending.deinit(gpa);
        outbox_pending = .empty;
        state = .off;
    }
    for ([_]u64{ 7, 9, 10, 11, 12 }) |id| try devtoolsTestSurface(id, true);
    var rec: DevtoolsRecorder = .{};
    var frames: [8]Message = undefined;

    const c = try devtoolsCallKick(gpa, 7, "Accessibility.queryAXTree", "{\"role\":\"button\"}", rec.sink(), .required);
    try std.testing.expectEqual(@as(usize, 4), sentFrames(&frames));
    try std.testing.expectEqualStrings("Accessibility.queryAXTree", frames[0].devtools_call.method);
    try std.testing.expectEqual(c, frames[0].devtools_call.call);
    try std.testing.expectEqualStrings(kick_method, frames[2].devtools_call.method); // 주 호출과 그 인자 바로 뒤
    try std.testing.expectEqualStrings(kick_params, frames[3].devtools_call_data.bytes);
    const kick = frames[2].devtools_call.call;
    try std.testing.expect(kick != c);
    try std.testing.expectEqual(@as(usize, 2), devtoolsUsed());
    // 그 탭은 꽉 찼다 — 쌍도 하나도 못 보낸다.
    try std.testing.expectError(error.Busy, devtoolsCallKick(gpa, 7, "A.b", "", rec.sink(), .required));
    try std.testing.expectError(error.Busy, devtoolsCall(gpa, 7, "A.b", "", rec.sink()));
    // kick 의 답(먼저 와도 늦게 와도)은 알리지 않고 자리만 푼다.
    applyD(gpa, .{ .devtools_result_data = .{ .browser = 7, .call = kick, .bytes = "{}" } });
    applyD(gpa, .{ .devtools_result = .{ .browser = 7, .call = kick, .status = .ok, .size = 2 } });
    deliverDevtools(gpa);
    try std.testing.expectEqual(@as(usize, 0), rec.count);
    try std.testing.expectEqual(@as(usize, 1), devtoolsUsed());
    // 그 탭에 자리가 하나뿐이면 쌍은 Busy(주 호출만 보내 30 초 매달리지 않게).
    try std.testing.expectError(error.Busy, devtoolsCallKick(gpa, 7, "A.b", "", rec.sink(), .required));
    // optional 이면 주 호출만 간다(kick 없이) — 그 뒤로는 탭이 꽉 차 optional 도 Busy.
    outbox_pending.clearRetainingCapacity();
    const solo = try devtoolsCallKick(gpa, 7, "Runtime.evaluate", "{}", rec.sink(), .best_effort);
    try std.testing.expectEqual(@as(usize, 2), sentFrames(&frames));
    try std.testing.expectEqualStrings("Runtime.evaluate", frames[0].devtools_call.method);
    try std.testing.expectEqual(@as(usize, 2), devtoolsUsed()); // 앞의 주 호출 c + 이 호출(kick 없음)
    try std.testing.expectError(error.Busy, devtoolsCallKick(gpa, 7, "A.b", "", rec.sink(), .best_effort));
    applyD(gpa, .{ .devtools_result = .{ .browser = 7, .call = solo, .status = .ok, .size = 0 } });
    deliverDevtools(gpa);
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    rec.count = 0;
    applyD(gpa, .{ .devtools_result_data = .{ .browser = 7, .call = c, .bytes = "{}" } });
    applyD(gpa, .{ .devtools_result = .{ .browser = 7, .call = c, .status = .ok, .size = 2 } });
    deliverDevtools(gpa);
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    try std.testing.expectEqual(c, rec.call);
    // 전체에 자리가 하나뿐이어도 Busy.
    for ([_]u64{ 9, 10, 11 }) |id| for (0..ws.message.max_devtools_calls_per_browser) |_| {
        _ = try devtoolsCall(gpa, id, "A.b", "", rec.sink());
    };
    _ = try devtoolsCall(gpa, 12, "A.b", "", rec.sink());
    try std.testing.expectEqual(ws.message.max_devtools_calls - 1, devtoolsUsed());
    try std.testing.expectError(error.Busy, devtoolsCallKick(gpa, 7, "A.b", "", rec.sink(), .required));
    // 답이 끝내 오지 않는 kick 도 버린 자리의 시한에 풀린다.
    for (0..devtools_pending.len) |i| if (devtools_pending[i]) |v| {
        applyD(gpa, .{ .devtools_result = .{ .browser = v.surface, .call = v.call, .status = .detached, .size = 0 } });
    };
    deliverDevtools(gpa);
    _ = try devtoolsCallKick(gpa, 7, "A.b", "", rec.sink(), .required);
    const k2 = for (devtools_pending) |p| {
        if (p) |v| if (v.sink == null) break v.call;
    } else unreachable;
    expireDevtoolsD(gpa, monotonicNow() + 2 * ws.message.devtools_stale_ms + 1);
    try std.testing.expect(devtoolsFind(7, k2) == null);
}

test "W9b②-3 kick 종류를 그대로 받는다(적대 리뷰 5 회차): none 은 kick 없이 주 호출만 — 그 탭에 자리가 하나뿐이어도 간다, required 는 그때 Busy" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer {
        for (&devtools_pending) |*p| if (p.*) |*v| {
            v.result.deinit(gpa);
            p.* = null;
        };
        for (devtools_done.items) |*d| d.result.deinit(gpa);
        devtools_done.clearAndFree(gpa);
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        outbox_pending.deinit(gpa);
        outbox_pending = .empty;
        state = .off;
    }
    try devtoolsTestSurface(7, true);
    var rec: DevtoolsRecorder = .{};
    var frames: [8]Message = undefined;
    // 두 자리가 다 비었어도 none 은 kick 을 붙이지 않는다.
    _ = try devtoolsCallKick(gpa, 7, "DOM.getDocument", "{}", rec.sink(), .none);
    try std.testing.expectEqual(@as(usize, 2), sentFrames(&frames));
    try std.testing.expectEqualStrings("DOM.getDocument", frames[0].devtools_call.method);
    try std.testing.expectEqual(@as(usize, 1), devtoolsUsed());
    // 자리가 하나 남았다 — required 는 Busy, none·best_effort 는 주 호출만.
    for (1..ws.message.max_devtools_calls_per_browser - 1) |_| _ = try devtoolsCall(gpa, 7, "A.b", "", rec.sink());
    try std.testing.expectError(error.Busy, devtoolsCallKick(gpa, 7, "A.b", "", rec.sink(), .required));
    outbox_pending.clearRetainingCapacity();
    _ = try devtoolsCallKick(gpa, 7, "Runtime.evaluate", "{}", rec.sink(), .none);
    try std.testing.expectEqual(@as(usize, 2), sentFrames(&frames));
    try std.testing.expectEqual(ws.message.max_devtools_calls_per_browser, devtoolsUsed());
    try std.testing.expectError(error.Busy, devtoolsCallKick(gpa, 7, "A.b", "", rec.sink(), .none));
}

test "W9-0b DevTools 호출: 탭마다·전체 상한, 시한이 지나도 sidecar 가 답할 때까지 자리를 쥐고, 콜백이 탭을 닫아도 한 번씩만 답한다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer {
        for (&devtools_pending) |*p| if (p.*) |*v| {
            v.result.deinit(gpa);
            p.* = null;
        };
        for (devtools_done.items) |*d| d.result.deinit(gpa);
        devtools_done.clearAndFree(gpa);
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        outbox_pending.deinit(gpa);
        outbox_pending = .empty;
        state = .off;
    }
    for ([_]u64{ 7, 9, 10, 11, 12 }) |id| try devtoolsTestSurface(id, true);
    var rec: DevtoolsRecorder = .{};

    // 탭마다 상한 — 그 탭은 Busy 여도 다른 탭은 부를 수 있다.
    const a1 = try devtoolsCall(gpa, 7, "A.b", "", rec.sink());
    const a2 = try devtoolsCall(gpa, 7, "A.b", "", rec.sink());
    try std.testing.expectError(error.Busy, devtoolsCall(gpa, 7, "A.b", "", rec.sink()));
    // 전체 상한.
    for ([_]u64{ 9, 10, 11 }) |id| for (0..ws.message.max_devtools_calls_per_browser) |_| {
        _ = try devtoolsCall(gpa, id, "A.b", "", rec.sink());
    };
    try std.testing.expectEqual(ws.message.max_devtools_calls, devtoolsUsed());
    try std.testing.expectError(error.Busy, devtoolsCall(gpa, 12, "A.b", "", rec.sink()));
    // 다른 탭(9·10·11)의 것은 sidecar 가 답해 비운다.
    for (0..devtools_pending.len) |i| if (devtools_pending[i]) |v| if (v.surface != 7) {
        applyD(gpa, .{ .devtools_result = .{ .browser = v.surface, .call = v.call, .status = .detached, .size = 0 } });
    };
    try std.testing.expectEqual(@as(usize, 2), devtoolsUsed());

    // 시한 — 콜백(timeout)은 한 번씩 오지만 자리는 sidecar 의 답까지 남는다(그 탭은 여전히 Busy, 읽기 예산도 그대로).
    const base = rec.count;
    const later = monotonicNow() + devtools_timeout_ms;
    expireDevtoolsD(gpa, later - 2 * devtools_timeout_ms);
    try std.testing.expectEqual(base, rec.count);
    expireDevtoolsD(gpa, later);
    try std.testing.expectEqual(base + 2, rec.count);
    try std.testing.expectEqual(DevtoolsOutcome.timeout, rec.outcome.?);
    expireDevtoolsD(gpa, later); // 두 번 답하지 않는다
    try std.testing.expectEqual(base + 2, rec.count);
    try std.testing.expectEqual(@as(usize, 2), devtoolsUsed());
    try std.testing.expect(devtoolsPending());
    try std.testing.expectError(error.Busy, devtoolsCall(gpa, 7, "A.b", "", rec.sink()));
    // 늦은 결과는 모으지 않고, 그 답이 자리를 푼다(콜백 없이).
    applyD(gpa, .{ .devtools_result_data = .{ .browser = 7, .call = a1, .bytes = "{}" } });
    try std.testing.expectEqual(@as(usize, 0), devtools_pending[devtoolsFind(7, a1).?].?.result.items.len);
    applyD(gpa, .{ .devtools_result = .{ .browser = 7, .call = a1, .status = .ok, .size = 2 } });
    try std.testing.expectEqual(base + 2, rec.count);
    try std.testing.expectEqual(@as(usize, 1), devtoolsUsed());
    // sidecar 가 끝내 답하지 않으면 버린 자리도 결국 푼다.
    expireDevtoolsD(gpa, later + 2 * ws.message.devtools_stale_ms + 1);
    try std.testing.expectEqual(base + 2, rec.count);
    try std.testing.expect(devtoolsFind(7, a2) == null and !devtoolsPending());

    // 시한에 콜백이 그 탭을 닫는다 — 같은 탭의 다른 호출도 한 번(closed)만 답하고(같은 알림 차례에 이어서), 죽지 않는다.
    const b1 = try devtoolsCall(gpa, 7, "A.b", "", rec.sink());
    _ = try devtoolsCall(gpa, 7, "A.b", "", rec.sink());
    const before = rec.count;
    rec.action = .destroy7;
    expireDevtoolsD(gpa, monotonicNow() + devtools_timeout_ms);
    try std.testing.expectEqual(before + 2, rec.count);
    try std.testing.expect(!surfaces.contains(7));
    // 닫은 탭의 자리는 sidecar 의 답(`detached`)까지 남고, 그 답이 콜백 없이 푼다.
    try std.testing.expectEqual(@as(usize, 2), devtoolsUsed());
    applyD(gpa, .{ .devtools_result = .{ .browser = 7, .call = b1, .status = .detached, .size = 0 } });
    try std.testing.expectEqual(before + 2, rec.count);
    try std.testing.expectEqual(@as(usize, 1), devtoolsUsed());

    // maru 가 탭을 닫는다(시한 전) — 호출은 closed 로 끝나고, 자리는 sidecar 의 답까지 남는다.
    const e1 = try devtoolsCall(gpa, 11, "A.b", "", rec.sink());
    destroy(gpa, 11);
    try std.testing.expect(rec.outcome.? != .closed or rec.call != e1); // 알림은 tick 끝에
    deliverDevtools(gpa);
    try std.testing.expectEqual(e1, rec.call);
    try std.testing.expectEqual(DevtoolsOutcome.closed, rec.outcome.?);
    try std.testing.expect(devtoolsFind(11, e1) != null);
    applyD(gpa, .{ .devtools_result = .{ .browser = 11, .call = e1, .status = .detached, .size = 0 } });
    try std.testing.expect(devtoolsFind(11, e1) == null);

    // 콜백 안의 새 호출 — 자리를 먼저 비운다.
    const c1 = try devtoolsCall(gpa, 9, "A.b", "", rec.sink());
    rec.action = .chain;
    applyD(gpa, .{ .devtools_result = .{ .browser = 9, .call = c1, .status = .busy, .size = 0 } });
    try std.testing.expect(rec.chained != null and rec.chained.? != c1);

    // 페이지가 닫은 탭(sidecar 는 먼저 답했다 — 남은 것은 푼다)·sidecar 죽음(버린 자리까지 푼다).
    applyD(gpa, .{ .browser_closed = 9 });
    try std.testing.expectEqual(DevtoolsOutcome.closed, rec.outcome.?);
    try std.testing.expect(devtoolsFind(9, rec.chained.?) == null);
    _ = try devtoolsCall(gpa, 10, "A.b", "", rec.sink());
    rec.action = .chain;
    forgetSidecar(gpa);
    try std.testing.expect(rec.outcome.? != .sidecar_gone); // 콜백은 정리 한가운데가 아니라 tick 끝에
    try std.testing.expect(!devtoolsPending()); // 닫은 탭 7 의 버린 자리도
    pump(gpa, monotonicNow()); // tick 끝 알림(어느 갈래로 끝나도 — 여기서는 sidecar 가 없는 갈래)
    try std.testing.expectEqual(DevtoolsOutcome.sidecar_gone, rec.outcome.?);
    try std.testing.expectEqual(DevtoolsCallError.NotReady, rec.chain_error.?); // 닫힌 탭 9 — 브라우저가 없다

    // 앱 종료 — 기다리는 호출을 곧바로 알린다(다음 tick 이 없다).
    const before_stop = rec.count;
    _ = try devtoolsCall(gpa, 10, "A.b", "", rec.sink());
    stop(gpa);
    try std.testing.expectEqual(before_stop + 1, rec.count);
    try std.testing.expectEqual(DevtoolsOutcome.sidecar_gone, rec.outcome.?);
    try std.testing.expect(!devtoolsPending());
}

test "W9b③: 빈 페이지가 아닌 주소에서 불러오는 중 → 끝 을 센다(browser.open 의 첫 불러오기) — about:blank 의 끝은 세지 않는다" {
    const gpa = std.testing.allocator;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        testForget(gpa);
    }
    try testHold(gpa, 31);
    testRunning(31);
    testApply(gpa, .{ .url_changed = .{ .browser = 31, .url = "about:blank" } });
    testApply(gpa, .{ .nav_state = .{ .browser = 31, .can_go_back = false, .can_go_forward = false, .loading = true } });
    testApply(gpa, .{ .nav_state = .{ .browser = 31, .can_go_back = false, .can_go_forward = false, .loading = false } });
    try std.testing.expectEqual(@as(u32, 0), pageState(31).?.loads);
    testApply(gpa, .{ .nav_state = .{ .browser = 31, .can_go_back = false, .can_go_forward = false, .loading = true } });
    testApply(gpa, .{ .url_changed = .{ .browser = 31, .url = "https://e.test/" } });
    try std.testing.expectEqual(@as(u32, 0), pageState(31).?.loads);
    testApply(gpa, .{ .nav_state = .{ .browser = 31, .can_go_back = true, .can_go_forward = false, .loading = false } });
    try std.testing.expectEqual(@as(u32, 1), pageState(31).?.loads);
    try std.testing.expectEqualStrings("https://e.test/", pageState(31).?.url);
}

test "W9b③: 불러오는 중=참 이 묶여 오지 않아도(거짓→거짓, 새 주소) 첫 불러오기를 센다 — 같은 주소의 거짓 되풀이는 한 번" {
    const gpa = std.testing.allocator;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        testForget(gpa);
    }
    try testHold(gpa, 32);
    testRunning(32);
    // 스모크 실측(W9b③): 새 탭의 nav_state 가 한 번, loading 거짓→거짓 으로 왔다(about:blank·이동이 묶였다).
    testApply(gpa, .{ .url_changed = .{ .browser = 32, .url = "https://e.test/ag" } });
    testApply(gpa, .{ .nav_state = .{ .browser = 32, .can_go_back = false, .can_go_forward = false, .loading = false } });
    try std.testing.expectEqual(@as(u32, 1), pageState(32).?.loads);
    testApply(gpa, .{ .nav_state = .{ .browser = 32, .can_go_back = false, .can_go_forward = false, .loading = false } });
    try std.testing.expectEqual(@as(u32, 1), pageState(32).?.loads);
}

test "W9b③ 적대 리뷰 1 회차: 실패한 이동(접속 거부·DNS — 주소가 about:blank 그대로)도 이동을 보낸 뒤 불러오기 끝을 센다 — 보내기 전 about:blank 는 세지 않는다" {
    const gpa = std.testing.allocator;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        testForget(gpa);
    }
    try testHold(gpa, 33);
    testRunning(33);
    // 하네스 실측(접속 거부·DNS 실패): about:blank 의 끝 → (이동) → loading 1 → load_finished → loading 0, url_changed 없음.
    testApply(gpa, .{ .url_changed = .{ .browser = 33, .url = "about:blank" } });
    testApply(gpa, .{ .nav_state = .{ .browser = 33, .can_go_back = false, .can_go_forward = false, .loading = true } });
    testApply(gpa, .{ .nav_state = .{ .browser = 33, .can_go_back = false, .can_go_forward = false, .loading = false } });
    try std.testing.expectEqual(@as(u32, 0), pageState(33).?.loads); // 이동을 보내기 전
    navigate(gpa, 33, "http://127.0.0.1:1/");
    testApply(gpa, .{ .nav_state = .{ .browser = 33, .can_go_back = false, .can_go_forward = false, .loading = true } });
    testApply(gpa, .{ .nav_state = .{ .browser = 33, .can_go_back = false, .can_go_forward = false, .loading = false } });
    try std.testing.expectEqual(@as(u32, 1), pageState(33).?.loads);
}

test "W9b③ 적대 리뷰 1 회차: 사람의 닫기와 에이전트 닫기가 겹치면 사람의 닫기다 — 에이전트 표시는 지워지거나 붙지 않는다(창으로 번질 수 있게)" {
    const gpa = std.testing.allocator;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        testForget(gpa);
    }
    try testHold(gpa, 34);
    testRunning(34);
    // 에이전트가 묻는 중에 사람이 ⌘W — 사람의 닫기가 된다.
    try std.testing.expect(askCloseByAgent(gpa, 34, 0));
    try std.testing.expect(closeAskedByAgent(34));
    try std.testing.expect(askClose(gpa, 34, 0));
    try std.testing.expect(!closeAskedByAgent(34));
    // 사람이 묻는 중에 에이전트 — 표시를 붙이지 않는다.
    try testHold(gpa, 35);
    testRunning(35);
    try std.testing.expect(askClose(gpa, 35, 0));
    try std.testing.expect(askCloseByAgent(gpa, 35, 0));
    try std.testing.expect(!closeAskedByAgent(35));
}

test "W9b③ 적대 리뷰 1 회차: 만들어지자마자 보낸 이동이 실패해도(「참」 없이 끝만) 첫 about:blank 끝 다음의 load_finished 를 센다" {
    const gpa = std.testing.allocator;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        testForget(gpa);
    }
    try testHold(gpa, 36);
    try testHold(gpa, 37);
    testRunning(37); // 엔진이 돈다(36 은 아직 만들어지지 않았다)
    navigate(gpa, 36, "http://127.0.0.1:1/"); // 만들어지기 전 — 만들어지면 보낸다
    testApply(gpa, .{ .browser_created = 36 });
    // 스모크 실측(앱): about:blank 의 끝(「거짓」·load_finished) 다음 실패 이동의 끝 — 「불러오는 중=참」 은 오지 않았다.
    testApply(gpa, .{ .url_changed = .{ .browser = 36, .url = "about:blank" } });
    testApply(gpa, .{ .load_finished = .{ .browser = 36, .http_status = 0 } });
    testApply(gpa, .{ .nav_state = .{ .browser = 36, .can_go_back = false, .can_go_forward = false, .loading = false } });
    try std.testing.expectEqual(@as(u32, 0), pageState(36).?.loads);
    testApply(gpa, .{ .load_finished = .{ .browser = 36, .http_status = 0 } });
    testApply(gpa, .{ .nav_state = .{ .browser = 36, .can_go_back = false, .can_go_forward = false, .loading = false } });
    try std.testing.expectEqual(@as(u32, 1), pageState(36).?.loads);
}

test "W9b③ 적대 리뷰 2 회차: JS 대화상자가 오면 그 탭의 DevTools 호출을 곧 끝내고(페이지가 멈췄다 — 30 초 기다리지 않게), 떠 있는 동안 새 호출은 거절한다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer {
        for (&devtools_pending) |*p| if (p.*) |*v| {
            v.result.deinit(gpa);
            p.* = null;
        };
        for (devtools_done.items) |*d| d.result.deinit(gpa);
        devtools_done.clearAndFree(gpa);
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        outbox_pending.deinit(gpa);
        outbox_pending = .empty;
        state = .off;
    }
    for ([_]u64{ 7, 9 }) |id| try devtoolsTestSurface(id, true);
    var rec: DevtoolsRecorder = .{};
    var other: DevtoolsRecorder = .{};
    _ = try devtoolsCall(gpa, 7, "Runtime.evaluate", "{}", rec.sink());
    _ = try devtoolsCall(gpa, 9, "Runtime.evaluate", "{}", other.sink());
    applyD(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .alert, .origin = "", .message = "hi" } });
    try std.testing.expectEqual(@as(usize, 1), rec.count); // 곧 끝났다
    try std.testing.expectEqual(@as(usize, 0), other.count); // 다른 탭은 그대로
    if (devtoolsCall(gpa, 7, "Runtime.evaluate", "{}", rec.sink())) |_| return error.TestUnexpectedResult else |_| {}
}

test "W9b③ 적대 리뷰 2 회차: 에이전트의 장은 sidecar 에도 new_tab_credit 으로 알리고, 사람의 장과 따로 센다" {
    const gpa = std.testing.allocator;
    state = .starting; // 보낸 frame 이 시험용 보관함에 남는다
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        outbox_pending.deinit(gpa);
        outbox_pending = .empty;
        state = .off;
    }
    try devtoolsTestSurface(7, true);
    var frames: [4]Message = undefined;
    grantNewTabCredit(gpa, 7, 5);
    try std.testing.expectEqual(@as(usize, 1), sentFrames(&frames));
    try std.testing.expectEqual(@as(u64, 7), frames[0].new_tab_credit);
    const s = surfaces.getPtr(7).?;
    try std.testing.expect(s.agent_new_tab_credits.any());
    try std.testing.expect(!s.new_tab_credits.any());
    try std.testing.expectEqual(@as(u64, 5), s.agent_credit_pane); // 2026-11-17 A3: 장을 준 pane — 그 장으로 열린 새 탭의 주인
}

fn w9b3r3Cleanup(gpa: std.mem.Allocator) void {
    for (&devtools_pending) |*p| if (p.*) |*v| {
        v.result.deinit(gpa);
        p.* = null;
    };
    for (devtools_done.items) |*d| d.result.deinit(gpa);
    devtools_done.clearAndFree(gpa);
    for (surfaces.values()) |*s| freeSurface(gpa, s);
    surfaces.deinit(gpa);
    surfaces = .empty;
    orphan_popups.deinit(gpa);
    orphan_popups = .empty;
    popup_reserved_len = 0;
    outbox_pending.clearAndFree(gpa);
    outbox_pending = .empty;
    state = .off;
}

test "W9b③ 적대 리뷰 3 회차: 대화상자 중에도 떼기(keyUp·mouseReleased)는 보낸다 — 누름은 거절(실측: 떼기는 곧 답하고 스크린샷·놓기는 멈춘다)" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer w9b3r3Cleanup(gpa);
    try devtoolsTestSurface(7, true);
    var rec: DevtoolsRecorder = .{};
    applyD(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .alert, .origin = "", .message = "hi" } });
    _ = try devtoolsCall(gpa, 7, "Input.dispatchKeyEvent", "{\"type\":\"keyUp\",\"key\":\"Enter\",\"code\":\"Enter\",\"windowsVirtualKeyCode\":13}", rec.sink());
    _ = try devtoolsCall(gpa, 7, "Input.dispatchMouseEvent", "{\"type\":\"mouseReleased\",\"x\":1,\"y\":1,\"button\":\"left\",\"clickCount\":1}", rec.sink());
    try std.testing.expectError(error.DialogShowing, devtoolsCall(gpa, 7, "Input.dispatchKeyEvent", "{\"type\":\"keyDown\",\"key\":\"Enter\"}", rec.sink()));
    try std.testing.expectError(error.DialogShowing, devtoolsCall(gpa, 7, "Input.dispatchMouseEvent", "{\"type\":\"mousePressed\",\"x\":1,\"y\":1}", rec.sink()));
    try std.testing.expectError(error.DialogShowing, devtoolsCall(gpa, 7, "Page.captureScreenshot", "{}", rec.sink()));
}

test "W9b③ 적대 리뷰 3 회차: 팝업(그 탭이 연 탭)의 대화상자는 연 탭의 호출도 곧 끝내고 새 호출을 거절한다 — 같은 렌더러라 연 탭도 멈춘다(실측 30 초)" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer w9b3r3Cleanup(gpa);
    try devtoolsTestSurface(7, true);
    try devtoolsTestSurface(9, true);
    surfaces.getPtr(7).?.new_tab_credits.grant(monotonicNow());
    reservePopupId(gpa, 100);
    applyD(gpa, .{ .popup_created = .{ .opener = 7, .browser = 100, .placement = .background, .url = "https://a.example/p" } });
    try std.testing.expect(surfaces.contains(100));
    var opener: DevtoolsRecorder = .{};
    var other: DevtoolsRecorder = .{};
    _ = try devtoolsCall(gpa, 7, "Runtime.evaluate", "{}", opener.sink());
    _ = try devtoolsCall(gpa, 9, "Runtime.evaluate", "{}", other.sink());
    applyD(gpa, .{ .js_dialog = .{ .browser = 100, .request = 1, .kind = .alert, .origin = "", .message = "from popup" } });
    try std.testing.expectEqual(@as(usize, 1), opener.count); // 연 탭의 호출도 곧 끝났다
    try std.testing.expectEqual(@as(usize, 0), other.count); // 관계없는 탭은 그대로
    try std.testing.expectError(error.DialogShowing, devtoolsCall(gpa, 7, "Runtime.evaluate", "{}", opener.sink()));
    try std.testing.expect(jsDialogShowing(7) and !jsDialogShowing(9));
}

test "W9b③ 적대 리뷰 3 회차: 대화상자 중 거절된 묶음 놓기는 대화상자가 답해진 뒤 보낸다(묶음이 이동 전까지 남지 않게)" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer w9b3r3Cleanup(gpa);
    try devtoolsTestSurface(7, true);
    var rec: DevtoolsRecorder = .{};
    applyD(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .alert, .origin = "", .message = "hi" } });
    try std.testing.expectError(error.DialogShowing, devtoolsCall(gpa, 7, "Runtime.releaseObjectGroup", "{\"objectGroup\":\"maru-w9b-5\"}", rec.sink()));
    var buf: [32]Message = undefined;
    const before = sentFrames(&buf);
    for (buf[0..before]) |m| if (m == .devtools_call) try std.testing.expect(!std.mem.eql(u8, m.devtools_call.method, "Runtime.releaseObjectGroup"));
    replyDialog(gpa, 7, testDialogToken(7).?, true, "", false, .program);
    const after = sentFrames(&buf);
    var released = false;
    for (buf[before..after]) |m| if (m == .devtools_call and std.mem.eql(u8, m.devtools_call.method, "Runtime.releaseObjectGroup")) {
        released = true;
    };
    try std.testing.expect(released);
}

test "W9b③ 적대 리뷰 3 회차: 사람의 장이 몇 초 전(초점만 준 누름)이고 에이전트의 장이 방금이면 새 탭은 에이전트 것이다 — 방금 받은 장이 그 팝업을 열었다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer w9b3r3Cleanup(gpa);
    try devtoolsTestSurface(7, true);
    const now = monotonicNow();
    const s = surfaces.getPtr(7).?;
    s.new_tab_credits.grant(now - 3000);
    s.agent_new_tab_credits.grant(now);
    applyD(gpa, .{ .open_tab = .{ .browser = 7, .placement = .foreground, .url = "https://e.test/a" } });
    try std.testing.expectEqual(@as(usize, 1), s.new_tabs.items.len);
    try std.testing.expect(s.new_tabs.items[0].by_agent);
    // 거꾸로 — 에이전트의 장이 몇 초 전이고 사람이 방금 눌렀으면 사람의 탭.
    s.agent_new_tab_credits.grant(now - 3000);
    s.new_tab_credits.grant(now);
    applyD(gpa, .{ .open_tab = .{ .browser = 7, .placement = .foreground, .url = "https://e.test/b" } });
    try std.testing.expectEqual(@as(usize, 2), s.new_tabs.items.len);
    try std.testing.expect(!s.new_tabs.items[1].by_agent);
}

test "W9b③ 적대 리뷰 3 회차: 대화상자로 곧 끝낸 호출도 sidecar 가 답할 때까지 자리를 쥔다 · 파일 선택은 막지 않는다 · 에이전트의 장으로 이어 받은 팝업은 에이전트 것" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer w9b3r3Cleanup(gpa);
    try devtoolsTestSurface(7, true);
    try devtoolsTestSurface(9, true);
    var rec: DevtoolsRecorder = .{};
    _ = try devtoolsCall(gpa, 7, "Runtime.evaluate", "{}", rec.sink());
    applyD(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .alert, .origin = "", .message = "hi" } });
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    try std.testing.expectEqual(@as(usize, 1), devtoolsUsed()); // sidecar 의 답(또는 버림 시한)까지 — 곧 풀면 같은 탭에 호출이 넘친다
    // 파일 선택은 페이지를 멈추지 않는다.
    applyD(gpa, .{ .file_dialog = .{ .browser = 9, .request = 2, .mode = .open } });
    try std.testing.expect(!jsDialogShowing(9));
    _ = try devtoolsCall(gpa, 9, "Runtime.evaluate", "{}", rec.sink());
    // 에이전트의 장으로 이어 받은 팝업(W6f②) — 에이전트 것으로 줄에 선다.
    surfaces.getPtr(9).?.agent_new_tab_credits.grant(monotonicNow());
    reservePopupId(gpa, 200);
    applyD(gpa, .{ .popup_created = .{ .opener = 9, .browser = 200, .placement = .foreground, .url = "https://a.example/q" } });
    const opener = surfaces.getPtr(9).?;
    try std.testing.expectEqual(@as(usize, 1), opener.new_tabs.items.len);
    try std.testing.expect(opener.new_tabs.items[0].by_agent);
}

test "W9b③ 적대 리뷰 4 회차: 대화상자가 떠 있으면 미룬 놓기를 보내지 않고 그대로 둔다 · 팝업이 연 팝업(손주)의 대화상자도 뿌리 탭을 막는다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer w9b3r3Cleanup(gpa);
    try devtoolsTestSurface(7, true);
    var rec: DevtoolsRecorder = .{};
    applyD(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .alert, .origin = "", .message = "hi" } });
    try std.testing.expectError(error.DialogShowing, devtoolsCall(gpa, 7, "Runtime.releaseObjectGroup", "{\"objectGroup\":\"maru-w9b-5\"}", rec.sink()));
    var buf: [32]Message = undefined;
    const before = sentFrames(&buf);
    flushDeferredCalls(gpa);
    flushDeferredCalls(gpa);
    try std.testing.expectEqual(before, sentFrames(&buf));
    try std.testing.expectEqual(@as(usize, 1), surfaces.getPtr(7).?.deferred_calls.items.len);
    // 손주 — 7 이 연 100, 100 이 연 101. 101 의 alert 는 뿌리 7 의 호출도 막는다.
    try devtoolsTestSurface(8, true);
    surfaces.getPtr(8).?.new_tab_credits.grant(monotonicNow());
    reservePopupId(gpa, 100);
    applyD(gpa, .{ .popup_created = .{ .opener = 8, .browser = 100, .placement = .background, .url = "https://a.example/p" } });
    surfaces.getPtr(100).?.new_tab_credits.grant(monotonicNow());
    reservePopupId(gpa, 101);
    applyD(gpa, .{ .popup_created = .{ .opener = 100, .browser = 101, .placement = .background, .url = "https://a.example/q" } });
    try std.testing.expect(surfaces.contains(101));
    applyD(gpa, .{ .js_dialog = .{ .browser = 101, .request = 2, .kind = .alert, .origin = "", .message = "grandchild" } });
    try std.testing.expect(jsDialogShowing(8));
}

test "W9b③ 적대 리뷰 5 회차: 에이전트가 물은 닫기가 떠나기 확인을 기다리는 동안 sidecar 가 다시 떠도 탭을 닫지 않는다(사용자가 정한다)" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer w9b3r3Cleanup(gpa);
    try devtoolsTestSurface(7, true);
    try devtoolsTestSurface(8, true);
    state = .running; // 물은 닫기는 엔진이 돌 때만(보낸 frame 은 시험이 보지 않는다)
    try std.testing.expect(askCloseByAgent(gpa, 7, monotonicNow()));
    applyD(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .before_unload, .origin = "", .message = "" } });
    try std.testing.expectEqual(CloseAskPhase.asked, closeAskPhase(7));
    try std.testing.expect(askClose(gpa, 8, monotonicNow())); // 사람의 닫기 — 그대로 닫는다(W6j)
    forgetSidecar(gpa);
    try std.testing.expect(closeAskPhase(7) != .closed);
    try std.testing.expectEqual(CloseAskPhase.closed, closeAskPhase(8));
}

test "W9b③ 적대 리뷰 5 회차: 미룬 놓기는 tick 마다 탭에 하나씩 보낸다(몰아 보내면 다음 op 의 자리를 뺏는다)" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer w9b3r3Cleanup(gpa);
    try devtoolsTestSurface(7, true);
    var rec: DevtoolsRecorder = .{};
    applyD(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .alert, .origin = "", .message = "hi" } });
    for (0..3) |_| try std.testing.expectError(error.DialogShowing, devtoolsCall(gpa, 7, "Runtime.releaseObjectGroup", "{\"objectGroup\":\"g\"}", rec.sink()));
    replyDialog(gpa, 7, testDialogToken(7).?, true, "", false, .program); // 하나 보낸다
    try std.testing.expectEqual(@as(usize, 2), surfaces.getPtr(7).?.deferred_calls.items.len);
}

/// 보낸 frame 가운데 DevTools 호출의 메서드(차례대로)를 `out` 에 — 그 수.
fn sentDevtoolsMethods(out: [][]const u8) usize {
    var buf: [32]Message = undefined;
    const n = sentFrames(&buf);
    var calls: usize = 0;
    for (buf[0..n]) |m| if (m == .devtools_call and calls < out.len) {
        out[calls] = m.devtools_call.method;
        calls += 1;
    };
    return calls;
}

test "W9c③ 적대 리뷰 3·4 회차: 업로드의 정리(떼기·놓기)는 미룬 줄로 — 대화상자가 사라진 뒤 떼기부터, 앞의 것이 자리를 놓아야 다음(탭마다 하나), 다른 메서드는 버린다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer w9b3r3Cleanup(gpa);
    try devtoolsTestSurface(7, true);
    // change 처리기의 alert — 업로드가 답을 낸 뒤 떼기·놓기를 정리로 넘긴다(곧 보내지 않는다).
    applyD(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .alert, .origin = "", .message = "got 1" } });
    devtoolsCleanup(gpa, 7, "Runtime.callFunctionOn", "{\"objectId\":\"o-1\"}");
    devtoolsCleanup(gpa, 7, "Runtime.releaseObjectGroup", "{\"objectGroup\":\"maru-w9b-42\"}");
    devtoolsCleanup(gpa, 7, "Runtime.evaluate", "{}"); // 정리가 아니다 — 버린다
    devtoolsCleanup(gpa, 99, "Runtime.releaseObjectGroup", "{}"); // 모르는 탭 — 버린다
    try std.testing.expectEqual(@as(usize, 2), surfaces.getPtr(7).?.deferred_calls.items.len);
    outbox_pending.clearRetainingCapacity();
    replyDialog(gpa, 7, testDialogToken(7).?, true, "", false, .program); // 답 뒤에 하나(떼기)
    flushDeferredCalls(gpa); // 떼기가 아직 자리를 쥐었다 — 놓기는 기다린다(4 회차: 붙잡힌 정리 둘이 자리 둘을 다 쥐었다)
    var methods: [4][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), sentDevtoolsMethods(&methods));
    try std.testing.expectEqualStrings("Runtime.callFunctionOn", methods[0]);
    try std.testing.expectEqual(@as(usize, 1), devtoolsUsed());
    // sidecar 가 떼기에 답했다 — 다음 tick 에 놓기.
    applyD(gpa, .{ .devtools_result = .{ .browser = 7, .call = surfaces.getPtr(7).?.deferred_in_flight, .status = .ok, .size = 0 } });
    try std.testing.expectEqual(@as(usize, 0), devtoolsUsed());
    flushDeferredCalls(gpa);
    try std.testing.expectEqual(@as(usize, 2), sentDevtoolsMethods(&methods));
    try std.testing.expectEqualStrings("Runtime.releaseObjectGroup", methods[1]);
    try std.testing.expectEqual(@as(usize, 0), surfaces.getPtr(7).?.deferred_calls.items.len);
    try std.testing.expectEqual(@as(usize, 1), devtoolsUsed()); // 놓기의 자리는 sidecar 가 답할 때까지 센다(답은 버린다)
    // 시한이 지나도 버린 자리로 남는다 — 그동안 다음 정리는 기다린다(자리 셈이 그대로).
    expireDevtoolsD(gpa, monotonicNow() + devtools_timeout_ms + 1);
    try std.testing.expectEqual(@as(usize, 1), devtoolsUsed());
    devtoolsCleanup(gpa, 7, "Runtime.releaseObjectGroup", "{\"objectGroup\":\"maru-w9b-43\"}");
    flushDeferredCalls(gpa);
    try std.testing.expectEqual(@as(usize, 2), sentDevtoolsMethods(&methods));
    try std.testing.expectEqual(@as(usize, 1), surfaces.getPtr(7).?.deferred_calls.items.len);
}

test "wire 30(2026-11-20 iframe 업로드): 미룬 정리는 그 frame 세션을 쥐고 보낸다 — 다른 사이트 iframe 의 떼기·놓기가 root 로 가지 않는다, 빈 글은 root" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer w9b3r3Cleanup(gpa);
    try devtoolsTestSurface(7, true);
    applyD(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .alert, .origin = "", .message = "got 1" } });
    devtoolsCleanupIn(gpa, 7, "AB12CD", "Runtime.callFunctionOn", "{\"objectId\":\"o-1\"}");
    devtoolsCleanupIn(gpa, 7, "", "Runtime.releaseObjectGroup", "{\"objectGroup\":\"maru-w9b-42\"}");
    devtoolsCleanupIn(gpa, 7, "not hex\"", "Runtime.releaseObjectGroup", "{}"); // 16 진이 아니다 — 보낼 때 거절(버린다)
    outbox_pending.clearRetainingCapacity();
    replyDialog(gpa, 7, testDialogToken(7).?, true, "", false, .program);
    flushDeferredCalls(gpa);
    var buf: [32]Message = undefined;
    var n = sentFrames(&buf);
    var frames_sent: [4][]const u8 = undefined;
    var k: usize = 0;
    for (buf[0..n]) |m| if (m == .devtools_call and k < frames_sent.len) {
        frames_sent[k] = m.devtools_call.frame;
        k += 1;
    };
    try std.testing.expectEqual(@as(usize, 1), k);
    try std.testing.expectEqualStrings("AB12CD", frames_sent[0]);
    applyD(gpa, .{ .devtools_result = .{ .browser = 7, .call = surfaces.getPtr(7).?.deferred_in_flight, .status = .ok, .size = 0 } });
    outbox_pending.clearRetainingCapacity();
    flushDeferredCalls(gpa);
    n = sentFrames(&buf);
    k = 0;
    for (buf[0..n]) |m| if (m == .devtools_call and k < frames_sent.len) {
        frames_sent[k] = m.devtools_call.frame;
        k += 1;
    };
    try std.testing.expectEqual(@as(usize, 1), k);
    try std.testing.expectEqualStrings("", frames_sent[0]);
}

test "wire 30(적대 검증 9·14 회차): 앱이 보내는 frame 호출은 kick 이 없어도 그 frame 을 싣고, 대화상자 중 놓기는 그 frame 으로 미룬다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer w9b3r3Cleanup(gpa);
    try devtoolsTestSurface(7, true);
    var rec: DevtoolsRecorder = .{};
    outbox_pending.clearRetainingCapacity();
    const c1 = try devtoolsCallKickIn(gpa, 7, "AB12CD", "Page.getFrameTree", "{}", rec.sink(), .none);
    var buf: [32]Message = undefined;
    var n = sentFrames(&buf);
    var got: ?[]const u8 = null;
    for (buf[0..n]) |m| if (m == .devtools_call) {
        got = m.devtools_call.frame;
    };
    try std.testing.expectEqualStrings("AB12CD", got.?);
    // 대화상자가 떠 있으면 놓기는 미뤄지고, 닫힌 뒤 그 frame 의 세션으로 간다(root 로 가면 그 세션의 묶음이 남았다).
    applyD(gpa, .{ .devtools_result = .{ .browser = 7, .call = c1, .status = .ok, .size = 0 } });
    applyD(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .alert, .origin = "", .message = "got 1" } });
    _ = devtoolsCallIn(gpa, 7, "AB12CD", "Runtime.releaseObjectGroup", "{\"objectGroup\":\"maru-w9b-42\"}", rec.sink()) catch {};
    outbox_pending.clearRetainingCapacity();
    replyDialog(gpa, 7, testDialogToken(7).?, true, "", false, .program);
    flushDeferredCalls(gpa);
    n = sentFrames(&buf);
    got = null;
    for (buf[0..n]) |m| if (m == .devtools_call and std.mem.eql(u8, m.devtools_call.method, "Runtime.releaseObjectGroup")) {
        got = m.devtools_call.frame;
    };
    try std.testing.expectEqualStrings("AB12CD", got.?);
}

test "W9c③ 적대 리뷰 4 회차 재현 N3: 확정되지 않은 이동 중에는 미룬 호출을 보내지 않는다 — 확정(새 문서)이나 불러오기 끝 뒤에 보낸다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer w9b3r3Cleanup(gpa);
    try devtoolsTestSurface(7, true);
    // 「떠나기」 답 뒤처럼 — 주 프레임 이동이 시작됐고 아직 확정되지 않았다. 그 사이 보낸 페이지 호출은 Chromium 이 확정까지 붙잡는다.
    applyD(gpa, .{ .main_frame_navigating = 7 });
    try std.testing.expect(navigationUncommitted(7));
    devtoolsCleanup(gpa, 7, "Runtime.callFunctionOn", "{\"objectId\":\"o-1\"}");
    devtoolsCleanup(gpa, 7, "Runtime.releaseObjectGroup", "{\"objectGroup\":\"maru-w9b-42\"}");
    outbox_pending.clearRetainingCapacity();
    flushDeferredCalls(gpa);
    flushDeferredCalls(gpa);
    var methods: [4][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), sentDevtoolsMethods(&methods));
    try std.testing.expectEqual(@as(usize, 0), devtoolsUsed()); // 에이전트의 다음 op 은 자리 둘을 다 쓴다
    try std.testing.expectEqual(@as(usize, 2), surfaces.getPtr(7).?.deferred_calls.items.len);
    applyD(gpa, .{ .page_started = 7 }); // 확정 — 새 문서
    flushDeferredCalls(gpa);
    try std.testing.expectEqual(@as(usize, 1), sentDevtoolsMethods(&methods));
    try std.testing.expectEqualStrings("Runtime.callFunctionOn", methods[0]);
}

// ── W9c③ 적대 리뷰 5 회차 ──
// N3 의 고침은 `nav_uncommitted` 를 보지만, 그 값을 켜는 `main_frame_navigating`(CEF `on_before_browse`)은 떠나기 확인에 답한 **뒤에** 온다 — 실측
// review_w9c3_r4/probe/out/t_bu_leave.out: `reply 1 last 1` 6721 ms → `main_frame_navigating` 6722 ms → `page_started` 6729 ms. `replyDialog` 는 답을
// 보낸 그 자리에서 `flushDeferredCalls` 를 부르므로 미룬 줄의 첫 호출(떼기)은 이동이 「확정되지 않은」 것으로 적히기 전에 나가 확정까지 붙잡힌다
// (W9a 4·5 회차 실측). 업로드의 change 처리기가 떠나기 확인을 띄운 경우(D1 의 dialog:true)에는 대화상자로 끝낸 넣기의 자리(sidecar 가 답할 때까지)와
// 이 떼기가 그 탭의 자리 둘을 함께 쥔다 — 4 회차 N3 가 막으려던 그 모양이다.
test "W9c③ 적대 리뷰 5 회차 재현 N3b: 떠나기 확인에 「떠나기」 로 답한 순간의 flush 는 main_frame_navigating 보다 먼저다 — 미룬 정리를 확정 전에 보내지 않아야 한다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer w9b3r3Cleanup(gpa);
    try devtoolsTestSurface(7, true);
    // change 처리기가 떠나기 확인을 띄운 업로드 — dialog:true 로 답하고 떼기·놓기를 정리로 넘겼다(대화상자 동안 미룬다).
    applyD(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .before_unload, .origin = "", .message = "" } });
    devtoolsCleanup(gpa, 7, "Runtime.callFunctionOn", "{\"objectId\":\"o-1\"}");
    devtoolsCleanup(gpa, 7, "Runtime.releaseObjectGroup", "{\"objectGroup\":\"maru-w9b-42\"}");
    outbox_pending.clearRetainingCapacity();
    replyDialog(gpa, 7, testDialogToken(7).?, true, "", false, .program); // 「떠나기」 — 이동은 이제 시작된다
    applyD(gpa, .{ .main_frame_navigating = 7 }); // 실측: 답 뒤 1 ms
    var methods: [4][]const u8 = undefined;
    const sent = sentDevtoolsMethods(&methods);
    if (sent != 0) {
        std.debug.print("N3b: the leave answer flushed {d} deferred call(s) ({s}) before the navigation was marked uncommitted — it is held until commit and holds {d} DevTools slot(s) of the tab\n", .{ sent, methods[0], devtoolsUsed() });
        return error.TestUnexpectedResult;
    }
    // 확정(새 문서) 뒤에는 떼기부터 나간다.
    applyD(gpa, .{ .page_started = 7 });
    flushDeferredCalls(gpa);
    try std.testing.expectEqual(@as(usize, 1), sentDevtoolsMethods(&methods));
    try std.testing.expectEqualStrings("Runtime.callFunctionOn", methods[0]);
}

test "W9c③ 적대 리뷰 5 회차 N3b: 「머물기」 답 뒤에는 미룬 정리를 곧 보낸다 — 「떠나기」 뒤 주 프레임 이동이 오지 않아도(하위 프레임의 떠나기 확인 등) 불러오기의 끝이 푼다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer w9b3r3Cleanup(gpa);
    try devtoolsTestSurface(7, true);
    var methods: [4][]const u8 = undefined;
    // 머물기 — 이동이 없다. 답한 그 자리에서 보낸다.
    applyD(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .before_unload, .origin = "", .message = "" } });
    devtoolsCleanup(gpa, 7, "Runtime.releaseObjectGroup", "{\"objectGroup\":\"maru-w9b-41\"}");
    outbox_pending.clearRetainingCapacity();
    replyDialog(gpa, 7, testDialogToken(7).?, false, "", false, .program);
    try std.testing.expect(!navigationUncommitted(7));
    try std.testing.expectEqual(@as(usize, 1), sentDevtoolsMethods(&methods));
    applyD(gpa, .{ .devtools_result = .{ .browser = 7, .call = surfaces.getPtr(7).?.deferred_in_flight, .status = .ok, .size = 0 } });
    // 떠나기가 아닌 대화상자(alert)의 「확인」 도 이동이 아니다.
    applyD(gpa, .{ .js_dialog = .{ .browser = 7, .request = 2, .kind = .alert, .origin = "", .message = "" } });
    devtoolsCleanup(gpa, 7, "Runtime.releaseObjectGroup", "{\"objectGroup\":\"maru-w9b-42\"}");
    outbox_pending.clearRetainingCapacity();
    replyDialog(gpa, 7, testDialogToken(7).?, true, "", false, .program);
    try std.testing.expect(!navigationUncommitted(7));
    try std.testing.expectEqual(@as(usize, 1), sentDevtoolsMethods(&methods));
    applyD(gpa, .{ .devtools_result = .{ .browser = 7, .call = surfaces.getPtr(7).?.deferred_in_flight, .status = .ok, .size = 0 } });
    // 떠나기 — 주 프레임 이동이 오지 않고 불러오기만 시작했다 끝났다. 끝(「불러오는 중 아님」)이 풀어 보낸다.
    applyD(gpa, .{ .js_dialog = .{ .browser = 7, .request = 3, .kind = .before_unload, .origin = "", .message = "" } });
    devtoolsCleanup(gpa, 7, "Runtime.releaseObjectGroup", "{\"objectGroup\":\"maru-w9b-43\"}");
    outbox_pending.clearRetainingCapacity();
    replyDialog(gpa, 7, testDialogToken(7).?, true, "", false, .program);
    try std.testing.expect(navigationUncommitted(7));
    flushDeferredCalls(gpa);
    try std.testing.expectEqual(@as(usize, 0), sentDevtoolsMethods(&methods));
    applyD(gpa, .{ .nav_state = .{ .browser = 7, .can_go_back = false, .can_go_forward = false, .loading = true } });
    applyD(gpa, .{ .nav_state = .{ .browser = 7, .can_go_back = false, .can_go_forward = false, .loading = false } });
    try std.testing.expect(!navigationUncommitted(7));
    flushDeferredCalls(gpa);
    try std.testing.expectEqual(@as(usize, 1), sentDevtoolsMethods(&methods));
    try std.testing.expectEqualStrings("Runtime.releaseObjectGroup", methods[0]);
}

test "W9c③ 적대 리뷰 3 회차: devtoolsLimitWait 는 보낸 호출의 시한을 줄인다(늘리지 않는다) — 그 시각이 지나면 timeout" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer w9b3r3Cleanup(gpa);
    try devtoolsTestSurface(7, true);
    var rec: DevtoolsRecorder = .{};
    const call = try devtoolsCall(gpa, 7, "Runtime.callFunctionOn", "{}", rec.sink());
    const now = monotonicNow();
    devtoolsLimitWait(7, call, 1_000);
    devtoolsLimitWait(7, call, 60_000); // 늘리지 않는다
    expireDevtoolsD(gpa, now + 500);
    try std.testing.expectEqual(@as(usize, 0), rec.count);
    expireDevtoolsD(gpa, now + 5_000); // 30 초 시한이면 아직이다
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    try std.testing.expectEqual(DevtoolsOutcome.timeout, rec.outcome.?);
}

test "W9a: 에이전트 이동의 끝 — 계획 공격 3 회차에 잰 sidecar 의 차례대로(보통·앞 문서 끊김·실패·204·about:blank·떠나기 확인)" {
    const gpa = std.testing.allocator;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        testForget(gpa);
    }
    const T = struct {
        fn ns(id: u64, loading: bool) Message {
            return .{ .nav_state = .{ .browser = id, .can_go_back = false, .can_go_forward = false, .loading = loading } };
        }
        fn fin(id: u64, status: i32) Message {
            return .{ .load_finished = .{ .browser = id, .http_status = status } };
        }
    };
    try testHold(gpa, 41);
    try std.testing.expect(!agentNavigate(gpa, 41, "https://a.test/")); // 브라우저가 아직 없다(적대 리뷰 1 회차 — 보낼 곳이 없는데 25 초를 기다렸다)
    testRunning(41);
    try std.testing.expect(!agentNavigate(gpa, 99, "https://a.test/")); // 한 번도 배치되지 않은 탭
    // 보통의 불러오기 — 404 도 불러온 것이다.
    try std.testing.expect(agentNavigate(gpa, 41, "https://a.test/"));
    testApply(gpa, T.ns(41, true));
    testApply(gpa, .{ .page_started = 41 });
    testApply(gpa, .{ .url_changed = .{ .browser = 41, .url = "https://a.test/" } });
    try std.testing.expect(!agentNavState(41).?.done);
    testApply(gpa, T.fin(41, 404));
    try std.testing.expect(agentNavState(41).?.done and agentNavState(41).?.loaded);
    testApply(gpa, T.ns(41, false));
    try std.testing.expect(agentNavState(41).?.loaded); // 끝난 뒤의 「아님」 이 바꾸지 않는다
    endAgentNav(41);
    try std.testing.expect(!agentNavState(41).?.active);
    // 앞 문서를 불러오는 중에 보냈다 — 새 문서 전 앞 문서의 늦은 끝(200)·끊김(-3)은 넘긴다.
    testApply(gpa, T.ns(41, true));
    try std.testing.expect(agentNavigate(gpa, 41, "https://b.test/"));
    testApply(gpa, T.fin(41, 200)); // 앞 문서가 늦게 끝났다 — 새 문서가 아직 시작되지 않았다
    try std.testing.expect(!agentNavState(41).?.done);
    testApply(gpa, .{ .page_started = 41 });
    testApply(gpa, T.fin(41, -3));
    try std.testing.expect(!agentNavState(41).?.done);
    testApply(gpa, T.fin(41, 200));
    try std.testing.expect(agentNavState(41).?.done and agentNavState(41).?.loaded);
    testApply(gpa, T.ns(41, false));
    endAgentNav(41);
    // 실패한 이동(접속 거부) — 0, 새 문서 없음.
    try std.testing.expect(agentNavigate(gpa, 41, "http://127.0.0.1:1/"));
    testApply(gpa, T.ns(41, true));
    testApply(gpa, T.fin(41, 0));
    try std.testing.expect(agentNavState(41).?.done and !agentNavState(41).?.loaded);
    testApply(gpa, T.ns(41, false));
    endAgentNav(41);
    // 204·다운로드·# — 문서 없이 불러오는 중 → 아님.
    try std.testing.expect(agentNavigate(gpa, 41, "https://b.test/204"));
    testApply(gpa, T.ns(41, true));
    try std.testing.expect(!agentNavState(41).?.done);
    testApply(gpa, T.ns(41, false));
    try std.testing.expect(agentNavState(41).?.done and !agentNavState(41).?.loaded);
    endAgentNav(41);
    // about:blank — 0 이지만 새 문서가 시작됐다.
    try std.testing.expect(agentNavigate(gpa, 41, "about:blank"));
    testApply(gpa, T.ns(41, true));
    testApply(gpa, .{ .page_started = 41 });
    testApply(gpa, .{ .url_changed = .{ .browser = 41, .url = "about:blank" } });
    testApply(gpa, T.fin(41, 0));
    try std.testing.expect(agentNavState(41).?.done and agentNavState(41).?.loaded);
    endAgentNav(41);
    // 떠나기 확인 — 곧 알린다.
    try std.testing.expect(agentNavigate(gpa, 41, "https://c.test/"));
    testApply(gpa, T.ns(41, true));
    testApply(gpa, .{ .js_dialog = .{ .browser = 41, .request = 1, .kind = .before_unload, .origin = "", .message = "" } });
    try std.testing.expect(agentNavState(41).?.before_unload and !agentNavState(41).?.done);
    endAgentNav(41);
}

test "W9a 변이 생존: 보낸 뒤 「불러오는 중」 을 보기 전의 「아님」 은 끝이 아니다 · 만든 직후 about:blank 의 문서는 에이전트 이동의 문서가 아니다" {
    const gpa = std.testing.allocator;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        testForget(gpa);
    }
    const ns = struct {
        fn f(id: u64, loading: bool) Message {
            return .{ .nav_state = .{ .browser = id, .can_go_back = false, .can_go_forward = false, .loading = loading } };
        }
    }.f;
    try testHold(gpa, 42);
    testRunning(42);
    // 쉬던 탭에 보냈다 — 앞 문서의 「아님」 되풀이(뒤로 가기 가능 여부 바뀜 등)는 이 이동의 끝이 아니다.
    try std.testing.expect(agentNavigate(gpa, 42, "https://a.test/"));
    testApply(gpa, ns(42, false));
    try std.testing.expect(!agentNavState(42).?.done);
    testApply(gpa, ns(42, true));
    testApply(gpa, ns(42, false));
    try std.testing.expect(agentNavState(42).?.done and !agentNavState(42).?.loaded);
    endAgentNav(42);
    // 만든 직후(about:blank) — 그 문서의 page_started 뒤 실패한 이동(0, 주소는 about:blank 그대로)은 불러온 것이 아니다.
    try testHold(gpa, 43);
    testRunning(43);
    try std.testing.expect(agentNavigate(gpa, 43, "http://127.0.0.1:1/"));
    testApply(gpa, .{ .browser_created = 43 }); // 다시 만들어졌다 — 첫 about:blank 를 기다린다
    testApply(gpa, .{ .page_started = 43 });
    testApply(gpa, .{ .url_changed = .{ .browser = 43, .url = "about:blank" } });
    testApply(gpa, .{ .load_finished = .{ .browser = 43, .http_status = 0 } }); // 첫 about:blank 의 끝(넘긴다)
    try std.testing.expect(!agentNavState(43).?.done);
    testApply(gpa, .{ .load_finished = .{ .browser = 43, .http_status = 0 } }); // 실패한 이동의 끝
    try std.testing.expect(agentNavState(43).?.done and !agentNavState(43).?.loaded);
    endAgentNav(43);
}

test "W9a 적대 리뷰 5 회차: 확정되지 않은 이동은 주 프레임 이동 시작(on_before_browse)부터 확정·끝·불러오기 끝까지 — iframe 의 불러오기는 아니고, 이미 불러오는 중에 시작된 이동도 잡는다" {
    const gpa = std.testing.allocator;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        testForget(gpa);
    }
    const ns = struct {
        fn f(id: u64, loading: bool) Message {
            return .{ .nav_state = .{ .browser = id, .can_go_back = false, .can_go_forward = false, .loading = loading } };
        }
    }.f;
    try testHold(gpa, 44);
    testRunning(44);
    try std.testing.expect(!navigationUncommitted(44));
    // iframe 만 불러온다(주 프레임 이동 없음) — 확정되지 않은 이동이 아니다(5 회차: 늦게 붙는 iframe 동안 exec 을 거절했다).
    testApply(gpa, ns(44, true));
    try std.testing.expect(!navigationUncommitted(44));
    // 이미 불러오는 중에 주 프레임 이동이 시작된다(5 회차: 「불러오는 중」 변화가 없어 놓쳤다).
    testApply(gpa, .{ .main_frame_navigating = 44 });
    try std.testing.expect(navigationUncommitted(44));
    testApply(gpa, .{ .page_started = 44 });
    try std.testing.expect(!navigationUncommitted(44));
    // 실패한 이동(오류 페이지 — load_finished 0)과 문서 없는 이동(204·다운로드 — 불러오기 끝)도 푼다.
    testApply(gpa, .{ .main_frame_navigating = 44 });
    testApply(gpa, .{ .load_finished = .{ .browser = 44, .http_status = 0 } });
    try std.testing.expect(!navigationUncommitted(44));
    testApply(gpa, .{ .main_frame_navigating = 44 });
    testApply(gpa, ns(44, false));
    try std.testing.expect(!navigationUncommitted(44));
}

test "W9a 변이 생존 재현: 다른 호스트 가족 탭의 대화상자 중에도 terminate 는 보낸다(다른 렌더러 — 스크립트가 돈다), 다른 호출과 같은 호스트면 거절" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer w9b3r3Cleanup(gpa);
    try devtoolsTestSurface(7, true);
    try devtoolsTestSurface(9, true);
    applyD(gpa, .{ .url_changed = .{ .browser = 7, .url = "http://127.0.0.1:8000/a.html" } });
    surfaces.getPtr(9).?.popup_family = 7;
    var rec: DevtoolsRecorder = .{};
    applyD(gpa, .{ .js_dialog = .{ .browser = 9, .request = 1, .kind = .alert, .origin = "http://localhost:8000", .message = "" } });
    try std.testing.expect(jsDialogShowing(7));
    _ = try devtoolsCall(gpa, 7, "Runtime.terminateExecution", "{}", rec.sink());
    try std.testing.expectError(error.DialogShowing, devtoolsCall(gpa, 7, "Runtime.evaluate", "{}", rec.sink()));
    replyDialog(gpa, 9, testDialogToken(9) orelse return error.NoDialog, true, "", false, .program);
    applyD(gpa, .{ .js_dialog = .{ .browser = 9, .request = 2, .kind = .alert, .origin = "http://127.0.0.1:8000", .message = "" } });
    try std.testing.expectError(error.DialogShowing, devtoolsCall(gpa, 7, "Runtime.terminateExecution", "{}", rec.sink()));
}

test "W9a 적대 리뷰 5 회차: 가족 탭의 대화상자는 같은 호스트면 스크립트를 멈춘 것(같은 렌더러), 다른 호스트면 아니다 — 자기 대화상자는 늘 멈춘 것" {
    const gpa = std.testing.allocator;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        testForget(gpa);
    }
    try testHold(gpa, 51);
    try testHold(gpa, 52);
    testRunning(51);
    testRunning(52);
    testApply(gpa, .{ .url_changed = .{ .browser = 51, .url = "http://127.0.0.1:8000/a.html" } });
    surfaces.getPtr(52).?.popup_family = 51;
    try std.testing.expect(!dialogPausesScript(51));
    // 다른 호스트(localhost — 다른 렌더러)의 alert — 51 의 스크립트는 돈다.
    testApply(gpa, .{ .js_dialog = .{ .browser = 52, .request = 1, .kind = .alert, .origin = "http://localhost:8000", .message = "" } });
    try std.testing.expect(jsDialogShowing(51) and !dialogPausesScript(51));
    replyDialog(gpa, 52, testDialogToken(52) orelse return error.NoDialog, true, "", false, .program);
    // 같은 호스트(같은 렌더러)의 confirm — 51 의 스크립트도 멈췄다.
    testApply(gpa, .{ .js_dialog = .{ .browser = 52, .request = 2, .kind = .confirm, .origin = "http://127.0.0.1:8000", .message = "" } });
    try std.testing.expect(dialogPausesScript(51));
    replyDialog(gpa, 52, testDialogToken(52) orelse return error.NoDialog, true, "", false, .program);
    // 자기 대화상자.
    testApply(gpa, .{ .js_dialog = .{ .browser = 51, .request = 3, .kind = .alert, .origin = "http://127.0.0.1:8000", .message = "" } });
    try std.testing.expect(dialogPausesScript(51));
}

// ── W9c②: 에이전트의 대화상자 답 ───────────────────────────────────────────────────────────────────────────────

/// 시험의 grant·에이전트 탭 표(탭 번호 비트 — 0..63).
const TestAccess = struct {
    granted: u64 = 0,
    fn has(bits: u64, tab: u64) bool {
        return tab < 64 and bits & (@as(u64, 1) << @intCast(tab)) != 0;
    }
    fn grantedFn(ctx: ?*const anyopaque, tab: u64) bool {
        const self: *const TestAccess = @ptrCast(@alignCast(ctx.?));
        return has(self.granted, tab);
    }
    fn access(self: *const TestAccess) DialogAccess {
        return .{ .ctx = self, .granted = grantedFn };
    }
};

/// 시험 전용: 번호 없는 `agentReplyDialog` 가 고를 대화상자(그 탭의 첫 JS 대화상자, 없으면 첫 파일 선택)의 원인(`dialogList` 와 같은 `entryOf`).
pub fn testReplyCause(surface_id: u64) dialog_cause.Cause {
    if (!builtin.is_test) @compileError("test only");
    const s = surfaces.getPtr(surface_id).?;
    for (s.dialogs.items) |*d| switch (d.kind) {
        .alert, .confirm, .prompt, .before_unload => return entryOf(surface_id, s, d).cause,
        else => {},
    };
    for (s.dialogs.items) |*d| if (d.kind.isFile()) return entryOf(surface_id, s, d).cause;
    unreachable;
}

fn testLastDialog(surface_id: u64) *Dialog {
    const s = surfaces.getPtr(surface_id).?;
    return &s.dialogs.items[s.dialogs.items.len - 1];
}

// 워크스페이스가 저장할 주소의 엔진 쪽 사실(`requestFacts` → L2 `workspace.browserTermUrl`). 복원한 탭의 주소가 열리지 않거나(접속 거부) 엔진이
// 뜨기 전에 저장되면 그 탭이 다음 실행에 사라졌다(2026-11-17 실측) — 보낸 이동이 열려 있으면 그 주소가 남아야 하고, 다운로드처럼 문서 없이
// 끝난 이동은 남지 않아야 한다(다음 실행마다 다시 받는다).
test "requestFacts: 만드는 중·진행 중·오류 페이지는 열린 이동, 문서 없이 끝난 이동은 닫힘, 새 이동이 오류 표지를 내린다" {
    const gpa = std.testing.allocator;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        testForget(gpa);
    }
    try std.testing.expect(requestFacts(61) == null); // 모르는 탭
    try testHold(gpa, 61);
    // 만들어지기 전 — 복원 주소를 넘겼다(`last_url` 만, 보내지 않았다).
    navigate(gpa, 61, "https://r.test/a");
    {
        const f = requestFacts(61).?;
        try std.testing.expect(f.address == null);
        try std.testing.expectEqualStrings("https://r.test/a", f.requested.?);
        try std.testing.expect(f.open);
    }
    testRunning(61);
    // 만들어졌는데 아직 아무것도 보내지 않았다 — 닫힘(만들어질 때 보내는 길은 `browser_created`).
    try std.testing.expect(!requestFacts(61).?.open);
    // 보낸 이동이 진행 중.
    navigate(gpa, 61, "https://r.test/b");
    try std.testing.expect(requestFacts(61).?.open);
    // 접속 거부 — 오류 페이지로 끝났다(불러오기도 끝난다). 열린 채.
    testApply(gpa, .{ .nav_state = .{ .browser = 61, .can_go_back = false, .can_go_forward = false, .loading = true } });
    testApply(gpa, .{ .error_page = .{ .browser = 61, .error_code = -102 } });
    testApply(gpa, .{ .nav_state = .{ .browser = 61, .can_go_back = false, .can_go_forward = false, .loading = false } });
    {
        const f = requestFacts(61).?;
        try std.testing.expect(f.open);
        try std.testing.expect(f.address == null);
        try std.testing.expectEqualStrings("https://r.test/b", f.requested.?);
    }
    // 새 이동(다운로드 주소)이 오류 표지를 내린다 — 문서 없이 끝나면(오류 페이지 없음) 닫힘.
    navigate(gpa, 61, "https://r.test/file.zip");
    testApply(gpa, .{ .nav_state = .{ .browser = 61, .can_go_back = false, .can_go_forward = false, .loading = true } });
    testApply(gpa, .{ .nav_state = .{ .browser = 61, .can_go_back = false, .can_go_forward = false, .loading = false } });
    try std.testing.expect(!requestFacts(61).?.open);
    // 주소가 오면 그것이 엔진이 안 주소다.
    testApply(gpa, .{ .url_changed = .{ .browser = 61, .url = "https://a.test/" } });
    try std.testing.expectEqualStrings("https://a.test/", requestFacts(61).?.address.?);
}

test "페이지 소스 보기: 소스 탭은 view-source 주소를 보이고(CEF 는 안쪽 주소를 알린다), 그 탭에서는 다시 열지 않으며, 다른 문서로 가면 안쪽 주소로 돌아간다" {
    const gpa = std.testing.allocator;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        testForget(gpa);
    }
    try testHold(gpa, 72);
    testRunning(72);
    testApply(gpa, .{ .url_changed = .{ .browser = 72, .url = "https://a.test/page" } });
    try std.testing.expect(queueViewSourceTab(gpa, 72));
    const opened = takeNewTab(72).?;
    defer gpa.free(opened.url);
    try std.testing.expectEqualStrings("view-source:https://a.test/page", opened.url);
    try std.testing.expectEqual(ws.new_tab.Placement.foreground, opened.placement);

    // 소스 탭 — maru 가 view-source 주소로 보냈고 CEF 는 안쪽 주소를 알린다.
    try testHold(gpa, 73);
    testRunning(73);
    navigate(gpa, 73, "view-source:https://a.test/page");
    testApply(gpa, .{ .url_changed = .{ .browser = 73, .url = "https://a.test/page" } });
    try std.testing.expectEqualStrings("view-source:https://a.test/page", takeNavUpdate(73).?.url);
    try std.testing.expectEqualStrings("view-source:https://a.test/page", shownUrl(73).?);
    try std.testing.expectEqualStrings("view-source:https://a.test/page", requestFacts(73).?.address.?); // 저장도
    try std.testing.expectEqualStrings("https://a.test/page", docUrl(73).?); // 보안 판단은 안쪽 주소
    try std.testing.expect(!queueViewSourceTab(gpa, 73)); // 소스의 소스는 열지 않는다
    try std.testing.expect(takeNewTab(73) == null);
    // 소스 안의 링크 등으로 다른 문서로 가면 보이는 주소는 그 문서다(마지막으로 보낸 이동과 맞지 않는다).
    testApply(gpa, .{ .url_changed = .{ .browser = 73, .url = "https://a.test/other" } });
    try std.testing.expectEqualStrings("https://a.test/other", shownUrl(73).?);
    // 빈 탭·about: 문서는 소스 보기 대상이 아니다.
    testApply(gpa, .{ .url_changed = .{ .browser = 72, .url = "about:blank" } });
    try std.testing.expect(!queueViewSourceTab(gpa, 72));
}

test "실패한 이동의 주소창(2026-11-18 「사람이 친 주소」): 오류 페이지면 보이는 주소는 실패한 주소 — 주소창·저장·get_url, 확정 문서 주소는 그대로, 새 문서·주소 확정·새 브라우저가 지운다, http(s)·상한 밖은 받지 않는다" {
    const gpa = std.testing.allocator;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        testForget(gpa);
    }
    try std.testing.expect(shownUrl(71) == null and docUrl(71) == null); // 모르는 탭
    try testHold(gpa, 71);
    testRunning(71);
    testApply(gpa, .{ .url_changed = .{ .browser = 71, .url = "https://a.test/old" } });
    _ = takeNavUpdate(71);
    // 사람이 친 주소가 막혔다 — 주소창(nav 상태)·get_url·저장(엔진이 알린 주소)은 실패한 주소, 확정 문서 주소는 옛 주소.
    testApply(gpa, .{ .error_page = .{ .browser = 71, .error_code = -20, .blocked_rule = 3, .url = "https://b.test/typed" } });
    try std.testing.expectEqualStrings("https://b.test/typed", takeNavUpdate(71).?.url);
    try std.testing.expectEqualStrings("https://b.test/typed", shownUrl(71).?);
    try std.testing.expectEqualStrings("https://b.test/typed", requestFacts(71).?.address.?);
    try std.testing.expectEqualStrings("https://a.test/old", docUrl(71).?);
    try std.testing.expectEqualStrings("https://a.test/old", pageState(71).?.url); // 쿠키 op 의 doc_url
    // 같은 주소로 다시 실패(새로 고침) — 바뀐 것이 없다.
    testApply(gpa, .{ .error_page = .{ .browser = 71, .error_code = -20, .blocked_rule = 3, .url = "https://b.test/typed" } });
    try std.testing.expect(takeNavUpdate(71) == null);
    // 다른 실패(접속 거부) — 그 주소로.
    testApply(gpa, .{ .error_page = .{ .browser = 71, .error_code = -102, .url = "http://c.test:81/x" } });
    try std.testing.expectEqualStrings("http://c.test:81/x", takeNavUpdate(71).?.url);
    // 새 문서가 서면 지운다(주소는 그 뒤 url_changed 로).
    testApply(gpa, .{ .page_started = 71 });
    try std.testing.expectEqualStrings("https://a.test/old", takeNavUpdate(71).?.url);
    testApply(gpa, .{ .url_changed = .{ .browser = 71, .url = "https://a.test/new" } });
    try std.testing.expectEqualStrings("https://a.test/new", takeNavUpdate(71).?.url);
    // 주소 확정도 지운다.
    testApply(gpa, .{ .error_page = .{ .browser = 71, .error_code = -105, .url = "http://nx.invalid/" } });
    try std.testing.expectEqualStrings("http://nx.invalid/", takeNavUpdate(71).?.url);
    testApply(gpa, .{ .url_changed = .{ .browser = 71, .url = "https://a.test/again" } });
    try std.testing.expectEqualStrings("https://a.test/again", takeNavUpdate(71).?.url);
    // http(s) 가 아닌 실패 주소·상한을 넘는 주소·빈 주소는 받지 않는다 — 옛 주소를 보이고, 앞에 보이던 실패 주소도 지운다.
    testApply(gpa, .{ .error_page = .{ .browser = 71, .error_code = -301, .url = "https://b.test/ok" } });
    _ = takeNavUpdate(71);
    testApply(gpa, .{ .error_page = .{ .browser = 71, .error_code = -301, .url = "file:///etc/hosts" } });
    try std.testing.expectEqualStrings("https://a.test/again", takeNavUpdate(71).?.url);
    for ([_][]const u8{ "chrome://settings", "maru-af-unknown-scheme:y", "" }) |bad| {
        testApply(gpa, .{ .error_page = .{ .browser = 71, .error_code = -301, .url = bad } });
        try std.testing.expectEqualStrings("https://a.test/again", shownUrl(71).?);
    }
    var long_buf: [failed_url_cap + 1]u8 = @splat('x');
    @memcpy(long_buf[0.."https://b.test/".len], "https://b.test/");
    const long: []const u8 = &long_buf;
    testApply(gpa, .{ .error_page = .{ .browser = 71, .error_code = -105, .url = long } });
    try std.testing.expectEqualStrings("https://a.test/again", shownUrl(71).?);
    testApply(gpa, .{ .error_page = .{ .browser = 71, .error_code = -105, .url = long[0..failed_url_cap] } });
    try std.testing.expectEqual(failed_url_cap, shownUrl(71).?.len);
    // 새 브라우저(엔진이 다시 떴다)가 지운다.
    testApply(gpa, .{ .browser_created = 71 });
    try std.testing.expectEqualStrings("https://a.test/again", shownUrl(71).?);
}

test "오류 페이지 표시(2026-11-20 「붙이기」): 에이전트가 지켜보는 이동의 error_page 번호를 적고 새 문서가 지운다 — 지켜보지 않을 때·끝난 뒤의 실패는 적지 않는다" {
    const gpa = std.testing.allocator;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        testForget(gpa);
    }
    try testHold(gpa, 73);
    testRunning(73);
    testApply(gpa, .{ .url_changed = .{ .browser = 73, .url = "https://a.test/" } });
    // 지켜보지 않을 때의 실패(사람의 이동)는 적지 않는다.
    testApply(gpa, .{ .error_page = .{ .browser = 73, .error_code = -105, .url = "https://x.test/" } });
    try std.testing.expectEqual(@as(i32, 0), agentNavState(73).?.net_error);
    // 지켜보는 이동이 실패했다 — 그 번호(같은 번호로 다시 실패해도), 끝(load_finished 0) 뒤에도 남는다.
    try std.testing.expect(agentNavigate(gpa, 73, "https://x.test/"));
    testApply(gpa, .{ .error_page = .{ .browser = 73, .error_code = -105, .url = "https://x.test/" } });
    try std.testing.expectEqual(@as(i32, -105), agentNavState(73).?.net_error);
    testApply(gpa, .{ .load_finished = .{ .browser = 73, .http_status = 0 } });
    try std.testing.expect(agentNavState(73).?.done and !agentNavState(73).?.loaded);
    try std.testing.expectEqual(@as(i32, -105), agentNavState(73).?.net_error);
    // 끝난 뒤의 실패는 이 이동의 것이 아니다.
    testApply(gpa, .{ .error_page = .{ .browser = 73, .error_code = -102, .url = "https://y.test/" } });
    try std.testing.expectEqual(@as(i32, -105), agentNavState(73).?.net_error);
    // 새 이동 — 앞 이동의 늦은 실패가 오고 새 문서가 서면 지운다(계획 공격 1).
    try std.testing.expect(agentNavigate(gpa, 73, "https://a.test/next"));
    try std.testing.expectEqual(@as(i32, 0), agentNavState(73).?.net_error);
    testApply(gpa, .{ .error_page = .{ .browser = 73, .error_code = -102, .url = "https://y.test/" } });
    try std.testing.expectEqual(@as(i32, -102), agentNavState(73).?.net_error);
    testApply(gpa, .{ .page_started = 73 });
    try std.testing.expectEqual(@as(i32, 0), agentNavState(73).?.net_error);
    // 0 이상 번호는 -2 로(setErrorPage 와 같은 규칙).
    try std.testing.expect(agentNavigate(gpa, 73, "https://z.test/"));
    testApply(gpa, .{ .error_page = .{ .browser = 73, .error_code = 0, .url = "https://z.test/" } });
    try std.testing.expectEqual(@as(i32, -2), agentNavState(73).?.net_error);
    // 막힘(서비스 워커 길 -2 + 규칙) — 막힘이 이동을 끝내기 전에 번호를 적는다(적대 검증 B R20 MED-1: 막힘 갈래가 번호를 잃어도 시험이 몰랐다).
    try std.testing.expect(agentNavigate(gpa, 73, "https://b.test/sw"));
    testApply(gpa, .{ .error_page = .{ .browser = 73, .error_code = -2, .blocked_rule = 2, .url = "https://b.test/sw" } });
    const blocked = agentNavState(73).?;
    try std.testing.expect(blocked.done and !blocked.loaded);
    try std.testing.expectEqual(@as(u32, 2), blocked.blocked_rule);
    try std.testing.expectEqual(@as(i32, -2), blocked.net_error);
}

test "오류 페이지 표시(2026-11-20 「더하기」): error_page 의 번호·막기 규칙을 주소와 한 번에 낸다 — 실패 주소를 받지 않아도 세우고, 번호만 바뀌어도 다시 내며, 새 문서·주소 확정·새 브라우저가 지운다" {
    const gpa = std.testing.allocator;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        testForget(gpa);
    }
    try std.testing.expect(errorPage(72) == null and !showsErrorPage(72)); // 모르는 탭
    try testHold(gpa, 72);
    testRunning(72);
    testApply(gpa, .{ .url_changed = .{ .browser = 72, .url = "https://a.test/old" } });
    const first = takeNavUpdate(72).?;
    try std.testing.expect(first.net_error == 0 and first.blocked_rule == 0 and errorPage(72) == null and !showsErrorPage(72));
    // 막힘 — 주소와 번호·규칙이 한 번에.
    testApply(gpa, .{ .error_page = .{ .browser = 72, .error_code = -20, .blocked_rule = 4, .url = "https://b.test/x" } });
    const blocked = takeNavUpdate(72).?;
    try std.testing.expectEqualStrings("https://b.test/x", blocked.url);
    try std.testing.expectEqual(@as(i32, -20), blocked.net_error);
    try std.testing.expectEqual(@as(u32, 4), blocked.blocked_rule);
    try std.testing.expectEqual(ErrorPage{ .net_error = -20, .blocked_rule = 4 }, errorPage(72).?);
    try std.testing.expect(showsErrorPage(72));
    // 같은 번호로 막기 규칙만 바뀌었다(새로 고침에 다른 규칙이 걸렸다) — 다시 낸다(적대 검증 B R20-1).
    testApply(gpa, .{ .error_page = .{ .browser = 72, .error_code = -20, .blocked_rule = 9, .url = "https://b.test/x" } });
    try std.testing.expectEqual(@as(u32, 9), takeNavUpdate(72).?.blocked_rule);
    // 같은 실패 주소로 번호만 바뀌었다(DNS → 접속 거부) — 다시 낸다(계획 공격 5), 막기 규칙은 내려간다.
    testApply(gpa, .{ .error_page = .{ .browser = 72, .error_code = -102, .url = "https://b.test/x" } });
    const refused = takeNavUpdate(72).?;
    try std.testing.expect(refused.net_error == -102 and refused.blocked_rule == 0);
    // 같은 것이 또 오면 낼 것이 없다.
    testApply(gpa, .{ .error_page = .{ .browser = 72, .error_code = -102, .url = "https://b.test/x" } });
    try std.testing.expect(takeNavUpdate(72) == null);
    // 실패 주소를 받지 않은 오류 페이지(빈 글·http(s) 밖) — 주소창은 앞 문서 주소지만 오류 페이지 표시는 선다(계획 공격 1).
    testApply(gpa, .{ .page_started = 72 });
    testApply(gpa, .{ .url_changed = .{ .browser = 72, .url = "https://a.test/doc" } });
    try std.testing.expect(takeNavUpdate(72).?.net_error == 0 and !showsErrorPage(72));
    for ([_][]const u8{ "", "maru-x:y" }) |bad| {
        testApply(gpa, .{ .error_page = .{ .browser = 72, .error_code = -302, .url = bad } });
        const nav = takeNavUpdate(72).?;
        try std.testing.expectEqualStrings("https://a.test/doc", nav.url);
        try std.testing.expectEqual(@as(i32, -302), nav.net_error);
        try std.testing.expect(showsErrorPage(72)); // 쿠키·저장소 op 은 곧 실패한다(앞 문서의 저장소를 만지지 않게)
        testApply(gpa, .{ .url_changed = .{ .browser = 72, .url = "https://a.test/doc" } });
        try std.testing.expect(takeNavUpdate(72).?.net_error == 0 and errorPage(72) == null);
    }
    // 0 이상 번호는 sidecar 가 보내지 않지만 와도 오류 페이지(-2)로 센다.
    testApply(gpa, .{ .error_page = .{ .browser = 72, .error_code = 0, .url = "https://b.test/z" } });
    try std.testing.expectEqual(@as(i32, -2), takeNavUpdate(72).?.net_error);
    // 새 문서가 지운다(주소는 아직 옛 확정 주소).
    testApply(gpa, .{ .page_started = 72 });
    const started = takeNavUpdate(72).?;
    try std.testing.expect(started.net_error == 0 and started.blocked_rule == 0 and errorPage(72) == null);
    // 새 브라우저(엔진이 다시 떴다)가 지운다.
    testApply(gpa, .{ .error_page = .{ .browser = 72, .error_code = -105, .blocked_rule = 0, .url = "http://nx.invalid/" } });
    _ = takeNavUpdate(72);
    testApply(gpa, .{ .browser_created = 72 });
    try std.testing.expect(takeNavUpdate(72).?.net_error == 0 and !showsErrorPage(72));
    // 렌더러가 죽어도 오류 페이지 표시는 그대로다(다음 새 문서·새 브라우저까지 — 문서에 적는다).
    testApply(gpa, .{ .error_page = .{ .browser = 72, .error_code = -105, .url = "http://nx.invalid/" } });
    _ = takeNavUpdate(72);
    testApply(gpa, .{ .renderer_gone = .{ .browser = 72, .reason = .crashed } });
    try std.testing.expect(showsErrorPage(72));
    // 페이지가 닫은 탭을 빈 탭으로 되살리면 지운다(적대 검증 A LOW-2 — 창은 nav 상태를 빈 글로 덮는다).
    revivePageClosed(gpa, 72, false);
    try std.testing.expect(!showsErrorPage(72) and errorPage(72) == null);
    try std.testing.expectEqual(@as(i32, 0), takeNavUpdate(72).?.net_error);
}

test "W9c①: sidecar 의 콘솔 줄은 그 탭에 쌓인다 — 새 문서·오류 페이지가 문서를 가르고, 버린 수는 표지로, 모르는 탭은 버린다" {
    const gpa = std.testing.allocator;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        testForget(gpa);
    }
    try testHold(gpa, 51);
    // 한 번도 배치되지 않은 탭·엔진이 돈 적 없는 탭은 빈 목록이다(오류가 아니다).
    {
        const none = try consoleRead(gpa, gpa, 99, 7, false);
        defer gpa.free(none);
        try std.testing.expectEqualStrings("[]", none);
    }
    testApply(gpa, .{ .console_message = .{ .browser = 51, .level = .warn, .text = "site-a token=abc" } });
    testApply(gpa, .{ .page_started = 51 }); // 사용자가 다른 사이트로
    testApply(gpa, .{ .console_message = .{ .browser = 51, .docs_back = 1, .text = "site-a unload" } });
    testApply(gpa, .{ .console_message = .{ .browser = 51, .level = .@"error", .dropped_other = 3, .text = "site-b boom" } });
    testApply(gpa, .{ .console_message = .{ .browser = 99, .text = "nobody" } }); // 모르는 탭
    {
        // 처음 읽는 쪽 — 지금 문서의 제 줄만(버린 수 표지가 그 앞에).
        const first = try consoleRead(gpa, gpa, 51, 7, false);
        defer gpa.free(first);
        try std.testing.expectEqualStrings("[{\"level\":\"maru\",\"text\":\"3 console messages were dropped (0 error/warn, 3 other): the page logged faster than maru keeps\"},{\"level\":\"error\",\"text\":\"site-b boom\"}]", first);
    }
    // 실패한 이동은 `page_started` 없이 오류 페이지로 바뀐다 — 그것도 문서 경계다(묶이지 않은 다른 쪽에게).
    testApply(gpa, .{ .console_message = .{ .browser = 51, .level = .debug, .text = "site-b more" } });
    testApply(gpa, .{ .error_page = .{ .browser = 51, .error_code = -105 } });
    testApply(gpa, .{ .console_message = .{ .browser = 51, .dropped_errors = 1, .has_entry = false } });
    {
        const other = try consoleRead(gpa, gpa, 51, 8, false);
        defer gpa.free(other);
        try std.testing.expectEqualStrings("[{\"level\":\"maru\",\"text\":\"1 console messages were dropped (1 error/warn, 0 other): the page logged faster than maru keeps\"}]", other);
    }
    {
        // 묶인 쪽(8)은 이동을 넘어 쌓인다, clear 는 읽은 뒤 비운다.
        testApply(gpa, .{ .page_started = 51 });
        testApply(gpa, .{ .console_message = .{ .browser = 51, .text = "site-c" } });
        const kept = try consoleRead(gpa, gpa, 51, 8, true);
        defer gpa.free(kept);
        try std.testing.expectEqualStrings("[{\"level\":\"maru\",\"text\":\"1 console messages were dropped (1 error/warn, 0 other): the page logged faster than maru keeps\"},{\"level\":\"log\",\"text\":\"site-c\"}]", kept);
        const empty = try consoleRead(gpa, gpa, 51, 8, false);
        defer gpa.free(empty);
        try std.testing.expectEqualStrings("[]", empty);
    }
    // 수준은 그대로 옮긴다 — info 는 info 다(CLI 가 `[info]` 로 보인다).
    testApply(gpa, .{ .console_message = .{ .browser = 51, .level = .info, .text = "site-c info" } });
    {
        const info = try consoleRead(gpa, gpa, 51, 8, false);
        defer gpa.free(info);
        try std.testing.expectEqualStrings("[{\"level\":\"info\",\"text\":\"site-c info\"}]", info);
    }
}

test "W9c① 3 회차 F1: 에이전트가 연 탭의 콘솔은 태어날 때 묶인다 — 기록이 있으면(`browser.open`·이어 받은 팝업) 곧, 없으면(에이전트 탭의 페이지가 연 `open_tab` 새 탭) 첫 배치가 기록을 만들 때" {
    const gpa = std.testing.allocator;
    gpa_ref = gpa;
    try std.testing.expectEqual(@as(usize, 0), surfaces.count());
    // 멈춘 엔진 — 배치가 기록만 만들고 sidecar 를 띄우지 않는다.
    latched = .version_mismatch;
    defer {
        for (surfaces.values()) |*s| freeSurface(gpa, s);
        surfaces.deinit(gpa);
        surfaces = .empty;
        latched = null;
        state = .off;
    }
    // 에이전트 탭의 페이지가 연 `open_tab` 새 탭(noopener 등 — 이어 받은 팝업이 아니다) — 탭은 있는데 기록은 첫 배치에 생긴다.
    consoleBirthReader(61, 7);
    ensure(gpa, .{ .surface_id = 61, .width_px = 10, .height_px = 10, .visible = true }, 1000, 0);
    // `browser.open`(탭을 만들며 곧 `ensure`)·이어 받은 팝업 — 기록이 먼저 있다.
    try surfaces.put(gpa, 62, .{ .record = .{ .surface_id = 62, .size = .{ .width = 10, .height = 10, .scale = 1 }, .hidden = false }, .created = true });
    consoleBirthReader(62, 7);
    for ([_]u64{ 61, 62 }) |id| {
        apply(gpa, .{ .console_message = .{ .browser = id, .level = .@"error", .text = "boom" } }, 0);
        apply(gpa, .{ .page_started = id }, 0); // 첫 읽기 전에 페이지가 스스로 옮겨 갔다
        apply(gpa, .{ .console_message = .{ .browser = id, .text = "login" } }, 0);
        const got = try consoleRead(gpa, gpa, id, 7, false);
        defer gpa.free(got);
        try std.testing.expectEqualStrings("[{\"level\":\"error\",\"text\":\"boom\"},{\"level\":\"log\",\"text\":\"login\"}]", got);
    }
    // 묶음은 한 번 쓰고 지운다 — 같은 번호의 새 기록이 다시 묶이지 않는다.
    try std.testing.expectEqual(@as(u64, 0), takeConsoleBirth(61));
    // 4 회차: 기다리는 자리는 빈 자리부터 — 돌아가며 덮기만 하면 다른 자리가 비어 있어도 아직 배치 전인 탭(100)의 묶음을 잃었다.
    defer {
        console_birth_pending = @splat(.{});
        console_birth_seq = 0;
    }
    for (0..console_birth_pending.len) |i| consoleBirthReader(100 + i, 7);
    for (1..console_birth_pending.len) |i| try std.testing.expectEqual(@as(u64, 7), takeConsoleBirth(100 + i));
    consoleBirthReader(200, 9);
    try std.testing.expectEqual(@as(u64, 7), takeConsoleBirth(100));
    try std.testing.expectEqual(@as(u64, 9), takeConsoleBirth(200));
    // 5 회차 n3: 다 찼으면 가장 먼저 넣은 것을 덮는다 — 빈 자리를 채울 때 돌림 차례가 그대로라 방금 넣은 것(300)을 덮었다.
    for (0..console_birth_pending.len) |i| consoleBirthReader(100 + i, 7);
    try std.testing.expectEqual(@as(u64, 7), takeConsoleBirth(100));
    consoleBirthReader(300, 8); // 빈 자리(100 의 것)에
    consoleBirthReader(301, 9); // 다 찼다 — 가장 먼저 넣은 101 을 덮는다
    try std.testing.expectEqual(@as(u64, 8), takeConsoleBirth(300));
    try std.testing.expectEqual(@as(u64, 9), takeConsoleBirth(301));
    try std.testing.expectEqual(@as(u64, 0), takeConsoleBirth(101));
    for (2..console_birth_pending.len) |i| try std.testing.expectEqual(@as(u64, 7), takeConsoleBirth(100 + i));
}

test "W9c① 적대 리뷰 4 회차 재현 D: 에이전트가 연 탭을 첫 읽기 전에 사용자가 몰면(누름·키·주소창·뒤로·끌어 놓기·사용자가 고른 닫기 끝의 되살리기) 태어날 때의 콘솔 묶음이 풀린다 — 에이전트의 입력·앱이 만든 입력·사용자의 hover·스크롤·에이전트나 페이지의 닫기 끝의 되살리기는 풀지 않는다" {
    const gpa = std.testing.allocator;
    state = .running;
    test_record_sends = true;
    defer testTeardown(gpa);
    try testSurfaces(gpa, &.{ 71, 72, 73, 74, 75, 76, 77, 78 });
    const at: ws.message.Point = .{ .x = 3, .y = 4 };
    for ([_]u64{ 71, 72, 73, 74, 75, 76, 77, 78 }) |id| consoleBirthReader(id, 5);
    // 71: 에이전트만 움직였다 — 에이전트의 op, 앱이 만든 입력, 사용자가 지켜보며 옮긴 포인터·휠.
    noteAgentInput(71);
    try std.testing.expect(sendAppInput(gpa, .{ .mouse = .{ .browser = 71, .kind = .down, .point = at, .click_count = 1 } }));
    try std.testing.expect(sendAppInput(gpa, .{ .key = .{ .browser = 71, .kind = .char, .character = 'a', .unmodified_character = 'a' } }));
    try std.testing.expect(sendInput(gpa, .{ .mouse = .{ .browser = 71, .kind = .move, .point = .{ .x = 9, .y = 9 } } }));
    try std.testing.expect(sendInput(gpa, .{ .wheel = .{ .browser = 71, .point = at, .delta_x = 0, .delta_y = -120 } }));
    try std.testing.expect(sendInput(gpa, .{ .mouse = .{ .browser = 71, .kind = .leave, .point = at } }));
    apply(gpa, .{ .console_message = .{ .browser = 71, .level = .@"error", .text = "agent boom" } }, 0);
    apply(gpa, .{ .page_started = 71 }, 0);
    apply(gpa, .{ .console_message = .{ .browser = 71, .text = "login" } }, 0);
    {
        const got = try consoleRead(gpa, gpa, 71, 5, false);
        defer gpa.free(got);
        try std.testing.expectEqualStrings("[{\"level\":\"error\",\"text\":\"agent boom\"},{\"level\":\"log\",\"text\":\"login\"}]", got);
    }
    // 72: 사용자가 그 페이지를 눌러 제 은행에 갔다가 다른 곳으로 — 첫 읽기는 지금 문서의 제 줄만.
    apply(gpa, .{ .console_message = .{ .browser = 72, .text = "agent page" } }, 0);
    try std.testing.expect(sendInput(gpa, .{ .mouse = .{ .browser = 72, .kind = .down, .point = at, .click_count = 1 } }));
    apply(gpa, .{ .page_started = 72 }, 0);
    apply(gpa, .{ .console_message = .{ .browser = 72, .text = "bank: account 123-456 loaded" } }, 0);
    apply(gpa, .{ .page_started = 72 }, 0);
    apply(gpa, .{ .console_message = .{ .browser = 72, .text = "news" } }, 0);
    {
        const got = try consoleRead(gpa, gpa, 72, 5, false);
        defer gpa.free(got);
        try std.testing.expectEqualStrings("[{\"level\":\"log\",\"text\":\"news\"}]", got);
    }
    // 그 밖에 사용자가 모는 길 — 키, 주소창, 뒤로·새로고침, 끌어 놓기, 사용자가 고른 닫기 끝에 보통 탭으로 되살아남.
    try std.testing.expect(sendInput(gpa, .{ .key = .{ .browser = 73, .kind = .char, .character = 'a', .unmodified_character = 'a' } }));
    noteUserNavigation(74);
    navAction(gpa, 75, .back);
    try std.testing.expect(dragEnter(gpa, 76, .{ .paths = &.{"/a"} }, at, .{}, 1));
    revivePageClosed(gpa, 77, true);
    for ([_]u64{ 73, 74, 75, 76, 77 }) |id| {
        const c = &surfaces.getPtr(id).?.console;
        try std.testing.expectEqual(@as(u64, 0), c.latched);
        try std.testing.expect(!c.birth);
    }
    // 5 회차 n2: 에이전트가 물은 닫기·페이지 스스로의 `window.close` 끝에 되살아난 빈 탭은 사용자가 몬 것이 아니다 — 묶음은 그대로.
    revivePageClosed(gpa, 78, false);
    try std.testing.expectEqual(@as(u64, 5), surfaces.getPtr(78).?.console.latched);
    try std.testing.expect(surfaces.getPtr(78).?.console.birth);
    // 첫 읽기 뒤에는 사용자가 몰아도 묶음은 그대로다(그 전부터의 규칙 — 묶인 쪽은 그 뒤의 이동을 이어 본다).
    try std.testing.expect(sendInput(gpa, .{ .mouse = .{ .browser = 71, .kind = .down, .point = at, .click_count = 1 } }));
    try std.testing.expectEqual(@as(u64, 5), surfaces.getPtr(71).?.console.latched);
}

test "W9c① 적대 리뷰 4 회차 A: sidecar 가 실어 온 앞 문서의 버린 수는 그 문서의 표지로 — 태어날 때 묶인 쪽은 보고 처음 읽는 쪽은 보지 않는다" {
    const gpa = std.testing.allocator;
    state = .running;
    test_record_sends = true;
    defer testTeardown(gpa);
    try testSurfaces(gpa, &.{ 81, 82 });
    consoleBirthReader(81, 5);
    for ([_]u64{ 81, 82 }) |id| {
        apply(gpa, .{ .page_started = id }, 0);
        apply(gpa, .{ .console_message = .{ .browser = id, .docs_back = 1, .dropped_old = 12, .dropped_old_back = 1, .text = "widget boot" } }, 0);
        apply(gpa, .{ .console_message = .{ .browser = id, .dropped_old = 3, .dropped_old_back = 1, .has_entry = false } }, 0);
        apply(gpa, .{ .console_message = .{ .browser = id, .text = "page" } }, 0);
    }
    {
        const got = try consoleRead(gpa, gpa, 81, 5, false);
        defer gpa.free(got);
        try std.testing.expectEqualStrings("[{\"level\":\"maru\",\"text\":\"15 console messages from pages or origins this tab had just left were dropped: they came faster than maru keeps\"},{\"level\":\"log\",\"text\":\"widget boot\"},{\"level\":\"log\",\"text\":\"page\"}]", got);
    }
    {
        const got = try consoleRead(gpa, gpa, 82, 5, false);
        defer gpa.free(got);
        try std.testing.expectEqualStrings("[{\"level\":\"log\",\"text\":\"page\"}]", got);
    }
}

test "W9c②: 대화상자의 원인은 도착할 때 팝업 가족의 마지막 에이전트·사용자 시각으로 한 번 정한다 — 다른 가족은 세지 않고, 사용자가 묻는 닫기의 떠나기 확인은 사용자 것" {
    const gpa = std.testing.allocator;
    state = .running;
    test_record_sends = true;
    defer testTeardown(gpa);
    try testSurfaces(gpa, &.{ 7, 8, 9 });
    surfaces.getPtr(8).?.popup_family = 7; // 7 이 연 팝업
    const s7 = surfaces.getPtr(7).?;
    // 에이전트 누름 뒤 2 초에 setTimeout alert — 에이전트 것.
    s7.agent_input_ms = 1_000;
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .alert, .origin = "https://a.test", .message = "" } }, 3_000);
    try std.testing.expectEqual(dialog_cause.Cause.agent, testLastDialog(7).cause);
    try std.testing.expectEqual(@as(i64, 3_000), testLastDialog(7).arrived_ms);
    replyDialog(gpa, 7, testLastDialog(7).token, true, "", false, .program);
    // 사용자가 팝업(같은 가족)에서 눌렀다 — 다른 가족(9)의 에이전트 입력은 세지 않는다.
    surfaces.getPtr(8).?.last_user_input_ms = 9_000;
    surfaces.getPtr(9).?.agent_input_ms = 9_400;
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 2, .kind = .confirm, .origin = "https://a.test", .message = "" } }, 9_500);
    try std.testing.expectEqual(dialog_cause.Cause.user, testLastDialog(7).cause);
    replyDialog(gpa, 7, testLastDialog(7).token, true, "", false, .program);
    // 둘 다 창 안 — 모호.
    s7.agent_input_ms = 9_500;
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 3, .kind = .alert, .origin = "", .message = "" } }, 9_700);
    try std.testing.expectEqual(dialog_cause.Cause.ambiguous, testLastDialog(7).cause);
    replyDialog(gpa, 7, testLastDialog(7).token, true, "", false, .program);
    // 둘 다 오래됐다 — 모름.
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 4, .kind = .alert, .origin = "", .message = "" } }, 100_000);
    try std.testing.expectEqual(dialog_cause.Cause.unknown, testLastDialog(7).cause);
    replyDialog(gpa, 7, testLastDialog(7).token, true, "", false, .program);
    // 사용자가 고른 닫기를 묻는 중의 떠나기 확인 — 에이전트가 방금 움직였어도 사용자 것.
    try std.testing.expect(askClose(gpa, 7, 0));
    s7.agent_input_ms = 200_000;
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 5, .kind = .before_unload, .origin = "", .message = "" } }, 200_001);
    try std.testing.expectEqual(dialog_cause.Cause.user, testLastDialog(7).cause);
    replyDialog(gpa, 7, testLastDialog(7).token, false, "", false, .program);
    _ = takeCloseAsk(7, 0); // 머물렀다 — 닫기 끝
    // 에이전트가 묻는 닫기(`browser.close`) — 그 떠나기 확인은 에이전트 것이다(묻는 순간 에이전트 시각을 적는다).
    try std.testing.expect(askCloseByAgent(gpa, 7, 0));
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 6, .kind = .before_unload, .origin = "", .message = "" } }, monotonicNow());
    try std.testing.expectEqual(dialog_cause.Cause.agent, testLastDialog(7).cause);
    replyDialog(gpa, 7, testLastDialog(7).token, false, "", false, .program);
    // 파일 선택도 같은 규칙.
    noteAgentInput(7);
    apply(gpa, .{ .file_dialog = .{ .browser = 7, .request = 7, .mode = .open } }, monotonicNow());
    try std.testing.expectEqual(dialog_cause.Cause.agent, testLastDialog(7).cause);
}

test "W9c②: 사용자의 주소창·탐색 단추·sheet 답은 페이지 입력 시각을 건드리지 않고 따로 적는다(제안 목록·다운로드 판정 그대로), 에이전트의 이동은 에이전트 시각" {
    const gpa = std.testing.allocator;
    state = .running;
    test_record_sends = true;
    defer testTeardown(gpa);
    try testSurfaces(gpa, &.{7});
    const s7 = surfaces.getPtr(7).?;
    const before = monotonicNow();
    noteUserNavigation(7);
    try std.testing.expect(s7.user_action_ms >= before);
    try std.testing.expectEqual(never_ms, s7.last_user_input_ms); // 페이지 입력은 그대로
    s7.user_action_ms = never_ms;
    navAction(gpa, 7, .reload);
    try std.testing.expect(s7.user_action_ms >= before);
    try std.testing.expectEqual(never_ms, s7.last_user_input_ms);
    s7.user_action_ms = never_ms;
    noteUserAction(7);
    try std.testing.expect(s7.user_action_ms >= before);
    try std.testing.expectEqual(never_ms, s7.agent_input_ms);
    try std.testing.expect(agentNavigate(gpa, 7, "https://a.test/"));
    try std.testing.expect(s7.agent_input_ms >= before);
    // 사용자의 탐색 단추가 부른 떠나기 확인은 사용자 것이다(페이지 입력이 없어도).
    s7.agent_input_ms = never_ms;
    navAction(gpa, 7, .back);
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .before_unload, .origin = "", .message = "" } }, monotonicNow());
    try std.testing.expectEqual(dialog_cause.Cause.user, testLastDialog(7).cause);
}

test "W9c②: dialogList — 가족의 대화상자를 (탭 번호, 도착) 순으로, 권한 요청·다른 가족은 빼고, 파일 선택은 file·경로 없이, 떠나기 확인·파일의 출처는 탭 주소에서" {
    const gpa = std.testing.allocator;
    state = .running;
    test_record_sends = true;
    defer testTeardown(gpa);
    try testSurfaces(gpa, &.{ 9, 8, 7 }); // 넣은 차례와 상관없이 번호 순
    surfaces.getPtr(8).?.popup_family = 7;
    surfaces.getPtr(7).?.url = try gpa.dupe(u8, "https://a.test:8443/p?q=1#h");
    apply(gpa, .{ .js_dialog = .{ .browser = 8, .request = 1, .kind = .prompt, .origin = "https://b.test", .message = "이름?", .default_text = "기본" } }, 10);
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 2, .kind = .before_unload, .origin = "", .message = "" } }, 20);
    apply(gpa, .{ .file_dialog = .{ .browser = 7, .request = 3, .mode = .open_multiple, .title = "Select files", .default_path = "/Users/someone/secret" } }, 30);
    apply(gpa, .{ .permission_request = .{ .browser = 7, .request = 4, .origin = "https://a.test", .kinds = ws.message.PermissionKind.geolocation.bit() } }, 40);
    apply(gpa, .{ .js_dialog = .{ .browser = 9, .request = 5, .kind = .alert, .origin = "https://c.test", .message = "" } }, 50);
    surfaces.getPtr(7).?.last_user_input_ms = 25; // 떠나기 확인 뒤, 파일 선택 전에 사용자가 7 을 눌렀다
    var buf: [8]DialogEntry = undefined;
    const list = dialogList(8, &buf);
    try std.testing.expectEqual(@as(usize, 3), list.len);
    try std.testing.expectEqual(@as(u64, 7), list[0].tab);
    try std.testing.expectEqualStrings("before_unload", list[0].kindName());
    try std.testing.expectEqualStrings("https://a.test:8443", list[0].origin);
    try std.testing.expectEqualStrings("file", list[1].kindName());
    try std.testing.expectEqualStrings("", list[1].default_text); // 사용자의 마지막 폴더가 새지 않게
    try std.testing.expectEqual(@as(u64, 8), list[2].tab);
    try std.testing.expectEqualStrings("prompt", list[2].kindName());
    try std.testing.expectEqualStrings("기본", list[2].default_text);
    try std.testing.expectEqualStrings("https://b.test", list[2].origin);
    try std.testing.expect(list[1].token < list[2].token or list[1].tab < list[2].tab);
    // 다른 가족은 따로, 모르는 탭은 비었다, 넘치면 거기까지.
    try std.testing.expectEqual(@as(usize, 1), dialogList(9, &buf).len);
    try std.testing.expectEqual(@as(usize, 0), dialogList(99, &buf).len);
    try std.testing.expectEqual(@as(usize, 2), dialogList(7, buf[0..2]).len);
    // 출처 규칙을 못 지나는 주소(사용자 정보)는 빈 출처.
    try std.testing.expectEqualStrings("", urlOrigin("https://u:p@a.test/"));
    try std.testing.expectEqualStrings("http://127.0.0.1:8000", urlOrigin("http://127.0.0.1:8000"));
    try std.testing.expectEqualStrings("", urlOrigin("about:blank"));
}

test "W9c②·2026-11-17 A4: agentReplyDialog — 누가 띄웠든 답한다(사람·모름·모호, 보여도 — sheet 는 다음 tick 에 닫힌다), 원인은 그대로 갈린다, 번호는 grant 있는 가족 탭만(모르는 번호와 같은 실패), 파일 선택은 닫기만" {
    const gpa = std.testing.allocator;
    state = .running;
    test_record_sends = true;
    defer testTeardown(gpa);
    try testSurfaces(gpa, &.{ 7, 8 });
    surfaces.getPtr(8).?.popup_family = 7;
    var acc: TestAccess = .{ .granted = 1 << 7 };
    const s7 = surfaces.getPtr(7).?;
    try std.testing.expectError(error.NoDialog, agentReplyDialog(gpa, 7, null, true, "", acc.access()));
    // 에이전트가 띄웠다 — 사용자에게 sheet 로 보이는 중이어도 답한다.
    s7.agent_input_ms = 1_000;
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .prompt, .origin = "", .message = "" } }, 2_000);
    markDialogShown(7, testLastDialog(7).token, 11);
    const r = try agentReplyDialog(gpa, 7, null, true, "maru", acc.access());
    try std.testing.expectEqual(DialogKind.prompt, r.kind);
    try std.testing.expect(!r.continues);
    try std.testing.expectEqual(@as(usize, 0), s7.dialogs.items.len);
    try std.testing.expect(s7.agent_input_ms > 1_000); // 답이 부른 다음 대화상자도 에이전트 것이다
    var frames: [8]Message = undefined;
    var n = sentFrames(&frames);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expect(frames[0].dialog_reply.accept and !frames[0].dialog_reply.suppress);
    try std.testing.expectEqualStrings("maru", frames[0].dialog_reply.text);
    outbox_pending.clearRetainingCapacity();
    // 그 답 뒤 곧 온 alert(사슬) — 에이전트 것.
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 2, .kind = .alert, .origin = "", .message = "" } }, monotonicNow());
    try std.testing.expectEqual(dialog_cause.Cause.agent, testLastDialog(7).cause);
    _ = try agentReplyDialog(gpa, 7, null, true, "", acc.access());
    // 아래는 지금보다 한참 뒤의 시각으로 잰다 — 답이 적은 진짜 시각(지금)은 창 밖이 된다.
    const t: i64 = monotonicNow() + 10_000_000;
    // 사용자가 띄웠다 — 원인은 user, 그래도 답한다(2026-11-17 A4).
    s7.agent_input_ms = never_ms;
    s7.last_user_input_ms = t + 50_000;
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 3, .kind = .confirm, .origin = "", .message = "" } }, t + 50_100);
    try std.testing.expectEqual(dialog_cause.Cause.user, testReplyCause(7));
    const ur = try agentReplyDialog(gpa, 7, null, false, "", acc.access());
    try std.testing.expectEqual(DialogKind.confirm, ur.kind);
    try std.testing.expectEqual(@as(usize, 0), s7.dialogs.items.len);
    // 가족 탭의 대화상자 — 번호로. grant 가 없으면 모르는 번호와 같은 실패.
    surfaces.getPtr(8).?.agent_input_ms = t + 100_000;
    apply(gpa, .{ .js_dialog = .{ .browser = 8, .request = 4, .kind = .alert, .origin = "", .message = "" } }, t + 100_001);
    const t8 = testLastDialog(8).token;
    try std.testing.expectError(error.NoDialog, agentReplyDialog(gpa, 7, t8, true, "", acc.access()));
    try std.testing.expectError(error.NoDialog, agentReplyDialog(gpa, 7, t8 + 1000, true, "", acc.access()));
    try std.testing.expectError(error.NoDialog, agentReplyDialog(gpa, 7, null, true, "", acc.access())); // 번호 없이는 그 탭 자신의 것만
    acc.granted |= 1 << 8;
    _ = try agentReplyDialog(gpa, 7, t8, true, "", acc.access());
    try std.testing.expectEqual(@as(usize, 0), surfaces.getPtr(8).?.dialogs.items.len);
    // 누가 띄웠는지 모른다 — 사람의 탭이어도, 사용자에게 보이는 중이어도 답한다(옛 C13 은 에이전트 탭에서 안 보일 때만).
    s7.last_user_input_ms = never_ms;
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 5, .kind = .alert, .origin = "", .message = "" } }, t + 900_000);
    try std.testing.expectEqual(dialog_cause.Cause.unknown, testLastDialog(7).cause);
    markDialogShown(7, testLastDialog(7).token, 11);
    _ = try agentReplyDialog(gpa, 7, null, true, "", acc.access());
    try std.testing.expectEqual(@as(usize, 0), s7.dialogs.items.len);
    // 모호 — 도착 뒤 사용자가 손댔어도 답한다.
    s7.agent_input_ms = t + 1_000_001; // 에이전트가 더 늦다(사용자가 더 늦으면 사용자 것 — 2 회차)
    s7.last_user_input_ms = t + 1_000_000;
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 6, .kind = .alert, .origin = "", .message = "" } }, t + 1_000_002);
    try std.testing.expectEqual(dialog_cause.Cause.ambiguous, testLastDialog(7).cause);
    s7.user_action_ms = t + 1_000_003;
    _ = try agentReplyDialog(gpa, 7, null, true, "", acc.access());
    s7.user_action_ms = never_ms;
    s7.last_user_input_ms = never_ms;
    // 파일 선택 — 닫기만.
    outbox_pending.clearRetainingCapacity();
    noteAgentInput(7);
    apply(gpa, .{ .file_dialog = .{ .browser = 7, .request = 7, .mode = .open } }, monotonicNow());
    try std.testing.expectError(error.FileChooser, agentReplyDialog(gpa, 7, null, true, "", acc.access()));
    const f = try agentReplyDialog(gpa, 7, null, false, "", acc.access());
    try std.testing.expect(f.kind.isFile());
    n = sentFrames(&frames);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expect(!frames[0].file_dialog_reply.accept);
}

test "W9c②·2026-11-17 A4: 떠나기 확인의 「떠나기」 — 사용자가 이 문서에 손댔어도 떠난다(이동이 이어진다고 답한다), 에이전트가 묻는 닫기는 닫힌다, 사용자가 고른 닫기의 떠나기 확인에도 답한다" {
    const gpa = std.testing.allocator;
    state = .running;
    test_record_sends = true;
    defer testTeardown(gpa);
    try testSurfaces(gpa, &.{7});
    var acc: TestAccess = .{ .granted = 1 << 7 };
    const s7 = surfaces.getPtr(7).?;
    // 사용자가 이 문서에 글을 쳤다(새 문서 뒤의 페이지 입력) — 그래도 떠난다(옛 `mayLeave` 를 걷었다).
    s7.last_nav_ms = 100;
    s7.last_user_input_ms = 200;
    try std.testing.expect(agentNavigate(gpa, 7, "https://b.test/"));
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .before_unload, .origin = "", .message = "" } }, monotonicNow());
    try std.testing.expectEqual(dialog_cause.Cause.agent, testLastDialog(7).cause);
    try std.testing.expect(s7.agent_nav.before_unload);
    const typed_leave = try agentReplyDialog(gpa, 7, null, true, "", acc.access());
    try std.testing.expect(typed_leave.continues and !s7.agent_nav.before_unload);
    endAgentNav(7);
    // 머무르기도 된다(손대지 않은 문서 — 떠나기, 이동은 이어진다).
    s7.last_nav_ms = 300;
    try std.testing.expect(agentNavigate(gpa, 7, "https://b.test/"));
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 2, .kind = .before_unload, .origin = "", .message = "" } }, monotonicNow());
    const leave = try agentReplyDialog(gpa, 7, null, true, "", acc.access());
    try std.testing.expectEqual(DialogKind.before_unload, leave.kind);
    try std.testing.expect(leave.continues);
    try std.testing.expect(!s7.agent_nav.before_unload);
    endAgentNav(7);
    // 에이전트가 묻는 닫기의 떠나기 확인 — 그 에이전트가 떠나기로 답하면 닫힘을 기다린다.
    try std.testing.expect(askCloseByAgent(gpa, 7, 0));
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 3, .kind = .before_unload, .origin = "", .message = "" } }, monotonicNow());
    try std.testing.expectEqual(CloseAskPhase.asked, closeAskPhase(7));
    _ = try agentReplyDialog(gpa, 7, null, true, "", acc.access());
    try std.testing.expectEqual(CloseAskPhase.asking, closeAskPhase(7));
    try std.testing.expectEqual(CloseAskOutcome.waiting, takeCloseAsk(7, monotonicNow()));
    // 사용자가 고른 닫기의 떠나기 확인 — 원인은 사용자, 그래도 답한다(머무르기 — 사용자의 닫기를 무른다).
    s7.close_ask = .none;
    try std.testing.expect(askClose(gpa, 7, 0));
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 4, .kind = .before_unload, .origin = "", .message = "" } }, monotonicNow());
    try std.testing.expectEqual(dialog_cause.Cause.user, testReplyCause(7));
    const stay_user = try agentReplyDialog(gpa, 7, null, false, "", acc.access());
    try std.testing.expect(!stay_user.continues);
}

// ── W9c② 적대 리뷰 1·2 회차 재현 ─────────────────────────────────────────────────────────────────────────────
fn w9c2ReviewSetup(gpa: std.mem.Allocator) !void {
    state = .running;
    test_record_sends = true;
    try testSurfaces(gpa, &.{7});
}

test "W9c② 적대 리뷰 1 회차 재현 A: 사용자가 스크롤한 뒤 페이지의 confirm 은 1 초 전 에이전트 hover 가 있어도 원인이 사용자 쪽으로 갈린다(2026-11-17 A4 부터 답은 막지 않는다)" {
    const gpa = std.testing.allocator;
    try w9c2ReviewSetup(gpa);
    defer testTeardown(gpa);

    noteAgentInput(7); // 이 탭에 에이전트의 움직이는 op(hover 등)
    try std.testing.expect(sendInput(gpa, .{ .wheel = .{ .browser = 7, .point = .{ .x = 10, .y = 10 }, .delta_x = 0, .delta_y = -120 } }));
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .confirm, .origin = "https://a.test", .message = "Delete?" } }, monotonicNow());
    markDialogShown(7, testLastDialog(7).token, 11); // 사용자가 sheet 를 보고 있다
    try std.testing.expect(testReplyCause(7) != .agent); // 2026-11-17 A4: 원인은 그대로 갈린다(사용자 쪽) — 답은 막지 않는다
}

test "W9c② 적대 리뷰 1 회차 재현 B: 사용자가 maru 알림을 누른 뒤 페이지의 confirm 은 원인이 사용자 쪽으로 갈린다(2026-11-17 A4 부터 답은 막지 않는다)" {
    const gpa = std.testing.allocator;
    try w9c2ReviewSetup(gpa);
    defer {
        shown_notes = @as([shown_notes.len]?ShownNote, @splat(null));
        testTeardown(gpa);
    }

    apply(gpa, .{ .web_notification = .{ .browser = 7, .notification = 1, .origin = "https://chat.example", .title = "t", .body = "b" } }, 0);
    const note = takeWebNotification(7).?;
    defer note.free(gpa);
    noteAgentInput(7);
    clickWebNotification(gpa, 7, note.token); // 사용자가 maru 알림을 누른다
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .confirm, .origin = "https://chat.example", .message = "Join call?" } }, monotonicNow());
    markDialogShown(7, testLastDialog(7).token, 11);
    try std.testing.expect(testReplyCause(7) != .agent); // 2026-11-17 A4: 원인은 그대로 갈린다(사용자 쪽) — 답은 막지 않는다
}

test "W9c② 적대 리뷰 1 회차 재현 C: 사용자가 권한 sheet 에 답한 뒤 페이지의 confirm 은 원인이 사용자 쪽으로 갈린다(2026-11-17 A4 부터 답은 막지 않는다)" {
    const gpa = std.testing.allocator;
    try w9c2ReviewSetup(gpa);
    defer testTeardown(gpa);

    apply(gpa, .{ .permission_request = .{ .browser = 7, .request = 1, .origin = "https://meet.example", .kinds = ws.message.PermissionKind.notifications.bit() } }, 0);
    const ptoken = testLastDialog(7).token;
    noteAgentInput(7);
    try std.testing.expect(replyPermission(gpa, 7, ptoken, .accept, .program)); // 사용자가 권한 sheet 에 답한다
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 2, .kind = .confirm, .origin = "https://meet.example", .message = "Share?" } }, monotonicNow());
    markDialogShown(7, testLastDialog(7).token, 11);
    try std.testing.expect(testReplyCause(7) != .agent); // 2026-11-17 A4: 원인은 그대로 갈린다(사용자 쪽) — 답은 막지 않는다
}

test "W9c② 적대 리뷰 1 회차 재현 D: 사용자가 포인터를 옮긴 뒤 페이지의 confirm 은 원인이 사용자 쪽으로 갈린다(2026-11-17 A4 부터 답은 막지 않는다)" {
    const gpa = std.testing.allocator;
    try w9c2ReviewSetup(gpa);
    defer testTeardown(gpa);

    noteAgentInput(7);
    try std.testing.expect(sendInput(gpa, .{ .mouse = .{ .browser = 7, .kind = .move, .point = .{ .x = 5, .y = 5 } } }));
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .confirm, .origin = "", .message = "" } }, monotonicNow());
    markDialogShown(7, testLastDialog(7).token, 11);
    try std.testing.expect(testReplyCause(7) != .agent); // 2026-11-17 A4: 원인은 그대로 갈린다(사용자 쪽) — 답은 막지 않는다
}

test "W9c② 적대 리뷰 1 회차 재현 E: 에이전트가 물은 닫기를 사용자가 ⌘W 로 이어받으면 에이전트는 「머무르기」 로 사용자의 닫기를 무르지 못한다" {
    const gpa = std.testing.allocator;
    try w9c2ReviewSetup(gpa);
    defer testTeardown(gpa);

    try std.testing.expect(askCloseByAgent(gpa, 7, 0));
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .before_unload, .origin = "", .message = "" } }, monotonicNow());
    try std.testing.expectEqual(CloseAskPhase.asked, closeAskPhase(7));
    try std.testing.expect(askClose(gpa, 7, 0)); // 이제 사용자가 닫기를 고른다(⌘W) — 사람이 닫기를 골랐으면 사람의 닫기다
    try std.testing.expect(!closeAskedByAgent(7));
    try std.testing.expect(testReplyCause(7) != .agent); // 2026-11-17 A4: 원인은 그대로 갈린다(사용자 쪽) — 답은 막지 않는다
}

// 창 번호 11 = maru 창. AppKit 이 키를 옮길 때 `syncOsrKeyTarget` 이 부르는 차례 그대로 — 대화상자 sheet 가 붙으면 부모 창이 키를 잃어
// setFocus(탭, false), sheet 가 끝나면 setFocus(탭, true).
fn w9c2R2Setup(gpa: std.mem.Allocator) !*Surface {
    state = .running;
    test_record_sends = true;
    try testSurfaces(gpa, &.{ 7, 8 });
    const s7 = surfaces.getPtr(7).?;
    setFocus(gpa, 7, true, 11); // 사용자는 1 분 전 이 탭을 눌렀고 에이전트를 지켜본다
    s7.user_action_ms = monotonicNow() - 60_000;
    s7.last_user_input_ms = monotonicNow() - 60_000;
    return s7;
}

test "W9c② 적대 리뷰 2 회차 재현 A: 포커스 탭에서 에이전트 누름 → confirm 답 → sheet 가 닫혀 포커스가 돌아온 뒤의 후속 alert 는 에이전트가 답한다" {
    const gpa = std.testing.allocator;
    defer testTeardown(gpa);
    _ = try w9c2R2Setup(gpa);
    var acc: TestAccess = .{ .granted = 1 << 7 };
    noteAgentInput(7); // 에이전트 click
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .confirm, .origin = "https://a.test", .message = "Delete?" } }, monotonicNow());
    try std.testing.expectEqual(dialog_cause.Cause.agent, testLastDialog(7).cause);
    markDialogShown(7, testLastDialog(7).token, 11); // tickOsrDialog 가 sheet 를 띄운다(키 대상)
    setFocus(gpa, 7, false, 11); // sheet 가 키를 가져간다 → 창이 키를 잃는다 → blur(앱이 만든 것)
    _ = try agentReplyDialog(gpa, 7, null, true, "", acc.access()); // 에이전트가 자기 confirm 에 답한다 — 된다
    setFocus(gpa, 7, true, 11); // sheet 가 사라진다 → 창이 키를 되찾는다 → focus(앱이 만든 것)
    // 페이지: if (confirm()) fetch('/delete').then(() => alert('Deleted')) — alert 는 약 100 ms 뒤
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 2, .kind = .alert, .origin = "https://a.test", .message = "Deleted" } }, monotonicNow());
    _ = try agentReplyDialog(gpa, 7, null, true, "", acc.access());
}

test "W9c② 적대 리뷰 2 회차 재현 B: 같은 흐름에서 alert 가 포커스가 돌아오기 전에 와도(5 초 안에 답한 에이전트) 에이전트가 답한다" {
    const gpa = std.testing.allocator;
    defer testTeardown(gpa);
    _ = try w9c2R2Setup(gpa);
    var acc: TestAccess = .{ .granted = 1 << 7 };
    noteAgentInput(7);
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .confirm, .origin = "https://a.test", .message = "Delete?" } }, monotonicNow());
    markDialogShown(7, testLastDialog(7).token, 11);
    setFocus(gpa, 7, false, 11);
    _ = try agentReplyDialog(gpa, 7, null, true, "", acc.access());
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 2, .kind = .alert, .origin = "https://a.test", .message = "Deleted" } }, monotonicNow());
    setFocus(gpa, 7, true, 11); // 포커스는 alert 뒤에 돌아온다
    _ = try agentReplyDialog(gpa, 7, null, true, "", acc.access());
}

test "W9c② 적대 리뷰 2 회차 대조 C: 5 초 넘어 답했고 alert 가 포커스보다 먼저 오면 에이전트 것" {
    const gpa = std.testing.allocator;
    defer testTeardown(gpa);
    const s7 = try w9c2R2Setup(gpa);
    var acc: TestAccess = .{ .granted = 1 << 7 };
    noteAgentInput(7);
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .confirm, .origin = "https://a.test", .message = "Delete?" } }, monotonicNow());
    markDialogShown(7, testLastDialog(7).token, 11);
    setFocus(gpa, 7, false, 11);
    s7.user_action_ms -= 6_000; // LLM 에이전트가 6 초 걸려 답했다
    s7.agent_input_ms -= 6_000;
    _ = try agentReplyDialog(gpa, 7, null, true, "", acc.access());
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 2, .kind = .alert, .origin = "https://a.test", .message = "Deleted" } }, monotonicNow());
    setFocus(gpa, 7, true, 11);
    _ = try agentReplyDialog(gpa, 7, null, true, "", acc.access());
}

test "W9c② 적대 리뷰 2 회차 재현 D: 에이전트 누름이 연 앞 팝업으로 maru 가 포커스를 옮겨도 팝업의 alert 는 에이전트가 답한다" {
    const gpa = std.testing.allocator;
    defer testTeardown(gpa);
    _ = try w9c2R2Setup(gpa);
    testSetPopupFamily(8, 7);
    var acc: TestAccess = .{ .granted = (1 << 7) | (1 << 8) };
    noteAgentInput(7); // 에이전트가 「X 로 로그인」 을 누른다 → window.open
    // insertNewTab(visible=true)이 팝업을 활성 탭으로 → syncOsrKeyTarget
    setFocus(gpa, 7, false, 11);
    setFocus(gpa, 8, true, 11);
    apply(gpa, .{ .js_dialog = .{ .browser = 8, .request = 1, .kind = .alert, .origin = "https://idp.test", .message = "Signed in" } }, monotonicNow());
    _ = try agentReplyDialog(gpa, 8, null, true, "", acc.access());
}

test "W9c② 적대 리뷰 2 회차 재현 E: 터미널에 대문자를 치는 동안의 같은 자리 hover 는 사용자 입력이 아니다 — 에이전트의 confirm 은 에이전트가 답한다" {
    const gpa = std.testing.allocator;
    defer testTeardown(gpa);
    const s7 = try w9c2R2Setup(gpa);
    setFocus(gpa, 7, false, 11); // 키 대상은 터미널 pane 이다
    s7.user_action_ms = monotonicNow() - 60_000;
    s7.last_move_point = .{ .x = 40, .y = 40 }; // 포인터는 1 분 전 그 자리에 와서 멈춰 있다
    var acc: TestAccess = .{ .granted = 1 << 7 };
    noteAgentInput(7);
    // 터미널에 치는 동안 Shift 누르고 뗌 — MaruAppHost.swift flagsChanged → handleModifierHover → osrHover → 같은 자리 move
    try std.testing.expect(sendInput(gpa, .{ .mouse = .{ .browser = 7, .kind = .move, .point = .{ .x = 40, .y = 40 } } }));
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .confirm, .origin = "https://a.test", .message = "Proceed?" } }, monotonicNow());
    try std.testing.expect(sendInput(gpa, .{ .mouse = .{ .browser = 7, .kind = .move, .point = .{ .x = 40, .y = 40 } } }));
    _ = try agentReplyDialog(gpa, 7, null, true, "", acc.access());
}

test "W9c② 적대 리뷰 2 회차 재현 F: 사용자가 페이지 항목을 다른 앱에 놓은 뒤 dragend 의 confirm 은 원인이 사용자 쪽으로 갈린다(2026-11-17 A4 부터 답은 막지 않는다)" {
    const gpa = std.testing.allocator;
    defer testTeardown(gpa);
    const s7 = try w9c2R2Setup(gpa);
    setFocus(gpa, 7, false, 11);
    s7.user_action_ms = monotonicNow() - 7_000; // 7 초 전 누르고 끌기 시작(OS 끌기 세션 전 마지막 sendInput)
    s7.last_user_input_ms = monotonicNow() - 7_000;

    apply(gpa, .{ .drag_out = .{ .browser = 7, .drag = 3, .allowed = 1 | 16, .point = .{ .x = 4, .y = 5 } } }, monotonicNow());
    _ = takeDragOut(7).?; // 창이 macOS 끌기 세션을 시작했다
    noteAgentInput(7); // 놓기 1 초 전 에이전트의 움직이는 op(scroll 등)
    try std.testing.expect(endDragOut(gpa, 7, 3, .{ .x = 900, .y = 5 }, 1)); // 사용자가 Finder 에 놓는다
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .confirm, .origin = "https://files.test", .message = "Remove the original?" } }, monotonicNow());
    try std.testing.expect(testReplyCause(7) != .agent); // 2026-11-17 A4: 원인은 그대로 갈린다(사용자 쪽) — 답은 막지 않는다
}

test "W9c② 적대 리뷰 2 회차: 사용자 시각은 사용자가 만든 것만 — 끌기·datalist 고르기·다른 앱에 놓기는 찍고, 포커스 바뀜·같은 자리 hover·leave·capture_lost·끌기 만료는 찍지 않는다" {
    const gpa = std.testing.allocator;
    try w9c2ReviewSetup(gpa);
    defer testTeardown(gpa);
    const s = surfaces.getPtr(7).?;
    const unset: i64 = std.math.minInt(i64) / 2;
    const at: ws.message.Point = .{ .x = 3, .y = 4 };
    // 앱이 만드는 것 — 찍지 않는다.
    s.user_action_ms = unset;
    setFocus(gpa, 7, true, 11);
    setFocus(gpa, 7, false, 11);
    try std.testing.expectEqual(unset, s.user_action_ms);
    try std.testing.expect(sendInput(gpa, .{ .mouse = .{ .browser = 7, .kind = .move, .point = at } }));
    s.user_action_ms = unset;
    try std.testing.expect(sendInput(gpa, .{ .mouse = .{ .browser = 7, .kind = .move, .point = at } })); // 수식 키의 같은 자리 hover
    try std.testing.expect(sendInput(gpa, .{ .mouse = .{ .browser = 7, .kind = .leave, .point = at } }));
    try std.testing.expect(sendInput(gpa, .{ .capture_lost = 7 }));
    try std.testing.expectEqual(unset, s.user_action_ms);
    // 자리가 바뀐 이동은 사용자 것.
    try std.testing.expect(sendInput(gpa, .{ .mouse = .{ .browser = 7, .kind = .move, .point = .{ .x = 9, .y = 9 } } }));
    try std.testing.expect(s.user_action_ms != unset);
    // 끌어 들이기·끌며 지나기.
    s.user_action_ms = unset;
    try std.testing.expect(dragEnter(gpa, 7, .{ .paths = &.{"/a"} }, at, .{}, 1));
    try std.testing.expect(s.user_action_ms != unset);
    s.user_action_ms = unset;
    dragOver(gpa, 7, at, .{}, 1);
    try std.testing.expect(s.user_action_ms != unset);
    // datalist 고르기.
    s.last_user_input_ms = monotonicNow();
    apply(gpa, .{ .datalist_show = .{ .browser = 7, .list = 2, .field = .{ .x = 0, .y = 0, .width = 300, .height = 40 }, .count = 1, .items = "\x00\x05apple\x00\x00" } }, 0);
    s.user_action_ms = unset;
    try std.testing.expect(datalistPick(gpa, 7, 2, 0));
    try std.testing.expect(s.user_action_ms != unset);
    // 다른 앱에 놓기는 찍고, 아무 창도 가져가지 않아 maru 가 끝낸 끌기는 찍지 않는다.
    apply(gpa, .{ .drag_out = .{ .browser = 7, .drag = 3, .allowed = 1, .point = .{ .x = 4, .y = 5 } } }, 100);
    _ = takeDragOut(7);
    s.user_action_ms = unset;
    try std.testing.expect(endDragOut(gpa, 7, 3, .{ .x = 1, .y = 2 }, 1));
    try std.testing.expect(s.user_action_ms != unset);
    apply(gpa, .{ .drag_out = .{ .browser = 7, .drag = 4, .allowed = 1, .point = .{ .x = 9, .y = 8 } } }, 1_000);
    s.user_action_ms = unset;
    expireDragOuts(gpa, 1_000 + drag_out_pickup_ms + 1);
    try std.testing.expectEqual(unset, s.user_action_ms);
}

fn w9c2R3Setup(gpa: std.mem.Allocator) !*Surface {
    state = .running;
    test_record_sends = true;
    try testSurfaces(gpa, &.{ 7, 8 });
    const s7 = surfaces.getPtr(7).?;
    s7.user_action_ms = monotonicNow() - 60_000; // 사용자는 1 분 전 페이지를 만졌다
    s7.last_user_input_ms = monotonicNow() - 60_000;
    return s7;
}

/// 창의 `syncOsrKeyTarget` 이 하는 일 — 키 대상이 옮겨 가고, maru 가 옮긴 것이 아니면(`user_made`) 두 탭 모두 사용자 시각을 찍는다.
fn w9c2MoveKeyTarget(gpa: std.mem.Allocator, old: u64, now: u64, user_made: bool) void {
    if (old != 0) {
        if (composing(old)) _ = sendAppInput(gpa, .{ .ime_finish_composing = .{ .browser = old, .value = false } });
        setFocus(gpa, old, false, 11);
        if (user_made) noteUserAction(old);
    }
    if (now != 0) {
        setFocus(gpa, now, true, 11);
        if (user_made) noteUserAction(now);
    }
}

test "W9c② 적대 리뷰 3 회차 재현 A: 사용자가 탭 막대·⌘숫자로 옮겨 간 탭의 focus·visibilitychange confirm 은 에이전트가 1 초 전 그 탭에서 움직였어도 답하지 못한다" {
    const gpa = std.testing.allocator;
    defer testTeardown(gpa);
    const s7 = try w9c2R3Setup(gpa);

    s7.agent_input_ms = monotonicNow() - 1_000; // 에이전트가 1 초 전 이 뒤 탭의 칸을 채웠다
    w9c2MoveKeyTarget(gpa, 8, 7, true); // 사용자가 탭 막대에서 7 을 누른다
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .confirm, .origin = "https://app.test", .message = "A new version is available. Reload?" } }, monotonicNow());
    markDialogShown(7, testLastDialog(7).token, 11);
    try std.testing.expect(testReplyCause(7) != .agent); // 2026-11-17 A4: 원인은 그대로 갈린다(사용자 쪽) — 답은 막지 않는다
}

test "W9c② 적대 리뷰 3 회차 재현 B: 사용자가 터미널 pane 을 눌러 생긴 blur 의 confirm 은 원인이 사용자 쪽으로 갈린다(2026-11-17 A4 부터 답은 막지 않는다)" {
    const gpa = std.testing.allocator;
    defer testTeardown(gpa);
    const s7 = try w9c2R3Setup(gpa);

    w9c2MoveKeyTarget(gpa, 0, 7, false);
    s7.agent_input_ms = monotonicNow() - 1_000; // 에이전트가 1 초 전 편집 칸에 썼다
    w9c2MoveKeyTarget(gpa, 7, 0, true); // 사용자가 터미널 pane 을 누른다
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .confirm, .origin = "https://cms.test", .message = "Discard your edits?" } }, monotonicNow());
    try std.testing.expect(testReplyCause(7) != .agent); // 2026-11-17 A4: 원인은 그대로 갈린다(사용자 쪽) — 답은 막지 않는다
}

test "W9c② 적대 리뷰 3 회차 재현 C: 창이 키를 잃어 leave 를 보낸 뒤에도 수식 키의 같은 자리 hover 는 사용자 입력이 아니다 — 에이전트의 confirm 은 에이전트가 답한다" {
    const gpa = std.testing.allocator;
    defer testTeardown(gpa);
    const s7 = try w9c2R3Setup(gpa);
    var acc: TestAccess = .{ .granted = 1 << 7 };
    try std.testing.expect(sendInput(gpa, .{ .mouse = .{ .browser = 7, .kind = .move, .point = .{ .x = 40, .y = 40 } } })); // 1 분 전 그 자리에 멈췄다
    s7.user_action_ms = monotonicNow() - 60_000;
    try std.testing.expect(sendInput(gpa, .{ .mouse = .{ .browser = 7, .kind = .leave, .point = .{ .x = -1, .y = -1 } } })); // ⌘Tab 으로 나갔다 왔다
    s7.agent_input_ms = monotonicNow() - 300; // 에이전트가 300 ms 전 「저장」 을 눌렀다
    try std.testing.expect(sendInput(gpa, .{ .mouse = .{ .browser = 7, .kind = .move, .point = .{ .x = 40, .y = 40 } } })); // 터미널의 대문자 — 같은 자리 hover
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .confirm, .origin = "https://a.test", .message = "Overwrite?" } }, monotonicNow());
    _ = try agentReplyDialog(gpa, 7, null, true, "", acc.access());
}

test "W9c② 적대 리뷰 3 회차 D(설계 확인): 에이전트 누름 뒤 사용자 포인터가 pane 을 지나가면 늦은 alert 는 사용자 것 — 안전한 쪽으로 거절" {
    const gpa = std.testing.allocator;
    defer testTeardown(gpa);
    const s7 = try w9c2R3Setup(gpa);

    s7.agent_input_ms = monotonicNow() - 800;
    try std.testing.expect(sendInput(gpa, .{ .mouse = .{ .browser = 7, .kind = .move, .point = .{ .x = 10, .y = 10 } } }));
    try std.testing.expect(sendInput(gpa, .{ .mouse = .{ .browser = 7, .kind = .move, .point = .{ .x = 30, .y = 12 } } }));
    s7.user_action_ms -= 600; // 지나간 것은 에이전트 누름 200 ms 뒤, alert 는 1 초 뒤
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .alert, .origin = "https://a.test", .message = "Saved" } }, monotonicNow());
    try std.testing.expectEqual(dialog_cause.Cause.user, testLastDialog(7).cause);
    try std.testing.expect(testReplyCause(7) != .agent); // 2026-11-17 A4: 원인은 그대로 갈린다(사용자 쪽) — 답은 막지 않는다
}

test "W9c② 적대 리뷰 3 회차 재현 E: 에이전트 누름이 연 앞 팝업으로 키가 옮겨 갈 때 maru 가 보낸 조합 마침은 사용자 입력이 아니다 — 팝업의 alert 는 에이전트가 답한다" {
    const gpa = std.testing.allocator;
    defer testTeardown(gpa);
    const s7 = try w9c2R3Setup(gpa);
    testSetPopupFamily(8, 7);
    var acc: TestAccess = .{ .granted = (1 << 7) | (1 << 8) };
    w9c2MoveKeyTarget(gpa, 0, 7, false);
    s7.composing = true; // 사용자가 한글 한 글자를 조합하다 멈췄다(10 초 전)
    s7.agent_input_ms = monotonicNow(); // 에이전트가 「X 로 로그인」 을 누른다 → window.open
    w9c2MoveKeyTarget(gpa, 7, 8, false); // maru 가 팝업으로 키를 옮긴다 — 조합 마침은 앱이 만든 것
    apply(gpa, .{ .js_dialog = .{ .browser = 8, .request = 1, .kind = .alert, .origin = "https://idp.test", .message = "Signed in" } }, monotonicNow());
    _ = try agentReplyDialog(gpa, 8, null, true, "", acc.access());
}

test "W9c② 적대 리뷰 4 회차 재현 A: 메뉴 단축키(⌘⌥[)로 옮겨 간 Chromium 탭의 focus confirm 은 원인이 사용자 쪽으로 갈린다(2026-11-17 A4 부터 답은 막지 않는다) — 사용자 바뀜이 기본" {
    const gpa = std.testing.allocator;
    defer testTeardown(gpa);
    const s7 = try w9c2R3Setup(gpa);

    s7.agent_input_ms = monotonicNow() - 1_000;
    w9c2MoveKeyTarget(gpa, 0, 8, true);
    w9c2MoveKeyTarget(gpa, 8, 7, true); // maru 표시가 없는 바뀜 — 사용자 것
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .confirm, .origin = "https://app.test", .message = "A new version is available. Reload?" } }, monotonicNow());
    markDialogShown(7, testLastDialog(7).token, 11);
    try std.testing.expect(testReplyCause(7) != .agent); // 2026-11-17 A4: 원인은 그대로 갈린다(사용자 쪽) — 답은 막지 않는다
}

test "W9c② 변이 생존 재현(W4): sheet 가 아직 없어도 키 포커스를 쥔 탭의 「모호」 대화상자는 보이는 중으로 거절 — 포커스가 없으면 답한다" {
    const gpa = std.testing.allocator;
    defer testTeardown(gpa);
    const s7 = try w9c2R3Setup(gpa);
    var acc: TestAccess = .{ .granted = 1 << 7 };
    // 사용자가 누른 직후 에이전트가 눌렀다 — 둘 다 창 안, 에이전트가 늦다(모호).
    s7.user_action_ms = monotonicNow() - 200;
    s7.agent_input_ms = monotonicNow() - 100;
    w9c2MoveKeyTarget(gpa, 0, 7, false); // 그 탭이 키를 쥐었다(창의 다음 tick 에 sheet 가 뜬다)
    s7.user_action_ms = monotonicNow() - 200;
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .confirm, .origin = "https://a.test", .message = "" } }, monotonicNow());
    try std.testing.expectEqual(dialog_cause.Cause.ambiguous, testLastDialog(7).cause);
    try std.testing.expect(testReplyCause(7) != .agent); // 2026-11-17 A4: 원인은 그대로 갈린다(사용자 쪽) — 답은 막지 않는다
    // 포커스를 잃었다(다른 pane) — 보이지 않는다, 도착 뒤 사용자 입력도 없다.
    w9c2MoveKeyTarget(gpa, 7, 0, false);
    _ = try agentReplyDialog(gpa, 7, null, true, "", acc.access());
}

// ── W9d①: 네트워크 기록 ─────────────────────────────────────────────────────────────────────────────────────

fn netBegin(id: u64, request: u64, url: []const u8) Message {
    // 호스트 칸은 sidecar 가 온 주소에서 읽어 싣는다(적대 리뷰 3 회차 T1) — 시험은 주소에서 흉내 낸다.
    return .{ .net_begin = .{ .browser = id, .request = request, .url = url, .host = ws.net_policy.hostOfUrl(url) orelse "", .time_ms = 1000 + request } };
}

fn netReqs(id: u64, who: u64) ![]u64 {
    return netReqsAs(id, who, null);
}

/// 읽는 쪽의 pane 을 주고 읽는다(적대 리뷰 2 회차 N6 — 그 pane 이 grant 를 쥔 탭).
fn netReqsAs(id: u64, who: u64, pane: ?u64) ![]u64 {
    const gpa = std.testing.allocator;
    const json = try networkList(gpa, id, .{ .who = who, .pane = pane }, .{ .page_size = 200 });
    defer gpa.free(json);
    const p = try std.json.parseFromSlice(std.json.Value, gpa, json, .{});
    defer p.deinit();
    const arr = p.value.object.get("requests").?.array.items;
    const out = try gpa.alloc(u64, arr.len);
    for (arr, 0..) |r, i| out[i] = @intCast(r.object.get("req").?.integer);
    return out;
}

fn expectNetReqs(id: u64, who: u64, want: []const u64) !void {
    try expectNetReqsAs(id, who, null, want);
}

fn expectNetReqsAs(id: u64, who: u64, pane: ?u64, want: []const u64) !void {
    const got = try netReqsAs(id, who, pane);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualSlices(u64, want, got);
}

test "W9d①: grant 가 있는 탭만 지켜본다 — 켜면 net_watch{on, 설정, grant 호스트}, 브라우저가 새로 만들어지면 다시, 같으면 다시 보내지 않는다, 마지막 grant 가 사라지면 끄고 지운다, 설정이 바뀌면 다시" {
    const gpa = std.testing.allocator;
    state = .starting; // 보낸 frame 을 outbox 에 쌓게
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{ 91, 92 });
    surfaces.getPtr(92).?.created = false; // 아직 브라우저가 없다
    // 지켜보기 전에 온 것은 적지 않는다.
    apply(gpa, netBegin(91, 1, "https://a.test/early"), 0);
    networkSync(&.{ .{ .tab = 91, .who = 7, .host = "a.test" }, .{ .tab = 91, .who = 8, .host = "B.Test" }, .{ .tab = 92, .who = 9, .host = "c.test" } });
    var sent: [8]Message = undefined;
    var n = sentFrames(&sent);
    try std.testing.expectEqual(@as(usize, 1), n); // 92 는 브라우저가 없다
    const w = sent[0].net_watch;
    try std.testing.expect(w.browser == 91 and w.on and w.full and w.host_count == 2);
    try std.testing.expectEqualStrings("a.test", w.hosts[0]);
    try std.testing.expectEqualStrings("b.test", w.hosts[1]); // grant 호스트는 소문자
    try std.testing.expect(networkWatching(91) and networkWatching(92));
    apply(gpa, netBegin(91, 2, "https://a.test/now"), 0);
    try expectNetReqs(91, 7, &.{1}); // 지켜보기 전의 요청은 없다 — 첫 요청이 번호 1
    // 같은 목록 — 다시 보내지 않는다. 92 의 브라우저가 생기면 그때 보낸다.
    outbox_pending.clearRetainingCapacity();
    networkSync(&.{ .{ .tab = 91, .who = 7, .host = "a.test" }, .{ .tab = 91, .who = 8, .host = "B.Test" }, .{ .tab = 92, .who = 9, .host = "c.test" } });
    try std.testing.expectEqual(@as(usize, 0), sentFrames(&sent));
    apply(gpa, .{ .browser_created = 92 }, 0);
    n = sentFrames(&sent);
    var saw92 = false;
    for (sent[0..n]) |m| if (m == .net_watch and m.net_watch.browser == 92) {
        saw92 = m.net_watch.on and m.net_watch.host_count == 1;
    };
    try std.testing.expect(saw92);
    // 설정이 꺼지면 지켜보는 탭마다 다시 — full 거짓.
    outbox_pending.clearRetainingCapacity();
    setNetworkFull(false);
    n = sentFrames(&sent);
    try std.testing.expectEqual(@as(usize, 2), n);
    for (sent[0..n]) |m| try std.testing.expect(m.net_watch.on and !m.net_watch.full);
    // 91 의 grant 가 모두 사라졌다 — 끄고 지운다(늦게 온 것도 적지 않는다).
    outbox_pending.clearRetainingCapacity();
    networkSync(&.{.{ .tab = 92, .who = 9, .host = "c.test" }});
    n = sentFrames(&sent);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expect(sent[0].net_watch.browser == 91 and !sent[0].net_watch.on and sent[0].net_watch.host_count == 0);
    try std.testing.expect(!networkWatching(91));
    try std.testing.expectEqual(@as(usize, 0), surfaces.getPtr(91).?.network.entries.len);
    apply(gpa, netBegin(91, 3, "https://a.test/late"), 0);
    try std.testing.expectEqual(@as(usize, 0), surfaces.getPtr(91).?.network.entries.len);
    // 다시 허락하면 새로 — 지운 번호를 다시 쓰지 않는다.
    networkSync(&.{ .{ .tab = 91, .who = 10, .host = "a.test" }, .{ .tab = 92, .who = 9, .host = "c.test" } });
    apply(gpa, netBegin(91, 4, "https://a.test/again"), 0);
    try expectNetReqs(91, 10, &.{2});
}

test "W9d①: 에이전트가 연 탭의 태어날 때 grant 는 첫 배치가 기록을 만들 때 맞춘다 — 사용자가 첫 읽기 전에 몰면(누름·주소창·뒤로) 첫 읽기 때부터" {
    const gpa = std.testing.allocator;
    gpa_ref = gpa;
    latched = .version_mismatch; // 배치가 기록만 만들고 sidecar 를 띄우지 않게
    defer {
        for (surfaces.values()) |*sp| freeSurface(gpa, sp);
        surfaces.deinit(gpa);
        surfaces = .empty;
        latched = null;
        state = .off;
        net_grant_count = 0;
    }
    networkSync(&.{ .{ .tab = 95, .who = 7, .birth = true, .any_host = true }, .{ .tab = 96, .who = 8, .birth = true, .any_host = true }, .{ .tab = 97, .who = 9, .birth = true, .any_host = true } });
    for ([_]u64{ 95, 96, 97 }) |id| ensure(gpa, .{ .surface_id = id, .width_px = 10, .height_px = 10, .visible = true }, 1000, 0);
    for ([_]u64{ 95, 96, 97 }) |id| apply(gpa, netBegin(id, 1, "https://agent.test/"), 0);
    noteUserNavigation(96); // 사용자가 주소창으로 제 은행에
    navAction(gpa, 97, .back);
    for ([_]u64{ 95, 96, 97 }) |id| apply(gpa, netBegin(id, 2, "https://bank.test/"), 0);
    try expectNetReqs(95, 7, &.{ 2, 1 });
    try expectNetReqs(96, 8, &.{});
    try expectNetReqs(97, 9, &.{});
}

test "W9d① 적대 리뷰 1 회차 F4·2 회차 N6: 서비스 워커 요청 — 켜져 있으면 다 보이고(사용자 결정), 꺼져 있으면 이 읽는 쪽에게 허락되지 않은 탭이 같은 출처를 보일 때(그때·지금) 수만" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{ 91, 92 });
    apply(gpa, .{ .url_changed = .{ .browser = 91, .url = "https://mail.test/inbox" } }, 0);
    networkSync(&.{.{ .tab = 91, .who = 7, .host = "mail.test" }});
    const sw = struct {
        fn begin(request: u64) Message {
            return .{ .net_begin = .{ .browser = 91, .request = request, .flags = .{ .service_worker = true }, .url = "https://mail.test/api", .host = "mail.test", .initiator = "https://mail.test", .site = "mail.test", .time_ms = 1 } };
        }
    };
    apply(gpa, sw.begin(1), 0); // 92 는 아직 다른 곳
    apply(gpa, .{ .url_changed = .{ .browser = 92, .url = "https://MAIL.test/settings" } }, 0); // 사용자의 grant 없는 탭이 같은 출처를 연다
    apply(gpa, sw.begin(2), 0);
    try expectNetReqs(91, 7, &.{ 2, 1 }); // 켜짐
    setNetworkFull(false);
    try expectNetReqs(91, 7, &.{}); // 지금 92 가 같은 출처 — 둘 다 수만
    apply(gpa, .{ .url_changed = .{ .browser = 92, .url = "https://other.test/" } }, 0);
    try expectNetReqs(91, 7, &.{1}); // 92 가 떠났다 — 그때 같은 출처였던 2 는 여전히 수만
    // 지켜보는 탭이어도 다른 pane(6)에게만 허락된 탭은 pane 5 의 읽는 쪽에게 허락되지 않은 탭이다(적대 리뷰 2 회차 N6) — 수만.
    networkSync(&.{ .{ .tab = 91, .who = 7, .host = "mail.test", .pane = 5 }, .{ .tab = 92, .who = 8, .host = "mail.test", .pane = 6 } });
    apply(gpa, .{ .url_changed = .{ .browser = 92, .url = "https://mail.test/" } }, 0);
    apply(gpa, sw.begin(3), 0);
    try expectNetReqsAs(91, 7, 5, &.{});
    // pane 5 가 92 도 쥐면 둘 다 그 읽는 쪽의 탭이다 — 보인다(요청 때 92 가 같은 출처였던 2·3 도).
    networkSync(&.{ .{ .tab = 91, .who = 7, .host = "mail.test", .pane = 5 }, .{ .tab = 92, .who = 9, .host = "mail.test", .pane = 5 }, .{ .tab = 92, .who = 8, .host = "mail.test", .pane = 6 } });
    try expectNetReqsAs(91, 7, 5, &.{ 3, 2, 1 });
    try expectNetReqsAs(91, 7, null, &.{}); // pane 이 없는 읽는 쪽(시험만 — 5 회차 N2)은 읽는 탭만 제 것이다
}

test "W9d① 적대 리뷰 1 회차 F5: 설정이 꺼졌을 때만 사용자가 몬 에이전트 탭(어느 호스트든 grant)의 좁히기를 남긴다 — 몰기 전의 사이트로, 탭마다 처음 것" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{ 91, 92 });
    apply(gpa, .{ .url_changed = .{ .browser = 91, .url = "https://agent.test/a" } }, 0);
    apply(gpa, .{ .url_changed = .{ .browser = 92, .url = "https://user.test/" } }, 0);
    networkSync(&.{ .{ .tab = 91, .who = 7, .birth = true, .any_host = true }, .{ .tab = 92, .who = 8, .host = "user.test" } });
    var buf: [8]NetworkNarrow = undefined;
    noteUserNavigation(91); // 켜짐 — 사용자 결정 「그대로 둠」
    try std.testing.expectEqual(@as(usize, 0), takeNetworkNarrows(&buf).len);
    setNetworkFull(false);
    noteUserNavigation(92); // 사이트에 묶인 grant 뿐 — 좁힐 것이 없다
    noteUserNavigation(91);
    apply(gpa, .{ .url_changed = .{ .browser = 91, .url = "https://bank.test/" } }, 0);
    navAction(gpa, 91, .back); // 두 번째 몰기 — 처음 것이 이긴다
    const got = takeNetworkNarrows(&buf);
    try std.testing.expectEqual(@as(usize, 1), got.len);
    try std.testing.expectEqual(@as(u64, 91), got[0].tab);
    try std.testing.expectEqualStrings("agent.test", got[0].host.slice());
    try std.testing.expectEqual(@as(usize, 0), takeNetworkNarrows(&buf).len); // 가져가면 비운다
}

// ── W9d① 적대 리뷰 2 회차 재현(리뷰가 남긴 R9d2-W1·W2 — 붙여 실패를 본 뒤 고쳤다) ──

test "W9d① 적대 리뷰 2 회차 재현 W1: 설정이 꺼졌을 때 사용자가 에이전트 탭을 몰면 그 자리에서 지켜보기를 몰기 전의 사이트로 좁혀 sidecar 에 보낸다 — 다음 control 요청을 기다리지 않는다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{91});
    setNetworkFull(false);
    apply(gpa, .{ .url_changed = .{ .browser = 91, .url = "https://agent.test/" } }, 0);
    networkSync(&.{.{ .tab = 91, .who = 7, .birth = true, .any_host = true }});
    outbox_pending.clearRetainingCapacity();
    noteUserNavigation(91); // 사용자가 이 에이전트 탭의 주소창에 은행을 친다
    apply(gpa, .{ .url_changed = .{ .browser = 91, .url = "https://bank.test/login" } }, 0);
    var sent: [8]Message = undefined;
    const n = sentFrames(&sent);
    try std.testing.expectEqual(@as(usize, 1), n);
    const w = sent[0].net_watch;
    try std.testing.expect(w.browser == 91 and w.on and !w.full and w.host_count == 1);
    try std.testing.expectEqualStrings("agent.test", w.hosts[0]); // 그때부터 sidecar 가 은행의 값을 덜어 낸다
    // app 이 grant 표에 옮길 것도 남는다(인가는 표가 기준이다). 옮기기 전에 app 이 옛 목록으로 다시 알려도 app 은 먼저 옮긴다(app 시험).
    var buf: [8]NetworkNarrow = undefined;
    const got = takeNetworkNarrows(&buf);
    try std.testing.expect(got.len == 1 and got[0].tab == 91);
    try std.testing.expectEqualStrings("agent.test", got[0].host.slice());
    // 두 번째 몰기는 아무것도 하지 않는다(이미 묶였다).
    outbox_pending.clearRetainingCapacity();
    navAction(gpa, 91, .back);
    try std.testing.expectEqual(@as(usize, 1), sentFrames(&sent)); // 뒤로의 nav_action 하나뿐
    try std.testing.expect(sent[0] == .nav_action);
    try std.testing.expectEqual(@as(usize, 0), takeNetworkNarrows(&buf).len);
}

test "W9d① 적대 리뷰 2 회차 재현 W2: 사용자가 이미 몬 에이전트 탭은 설정이 꺼지는 순간 처음 몰기 전의 사이트(에이전트의 것)로 좁힌다 — 다음 몰기의 사용자 사이트(은행)가 아니다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{ 91, 92 });
    apply(gpa, .{ .url_changed = .{ .browser = 91, .url = "https://agent.test/" } }, 0);
    apply(gpa, .{ .url_changed = .{ .browser = 92, .url = "https://agent2.test/" } }, 0);
    networkSync(&.{ .{ .tab = 91, .who = 7, .birth = true, .any_host = true }, .{ .tab = 92, .who = 8, .birth = true, .any_host = true } });
    noteUserNavigation(91); // 켜짐 — 아무것도 좁히지 않는다(사용자 결정 「그대로 둠」), 몰기 전의 사이트만 적는다
    apply(gpa, .{ .url_changed = .{ .browser = 91, .url = "https://bank.test/account" } }, 0);
    noteUserNavigation(91); // 은행 안에서 또 — 처음 것이 이긴다
    var buf: [8]NetworkNarrow = undefined;
    try std.testing.expectEqual(@as(usize, 0), takeNetworkNarrows(&buf).len);
    outbox_pending.clearRetainingCapacity();
    setNetworkFull(false); // 사용자가 설정을 끈다
    const got = takeNetworkNarrows(&buf);
    try std.testing.expectEqual(@as(usize, 1), got.len); // 몰지 않은 92 는 그대로(어느 호스트든 — 첫 몰기 때 좁힌다)
    try std.testing.expectEqual(@as(u64, 91), got[0].tab);
    try std.testing.expectEqualStrings("agent.test", got[0].host.slice());
    var sent: [8]Message = undefined;
    const n = sentFrames(&sent);
    var w91: ?ws.message.NetWatch = null;
    for (sent[0..n]) |m| if (m == .net_watch and m.net_watch.browser == 91) {
        w91 = m.net_watch;
    };
    try std.testing.expect(w91 != null and !w91.?.full and w91.?.host_count == 1);
    try std.testing.expectEqualStrings("agent.test", w91.?.hosts[0]);
    noteUserNavigation(91); // 꺼진 뒤의 몰기 — 이미 묶였다
    try std.testing.expectEqual(@as(usize, 0), takeNetworkNarrows(&buf).len);
}

test "W9d① 적대 리뷰 2 회차 N2·3 회차: about:blank 에서 몰아 빈 사이트로 좁힌 grant 는 sidecar 에 호스트도 어느 호스트든도 없이 알린다 — 빈 목록은 아무것도 덮지 않는다(전의 invalid 대신)" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{91});
    setNetworkFull(false);
    networkSync(&.{.{ .tab = 91, .who = 7, .birth = true, .any_host = true }}); // 에이전트가 빈 탭을 열었다(주소 없음)
    outbox_pending.clearRetainingCapacity();
    noteUserNavigation(91);
    var sent: [8]Message = undefined;
    try std.testing.expectEqual(@as(usize, 1), sentFrames(&sent));
    try std.testing.expect(sent[0].net_watch.on and sent[0].net_watch.host_count == 0 and !sent[0].net_watch.any_host);
    // app 이 grant 표에서 옮겨 다시 알려도(빈 호스트에 묶인 grant) 같다 — 다시 보내지 않는다.
    outbox_pending.clearRetainingCapacity();
    networkSync(&.{.{ .tab = 91, .who = 7 }});
    try std.testing.expectEqual(@as(usize, 0), sentFrames(&sent));
    // 어느 호스트든 grant(에이전트 탭)는 제 칸으로 알린다(sidecar 가 첫 사이트로 가른다).
    networkSync(&.{.{ .tab = 91, .who = 8, .birth = true, .any_host = true }});
    try std.testing.expectEqual(@as(usize, 1), sentFrames(&sent));
    try std.testing.expect(sent[0].net_watch.any_host and sent[0].net_watch.host_count == 0);
}

// ── W9d① 적대 리뷰 3 회차 재현(리뷰가 남긴 R9d3-W1·W2 — 붙여 실패를 본 뒤 고쳤다) ──

test "W9d① 적대 리뷰 3 회차 재현 W2: 설정이 꺼졌을 때 사용자가 에이전트 탭의 주소창에 은행을 치면 좁힌 net_watch 가 이동보다 먼저 sidecar 에 간다 — 주소창 길(userNavigate)도 누름·키·뒤로처럼 좁히기가 먼저다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    defer setNetworkFull(true);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{94});
    setNetworkFull(false);
    apply(gpa, .{ .url_changed = .{ .browser = 94, .url = "https://agent.test/" } }, 0);
    networkSync(&.{.{ .tab = 94, .who = 7, .birth = true, .any_host = true }});
    outbox_pending.clearRetainingCapacity();
    userNavigate(gpa, 94, "https://bank.test/login"); // 주소창 Enter 의 길(AppSession tick 의 `sendOsrNavigations`, P0-3)
    var sent: [8]Message = undefined;
    const n = sentFrames(&sent);
    var watch_at: ?usize = null;
    var nav_at: ?usize = null;
    for (sent[0..n], 0..) |m, i| switch (m) {
        .net_watch => watch_at = watch_at orelse i,
        .navigate => nav_at = nav_at orelse i,
        else => {},
    };
    try std.testing.expect(watch_at != null and nav_at != null and watch_at.? < nav_at.?);
    try std.testing.expectEqualStrings("agent.test", sent[watch_at.?].net_watch.hosts[0]);
    try std.testing.expect(!sent[watch_at.?].net_watch.any_host);
}

test "W9d① 적대 리뷰 3 회차 재현 W1: sidecar 가 다시 떠(browser_created 가 다시 온다) 새 프로세스가 진행 중이던 요청의 번호를 다시 써도 그 응답은 옛 덮인 기록에 붙지 않는다 — 옛 것은 취소로 끝난다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{93});
    apply(gpa, .{ .url_changed = .{ .browser = 93, .url = "https://a.test/" } }, 0);
    networkSync(&.{.{ .tab = 93, .who = 7, .host = "a.test" }});
    // a.test 의 긴 폴링 — sidecar 프로세스가 죽을 때 아직 진행 중이다(net_end 는 끝내 오지 않는다).
    apply(gpa, .{ .net_begin = .{ .browser = 93, .request = 5, .url = "https://a.test/longpoll", .host = "a.test", .site = "a.test", .time_ms = 1 } }, 0);
    // sidecar 가 다시 뜬다: 브라우저가 다시 만들어진다(새 프로세스의 CEF 요청 번호는 처음부터).
    apply(gpa, .{ .browser_created = 93 }, 0);
    // 새 프로세스가 5 번을 은행 요청(은행의 페이지·리다이렉트)에 준다.
    apply(gpa, .{ .net_begin = .{ .browser = 93, .request = 5, .url = "https://bank.test/", .host = "bank.test", .site = "bank.test", .flags = .{ .main_frame = true, .navigation = true }, .resource_type = 0, .time_ms = 2, .headers = .{ .count = 1, .bytes = "\x06Cookie\x00\x0cbank=SECRET1" } } }, 0);
    apply(gpa, .{ .net_response = .{ .browser = 93, .request = 5, .status = 200, .mime = "text/html", .headers = .{ .count = 1, .bytes = "\x0aSet-Cookie\x00\x12bank_sid=NEWSECRET" } } }, 0);
    apply(gpa, .{ .net_end = .{ .browser = 93, .request = 5, .received = 10 } }, 0);
    const reader: NetReader = .{ .who = 7, .grant_host = "a.test", .host_bound = true };
    const d = try networkDetail(gpa, 93, reader, 1, .{});
    defer gpa.free(d);
    try std.testing.expect(std.mem.indexOf(u8, d, "NEWSECRET") == null);
    try std.testing.expect(std.mem.indexOf(u8, d, "\"state\":\"canceled\"") != null and std.mem.indexOf(u8, d, "\"engine_restarted\":true") != null);
    try std.testing.expectEqual(@as(usize, 2), surfaces.getPtr(93).?.network.entries.len); // 새 요청은 제 기록(#2 — 은행이라 이 읽는 쪽에게는 숨는다)
    try std.testing.expectError(error.UnknownRequest, networkDetail(gpa, 93, reader, 2, .{}));
}

// ── W9d① 적대 리뷰 3 회차 ──

test "W9d① 적대 리뷰 3 회차 P1a: 어느 호스트든 grant 와 다른 pane 의 묶인 grant 가 한 탭에 함께면 net_watch 는 둘을 함께 싣는다 — 넷을 넘는 묶인 호스트는 싣지 않는다(넓히지 않는다)" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{91});
    networkSync(&.{ .{ .tab = 91, .who = 7, .birth = true, .any_host = true }, .{ .tab = 91, .who = 8, .host = "shop.test", .pane = 6 } });
    var sent: [8]Message = undefined;
    try std.testing.expectEqual(@as(usize, 1), sentFrames(&sent));
    const w = sent[0].net_watch;
    try std.testing.expect(w.on and w.any_host and w.host_count == 1);
    try std.testing.expectEqualStrings("shop.test", w.hosts[0]);
    // 묶인 grant 다섯(다섯 pane) — 앞의 넷만 싣고 어느 호스트든은 거짓(다섯째 사이트는 sidecar 에서 덮이지 않는다 — 꺼졌을 때 덜어 낸다).
    outbox_pending.clearRetainingCapacity();
    networkSync(&.{
        .{ .tab = 91, .who = 1, .host = "a.test", .pane = 1 }, .{ .tab = 91, .who = 2, .host = "b.test", .pane = 2 }, .{ .tab = 91, .who = 3, .host = "c.test", .pane = 3 },
        .{ .tab = 91, .who = 4, .host = "d.test", .pane = 4 }, .{ .tab = 91, .who = 5, .host = "e.test", .pane = 5 },
    });
    try std.testing.expectEqual(@as(usize, 1), sentFrames(&sent));
    try std.testing.expect(!sent[0].net_watch.any_host and sent[0].net_watch.host_count == 4);
    for (sent[0].net_watch.hosts) |h| try std.testing.expect(!std.mem.eql(u8, h, "e.test"));
}

test "W9d① 적대 리뷰 3 회차 P1d: 몰아 좁힌 에이전트 탭이 가져갈 자리(64)보다 많아도 잃지 않는다 — 남은 것은 다음에 가져가고, 다 가져가기 전에는 다시 넓히지 않는다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    const count = maru.session.control_pane_grant.max_grants + 6;
    var ids: [count]u64 = undefined;
    var grants: [count]NetworkGrant = undefined;
    for (&ids, &grants, 0..) |*id, *g, i| {
        id.* = 300 + i;
        g.* = .{ .tab = id.*, .who = 1000 + i, .birth = true, .any_host = true };
    }
    try testSurfaces(gpa, &ids);
    for (ids) |id| apply(gpa, .{ .url_changed = .{ .browser = id, .url = "https://agent.test/" } }, 0);
    networkSync(&grants);
    setNetworkFull(false);
    defer setNetworkFull(true);
    for (ids) |id| noteUserNavigation(id); // 사용자가 70 개를 다 몬다(페이지가 연 팝업 — control 요청이 없어 아무도 가져가지 않는다)
    var buf: [maru.session.control_pane_grant.max_grants]NetworkNarrow = undefined;
    var seen: usize = 0;
    var rounds: usize = 0;
    while (true) : (rounds += 1) {
        const got = takeNetworkNarrows(&buf);
        for (got) |nw| try std.testing.expectEqualStrings("agent.test", nw.host.slice());
        seen += got.len;
        if (got.len < buf.len) break;
    }
    try std.testing.expectEqual(@as(usize, count), seen);
    try std.testing.expectEqual(@as(usize, 1), rounds); // 둘째 판에 남은 여섯
    // 다 가져갔으니 비었다.
    try std.testing.expectEqual(@as(usize, 0), takeNetworkNarrows(&buf).len);
}

test "W9d① 적대 리뷰 3 회차 D1: 읽는 쪽의 쿠키 권한(NetReader.cookie_host)이 그 요청의 호스트를 덮을 때만 Cookie 값 — 에이전트 탭(어느 호스트든 grant)이어도" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{92});
    networkSync(&.{.{ .tab = 92, .who = 7, .birth = true, .any_host = true }});
    apply(gpa, .{ .net_begin = .{ .browser = 92, .request = 1, .url = "https://bank.test/", .host = "bank.test", .site = "bank.test", .flags = .{ .main_frame = true, .navigation = true }, .resource_type = 0, .headers = .{ .count = 1, .bytes = "\x06Cookie\x00\x0cbank=SECRET1" } } }, 0);
    {
        const d = try networkDetail(gpa, 92, .{ .who = 7 }, 1, .{});
        defer gpa.free(d);
        try std.testing.expect(std.mem.indexOf(u8, d, "SECRET1") == null);
        try std.testing.expect(std.mem.indexOf(u8, d, "\"needs_cookie_permission\":true") != null);
    }
    const d = try networkDetail(gpa, 92, .{ .who = 7, .cookie_host = "bank.test" }, 1, .{});
    defer gpa.free(d);
    try std.testing.expect(std.mem.indexOf(u8, d, "bank=SECRET1") != null);
}

// ── W9d① 적대 리뷰 4 회차 재현(리뷰 후보 C3 — 붙여 실패를 본 뒤 고친다) ──

test "W9d① 적대 리뷰 4 회차 재현 C3: 32 KiB 를 넘는 주소로 옮긴 탭(url_changed 가 오지 않는다)의 다른 사이트 iframe 안 요청은 옛 주소의 호스트로 치지 않는다 — 묶인 읽는 쪽에게 숨는다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{95});
    apply(gpa, .{ .page_started = 95 }, 0);
    apply(gpa, .{ .url_changed = .{ .browser = 95, .url = "https://a.test/" } }, 0);
    networkSync(&.{.{ .tab = 95, .who = 7, .host = "a.test" }});
    const reader: NetReader = .{ .who = 7, .grant_host = "a.test", .host_bound = true };
    // a.test 문서의 요청 하나와 그 문서 안 다른 사이트 iframe 의 요청 — 보인다(대조: 주소가 온 뒤에는 app 의 호스트를 쓴다).
    apply(gpa, .{ .net_begin = .{ .browser = 95, .request = 1, .url = "https://a.test/api", .host = "a.test", .site = "a.test", .flags = .{ .main_frame = true }, .resource_type = 13, .time_ms = 1 } }, 0);
    apply(gpa, .{ .net_begin = .{ .browser = 95, .request = 9, .url = "https://tracker.test/a", .host = "tracker.test", .site = "", .initiator = "https://tracker.test", .flags = .{ .subframe = true }, .resource_type = 13, .time_ms = 1 } }, 0);
    // 페이지가 스스로 32 KiB 넘는 주소(evil.test)로 옮긴다 — 새 문서가 시작됐지만(page_started) sidecar 는 주소를 알리지 않는다.
    apply(gpa, .{ .net_begin = .{ .browser = 95, .request = 2, .url = "https://evil.test/" ++ array_repeat.repeat("q", 64), .host = "evil.test", .site = "evil.test", .flags = .{ .main_frame = true, .navigation = true, .url_truncated = true }, .resource_type = 0, .time_ms = 2 } }, 0);
    apply(gpa, .{ .page_started = 95 }, 0);
    // 그 문서 안 다른 사이트 iframe 의 요청 — 쿠키의 첫 사이트가 비어 온다(실측). app 의 주소는 아직 a.test 다.
    apply(gpa, .{ .net_begin = .{ .browser = 95, .request = 3, .url = "https://tracker.test/p", .host = "tracker.test", .site = "", .initiator = "https://tracker.test", .flags = .{ .subframe = true }, .resource_type = 13, .time_ms = 3, .headers = .{ .count = 1, .bytes = "\x07X-Track\x00\x05TRACK" } } }, 0);
    const json = try networkList(gpa, 95, reader, .{ .page_size = 200 });
    defer gpa.free(json);
    const p = try std.json.parseFromSlice(std.json.Value, gpa, json, .{});
    defer p.deinit();
    const arr = p.value.object.get("requests").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), arr.len); // a.test 문서 때의 요청(#2·#1)만
    try std.testing.expectEqual(@as(i64, 2), arr[0].object.get("req").?.integer);
    try std.testing.expectEqual(@as(i64, 1), arr[1].object.get("req").?.integer);
    try std.testing.expectError(error.UnknownRequest, networkDetail(gpa, 95, reader, 4, .{}));
    // 그 뒤 보통 주소가 오면(url_changed) 다시 그 호스트를 쓴다.
    apply(gpa, .{ .page_started = 95 }, 0);
    apply(gpa, .{ .url_changed = .{ .browser = 95, .url = "https://a.test/again" } }, 0);
    apply(gpa, .{ .net_begin = .{ .browser = 95, .request = 4, .url = "https://tracker.test/b", .host = "tracker.test", .site = "", .initiator = "https://tracker.test", .flags = .{ .subframe = true }, .resource_type = 13, .time_ms = 4 } }, 0);
    try expectNetReqsAs(95, 7, null, &.{ 5, 4, 3, 2, 1 }); // 어느 호스트든 읽는 쪽(묶이지 않음)은 다 본다
    const again = try networkDetail(gpa, 95, reader, 5, .{});
    gpa.free(again);
}

test "W9d① 적대 리뷰 4 회차 C3: 설정이 꺼졌을 때 주소가 옛 것인 다른 탭(32 KiB 넘는 주소)은 지금 어느 출처든 보일 수 있다고 친다 — 그 서비스 워커 요청은 수만(요청 때·읽을 때)" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{ 96, 97 });
    apply(gpa, .{ .url_changed = .{ .browser = 96, .url = "https://mail.test/inbox" } }, 0);
    apply(gpa, .{ .url_changed = .{ .browser = 97, .url = "https://other.test/" } }, 0);
    networkSync(&.{.{ .tab = 96, .who = 7, .host = "mail.test" }});
    setNetworkFull(false);
    defer setNetworkFull(true);
    const sw = struct {
        fn begin(request: u64) Message {
            return .{ .net_begin = .{ .browser = 96, .request = request, .flags = .{ .service_worker = true }, .url = "https://mail.test/api", .host = "mail.test", .initiator = "https://mail.test", .site = "mail.test", .time_ms = 1 } };
        }
    };
    apply(gpa, sw.begin(1), 0); // 97 은 다른 출처를 보인다 — 보인다
    try expectNetReqs(96, 7, &.{1});
    // 사용자의 grant 없는 탭 97 이 32 KiB 넘는 주소로 옮긴다(그 출처를 maru 는 모른다 — mail.test 일 수 있다).
    apply(gpa, .{ .page_started = 97 }, 0);
    apply(gpa, sw.begin(2), 0);
    try expectNetReqs(96, 7, &.{}); // 지금 97 의 출처를 모른다 — 서비스 워커 요청은 모두 수만
    apply(gpa, .{ .url_changed = .{ .browser = 97, .url = "https://other.test/" } }, 0);
    try expectNetReqs(96, 7, &.{1}); // 2 가 날 때 97 은 출처를 몰랐다 — 그 요청은 여전히 수만
}

test "W9d① 적대 리뷰 4 회차 C3: 설정이 꺼졌을 때 사용자가 주소가 옛 것인 에이전트 탭을 몰면 빈 사이트로 좁힌다 — 옛 주소의 사이트로 좁히지 않는다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{98});
    apply(gpa, .{ .url_changed = .{ .browser = 98, .url = "https://agent.test/a" } }, 0);
    networkSync(&.{.{ .tab = 98, .who = 7, .birth = true, .any_host = true }});
    setNetworkFull(false);
    defer setNetworkFull(true);
    apply(gpa, .{ .page_started = 98 }, 0); // 페이지가 32 KiB 넘는 주소로 옮겼다
    noteUserNavigation(98);
    var buf: [8]NetworkNarrow = undefined;
    const got = takeNetworkNarrows(&buf);
    try std.testing.expectEqual(@as(usize, 1), got.len);
    try std.testing.expectEqualStrings("", got[0].host.slice());
}

// ── W9d① 적대 리뷰 5 회차 재현 ──

test "W9d① 적대 리뷰 5 회차 재현 B1: 덮이지 않는 사이트(은행)의 다른 사이트 iframe 이 떠날 때(pagehide) 보낸 비콘은 새 페이지의 url_changed 뒤에 온다 — 새 사이트(a.test)의 것으로 치면 a.test 에 묶인 읽는 쪽에게 보인다(F2)" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{93});
    apply(gpa, .{ .page_started = 93 }, 0);
    apply(gpa, .{ .url_changed = .{ .browser = 93, .url = "https://a.test/" } }, 0);
    networkSync(&.{.{ .tab = 93, .who = 7, .host = "a.test" }});
    const reader: NetReader = .{ .who = 7, .grant_host = "a.test", .host_bound = true };
    // 탭이 은행으로 간다(에이전트의 browser.navigate·사용자) — 은행 문서와 그 안 추적 iframe 의 요청은 숨는다.
    apply(gpa, .{ .net_begin = .{ .browser = 93, .request = 1, .url = "https://bank.test/", .host = "bank.test", .site = "bank.test", .flags = .{ .main_frame = true, .navigation = true }, .resource_type = 0, .time_ms = 1 } }, 0);
    apply(gpa, .{ .page_started = 93 }, 0);
    apply(gpa, .{ .url_changed = .{ .browser = 93, .url = "https://bank.test/" } }, 0);
    apply(gpa, .{ .net_begin = .{ .browser = 93, .request = 2, .url = "https://trk.test/load", .host = "trk.test", .site = "", .initiator = "https://trk.test", .flags = .{ .subframe = true }, .resource_type = 13, .time_ms = 2 } }, 0);
    // a.test 로 돌아온다 — CEF 154 차례(판정 R9d5-f2-old-iframe-beacon-after-nav): page_started·url_changed 가 먼저, 그 뒤 옛 문서의 iframe 이
    // pagehide 에 보낸 비콘(첫 사이트 빈 글, initiator 는 iframe 출처). sidecar 는 그 iframe 이 앞 문서의 것임을 알아 표시한다(`previous_document`).
    apply(gpa, .{ .net_begin = .{ .browser = 93, .request = 3, .url = "https://a.test/", .host = "a.test", .site = "a.test", .flags = .{ .main_frame = true, .navigation = true }, .resource_type = 0, .time_ms = 3 } }, 0);
    apply(gpa, .{ .page_started = 93 }, 0);
    apply(gpa, .{ .url_changed = .{ .browser = 93, .url = "https://a.test/" } }, 0);
    apply(gpa, .{ .net_begin = .{ .browser = 93, .request = 4, .url = "https://trk.test/beacon?uid=bank-user-42", .host = "trk.test", .site = "", .initiator = "https://trk.test", .flags = .{ .subframe = true, .previous_document = true }, .resource_type = 14, .time_ms = 4 } }, 0);
    // 대조: 새 문서(a.test)의 다른 사이트 iframe 이 보낸 것은 표시가 없다 — a.test 의 것으로 보인다(사용자 결정 「다 보여 줌」).
    apply(gpa, .{ .net_begin = .{ .browser = 93, .request = 5, .url = "https://ads.test/p", .host = "ads.test", .site = "", .initiator = "https://ads.test", .flags = .{ .subframe = true }, .resource_type = 13, .time_ms = 5 } }, 0);
    const json = try networkList(gpa, 93, reader, .{ .page_size = 200 });
    defer gpa.free(json);
    const p = try std.json.parseFromSlice(std.json.Value, gpa, json, .{});
    defer p.deinit();
    const arr = p.value.object.get("requests").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), arr.len); // 새 iframe 의 요청(#5)과 a.test 로 돌아온 이동(#3) — 은행 페이지의 iframe 비콘(#4)은 숨는다
    try std.testing.expectEqualStrings("https://ads.test/p", arr[0].object.get("url").?.string);
    try std.testing.expectEqualStrings("https://a.test/", arr[1].object.get("url").?.string);
}

// ── W9d① 변이 생존(5 회차 뒤 기능 전체 변이) ──

test "W9d① 변이 생존 W2: sidecar 가 다시 떠 이미 지켜보던 탭의 브라우저가 다시 만들어지면 같은 지켜보기도 다시 보낸다 — 새 프로세스는 지켜보기를 모른다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{91});
    networkSync(&.{.{ .tab = 91, .who = 7, .host = "a.test" }});
    var sent: [8]Message = undefined;
    try std.testing.expectEqual(@as(usize, 1), sentFrames(&sent));
    outbox_pending.clearRetainingCapacity();
    apply(gpa, .{ .browser_created = 91 }, 0); // 새 sidecar 프로세스의 같은 탭
    const n = sentFrames(&sent);
    var again = false;
    for (sent[0..n]) |m| if (m == .net_watch and m.net_watch.browser == 91) {
        again = m.net_watch.on and m.net_watch.host_count == 1;
    };
    try std.testing.expect(again);
}

// ── W9d②: 응답 본문 기록 ─────────────────────────────────────────────────────────────────────────────────────
// 시험이 증명하는 것: 켜기는 지켜보는 탭(네트워크 grant)이고 본문 grant 가 있을 때만 — sidecar 에 `net_record{on, 새 세션}`(브라우저가 있을 때,
// 없으면 생길 때·sidecar 가 다시 떠 브라우저가 새로 만들어질 때 새 세션으로 다시), 끄면 `net_record{off}`; 마지막 본문 grant 가 사라지면 끄고
// 받은 본문을 지운다, 네트워크 grant 가 사라져도 끈다; 설정을 끄면 받은 본문을 지운다; 본문 frame 은 이 탭에 매긴 세션까지만 받는다;
// sidecar 가 멈췄다(쏟아짐)·켜지 못했다고 하면 ◉ 이 사라진다.

fn recFrames(out: []Message) []Message {
    var all: [32]Message = undefined;
    const n = sentFrames(&all);
    var k: usize = 0;
    for (all[0..n]) |m| if (m == .net_record and k < out.len) {
        out[k] = m;
        k += 1;
    };
    return out[0..k];
}

test "W9d②: 기록 켜기 — 지켜보는 탭·본문 grant 가 있을 때만, net_record{on, 새 세션}, 브라우저가 새로 만들어지면 새 세션으로 다시, 끄면 off, 본문 grant 가 사라지면 끄고 지운다, 네트워크 grant 가 사라져도 끈다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{ 81, 82 });
    surfaces.getPtr(82).?.created = false; // 아직 브라우저가 없다
    try std.testing.expectError(error.NotWatching, networkRecord(81, true)); // 네트워크 grant 가 먼저
    networkSync(&.{ .{ .tab = 81, .who = 7, .host = "a.test" }, .{ .tab = 82, .who = 8, .host = "a.test" } });
    try std.testing.expectError(error.NoBodyPermission, networkRecord(81, true)); // 본문 grant 가 없다
    networkBodySync(&.{ .{ .tab = 81, .who = 17, .host = "a.test" }, .{ .tab = 82, .who = 18, .host = "a.test" } });
    outbox_pending.clearRetainingCapacity();
    try networkRecord(81, true);
    try networkRecord(82, true);
    var buf: [8]Message = undefined;
    var got = recFrames(&buf);
    try std.testing.expectEqual(@as(usize, 1), got.len); // 82 는 브라우저가 생길 때
    try std.testing.expect(got[0].net_record.browser == 81 and got[0].net_record.on and got[0].net_record.session != 0);
    const s81 = got[0].net_record.session;
    try std.testing.expect(networkRecording(81) and networkRecording(82)); // ◉ — 켜 두었다(sidecar 의 답 전에도)
    try networkRecord(81, true); // 이미 — 다시 보내지 않는다
    outbox_pending.clearRetainingCapacity();
    apply(gpa, .{ .browser_created = 82 }, 0);
    got = recFrames(&buf);
    try std.testing.expect(got.len == 1 and got[0].net_record.browser == 82 and got[0].net_record.on);
    // sidecar 가 다시 떠 81 의 브라우저가 새로 만들어진다 — 새 세션으로 다시.
    outbox_pending.clearRetainingCapacity();
    apply(gpa, .{ .browser_created = 81 }, 0);
    got = recFrames(&buf);
    try std.testing.expect(got.len == 1 and got[0].net_record.on and got[0].net_record.session != s81);
    // 쏟아짐 밸브 — ◉ 이 사라진다(옛 세션의 알림은 무시).
    apply(gpa, .{ .net_record_state = .{ .browser = 81, .session = s81, .status = .paused } }, 0);
    try std.testing.expect(networkRecording(81));
    apply(gpa, .{ .net_record_state = .{ .browser = 81, .session = got[0].net_record.session, .status = .paused } }, 0);
    try std.testing.expect(!networkRecording(81));
    // 끄기.
    outbox_pending.clearRetainingCapacity();
    try networkRecord(81, false);
    got = recFrames(&buf);
    try std.testing.expect(got.len == 1 and !got[0].net_record.on);
    try std.testing.expect(!networkRecording(81));
    // 82: 본문 grant 가 사라지면 끈다.
    outbox_pending.clearRetainingCapacity();
    networkBodySync(&.{});
    got = recFrames(&buf);
    try std.testing.expect(got.len == 1 and got[0].net_record.browser == 82 and !got[0].net_record.on);
    try std.testing.expect(!networkRecording(82));
    // 다시 켠 뒤 네트워크 grant 가 사라지면 기록도 끈다.
    networkBodySync(&.{.{ .tab = 82, .who = 19, .host = "a.test" }});
    try networkRecord(82, true);
    outbox_pending.clearRetainingCapacity();
    networkSync(&.{.{ .tab = 81, .who = 7, .host = "a.test" }});
    try std.testing.expect(!networkRecording(82));
    var all: [8]Message = undefined;
    const n = sentFrames(&all);
    var saw_off = false;
    for (all[0..n]) |m| if (m == .net_record and m.net_record.browser == 82 and !m.net_record.on) {
        saw_off = true;
    };
    try std.testing.expect(saw_off);
}

test "W9d②: 본문 frame 은 이 탭에 매긴 세션까지만 받는다(앞선 세션의 끝은 받는다), 설정을 끄면 받은 본문을 지운다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{83});
    networkSync(&.{.{ .tab = 83, .who = 7, .birth = true, .any_host = true }});
    networkBodySync(&.{.{ .tab = 83, .who = 17, .birth = true, .any_host = true }});
    try networkRecord(83, true);
    const session = surfaces.getPtr(83).?.rec_session;
    apply(gpa, .{ .url_changed = .{ .browser = 83, .url = "https://a.test/" } }, 0);
    apply(gpa, .{ .net_begin = .{ .browser = 83, .request = 1, .flags2 = .{ .body_expected = true }, .url = "https://a.test/j", .host = "a.test", .site = "a.test" } }, 0);
    apply(gpa, .{ .net_begin = .{ .browser = 83, .request = 2, .flags2 = .{ .body_expected = true }, .url = "https://a.test/k", .host = "a.test", .site = "a.test" } }, 0);
    // 앞으로 매길 세션(아직 없는)의 frame 은 버린다.
    apply(gpa, .{ .net_body_data = .{ .browser = 83, .session = session + 5, .request = 1, .offset = 0, .bytes = "evil" } }, 0);
    try std.testing.expectEqual(@as(usize, 0), surfaces.getPtr(83).?.network.body_bytes);
    apply(gpa, .{ .net_body_data = .{ .browser = 83, .session = session, .request = 1, .offset = 0, .bytes = "{}" } }, 0);
    apply(gpa, .{ .net_body_end = .{ .browser = 83, .session = session, .request = 1, .state = .captured, .size = 2 } }, 0);
    try std.testing.expectEqual(@as(usize, 2), net_budget.body_bytes);
    // 끈 뒤에 오는 옛 세션의 끝도 기다리던 기록의 상태를 정한다.
    try networkRecord(83, false);
    apply(gpa, .{ .net_body_end = .{ .browser = 83, .session = session, .request = 2, .state = .recording_stopped } }, 0);
    const d = try networkDetail(gpa, 83, .{ .who = 7, .body_who = 17, .body_any_host = true }, 2, .{});
    defer gpa.free(d);
    try std.testing.expect(std.mem.indexOf(u8, d, "\"body_state\":\"recording_stopped\"") != null);
    // 설정을 끄면 받은 본문을 지운다.
    setNetworkFull(false);
    try std.testing.expectEqual(@as(usize, 0), net_budget.body_bytes);
    const d2 = try networkDetail(gpa, 83, .{ .who = 7, .body_who = 17, .body_any_host = true }, 1, .{});
    defer gpa.free(d2);
    try std.testing.expect(std.mem.indexOf(u8, d2, "\"body_state\":\"discarded\"") != null);
}

// ── W9d② 적대 리뷰 1 회차 재현(그 리뷰의 repro — 고치기 전에는 모두 실패했다) ──────────────────────────────────────────────
//
// 이 시험들이 증명하는 것: 본문을 지운 뒤(마지막 본문 grant 의 철회·설정 끔)에는 이미 관·sidecar 의 줄에 있던 본문 frame 이 들어앉지 않는다
// (지울 때 기다리던 것은 `discarded` 로 끝나고 그때까지의 세션 frame 은 받지 않는다 — LOW-2). 설정을 끄면 기록은 새 세션으로 이어 간다.
// 설정이 꺼진 동안 적은 응답의 본문은 설정을 다시 켜도 꺼졌을 때의 투영으로만 보인다(MED-1 — 적을 때 찍는다). 앱 본문 상한(32 MiB)은 탭과
// 무관하게 가장 먼저 받은 본문부터 낸다. 왜 중요한가 — 「끄고 지운다」 고 한 뒤에 사용자의 개인 자료가 maru 메모리에 남거나, 설정을 끈
// 동안 덮이지 않는 호스트에서 들어온 본문이 설정을 켜자 읽히면 사용자의 결정이 지켜지지 않은 것이다.

test "W9d② 적대 리뷰 1 회차 재현 C2: 마지막 본문 grant 를 철회한 뒤에 오는 본문 frame 은 받지 않는다 — 기다리던 기록은 discarded, 예산 0" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{84});
    networkSync(&.{.{ .tab = 84, .who = 7, .host = "a.test" }});
    networkBodySync(&.{.{ .tab = 84, .who = 17, .host = "a.test" }});
    try networkRecord(84, true);
    const session = surfaces.getPtr(84).?.rec_session;
    apply(gpa, .{ .url_changed = .{ .browser = 84, .url = "https://a.test/" } }, 0);
    apply(gpa, .{ .net_begin = .{ .browser = 84, .request = 1, .flags2 = .{ .body_expected = true }, .url = "https://a.test/me.json", .host = "a.test", .site = "a.test" } }, 0);
    // 사용자가 마지막 본문 grant 를 철회한다 — 기록을 끄고 지운다.
    networkBodySync(&.{});
    try std.testing.expectEqual(@as(usize, 0), net_budget.body_bytes);
    try std.testing.expectEqual(net_ring.BodyState.discarded, surfaces.getPtr(84).?.network.entries.atPtr(0).body_state);
    // sidecar 가 이미 받아 둔(또는 net_record off 를 처리하기 전에 받은) 본문의 frame 이 이제 온다.
    apply(gpa, .{ .net_body_data = .{ .browser = 84, .session = session, .request = 1, .offset = 0, .bytes = "{\"mail\":\"PRIVATE\"}" } }, 0);
    apply(gpa, .{ .net_body_end = .{ .browser = 84, .session = session, .request = 1, .state = .captured, .size = 18 } }, 0);
    const e = surfaces.getPtr(84).?.network.entries.atPtr(0);
    try std.testing.expectEqual(net_ring.BodyState.discarded, e.body_state);
    try std.testing.expectEqual(@as(usize, 0), net_budget.body_bytes);
    // 다시 허락하고 켜면 새 세션의 본문은 받는다.
    networkBodySync(&.{.{ .tab = 84, .who = 19, .host = "a.test" }});
    try networkRecord(84, true);
    const s2 = surfaces.getPtr(84).?.rec_session;
    try std.testing.expect(s2 > session);
    apply(gpa, .{ .net_begin = .{ .browser = 84, .request = 2, .flags2 = .{ .body_expected = true }, .url = "https://a.test/me2.json", .host = "a.test", .site = "a.test" } }, 0);
    apply(gpa, .{ .net_body_data = .{ .browser = 84, .session = s2, .request = 2, .offset = 0, .bytes = "{}" } }, 0);
    apply(gpa, .{ .net_body_end = .{ .browser = 84, .session = s2, .request = 2, .state = .captured, .size = 2 } }, 0);
    try std.testing.expectEqual(@as(usize, 2), net_budget.body_bytes);
}

test "W9d② 적대 리뷰 1 회차 재현 C2b: 설정을 끄면 본문을 지우고 기록은 새 세션으로 — 켜진 동안의 세션 frame 은 지운 뒤 받지 않아 설정을 다시 켜도 captured 가 없다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{85});
    networkSync(&.{.{ .tab = 85, .who = 7, .birth = true, .any_host = true }});
    networkBodySync(&.{.{ .tab = 85, .who = 17, .birth = true, .any_host = true }});
    try networkRecord(85, true);
    const session = surfaces.getPtr(85).?.rec_session;
    apply(gpa, .{ .url_changed = .{ .browser = 85, .url = "https://a.test/" } }, 0);
    apply(gpa, .{ .net_begin = .{ .browser = 85, .request = 1, .flags2 = .{ .body_expected = true }, .url = "https://other.test/x.json", .host = "other.test", .site = "a.test", .resource_type = 13 } }, 0);
    apply(gpa, .{ .net_response = .{ .browser = 85, .request = 1, .status = 200, .mime = "application/json" } }, 0);
    outbox_pending.clearRetainingCapacity();
    setNetworkFull(false);
    // 기록은 이어 간다 — 새 세션으로 sidecar 에 다시 알린다.
    var buf: [8]Message = undefined;
    const got = recFrames(&buf);
    try std.testing.expect(got.len == 1 and got[0].net_record.on and got[0].net_record.session > session);
    try std.testing.expect(networkRecording(85));
    apply(gpa, .{ .net_body_data = .{ .browser = 85, .session = session, .request = 1, .offset = 0, .bytes = "{\"o\":1}" } }, 0);
    apply(gpa, .{ .net_body_end = .{ .browser = 85, .session = session, .request = 1, .state = .captured, .size = 7 } }, 0);
    // 지운 뒤, sidecar 가 새 세션을 받기 전에 시작한 요청 — 옛 세션의 후보라 그 본문·끝은 옛 세션으로 온다(켜진 동안의 판으로 받은 것): 받지
    // 않고, 끝은 그 기록을 `discarded` 로 끝낸다(영영 pending 이 아니게).
    apply(gpa, .{ .net_begin = .{ .browser = 85, .request = 2, .flags2 = .{ .body_expected = true }, .url = "https://other.test/y.json", .host = "other.test", .site = "a.test", .resource_type = 13 } }, 0);
    apply(gpa, .{ .net_response = .{ .browser = 85, .request = 2, .status = 200, .mime = "application/json" } }, 0);
    apply(gpa, .{ .net_body_data = .{ .browser = 85, .session = session, .request = 2, .offset = 0, .bytes = "{\"o\":2}" } }, 0);
    try std.testing.expectEqual(@as(usize, 0), net_budget.body_bytes);
    apply(gpa, .{ .net_body_end = .{ .browser = 85, .session = session, .request = 2, .state = .captured, .size = 7 } }, 0);
    try std.testing.expectEqual(net_ring.BodyState.discarded, surfaces.getPtr(85).?.network.entries.atPtr(1).body_state);
    // 새 세션의 본문은 받는다(덮이는 호스트의 것).
    const s_new = surfaces.getPtr(85).?.rec_session;
    apply(gpa, .{ .net_begin = .{ .browser = 85, .request = 3, .flags2 = .{ .body_expected = true }, .url = "https://a.test/z.json", .host = "a.test", .site = "a.test", .resource_type = 13 } }, 0);
    apply(gpa, .{ .net_body_data = .{ .browser = 85, .session = s_new, .request = 3, .offset = 0, .bytes = "{}" } }, 0);
    apply(gpa, .{ .net_body_end = .{ .browser = 85, .session = s_new, .request = 3, .state = .captured, .size = 2 } }, 0);
    try std.testing.expectEqual(net_ring.BodyState.captured, surfaces.getPtr(85).?.network.entries.atPtr(2).body_state);
    setNetworkFull(true);
    const d = try networkDetail(gpa, 85, .{ .who = 7, .body_who = 17, .body_any_host = true }, 1, .{ .want = true });
    defer gpa.free(d);
    try std.testing.expect(std.mem.indexOf(u8, d, "\"body_state\":\"captured\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, d, "\"body_state\":\"discarded\"") != null);
    try std.testing.expectEqual(@as(usize, 2), net_budget.body_bytes); // 새 세션의 것만
}

test "W9d② 적대 리뷰 1 회차: 쏟아짐 밸브로 멈춘 기록은 설정을 꺼 본문을 지워도 다시 켜지지 않는다 — 지운 때의 세션 frame 은 받지 않는다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{87});
    networkSync(&.{.{ .tab = 87, .who = 7, .birth = true, .any_host = true }});
    networkBodySync(&.{.{ .tab = 87, .who = 17, .birth = true, .any_host = true }});
    try networkRecord(87, true);
    const session = surfaces.getPtr(87).?.rec_session;
    apply(gpa, .{ .net_record_state = .{ .browser = 87, .session = session, .status = .paused } }, 0);
    try std.testing.expect(!networkRecording(87));
    outbox_pending.clearRetainingCapacity();
    setNetworkFull(false);
    var buf: [8]Message = undefined;
    try std.testing.expectEqual(@as(usize, 0), recFrames(&buf).len); // 몰래 다시 켜지 않는다
    try std.testing.expect(!networkRecording(87));
    apply(gpa, .{ .net_begin = .{ .browser = 87, .request = 1, .flags2 = .{ .body_expected = true }, .url = "https://a.test/x.json", .host = "a.test", .site = "a.test", .resource_type = 13 } }, 0);
    apply(gpa, .{ .net_body_data = .{ .browser = 87, .session = session, .request = 1, .offset = 0, .bytes = "{}" } }, 0);
    try std.testing.expectEqual(@as(usize, 0), net_budget.body_bytes);
    // 에이전트가 다시 켜면 새 세션.
    try networkRecord(87, true);
    try std.testing.expect(surfaces.getPtr(87).?.rec_session > session);
}

test "W9d② 적대 리뷰 1 회차 재현 RV1-maru: 설정이 꺼진 동안 적은 응답(덜어 낸 응답)의 본문은 설정을 다시 켜도 덮이지 않는 호스트면 읽히지 않는다 — 덮이는 호스트의 것은 읽힌다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{86});
    networkSync(&.{.{ .tab = 86, .who = 7, .birth = true, .any_host = true }});
    networkBodySync(&.{.{ .tab = 86, .who = 17, .birth = true, .any_host = true }});
    try networkRecord(86, true);
    setNetworkFull(false);
    // 설정을 끈 뒤의 세션(꺼진 동안의 본문은 이 세션으로 온다).
    const session = surfaces.getPtr(86).?.rec_session;
    apply(gpa, .{ .url_changed = .{ .browser = 86, .url = "http://127.0.0.1/rv/offredir" } }, 0);
    // 덮이는 첫 홉 → 덮이지 않는 마지막 호스트(sidecar 는 덮이지 않는 응답의 헤더를 덜어 낸다 — 본문이 경쟁으로 빠져나왔다고 친다).
    apply(gpa, .{ .net_begin = .{ .browser = 86, .request = 1, .flags2 = .{ .body_expected = true }, .url = "http://127.0.0.1/rv/redir?0", .host = "127.0.0.1", .site = "127.0.0.1", .resource_type = 13 } }, 0);
    apply(gpa, .{ .net_redirect = .{ .browser = 86, .request = 1, .status = 302, .url = "http://localhost/rv/secret.json?0", .host = "localhost" } }, 0);
    apply(gpa, .{ .net_response = .{ .browser = 86, .request = 1, .status = 200, .mime = "application/json", .flags = .{ .stripped = true } } }, 0);
    apply(gpa, .{ .net_end = .{ .browser = 86, .request = 1, .received = 38 } }, 0);
    const leaked = "{\"uncovered\":\"SECRET-FROM-LOCALHOST\"}";
    apply(gpa, .{ .net_body_data = .{ .browser = 86, .session = session, .request = 1, .offset = 0, .bytes = leaked } }, 0);
    apply(gpa, .{ .net_body_end = .{ .browser = 86, .session = session, .request = 1, .state = .captured, .size = leaked.len } }, 0);
    // 덮이는 호스트(127.0.0.1)의 제 응답 — 꺼진 동안 적었어도 읽힌다.
    const own = "{\"own\":\"COVERED-OK\"}";
    apply(gpa, .{ .net_begin = .{ .browser = 86, .request = 2, .flags2 = .{ .body_expected = true }, .url = "http://127.0.0.1/own.json", .host = "127.0.0.1", .site = "127.0.0.1", .resource_type = 13 } }, 0);
    apply(gpa, .{ .net_response = .{ .browser = 86, .request = 2, .status = 200, .mime = "application/json", .flags = .{ .stripped = true } } }, 0);
    apply(gpa, .{ .net_end = .{ .browser = 86, .request = 2, .received = own.len } }, 0);
    apply(gpa, .{ .net_body_data = .{ .browser = 86, .session = session, .request = 2, .offset = 0, .bytes = own } }, 0);
    apply(gpa, .{ .net_body_end = .{ .browser = 86, .session = session, .request = 2, .state = .captured, .size = own.len } }, 0);
    {
        // 꺼진 동안은 투영이 가린다.
        const off = try networkDetail(gpa, 86, .{ .who = 7, .body_who = 17, .body_any_host = true }, 1, .{ .want = true });
        defer gpa.free(off);
        try std.testing.expect(std.mem.indexOf(u8, off, "SECRET-FROM-LOCALHOST") == null);
    }
    setNetworkFull(true);
    const d = try networkDetail(gpa, 86, .{ .who = 7, .body_who = 17, .body_any_host = true }, 1, .{ .want = true });
    defer gpa.free(d);
    try std.testing.expect(std.mem.indexOf(u8, d, "SECRET-FROM-LOCALHOST") == null);
    const d2 = try networkDetail(gpa, 86, .{ .who = 7, .body_who = 17, .body_any_host = true }, 2, .{ .want = true });
    defer gpa.free(d2);
    try std.testing.expect(std.mem.indexOf(u8, d2, "COVERED-OK") != null);
}

test "W9d② 적대 리뷰 1 회차: 앱 본문 상한(32 MiB) — 다른 탭 넷이 8 MiB 씩 채워도 다섯째 탭의 본문은 들어간다(2 회차: 본문을 가장 많이 쥔 탭부터 낸다)" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    const tabs = [_]u64{ 91, 92, 93, 94, 95 };
    try testSurfaces(gpa, &tabs);
    var ng: [tabs.len]NetworkGrant = undefined;
    var bg: [tabs.len]NetworkGrant = undefined;
    for (tabs, 0..) |t, i| {
        ng[i] = .{ .tab = t, .who = 100 + t, .birth = true, .any_host = true };
        bg[i] = .{ .tab = t, .who = 200 + t, .birth = true, .any_host = true };
    }
    networkSync(&ng);
    networkBodySync(&bg);
    const piece = try gpa.alloc(u8, ws.message.net_body_chunk_bytes);
    defer gpa.free(piece);
    @memset(piece, 'b');
    const per_body = 1024 * 1024 - ws.message.net_body_chunk_bytes; // 하나 1 MiB 를 넘지 않게
    const pieces = per_body / piece.len;
    var req: u64 = 1;
    for (tabs) |t| {
        try networkRecord(t, true);
        const session = surfaces.getPtr(t).?.rec_session;
        apply(gpa, .{ .url_changed = .{ .browser = t, .url = "https://a.test/" } }, 0);
        // 탭마다 8 개(탭 상한 8 MiB 를 거의 채운다).
        for (0..8) |_| {
            apply(gpa, .{ .net_begin = .{ .browser = t, .request = req, .flags2 = .{ .body_expected = true }, .url = "https://a.test/big", .host = "a.test", .site = "a.test" } }, 0);
            for (0..pieces) |k| apply(gpa, .{ .net_body_data = .{ .browser = t, .session = session, .request = req, .offset = @intCast(k * piece.len), .bytes = piece } }, 0);
            apply(gpa, .{ .net_body_end = .{ .browser = t, .session = session, .request = req, .state = .captured, .size = @intCast(pieces * piece.len) } }, 0);
            req += 1;
        }
        try std.testing.expect(net_budget.body_bytes <= net_budget.body_cap);
    }
    // 다섯째 탭의 본문은 들어갔다. 처음 버린 것은 가장 많이 쥔 탭들(91–94, 같다) 중 가장 먼저 받은 것(91 의 첫 본문), 그 뒤로는 그때 가장 많이
    // 쥔 탭의 것 — 다섯째 탭도 일곱을 쥐었을 때 제 첫 본문을 버렸다. 어느 탭도 비지 않는다(탭마다 여섯 넘게 남는다 — 32 MiB 에 1 MiB 남짓 서른둘).
    const last = surfaces.getPtr(95).?.network.entries.atPtr(7);
    try std.testing.expectEqual(net_ring.BodyState.captured, last.body_state);
    try std.testing.expectEqual(net_ring.BodyState.evicted, surfaces.getPtr(95).?.network.entries.atPtr(0).body_state);
    try std.testing.expectEqual(net_ring.BodyState.captured, surfaces.getPtr(95).?.network.entries.atPtr(1).body_state);
    try std.testing.expectEqual(net_ring.BodyState.evicted, surfaces.getPtr(91).?.network.entries.atPtr(0).body_state);
    try std.testing.expectEqual(net_ring.BodyState.captured, surfaces.getPtr(94).?.network.entries.atPtr(7).body_state);
    for (tabs) |t| try std.testing.expect(surfaces.getPtr(t).?.network.body_bytes >= 6 * pieces * piece.len);
}

// 이 시험이 증명하는 것(W9d② 적대 리뷰 2 회차 — 작성자 선택): 앱 본문 상한은 본문을 가장 많이 쥔 탭의 가장 먼저 받은 본문부터 낸다 — 바쁜 탭이
// 제 본문을 버리고, 사용자 탭이 먼저 받은 본문은 남는다(1 회차의 「탭과 무관하게 가장 먼저 받은 것부터」 는 그것부터 버렸다). 받지 않을 조각
// (이어지지 않는 오프셋·기다리지 않는 번호)은 아무 탭의 본문도 버리지 않는다(전에는 오프셋을 보기 전에 버렸다). 왜 중요한가 — 쏟아지는 페이지
// 하나가 에이전트가 읽으려던 다른 탭의 응답을 밀어내면, 에이전트는 그 탭의 본문을 `evicted` 로만 본다.
test "W9d② 적대 리뷰 2 회차: 앱 본문 상한은 본문을 가장 많이 쥔 탭부터 — 바쁜 탭은 제 본문을 먼저 버리고 사용자 탭의 먼저 받은 본문은 남는다, 받지 않을 조각은 아무것도 버리지 않는다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    net_budget.body_cap = 64 * 1024;
    defer net_budget.body_cap = net_ring.global_body_cap_bytes;
    const user: u64 = 96;
    const busy: u64 = 97;
    const third: u64 = 98;
    const tabs = [_]u64{ user, busy, third };
    try testSurfaces(gpa, &tabs);
    var ng: [tabs.len]NetworkGrant = undefined;
    var bg: [tabs.len]NetworkGrant = undefined;
    for (tabs, 0..) |t, i| {
        ng[i] = .{ .tab = t, .who = 100 + t, .birth = true, .any_host = true };
        bg[i] = .{ .tab = t, .who = 200 + t, .birth = true, .any_host = true };
    }
    networkSync(&ng);
    networkBodySync(&bg);
    for (tabs) |t| {
        try networkRecord(t, true);
        apply(gpa, .{ .url_changed = .{ .browser = t, .url = "https://a.test/" } }, 0);
    }
    var piece: [8 * 1024]u8 = undefined;
    @memset(&piece, 'p');
    const Feed = struct {
        fn body(g: std.mem.Allocator, tab: u64, request: u64, bytes: []const u8) void {
            const session = surfaces.getPtr(tab).?.rec_session;
            apply(g, .{ .net_begin = .{ .browser = tab, .request = request, .flags2 = .{ .body_expected = true }, .url = "https://a.test/b", .host = "a.test", .site = "a.test" } }, 0);
            apply(g, .{ .net_body_data = .{ .browser = tab, .session = session, .request = request, .offset = 0, .bytes = bytes } }, 0);
            apply(g, .{ .net_body_end = .{ .browser = tab, .session = session, .request = request, .state = .captured, .size = @intCast(bytes.len) } }, 0);
        }
        fn st(tab: u64, k: usize) net_ring.BodyState {
            return surfaces.getPtr(tab).?.network.entries.atPtr(k).body_state;
        }
    };
    // 사용자 탭이 먼저 둘(가장 먼저 받았다), 바쁜 탭이 열 — 상한(64 KiB)에 여덟만 든다.
    Feed.body(gpa, user, 1, &piece);
    Feed.body(gpa, user, 2, &piece);
    for (0..10) |k| Feed.body(gpa, busy, 10 + k, &piece);
    try std.testing.expectEqual(net_budget.body_cap, net_budget.body_bytes);
    try std.testing.expectEqual(net_ring.BodyState.captured, Feed.st(user, 0));
    try std.testing.expectEqual(net_ring.BodyState.captured, Feed.st(user, 1));
    for (0..4) |k| try std.testing.expectEqual(net_ring.BodyState.evicted, Feed.st(busy, k));
    for (4..10) |k| try std.testing.expectEqual(net_ring.BodyState.captured, Feed.st(busy, k));
    // 받지 않을 조각 — 기다리는 기록의 이어지지 않는 오프셋, 기다리지 않는 번호: 꽉 찬 상한에서도 아무 본문도 버리지 않는다.
    const s3 = surfaces.getPtr(third).?.rec_session;
    apply(gpa, .{ .net_begin = .{ .browser = third, .request = 30, .flags2 = .{ .body_expected = true }, .url = "https://a.test/c", .host = "a.test", .site = "a.test" } }, 0);
    apply(gpa, .{ .net_body_data = .{ .browser = third, .session = s3, .request = 30, .offset = 5, .bytes = &piece } }, 0);
    apply(gpa, .{ .net_body_data = .{ .browser = third, .session = s3, .request = 31, .offset = 0, .bytes = &piece } }, 0);
    try std.testing.expectEqual(net_budget.body_cap, net_budget.body_bytes);
    try std.testing.expectEqual(net_ring.BodyState.captured, Feed.st(busy, 4));
    try std.testing.expectEqual(net_ring.BodyState.unavailable, Feed.st(third, 0));
    // 셋째 탭의 본문 — 가장 많이 쥔 바쁜 탭의 가장 먼저 받은 것을 버린다(사용자 탭의 것이 더 먼저 받았어도).
    Feed.body(gpa, third, 32, &piece);
    try std.testing.expectEqual(net_ring.BodyState.captured, Feed.st(third, 1));
    try std.testing.expectEqual(net_ring.BodyState.evicted, Feed.st(busy, 4));
    try std.testing.expectEqual(net_ring.BodyState.captured, Feed.st(user, 0));
    try std.testing.expectEqual(net_ring.BodyState.captured, Feed.st(user, 1));
    // 바쁜 탭(40 KiB)이 사용자 탭(16 KiB)·셋째 탭(8 KiB)보다 많이 쥔 동안은 바쁜 탭이 계속 낸다.
    Feed.body(gpa, third, 33, &piece);
    try std.testing.expectEqual(net_ring.BodyState.evicted, Feed.st(busy, 5));
    try std.testing.expectEqual(net_ring.BodyState.captured, Feed.st(user, 0));
    Feed.body(gpa, third, 34, &piece); // 바쁜 탭 32 KiB → 24 KiB, 셋째 탭 24 KiB
    try std.testing.expectEqual(net_ring.BodyState.evicted, Feed.st(busy, 6));
    // 같이 쥐면(바쁜 탭·셋째 탭 24 KiB) 더 먼저 받은 본문의 탭(바쁜 탭)부터 — 셋째 탭의 첫 본문은 남는다.
    Feed.body(gpa, third, 35, &piece);
    try std.testing.expectEqual(net_ring.BodyState.evicted, Feed.st(busy, 7));
    try std.testing.expectEqual(net_ring.BodyState.captured, Feed.st(third, 1));
    try std.testing.expectEqual(net_ring.BodyState.captured, Feed.st(user, 0));
}

// W9d② 적대 리뷰 3 회차 재현 F1: 쏟아짐 밸브로 멈춘 기록(「에이전트가 다시 켜야 한다」)이 브라우저가 다시 만들어지면(sidecar 재시작·창 닫힌 페이지
// 되살리기) 묻지 않고 새 세션으로 다시 켜진다 — 설정 끔의 길은 막았지만(1 회차 시험) browser_created 의 길은 `rec_status` 를 보지 않는다.
test "W9d② 적대 리뷰 3 회차 재현 F1: 쏟아짐 밸브로 멈춘 기록은 브라우저가 다시 만들어져도 다시 켜지지 않는다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{88});
    networkSync(&.{.{ .tab = 88, .who = 7, .birth = true, .any_host = true }});
    networkBodySync(&.{.{ .tab = 88, .who = 17, .birth = true, .any_host = true }});
    try networkRecord(88, true);
    const session = surfaces.getPtr(88).?.rec_session;
    apply(gpa, .{ .net_record_state = .{ .browser = 88, .session = session, .status = .paused } }, 0);
    try std.testing.expect(!networkRecording(88));
    outbox_pending.clearRetainingCapacity();
    apply(gpa, .{ .browser_created = 88 }, 0);
    var buf: [8]Message = undefined;
    try std.testing.expectEqual(@as(usize, 0), recFrames(&buf).len);
    try std.testing.expect(!networkRecording(88));
}

// W9d② 적대 리뷰 3 회차 재현 B2: sidecar 가 죽고 다시 뜨지 않으면(예산을 다 써 `crashed_repeatedly`) 받던 본문은 `pending` 으로 남아 바이트를
// 쥐고, ◉ 와 `recording` 은 켜진 채다 — 끝내는 것은 다음 `browser_created`(abandonLive) 뿐이다.
test "W9d② 적대 리뷰 3 회차 재현 B2: sidecar 가 죽어 다시 뜨지 않으면 받던 본문은 끝나고 기록 표시는 꺼진다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{89});
    networkSync(&.{.{ .tab = 89, .who = 7, .birth = true, .any_host = true }});
    networkBodySync(&.{.{ .tab = 89, .who = 17, .birth = true, .any_host = true }});
    try networkRecord(89, true);
    const session = surfaces.getPtr(89).?.rec_session;
    apply(gpa, .{ .net_record_state = .{ .browser = 89, .session = session, .status = .on } }, 0);
    apply(gpa, .{ .net_begin = .{ .browser = 89, .request = 1, .flags2 = .{ .body_expected = true }, .url = "https://a.test/x.json", .host = "a.test", .site = "a.test", .resource_type = 13 } }, 0);
    apply(gpa, .{ .net_body_data = .{ .browser = 89, .session = session, .request = 1, .offset = 0, .bytes = "{\"a\"" } }, 0);
    try std.testing.expect(net_budget.body_bytes > 0);
    forgetSidecar(gpa);
    fail(.crashed_repeatedly);
    try std.testing.expect(!networkRecording(89));
    try std.testing.expectEqual(@as(usize, 0), net_budget.body_bytes);
}

// 이 시험이 증명하는 것(W9d② 적대 리뷰 3 회차): 앱 본문 상한의 버리기가 링을 다시 훑지 않고 한 링 안에서 이어 버려도 고르는 차례는 그대로다 —
// 큰 조각 하나가 작은 본문 여럿을 버릴 때 본문을 가장 많이 쥔 탭(같으면 더 먼저 받은 본문의 탭)이 번갈아 버린다. 왜 중요한가 — 차례가 바뀌면
// 바쁜 탭이 아니라 다른 탭의 본문이 사라진다(2 회차의 약속).
test "W9d② 적대 리뷰 3 회차: 앱 본문 상한이 작은 본문 여럿을 버릴 때도 차례는 「가장 많이 쥔 탭, 같으면 더 먼저 받은 본문」 — 두 탭을 번갈아" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    net_budget.body_cap = 64 * 1024;
    defer net_budget.body_cap = net_ring.global_body_cap_bytes;
    const a: u64 = 101;
    const b: u64 = 102;
    const c: u64 = 103;
    const tabs = [_]u64{ a, b, c };
    try testSurfaces(gpa, &tabs);
    var ng: [tabs.len]NetworkGrant = undefined;
    var bg: [tabs.len]NetworkGrant = undefined;
    for (tabs, 0..) |t, i| {
        ng[i] = .{ .tab = t, .who = 100 + t, .birth = true, .any_host = true };
        bg[i] = .{ .tab = t, .who = 200 + t, .birth = true, .any_host = true };
    }
    networkSync(&ng);
    networkBodySync(&bg);
    for (tabs) |t| {
        try networkRecord(t, true);
        apply(gpa, .{ .url_changed = .{ .browser = t, .url = "https://a.test/" } }, 0);
    }
    var piece: [16 * 1024]u8 = undefined;
    @memset(&piece, 'q');
    const Feed = struct {
        fn begin(g: std.mem.Allocator, tab: u64, request: u64) void {
            apply(g, .{ .net_begin = .{ .browser = tab, .request = request, .flags2 = .{ .body_expected = true }, .url = "https://a.test/b", .host = "a.test", .site = "a.test" } }, 0);
        }
        fn data(g: std.mem.Allocator, tab: u64, request: u64, bytes: []const u8) void {
            apply(g, .{ .net_body_data = .{ .browser = tab, .session = surfaces.getPtr(tab).?.rec_session, .request = request, .offset = 0, .bytes = bytes } }, 0);
        }
        fn body(g: std.mem.Allocator, tab: u64, request: u64, bytes: []const u8) void {
            begin(g, tab, request);
            data(g, tab, request, bytes);
            apply(g, .{ .net_body_end = .{ .browser = tab, .session = surfaces.getPtr(tab).?.rec_session, .request = request, .state = .captured, .size = @intCast(bytes.len) } }, 0);
        }
        fn st(tab: u64, k: usize) net_ring.BodyState {
            return surfaces.getPtr(tab).?.network.entries.atPtr(k).body_state;
        }
    };
    // a: 2 KiB 열여섯(먼저 받았다), b: 4 KiB 여덟 — 둘 다 32 KiB, 상한이 찼다.
    for (0..16) |k| Feed.body(gpa, a, 1 + k, piece[0 .. 2 * 1024]);
    for (0..8) |k| Feed.body(gpa, b, 100 + k, piece[0 .. 4 * 1024]);
    try std.testing.expectEqual(net_budget.body_cap, net_budget.body_bytes);
    // c 의 16 KiB 조각 — 차례: a0(같으면 먼저 받은 것) · b0 · a1 · a2(같으면 먼저) · b1 · a3 로 16 KiB.
    Feed.begin(gpa, c, 200);
    Feed.data(gpa, c, 200, &piece);
    try std.testing.expectEqual(net_budget.body_cap, net_budget.body_bytes);
    for (0..16) |k| try std.testing.expectEqual(if (k < 4) net_ring.BodyState.evicted else net_ring.BodyState.captured, Feed.st(a, k));
    for (0..8) |k| try std.testing.expectEqual(if (k < 2) net_ring.BodyState.evicted else net_ring.BodyState.captured, Feed.st(b, k));
    try std.testing.expectEqual(@as(usize, 24 * 1024), surfaces.getPtr(a).?.network.body_bytes);
    try std.testing.expectEqual(@as(usize, 24 * 1024), surfaces.getPtr(b).?.network.body_bytes);
}

// 이 시험이 증명하는 것(W9d② 적대 리뷰 3 회차 F1·B2 의 짝): 멈춘 기록(쏟아짐 밸브)만 브라우저가 다시 만들어져도 그대로다 — 켜지 못했던 기록
// (`failed` — DevTools 가 떨어졌거나 엔진이 내려갔다)은 새 브라우저에서 새 세션으로 다시 해 본다(엔진을 다시 띄우면 기록도 돌아온다). 왜
// 중요한가 — 멈춤은 에이전트가 정할 일이지만, 엔진의 실패로 꺼진 기록이 엔진이 돌아온 뒤에도 꺼져 있으면 에이전트는 그 탭이 기록 중이라 믿는다.
test "W9d② 적대 리뷰 3 회차: 켜지 못했던 기록(failed)은 브라우저가 다시 만들어지면 새 세션으로 다시 켠다 — 멈춘 것(paused)과 다르다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{104});
    networkSync(&.{.{ .tab = 104, .who = 7, .birth = true, .any_host = true }});
    networkBodySync(&.{.{ .tab = 104, .who = 17, .birth = true, .any_host = true }});
    try networkRecord(104, true);
    const session = surfaces.getPtr(104).?.rec_session;
    apply(gpa, .{ .net_record_state = .{ .browser = 104, .session = session, .status = .failed } }, 0);
    try std.testing.expect(!networkRecording(104));
    outbox_pending.clearRetainingCapacity();
    apply(gpa, .{ .browser_created = 104 }, 0);
    var buf: [8]Message = undefined;
    const frames = recFrames(&buf);
    try std.testing.expectEqual(@as(usize, 1), frames.len);
    try std.testing.expect(frames[0].net_record.on and frames[0].net_record.session > session);
    try std.testing.expect(networkRecording(104));
}

// ── W9d② v20 A(적대 검증 — maru 쪽 L2) ─────────────────────────────────────────────────────────────────────────
// R9(수명): 탭 닫힘은 받던·받은 본문의 바이트를 모두 놓고 늦은 frame 은 붙을 곳이 없다(다른 탭은 그대로), sidecar 를 잃으면 받던 본문은 곧
// detached(꼭 한 번 — 늦은 끝이 덮지 않는다), 다시 뜨면 켠 기록만 새 세션으로(멈춘 것은 그대로, 켜지 못한 것은 다시), 멈춘 기록 뒤에 같은 세션의
// 실패(DevTools 떨어짐)가 와도 다시 켜지지 않는다(멈춤은 에이전트가 풀 일 — 20 회 검증 D2). R8(앱 상한): 꼭 32 MiB 는 그대로, 1 바이트 넘으면 하나만, 받는 중인 바이트만 쥔 탭은 버릴
// 다 받은 본문이 없다.

fn v20Feed(gpa: std.mem.Allocator, tab: u64, request: u64, bytes: []const u8, end: bool) void {
    const session = surfaces.getPtr(tab).?.rec_session;
    apply(gpa, .{ .net_begin = .{ .browser = tab, .request = request, .flags2 = .{ .body_expected = true }, .url = "https://a.test/v20", .host = "a.test", .site = "a.test", .resource_type = 13 } }, 0);
    var off: usize = 0;
    while (off < bytes.len) {
        const k = @min(ws.message.net_body_chunk_bytes, bytes.len - off);
        apply(gpa, .{ .net_body_data = .{ .browser = tab, .session = session, .request = request, .offset = @intCast(off), .bytes = bytes[off..][0..k] } }, 0);
        off += k;
    }
    if (end) apply(gpa, .{ .net_body_end = .{ .browser = tab, .session = session, .request = request, .state = .captured, .size = @intCast(bytes.len) } }, 0);
}

fn v20Pending(tab: u64) usize {
    var n: usize = 0;
    var it = surfaces.getPtr(tab).?.network.entries.iterator();
    while (it.nextPtr()) |e| n += @intFromBool(e.body_state == .pending);
    return n;
}

fn v20Setup(gpa: std.mem.Allocator, tabs: []const u64) !void {
    state = .starting;
    gpa_ref = gpa;
    try testSurfaces(gpa, tabs);
    var ng: [8]NetworkGrant = undefined;
    var bg: [8]NetworkGrant = undefined;
    for (tabs, 0..) |t, i| {
        ng[i] = .{ .tab = t, .who = 100 + t, .birth = true, .any_host = true };
        bg[i] = .{ .tab = t, .who = 200 + t, .birth = true, .any_host = true };
    }
    networkSync(ng[0..tabs.len]);
    networkBodySync(bg[0..tabs.len]);
    for (tabs) |t| {
        try networkRecord(t, true);
        apply(gpa, .{ .url_changed = .{ .browser = t, .url = "https://a.test/" } }, 0);
    }
}

test "W9d② v20 A R9: 탭을 닫으면 받던·받은 본문의 바이트를 모두 놓는다 — 늦은 본문 frame 은 붙을 곳이 없고 다른 탭의 본문은 그대로" {
    const gpa = std.testing.allocator;
    defer testTeardown(gpa);
    try v20Setup(gpa, &.{ 150, 151 });
    v20Feed(gpa, 150, 1, "{\"done\":1}", true);
    v20Feed(gpa, 150, 2, "{\"half", false);
    v20Feed(gpa, 151, 3, "{\"other\":1}", true);
    try std.testing.expectEqual(@as(usize, 10 + 6 + 11), net_budget.body_bytes);
    destroy(gpa, 150);
    try std.testing.expectEqual(@as(usize, 11), net_budget.body_bytes);
    try std.testing.expect(!networkRecording(150));
    // 닫은 탭의 늦은 frame(같은 세션 번호) — 붙을 곳이 없다.
    apply(gpa, .{ .net_body_data = .{ .browser = 150, .session = 1, .request = 2, .offset = 6, .bytes = "\":1}" } }, 0);
    apply(gpa, .{ .net_body_end = .{ .browser = 150, .session = 1, .request = 2, .state = .captured, .size = 10 } }, 0);
    try std.testing.expectEqual(@as(usize, 11), net_budget.body_bytes);
    try std.testing.expectEqual(net_ring.BodyState.captured, surfaces.getPtr(151).?.network.entries.atPtr(0).body_state);
    try std.testing.expect(networkRecording(151)); // 대조
}

test "W9d② v20 A R9: sidecar 를 잃으면 받던 본문은 곧 detached(늦은 끝이 덮지 않는다), 다시 뜨면 켠 기록만 새 세션으로 — 멈춘 것은 그대로, 켜지 못한 것은 다시" {
    const gpa = std.testing.allocator;
    defer testTeardown(gpa);
    const on: u64 = 152;
    const paused: u64 = 153;
    const failed_tab: u64 = 154;
    try v20Setup(gpa, &.{ on, paused, failed_tab });
    const s_on = surfaces.getPtr(on).?.rec_session;
    apply(gpa, .{ .net_record_state = .{ .browser = on, .session = s_on, .status = .on } }, 0);
    apply(gpa, .{ .net_record_state = .{ .browser = paused, .session = surfaces.getPtr(paused).?.rec_session, .status = .paused } }, 0);
    apply(gpa, .{ .net_record_state = .{ .browser = failed_tab, .session = surfaces.getPtr(failed_tab).?.rec_session, .status = .failed } }, 0);
    v20Feed(gpa, on, 1, "{\"kept\":1}", true);
    v20Feed(gpa, on, 2, "{\"half", false);
    try std.testing.expect(networkRecording(on) and !networkRecording(paused) and !networkRecording(failed_tab));
    forgetSidecar(gpa);
    try std.testing.expectEqual(@as(usize, 0), v20Pending(on));
    try std.testing.expectEqual(net_ring.BodyState.detached, surfaces.getPtr(on).?.network.entries.atPtr(1).body_state);
    try std.testing.expectEqual(net_ring.BodyState.captured, surfaces.getPtr(on).?.network.entries.atPtr(0).body_state);
    try std.testing.expectEqual(@as(usize, 10), net_budget.body_bytes);
    // 옛 sidecar 의 늦은 끝(관에 남은 것) — 이미 끝났다.
    apply(gpa, .{ .net_body_end = .{ .browser = on, .session = s_on, .request = 2, .state = .captured, .size = 6 } }, 0);
    try std.testing.expectEqual(net_ring.BodyState.detached, surfaces.getPtr(on).?.network.entries.atPtr(1).body_state);
    // 다시 떴다 — 브라우저가 다시 만들어진다.
    outbox_pending.clearRetainingCapacity();
    for ([_]u64{ on, paused, failed_tab }) |t| apply(gpa, .{ .browser_created = t }, 0);
    var buf: [8]Message = undefined;
    const frames = recFrames(&buf);
    var on_again = false;
    var failed_again = false;
    for (frames) |m| {
        try std.testing.expect(m.net_record.browser != paused); // 멈춘 기록은 묻지 않고 켜지 않는다
        if (m.net_record.browser == on) on_again = m.net_record.on and m.net_record.session > s_on;
        if (m.net_record.browser == failed_tab) failed_again = m.net_record.on;
    }
    try std.testing.expect(on_again and failed_again);
    try std.testing.expect(networkRecording(on) and networkRecording(failed_tab) and !networkRecording(paused));
    // 새 세션의 본문은 받는다(대조).
    v20Feed(gpa, on, 7, "{}", true);
    try std.testing.expectEqual(@as(usize, 12), net_budget.body_bytes);
}

test "W9d② v20 A R9: 쏟아짐 밸브로 멈춘 기록 뒤에 같은 세션의 실패(DevTools 떨어짐 — sidecar 의 onDetached)가 와도, 브라우저가 다시 만들어질 때 묻지 않고 다시 켜지지 않는다 — 멈춤은 에이전트가 풀 일" {
    const gpa = std.testing.allocator;
    defer testTeardown(gpa);
    try v20Setup(gpa, &.{155});
    const session = surfaces.getPtr(155).?.rec_session;
    apply(gpa, .{ .net_record_state = .{ .browser = 155, .session = session, .status = .paused } }, 0);
    try std.testing.expect(!networkRecording(155));
    // sidecar 표는 멈춘 탭의 세션을 그대로 두므로(paused — 세션은 그대로) 그 뒤 DevTools 가 떨어지면 같은 세션으로 failed 를 보낸다.
    apply(gpa, .{ .net_record_state = .{ .browser = 155, .session = session, .status = .failed } }, 0);
    try std.testing.expect(!networkRecording(155));
    outbox_pending.clearRetainingCapacity();
    apply(gpa, .{ .browser_created = 155 }, 0);
    var buf: [8]Message = undefined;
    const frames = recFrames(&buf);
    for (frames) |m| try std.testing.expect(!(m.net_record.browser == 155 and m.net_record.on));
    try std.testing.expect(!networkRecording(155));
}

test "W9d② v20 A R8: 앱 본문 상한의 경계 — 꼭 32 MiB 는 아무것도 버리지 않고 1 바이트 넘으면 가장 많이 쥔 탭의 가장 먼저 받은 것 하나만, 받는 중인 바이트만 쥔 탭은 버릴 것이 없어 다른 탭이 낸다" {
    const gpa = std.testing.allocator;
    defer testTeardown(gpa);
    net_budget.body_cap = 64 * 1024;
    defer net_budget.body_cap = net_ring.global_body_cap_bytes;
    try v20Setup(gpa, &.{ 160, 161, 162 });
    var piece: [16 * 1024]u8 = undefined;
    @memset(&piece, 'z');
    var double: [32 * 1024]u8 = undefined;
    @memset(&double, 'y');
    v20Feed(gpa, 160, 1, &piece, true);
    v20Feed(gpa, 160, 2, &piece, true);
    v20Feed(gpa, 161, 3, &piece, true);
    v20Feed(gpa, 161, 4, &piece, true); // 꼭 64 KiB
    try std.testing.expectEqual(net_budget.body_cap, net_budget.body_bytes);
    for (0..2) |k| try std.testing.expectEqual(net_ring.BodyState.captured, surfaces.getPtr(160).?.network.entries.atPtr(k).body_state);
    v20Feed(gpa, 162, 5, "x", true); // 1 바이트 넘음 — 같이 쥐었으니 더 먼저 받은 본문의 탭(160)의 첫 것 하나만
    try std.testing.expectEqual(net_ring.BodyState.evicted, surfaces.getPtr(160).?.network.entries.atPtr(0).body_state);
    try std.testing.expectEqual(net_ring.BodyState.captured, surfaces.getPtr(160).?.network.entries.atPtr(1).body_state);
    try std.testing.expectEqual(net_ring.BodyState.captured, surfaces.getPtr(161).?.network.entries.atPtr(0).body_state);
    try std.testing.expectEqual(net_ring.BodyState.captured, surfaces.getPtr(162).?.network.entries.atPtr(0).body_state);
    // 162 가 받는 본문(끝 없음) 32 KiB — 첫 조각은 가장 많이 쥔 161 이 내고, 둘째 조각 때는 받는 중인 바이트까지 세어 162(16 KiB + 1)가 가장
    // 많아 제 다 받은 본문(x)을 낸다.
    v20Feed(gpa, 162, 6, &double, false);
    try std.testing.expectEqual(net_budget.body_cap, net_budget.body_bytes);
    try std.testing.expectEqual(@as(usize, 1), v20Pending(162));
    try std.testing.expectEqual(net_ring.BodyState.evicted, surfaces.getPtr(161).?.network.entries.atPtr(0).body_state);
    try std.testing.expectEqual(net_ring.BodyState.captured, surfaces.getPtr(161).?.network.entries.atPtr(1).body_state);
    try std.testing.expectEqual(net_ring.BodyState.evicted, surfaces.getPtr(162).?.network.entries.atPtr(0).body_state);
    try std.testing.expectEqual(net_ring.BodyState.captured, surfaces.getPtr(160).?.network.entries.atPtr(1).body_state);
    // 이제 162 는 받는 중인 바이트만(32 KiB — 가장 많다) 쥔다 — 다 받은 본문이 없어 다른 탭이 낸다(같이 쥐면 더 먼저 받은 160).
    v20Feed(gpa, 160, 8, &piece, true);
    try std.testing.expectEqual(net_budget.body_cap, net_budget.body_bytes);
    try std.testing.expectEqual(net_ring.BodyState.evicted, surfaces.getPtr(160).?.network.entries.atPtr(1).body_state);
    try std.testing.expectEqual(net_ring.BodyState.captured, surfaces.getPtr(161).?.network.entries.atPtr(1).body_state);
    try std.testing.expectEqual(@as(usize, 1), v20Pending(162));
}

// ── W9d② 적대 검증 11·12·17 회차(v20b) ──────────────────────────────────────────────────────────────────────────
// 증명하는 것: 세션 바닥 — 지운 때의 세션 이하 frame 은 조각이면 버리고 끝이면 기다리던 기록을 discarded 로 닫는다, 앞으로 매길 세션·세션 0·다른
// 탭의 세션은 받지 않는다, 옛 세션의 상태 알림은 ◉ 을 바꾸지 않는다(11). 설정 `browser.agent-network-full` 을 본문이 오가는 동안 빠르게 켜고 끄면
// 끌 때마다 받은 본문을 지우고 새 세션으로 이어 가며, 지운 뒤에는 옛 세션 본문이 읽히지 않고 끝을 기다린 채 남는 기록이 없다(12). 기록 켬·끔을
// 수백 번 되풀이해도 세션은 늘 새것·켬 두 번은 frame 하나·끈 뒤에 온 옛 세션의 끝은 받는다·실패 뒤 다시 켜면 새 세션·예산이 새지 않는다(17).

fn v20bBegin(gpa: std.mem.Allocator, tab: u64, request: u64) void {
    apply(gpa, .{ .net_begin = .{ .browser = tab, .request = request, .flags2 = .{ .body_expected = true }, .url = "https://a.test/v.json", .host = "a.test", .site = "a.test", .resource_type = 13 } }, 0);
}

fn v20bState(gpa: std.mem.Allocator, tab: u64, seq: u64) ![]const u8 {
    const d = try networkDetail(gpa, tab, .{ .who = 7, .body_who = 17, .body_any_host = true }, seq, .{});
    defer gpa.free(d);
    const p = try std.json.parseFromSlice(std.json.Value, gpa, d, .{});
    defer p.deinit();
    const st = p.value.object.get("body_state").?.string;
    inline for (@import("type_info_fields").fields(net_ring.BodyState)) |f| if (std.mem.eql(u8, st, f.name)) return f.name;
    return error.UnknownState;
}

test "W9d② v20b 11 회차: 세션 바닥 — 지운 뒤의 옛 세션 조각은 버리고 끝은 기다리던 기록을 discarded 로, 앞 세션·세션 0·다른 탭 세션은 받지 않는다, 옛 세션 상태 알림은 ◉ 을 바꾸지 않는다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{ 111, 112 });
    apply(gpa, .{ .url_changed = .{ .browser = 111, .url = "https://a.test/" } }, 0);
    networkSync(&.{ .{ .tab = 111, .who = 7, .birth = true, .any_host = true }, .{ .tab = 112, .who = 8, .birth = true, .any_host = true } });
    networkBodySync(&.{ .{ .tab = 111, .who = 17, .birth = true, .any_host = true }, .{ .tab = 112, .who = 18, .birth = true, .any_host = true } });
    try networkRecord(111, true);
    try networkRecord(112, true);
    const s1 = surfaces.getPtr(111).?.rec_session;
    const other = surfaces.getPtr(112).?.rec_session; // 다른 탭의 세션(s1 보다 크다 — 번호는 앱 전체로 매긴다)
    try std.testing.expect(other > s1);
    apply(gpa, .{ .net_record_state = .{ .browser = 111, .session = s1, .status = .on } }, 0);
    // 대조: 지금 세션의 본문은 잡는다.
    v20bBegin(gpa, 111, 1);
    apply(gpa, .{ .net_body_data = .{ .browser = 111, .session = s1, .request = 1, .offset = 0, .bytes = "{}" } }, 0);
    apply(gpa, .{ .net_body_end = .{ .browser = 111, .session = s1, .request = 1, .state = .captured, .size = 2 } }, 0);
    try std.testing.expectEqualStrings("captured", try v20bState(gpa, 111, 1));
    // 다른 탭의 세션 번호(앞으로 매길 번호와 같다)·세션 0·더 큰 번호: 받지 않는다.
    v20bBegin(gpa, 111, 2);
    apply(gpa, .{ .net_body_data = .{ .browser = 111, .session = other, .request = 2, .offset = 0, .bytes = "{\"x\":1}" } }, 0);
    apply(gpa, .{ .net_body_end = .{ .browser = 111, .session = other, .request = 2, .state = .captured, .size = 7 } }, 0);
    apply(gpa, .{ .net_body_end = .{ .browser = 111, .session = 0, .request = 2, .state = .captured, .size = 0 } }, 0);
    apply(gpa, .{ .net_body_end = .{ .browser = 111, .session = std.math.maxInt(u32), .request = 2, .state = .busy } }, 0);
    try std.testing.expectEqualStrings("pending", try v20bState(gpa, 111, 2));
    // 설정 끔 → 지운다: 바닥 = s1, 새 세션 s2.
    v20bBegin(gpa, 111, 3);
    apply(gpa, .{ .net_body_data = .{ .browser = 111, .session = s1, .request = 3, .offset = 0, .bytes = "{\"a\"" } }, 0);
    setNetworkFull(false);
    const s2 = surfaces.getPtr(111).?.rec_session;
    try std.testing.expect(s2 > other);
    try std.testing.expectEqualStrings("discarded", try v20bState(gpa, 111, 1));
    try std.testing.expectEqualStrings("discarded", try v20bState(gpa, 111, 3));
    // 지운 뒤 sidecar 가 새 세션을 받기 전에 시작한 요청 — 옛 세션 s1 의 조각은 버리고, 그 끝은 discarded 로 닫는다(영영 pending 이지 않다).
    v20bBegin(gpa, 111, 4);
    apply(gpa, .{ .net_body_data = .{ .browser = 111, .session = s1, .request = 4, .offset = 0, .bytes = "{\"stale\":1}" } }, 0);
    try std.testing.expectEqual(@as(usize, 0), net_budget.body_bytes);
    apply(gpa, .{ .net_body_end = .{ .browser = 111, .session = s1, .request = 4, .state = .captured, .size = 11 } }, 0);
    try std.testing.expectEqualStrings("discarded", try v20bState(gpa, 111, 4));
    // 옛 세션의 상태 알림은 ◉ 을 바꾸지 않는다, 지금 세션의 off 는 실패로(◉ 사라짐).
    apply(gpa, .{ .net_record_state = .{ .browser = 111, .session = s1, .status = .paused } }, 0);
    try std.testing.expect(networkRecording(111));
    // 새 세션의 본문은 잡는다.
    v20bBegin(gpa, 111, 5);
    apply(gpa, .{ .net_body_data = .{ .browser = 111, .session = s2, .request = 5, .offset = 0, .bytes = "{}" } }, 0);
    apply(gpa, .{ .net_body_end = .{ .browser = 111, .session = s2, .request = 5, .state = .captured, .size = 2 } }, 0);
    try std.testing.expectEqualStrings("captured", try v20bState(gpa, 111, 5));
    apply(gpa, .{ .net_record_state = .{ .browser = 111, .session = s2, .status = .off } }, 0);
    try std.testing.expect(!networkRecording(111));
    {
        const r = try networkRecordResult(gpa, 111);
        defer gpa.free(r);
        try std.testing.expectEqualStrings("{\"recording\":true,\"state\":\"failed\"}", r);
    }
    // 모르는 탭의 frame 은 아무 일도 하지 않는다.
    apply(gpa, .{ .net_body_data = .{ .browser = 999, .session = s2, .request = 5, .offset = 0, .bytes = "{}" } }, 0);
    apply(gpa, .{ .net_body_end = .{ .browser = 999, .session = s2, .request = 5, .state = .captured, .size = 2 } }, 0);
    apply(gpa, .{ .net_record_state = .{ .browser = 999, .session = s2, .status = .on } }, 0);
    try std.testing.expectEqual(@as(usize, 2), net_budget.body_bytes);
}

test "W9d② v20b 12 회차: 본문이 오가는 동안 설정을 빠르게 켜고 끈다(200 번) — 끌 때마다 지우고 새 세션, 지운 뒤 옛 세션 본문은 읽히지 않고, 끝을 기다린 채 남는 기록이 없다, 멈춘 기록은 다시 켜지지 않는다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{ 121, 122 });
    apply(gpa, .{ .url_changed = .{ .browser = 121, .url = "https://a.test/" } }, 0);
    networkSync(&.{ .{ .tab = 121, .who = 7, .birth = true, .any_host = true }, .{ .tab = 122, .who = 8, .birth = true, .any_host = true } });
    networkBodySync(&.{ .{ .tab = 121, .who = 17, .birth = true, .any_host = true }, .{ .tab = 122, .who = 18, .birth = true, .any_host = true } });
    try networkRecord(121, true);
    try networkRecord(122, true);
    // 122 는 쏟아짐 밸브로 멈췄다 — 설정 끄기가 다시 켜지 않는다.
    apply(gpa, .{ .net_record_state = .{ .browser = 122, .session = surfaces.getPtr(122).?.rec_session, .status = .paused } }, 0);
    var prng = std.Random.DefaultPrng.init(0x20b12);
    const r = prng.random();
    var req: u64 = 0;
    var last_session = surfaces.getPtr(121).?.rec_session;
    var sessions_seen: usize = 1;
    var stale_sent: usize = 0;
    var buf: [32]Message = undefined;
    for (0..200) |_| {
        setNetworkFull(true);
        if (r.boolean()) setNetworkFull(true); // 켬 두 번 — 아무 일 없다
        const sess = surfaces.getPtr(121).?.rec_session;
        // 지금 세션의 요청 몇 개 — 일부는 본문 조각까지 와 있다(관 위에 있는 본문).
        const first = req + 1;
        for (0..r.intRangeAtMost(usize, 1, 4)) |_| {
            req += 1;
            v20bBegin(gpa, 121, req);
            if (r.boolean()) apply(gpa, .{ .net_body_data = .{ .browser = 121, .session = sess, .request = req, .offset = 0, .bytes = "{\"k\":1}" } }, 0);
        }
        outbox_pending.clearRetainingCapacity();
        setNetworkFull(false);
        const frames = recFrames(&buf);
        // 기록하는 탭 하나에만 새 세션 켬 하나(멈춘 122 는 없다).
        try std.testing.expectEqual(@as(usize, 1), frames.len);
        try std.testing.expect(frames[0].net_record.browser == 121 and frames[0].net_record.on and frames[0].net_record.session > last_session);
        last_session = frames[0].net_record.session;
        sessions_seen += 1;
        try std.testing.expectEqual(@as(usize, 0), net_budget.body_bytes); // 지웠다
        if (r.boolean()) {
            // 끔 두 번 — 새 세션을 또 매기지 않는다(frame 없음).
            outbox_pending.clearRetainingCapacity();
            setNetworkFull(false);
            try std.testing.expectEqual(@as(usize, 0), recFrames(&buf).len);
        }
        // 관에 남아 있던 옛 세션 본문이 이제 온다 — 붙지 않는다; 끝은 기다리던 기록을 닫는다.
        var k = first;
        while (k <= req) : (k += 1) {
            if (r.boolean()) {
                apply(gpa, .{ .net_body_data = .{ .browser = 121, .session = sess, .request = k, .offset = 0, .bytes = "{\"k\":1}" } }, 0);
                stale_sent += 1;
            }
            apply(gpa, .{ .net_body_end = .{ .browser = 121, .session = sess, .request = k, .state = .captured, .size = 7 } }, 0);
        }
        try std.testing.expectEqual(@as(usize, 0), net_budget.body_bytes);
        try std.testing.expect(!networkRecording(122));
    }
    setNetworkFull(true);
    // 끝을 기다린 채 남은 기록이 없고(지금 세션의 것 빼고 — 없다), 잡힌 본문이 없다.
    const ring = &surfaces.getPtr(121).?.network;
    var pending: usize = 0;
    var captured: usize = 0;
    var it = ring.entries.iterator();
    while (it.nextPtr()) |e| {
        if (e.body_state == .pending) pending += 1;
        if (e.body_state == .captured) captured += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), pending);
    try std.testing.expectEqual(@as(usize, 0), captured);
    try std.testing.expect(stale_sent > 0 and sessions_seen == 201);
    // 대조: 설정을 켠 뒤 지금 세션의 본문은 잡는다.
    const now = surfaces.getPtr(121).?.rec_session;
    req += 1;
    v20bBegin(gpa, 121, req);
    apply(gpa, .{ .net_body_data = .{ .browser = 121, .session = now, .request = req, .offset = 0, .bytes = "{}" } }, 0);
    apply(gpa, .{ .net_body_end = .{ .browser = 121, .session = now, .request = req, .state = .captured, .size = 2 } }, 0);
    try std.testing.expectEqual(@as(usize, 2), net_budget.body_bytes);
    try std.testing.expect(networkRecording(121));
}

test "W9d② v20b 17 회차: 기록 켬·끔 500 번 — 세션은 늘 새것, 켬 두 번은 frame 하나, 끈 뒤 옛 세션의 끝은 받는다, 실패 뒤 다시 켜면 새 세션, 끈 동안 브라우저가 다시 만들어져도 켜지 않는다, 예산이 새지 않는다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{171});
    apply(gpa, .{ .url_changed = .{ .browser = 171, .url = "https://a.test/" } }, 0);
    networkSync(&.{.{ .tab = 171, .who = 7, .birth = true, .any_host = true }});
    networkBodySync(&.{.{ .tab = 171, .who = 17, .birth = true, .any_host = true }});
    var buf: [32]Message = undefined;
    var last: u32 = 0;
    var req: u64 = 0;
    var captured_bytes: usize = 0;
    for (0..500) |i| {
        outbox_pending.clearRetainingCapacity();
        try networkRecord(171, true);
        try networkRecord(171, true); // 두 번 켬 — frame 하나
        var frames = recFrames(&buf);
        try std.testing.expectEqual(@as(usize, 1), frames.len);
        const s = frames[0].net_record.session;
        try std.testing.expect(frames[0].net_record.on and s > last);
        last = s;
        req += 1;
        v20bBegin(gpa, 171, req);
        apply(gpa, .{ .net_body_data = .{ .browser = 171, .session = s, .request = req, .offset = 0, .bytes = "ab" } }, 0);
        if (i % 5 == 0) {
            // 실패를 알린 뒤 다시 켜면 새 세션(◉ 이 사라졌다가 돌아온다).
            apply(gpa, .{ .net_record_state = .{ .browser = 171, .session = s, .status = .failed } }, 0);
            try std.testing.expect(!networkRecording(171));
            outbox_pending.clearRetainingCapacity();
            try networkRecord(171, true);
            frames = recFrames(&buf);
            try std.testing.expect(frames.len == 1 and frames[0].net_record.session > s);
            last = frames[0].net_record.session;
            try std.testing.expect(networkRecording(171));
        }
        outbox_pending.clearRetainingCapacity();
        try networkRecord(171, false);
        try networkRecord(171, false); // 두 번 끔 — frame 하나
        frames = recFrames(&buf);
        try std.testing.expect(frames.len == 1 and !frames[0].net_record.on);
        try std.testing.expect(!networkRecording(171));
        // 끈 뒤에 옛 세션의 끝이 온다 — 받는다(잡았으면 남는다: 끄기는 지우지 않는다).
        if (i % 2 == 0) {
            apply(gpa, .{ .net_body_end = .{ .browser = 171, .session = s, .request = req, .state = .captured, .size = 2 } }, 0);
            captured_bytes += 2;
            try std.testing.expectEqualStrings("captured", try v20bState(gpa, 171, req));
        } else {
            apply(gpa, .{ .net_body_end = .{ .browser = 171, .session = s, .request = req, .state = .recording_stopped } }, 0);
            try std.testing.expectEqualStrings("recording_stopped", try v20bState(gpa, 171, req));
        }
        // 꺼진 동안 브라우저가 다시 만들어져도 켜지 않는다.
        if (i % 50 == 0) {
            outbox_pending.clearRetainingCapacity();
            apply(gpa, .{ .browser_created = 171 }, 0);
            try std.testing.expectEqual(@as(usize, 0), recFrames(&buf).len);
        }
    }
    const ring = &surfaces.getPtr(171).?.network;
    try std.testing.expectEqual(ring.body_bytes, net_budget.body_bytes);
    try std.testing.expect(net_budget.body_bytes <= captured_bytes);
    var pending: usize = 0;
    var it = ring.entries.iterator();
    while (it.nextPtr()) |e| if (e.body_state == .pending) {
        pending += 1;
    };
    try std.testing.expectEqual(@as(usize, 0), pending);
    // 경계: 끈 탭의 본문 grant 가 사라지면 받은 본문을 지운다(끄기와 다르다).
    networkBodySync(&.{});
    try std.testing.expectEqual(@as(usize, 0), net_budget.body_bytes);
}

// ── W9d② v20f A R9(최종 코드 6d8d39dbd 재검증 — 멈춘 기록 D2 고침을 공격) ─────────────────────────────────────

test "W9d② v20f A R9-3: 멈춘 기록은 같은 세션의 늦은 on·off·failed 어느 것으로도, 설정 끔·켬으로도, 브라우저 재생성으로도 다시 켜지지 않는다 — 에이전트가 켜면 새 세션, 그 뒤 옛 세션의 알림은 무시, 새 세션의 failed 는 다시 해 본다(대조)" {
    const gpa = std.testing.allocator;
    defer testTeardown(gpa);
    const saved_full = net_full;
    defer net_full = saved_full;
    net_full = true;
    try v20Setup(gpa, &.{171});
    const s1 = surfaces.getPtr(171).?.rec_session;
    apply(gpa, .{ .net_record_state = .{ .browser = 171, .session = s1, .status = .on } }, 0);
    apply(gpa, .{ .net_record_state = .{ .browser = 171, .session = s1, .status = .paused } }, 0);
    var buf: [8]Message = undefined;
    for ([_]ws.message.NetRecordStatus{ .on, .off, .failed, .on }) |st| {
        apply(gpa, .{ .net_record_state = .{ .browser = 171, .session = s1, .status = st } }, 0);
        errdefer std.debug.print("R9-3: late {s} for the paused session changed the state to {s}\n", .{ @tagName(st), @tagName(surfaces.getPtr(171).?.rec_status) });
        try std.testing.expect(!networkRecording(171));
        try std.testing.expectEqual(ws.message.NetRecordStatus.paused, surfaces.getPtr(171).?.rec_status);
    }
    outbox_pending.clearRetainingCapacity();
    setNetworkFull(false);
    setNetworkFull(true);
    apply(gpa, .{ .browser_created = 171 }, 0);
    for (recFrames(&buf)) |m| try std.testing.expect(!(m.net_record.browser == 171 and m.net_record.on));
    try std.testing.expect(!networkRecording(171));
    // 에이전트가 다시 켠다 — 새 세션.
    outbox_pending.clearRetainingCapacity();
    try networkRecord(171, true);
    const s2 = surfaces.getPtr(171).?.rec_session;
    try std.testing.expect(s2 != s1);
    var sent_on = false;
    for (recFrames(&buf)) |m| if (m.net_record.browser == 171 and m.net_record.on and m.net_record.session == s2) {
        sent_on = true;
    };
    try std.testing.expect(sent_on);
    // 옛 세션의 늦은 paused·failed 는 새 세션을 바꾸지 않는다.
    apply(gpa, .{ .net_record_state = .{ .browser = 171, .session = s1, .status = .paused } }, 0);
    apply(gpa, .{ .net_record_state = .{ .browser = 171, .session = s1, .status = .failed } }, 0);
    apply(gpa, .{ .net_record_state = .{ .browser = 171, .session = s2, .status = .on } }, 0);
    try std.testing.expect(networkRecording(171));
    // 대조: 새 세션이 켜지지 못했다(failed) — 다음 브라우저 생성이 다시 해 본다.
    apply(gpa, .{ .net_record_state = .{ .browser = 171, .session = s2, .status = .failed } }, 0);
    try std.testing.expect(!networkRecording(171));
    outbox_pending.clearRetainingCapacity();
    apply(gpa, .{ .browser_created = 171 }, 0);
    var again = false;
    for (recFrames(&buf)) |m| if (m.net_record.browser == 171 and m.net_record.on and m.net_record.session > s2) {
        again = true;
    };
    try std.testing.expect(again);
    // 그 새 세션이 다시 멈추면(밸브) 다음 브라우저 생성은 다시 켜지 않는다.
    const s3 = surfaces.getPtr(171).?.rec_session;
    apply(gpa, .{ .net_record_state = .{ .browser = 171, .session = s3, .status = .paused } }, 0);
    outbox_pending.clearRetainingCapacity();
    apply(gpa, .{ .browser_created = 171 }, 0);
    for (recFrames(&buf)) |m| try std.testing.expect(!(m.net_record.browser == 171 and m.net_record.on));
}

test "W9d② v20f A R9-4: 멈춘 기록에서 엔진이 끝내 내려가면(crashed_repeatedly) — 상태 이름과 ◉ (관측)" {
    const gpa = std.testing.allocator;
    defer testTeardown(gpa);
    defer latched = null;
    try v20Setup(gpa, &.{172});
    const s1 = surfaces.getPtr(172).?.rec_session;
    apply(gpa, .{ .net_record_state = .{ .browser = 172, .session = s1, .status = .paused } }, 0);
    forgetSidecar(gpa);
    fail(.crashed_repeatedly);
    // 알고 둔 틈(최종 재검증 N-d — docs/plans/web-osr-backend.md): 멈춘 기록은 엔진이 끝내 내려가면 `failed` 로 보인다(엔진이 잠겨 다시 켤 길이 없다 — 이름뿐).
    try std.testing.expectEqualStrings("failed", recordStateName(surfaces.getPtr(172).?));
    try std.testing.expect(!networkRecording(172));
}

// ── W9d② 최종 재검증 — 검증자 v20f B(11–20 회차)의 시험을 회귀 시험으로 ─────────────────────────────────────────────────

fn v20fFrames(buf: []Message) []Message {
    return recFrames(buf);
}

test "W9d② v20f 11: hostile record-state frames against a paused recording — on/off/failed of the paused session, other sessions, session 0, body frames of the paused session, browser_created — stay paused until the agent asks" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{ 191, 192 });
    apply(gpa, .{ .url_changed = .{ .browser = 191, .url = "https://a.test/" } }, 0);
    networkSync(&.{ .{ .tab = 191, .who = 7, .birth = true, .any_host = true }, .{ .tab = 192, .who = 8, .birth = true, .any_host = true } });
    networkBodySync(&.{ .{ .tab = 191, .who = 17, .birth = true, .any_host = true }, .{ .tab = 192, .who = 18, .birth = true, .any_host = true } });
    try networkRecord(191, true);
    try networkRecord(192, true);
    const s = surfaces.getPtr(191).?.rec_session;
    const other = surfaces.getPtr(192).?.rec_session;
    apply(gpa, .{ .net_record_state = .{ .browser = 191, .session = s, .status = .on } }, 0);
    v20bBegin(gpa, 191, 1);
    apply(gpa, .{ .net_body_data = .{ .browser = 191, .session = s, .request = 1, .offset = 0, .bytes = "{\"p\"" } }, 0);
    apply(gpa, .{ .net_record_state = .{ .browser = 191, .session = s, .status = .paused } }, 0);
    try std.testing.expect(!networkRecording(191));
    var buf: [32]Message = undefined;
    // every later notice of the paused session, in every order, and notices of other sessions
    const notices = [_]struct { session: u32, status: ws.message.NetRecordStatus }{
        .{ .session = s, .status = .on },        .{ .session = s, .status = .failed },                .{ .session = s, .status = .off },
        .{ .session = s, .status = .paused },    .{ .session = other, .status = .on },                .{ .session = 0, .status = .on },
        .{ .session = s + 1000, .status = .on }, .{ .session = std.math.maxInt(u32), .status = .on }, .{ .session = s, .status = .on },
    };
    for (notices) |n| {
        outbox_pending.clearRetainingCapacity();
        apply(gpa, .{ .net_record_state = .{ .browser = 191, .session = n.session, .status = n.status } }, 0);
        try std.testing.expect(!networkRecording(191));
        try std.testing.expectEqual(@as(usize, 0), v20fFrames(&buf).len);
        const r = try networkRecordResult(gpa, 191);
        defer gpa.free(r);
        try std.testing.expectEqualStrings("{\"recording\":true,\"state\":\"paused\"}", r);
    }
    // the paused session's pending body still ends (the sidecar closes it) — not left pending, bytes accounted
    apply(gpa, .{ .net_body_data = .{ .browser = 191, .session = s, .request = 1, .offset = 4, .bytes = ":1}" } }, 0);
    apply(gpa, .{ .net_body_end = .{ .browser = 191, .session = s, .request = 1, .state = .captured, .size = 7 } }, 0);
    try std.testing.expectEqualStrings("captured", try v20bState(gpa, 191, 1));
    // re-creation (crash restart) and a setting toggle do not re-enable it
    outbox_pending.clearRetainingCapacity();
    apply(gpa, .{ .browser_created = 191 }, 0);
    setNetworkFull(false);
    setNetworkFull(true);
    for (v20fFrames(&buf)) |f| try std.testing.expect(f.net_record.browser != 191);
    try std.testing.expect(!networkRecording(191));
    // control: the other tab kept recording through all of it (it got a new session at the toggle)
    try std.testing.expect(networkRecording(192));
    // the agent asks — a new session, and only that session's notices count
    outbox_pending.clearRetainingCapacity();
    try networkRecord(191, true);
    const fr = v20fFrames(&buf);
    try std.testing.expect(fr.len == 1 and fr[0].net_record.on and fr[0].net_record.session > s);
    const s2 = fr[0].net_record.session;
    apply(gpa, .{ .net_record_state = .{ .browser = 191, .session = s, .status = .paused } }, 0); // late, old session
    apply(gpa, .{ .net_record_state = .{ .browser = 191, .session = s2, .status = .on } }, 0);
    try std.testing.expect(networkRecording(191));
}

test "W9d② v20f 12·17·18: model check — 4000 random steps over agent on/off, sidecar notices (current and old session), setting toggles, browser re-creation and sidecar loss; frames and ◉ match a reference model, a paused recording is re-enabled only by the agent" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    const tabs = [_]u64{ 181, 182 };
    try testSurfaces(gpa, &tabs);
    for (tabs) |t| apply(gpa, .{ .url_changed = .{ .browser = t, .url = "https://a.test/" } }, 0);
    networkSync(&.{ .{ .tab = 181, .who = 7, .birth = true, .any_host = true }, .{ .tab = 182, .who = 8, .birth = true, .any_host = true } });
    networkBodySync(&.{ .{ .tab = 181, .who = 17, .birth = true, .any_host = true }, .{ .tab = 182, .who = 18, .birth = true, .any_host = true } });
    const St = enum { off, on, paused, failed };
    const M = struct { on: bool = false, st: St = .off, sess: u32 = 0, sent: u32 = 0 };
    var m: [2]M = .{ .{}, .{} };
    var full = true;
    var prng = std.Random.DefaultPrng.init(0x20f12);
    const rnd = prng.random();
    var buf: [32]Message = undefined;
    var counts: [8]usize = @splat(0);
    var paused_reenabled_by_agent: usize = 0;
    var paused_survived: usize = 0;
    for (0..4000) |step| {
        const i = rnd.uintLessThan(usize, 2);
        const t = tabs[i];
        const op = rnd.uintLessThan(usize, 8);
        counts[op] += 1;
        // what the model expects: per tab, null = no frame, else on/off (a new session is checked against the frame)
        var want: [2]?bool = .{ null, null };
        var new_sess: [2]bool = .{ false, false };
        const was_paused = m[i].on and m[i].st == .paused;
        outbox_pending.clearRetainingCapacity();
        switch (op) {
            0 => { // agent on
                try networkRecord(t, true);
                if (!(m[i].on and m[i].st != .paused and m[i].st != .failed)) {
                    m[i].on = true;
                    m[i].st = .off;
                    want[i] = true;
                    new_sess[i] = true;
                    if (was_paused) paused_reenabled_by_agent += 1;
                }
            },
            1 => { // agent off
                try networkRecord(t, false);
                if (m[i].on or m[i].sent != 0) {
                    if (m[i].sent != 0) want[i] = false;
                    m[i] = .{};
                }
            },
            2, 3 => { // sidecar notice for the current session (2) or an older one (3)
                const sts = [_]ws.message.NetRecordStatus{ .on, .paused, .failed, .off };
                const v = sts[rnd.uintLessThan(usize, sts.len)];
                const sess = if (op == 2) m[i].sess else m[i].sess -| (1 + rnd.uintLessThan(u32, 3));
                apply(gpa, .{ .net_record_state = .{ .browser = t, .session = sess, .status = v } }, 0);
                if (op == 2 and m[i].on and m[i].sess != 0 and m[i].st != .paused) m[i].st = switch (v) {
                    .on => .on,
                    .paused => .paused,
                    .failed, .off => .failed,
                };
            },
            4 => { // setting toggled
                const v = rnd.boolean();
                setNetworkFull(v);
                if (v != full) {
                    full = v;
                    if (!v) for (&m, 0..) |*x, k| if (x.on and x.st != .paused and x.st != .failed) {
                        x.st = .off;
                        want[k] = true;
                        new_sess[k] = true;
                    };
                }
            },
            5 => { // the browser is re-created (closed popup revived)
                apply(gpa, .{ .browser_created = t }, 0);
                m[i].sent = 0;
                if (m[i].on and m[i].st != .paused) {
                    m[i].st = .off;
                    want[i] = true;
                    new_sess[i] = true;
                }
            },
            6 => { // sidecar lost and back: every browser re-created
                forgetSidecar(gpa);
                for (tabs, 0..) |tt, k| {
                    apply(gpa, .{ .browser_created = tt }, 0);
                    m[k].sent = 0;
                    if (m[k].on and m[k].st != .paused) {
                        m[k].st = .off;
                        want[k] = true;
                        new_sess[k] = true;
                    }
                }
            },
            else => { // agent on twice (no second frame) — or a double off
                if (rnd.boolean()) {
                    try networkRecord(t, true);
                    if (!(m[i].on and m[i].st != .paused and m[i].st != .failed)) {
                        m[i].on = true;
                        m[i].st = .off;
                        want[i] = true;
                        new_sess[i] = true;
                        if (was_paused) paused_reenabled_by_agent += 1;
                    }
                    try networkRecord(t, true);
                } else {
                    try networkRecord(t, false);
                    if (m[i].on or m[i].sent != 0) {
                        if (m[i].sent != 0) want[i] = false;
                        m[i] = .{};
                    }
                    try networkRecord(t, false);
                }
            },
        }
        if (was_paused and m[i].on and m[i].st == .paused) paused_survived += 1;
        var got: [2]usize = .{ 0, 0 };
        for (v20fFrames(&buf)) |f| {
            const k: usize = if (f.net_record.browser == 181) 0 else 1;
            got[k] += 1;
            errdefer std.debug.print("v20f model step {d} op {d} tab {d}: frame on={} session={d} want {?}\n", .{ step, op, k, f.net_record.on, f.net_record.session, want[k] });
            try std.testing.expect(want[k] != null and want[k].? == f.net_record.on);
            if (f.net_record.on) {
                try std.testing.expect(new_sess[k] and f.net_record.session > m[k].sess);
                m[k].sess = f.net_record.session;
                m[k].sent = f.net_record.session;
            }
        }
        for (0..2) |k| {
            errdefer std.debug.print("v20f model step {d} op {d} tab {d}: frames {d} want {?} model on={} st={s} real recording={}\n", .{ step, op, k, got[k], want[k], m[k].on, @tagName(m[k].st), networkRecording(tabs[k]) });
            try std.testing.expectEqual(@as(usize, if (want[k] != null) 1 else 0), got[k]);
            try std.testing.expectEqual(m[k].on and m[k].st != .paused and m[k].st != .failed, networkRecording(tabs[k]));
            const r = try networkRecordResult(gpa, tabs[k]);
            defer gpa.free(r);
            const name: []const u8 = if (!m[k].on) "off" else switch (m[k].st) {
                .off => "starting",
                .on => "on",
                .paused => "paused",
                .failed => "failed",
            };
            var eb: [64]u8 = undefined;
            try std.testing.expectEqualStrings(try std.fmt.bufPrint(&eb, "{{\"recording\":{},\"state\":\"{s}\"}}", .{ m[k].on, name }), r);
        }
    }
    for (counts) |c| try std.testing.expect(c > 300);
    try std.testing.expect(paused_reenabled_by_agent > 5 and paused_survived > 50);
}

test "W9d② v20f 18: the engine stops for good while a recording is paused — state becomes failed, ◉ stays off, and with the engine latched no browser is re-created to turn it back on" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer {
        latched = null;
        testTeardown(gpa);
    }
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{193});
    networkSync(&.{.{ .tab = 193, .who = 7, .birth = true, .any_host = true }});
    networkBodySync(&.{.{ .tab = 193, .who = 17, .birth = true, .any_host = true }});
    try networkRecord(193, true);
    const s = surfaces.getPtr(193).?.rec_session;
    apply(gpa, .{ .net_record_state = .{ .browser = 193, .session = s, .status = .paused } }, 0);
    forgetSidecar(gpa);
    fail(.crashed_repeatedly);
    try std.testing.expect(!networkRecording(193));
    const r = try networkRecordResult(gpa, 193);
    defer gpa.free(r);
    // observation: `fail` overwrites paused with failed (only the shown state — the engine is latched and does not come back)
    try std.testing.expectEqualStrings("{\"recording\":true,\"state\":\"failed\"}", r);
}

// ── W9d③: 요청 막기 — maru 쪽 배선 ──
// 시험이 증명하는 것: sidecar 가 다시 떠 브라우저가 새로 만들어지면 지켜보기 → 본문 기록 → 막기 → 재생 이동의 차례로 보낸다(재생 이동은 사용자 이동이
// 아니다), 사용자의 주소창 이동·뒤로는 `user` 를 싣고(사람의 탭 사용 — 막기의 예외는 아니다, 2026-11-18) 에이전트 이동은 싣지 않는다, `error_page` 의 막은 규칙이 에이전트 이동을
// `blocked` 로 끝내고 사용자가 마지막으로 몬 탭이면 알린다, 규칙·엄격이 있는 탭은 ⊘(잠든 규칙만 있어도·sidecar 확인 전에도), grant 동기화가
// 주인을 잃은 규칙을 버리고 다시 보낸다, 지켜보기가 끝나면 사라진다.

fn blockFrames(out: []Message) []Message {
    var all: [32]Message = undefined;
    const n = sentFrames(&all);
    var k: usize = 0;
    for (all[0..n]) |m| switch (m) {
        .net_watch, .net_record, .net_block, .navigate, .nav_action => {
            out[k] = m;
            k += 1;
        },
        else => {},
    };
    return out[0..k];
}

test "W9d③: 보내기 차례 — 브라우저가 새로 만들어지면 net_watch → net_record → net_block → navigate(재생 — user 거짓), 사용자 이동·뒤로는 user, 에이전트 이동은 아니다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{91});
    const s = surfaces.getPtr(91).?;
    apply(gpa, .{ .url_changed = .{ .browser = 91, .url = "https://agent.test/" } }, 0);
    networkSync(&.{.{ .tab = 91, .who = 7, .any_host = true, .pane = 5 }});
    networkBodySync(&.{.{ .tab = 91, .who = 17, .any_host = true, .pane = 5 }});
    networkBlockSync(&.{.{ .tab = 91, .who = 27, .any_host = true, .pane = 5 }});
    try networkRecord(91, true);
    const answer = try networkBlock(gpa, 91, .{ .pane = 5, .any_host = true, .action = .add, .patterns = &.{"*://*.track.test/*"} });
    switch (answer) {
        .ok => |json| gpa.free(json),
        .fail => return error.TestUnexpectedResult,
    }
    try std.testing.expect(networkBlocking(91) != null); // ⊘ — sidecar 확인 전에도
    try std.testing.expectEqualStrings("agent.test", s.block.rules.items[0].site.slice()); // 에이전트 탭 — 지금 페이지의 사이트
    const last = try gpa.dupe(u8, "https://agent.test/page");
    if (s.last_url) |u| gpa.free(u);
    s.last_url = last;
    outbox_pending.clearRetainingCapacity();
    apply(gpa, .{ .browser_created = 91 }, 0);
    var buf: [16]Message = undefined;
    const got = blockFrames(&buf);
    try std.testing.expectEqual(@as(usize, 4), got.len);
    try std.testing.expect(got[0] == .net_watch and got[1] == .net_record and got[2] == .net_block and got[3] == .navigate);
    try std.testing.expect(!got[3].navigate.user);
    try std.testing.expectEqual(@as(u8, 1), got[2].net_block.count);
    outbox_pending.clearRetainingCapacity();
    userNavigate(gpa, 91, "https://agent.test/typed");
    navAction(gpa, 91, .back);
    try std.testing.expect(agentNavigate(gpa, 91, "https://agent.test/agent"));
    const nav = blockFrames(&buf);
    try std.testing.expectEqual(@as(usize, 3), nav.len);
    try std.testing.expect(nav[0].navigate.user and nav[1].nav_action.user and !nav[2].navigate.user);
}

test "W9d③: error_page 의 막은 규칙 — 에이전트 이동은 blocked 로 끝나고(loaded 거짓), 사용자가 마지막으로 몬 탭이면 한 번 알린다, 「적용 안 됨」 표시는 문서마다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{92});
    const s = surfaces.getPtr(92).?;
    // 규칙이 있는 탭이다(막힌 이동은 규칙이 있어야 온다 — 알림은 규칙 세대마다 한 번).
    var why: block_mod.Failure = undefined;
    _ = try s.block.apply(gpa, .{ .owner = 5, .action = .add, .patterns = &.{"https://a.test/blk*"}, .site = "a.test" }, &why);
    try std.testing.expect(agentNavigate(gpa, 92, "https://a.test/blk"));
    apply(gpa, .{ .error_page = .{ .browser = 92, .error_code = -20, .blocked_rule = 4 } }, 0);
    const st = agentNavState(92).?;
    try std.testing.expect(st.done and !st.loaded and st.blocked_rule == 4);
    try std.testing.expect(!takeBlockNotice(92)); // 에이전트가 마지막으로 몰았다
    endAgentNav(92);
    s.user_action_ms = monotonicNow() + 1; // 사용자가 그 뒤에 몰았다
    apply(gpa, .{ .error_page = .{ .browser = 92, .error_code = -2, .blocked_rule = 5 } }, 0);
    try std.testing.expect(takeBlockNotice(92));
    try std.testing.expect(!takeBlockNotice(92)); // 한 번
    apply(gpa, .{ .error_page = .{ .browser = 92, .error_code = -2, .blocked_rule = 5 } }, 0);
    try std.testing.expect(!takeBlockNotice(92)); // 같은 세대에서 다시 막혀도 다시 띄우지 않는다(20 회 검증 B N5)
    apply(gpa, .{ .error_page = .{ .browser = 92, .error_code = -105 } }, 0); // 막기와 무관한 오류 — 알리지 않는다
    try std.testing.expect(!takeBlockNotice(92));
    var h: ws.message.NetBlockHits = .{ .browser = 92, .sw_shared_with_unruled_tab = true };
    apply(gpa, .{ .net_block_hits = h }, 0);
    try std.testing.expect(s.block.sw_shared_doc);
    apply(gpa, .{ .page_started = 92 }, 0);
    try std.testing.expect(!s.block.sw_shared_doc);
    h.count = 0;
}

test "W9d③: grant 동기화가 주인을 잃은 규칙·엄격을 버리고 다시 보낸다, 사용자 탭의 규칙 사이트는 grant 호스트, 지켜보기가 끝나면 ⊘ 가 사라진다, 규칙이 있는 탭을 사용자가 처음 몰면 알린다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{93});
    apply(gpa, .{ .url_changed = .{ .browser = 93, .url = "https://app.example.test/x" } }, 0);
    networkSync(&.{.{ .tab = 93, .who = 7, .host = "example.test", .pane = 6 }});
    networkBlockSync(&.{.{ .tab = 93, .who = 27, .host = "example.test", .pane = 6 }});
    const a = try networkBlock(gpa, 93, .{ .pane = 6, .any_host = false, .grant_host = "example.test", .action = .add, .patterns = &.{"https://cdn.test/*"} });
    switch (a) {
        .ok => |json| gpa.free(json),
        .fail => return error.TestUnexpectedResult,
    }
    const st = try networkBlock(gpa, 93, .{ .pane = 6, .any_host = false, .grant_host = "example.test", .action = .strict, .on = true });
    switch (st) {
        .ok => |json| gpa.free(json),
        .fail => return error.TestUnexpectedResult,
    }
    const s = surfaces.getPtr(93).?;
    try std.testing.expectEqualStrings("example.test", s.block.rules.items[0].site.slice()); // 사용자 탭 — grant 호스트
    try std.testing.expectEqualStrings("example.test", s.block.strict_site.slice());
    try std.testing.expectEqual(@as(u32, 1), blockSummary(93, 6).rules);
    try std.testing.expect(blockSummary(93, 6).strict);
    // 사용자가 처음 몬다 — 한 번 알린다.
    navAction(gpa, 93, .reload);
    try std.testing.expect(takeBlockNotice(93));
    navAction(gpa, 93, .reload);
    try std.testing.expect(!takeBlockNotice(93));
    // 다른 호스트로 다시 허용 — 규칙·엄격은 그 사이트에 묶여 있었다 — 버리고 다시 보낸다.
    outbox_pending.clearRetainingCapacity();
    networkBlockSync(&.{.{ .tab = 93, .who = 28, .host = "bank.test", .pane = 6 }});
    try std.testing.expect(networkBlocking(93) == null);
    var buf: [16]Message = undefined;
    const got = blockFrames(&buf);
    try std.testing.expect(got.len == 1 and got[0] == .net_block and got[0].net_block.count == 0 and got[0].net_block.strict_site.len == 0);
    // 다시 두고 — 지켜보기가 끝나면(마지막 네트워크 grant) 사라진다(sidecar 는 지켜보기 끔에 버린다 — 따로 보내지 않는다).
    networkBlockSync(&.{.{ .tab = 93, .who = 27, .host = "example.test", .pane = 6 }});
    const b = try networkBlock(gpa, 93, .{ .pane = 6, .any_host = false, .grant_host = "example.test", .action = .add, .patterns = &.{"https://cdn.test/*"} });
    switch (b) {
        .ok => |json| gpa.free(json),
        .fail => return error.TestUnexpectedResult,
    }
    try std.testing.expect(networkBlocking(93) != null);
    outbox_pending.clearRetainingCapacity();
    networkSync(&.{});
    try std.testing.expect(networkBlocking(93) == null);
    for (blockFrames(&buf)) |m| try std.testing.expect(m != .net_block);
    // 지켜보지 않는 탭 — needs_network_permission.
    const c = try networkBlock(gpa, 93, .{ .pane = 6, .any_host = false, .grant_host = "example.test", .action = .list });
    try std.testing.expectEqualStrings("needs_network_permission", c.fail.reason);
}

test "W9d③ 변이: 같은 출처를 보이는 규칙 없는 탭이 있으면 결과가 나눔을 말한다, Grants 줄의 엄격은 켠 pane 에만, 오류 페이지도 문서 경계, 기록 없이 막은 수는 목록에 붙는다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{ 94, 95 });
    apply(gpa, .{ .url_changed = .{ .browser = 94, .url = "https://s.test/a" } }, 0);
    apply(gpa, .{ .url_changed = .{ .browser = 95, .url = "https://s.test/b" } }, 0);
    networkSync(&.{.{ .tab = 94, .who = 7, .any_host = true, .pane = 5 }});
    networkBlockSync(&.{.{ .tab = 94, .who = 27, .any_host = true, .pane = 5 }});
    const a = try networkBlock(gpa, 94, .{ .pane = 5, .any_host = true, .action = .add, .patterns = &.{"https://s.test/sw/*"} });
    switch (a) {
        .ok => |json| {
            defer gpa.free(json);
            // 탭 95 가 같은 출처를 보이고 규칙이 없다 — 서비스 워커의 요청은 막히지 않는다고 미리 말한다.
            try std.testing.expect(std.mem.indexOf(u8, json, "\"shared_with_unruled_tab\":true") != null);
        },
        .fail => return error.TestUnexpectedResult,
    }
    const st = try networkBlock(gpa, 94, .{ .pane = 5, .any_host = true, .action = .strict, .on = true });
    switch (st) {
        .ok => |json| gpa.free(json),
        .fail => return error.TestUnexpectedResult,
    }
    try std.testing.expect(blockSummary(94, 5).strict);
    try std.testing.expect(!blockSummary(94, 6).strict); // 다른 pane 의 줄에는 엄격이 없다
    // 오류 페이지(막기와 무관해도)는 새 문서 — 「적용 안 됨」 표시를 지운다.
    const s = surfaces.getPtr(94).?;
    apply(gpa, .{ .net_block_hits = .{ .browser = 94, .unrecorded = 3, .sw_shared_with_unruled_tab = true } }, 0);
    try std.testing.expect(s.block.sw_shared_doc);
    apply(gpa, .{ .error_page = .{ .browser = 94, .error_code = -105 } }, 0);
    try std.testing.expect(!s.block.sw_shared_doc);
    // 문을 지나지 못해 기록 없이 막은 수 — 목록 결과에 붙는다.
    const json = try networkList(gpa, 94, .{ .who = 7, .pane = 5 }, .{ .page_size = 200 });
    defer gpa.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"blocked_unrecorded\":3") != null);
}

// ── W9d③ v20b(적대 검증 11–20 회차, 검증자 B) — web_osr 배선 ──

fn v20bBlockOk(gpa: std.mem.Allocator, id: u64, req: BlockRequest) ![]const u8 {
    const a = try networkBlock(gpa, id, req);
    switch (a) {
        .ok => |json| return json,
        .fail => |f| {
            std.debug.print("v20b unexpected fail {s}: {s}\n", .{ f.reason, f.message });
            return error.TestUnexpectedResult;
        },
    }
}

test "W9d③ v20b R15a: sidecar 가 다시 떠도 — 규칙·엄격이 같은 세대로 다시 가고(재생 이동 앞), 수는 이어 누적되고, 확인 전에는 sent, 만들어지는 중의 바꾸기는 만들어진 뒤 마지막 세대로" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{96});
    const s = surfaces.getPtr(96).?;
    apply(gpa, .{ .url_changed = .{ .browser = 96, .url = "https://agent.test/" } }, 0);
    networkSync(&.{.{ .tab = 96, .who = 7, .any_host = true, .pane = 5 }});
    networkBlockSync(&.{.{ .tab = 96, .who = 27, .any_host = true, .pane = 5 }});
    gpa.free(try v20bBlockOk(gpa, 96, .{ .pane = 5, .any_host = true, .action = .add, .patterns = &.{"https://agent.test/blk/*"} }));
    gpa.free(try v20bBlockOk(gpa, 96, .{ .pane = 5, .any_host = true, .action = .strict, .on = true }));
    const gen = s.block.gen;
    apply(gpa, .{ .net_block_state = .{ .browser = 96, .generation = gen, .ok = true, .strict = .on } }, 0);
    var h: ws.message.NetBlockHits = .{ .browser = 96, .count = 1 };
    h.entries[0] = .{ .rule_id = 1, .hits = 3 };
    apply(gpa, .{ .net_block_hits = h }, 0);
    {
        const j = try v20bBlockOk(gpa, 96, .{ .pane = 5, .any_host = true, .action = .list });
        defer gpa.free(j);
        try std.testing.expect(std.mem.indexOf(u8, j, "\"state\":\"active\"") != null and std.mem.indexOf(u8, j, "\"hits\":3") != null);
    }
    // 재시작.
    const last = try gpa.dupe(u8, "https://agent.test/blk/page");
    if (s.last_url) |u| gpa.free(u);
    s.last_url = last;
    outbox_pending.clearRetainingCapacity();
    apply(gpa, .{ .browser_created = 96 }, 0);
    var buf: [16]Message = undefined;
    const got = blockFrames(&buf);
    try std.testing.expect(got.len == 3 and got[0] == .net_watch and got[1] == .net_block and got[2] == .navigate);
    try std.testing.expectEqual(gen, got[1].net_block.generation);
    try std.testing.expectEqualStrings("agent.test", got[1].net_block.strict_site);
    try std.testing.expect(!got[2].navigate.user); // 재생 이동은 사람의 이동이 아니다
    {
        const j = try v20bBlockOk(gpa, 96, .{ .pane = 5, .any_host = true, .action = .list });
        defer gpa.free(j);
        try std.testing.expect(std.mem.indexOf(u8, j, "\"state\":\"sent\"") != null);
        // B N3: 엄격도 확인 전에는 sent(옛 프로세스의 on 이 남지 않는다).
        try std.testing.expect(std.mem.indexOf(u8, j, "\"state\":\"sent\",\"covers_cross_site_iframes\"") != null);
    }
    h.entries[0].hits = 2;
    apply(gpa, .{ .net_block_hits = h }, 0);
    apply(gpa, .{ .net_block_state = .{ .browser = 96, .generation = gen, .ok = true, .strict = .on } }, 0);
    {
        const j = try v20bBlockOk(gpa, 96, .{ .pane = 5, .any_host = true, .action = .list });
        defer gpa.free(j);
        try std.testing.expect(std.mem.indexOf(u8, j, "\"hits\":5") != null and std.mem.indexOf(u8, j, "\"state\":\"active\"") != null);
    }
    // 브라우저가 없는 사이(만들어지는 중)의 바꾸기 — 보내지 않고, 만들어진 뒤 마지막 세대 하나로.
    s.created = false;
    outbox_pending.clearRetainingCapacity();
    gpa.free(try v20bBlockOk(gpa, 96, .{ .pane = 5, .any_host = true, .action = .add, .patterns = &.{"https://agent.test/two/*"} }));
    gpa.free(try v20bBlockOk(gpa, 96, .{ .pane = 5, .any_host = true, .action = .remove, .rules = &.{1} }));
    try std.testing.expectEqual(@as(usize, 0), blockFrames(&buf).len);
    s.created = true;
    apply(gpa, .{ .browser_created = 96 }, 0);
    const got2 = blockFrames(&buf);
    var nb_count: usize = 0;
    for (got2) |m| if (m == .net_block) {
        nb_count += 1;
        try std.testing.expectEqual(s.block.gen, m.net_block.generation);
        try std.testing.expectEqual(@as(u8, 1), m.net_block.count);
        try std.testing.expectEqualStrings("https://agent.test/two/*", m.net_block.rules[0].pattern);
    };
    try std.testing.expectEqual(@as(usize, 1), nb_count);
}

test "W9d③ v20b R12b: 철회 차례 — 마지막 네트워크 grant 가 사라지면 net_watch 끔(규칙은 sidecar 가 버린다)·⊘ 사라짐·늦게 온 수는 버림, 다른 pane 이 지켜보면 주인 잃은 규칙만 빠진 net_block" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{97});
    const s = surfaces.getPtr(97).?;
    apply(gpa, .{ .url_changed = .{ .browser = 97, .url = "https://app.test/" } }, 0);
    networkSync(&.{ .{ .tab = 97, .who = 7, .host = "app.test", .pane = 5 }, .{ .tab = 97, .who = 8, .host = "app.test", .pane = 6 } });
    networkBlockSync(&.{ .{ .tab = 97, .who = 27, .host = "app.test", .pane = 5 }, .{ .tab = 97, .who = 28, .host = "app.test", .pane = 6 } });
    gpa.free(try v20bBlockOk(gpa, 97, .{ .pane = 5, .any_host = false, .grant_host = "app.test", .action = .add, .patterns = &.{"https://cdn.test/a/*"} }));
    gpa.free(try v20bBlockOk(gpa, 97, .{ .pane = 6, .any_host = false, .grant_host = "app.test", .action = .add, .patterns = &.{"https://cdn.test/b/*"} }));
    // pane 5 의 네트워크 grant 만 철회 — pane 6 이 지켜본다.
    outbox_pending.clearRetainingCapacity();
    networkSync(&.{.{ .tab = 97, .who = 8, .host = "app.test", .pane = 6 }});
    networkBlockSync(&.{ .{ .tab = 97, .who = 27, .host = "app.test", .pane = 5 }, .{ .tab = 97, .who = 28, .host = "app.test", .pane = 6 } });
    var buf: [16]Message = undefined;
    var got = blockFrames(&buf);
    var sent_rules: ?u8 = null;
    for (got) |m| if (m == .net_block) {
        sent_rules = m.net_block.count;
        try std.testing.expectEqualStrings("https://cdn.test/b/*", m.net_block.rules[0].pattern);
    };
    try std.testing.expectEqual(@as(?u8, 1), sent_rules);
    try std.testing.expectEqual(@as(usize, 1), networkBlocking(97).?.rules);
    // 마지막 네트워크 grant 도 사라진다.
    outbox_pending.clearRetainingCapacity();
    networkSync(&.{});
    networkBlockSync(&.{ .{ .tab = 97, .who = 27, .host = "app.test", .pane = 5 }, .{ .tab = 97, .who = 28, .host = "app.test", .pane = 6 } });
    got = blockFrames(&buf);
    var watch_off = false;
    for (got) |m| switch (m) {
        .net_watch => |w| watch_off = !w.on,
        .net_block => return error.NetBlockAfterWatchOff,
        else => {},
    };
    try std.testing.expect(watch_off);
    try std.testing.expect(networkBlocking(97) == null);
    // 늦게 온 수·오류 페이지 — 버리거나(수) 이동만 끝낸다.
    var h: ws.message.NetBlockHits = .{ .browser = 97, .unrecorded = 4, .count = 1 };
    h.entries[0] = .{ .rule_id = 2, .hits = 9 };
    apply(gpa, .{ .net_block_hits = h }, 0);
    try std.testing.expect(s.block.rules.items.len == 0);
    try std.testing.expectEqual(@as(u64, 0), s.block.unrecorded); // B N4: 모두 버린 세대의 늦은 수는 버린다
    // 다시 지켜보면 규칙은 돌아오지 않는다.
    outbox_pending.clearRetainingCapacity();
    networkSync(&.{.{ .tab = 97, .who = 9, .host = "app.test", .pane = 6 }});
    try std.testing.expect(networkBlocking(97) == null);
    for (blockFrames(&buf)) |m| if (m == .net_block) return error.UnexpectedNetBlock;
}

test "W9d③ v20b R18a: 사용자 알림 — 몰기는 세대마다 한 번, 같은 세대에서 막힌 주 프레임이 두 번이면 몇 번인가, 에이전트가 마지막이면 없음, 규칙 없는 탭은 없음(대조)" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{ 98, 99 });
    const s = surfaces.getPtr(98).?;
    apply(gpa, .{ .url_changed = .{ .browser = 98, .url = "https://agent.test/" } }, 0);
    networkSync(&.{.{ .tab = 98, .who = 7, .any_host = true, .pane = 5 }});
    networkBlockSync(&.{.{ .tab = 98, .who = 27, .any_host = true, .pane = 5 }});
    // 대조: 규칙 없는 탭(99)을 몰면 알림 없음.
    navAction(gpa, 99, .reload);
    try std.testing.expect(!takeBlockNotice(99));
    gpa.free(try v20bBlockOk(gpa, 98, .{ .pane = 5, .any_host = true, .action = .add, .patterns = &.{"https://agent.test/blk/*"} }));
    navAction(gpa, 98, .reload);
    try std.testing.expect(takeBlockNotice(98));
    navAction(gpa, 98, .reload);
    try std.testing.expect(!takeBlockNotice(98));
    gpa.free(try v20bBlockOk(gpa, 98, .{ .pane = 5, .any_host = true, .action = .add, .patterns = &.{"https://agent.test/two/*"} }));
    navAction(gpa, 98, .back);
    try std.testing.expect(takeBlockNotice(98)); // 새 세대 — 다시 한 번
    // 같은 세대에서 사용자가 몬 이동이 두 번 막힌다(링크).
    s.user_action_ms = monotonicNow() + 10;
    var notices: usize = 0;
    for (0..2) |_| {
        apply(gpa, .{ .error_page = .{ .browser = 98, .error_code = -20, .blocked_rule = 1 } }, 0);
        notices += @intFromBool(takeBlockNotice(98));
    }
    try std.testing.expectEqual(@as(usize, 0), notices); // B N5: 이 세대는 몰 때 이미 알렸다 — 막힌 주 프레임마다 다시 띄우지 않는다
    // 에이전트가 마지막으로 몰았다 — 알림 없음.
    s.agent_input_ms = s.user_action_ms + 10;
    apply(gpa, .{ .error_page = .{ .browser = 98, .error_code = -20, .blocked_rule = 1 } }, 0);
    try std.testing.expect(!takeBlockNotice(98));
    // 막기와 무관한 오류(-20 이지만 규칙 0 — 다른 확장)는 알리지 않는다.
    s.user_action_ms = s.agent_input_ms + 10;
    apply(gpa, .{ .error_page = .{ .browser = 98, .error_code = -20 } }, 0);
    try std.testing.expect(!takeBlockNotice(98));
}

test "W9d③ v20b R16c: 두 pane — 목록의 block_pattern 은 주인에게만(둘째 pane 은 번호만), Grants 줄의 수·엄격은 pane 마다, ⊘ 의 수는 합, 결과는 남의 규칙도 보인다(other_pane — 2026-11-17 A2)" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{100});
    apply(gpa, .{ .url_changed = .{ .browser = 100, .url = "https://app.test/" } }, 0);
    networkSync(&.{ .{ .tab = 100, .who = 7, .any_host = true, .pane = 5 }, .{ .tab = 100, .who = 8, .host = "app.test", .pane = 6 } });
    networkBlockSync(&.{ .{ .tab = 100, .who = 27, .any_host = true, .pane = 5 }, .{ .tab = 100, .who = 28, .host = "app.test", .pane = 6 } });
    gpa.free(try v20bBlockOk(gpa, 100, .{ .pane = 5, .any_host = true, .action = .add, .patterns = &.{ "https://t.test/a/*", "https://t.test/b/*" } }));
    gpa.free(try v20bBlockOk(gpa, 100, .{ .pane = 6, .any_host = false, .grant_host = "app.test", .action = .add, .patterns = &.{"https://t.test/c/*"} }));
    gpa.free(try v20bBlockOk(gpa, 100, .{ .pane = 6, .any_host = false, .grant_host = "app.test", .action = .strict, .on = true }));
    try std.testing.expectEqual(@as(usize, 3), networkBlocking(100).?.rules);
    try std.testing.expectEqual(@as(u32, 2), blockSummary(100, 5).rules);
    try std.testing.expect(!blockSummary(100, 5).strict);
    try std.testing.expectEqual(@as(u32, 1), blockSummary(100, 6).rules);
    try std.testing.expect(blockSummary(100, 6).strict);
    try std.testing.expectEqual(@as(u32, 0), blockSummary(100, 7).rules);
    // 막힌 요청 — 규칙 1(pane 5 의 것).
    apply(gpa, .{ .net_begin = .{ .browser = 100, .request = 1, .url = "https://t.test/a/px", .host = "t.test", .site = "app.test", .method = "GET" } }, 0);
    apply(gpa, .{ .net_end = .{ .browser = 100, .request = 1, .outcome = .failed, .error_code = -20, .flags = .{ .blocked = true }, .rule_id = 1 } }, 0);
    for ([_]struct { who: u64, pane: u64, host: []const u8, bound: bool, want_pattern: bool }{
        .{ .who = 7, .pane = 5, .host = "", .bound = false, .want_pattern = true },
        .{ .who = 8, .pane = 6, .host = "app.test", .bound = true, .want_pattern = false },
    }) |c| {
        const j = try networkList(gpa, 100, .{ .who = c.who, .pane = c.pane, .grant_host = c.host, .host_bound = c.bound }, .{ .page_size = 50, .blocked = true });
        defer gpa.free(j);
        try std.testing.expectEqual(c.want_pattern, std.mem.indexOf(u8, j, "\"block_pattern\"") != null);
    }
    // pane 6 의 결과 — 다른 pane 의 규칙 2 개도 보인다(other_pane), 엄격은 제 것.
    const j6 = try v20bBlockOk(gpa, 100, .{ .pane = 6, .any_host = false, .grant_host = "app.test", .action = .list });
    defer gpa.free(j6);
    try std.testing.expect(std.mem.indexOf(u8, j6, "\"other_rules\":2") != null and std.mem.indexOf(u8, j6, "t.test/a/") != null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, j6, "\"other_pane\":true")); // 규칙 둘 — 엄격은 제 것
    const j5 = try v20bBlockOk(gpa, 100, .{ .pane = 5, .any_host = true, .action = .list });
    defer gpa.free(j5);
    try std.testing.expect(std.mem.indexOf(u8, j5, "\"other_rules\":1") != null and std.mem.indexOf(u8, j5, "\"other_pane\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, j5, "t.test/c/") != null); // 남의 패턴도 보인다(2026-11-17 A2)
}

test "W9d③ 20 회 검증 B DEF-2: 만들지 못한 net_block 은 보낸 것으로 적지 않는다 — 결과는 failed(엄격도), 고친 다음 세대는 간다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{102});
    const s = surfaces.getPtr(102).?;
    apply(gpa, .{ .url_changed = .{ .browser = 102, .url = "https://agent.test/" } }, 0);
    networkSync(&.{.{ .tab = 102, .who = 7, .any_host = true, .pane = 5 }});
    networkBlockSync(&.{.{ .tab = 102, .who = 27, .any_host = true, .pane = 5 }});
    var why: block_mod.Failure = undefined;
    _ = try s.block.apply(gpa, .{ .owner = 5, .action = .strict, .on = true, .site = "agent.test" }, &why);
    // 넣을 때의 검사를 지나지 못했을 사이트를 직접 심는다(닿지 않아야 하는 갈래 — codec 이 거절한다).
    try s.block.rules.append(gpa, .{ .id = 9, .owner = 5, .site = .init("a b.test") });
    s.block.rules.items[s.block.rules.items.len - 1].pattern_len = @intCast((try std.fmt.bufPrint(&s.block.rules.items[s.block.rules.items.len - 1].pattern_buf, "https://agent.test/x", .{})).len);
    s.block.gen += 1;
    outbox_pending.clearRetainingCapacity();
    sendNetBlock(gpa, 102, s);
    var buf: [16]Message = undefined;
    for (blockFrames(&buf)) |m| if (m == .net_block) return error.SentUnencodable;
    try std.testing.expect(s.block.sent_gen != s.block.gen and s.block.strict_state == .failed);
    const j = try s.block.resultJson(gpa, 5, .{}, "agent.test", true, false);
    defer gpa.free(j);
    try std.testing.expect(std.mem.indexOf(u8, j, "\"state\":\"failed\"") != null);
    // 고친 다음 세대(나쁜 규칙을 지운다)는 간다.
    _ = s.block.rules.pop();
    s.block.gen += 1;
    sendNetBlock(gpa, 102, s);
    var sent: usize = 0;
    for (blockFrames(&buf)) |m| if (m == .net_block) {
        sent += 1;
    };
    try std.testing.expectEqual(@as(usize, 1), sent);
    try std.testing.expectEqual(s.block.gen, s.block.sent_gen);
}

// ── W9d③ 2 차 20 회 검증 11–20 회차(검증자 B2 — 6077ecc4c 를 다시 친 시험을 고친 뒤의 답으로 단언) ──

test "W9d③ v20b2 R13 NEW-2: 설정 끔 동안 sidecar 가 보낸 서비스 워커 수·다른 사이트 리다이렉트 수는 적지 않는다 — 나중에 켜도 보이지 않는다, 켬 동안의 수는 끄면 지운다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    const saved_full = net_full;
    defer net_full = saved_full;
    try testSurfaces(gpa, &.{110});
    const s = surfaces.getPtr(110).?;
    apply(gpa, .{ .url_changed = .{ .browser = 110, .url = "https://agent.test/" } }, 0);
    networkSync(&.{.{ .tab = 110, .who = 7, .any_host = true, .pane = 5 }});
    networkBlockSync(&.{.{ .tab = 110, .who = 27, .any_host = true, .pane = 5 }});
    gpa.free(try v20bBlockOk(gpa, 110, .{ .pane = 5, .any_host = true, .action = .add, .patterns = &.{"https://agent.test/sw/*"} }));
    gpa.free(try v20bBlockOk(gpa, 110, .{ .pane = 5, .any_host = true, .action = .strict, .on = true }));
    setNetworkFull(false);
    var h: ws.message.NetBlockHits = .{ .browser = 110, .generation = s.block.gen, .strict_redirect_bypassed = 2, .count = 1 };
    h.entries[0] = .{ .rule_id = 1, .hits = 1, .sw_hits = 5, .sw_not_applied = 6 };
    apply(gpa, .{ .net_block_hits = h }, 0);
    const off = try v20bBlockOk(gpa, 110, .{ .pane = 5, .any_host = true, .action = .list });
    defer gpa.free(off);
    try std.testing.expect(std.mem.indexOf(u8, off, "sw_hits") == null and std.mem.indexOf(u8, off, "redirects_bypassed_other_site") == null);
    setNetworkFull(true);
    const on = try v20bBlockOk(gpa, 110, .{ .pane = 5, .any_host = true, .action = .list });
    defer gpa.free(on);
    try std.testing.expect(std.mem.indexOf(u8, on, "\"sw_hits\":0,\"sw_not_applied\":0") != null and std.mem.indexOf(u8, on, "\"redirects_bypassed_other_site\":0") != null);
    try std.testing.expect(std.mem.indexOf(u8, on, "\"hits\":1") != null); // 탭 길의 수는 설정과 무관하게 적는다
    // 켬 동안의 수는 적고, 끄면 지운다(W9d② 의 본문처럼) — 다시 켜도 없다.
    var h2: ws.message.NetBlockHits = .{ .browser = 110, .generation = s.block.gen, .strict_redirect_bypassed = 1, .count = 1 };
    h2.entries[0] = .{ .rule_id = 1, .sw_hits = 3 };
    apply(gpa, .{ .net_block_hits = h2 }, 0);
    try std.testing.expect(s.block.rules.items[0].sw_hits == 3 and s.block.strict_redirect_bypassed == 1);
    setNetworkFull(false);
    setNetworkFull(true);
    try std.testing.expect(s.block.rules.items[0].sw_hits == 0 and s.block.strict_redirect_bypassed == 0 and s.block.rules.items[0].hits == 1);
}

test "W9d③ v20b2 R15 N-d: 만들지 못한 세대(failed) 뒤 바른 세대가 가면 — 확인 전에는 규칙·엄격 모두 sent, 확인 뒤 active·on" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{111});
    const s = surfaces.getPtr(111).?;
    apply(gpa, .{ .url_changed = .{ .browser = 111, .url = "https://agent.test/" } }, 0);
    networkSync(&.{.{ .tab = 111, .who = 7, .any_host = true, .pane = 5 }});
    networkBlockSync(&.{.{ .tab = 111, .who = 27, .any_host = true, .pane = 5 }});
    gpa.free(try v20bBlockOk(gpa, 111, .{ .pane = 5, .any_host = true, .action = .strict, .on = true }));
    apply(gpa, .{ .net_block_state = .{ .browser = 111, .generation = s.block.gen, .ok = true, .strict = .on } }, 0);
    try s.block.rules.append(gpa, .{ .id = 9, .owner = 5, .site = .init("a b.test") });
    s.block.rules.items[0].pattern_len = @intCast((try std.fmt.bufPrint(&s.block.rules.items[0].pattern_buf, "https://agent.test/x", .{})).len);
    s.block.gen += 1;
    sendNetBlock(gpa, 111, s);
    // 고친 다음 바꾸기는 op 길로(나쁜 규칙 9 는 pane 5 의 것 — remove).
    const fixed = try v20bBlockOk(gpa, 111, .{ .pane = 5, .any_host = true, .action = .remove, .rules = &.{9} });
    defer gpa.free(fixed);
    try std.testing.expect(std.mem.indexOf(u8, fixed, "\"state\":\"sent\",\"strict\"") != null and std.mem.indexOf(u8, fixed, "\"state\":\"failed\"") == null);
    apply(gpa, .{ .net_block_state = .{ .browser = 111, .generation = s.block.gen, .ok = true, .strict = .on } }, 0);
    const acked = try v20bBlockOk(gpa, 111, .{ .pane = 5, .any_host = true, .action = .list });
    defer gpa.free(acked);
    try std.testing.expect(std.mem.indexOf(u8, acked, "\"state\":\"active\"") != null and std.mem.indexOf(u8, acked, "\"state\":\"on\"") != null);
}

test "W9d③ v20b2 R12 N-e: 막힌 주 프레임의 알림이 걸린 뒤 그 규칙의 grant 를 철회하면 알림을 띄우지 않는다, 다시 규칙을 넣고 몰면 다시 알린다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{112});
    const s = surfaces.getPtr(112).?;
    apply(gpa, .{ .url_changed = .{ .browser = 112, .url = "https://agent.test/" } }, 0);
    networkSync(&.{.{ .tab = 112, .who = 7, .any_host = true, .pane = 5 }});
    networkBlockSync(&.{.{ .tab = 112, .who = 27, .any_host = true, .pane = 5 }});
    gpa.free(try v20bBlockOk(gpa, 112, .{ .pane = 5, .any_host = true, .action = .add, .patterns = &.{"https://agent.test/blk/*"} }));
    s.user_action_ms = monotonicNow() + 10;
    apply(gpa, .{ .error_page = .{ .browser = 112, .error_code = -20, .blocked_rule = 1 } }, 0);
    networkBlockSync(&.{}); // 철회 — 규칙이 사라진다
    try std.testing.expect(networkBlocking(112) == null);
    const pending_after_revoke = takeBlockNotice(112);
    try std.testing.expect(!pending_after_revoke);
    networkBlockSync(&.{.{ .tab = 112, .who = 28, .any_host = true, .pane = 5 }});
    gpa.free(try v20bBlockOk(gpa, 112, .{ .pane = 5, .any_host = true, .action = .add, .patterns = &.{"https://agent.test/blk/*"} }));
    navAction(gpa, 112, .reload);
    try std.testing.expect(takeBlockNotice(112));
}

// ── W9d③ 3 차 검증 11–20 회차(검증자 B3 — 8485a891e 의 2 차 고침을 친다) ──

fn v20cHits(gpa: std.mem.Allocator, id: u64, v: ws.message.NetBlockHits) void {
    var h = v;
    h.browser = id;
    apply(gpa, .{ .net_block_hits = h }, 0);
}

test "W9d③ v20c R13: 설정 끄고 켜기를 두 탭·sidecar 재시작과 섞는다 — 끄면 두 탭의 켬 동안 수를 지우고, 끈 동안 온 서비스 워커·나눔·다른 사이트 리다이렉트 수는 적지 않고(재시작 뒤에도), 탭 길 수·놓친 리다이렉트는 적고, 다시 켠 뒤의 수만 보인다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    const saved_full = net_full;
    defer net_full = saved_full;
    net_full = true;
    try testSurfaces(gpa, &.{ 120, 121 });
    for ([_]u64{ 120, 121 }) |id| apply(gpa, .{ .url_changed = .{ .browser = id, .url = "https://agent.test/" } }, 0);
    networkSync(&.{ .{ .tab = 120, .who = 7, .any_host = true, .pane = 5 }, .{ .tab = 121, .who = 8, .any_host = true, .pane = 6 } });
    networkBlockSync(&.{ .{ .tab = 120, .who = 27, .any_host = true, .pane = 5 }, .{ .tab = 121, .who = 28, .any_host = true, .pane = 6 } });
    gpa.free(try v20bBlockOk(gpa, 120, .{ .pane = 5, .any_host = true, .action = .add, .patterns = &.{"https://agent.test/sw/*"} }));
    gpa.free(try v20bBlockOk(gpa, 120, .{ .pane = 5, .any_host = true, .action = .strict, .on = true }));
    gpa.free(try v20bBlockOk(gpa, 121, .{ .pane = 6, .any_host = true, .action = .add, .patterns = &.{"https://agent.test/sw/*"} }));
    const a = surfaces.getPtr(120).?;
    const b = surfaces.getPtr(121).?;
    var h: ws.message.NetBlockHits = .{ .browser = 0, .generation = 0, .strict_redirect_missed = 1, .strict_redirect_bypassed = 1, .sw_shared_with_unruled_tab = true, .count = 1 };
    h.entries[0] = .{ .rule_id = 1, .hits = 2, .sw_hits = 3, .sw_not_applied = 4 };
    h.generation = a.block.gen;
    v20cHits(gpa, 120, h);
    h.generation = b.block.gen;
    v20cHits(gpa, 121, h);
    try std.testing.expect(a.block.rules.items[0].sw_hits == 3 and b.block.rules.items[0].sw_not_applied == 4 and a.block.strict_redirect_bypassed == 1 and a.block.sw_shared_doc);
    setNetworkFull(false);
    for ([_]*Surface{ a, b }) |s| try std.testing.expect(s.block.rules.items[0].sw_hits == 0 and s.block.rules.items[0].sw_not_applied == 0 and s.block.strict_redirect_bypassed == 0 and !s.block.sw_shared_doc and s.block.rules.items[0].hits == 2);
    try std.testing.expectEqual(@as(u64, 1), a.block.strict_redirect_missed); // 놓친 리다이렉트는 엄격 사이트의 일 — 설정과 무관
    // 끈 동안.
    h.generation = a.block.gen;
    v20cHits(gpa, 120, h);
    h.generation = b.block.gen;
    v20cHits(gpa, 121, h);
    // sidecar 재시작(끈 채) — 다시 보낸 세대로 오는 수도 같다.
    outbox_pending.clearRetainingCapacity();
    apply(gpa, .{ .browser_created = 120 }, 0);
    h.generation = a.block.gen;
    v20cHits(gpa, 120, h);
    for ([_]*Surface{ a, b }) |s| try std.testing.expect(s.block.rules.items[0].sw_hits == 0 and s.block.rules.items[0].sw_not_applied == 0 and s.block.strict_redirect_bypassed == 0 and !s.block.sw_shared_doc);
    try std.testing.expect(a.block.rules.items[0].hits == 6 and b.block.rules.items[0].hits == 4 and a.block.strict_redirect_missed == 3);
    setNetworkFull(true);
    {
        const j = try v20bBlockOk(gpa, 120, .{ .pane = 5, .any_host = true, .action = .list });
        defer gpa.free(j);
        std.testing.expect(std.mem.indexOf(u8, j, "\"hits\":6,\"sw_hits\":0,\"sw_not_applied\":0") != null and std.mem.indexOf(u8, j, "\"redirects_not_covered\":3,\"redirects_bypassed_other_site\":0") != null and std.mem.indexOf(u8, j, "\"not_applied_total\":0") != null) catch |e| {
            std.debug.print("v20c R13 list after on: {s}\n", .{j});
            return e;
        };
    }
    // 켠 뒤의 수만.
    h.generation = b.block.gen;
    h.entries[0].sw_hits = 1;
    v20cHits(gpa, 121, h);
    try std.testing.expect(b.block.rules.items[0].sw_hits == 1 and b.block.rules.items[0].sw_not_applied == 4);
}

test "W9d③ v20c R12: 실제 동기화 길 — 주인 pane 의 네트워크 grant 만 사라짐(다른 pane 이 지켜봄)·block grant 만 철회로 탭이 비면 빈 net_block 을 보내고 수를 지우고 옛 세대의 늦은 수는 버린다, 다른 pane 의 다음 규칙 결과는 깨끗하다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{ 122, 123 });
    for ([_]u64{ 122, 123 }) |id| apply(gpa, .{ .url_changed = .{ .browser = id, .url = "https://agent.test/" } }, 0);
    const net_all = [_]NetworkGrant{ .{ .tab = 122, .who = 7, .any_host = true, .pane = 5 }, .{ .tab = 122, .who = 8, .host = "agent.test", .pane = 6 }, .{ .tab = 123, .who = 9, .any_host = true, .pane = 5 }, .{ .tab = 123, .who = 10, .host = "agent.test", .pane = 6 } };
    const block_all = [_]NetworkGrant{ .{ .tab = 122, .who = 27, .any_host = true, .pane = 5 }, .{ .tab = 122, .who = 28, .host = "agent.test", .pane = 6 }, .{ .tab = 123, .who = 29, .any_host = true, .pane = 5 }, .{ .tab = 123, .who = 30, .host = "agent.test", .pane = 6 } };
    networkSync(&net_all);
    networkBlockSync(&block_all);
    for ([_]u64{ 122, 123 }) |id| {
        gpa.free(try v20bBlockOk(gpa, id, .{ .pane = 5, .any_host = true, .action = .add, .patterns = &.{"https://agent.test/x/*"} }));
        gpa.free(try v20bBlockOk(gpa, id, .{ .pane = 5, .any_host = true, .action = .strict, .on = true }));
        v20cHits(gpa, id, .{ .browser = 0, .generation = surfaces.getPtr(id).?.block.gen, .unrecorded = 4, .skipped_unknown_page = 2, .strict_redirect_missed = 1, .strict_redirect_bypassed = 1 });
    }
    const old122 = surfaces.getPtr(122).?.block.gen;
    const old123 = surfaces.getPtr(123).?.block.gen;
    outbox_pending.clearRetainingCapacity();
    // 122: pane 5 의 네트워크 grant 만 사라진다(pane 6 이 지켜본다). 123: pane 5 의 block grant 만 사라진다.
    networkSync(&.{ net_all[1], net_all[2], net_all[3] });
    networkBlockSync(&.{ block_all[0], block_all[1], block_all[3] });
    var buf: [16]Message = undefined;
    var empties: usize = 0;
    for (blockFrames(&buf)) |m| if (m == .net_block and m.net_block.count == 0 and m.net_block.strict_site.len == 0) {
        empties += 1;
    };
    try std.testing.expectEqual(@as(usize, 2), empties);
    for ([_]u64{ 122, 123 }, [_]u32{ old122, old123 }) |id, old| {
        try std.testing.expect(networkBlocking(id) == null);
        v20cHits(gpa, id, .{ .browser = 0, .generation = old, .unrecorded = 7, .skipped_unknown_page = 3, .strict_redirect_missed = 2 });
        const j = try v20bBlockOk(gpa, id, .{ .pane = 6, .any_host = false, .grant_host = "agent.test", .action = .add, .patterns = &.{"https://agent.test/y/*"} });
        defer gpa.free(j);
        std.testing.expect(std.mem.indexOf(u8, j, "\"unrecorded\":0,\"skipped_unknown_page\":0") != null and std.mem.indexOf(u8, j, "\"redirects_not_covered\":0") != null and std.mem.indexOf(u8, j, "strict_redirect_gap") == null) catch |e| {
            std.debug.print("v20c R12 web_osr tab {d}: {s}\n", .{ id, j });
            return e;
        };
    }
}

test "W9d③ 3 차 검증 N-B3-c(B3 R12·R18): 알림이 걸린 뒤 철회로 탭이 비고 그 사이(같은 tick) 다른 pane 이 규칙을 넣으면 — 걸린(사라진 규칙의) 알림은 거두고, 사용자의 다음 몰기에 새 세대의 알림이 한 번 뜬다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{124});
    apply(gpa, .{ .url_changed = .{ .browser = 124, .url = "https://agent.test/" } }, 0);
    networkSync(&.{ .{ .tab = 124, .who = 7, .any_host = true, .pane = 5 }, .{ .tab = 124, .who = 8, .host = "agent.test", .pane = 6 } });
    networkBlockSync(&.{ .{ .tab = 124, .who = 27, .any_host = true, .pane = 5 }, .{ .tab = 124, .who = 28, .host = "agent.test", .pane = 6 } });
    gpa.free(try v20bBlockOk(gpa, 124, .{ .pane = 5, .any_host = true, .action = .add, .patterns = &.{"https://agent.test/blk/*"} }));
    const s = surfaces.getPtr(124).?;
    s.user_action_ms = monotonicNow() + 10;
    apply(gpa, .{ .error_page = .{ .browser = 124, .error_code = -20, .blocked_rule = 1 } }, 0);
    networkBlockSync(&.{.{ .tab = 124, .who = 28, .host = "agent.test", .pane = 6 }}); // pane 5 의 막기 철회 — 탭이 빈다
    try std.testing.expect(networkBlocking(124) == null);
    gpa.free(try v20bBlockOk(gpa, 124, .{ .pane = 6, .any_host = false, .grant_host = "agent.test", .action = .add, .patterns = &.{"https://agent.test/other/*"} }));
    try std.testing.expect(!takeBlockNotice(124)); // 전에는 옛 알림이 떴다(그 뒤 하나 더 — 둘)
    navAction(gpa, 124, .reload);
    try std.testing.expect(takeBlockNotice(124)); // 새 세대 — 한 번
    navAction(gpa, 124, .reload);
    try std.testing.expect(!takeBlockNotice(124));
}

test "W9d③ v20c R15: sidecar 재시작과 failed — 만들지 못한 탭은 재시작 뒤에도 net_block 없이 failed(재생 이동은 간다), 고친 바꾸기는 sent, 확인 전 재시작은 같은 세대로 sent, 옛 세대의 늦은 ok 는 무시, 지금 세대 ok 는 active·on; sidecar 의 strict failed 뒤 재시작은 strict sent" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{125});
    const s = surfaces.getPtr(125).?;
    apply(gpa, .{ .url_changed = .{ .browser = 125, .url = "https://agent.test/" } }, 0);
    networkSync(&.{.{ .tab = 125, .who = 7, .any_host = true, .pane = 5 }});
    networkBlockSync(&.{.{ .tab = 125, .who = 27, .any_host = true, .pane = 5 }});
    gpa.free(try v20bBlockOk(gpa, 125, .{ .pane = 5, .any_host = true, .action = .add, .patterns = &.{"https://agent.test/blk/*"} }));
    gpa.free(try v20bBlockOk(gpa, 125, .{ .pane = 5, .any_host = true, .action = .strict, .on = true }));
    apply(gpa, .{ .net_block_state = .{ .browser = 125, .generation = s.block.gen, .ok = true, .strict = .on } }, 0);
    // 닿지 않아야 하는 사이트를 심는다(DEF-2 의 갈래) — 만들지 못한다.
    try s.block.rules.append(gpa, .{ .id = 9, .owner = 5, .site = .init("a b.test") });
    s.block.rules.items[1].pattern_len = @intCast((try std.fmt.bufPrint(&s.block.rules.items[1].pattern_buf, "https://agent.test/x", .{})).len);
    s.block.gen += 1;
    sendNetBlock(gpa, 125, s);
    try std.testing.expect(s.block.strict_state == .failed);
    const last = try gpa.dupe(u8, "https://agent.test/page");
    if (s.last_url) |u| gpa.free(u);
    s.last_url = last;
    outbox_pending.clearRetainingCapacity();
    apply(gpa, .{ .browser_created = 125 }, 0);
    var buf: [16]Message = undefined;
    var saw_nav = false;
    for (blockFrames(&buf)) |m| switch (m) {
        .net_block => return error.SentUnencodableAfterRestart,
        .navigate => saw_nav = true,
        else => {},
    };
    try std.testing.expect(saw_nav);
    {
        const j = try v20bBlockOk(gpa, 125, .{ .pane = 5, .any_host = true, .action = .list });
        defer gpa.free(j);
        try std.testing.expect(std.mem.indexOf(u8, j, "\"state\":\"failed\",\"strict\"") != null and std.mem.indexOf(u8, j, "\"state\":\"failed\",\"covers_cross_site_iframes\"") != null);
    }
    const fixed = try v20bBlockOk(gpa, 125, .{ .pane = 5, .any_host = true, .action = .remove, .rules = &.{9} });
    gpa.free(fixed);
    const g = s.block.gen;
    try std.testing.expect(s.block.sent_gen == g and s.block.strict_state == .sent);
    // 확인 전 재시작 — 같은 세대로 다시, sent.
    outbox_pending.clearRetainingCapacity();
    apply(gpa, .{ .browser_created = 125 }, 0);
    var resent: ?u32 = null;
    for (blockFrames(&buf)) |m| if (m == .net_block) {
        resent = m.net_block.generation;
    };
    try std.testing.expectEqual(@as(?u32, g), resent);
    apply(gpa, .{ .net_block_state = .{ .browser = 125, .generation = g - 1, .ok = true, .strict = .on } }, 0); // 옛 세대
    try std.testing.expect(s.block.strict_state == .sent and s.block.acked_gen != g);
    apply(gpa, .{ .net_block_state = .{ .browser = 125, .generation = g, .ok = true, .strict = .on } }, 0);
    try std.testing.expect(s.block.strict_state == .on and s.block.acked_gen == g and s.block.acked_ok);
    // sidecar 의 strict failed(ok 참) 뒤 재시작 — 엄격도 sent 로 다시.
    apply(gpa, .{ .net_block_state = .{ .browser = 125, .generation = g, .ok = true, .strict = .failed } }, 0);
    try std.testing.expect(s.block.strict_state == .failed);
    outbox_pending.clearRetainingCapacity();
    apply(gpa, .{ .browser_created = 125 }, 0);
    try std.testing.expect(s.block.strict_state == .sent);
    apply(gpa, .{ .net_block_state = .{ .browser = 125, .generation = g, .ok = true, .strict = .on } }, 0);
    try std.testing.expect(s.block.strict_state == .on);
}

// ── W9d④: 가짜 응답 — maru 쪽 배선 ──
// 시험이 증명하는 것: 브라우저가 새로 만들어지면 지켜보기 → 본문 기록 → 막기 → 가짜(규칙 frame 들 → 맺음) → 재생 이동의 차례로 보내고 본문은 그
// 뒤에 새 번호로 창 안에서(handshake 뒤에만), 확인이 창을 연다, 사용자 탭의 규칙은 grant 호스트(실행 사이트도)·사람의 누름 표시를 싣는다, 기록의
// 주 프레임 문서 가짜가 에이전트 이동을 `mocked` 로 끝내고 사용자가 마지막으로 몬 탭이면 알린다, `browser` grant 철회·지켜보기 끝이 규칙과
// 본문 셈을 거둔다(▣ 가 사라진다).

fn mockFrames(out: []Message) []Message {
    var all: [64]Message = undefined;
    const n = sentFrames(&all);
    var k: usize = 0;
    for (all[0..n]) |m| switch (m) {
        .net_watch, .net_record, .net_block, .net_mock_rule, .net_mock_commit, .net_mock_body, .navigate => {
            if (k == out.len) break;
            out[k] = m;
            k += 1;
        },
        else => {},
    };
    return out[0..k];
}

test "W9d④: 보내기 차례 — browser_created 면 net_watch → net_record → net_block → net_mock_rule… → net_mock_commit → navigate, 본문은 그 뒤 새 번호로 창 안에서, 확인이 창을 연다" {
    const gpa = std.testing.allocator;
    state = .running;
    test_record_sends = true;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{191});
    const s = surfaces.getPtr(191).?;
    apply(gpa, .{ .url_changed = .{ .browser = 191, .url = "https://agent.test/" } }, 0);
    networkSync(&.{.{ .tab = 191, .who = 7, .any_host = true, .pane = 5, .birth = true }});
    networkBodySync(&.{.{ .tab = 191, .who = 17, .any_host = true, .pane = 5, .birth = true }});
    networkBlockSync(&.{.{ .tab = 191, .who = 27, .any_host = true, .pane = 5, .birth = true }});
    networkMockSync(&.{.{ .tab = 191, .who = 37, .any_host = true, .pane = 5, .birth = true }}, &.{.{ .tab = 191, .who = 0, .pane = 5 }});
    try networkRecord(191, true);
    switch (try networkBlock(gpa, 191, .{ .pane = 5, .any_host = true, .action = .add, .patterns = &.{"*://*.track.test/*"} })) {
        .ok => |json| gpa.free(json),
        .fail => return error.TestUnexpectedResult,
    }
    const body = try gpa.alloc(u8, 40 * 1024);
    defer gpa.free(body);
    @memset(body, 'b');
    switch (try networkMock(gpa, 191, .{ .pane = 5, .any_host = true, .action = .add, .pattern = "https://agent.test/api/*", .types = 1 << 13, .response = .{ .content_type = "application/json", .body = body } })) {
        .ok => |json| gpa.free(json),
        .fail => return error.TestUnexpectedResult,
    }
    switch (try networkMock(gpa, 191, .{ .pane = 5, .any_host = true, .action = .add, .pattern = "https://agent.test/empty", .types = 1 << 13 })) {
        .ok => |json| gpa.free(json),
        .fail => return error.TestUnexpectedResult,
    }
    try std.testing.expect(networkMocking(191) != null); // ▣ — sidecar 확인 전에도
    try std.testing.expectEqualStrings("agent.test", s.mock.rules.items[0].site.slice()); // 에이전트 탭 — 지금 페이지의 사이트
    try std.testing.expectEqual(@as(usize, 0), s.mock.rules.items[0].exec_site.slice().len); // 어느 호스트든 — 실행 사이트를 묻지 않는다
    try std.testing.expect(!s.mock.ruleWire(191, 0).flags.human_nav_real); // 에이전트 탭 — 사람의 누름 예외 없음(UD2)
    try std.testing.expectEqual(@as(usize, 40 * 1024), mock_budget.app_bytes);
    const old_body_id = s.mock.rules.items[0].body_id;
    const last = try gpa.dupe(u8, "https://agent.test/page");
    if (s.last_url) |u| gpa.free(u);
    s.last_url = last;
    outbox_pending.clearRetainingCapacity();
    apply(gpa, .{ .browser_created = 191 }, 0);
    var buf: [32]Message = undefined;
    const got = mockFrames(&buf);
    try std.testing.expect(got.len >= 7);
    try std.testing.expect(got[0] == .net_watch and got[1] == .net_record and got[2] == .net_block);
    try std.testing.expect(got[3] == .net_mock_rule and got[4] == .net_mock_rule and got[5] == .net_mock_commit and got[6] == .navigate);
    try std.testing.expectEqual(@as(u8, 2), got[5].net_mock_commit.count);
    const new_body_id = got[3].net_mock_rule.body_id;
    try std.testing.expect(new_body_id != 0 and new_body_id != old_body_id); // 다시 보내면 새 번호
    try std.testing.expectEqual(@as(u32, 0), got[4].net_mock_rule.body_id); // 빈 본문은 번호가 없다
    // 본문 — 창 안에서(16 KiB 조각 셋), 확인이 창을 연다.
    outbox_pending.clearRetainingCapacity();
    pumpMockBodies(gpa);
    const chunks = mockFrames(&buf);
    try std.testing.expectEqual(@as(usize, 3), chunks.len);
    for (chunks) |c| try std.testing.expect(c == .net_mock_body and c.net_mock_body.body_id == new_body_id and c.net_mock_body.total == 40 * 1024);
    try std.testing.expectEqual(@as(usize, 40 * 1024), mock_pump.in_flight);
    apply(gpa, .{ .net_mock_ack = .{ .browser = 191, .body_id = new_body_id, .received = 40 * 1024 } }, 0);
    try std.testing.expectEqual(@as(usize, 0), mock_pump.in_flight);
    // handshake 전에는 보내지 않는다(시작 중의 줄은 한 번에 쏟아진다).
    s.mock.resendAll(&mock_budget);
    s.mock.sent_gen = s.mock.gen; // 규칙은 보낸 것으로
    for (s.mock.rules.items) |*r| if (r.body.len != 0) try mock_pump.enqueue(gpa, 191, r.body_id, @intCast(r.body.len));
    state = .starting;
    outbox_pending.clearRetainingCapacity();
    pumpMockBodies(gpa);
    try std.testing.expectEqual(@as(usize, 0), mockFrames(&buf).len);
    state = .running;
}

test "W9d④: 주 프레임 문서 가짜가 에이전트 이동을 mocked 로 끝내고 사용자가 몬 탭이면 알린다, 사용자 탭 규칙은 grant 호스트·실행 사이트(사람의 누름 예외는 없다 — A8), browser grant 철회·지켜보기 끝이 규칙과 본문 셈을 거둔다" {
    const gpa = std.testing.allocator;
    state = .starting;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{192});
    const s = surfaces.getPtr(192).?;
    apply(gpa, .{ .url_changed = .{ .browser = 192, .url = "https://app.example.test/x" } }, 0);
    networkSync(&.{.{ .tab = 192, .who = 7, .host = "example.test", .pane = 6 }});
    networkMockSync(&.{.{ .tab = 192, .who = 37, .host = "example.test", .pane = 6 }}, &.{.{ .tab = 192, .who = 0, .pane = 6 }});
    switch (try networkMock(gpa, 192, .{ .pane = 6, .any_host = false, .grant_host = "example.test", .action = .add, .pattern = "https://app.example.test/doc", .response = .{ .content_type = "text/html; charset=utf-8", .body = "<p>m" } })) {
        .ok => |json| gpa.free(json),
        .fail => return error.TestUnexpectedResult,
    }
    const r = &s.mock.rules.items[0];
    try std.testing.expectEqualStrings("example.test", r.site.slice()); // 사용자 탭 — grant 호스트
    try std.testing.expectEqualStrings("example.test", r.exec_site.slice()); // 문서 가짜는 그 사이트 안에서만(M25)
    try std.testing.expect(!s.mock.ruleWire(192, 0).flags.human_nav_real); // 사용자 결정 2026-11-17 A8 — 사용자 탭 규칙도 사람의 누름 문서를 바꾼다(옛 Q2 예외 없음)
    try std.testing.expectEqual(@as(u32, 1), mockSummary(192, 6).rules);
    // 에이전트 이동 — 그 주 프레임 문서의 끝이 가짜였다.
    try std.testing.expect(agentNavigate(gpa, 192, "https://app.example.test/doc"));
    apply(gpa, .{ .net_begin = .{ .browser = 192, .request = 9, .flags = .{ .main_frame = true, .navigation = true }, .flags2 = .{ .mocked = true }, .resource_type = 0, .url = "https://app.example.test/doc", .host = "app.example.test" } }, 0);
    apply(gpa, .{ .net_end = .{ .browser = 192, .request = 9, .received = 4, .flags = .{ .mocked = true }, .rule_id = r.id, .mock_body_id = r.body_id } }, 0);
    try std.testing.expectEqual(r.id, agentNavState(192).?.mocked_rule);
    try std.testing.expect(!takeMockNotice(192)); // 에이전트가 마지막으로 몰았다
    endAgentNav(192);
    s.user_action_ms = monotonicNow() + 1;
    apply(gpa, .{ .net_begin = .{ .browser = 192, .request = 10, .flags = .{ .main_frame = true, .navigation = true }, .flags2 = .{ .mocked = true }, .resource_type = 0, .url = "https://app.example.test/doc", .host = "app.example.test" } }, 0);
    apply(gpa, .{ .net_end = .{ .browser = 192, .request = 10, .received = 4, .flags = .{ .mocked = true }, .rule_id = r.id, .mock_body_id = r.body_id } }, 0);
    try std.testing.expect(takeMockNotice(192));
    try std.testing.expect(!takeMockNotice(192));
    // 기록의 본문 — 그 pane 에게 maru 의 원본(본문 grant 없이).
    {
        const json = try networkDetail(gpa, 192, .{ .who = 7, .pane = 6, .grant_host = "example.test" }, 1, .{ .want = true });
        defer gpa.free(json);
        try std.testing.expect(std.mem.indexOf(u8, json, "\"body_state\":\"mocked\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, json, "\"body\":\"<p>m\"") != null);
    }
    // browser grant 철회 — 가짜는 그 탭의 eval 위에 선다: 규칙·본문 셈이 사라진다(▣ 도).
    try std.testing.expectEqual(@as(usize, 4), mock_budget.app_bytes);
    networkMockSync(&.{.{ .tab = 192, .who = 37, .host = "example.test", .pane = 6 }}, &.{});
    try std.testing.expect(networkMocking(192) == null);
    try std.testing.expectEqual(@as(usize, 0), mock_budget.app_bytes);
    // 다시 두고 — 지켜보기가 끝나면(마지막 네트워크 grant) 사라진다.
    networkMockSync(&.{.{ .tab = 192, .who = 37, .host = "example.test", .pane = 6 }}, &.{.{ .tab = 192, .who = 0, .pane = 6 }});
    switch (try networkMock(gpa, 192, .{ .pane = 6, .any_host = false, .grant_host = "example.test", .action = .add, .pattern = "https://app.example.test/doc", .response = .{ .content_type = "text/html; charset=utf-8", .body = "<p>m" } })) {
        .ok => |json| gpa.free(json),
        .fail => return error.TestUnexpectedResult,
    }
    networkSync(&.{});
    try std.testing.expect(networkMocking(192) == null);
    try std.testing.expectEqual(@as(usize, 0), mock_budget.app_bytes);
    const c = try networkMock(gpa, 192, .{ .pane = 6, .any_host = false, .grant_host = "example.test", .action = .list });
    try std.testing.expectEqualStrings("needs_network_permission", c.fail.reason);
}

test "W9d④ 변이: Grants 줄의 수·엄격은 그 pane 의 것만, 바꾼 본문의 옛 번호는 줄에서 빠지고 규칙 없는 본문은 창을 쓰지 않는다, 주 프레임의 하위 자원 가짜는 navigate 를 mocked 로 만들지 않는다, 다른 탭의 mock·browser grant 는 규칙을 지키지 않는다" {
    const gpa = std.testing.allocator;
    state = .running;
    test_record_sends = true;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{193});
    apply(gpa, .{ .url_changed = .{ .browser = 193, .url = "https://agent.test/" } }, 0);
    networkSync(&.{ .{ .tab = 193, .who = 7, .any_host = true, .pane = 5 }, .{ .tab = 193, .who = 8, .any_host = true, .pane = 6 } });
    const mocks = [_]NetworkGrant{ .{ .tab = 193, .who = 37, .any_host = true, .pane = 5 }, .{ .tab = 193, .who = 38, .any_host = true, .pane = 6 } };
    const browsers = [_]NetworkGrant{ .{ .tab = 193, .who = 0, .pane = 5 }, .{ .tab = 193, .who = 0, .pane = 6 } };
    networkMockSync(&mocks, &browsers);
    const add = struct {
        fn f(pane: u64, pattern: []const u8, body: []const u8) !void {
            switch (try networkMock(std.testing.allocator, 193, .{ .pane = pane, .any_host = true, .action = .add, .pattern = pattern, .types = 1 << 13, .response = .{ .content_type = "application/json", .body = body } })) {
                .ok => |json| std.testing.allocator.free(json),
                .fail => return error.TestUnexpectedResult,
            }
        }
    }.f;
    try add(5, "https://agent.test/a", "aaaa");
    const s = surfaces.getPtr(193).?;
    const old_id = s.mock.rules.items[0].body_id;
    try add(5, "https://agent.test/a", "bbbb"); // 바꾸기 — 옛 번호의 본문은 보낼 줄에서 빠진다
    for (mock_pump.queue.items) |q| try std.testing.expect(q.body_id != old_id);
    try add(6, "https://agent.test/b", "");
    switch (try networkMock(gpa, 193, .{ .pane = 5, .any_host = true, .action = .strict, .on = true })) {
        .ok => |json| gpa.free(json),
        .fail => return error.TestUnexpectedResult,
    }
    try std.testing.expect(mockSummary(193, 5).rules == 1 and mockSummary(193, 5).strict);
    try std.testing.expect(mockSummary(193, 6).rules == 1 and !mockSummary(193, 6).strict);
    // 규칙이 없는 본문 번호가 줄에 있다 — 보내지 않고 창에서도 되돌린다.
    pumpMockBodies(gpa);
    const sent = mock_pump.in_flight;
    try mock_pump.enqueue(gpa, 193, 9999, 100);
    pumpMockBodies(gpa);
    try std.testing.expectEqual(sent, mock_pump.in_flight);
    try std.testing.expect(!mock_pump.pending());
    // 에이전트 이동 중 주 프레임이 낸 fetch 가 가짜였다 — 이동 자체는 가짜가 아니다.
    try std.testing.expect(agentNavigate(gpa, 193, "https://agent.test/page"));
    apply(gpa, .{ .net_begin = .{ .browser = 193, .request = 20, .flags = .{ .main_frame = true }, .flags2 = .{ .mocked = true }, .resource_type = 13, .url = "https://agent.test/a", .host = "agent.test" } }, 0);
    apply(gpa, .{ .net_end = .{ .browser = 193, .request = 20, .received = 4, .flags = .{ .mocked = true }, .rule_id = s.mock.rules.items[0].id, .mock_body_id = s.mock.rules.items[0].body_id } }, 0);
    // v2 R11 곁: sidecar 가 옛 본문(바꾸기 전 번호)을 준 요청 — maru 의 지금 본문(「bbbb」)을 그 기록에 붙이지 않는다(rule_changed).
    apply(gpa, .{ .net_begin = .{ .browser = 193, .request = 21, .flags = .{ .main_frame = true }, .flags2 = .{ .mocked = true }, .resource_type = 13, .url = "https://agent.test/a", .host = "agent.test" } }, 0);
    apply(gpa, .{ .net_end = .{ .browser = 193, .request = 21, .received = 4, .flags = .{ .mocked = true }, .rule_id = s.mock.rules.items[0].id, .mock_body_id = old_id } }, 0);
    {
        const json = try networkDetail(gpa, 193, .{ .who = 7, .pane = 5 }, 2, .{ .want = true });
        defer gpa.free(json);
        std.testing.expect(std.mem.indexOf(u8, json, "\"body\":\"bbbb\"") == null and std.mem.indexOf(u8, json, "rule_changed") != null) catch |e| {
            std.debug.print("stale mock body record: {s}\n", .{json[0..@min(json.len, 400)]});
            return e;
        };
    }
    try std.testing.expectEqual(@as(u32, 0), agentNavState(193).?.mocked_rule);
    endAgentNav(193);
    // 가짜의 패턴·본문은 그 규칙을 둔 pane 에게만 — 다른 pane 은 mocked 표시뿐.
    for ([_]struct { who: u64, pane: u64, owner: bool }{ .{ .who = 7, .pane = 5, .owner = true }, .{ .who = 8, .pane = 6, .owner = false } }) |rd| {
        const json = try networkDetail(gpa, 193, .{ .who = rd.who, .pane = rd.pane }, 1, .{ .want = true });
        defer gpa.free(json);
        try std.testing.expect(std.mem.indexOf(u8, json, "\"mocked\":true") != null);
        try std.testing.expectEqual(rd.owner, std.mem.indexOf(u8, json, "\"mock_pattern\"") != null);
        try std.testing.expectEqual(rd.owner, std.mem.indexOf(u8, json, "\"body\":\"bbbb\"") != null);
    }
    // 다른 탭의 mock grant 만 남았다 — 이 탭의 규칙은 버린다.
    networkMockSync(&.{ .{ .tab = 999, .who = 37, .any_host = true, .pane = 5 }, .{ .tab = 999, .who = 38, .any_host = true, .pane = 6 } }, &browsers);
    try std.testing.expect(networkMocking(193) == null);
    // 다시 두고 — 다른 탭의 browser grant 만 남았다.
    networkMockSync(&mocks, &browsers);
    try add(5, "https://agent.test/a", "aaaa");
    networkMockSync(&mocks, &.{ .{ .tab = 999, .who = 0, .pane = 5 }, .{ .tab = 999, .who = 0, .pane = 6 } });
    try std.testing.expect(networkMocking(193) == null);
}

// ── W9e①: 기기 흉내 — maru 쪽 배선 ──
// 시험이 증명하는 것: 브라우저가 새로 만들어지면 net_mock 뒤·재생 이동 앞에 `emulation`(전체 상태 + 옛 sidecar 가 대신 허용한 위치 출처의 되돌림 —
// 재생 한 번), 흉내가 없는 새 브라우저에는 보내지 않는다, `reload:true` 는 새로고침을 보낸다(사용자 이동이 아니다), `emulation_state` 가 줄임·
// 상태를 바꾼다(W9b 입력 줄임·테두리 크기), 탭 제목의 ◫(sidecar 확인 전에도), grant 동기화가 주인을 잃은 흉내를 지우고 보낸다, 다른 pane 은 바꾸지
// 못한다.

fn emuFrames(out: []Message) []Message {
    var all: [64]Message = undefined;
    const n = sentFrames(&all);
    var k: usize = 0;
    for (all[0..n]) |m| switch (m) {
        .net_watch, .net_block, .net_mock_commit, .emulation, .navigate, .nav_action => {
            if (k == out.len) break;
            out[k] = m;
            k += 1;
        },
        else => {},
    };
    return out[0..k];
}

fn emuParams(json: []const u8) !emu_mod.Params {
    const v = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer v.deinit();
    var why: ?emu_mod.Why = null;
    return emu_mod.parseParams(v.value, &why);
}

test "W9e①: 보내기 차례 — browser_created 면 net_mock 뒤·navigate 앞에 emulation(되돌릴 출처는 재생 한 번), 흉내 없는 새 브라우저에는 보내지 않는다" {
    const gpa = std.testing.allocator;
    state = .running;
    test_record_sends = true;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{291});
    const s = surfaces.getPtr(291).?;
    apply(gpa, .{ .url_changed = .{ .browser = 291, .url = "https://agent.test/" } }, 0);
    networkSync(&.{.{ .tab = 291, .who = 7, .any_host = true, .pane = 5, .birth = true }});
    emulationSync(&.{.{ .tab = 291, .who = 0, .any_host = true, .pane = 5, .birth = true }});
    const p = try emuParams("{\"action\":\"set\",\"viewport\":{\"width\":390,\"height\":844,\"device_scale_factor\":3,\"mobile\":true},\"timezone\":\"Asia/Kolkata\"}");
    switch (try browserEmulate(gpa, 291, .{ .pane = 5, .any_host = true, .birth = true, .params = &p })) {
        .ok => |json| {
            defer gpa.free(json);
            try std.testing.expect(std.mem.indexOf(u8, json, "\"state\":\"sent\"") != null);
        },
        .fail => return error.TestUnexpectedResult,
    }
    var eb: [160]u8 = undefined;
    try std.testing.expect(emulation(291, &eb) != null); // ◫ — sidecar 확인 전에도
    try std.testing.expect(takeEmulationRedraw(291) and !takeEmulationRedraw(291)); // 창이 한 번 다시 짓는다(◫·어둡게 — 웹 프레임만으로는 안 지었다)
    try std.testing.expectEqual(@as(f32, 0.2369), emulationInputScale(291)); // 답을 기다리지 않고 pane(300×200)에 맞춘 줄임 — sidecar 와 같은 셈
    // sidecar 의 답 — 대신 허용한 출처 하나·줄임.
    var st: ws.message.EmulationState = .{ .browser = 291, .generation = s.emu.gen, .fit_scale = 0.4739, .active_mask = 0b1001, .auto_count = 1 };
    st.auto_allowed[0] = "https://agent.test";
    apply(gpa, .{ .emulation_state = st }, 0);
    try std.testing.expect(takeEmulationRedraw(291)); // 상태(사이트 안팎·줄임)가 바뀌면 다시 짓는다
    try std.testing.expectEqual(@as(f32, 0.2369), emulationInputScale(291));
    try std.testing.expect(emulationShown(291) != null);
    const last = try gpa.dupe(u8, "https://agent.test/page");
    if (s.last_url) |u| gpa.free(u);
    s.last_url = last;
    outbox_pending.clearRetainingCapacity();
    apply(gpa, .{ .browser_created = 291 }, 0);
    var buf: [16]Message = undefined;
    const got = emuFrames(&buf);
    try std.testing.expect(got.len >= 3);
    try std.testing.expect(got[0] == .net_watch);
    try std.testing.expect(got[got.len - 2] == .emulation and got[got.len - 1] == .navigate); // 재생 이동 바로 앞(E5)
    const e = got[got.len - 2].emulation;
    try std.testing.expect(e.flags.viewport and e.flags.timezone and !e.flags.site_bound);
    try std.testing.expectEqual(@as(u8, 1), e.restore_count);
    try std.testing.expectEqualStrings("https://agent.test", e.restore[0]);
    // 한 번 더 만들어져도(이번에는 답이 출처를 비웠다) 되돌림은 없다.
    apply(gpa, .{ .emulation_state = .{ .browser = 291, .generation = s.emu.gen, .fit_scale = 1 } }, 0);
    outbox_pending.clearRetainingCapacity();
    apply(gpa, .{ .browser_created = 291 }, 0);
    const again = emuFrames(&buf);
    try std.testing.expectEqual(@as(u8, 0), again[again.len - 2].emulation.restore_count);
    // reload:true — 새로고침을 보낸다(에이전트의 것 — user 거짓).
    outbox_pending.clearRetainingCapacity();
    const r = try emuParams("{\"action\":\"set\",\"locale\":\"fr-FR\",\"reload\":true}");
    switch (try browserEmulate(gpa, 291, .{ .pane = 5, .any_host = true, .birth = true, .params = &r })) {
        .ok => |json| {
            defer gpa.free(json);
            try std.testing.expect(std.mem.indexOf(u8, json, "\"reloaded\":true") != null);
        },
        .fail => return error.TestUnexpectedResult,
    }
    const rl = emuFrames(&buf);
    try std.testing.expect(rl.len == 2 and rl[0] == .emulation and rl[1] == .nav_action and rl[1].nav_action.action == .reload and !rl[1].nav_action.user);
    // 흉내가 없는 탭의 새 브라우저에는 보내지 않는다.
    try testSurfaces(gpa, &.{292});
    outbox_pending.clearRetainingCapacity();
    apply(gpa, .{ .browser_created = 292 }, 0);
    for (emuFrames(&buf)) |m| try std.testing.expect(m != .emulation);
}

test "W9e①·2026-11-17 A2: 다른 pane 도 바꾼다(같은 값이면 주인 그대로, 바꾸면 그 pane 이 주인), grant 동기화는 그 순간의 주인을 잃은 흉내를 지우고 보낸다 — ◫ 가 사라지고 사용자 탭은 사이트에 묶인다" {
    const gpa = std.testing.allocator;
    state = .running;
    test_record_sends = true;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{293});
    const s = surfaces.getPtr(293).?;
    s.created = true;
    apply(gpa, .{ .url_changed = .{ .browser = 293, .url = "https://a.test/" } }, 0);
    emulationSync(&.{ .{ .tab = 293, .who = 0, .host = "a.test", .pane = 5 }, .{ .tab = 293, .who = 0, .host = "a.test", .pane = 6 } });
    const p = try emuParams("{\"action\":\"set\",\"timezone\":\"UTC\"}");
    outbox_pending.clearRetainingCapacity();
    switch (try browserEmulate(gpa, 293, .{ .pane = 5, .any_host = false, .grant_host = "a.test", .params = &p })) {
        .ok => |json| gpa.free(json),
        .fail => return error.TestUnexpectedResult,
    }
    var buf: [16]Message = undefined;
    const sent = emuFrames(&buf);
    try std.testing.expect(sent.len == 1 and sent[0].emulation.flags.site_bound);
    try std.testing.expectEqualStrings("a.test", sent[0].emulation.site);
    // 다른 pane 이 같은 값을 건다 — 받지만 바뀌지 않아 주인은 그대로(2026-11-17 A2), 결과는 other_pane.
    switch (try browserEmulate(gpa, 293, .{ .pane = 6, .any_host = false, .grant_host = "a.test", .params = &p })) {
        .ok => |json| {
            defer gpa.free(json);
            try std.testing.expect(std.mem.indexOf(u8, json, "\"other_pane\":true") != null);
        },
        .fail => return error.TestUnexpectedResult,
    }
    var sb: [160]u8 = undefined;
    try std.testing.expectEqualStrings("UTC", emulationSummary(293, 5, &sb));
    try std.testing.expectEqual(@as(usize, 0), emulationSummary(293, 6, &sb).len); // 주인이 아니면 Grants 줄이 비었다
    // pane 6 의 grant 철회 — 주인(5)의 흉내는 남는다.
    emulationSync(&.{.{ .tab = 293, .who = 0, .host = "a.test", .pane = 5 }});
    var eb0: [160]u8 = undefined;
    try std.testing.expect(emulation(293, &eb0) != null);
    emulationSync(&.{ .{ .tab = 293, .who = 0, .host = "a.test", .pane = 5 }, .{ .tab = 293, .who = 0, .host = "a.test", .pane = 6 } });
    // pane 6 이 다른 무리를 바꾼다 — 통째로 pane 6 의 것(Grants 줄도 옮긴다), 결과에 other_pane 없음.
    const loc = try emuParams("{\"action\":\"set\",\"locale\":\"fr-FR\"}");
    switch (try browserEmulate(gpa, 293, .{ .pane = 6, .any_host = false, .grant_host = "a.test", .params = &loc })) {
        .ok => |json| {
            defer gpa.free(json);
            try std.testing.expect(std.mem.indexOf(u8, json, "other_pane") == null);
        },
        .fail => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(usize, 0), emulationSummary(293, 5, &sb).len);
    try std.testing.expect(emulationSummary(293, 6, &sb).len > 0);
    // 옛 주인(5)의 grant 철회 — 그대로.
    emulationSync(&.{.{ .tab = 293, .who = 0, .host = "a.test", .pane = 6 }});
    try std.testing.expect(emulation(293, &eb0) != null);
    // 지금 주인(6)의 grant 철회 — 지우고 곧 보낸다(◫ 도 사라진다).
    outbox_pending.clearRetainingCapacity();
    emulationSync(&.{.{ .tab = 293, .who = 0, .host = "a.test", .pane = 5 }});
    var eb: [160]u8 = undefined;
    try std.testing.expect(emulation(293, &eb) == null);
    const cleared = emuFrames(&buf);
    try std.testing.expect(cleared.len == 1 and @as(u16, @bitCast(cleared[0].emulation.flags)) == 0);
}

// 사용자 결정 2026-11-17 「건 사이트에만 다시 묶기」 — 배선: 전권(어느 호스트든, 탭과 함께 생기지 않은 grant)의 사용자 탭은 `browserEmulate` 가 넘긴 지금
// 페이지의 호스트에 묶인다(sidecar frame 의 `site_bound`·`site`), 다른 사이트에서 다시 걸면 옮겨 다시 보낸다, 웹 페이지가 아니면 거절하지 않고 묶음 그대로·
// 묶이지 않았으면 탭 전체(사용자 결정 2026-11-17 「그냥 사용자가 하듯이」), 동기화가
// 묶인 흉내를 지우지 않는다. 에이전트 탭(탭과 함께 생긴 grant)은 묶이지 않는다.
test "건 사이트에만 다시 묶기: 전권 사용자 탭은 지금 페이지에 묶이고, 다른 사이트에서 다시 걸면 옮기고, 웹 페이지가 아니면 묶음 그대로·묶이지 않았으면 탭 전체, 동기화는 그대로 둔다" {
    const gpa = std.testing.allocator;
    state = .running;
    test_record_sends = true;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{296});
    const s = surfaces.getPtr(296).?;
    s.created = true;
    apply(gpa, .{ .url_changed = .{ .browser = 296, .url = "https://a.test/x" } }, 0);
    emulationSync(&.{.{ .tab = 296, .who = 0, .any_host = true, .pane = 5 }});
    const p = try emuParams("{\"action\":\"set\",\"timezone\":\"UTC\"}");
    outbox_pending.clearRetainingCapacity();
    switch (try browserEmulate(gpa, 296, .{ .pane = 5, .any_host = true, .params = &p })) {
        .ok => |json| {
            defer gpa.free(json);
            try std.testing.expect(std.mem.indexOf(u8, json, "\"site\":\"a.test\"") != null);
        },
        .fail => return error.TestUnexpectedResult,
    }
    var buf: [16]Message = undefined;
    const sent = emuFrames(&buf);
    try std.testing.expect(sent.len == 1 and sent[0].emulation.flags.site_bound);
    try std.testing.expectEqualStrings("a.test", sent[0].emulation.site);
    // 다음 grant 동기화(거의 모든 요청 뒤)가 묶인 흉내를 지우지 않는다.
    outbox_pending.clearRetainingCapacity();
    emulationSync(&.{.{ .tab = 296, .who = 0, .any_host = true, .pane = 5 }});
    var eb: [160]u8 = undefined;
    try std.testing.expect(emulation(296, &eb) != null);
    try std.testing.expectEqual(@as(usize, 0), emuFrames(&buf).len);
    // 다른 사이트에서 다시 건다 — 그리로 옮겨 다시 보낸다.
    apply(gpa, .{ .url_changed = .{ .browser = 296, .url = "https://b.test/y" } }, 0);
    outbox_pending.clearRetainingCapacity();
    switch (try browserEmulate(gpa, 296, .{ .pane = 5, .any_host = true, .params = &p })) {
        .ok => |json| gpa.free(json),
        .fail => return error.TestUnexpectedResult,
    }
    const moved = emuFrames(&buf);
    try std.testing.expect(moved.len == 1 and moved[0].emulation.flags.site_bound);
    try std.testing.expectEqualStrings("b.test", moved[0].emulation.site);
    // 웹 페이지가 아니다 — 거절하지 않는다(사용자 결정 2026-11-17 「그냥 사용자가 하듯이」): 이미 b.test 에 묶였으면 그 묶음 그대로.
    apply(gpa, .{ .url_changed = .{ .browser = 296, .url = "about:blank" } }, 0);
    const tz2 = try emuParams("{\"action\":\"set\",\"timezone\":\"Asia/Tokyo\"}");
    outbox_pending.clearRetainingCapacity();
    switch (try browserEmulate(gpa, 296, .{ .pane = 5, .any_host = true, .params = &tz2 })) {
        .ok => |json| gpa.free(json),
        .fail => return error.TestUnexpectedResult,
    }
    const kept = emuFrames(&buf);
    try std.testing.expect(kept.len == 1 and kept[0].emulation.flags.site_bound);
    try std.testing.expectEqualStrings("b.test", kept[0].emulation.site);
    // 아직 묶이지 않은 사용자 탭이 웹 페이지가 아니면 탭 전체(#4742 전처럼).
    try testSurfaces(gpa, &.{298});
    surfaces.getPtr(298).?.created = true;
    apply(gpa, .{ .url_changed = .{ .browser = 298, .url = "about:blank" } }, 0);
    emulationSync(&.{ .{ .tab = 296, .who = 0, .any_host = true, .pane = 5 }, .{ .tab = 298, .who = 0, .any_host = true, .pane = 5 } });
    outbox_pending.clearRetainingCapacity();
    switch (try browserEmulate(gpa, 298, .{ .pane = 5, .any_host = true, .params = &p })) {
        .ok => |json| {
            defer gpa.free(json);
            try std.testing.expect(std.mem.indexOf(u8, json, "\"site\":null") != null);
        },
        .fail => return error.TestUnexpectedResult,
    }
    const whole = emuFrames(&buf);
    try std.testing.expect(whole.len == 1 and !whole[0].emulation.flags.site_bound);
    // 에이전트 탭(탭과 함께 생긴 grant)은 어느 사이트에서든.
    try testSurfaces(gpa, &.{297});
    surfaces.getPtr(297).?.created = true;
    apply(gpa, .{ .url_changed = .{ .browser = 297, .url = "https://a.test/" } }, 0);
    outbox_pending.clearRetainingCapacity();
    switch (try browserEmulate(gpa, 297, .{ .pane = 5, .any_host = true, .birth = true, .params = &p })) {
        .ok => |json| gpa.free(json),
        .fail => return error.TestUnexpectedResult,
    }
    const agent = emuFrames(&buf);
    try std.testing.expect(agent.len == 1 and !agent[0].emulation.flags.site_bound);
}

// W9e① 변이 시험: 브라우저가 아직 없으면 흉내 frame 도 새로고침도 보내지 않는다(결과도 reloaded 를 말하지 않는다), 사용자가 흉내 중인
// 에이전트 탭을 몰면 한 번 알린다, 지운 흉내는 다시 뜬 브라우저에 빈 frame 으로도 보내지 않는다, 사용자 탭이 사이트 밖이면 목록의
// `emulation.active` 는 거짓이다(◫ 는 남는다).
test "W9e① 변이: 브라우저 전에는 보내지 않음·처음 몬 에이전트 탭 알림·지운 흉내의 재생 없음·사이트 밖의 active" {
    const gpa = std.testing.allocator;
    state = .running;
    test_record_sends = true;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{ 294, 295 });
    surfaces.getPtr(294).?.created = false; // 브라우저가 아직 없다(sidecar 가 browser_created 를 보내기 전)
    apply(gpa, .{ .url_changed = .{ .browser = 294, .url = "https://agent.test/" } }, 0);
    emulationSync(&.{ .{ .tab = 294, .who = 0, .any_host = true, .pane = 5, .birth = true }, .{ .tab = 295, .who = 0, .host = "a.test", .pane = 6 } });
    outbox_pending.clearRetainingCapacity();
    const p = try emuParams("{\"action\":\"set\",\"timezone\":\"UTC\",\"reload\":true}");
    switch (try browserEmulate(gpa, 294, .{ .pane = 5, .any_host = true, .birth = true, .params = &p })) {
        .ok => |json| {
            defer gpa.free(json);
            try std.testing.expect(std.mem.indexOf(u8, json, "\"reloaded\":true") == null);
        },
        .fail => return error.TestUnexpectedResult,
    }
    var buf: [16]Message = undefined;
    try std.testing.expectEqual(@as(usize, 0), emuFrames(&buf).len); // 브라우저가 아직 없다 — browser_created 가 보낸다
    noteUserNavigation(294);
    try std.testing.expect(takeEmulationNotice(294));
    try std.testing.expect(!takeEmulationNotice(294));
    apply(gpa, .{ .browser_created = 294 }, 0);
    const clear = try emuParams("{\"action\":\"clear\"}");
    switch (try browserEmulate(gpa, 294, .{ .pane = 5, .any_host = true, .birth = true, .params = &clear })) {
        .ok => |json| gpa.free(json),
        .fail => return error.TestUnexpectedResult,
    }
    outbox_pending.clearRetainingCapacity();
    apply(gpa, .{ .browser_created = 294 }, 0);
    for (emuFrames(&buf)) |m| try std.testing.expect(m != .emulation);
    // 사용자 탭 — 사이트 밖.
    const u = surfaces.getPtr(295).?;
    u.created = true;
    apply(gpa, .{ .url_changed = .{ .browser = 295, .url = "https://a.test/" } }, 0);
    const tz = try emuParams("{\"action\":\"set\",\"timezone\":\"UTC\"}");
    switch (try browserEmulate(gpa, 295, .{ .pane = 6, .any_host = false, .grant_host = "a.test", .params = &tz })) {
        .ok => |json| gpa.free(json),
        .fail => return error.TestUnexpectedResult,
    }
    apply(gpa, .{ .emulation_state = .{ .browser = 295, .generation = u.emu.gen, .on_site = false, .fit_scale = 1 } }, 0);
    var eb: [160]u8 = undefined;
    const e = emulation(295, &eb).?;
    try std.testing.expect(!e.active);
    try std.testing.expect(std.mem.indexOf(u8, e.summary, "off-site") != null);
}

// ── W9e② 시험 ──
// 시험이 증명하는 것: trace 의 차례(start 는 sidecar 에 trace 를 보내고 recording 에 답한다 → stop → 조각·프레임·done → 작업 스레드가 거른 결과를
// stop 에 답하고 결과 칸에 둔다 → read 는 그 gzip 을 base64 로, 끝을 알린다), 브라우저에 하나(trace_busy 와 다시 볼 때), 옛 세대의 늦은 답은
// 버린다, 빠진 조각·모자란 바이트는 실패, 남의 프레임이 섞이면 결과 없이 버림(mixed_content — 이유를 싣는다), 탭이 닫히면 실패·칸을 지운다,
// grant 를 잃으면 진행 중 trace 를 버리고(sidecar 에 abort) 결과 칸을 지운다, 다른 pane 은 그 결과를 읽지 못한다. 조건의 주인: 주인 프로세스가
// 없으면(pid 와 시작 시각이 맞지 않는다) 앱 tick 이 그 무리를 지우고 sidecar 에 보낸다, 살아 있는 주인(이 시험 프로세스)은 그대로다.

fn traceParams(json: []const u8) !trace_mod.Params {
    const v = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer v.deinit();
    var why: ?trace_mod.Why = null;
    return trace_mod.parseParams(v.value, &why);
}

/// 쌓인 frame 중 마지막 `trace`(없으면 null) — 쌓인 것은 비운다.
fn lastTraceFrame() ?ws.message.Trace {
    var all: [64]Message = undefined;
    const n = sentFrames(&all);
    var last: ?ws.message.Trace = null;
    for (all[0..n]) |m| if (m == .trace) {
        last = m.trace;
    };
    outbox_pending.clearRetainingCapacity();
    return last;
}

const trace_test_frame = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA1";
const trace_test_foreign = "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB9";

fn traceTestGzip(gpa: std.mem.Allocator, foreign: bool) ![]u8 {
    return traceTestGzipWith(gpa, foreign, "");
}

/// `extra` 는 마지막 이벤트 뒤에 붙는다(앞에 쉼표를 단다).
fn traceTestGzipWith(gpa: std.mem.Allocator, foreign: bool, extra: []const u8) ![]u8 {
    const json = "{\"traceEvents\":[" ++
        "{\"name\":\"process_name\",\"ph\":\"M\",\"pid\":1,\"tid\":0,\"args\":{\"name\":\"Browser\"}}," ++
        "{\"name\":\"thread_name\",\"ph\":\"M\",\"pid\":10,\"tid\":11,\"args\":{\"name\":\"CrRendererMain\"}}," ++
        // 렌더러에서는 이름이 정해진 스레드의 이벤트만 남는다(v20c N1) — 컴포지터 스레드.
        "{\"name\":\"thread_name\",\"ph\":\"M\",\"pid\":10,\"tid\":12,\"args\":{\"name\":\"Compositor\"}}," ++
        "{\"name\":\"TracingStartedInBrowser\",\"ph\":\"I\",\"pid\":1,\"tid\":1,\"ts\":1000,\"args\":{\"data\":{\"frames\":[{\"frame\":\"" ++ trace_test_frame ++ "\",\"url\":\"http://a.test/\",\"processId\":10}]}}}," ++
        "{\"name\":\"RunTask\",\"ph\":\"X\",\"pid\":10,\"tid\":11,\"ts\":2000,\"dur\":120000,\"args\":{}}," ++
        "{\"name\":\"ParseHTML\",\"ph\":\"X\",\"pid\":10,\"tid\":11,\"ts\":3100,\"dur\":10,\"args\":{\"beginData\":{\"frame\":\"";
    const tail = "\",\"url\":\"http://a.test/\"}}}";
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(gpa);
    try raw.appendSlice(gpa, json);
    try raw.appendSlice(gpa, if (foreign) trace_test_foreign else trace_test_frame);
    try raw.appendSlice(gpa, tail);
    try raw.appendSlice(gpa, extra);
    try raw.appendSlice(gpa, "]}");
    var out: std.Io.Writer.Allocating = try .initCapacity(gpa, 64 * 1024);
    defer out.deinit();
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var c = try std.compress.flate.Compress.init(&out.writer, &window, .gzip, .level_1);
    try c.writer.writeAll(raw.items);
    try c.writer.flush();
    try c.finish();
    return gpa.dupe(u8, out.written());
}

/// sidecar 역할 — 받는 중 → 조각(8 바이트씩, 오프셋이 잇는다) → 프레임 → done.
fn traceTestDeliver(gpa: std.mem.Allocator, surface: u64, gen: u32, gz: []const u8) void {
    apply(gpa, .{ .trace_state = .{ .browser = surface, .generation = gen, .state = .receiving, .covered_ms = 2500 } }, 0);
    var off: usize = 0;
    while (off < gz.len) {
        const n = @min(8, gz.len - off);
        apply(gpa, .{ .trace_data = .{ .browser = surface, .generation = gen, .offset = @intCast(off), .bytes = gz[off .. off + n] } }, 0);
        off += n;
    }
    var f: ws.message.TraceFrames = .{ .browser = surface, .generation = gen, .count = 1 };
    f.ids[0] = trace_test_frame;
    apply(gpa, .{ .trace_frames = f }, 0);
    apply(gpa, .{ .trace_state = .{ .browser = surface, .generation = gen, .state = .done, .reason = .duration, .covered_ms = 2500, .gz_bytes = @intCast(gz.len), .frames = 1 } }, 0);
}

/// 작업 스레드의 거르기가 끝날 때까지 tick(최대 5 s).
fn traceTestPump(gpa: std.mem.Allocator) void {
    var i: usize = 0;
    while (i < 500) : (i += 1) {
        pumpTrace(gpa, monotonicNow());
        const r = trace_run orelse return;
        if (r.phase != .filtering) return;
        var ts: std.c.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
        _ = std.c.nanosleep(&ts, &ts);
    }
}

fn takeAnswerFor(id: u64) ?struct { ok: bool, json: []u8 } {
    var i: usize = 0;
    while (i < trace_answers.items.len) : (i += 1) if (trace_answers.items[i].async_id == id) {
        const a = trace_answers.orderedRemove(i);
        return .{ .ok = a.ok, .json = a.json };
    };
    return null;
}

test "W9e②: trace 차례 — start·recording 답·stop·조각·프레임·done → 거른 결과와 파일 읽기, 브라우저에 하나, 옛 세대 버림, 다른 pane 도 읽는다(2026-11-17 A2 — 결과는 탭에 하나)" {
    const gpa = std.testing.allocator;
    state = .running;
    test_record_sends = true;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{ 401, 402 });
    const start_p = try traceParams("{\"action\":\"start\",\"duration_ms\":2500}");
    try std.testing.expect((try browserTrace(gpa, 401, .{ .pane = 5, .params = &start_p, .async_id = 11 })) == .pending);
    const sent = lastTraceFrame().?;
    try std.testing.expect(sent.action == .start and sent.browser == 401 and sent.duration_ms == 2500 and sent.screenshots);
    try std.testing.expect(tracing(401) and takeTraceRedraw(401) == false); // 시작 전에는 다시 짓지 않는다 — recording 에서
    // 브라우저에 하나 — 다른 탭의 start 는 곧 trace_busy(다시 볼 때를 싣는다).
    switch (try browserTrace(gpa, 402, .{ .pane = 6, .params = &start_p, .async_id = 12 })) {
        .fail => |f| {
            try std.testing.expectEqualStrings("trace_busy", f.reason);
            try std.testing.expect(f.retry_after_ms != null and f.retry_after_ms.? >= 1000);
        },
        else => return error.TestUnexpectedResult,
    }
    // 옛 세대의 늦은 recording 은 버린다.
    apply(gpa, .{ .trace_state = .{ .browser = 401, .generation = sent.generation +% 7, .state = .recording } }, 0);
    try std.testing.expect(takeAnswerFor(11) == null);
    apply(gpa, .{ .trace_state = .{ .browser = 401, .generation = sent.generation, .state = .recording } }, 0);
    const rec = takeAnswerFor(11).?;
    defer gpa.free(rec.json);
    try std.testing.expect(rec.ok and std.mem.indexOf(u8, rec.json, "\"state\":\"recording\"") != null and std.mem.indexOf(u8, rec.json, "\"auto_stop_ms\":2500") != null);
    // 덮지 않는 것 — 에이전트 탭 자신의 워커·백그라운드 컴파일·래스터 트랙(v20c N1 의 허용 목록이 뺀다)도 결과가 말한다(v20d D2).
    try std.testing.expect(std.mem.indexOf(u8, rec.json, "\"not_covered\":[\"service_workers\",\"cross_site_iframes\",\"other_renderer_processes\",\"own_worker_threads\"]") != null);
    try std.testing.expect(takeTraceRedraw(401)); // ◔
    try std.testing.expectEqualStrings("recording", traceSummary(401, 5));
    try std.testing.expectEqualStrings("", traceSummary(401, 6)); // 다른 pane 의 Grants 줄에는 없다
    // stop — sidecar 에 멈춤을 보내고 기다린다.
    const stop_p = try traceParams("{\"action\":\"stop\"}");
    try std.testing.expect((try browserTrace(gpa, 401, .{ .pane = 5, .params = &stop_p, .async_id = 13 })) == .pending);
    try std.testing.expect(lastTraceFrame().?.action == .stop);
    const gz = try traceTestGzip(gpa, false);
    defer gpa.free(gz);
    traceTestDeliver(gpa, 401, sent.generation, gz);
    traceTestPump(gpa);
    const done = takeAnswerFor(13).?;
    defer gpa.free(done.json);
    try std.testing.expect(done.ok and std.mem.indexOf(u8, done.json, "\"state\":\"done\"") != null and std.mem.indexOf(u8, done.json, "\"sha256\":\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, done.json, "\"not_covered\":[\"service_workers\",\"cross_site_iframes\",\"other_renderer_processes\",\"own_worker_threads\",\"browser_and_gpu_threads\"]") != null);
    try std.testing.expect(!tracing(401));
    try std.testing.expectEqualStrings("ready", traceSummary(401, 5));
    // read — 거른 gzip(풀리는 것)을 base64 로, 끝.
    const read = try traceParams("{\"action\":\"read\",\"offset\":0}");
    switch (try browserTrace(gpa, 401, .{ .pane = 5, .params = &read, .async_id = 14 })) {
        .ok => |json| {
            defer gpa.free(json);
            try std.testing.expect(std.mem.indexOf(u8, json, "\"offset\":0") != null and std.mem.indexOf(u8, json, "\"eof\":true") != null);
        },
        else => return error.TestUnexpectedResult,
    }
    // 다른 pane 도 그 탭의 결과를 읽고 멈춤 결과를 받는다(2026-11-17 A2 — 읽기는 주인을 옮기지 않는다: Grants 줄은 그대로 pane 5).
    switch (try browserTrace(gpa, 401, .{ .pane = 6, .params = &read, .async_id = 15 })) {
        .ok => |json| gpa.free(json),
        else => return error.TestUnexpectedResult,
    }
    switch (try browserTrace(gpa, 401, .{ .pane = 6, .params = &stop_p, .async_id = 16 })) {
        .ok => |json| {
            defer gpa.free(json);
            try std.testing.expect(std.mem.indexOf(u8, json, "\"state\":\"done\"") != null);
        },
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqualStrings("ready", traceSummary(401, 5));
    // 끝났으니 다른 탭의 start 가 된다.
    try std.testing.expect((try browserTrace(gpa, 402, .{ .pane = 6, .params = &start_p, .async_id = 17 })) == .pending);
    // grant 를 잃으면(그 (pane, 탭) 이 목록에서 빠짐) 진행 중 trace 는 abort 를 보내고 버림, 남은 결과 칸도 지운다.
    _ = lastTraceFrame();
    traceSync(&.{});
    const ab = lastTraceFrame().?;
    try std.testing.expect(ab.action == .abort and ab.browser == 402);
    try std.testing.expectEqualStrings("", traceSummary(401, 5)); // 401 의 결과 칸도 지웠다
    const lost = takeAnswerFor(17).?;
    defer gpa.free(lost.json);
    try std.testing.expect(!lost.ok and std.mem.indexOf(u8, lost.json, "left_agent_control") != null);
}

test "W9e② 결정 12: 주 스레드가 막혀 sidecar 의 프레임 집합이 빈 trace — 프로세스를 나눴으면 가를 수 없는 컴포지터만 빼고 남기고 경고, 가족만 썼으면 그대로 남긴다" {
    const gpa = std.testing.allocator;
    state = .running;
    test_record_sends = true;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{407});
    const draw = ",{\"name\":\"DrawFrame\",\"ph\":\"I\",\"pid\":10,\"tid\":12,\"ts\":4000,\"args\":{\"layerTreeId\":5,\"frameSeqId\":1}}";
    const gz = try traceTestGzipWith(gpa, false, draw);
    defer gpa.free(gz);
    for ([_]bool{ true, false }, 0..) |shared, k| {
        const start_p = try traceParams("{\"action\":\"start\",\"duration_ms\":2500}");
        try std.testing.expect((try browserTrace(gpa, 407, .{ .pane = 5, .params = &start_p, .async_id = 30 + k * 10 })) == .pending);
        const sent = lastTraceFrame().?;
        apply(gpa, .{ .trace_state = .{ .browser = 407, .generation = sent.generation, .state = .recording } }, 0);
        if (takeAnswerFor(30 + k * 10)) |a| gpa.free(a.json);
        const stop_p = try traceParams("{\"action\":\"stop\"}");
        try std.testing.expect((try browserTrace(gpa, 407, .{ .pane = 5, .params = &stop_p, .async_id = 31 + k * 10 })) == .pending);
        // 렌더러가 답하지 않아 sidecar 의 프레임은 0 개 — 가족은 trace 안의 TracingStartedInBrowser 로 안다.
        apply(gpa, .{ .trace_state = .{ .browser = 407, .generation = sent.generation, .state = .receiving, .covered_ms = 2500 } }, 0);
        apply(gpa, .{ .trace_data = .{ .browser = 407, .generation = sent.generation, .offset = 0, .bytes = gz } }, 0);
        apply(gpa, .{ .trace_state = .{ .browser = 407, .generation = sent.generation, .state = .done, .reason = .duration, .covered_ms = 2500, .gz_bytes = @intCast(gz.len), .shared_process = shared } }, 0);
        traceTestPump(gpa);
        const done = takeAnswerFor(31 + k * 10).?;
        defer gpa.free(done.json);
        try std.testing.expect(done.ok and std.mem.indexOf(u8, done.json, "\"state\":\"done\"") != null);
        // 경고 목록의 이름(요약의 `compositor_events_dropped` 수와 갈라 본다 — 경고 줄만 지워도 잡히게).
        const warned = std.mem.indexOf(u8, done.json, "\"compositor_events_dropped\"]") != null;
        try std.testing.expectEqual(shared, std.mem.indexOf(u8, done.json, "\"compositor_events_dropped\":") != null);
        try std.testing.expectEqual(shared, warned);
        try std.testing.expect(std.mem.indexOf(u8, done.json, if (shared) "\"frames_presented\":0" else "\"frames_presented\":1") != null);
    }
}

test "W9e② V-14: 결과 칸은 pane 마다 상한 — 한 pane 이 거듭 trace 해도 다른 pane 의 읽지 않은 결과는 남는다, 앱 전체 상한은 칸을 가장 많이 쥔 pane 에서, 이유만 든 칸은 세지 않는다" {
    const gpa = std.testing.allocator;
    defer {
        for (trace_kept.items) |k| {
            gpa.free(k.json);
            gpa.free(k.gz);
        }
        trace_kept.clearAndFree(gpa);
    }
    const keep = struct {
        fn one(a: std.mem.Allocator, pane: u64, surface: u64, at: i64, file: bool) !void {
            if (file) capTraceKept(a, pane);
            try trace_kept.append(a, .{ .pane = pane, .surface = surface, .finished_ms = at, .json = try a.dupe(u8, "{}"), .gz = if (file) try a.dupe(u8, "gz") else &.{} });
        }
        fn has(pane: u64, surface: u64) bool {
            for (trace_kept.items) |k| if (k.pane == pane and k.surface == surface) return true;
            return false;
        }
    };
    // pane 5 가 결과 하나(가장 오래된 것), 그 뒤 pane 6 이 제 탭 열 개를 차례로 — 전에는 pane 5 의 것이 밀려났다.
    try keep.one(gpa, 5, 401, 1, true);
    for (0..10) |i| try keep.one(gpa, 6, 500 + i, @intCast(10 + i), true);
    try std.testing.expect(keep.has(5, 401));
    try std.testing.expectEqual(trace_keep_per_pane, keptFiles(6));
    try std.testing.expect(keep.has(6, 509) and !keep.has(6, 505)); // 그 pane 의 가장 오래된 것부터
    // 이유만 든 칸(버림·실패)은 세지 않는다 — 많아도 남의 파일을 밀어내지 않는다.
    for (0..6) |i| try keep.one(gpa, 7, 600 + i, @intCast(30 + i), false);
    try std.testing.expect(keep.has(5, 401) and keptFiles(null) == 1 + trace_keep_per_pane);
    // 앱 전체 상한 — pane 8·9 가 둘씩 더하면 8 칸을 넘는다: 칸을 가장 많이 쥔 pane 6 에서 민다(pane 5 의 하나는 남는다).
    for (0..2) |i| try keep.one(gpa, 8, 700 + i, @intCast(40 + i), true);
    for (0..2) |i| try keep.one(gpa, 9, 800 + i, @intCast(50 + i), true);
    try std.testing.expect(keptFiles(null) <= trace_keep_max);
    try std.testing.expect(keep.has(5, 401) and keptFiles(8) == 2 and keptFiles(9) == 2);
    try std.testing.expect(keptFiles(6) < trace_keep_per_pane);
}

test "W9e② A6-1·A4-1: 기록 중 숨은 탭은 결과에 hidden·경고(hidden_during_trace), sidecar 가 자른 trace 는 truncated·경고·덮은 시간을 거르기가 다시 잰다" {
    const gpa = std.testing.allocator;
    state = .running;
    test_record_sends = true;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{ 411, 412 });
    const start_p = try traceParams("{\"action\":\"start\",\"duration_ms\":2500}");
    try std.testing.expect((try browserTrace(gpa, 411, .{ .pane = 5, .params = &start_p, .async_id = 21 })) == .pending);
    const sent = lastTraceFrame().?;
    // 시작 중에 그 탭이 숨는다 — 다른 탭의 숨김은 상관없다.
    sendCommand(gpa, .{ .set_hidden = .{ .browser = 412, .value = true } });
    try std.testing.expect(!trace_run.?.hidden);
    sendCommand(gpa, .{ .set_hidden = .{ .browser = 411, .value = true } });
    try std.testing.expect(trace_run.?.hidden and trace_run.?.hidden_during);
    apply(gpa, .{ .trace_state = .{ .browser = 411, .generation = sent.generation, .state = .recording, .focus_emulated = true } }, 0);
    const rec = takeAnswerFor(21).?;
    defer gpa.free(rec.json);
    try std.testing.expect(std.mem.indexOf(u8, rec.json, "\"hidden\":true") != null and std.mem.indexOf(u8, rec.json, "\"hidden_during_trace\"") != null and std.mem.indexOf(u8, rec.json, "\"hidden_tab_cpu_background\"") != null);
    const stop_p = try traceParams("{\"action\":\"stop\"}");
    try std.testing.expect((try browserTrace(gpa, 411, .{ .pane = 5, .params = &stop_p, .async_id = 22 })) == .pending);
    // sidecar 가 gzip 상한 앞에서 잘랐다 — 덮은 시간은 남은 주 스레드 이벤트(1000 µs 시작 ~ RunTask 2000 + 120000 µs)로 다시 잰다.
    const gz = try traceTestGzip(gpa, false);
    defer gpa.free(gz);
    apply(gpa, .{ .trace_state = .{ .browser = 411, .generation = sent.generation, .state = .receiving, .covered_ms = 2500 } }, 0);
    apply(gpa, .{ .trace_data = .{ .browser = 411, .generation = sent.generation, .offset = 0, .bytes = gz } }, 0);
    var f: ws.message.TraceFrames = .{ .browser = 411, .generation = sent.generation, .count = 1 };
    f.ids[0] = trace_test_frame;
    apply(gpa, .{ .trace_frames = f }, 0);
    apply(gpa, .{ .trace_state = .{ .browser = 411, .generation = sent.generation, .state = .done, .reason = .buffer_full, .truncated = true, .covered_ms = 2500, .gz_bytes = @intCast(gz.len), .frames = 1 } }, 0);
    traceTestPump(gpa);
    const done = takeAnswerFor(22).?;
    defer gpa.free(done.json);
    for ([_][]const u8{ "\"state\":\"done\"", "\"truncated\":true", "\"trace_truncated\"", "\"hidden_during_trace\"", "\"hidden\":true", "\"covered_ms\":121" }) |needle| {
        if (std.mem.indexOf(u8, done.json, needle) == null) {
            std.debug.print("missing {s} in {s}\n", .{ needle, done.json });
            return error.TestUnexpectedResult;
        }
    }
    // 기록이 끝난 뒤의 숨김은 다음 trace 와 상관없다(새 start 는 그때 값으로).
    sendCommand(gpa, .{ .set_hidden = .{ .browser = 411, .value = false } });
}

test "W9e②: trace 실패 갈래 — 남의 프레임이면 결과 없이 버림(이유), 빠진 조각·모자란 바이트는 실패, 탭이 닫히면 실패·칸 지움, abort" {
    const gpa = std.testing.allocator;
    state = .running;
    test_record_sends = true;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{403});
    const start_p = try traceParams("{\"action\":\"start\"}");
    const stop_p = try traceParams("{\"action\":\"stop\"}");
    // 남의 프레임(가족 밖 id) — 통째로 버림, stop 의 답은 discarded·mixed_content, 파일은 없다.
    _ = try browserTrace(gpa, 403, .{ .pane = 5, .params = &start_p, .async_id = 21 });
    const g1 = lastTraceFrame().?.generation;
    apply(gpa, .{ .trace_state = .{ .browser = 403, .generation = g1, .state = .recording } }, 0);
    if (takeAnswerFor(21)) |a| gpa.free(a.json);
    _ = try browserTrace(gpa, 403, .{ .pane = 5, .params = &stop_p, .async_id = 22 });
    const bad = try traceTestGzip(gpa, true);
    defer gpa.free(bad);
    traceTestDeliver(gpa, 403, g1, bad);
    traceTestPump(gpa);
    const mixed = takeAnswerFor(22).?;
    defer gpa.free(mixed.json);
    try std.testing.expect(std.mem.indexOf(u8, mixed.json, "\"state\":\"discarded\"") != null and std.mem.indexOf(u8, mixed.json, "\"reason\":\"mixed_content\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, mixed.json, trace_test_foreign) == null); // 그 프레임은 싣지 않는다
    const read = try traceParams("{\"action\":\"read\",\"offset\":0}");
    switch (try browserTrace(gpa, 403, .{ .pane = 5, .params = &read, .async_id = 23 })) {
        .fail => |f| try std.testing.expectEqualStrings("no_file", f.reason),
        else => return error.TestUnexpectedResult,
    }
    // 빠진 조각 — 실패(read_timeout), 다음 start 는 된다.
    _ = try browserTrace(gpa, 403, .{ .pane = 5, .params = &start_p, .async_id = 24 });
    const g2 = lastTraceFrame().?.generation;
    try std.testing.expect(g2 != g1);
    apply(gpa, .{ .trace_state = .{ .browser = 403, .generation = g2, .state = .recording } }, 0);
    if (takeAnswerFor(24)) |a| gpa.free(a.json);
    _ = try browserTrace(gpa, 403, .{ .pane = 5, .params = &stop_p, .async_id = 25 });
    apply(gpa, .{ .trace_state = .{ .browser = 403, .generation = g2, .state = .receiving } }, 0);
    apply(gpa, .{ .trace_data = .{ .browser = 403, .generation = g2, .offset = 0, .bytes = "abcd" } }, 0);
    apply(gpa, .{ .trace_data = .{ .browser = 403, .generation = g2, .offset = 8, .bytes = "efgh" } }, 0); // 4..8 이 빠졌다
    const gap = takeAnswerFor(25).?;
    defer gpa.free(gap.json);
    try std.testing.expect(std.mem.indexOf(u8, gap.json, "\"state\":\"failed\"") != null and std.mem.indexOf(u8, gap.json, "read_timeout") != null);
    // 바이트가 모자란 done — 실패.
    _ = try browserTrace(gpa, 403, .{ .pane = 5, .params = &start_p, .async_id = 26 });
    const g3 = lastTraceFrame().?.generation;
    apply(gpa, .{ .trace_state = .{ .browser = 403, .generation = g3, .state = .recording } }, 0);
    if (takeAnswerFor(26)) |a| gpa.free(a.json);
    _ = try browserTrace(gpa, 403, .{ .pane = 5, .params = &stop_p, .async_id = 27 });
    apply(gpa, .{ .trace_state = .{ .browser = 403, .generation = g3, .state = .receiving } }, 0);
    apply(gpa, .{ .trace_data = .{ .browser = 403, .generation = g3, .offset = 0, .bytes = "abcd" } }, 0);
    apply(gpa, .{ .trace_state = .{ .browser = 403, .generation = g3, .state = .done, .gz_bytes = 9, .frames = 0 } }, 0);
    const short = takeAnswerFor(27).?;
    defer gpa.free(short.json);
    try std.testing.expect(std.mem.indexOf(u8, short.json, "\"state\":\"failed\"") != null);
    // 탭이 닫히면 진행 중 trace 는 실패(tab_closed), 그 탭의 결과 칸도 지운다.
    _ = try browserTrace(gpa, 403, .{ .pane = 5, .params = &start_p, .async_id = 28 });
    const g4 = lastTraceFrame().?.generation;
    apply(gpa, .{ .trace_state = .{ .browser = 403, .generation = g4, .state = .recording } }, 0);
    if (takeAnswerFor(28)) |a| gpa.free(a.json);
    traceTabGone(gpa, 403, "tab_closed");
    try std.testing.expectEqualStrings("", traceSummary(403, 5));
    try std.testing.expect(!tracing(403));
    // 거르는 중에 탭이 닫히면(적대 리뷰 M2): 실패로 답하고, 거르기 스레드가 아직 있는 동안 새 start 는 바쁨(주 스레드가 join 하지 않는다),
    // 끝난 거르기는 결과 없이 거둔다 — 닫힌 탭의 결과가 남지 않는다.
    _ = try browserTrace(gpa, 403, .{ .pane = 5, .params = &start_p, .async_id = 32 });
    const g6 = lastTraceFrame().?.generation;
    apply(gpa, .{ .trace_state = .{ .browser = 403, .generation = g6, .state = .recording } }, 0);
    if (takeAnswerFor(32)) |a| gpa.free(a.json);
    _ = try browserTrace(gpa, 403, .{ .pane = 5, .params = &stop_p, .async_id = 33 });
    const good = try traceTestGzip(gpa, false);
    defer gpa.free(good);
    traceTestDeliver(gpa, 403, g6, good);
    try std.testing.expect(trace_run.?.phase == .filtering and trace_run.?.thread != null);
    traceTabGone(gpa, 403, "tab_closed");
    const closed = takeAnswerFor(33).?;
    defer gpa.free(closed.json);
    try std.testing.expect(std.mem.indexOf(u8, closed.json, "tab_closed") != null);
    switch (try browserTrace(gpa, 403, .{ .pane = 5, .params = &start_p, .async_id = 34 })) {
        .fail => |f| try std.testing.expectEqualStrings("trace_busy", f.reason),
        else => return error.TestUnexpectedResult,
    }
    var spins: usize = 0;
    while (trace_run.?.thread != null and spins < 500) : (spins += 1) {
        pumpTrace(gpa, monotonicNow());
        var ts: std.c.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
        _ = std.c.nanosleep(&ts, &ts);
    }
    try std.testing.expect(trace_run.?.thread == null and trace_run.?.worker == null);
    try std.testing.expectEqualStrings("", traceSummary(403, 5));
    try std.testing.expectEqual(@as(usize, 0), trace_kept.items.len);
    // abort — sidecar 에 abort, 기다리던 start 는 aborted 로 끝난다.
    _ = try browserTrace(gpa, 403, .{ .pane = 5, .params = &start_p, .async_id = 29 });
    const g5 = lastTraceFrame().?.generation;
    const abort = try traceParams("{\"action\":\"abort\"}");
    switch (try browserTrace(gpa, 403, .{ .pane = 5, .params = &abort, .async_id = 30 })) {
        .ok => |json| gpa.free(json),
        else => return error.TestUnexpectedResult,
    }
    const ab = lastTraceFrame().?;
    try std.testing.expect(ab.action == .abort and ab.generation == g5);
    const aw = takeAnswerFor(29).?;
    defer gpa.free(aw.json);
    try std.testing.expect(!aw.ok and std.mem.indexOf(u8, aw.json, "aborted") != null);
    // abort 는 결과 칸도 지운다 — 다음 stop 은 남은 것이 없다.
    switch (try browserTrace(gpa, 403, .{ .pane = 5, .params = &stop_p, .async_id = 31 })) {
        .fail => |f| try std.testing.expectEqualStrings("not_tracing", f.reason),
        else => return error.TestUnexpectedResult,
    }
}

fn traceTestStatus(gpa: std.mem.Allocator, surface: u64, pane: u64) ![]u8 {
    const p = try traceParams("{\"action\":\"status\"}");
    return switch (try browserTrace(gpa, surface, .{ .pane = pane, .params = &p, .async_id = 90 })) {
        .ok => |json| json,
        else => error.TestUnexpectedResult,
    };
}

test "W9e② 실앱 스모크: 끝난 trace 의 status 는 stop 이 답할 결과 그대로(요약·파일, 버림·실패면 이유) — 칸을 지우지 않는다, 진행 중이면 단계·경과, 칸이 없으면 idle, 다른 pane 도 본다(2026-11-17 A2)" {
    const gpa = std.testing.allocator;
    state = .running;
    test_record_sends = true;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{405});
    const start_p = try traceParams("{\"action\":\"start\",\"duration_ms\":1000}");
    const stop_p = try traceParams("{\"action\":\"stop\"}");
    // 스스로 멈춘 trace(stop 을 부르지 않음) — 기록 중·받는 중·거르는 중의 status 는 그 단계와 경과.
    _ = try browserTrace(gpa, 405, .{ .pane = 5, .params = &start_p, .async_id = 81 });
    const g1 = lastTraceFrame().?.generation;
    const st0 = try traceTestStatus(gpa, 405, 5);
    defer gpa.free(st0);
    try std.testing.expect(std.mem.startsWith(u8, st0, "{\"state\":\"starting\",\"elapsed_ms\":0,\"auto_stop_ms\":1000"));
    apply(gpa, .{ .trace_state = .{ .browser = 405, .generation = g1, .state = .recording } }, 0);
    if (takeAnswerFor(81)) |a| gpa.free(a.json);
    const st1 = try traceTestStatus(gpa, 405, 5);
    defer gpa.free(st1);
    try std.testing.expect(std.mem.startsWith(u8, st1, "{\"state\":\"recording\",\"elapsed_ms\":") and std.mem.indexOf(u8, st1, "\"summary\"") == null);
    const gz = try traceTestGzip(gpa, false);
    defer gpa.free(gz);
    traceTestDeliver(gpa, 405, g1, gz);
    const st2 = try traceTestStatus(gpa, 405, 5);
    defer gpa.free(st2);
    try std.testing.expect(std.mem.startsWith(u8, st2, "{\"state\":\"filtering\",\"elapsed_ms\":"));
    traceTestPump(gpa);
    try std.testing.expect(trace_run.?.phase == .done); // 끝난 자리는 다음 start 까지 남는다 — 이것이 status 를 망가뜨렸다
    // 끝났다 — status 는 요약·파일 크기·sha256 이 든 done(전에는 `{state:"done",elapsed_ms,…}` 만이라 CLI 가 malformed).
    const after_auto = try traceTestStatus(gpa, 405, 5);
    defer gpa.free(after_auto);
    try std.testing.expect(std.mem.startsWith(u8, after_auto, "{\"state\":\"done\""));
    for ([_][]const u8{ "\"summary\":{", "\"file\":{\"gz_bytes\":", "\"sha256\":\"", "\"browser_and_gpu_threads\"" }) |n| try std.testing.expect(std.mem.indexOf(u8, after_auto, n) != null);
    try std.testing.expect(std.mem.indexOf(u8, after_auto, "elapsed_ms") == null);
    // 다시 물어도 같다 — 칸을 지우거나 옮기지 않는다, 그다음 stop 의 답이 status 와 바이트까지 같다, 파일도 그대로 읽힌다.
    const again = try traceTestStatus(gpa, 405, 5);
    defer gpa.free(again);
    try std.testing.expectEqualStrings(after_auto, again);
    try std.testing.expectEqual(@as(usize, 1), trace_kept.items.len);
    const stopped = switch (try browserTrace(gpa, 405, .{ .pane = 5, .params = &stop_p, .async_id = 82 })) {
        .ok => |json| json,
        else => return error.TestUnexpectedResult,
    };
    defer gpa.free(stopped);
    try std.testing.expectEqualStrings(stopped, after_auto);
    const after_stop = try traceTestStatus(gpa, 405, 5);
    defer gpa.free(after_stop);
    try std.testing.expectEqualStrings(stopped, after_stop);
    const read = try traceParams("{\"action\":\"read\",\"offset\":0}");
    switch (try browserTrace(gpa, 405, .{ .pane = 5, .params = &read, .async_id = 83 })) {
        .ok => |json| {
            defer gpa.free(json);
            try std.testing.expect(std.mem.indexOf(u8, json, "\"eof\":true") != null);
        },
        else => return error.TestUnexpectedResult,
    }
    // 다른 pane 도 그 탭의 결과를 status 로 본다(2026-11-17 A2 — stop 이 답하는 것과 같다).
    const other = try traceTestStatus(gpa, 405, 6);
    defer gpa.free(other);
    try std.testing.expectEqualStrings(stopped, other);
    // 버림 — status 는 stop 과 같은 이유·글(빈 이유가 아니다).
    _ = try browserTrace(gpa, 405, .{ .pane = 5, .params = &start_p, .async_id = 84 });
    const g2 = lastTraceFrame().?.generation;
    apply(gpa, .{ .trace_state = .{ .browser = 405, .generation = g2, .state = .recording } }, 0);
    if (takeAnswerFor(84)) |a| gpa.free(a.json);
    apply(gpa, .{ .trace_state = .{ .browser = 405, .generation = g2, .state = .discarded, .reason = .human_input } }, 0);
    const disc = try traceTestStatus(gpa, 405, 5);
    defer gpa.free(disc);
    try std.testing.expect(std.mem.startsWith(u8, disc, "{\"state\":\"discarded\",\"reason\":\"human_input\",\"message\":\"someone used this tab"));
    const disc_stop = switch (try browserTrace(gpa, 405, .{ .pane = 5, .params = &stop_p, .async_id = 85 })) {
        .ok => |json| json,
        else => return error.TestUnexpectedResult,
    };
    defer gpa.free(disc_stop);
    try std.testing.expectEqualStrings(disc_stop, disc);
    // 실패 — 같은 꼴(이유·글).
    _ = try browserTrace(gpa, 405, .{ .pane = 5, .params = &start_p, .async_id = 86 });
    const g3 = lastTraceFrame().?.generation;
    apply(gpa, .{ .trace_state = .{ .browser = 405, .generation = g3, .state = .recording } }, 0);
    if (takeAnswerFor(86)) |a| gpa.free(a.json);
    apply(gpa, .{ .trace_state = .{ .browser = 405, .generation = g3, .state = .failed, .reason = .cdp_error } }, 0);
    const failed = try traceTestStatus(gpa, 405, 5);
    defer gpa.free(failed);
    try std.testing.expect(std.mem.startsWith(u8, failed, "{\"state\":\"failed\",\"reason\":\"cdp_error\",\"message\":\"Chromium refused the trace\""));
    // 칸이 지워지면(grant 철회) 끝난 자리가 남아 있어도 status 는 idle — stop 이 not_tracing 인 것과 같다(끝난 단계 이름을 내지 않는다).
    traceSync(&.{});
    try std.testing.expect(trace_run != null and trace_run.?.phase == .failed);
    const gone = try traceTestStatus(gpa, 405, 5);
    defer gpa.free(gone);
    try std.testing.expectEqualStrings("{\"state\":\"idle\"}", gone);
}

test "W9e② 20 회 검증 v1 R2: 망가진 sidecar 가 trace_frames 를 끝없이 보내도 maru 의 프레임 집합은 상한(65,536)에서 멈춘다 — 넘는 새 id 면 frames_overflow 로 버림, 이미 쥔 id 를 다시 보내는 것은 넘침이 아니다, 버린 뒤·거르기에 넘긴 뒤의 것은 더하지 않는다" {
    const gpa = std.testing.allocator;
    state = .running;
    test_record_sends = true;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{404});
    const start_p = try traceParams("{\"action\":\"start\"}");
    const stop_p = try traceParams("{\"action\":\"stop\"}");
    _ = try browserTrace(gpa, 404, .{ .pane = 5, .params = &start_p, .async_id = 41 });
    const g = lastTraceFrame().?.generation;
    apply(gpa, .{ .trace_state = .{ .browser = 404, .generation = g, .state = .recording } }, 0);
    if (takeAnswerFor(41)) |a| gpa.free(a.json);
    _ = try browserTrace(gpa, 404, .{ .pane = 5, .params = &stop_p, .async_id = 42 });
    apply(gpa, .{ .trace_state = .{ .browser = 404, .generation = g, .state = .receiving } }, 0);
    const cap = ws.message.max_trace_frames_total;
    const per = ws.message.max_trace_frame_ids;
    var bufs: [per][32]u8 = undefined;
    // `from` 부터 64 개의 서로 다른 id(32 자 16 진).
    const Send = struct {
        fn batch(a: std.mem.Allocator, b: *[per][32]u8, gen: u32, from: usize) void {
            var f: ws.message.TraceFrames = .{ .browser = 404, .generation = gen, .count = per };
            for (0..per) |i| f.ids[i] = std.fmt.bufPrint(&b[i], "{X:0>32}", .{from + i}) catch unreachable;
            apply(a, .{ .trace_frames = f }, 0);
        }
    };
    var n: usize = 0;
    while (n < cap) : (n += per) Send.batch(gpa, &bufs, g, n);
    try std.testing.expectEqual(@as(usize, cap), trace_run.?.frames.count());
    try std.testing.expect(trace_run.?.phase == .receiving and takeAnswerFor(42) == null);
    // 정직한 다시 보냄(이미 쥔 id) — 상한에 있어도 넘침이 아니다.
    Send.batch(gpa, &bufs, g, 0);
    try std.testing.expect(trace_run.?.phase == .receiving);
    // 상한을 넘는 새 id — 버림(frames_overflow), 기다리던 stop 에 이유를 싣고, 집합은 더 자라지 않는다.
    Send.batch(gpa, &bufs, g, cap);
    try std.testing.expect(trace_run.?.phase == .discarded);
    try std.testing.expectEqual(@as(usize, cap), trace_run.?.frames.count());
    const over = takeAnswerFor(42).?;
    defer gpa.free(over.json);
    try std.testing.expect(std.mem.indexOf(u8, over.json, "\"state\":\"discarded\"") != null and std.mem.indexOf(u8, over.json, "\"reason\":\"frames_overflow\"") != null);
    // 버린 뒤에 오는 것도 더하지 않는다.
    Send.batch(gpa, &bufs, g, cap + per);
    try std.testing.expectEqual(@as(usize, cap), trace_run.?.frames.count());
    // 거르기에 넘긴 뒤(새 빈 집합)에 온 늦은 것도 더하지 않는다.
    _ = try browserTrace(gpa, 404, .{ .pane = 5, .params = &start_p, .async_id = 43 });
    const g2 = lastTraceFrame().?.generation;
    apply(gpa, .{ .trace_state = .{ .browser = 404, .generation = g2, .state = .recording } }, 0);
    if (takeAnswerFor(43)) |a| gpa.free(a.json);
    _ = try browserTrace(gpa, 404, .{ .pane = 5, .params = &stop_p, .async_id = 44 });
    const gz = try traceTestGzip(gpa, false);
    defer gpa.free(gz);
    traceTestDeliver(gpa, 404, g2, gz);
    try std.testing.expect(trace_run.?.phase == .filtering or trace_run.?.phase == .done);
    Send.batch(gpa, &bufs, g2, 0);
    try std.testing.expectEqual(@as(usize, 0), trace_run.?.frames.count());
    traceTestPump(gpa);
    const done = takeAnswerFor(44).?;
    defer gpa.free(done.json);
    try std.testing.expect(std.mem.indexOf(u8, done.json, "\"state\":\"done\"") != null);
}

test "W9e② 12 회차: 사람이 건드리는 메시지를 보내는 순간 maru 도 조건을 푼다 — sidecar 의 풀림 알림을 못 읽고 다시 떠도 옛 조건을 재생하지 않는다" {
    const gpa = std.testing.allocator;
    state = .running;
    test_record_sends = true;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{406});
    networkSync(&.{.{ .tab = 406, .who = 7, .any_host = true, .pane = 5, .birth = true }});
    emulationSync(&.{.{ .tab = 406, .who = 0, .any_host = true, .pane = 5, .birth = true }});
    const provider = @import("control_self_origin_macos.zig").provider();
    const me = provider.lookup(provider.ctx, @intCast(std.c.getpid())).?;
    const alive: maru.session.control_self_origin.Owner = .{ .job = .{ .pid = me.pid, .start_us = me.start_us } };
    const p = try emuParams("{\"action\":\"set\",\"cpu\":4,\"network\":\"slow-3g\"}");
    switch (try browserEmulate(gpa, 406, .{ .pane = 5, .any_host = true, .birth = true, .params = &p, .owner = alive })) {
        .ok => |json| gpa.free(json),
        .fail => return error.TestUnexpectedResult,
    }
    var eb: [160]u8 = undefined;
    const surface = surfaces.getPtr(406).?;
    const set_gen = surface.emu.gen;
    // 지켜보기(포인터 옮김)는 풀지 않는다.
    outbox_pending.clearRetainingCapacity();
    _ = sendInput(gpa, .{ .mouse = .{ .browser = 406, .kind = .move, .point = .{ .x = 3, .y = 4 } } });
    try std.testing.expect(emulation(406, &eb) != null);
    // 사람의 누름 — 그 입력 뒤에 CPU 를 뺀 상태를 곧 보낸다(sidecar 의 알림을 기다리지 않는다).
    outbox_pending.clearRetainingCapacity();
    _ = sendInput(gpa, .{ .mouse = .{ .browser = 406, .kind = .down, .point = .{ .x = 3, .y = 4 }, .click_count = 1 } });
    var all: [16]Message = undefined;
    const n = sentFrames(&all);
    try std.testing.expect(n == 2 and all[0] == .mouse and all[1] == .emulation and !all[1].emulation.flags.cpu and !all[1].emulation.flags.network);
    try std.testing.expect(surface.emu.settings.cpu == null and surface.emu.settings.network == null);
    try std.testing.expect(emulation(406, &eb) == null and takeConditionsNotice(406));
    // sidecar 가 같은 입력으로 푼 늦은 알림(옛 세대)은 아무것도 바꾸지 않는다 — 다시 보내지 않는다.
    outbox_pending.clearRetainingCapacity();
    apply(gpa, .{ .emulation_state = .{ .browser = 406, .generation = set_gen, .fit_scale = 1, .released_mask = 1 << 7, .cpu_release = .human_input } }, 0);
    try std.testing.expectEqual(@as(usize, 0), sentFrames(&all));
    // sidecar 가 다시 떠도(새 브라우저) 재생할 조건이 없다.
    surface.emu.browserRecreated();
    sendEmulation(gpa, 406, surface);
    for (all[0..sentFrames(&all)]) |m| if (m == .emulation) try std.testing.expect(!m.emulation.flags.cpu and !m.emulation.flags.network);
    // 사람의 이동(주소창)도 같다.
    switch (try browserEmulate(gpa, 406, .{ .pane = 5, .any_host = true, .birth = true, .params = &p, .owner = alive })) {
        .ok => |json| gpa.free(json),
        .fail => return error.TestUnexpectedResult,
    }
    // 에이전트의 이동(user 거짓)·멈춤은 사람이 아니다.
    send(gpa, .{ .navigate = .{ .browser = 406, .url = "https://a.test/", .user = false } });
    send(gpa, .{ .nav_action = .{ .browser = 406, .action = .stop, .user = true } });
    try std.testing.expect(emulation(406, &eb) != null);
    send(gpa, .{ .navigate = .{ .browser = 406, .url = "https://a.test/", .user = true } });
    try std.testing.expect(emulation(406, &eb) == null);
}

test "W9e② v20c N3: 사람의 sheet 답(대화상자·파일·권한)은 사람이 그 탭을 쓴 것 — maru 가 곧 조건을 풀고 답에 user 를 싣는다, 에이전트·자동 답은 아니다" {
    const gpa = std.testing.allocator;
    state = .running;
    test_record_sends = true;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{406});
    networkSync(&.{.{ .tab = 406, .who = 7, .any_host = true, .pane = 5, .birth = true }});
    emulationSync(&.{.{ .tab = 406, .who = 0, .any_host = true, .pane = 5, .birth = true }});
    const provider = @import("control_self_origin_macos.zig").provider();
    const me = provider.lookup(provider.ctx, @intCast(std.c.getpid())).?;
    const alive: maru.session.control_self_origin.Owner = .{ .job = .{ .pid = me.pid, .start_us = me.start_us } };
    const p = try emuParams("{\"action\":\"set\",\"cpu\":4,\"network\":\"slow-3g\"}");
    var eb: [160]u8 = undefined;
    var all: [16]Message = undefined;
    const Case = struct { kind: enum { dialog, file, permission }, by: ReplyBy };
    for ([_]Case{
        .{ .kind = .dialog, .by = .program },
        .{ .kind = .dialog, .by = .human },
        .{ .kind = .file, .by = .program },
        .{ .kind = .file, .by = .human },
        .{ .kind = .permission, .by = .program },
        .{ .kind = .permission, .by = .human },
    }, 0..) |c, i| {
        switch (try browserEmulate(gpa, 406, .{ .pane = 5, .any_host = true, .birth = true, .params = &p, .owner = alive })) {
            .ok => |json| gpa.free(json),
            .fail => return error.TestUnexpectedResult,
        }
        const req: ws.message.RequestId = @intCast(i + 1);
        switch (c.kind) {
            .dialog => apply(gpa, .{ .js_dialog = .{ .browser = 406, .request = req, .kind = .prompt, .origin = "", .message = "" } }, 0),
            .file => apply(gpa, .{ .file_dialog = .{ .browser = 406, .request = req, .mode = .open } }, 0),
            .permission => apply(gpa, .{ .permission_request = .{ .browser = 406, .request = req, .origin = "https://meet.example", .media = 0b11 } }, 0),
        }
        const token = testDialogToken(406).?;
        outbox_pending.clearRetainingCapacity();
        switch (c.kind) {
            .dialog => replyDialog(gpa, 406, token, true, "typed", false, c.by),
            .file => replyFileDialog(gpa, 406, token, false, c.by),
            .permission => _ = replyPermission(gpa, 406, token, .deny, c.by),
        }
        const n = sentFrames(&all);
        try std.testing.expect(n >= 1);
        const user = switch (all[0]) {
            .dialog_reply => |v| v.user,
            .file_dialog_reply => |v| v.user,
            .permission_reply => |v| v.user,
            else => return error.TestUnexpectedResult,
        };
        const human = c.by == .human;
        try std.testing.expectEqual(human, user);
        // 사람의 답이면 곧 CPU·네트워크를 뺀 상태가 뒤따른다(sidecar 의 알림을 기다리지 않는다), 아니면 조건은 그대로.
        try std.testing.expectEqual(human, emulation(406, &eb) == null);
        if (human) try std.testing.expect(n == 2 and all[1] == .emulation and !all[1].emulation.flags.cpu and !all[1].emulation.flags.network);
        _ = takeConditionsNotice(406);
    }
}

test "W9e② v20c N4: 사람이 에이전트 탭의 팝업(같은 팝업 가족)을 몰면 연 탭의 CPU 도 곧 푼다 — 네트워크는 그 탭의 요청만이라 남고, 가족 밖 탭은 그대로" {
    const gpa = std.testing.allocator;
    state = .running;
    test_record_sends = true;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{ 406, 407, 408 });
    testSetPopupFamily(407, 406); // 406 이 연 팝업
    networkSync(&.{ .{ .tab = 406, .who = 7, .any_host = true, .pane = 5, .birth = true }, .{ .tab = 408, .who = 7, .any_host = true, .pane = 5, .birth = true } });
    emulationSync(&.{ .{ .tab = 406, .who = 0, .any_host = true, .pane = 5, .birth = true }, .{ .tab = 408, .who = 0, .any_host = true, .pane = 5, .birth = true } });
    const provider = @import("control_self_origin_macos.zig").provider();
    const me = provider.lookup(provider.ctx, @intCast(std.c.getpid())).?;
    const alive: maru.session.control_self_origin.Owner = .{ .job = .{ .pid = me.pid, .start_us = me.start_us } };
    const p = try emuParams("{\"action\":\"set\",\"cpu\":4,\"network\":\"slow-3g\"}");
    for ([_]u64{ 406, 408 }) |tab| switch (try browserEmulate(gpa, tab, .{ .pane = 5, .any_host = true, .birth = true, .params = &p, .owner = alive })) {
        .ok => |json| gpa.free(json),
        .fail => return error.TestUnexpectedResult,
    };
    outbox_pending.clearRetainingCapacity();
    _ = sendInput(gpa, .{ .mouse = .{ .browser = 407, .kind = .down, .point = .{ .x = 3, .y = 4 }, .click_count = 1 } });
    var all: [16]Message = undefined;
    const n = sentFrames(&all);
    try std.testing.expect(n == 2 and all[0] == .mouse and all[1] == .emulation and all[1].emulation.browser == 406);
    try std.testing.expect(!all[1].emulation.flags.cpu and all[1].emulation.flags.network);
    const opener = surfaces.getPtr(406).?;
    try std.testing.expect(opener.emu.settings.cpu == null and opener.emu.settings.network != null);
    try std.testing.expect(takeConditionsNotice(406));
    // 가족 밖(408)은 그대로.
    try std.testing.expect(surfaces.getPtr(408).?.emu.settings.cpu != null);
    // 거꾸로 — 사람이 연 탭(뿌리)을 몰면 그 탭의 조건이 풀린다(가족의 다른 탭에 조건이 있으면 그것도 — 같은 판단).
    outbox_pending.clearRetainingCapacity();
    _ = sendInput(gpa, .{ .mouse = .{ .browser = 406, .kind = .down, .point = .{ .x = 3, .y = 4 }, .click_count = 1 } });
    try std.testing.expect(opener.emu.settings.network == null);
}

test "W9e②: 조건의 주인 — 끝난 주인(없는 pid)의 CPU 는 앱 tick 이 지우고 보낸다, 살아 있는 주인(이 프로세스)은 그대로" {
    const gpa = std.testing.allocator;
    state = .running;
    test_record_sends = true;
    defer testTeardown(gpa);
    gpa_ref = gpa;
    try testSurfaces(gpa, &.{ 404, 405 });
    networkSync(&.{ .{ .tab = 404, .who = 7, .any_host = true, .pane = 5, .birth = true }, .{ .tab = 405, .who = 7, .any_host = true, .pane = 5, .birth = true } });
    emulationSync(&.{ .{ .tab = 404, .who = 0, .any_host = true, .pane = 5, .birth = true }, .{ .tab = 405, .who = 0, .any_host = true, .pane = 5, .birth = true } });
    const provider = @import("control_self_origin_macos.zig").provider();
    const me = provider.lookup(provider.ctx, @intCast(std.c.getpid())).?;
    const alive: maru.session.control_self_origin.Owner = .{ .job = .{ .pid = me.pid, .start_us = me.start_us } };
    // 같은 pid 라도 시작 시각이 다르면 다른 프로세스다(pid 재사용).
    const gone: maru.session.control_self_origin.Owner = .{ .job = .{ .pid = me.pid, .start_us = me.start_us +% 1 } };
    const p = try emuParams("{\"action\":\"set\",\"cpu\":4}");
    switch (try browserEmulate(gpa, 404, .{ .pane = 5, .any_host = true, .birth = true, .params = &p, .owner = gone })) {
        .ok => |json| gpa.free(json),
        .fail => return error.TestUnexpectedResult,
    }
    switch (try browserEmulate(gpa, 405, .{ .pane = 5, .any_host = true, .birth = true, .params = &p, .owner = alive })) {
        .ok => |json| gpa.free(json),
        .fail => return error.TestUnexpectedResult,
    }
    outbox_pending.clearRetainingCapacity();
    reapConditionOwners(gpa, monotonicNow(), true);
    var buf: [16]Message = undefined;
    const sent = emuFrames(&buf);
    try std.testing.expect(sent.len == 1 and sent[0].emulation.browser == 404 and !sent[0].emulation.flags.cpu);
    var eb: [160]u8 = undefined;
    try std.testing.expect(emulation(404, &eb) == null);
    const e = emulation(405, &eb).?;
    try std.testing.expect(std.mem.indexOf(u8, e.summary, "CPU") != null);
    // 주인이 없으면 걸지 않는다(no_agent_process).
    switch (try browserEmulate(gpa, 405, .{ .pane = 5, .any_host = true, .birth = true, .params = &p })) {
        .ok => |json| {
            gpa.free(json);
            return error.TestUnexpectedResult;
        },
        .fail => |f| try std.testing.expectEqualStrings("no_agent_process", f.reason),
    }
}

// ── 2026-11-18: 에이전트가 권한 요청에 답한다(browser.permissions·permission) ──────────────────────────────────────────────

test "agent permission: 목록은 가족의 요청(기억된 위치 빼고, 사람이 맡음·에이전트 허용 중), 차단·닫기는 곧 답하고 허용은 창이 사람의 길로 — 맡음·창 닫힘·끝 기록, user 는 거짓" {
    const gpa = std.testing.allocator;
    state = .running;
    test_record_sends = true;
    defer forgetAllLocations(gpa);
    defer testTeardown(gpa);
    try testSurfaces(gpa, &.{ 7, 8 });
    surfaces.getPtr(8).?.popup_family = 7;
    var acc: TestAccess = .{ .granted = 1 << 7 };
    const s7 = surfaces.getPtr(7).?;
    const notif = ws.message.PermissionKind.notifications.bit();
    const geo = ws.message.PermissionKind.geolocation.bit();
    const site = "https://maps.example";
    try std.testing.expectError(error.NoRequest, agentAnswerPermission(gpa, 7, null, .allow, acc.access()));
    // JS 대화상자는 권한 답의 대상이 아니다.
    apply(gpa, .{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .alert, .origin = "", .message = "" } }, 0);
    try std.testing.expectError(error.NoRequest, agentAnswerPermission(gpa, 7, testLastDialog(7).token, .allow, acc.access()));
    replyDialog(gpa, 7, testLastDialog(7).token, true, "", false, .program);
    outbox_pending.clearRetainingCapacity();

    // 알림 요청 — 사람의 sheet 가 맡았다(창 11).
    apply(gpa, .{ .permission_request = .{ .browser = 7, .request = 2, .origin = "https://news.example", .kinds = notif } }, 0);
    const t_notif = testLastDialog(7).token;
    markDialogShown(7, t_notif, 11);
    var buf: [8]PermissionEntry = undefined;
    var list = permissionList(7, &buf);
    try std.testing.expectEqual(@as(usize, 1), list.len);
    try std.testing.expect(list[0].tab == 7 and list[0].token == t_notif and list[0].kinds == notif and list[0].shown and !list[0].answering);
    try std.testing.expectEqualStrings("https://news.example", list[0].origin);
    // 허용 — 표시만 한다(창이 사람의 허용과 같은 Swift 길로 답한다). sheet 는 맡음에서 빠지고 답은 아직 없다.
    const before_user = s7.user_action_ms;
    const r = try agentAnswerPermission(gpa, 7, null, .allow, acc.access());
    try std.testing.expect(r.waits and r.token == t_notif and r.tab == 7);
    try std.testing.expect(s7.agent_input_ms > never_ms);
    list = permissionList(7, &buf);
    try std.testing.expect(!list[0].shown and list[0].answering);
    try std.testing.expect(nextDialog(7) == null); // sheet 로 다시 띄우지 않는다
    try std.testing.expectError(error.AlreadyAllowing, agentAnswerPermission(gpa, 7, t_notif, .allow, acc.access()));
    try std.testing.expectError(error.NoRequest, agentAnswerPermission(gpa, 7, null, .block, acc.access())); // 번호 없는 답은 진행 중인 것을 건너뛴다
    try std.testing.expectEqual(@as(usize, 0), outbox_pending.items.len);
    // 창 12 가 맡는다 — 한 창만. sheet 를 띄웠던 창 11 이 닫혀도 「못 물음」 으로 끝내지 않는다. 맡은 창 12 가 닫히면 맡음만 풀린다.
    const taken = nextAgentAllow(12).?;
    try std.testing.expect(taken.surface_id == 7 and taken.token == t_notif and taken.kinds == notif and taken.media == 0);
    try std.testing.expect(nextAgentAllow(13) == null);
    cancelDialogsShownBy(gpa, 11);
    try std.testing.expect(dialogPending(7, t_notif) != null);
    cancelDialogsShownBy(gpa, 12);
    try std.testing.expectEqual(t_notif, nextAgentAllow(13).?.token);
    // 창의 답(에이전트의 답 — user 거짓). 끝은 한 번 가져간다. 사람의 손댐 시각은 그대로.
    try std.testing.expect(replyPermission(gpa, 7, t_notif, .accept, .agent));
    try std.testing.expectEqual(AgentOutcome.answered, takeAgentOutcome(t_notif).?.outcome);
    try std.testing.expect(takeAgentOutcome(t_notif) == null);
    try std.testing.expectEqual(before_user, s7.user_action_ms);

    // 위치 — 허용은 사람의 허용처럼 그 (탭, 출처)를 기록한다(다음 요청은 sheet 없이). 좌표가 없으면 no_location.
    apply(gpa, .{ .permission_request = .{ .browser = 7, .request = 3, .origin = site, .kinds = geo } }, 0);
    const t_geo = testLastDialog(7).token;
    _ = try agentAnswerPermission(gpa, 7, t_geo, .allow, acc.access());
    try std.testing.expect(nextDialog(7) == null); // 띄운 적 없는 요청도 — 에이전트가 허용했으면 sheet 로 띄우지 않는다
    _ = nextAgentAllow(12).?;
    try std.testing.expect(replyLocation(gpa, 7, t_geo, null, .accept, .agent));
    try std.testing.expectEqual(AgentOutcome.no_location, takeAgentOutcome(t_geo).?.outcome);
    try std.testing.expect(locationAllowed(7, site));
    // 기억된 위치 요청은 답할 일이 아니다 — 목록·번호 모두에서 빠진다.
    apply(gpa, .{ .permission_request = .{ .browser = 7, .request = 4, .origin = site, .kinds = geo, .remembered = true } }, 0);
    const t_rem = testLastDialog(7).token;
    try std.testing.expectEqual(@as(usize, 0), permissionList(7, &buf).len);
    try std.testing.expectError(error.NoRequest, agentAnswerPermission(gpa, 7, t_rem, .block, acc.access()));
    try std.testing.expect(replyLocation(gpa, 7, nextLocation(11).?.token, .{ .latitude = 1, .longitude = 2, .accuracy = 3 }, .accept, .program));
    // 허용 중인 위치 요청을 차단으로 덮는다 — 곧 차단(사람의 차단처럼 기록도 지운다), 늦은 창의 답은 무동작.
    apply(gpa, .{ .permission_request = .{ .browser = 7, .request = 5, .origin = site, .kinds = geo } }, 0);
    const t_geo2 = testLastDialog(7).token;
    _ = try agentAnswerPermission(gpa, 7, null, .allow, acc.access());
    _ = nextAgentAllow(12).?;
    const blocked = try agentAnswerPermission(gpa, 7, t_geo2, .block, acc.access());
    try std.testing.expect(!blocked.waits);
    try std.testing.expect(!locationAllowed(7, site));
    try std.testing.expect(!replyLocation(gpa, 7, t_geo2, .{ .latitude = 1, .longitude = 2, .accuracy = 3 }, .accept, .agent));
    try std.testing.expectEqual(ws.message.PermissionResult.deny, takeAgentOutcome(t_geo2).?.result);
    // 팝업(가족 8)의 미디어 요청 — 번호로만, grant 가 있어야. macOS 가 막으면 macos_blocked. 닫기는 곧 dismiss.
    apply(gpa, .{ .permission_request = .{ .browser = 8, .request = 6, .origin = "https://meet.example", .media = 0b11 } }, 0);
    const t_cam = testLastDialog(8).token;
    try std.testing.expectError(error.NoRequest, agentAnswerPermission(gpa, 7, null, .allow, acc.access())); // 번호 없이는 자기 탭만
    try std.testing.expectError(error.NoRequest, agentAnswerPermission(gpa, 7, t_cam, .allow, acc.access())); // grant 없는 가족 탭
    list = permissionList(7, &buf);
    try std.testing.expect(list.len == 1 and list[0].tab == 8 and list[0].media == 0b11 and !list[0].shown);
    acc.granted |= 1 << 8;
    _ = try agentAnswerPermission(gpa, 7, t_cam, .allow, acc.access());
    try std.testing.expectEqual(@as(u8, 0b11), nextAgentAllow(12).?.media);
    try std.testing.expect(replyPermission(gpa, 8, t_cam, .ignore, .agent));
    try std.testing.expectEqual(AgentOutcome.macos_blocked, takeAgentOutcome(t_cam).?.outcome);
    apply(gpa, .{ .permission_request = .{ .browser = 7, .request = 7, .origin = "", .kinds = ws.message.PermissionKind.local_fonts.bit() } }, 0);
    try std.testing.expect(!(try agentAnswerPermission(gpa, 7, null, .dismiss, acc.access())).waits);

    var frames: [16]Message = undefined;
    const n = sentFrames(&frames);
    try std.testing.expectEqual(@as(usize, 8), n);
    try std.testing.expect(frames[0].permission_reply.request == 2 and frames[0].permission_reply.result == .accept and !frames[0].permission_reply.user);
    try std.testing.expect(frames[1].geolocation.request == 3 and !frames[1].geolocation.available);
    try std.testing.expect(frames[2].permission_reply.request == 3 and frames[2].permission_reply.result == .accept and !frames[2].permission_reply.user);
    try std.testing.expect(frames[3].geolocation.request == 4 and frames[4].permission_reply.request == 4);
    try std.testing.expect(frames[5].permission_reply.request == 5 and frames[5].permission_reply.result == .deny and !frames[5].permission_reply.user);
    try std.testing.expect(frames[6].permission_reply.request == 6 and frames[6].permission_reply.result == .ignore);
    try std.testing.expect(frames[7].permission_reply.request == 7 and frames[7].permission_reply.result == .dismiss and !frames[7].permission_reply.user);
}

// ── 사이트 권한 창(2026-11-18) ──────────────────────────────────────────────────────────────────────────────────

test "사이트 권한: 묻기·답의 사본·세대, 옛 번호의 답은 버린다, 지우기는 표에 있는 (종류, 출처)만 — 다시 묻는 중에도(위치는 maru 기록도), 엔진 없음, 보이는 출처" {
    const gpa = std.testing.allocator;
    state = .running;
    test_record_sends = true;
    const old_decided = decided;
    decided = true;
    defer decided = old_decided;
    defer testResetSitePermissions(gpa);
    defer forgetAllLocations(gpa);
    defer testTeardown(gpa);
    try std.testing.expectEqual(SitePermState.idle, sitePermissionsState());
    const g0 = sitePermissionsGeneration();
    sitePermissionsRefresh(gpa);
    try std.testing.expectEqual(SitePermState.waiting, sitePermissionsState());
    try std.testing.expect(sitePermissionsGeneration() != g0);
    var frames: [4]Message = undefined;
    try std.testing.expectEqual(@as(usize, 1), sentFrames(&frames));
    const first = frames[0].site_permissions.request;
    try std.testing.expect(first != 0 and frames[0].site_permissions.reset_kind == 0);
    outbox_pending.clearRetainingCapacity();
    // 다시 묻는다 — 옛 번호의 답은 버린다.
    sitePermissionsRefresh(gpa);
    const second = first + 1;
    var stale: ws.message.SitePermissionsList = .{ .request = first, .total = 1, .unlisted = 0, .count = 1 };
    stale.entries[0] = .{ .kind = .camera, .setting = .allow, .origin = "https://old.example" };
    apply(gpa, .{ .site_permissions_list = stale }, 0);
    try std.testing.expectEqual(@as(usize, 0), sitePermissionsRows().len);
    var list: ws.message.SitePermissionsList = .{ .request = second, .total = 5, .unlisted = 2, .count = 3 };
    list.entries[0] = .{ .kind = .midi_sysex, .setting = .block, .origin = "https://b.example:443" };
    list.entries[1] = .{ .kind = .geolocation, .setting = .allow, .origin = "https://a.example:443" };
    list.entries[2] = .{ .kind = .notifications, .setting = .allow, .origin = "https://b.example:443" };
    apply(gpa, .{ .site_permissions_list = list }, 0);
    try std.testing.expectEqual(SitePermState.ready, sitePermissionsState());
    const rows = sitePermissionsRows();
    try std.testing.expectEqual(@as(usize, 3), rows.len);
    // 출처, 그다음 종류 차례 — 기본 포트는 보이지 않는다(지울 때는 받은 그대로).
    try std.testing.expectEqualStrings("https://a.example", rows[0].display);
    try std.testing.expectEqualStrings("https://a.example:443", rows[0].origin);
    try std.testing.expect(rows[1].kind == .notifications and rows[2].kind == .midi_sysex);
    try std.testing.expectEqual(@as(u32, 2), sitePermissionsHidden().more);
    try std.testing.expectEqual(@as(u32, 2), sitePermissionsHidden().unlisted);
    // 지우기 — 세대가 지금 것이 아니면 하지 않는다. 위치는 maru 의 (탭, 출처) 기록도.
    allowLocation(gpa, 7, "https://a.example:443");
    const g = sitePermissionsGeneration();
    outbox_pending.clearRetainingCapacity();
    _ = g;
    try std.testing.expect(!sitePermissionReset(gpa, .camera, "https://a.example:443")); // 표에 없는 (종류, 출처)
    try std.testing.expect(!sitePermissionReset(gpa, .geolocation, "https://a.example")); // 보이는 출처가 아니라 받은 그대로로 찾는다
    try std.testing.expectEqual(@as(usize, 0), outbox_pending.items.len);
    sitePermissionsRefresh(gpa); // 창이 키가 되며 다시 물어도(세대가 오른다) 그 행은 아직 표에 있다 — 지운다
    outbox_pending.clearRetainingCapacity();
    try std.testing.expect(sitePermissionReset(gpa, .geolocation, "https://a.example:443"));
    try std.testing.expect(!locationAllowed(7, "https://a.example:443"));
    try std.testing.expectEqual(@as(usize, 1), sentFrames(&frames));
    try std.testing.expectEqual(@as(u8, @backingInt(ws.message.SitePermissionKind.geolocation)), frames[0].site_permissions.reset_kind);
    try std.testing.expectEqualStrings("https://a.example:443", frames[0].site_permissions.reset_origin);
    try std.testing.expectEqual(SitePermState.waiting, sitePermissionsState());
    // 기다리는 사이 엔진이 멈췄다 — 엔진 없음.
    state = .failed;
    try std.testing.expectEqual(SitePermState.engine_off, sitePermissionsState());
    sitePermissionsRefresh(gpa);
    try std.testing.expectEqual(SitePermState.engine_off, sitePermissionsState());
    state = .running;
    try std.testing.expectEqualStrings("http://h", displayOrigin("http://h:80"));
    try std.testing.expectEqualStrings("http://h:8080", displayOrigin("http://h:8080"));
    try std.testing.expectEqualStrings("https://h:8443", displayOrigin("https://h:8443"));
    try std.testing.expectEqualStrings("http://h:443", displayOrigin("http://h:443"));
}
