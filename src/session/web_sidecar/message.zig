//! 웹 OSR sidecar 제어 채널의 메시지 모양(W1a) — tag·방향·닫힌 enum·본문 구조체. 바이트 배치는 `codec.zig`.

const std = @import("std");

/// 0~31 과 128~191 은 maru → sidecar, 32~127 과 192~ 는 sidecar → maru(0~31 이 찬 뒤 W6m① 이 둘째 구간을 열었다). 받는 쪽은
/// `StreamingDecoder` 의 방향으로 거꾸로 온 frame 을 거절한다.
pub const Tag = enum(u8) {
    hello = 0,
    create_browser = 1,
    destroy_browser = 2,
    resize = 3,
    set_hidden = 4,
    set_focus = 5,
    navigate = 6,
    shutdown = 7,
    /// 픽셀 채널(W2): maru 가 연 mach 받는 port 의 bootstrap 이름과 비밀 토큰(C3). 이것으로만 건넨다.
    frame_channel = 8,
    /// 뒤로·앞으로·새로고침·멈춤(W3b — 주소창 버튼).
    nav_action = 9,
    /// 입력(W4 — C5). 좌표는 view 좌상단 기준 DIP 다(CEF 의 view 좌표). 라우팅(누구에게 보낼지)은 maru 가 정했다.
    mouse = 10,
    wheel = 11,
    key = 12,
    ime_set_composition = 13,
    ime_commit_text = 14,
    /// 조합 중인 글을 그대로 확정한다(키 대상이 바뀌는 모달 에지 — C5).
    ime_finish_composing = 15,
    ime_cancel_composition = 16,
    /// 주 프레임 편집 명령(⌘A/C/V/X/Z — 메뉴와 단축키).
    edit_command = 17,
    /// 제스처 주인이 바뀌었다 — 페이지가 잡은 마우스 capture 를 놓게 한다(모달 에지 — C5).
    capture_lost = 18,
    /// JS 대화상자의 답(W5a — C6). 요청 번호는 `js_dialog` 가 준 것이다.
    dialog_reply = 19,
    /// 파일 선택의 경로 하나(W5a). 여러 개면 여러 번 보내고 `file_dialog_reply` 로 끝낸다.
    file_dialog_path = 20,
    file_dialog_reply = 21,
    /// 권한 요청의 답(W5b — C6). 요청 번호는 `permission_request` 가 준 것이다.
    permission_reply = 22,
    /// 위치 요청에 줄 좌표(W5b2) — 허용으로 답하기 **전에** 보낸다. sidecar 는 그 브라우저에 DevTools 위치 덮어쓰기를 건다
    /// (Chromium 의 위치 공급자는 CEF 에서 돌지 않는다 — 실측).
    geolocation = 23,
    /// 사용자가 maru 알림(배너·목록)을 눌렀다(W5c) — sidecar 는 그 페이지 알림의 `click` 을 부른다(Chrome 과 같다).
    web_notification_click = 24,
    /// 우클릭 메뉴에서 고른 것(W6c — D5). 메뉴 번호는 `context_menu` 가 준 것이다. 고르지 않고 닫았으면 `cancel`.
    context_menu_command = 25,
    /// 밖에서 끌어 온 것의 한 조각(W6d① — 파일 경로·글·HTML·주소·주소 제목). `drag_target` 의 enter 앞에 보낸다 — sidecar 는
    /// 브라우저마다 쌓았다가 enter 에서 drag data 를 만든다. 글·HTML 은 글자 경계에서 나눠 여러 번 보내면 이어 붙인다.
    drag_data = 26,
    /// 끌기가 그 탭 본문에 들어왔다·움직였다·나갔다·놓였다(W6d① — CEF `drag_target_*`). 좌표는 view DIP, 허용 동작은 macOS 와
    /// CEF 가 같은 비트다(복사 1·링크 2·일반 4·개인 8·이동 16·삭제 32).
    drag_target = 27,
    /// 페이지에서 시작한 끌기(W6d② — `drag_out`)가 끝났다 — 놓인 자리(그 탭 view DIP)와 받은 동작(0 = 취소). sidecar 는
    /// CEF `drag_source_ended_at`·`drag_source_system_drag_ended` 를 부르고 쥔 끌기 데이터를 놓는다. 끌기 번호가 지금 끌기가 아니면 버린다.
    drag_source_end = 28,
    /// 끌어낸 이미지의 파일 내용을 청한다(W6d③ — Finder 가 놓은 뒤 파일을 청할 때만). sidecar 는 끌기 시작 때 받아 둔 그 번호의 내용을
    /// `drag_out_data`(파일 내용) 조각으로 보내고 `drag_file_ready` 로 끝낸다.
    drag_file_request = 29,
    /// 팝업 브라우저에 쓸 번호 하나를 맡긴다(W6f — maru 의 surface id, 아직 쓰지 않은 것). 페이지가 연 팝업을 sidecar 가 CEF 로 만들게
    /// 두고 이 번호로 등록한다 — 원래 페이지와 이어진다(`window.opener`·`postMessage`·이름 창·`close`). 맡긴 번호가 없으면 주소만
    /// 보낸다(`open_tab` — W6e). sidecar 는 `max_popup_reserve` 개까지 쥔다(넘치면 버린다).
    popup_reserve = 30,
    /// 사용자가 그 탭을 닫는다 — 페이지에 묻고 닫는다(W6j — 강제하지 않는 닫기). 떠나기 확인을 건 페이지면 `js_dialog`
    /// (`before_unload`)가 오고, 머무르기면 브라우저는 그대로다. 묻지 않는 페이지는 곧바로 닫힌다(`browser_closed`). 질문도 닫힘도
    /// 없으면(처리기가 멈춤) maru 가 시한 뒤 `destroy_browser` 로 강제한다 — 질문이 떠 있는 동안은 사용자를 기다린다. maru → sidecar 의
    /// 첫 구간의 마지막 번호다.
    close_asking = 31,

    hello_ack = 32,
    browser_created = 33,
    browser_closed = 34,
    title_changed = 35,
    load_finished = 36,
    renderer_gone = 37,
    failure = 38,
    /// 주 프레임의 주소가 바뀌었다(W3b — 주소창).
    url_changed = 39,
    /// 뒤로·앞으로 가능 여부와 로딩 중(W3b — 주소창 버튼).
    nav_state = 40,
    /// 페이지가 원하는 마우스 커서(W4).
    cursor_changed = 41,
    /// IME 조합 글자들이 차지한 사각형(view DIP) — 후보창 위치(`firstRect`, W4).
    ime_range = 42,
    /// 페이지가 JS 대화상자(`alert`·`confirm`·`prompt`·떠나기 확인)를 띄우려 한다(W5a — C6). 페이지는 답이 올 때까지 멈춘다.
    js_dialog = 43,
    /// 페이지가 파일 선택을 띄우려 한다(W5a — C6).
    file_dialog = 44,
    /// 그 요청은 더는 답을 받지 않는다 — 페이지가 이동했거나 닫혔다(CEF `on_reset_dialog_state`). maru 는 떠 있는 창을 닫는다.
    /// 권한 요청(W5b)도 같다(CEF `on_dismiss_permission_prompt`).
    dialog_closed = 45,
    /// 페이지가 권한(카메라·마이크·위치·알림 등)을 청한다(W5b — C6). 답이 올 때까지 페이지의 그 요청만 기다린다.
    permission_request = 46,
    /// 페이지가 웹 알림을 띄웠다(W5c — C6). Chromium 은 웹 알림을 OS 로 보내지 않으므로(실측) sidecar 의 대리 스크립트가 받아
    /// 넘긴다 — 그 출처가 알림을 허용했을 때만.
    web_notification = 47,
    /// 페이지의 팝업 위젯(`<select>` 목록·색 선택기 등)이 열렸다·닫혔다(W6a — D4). CEF 154 구현에서는 사각형을 열릴 때 한 번만
    /// 알린다(`InitAsPopup` — 헤더는 옮기거나 크기를 바꿀 때도 부른다고 적는다, 다시 와도 같은 첫 세대를 보낸다). 열리면 view DIP 사각형과 그 팝업 링의 첫 세대, 닫히면 0 사각형·0 세대.
    /// 팝업의 픽셀은 본 화면과 다른 링으로 온다(`ring_message.popup_message_id`).
    popup_changed = 48,
    /// 페이지의 툴팁 글이 바뀌었다(W6b — HTML `title`). 빈 글이면 툴팁이 없다. sidecar 는 연달아 같은 글을 보내지 않고(CEF 는
    /// 요소 안에서 움직일 때마다 같은 글을 다시 부른다 — 실측), 페이지를 새로 불러오기 시작할 때·주 프레임 이동이 실패해 오류 페이지가 될 때·포인터가 떠날 때 기억한 글을
    /// 비우며 비어 있지 않았으면 빈 글을 한 번 보낸다(같은 문서 안 주소 변경에는 비우지 않는다). 여러 줄은 `\n` 으로 온다(대화상자 글 규칙).
    tooltip_changed = 49,
    /// 페이지에서 우클릭했다(W6c — D5). 메뉴는 maru 가 macOS 메뉴로 띄운다 — CEF 의 기본 메뉴는 창 없는 모드에서 뜨지 않고 항목도
    /// 적다(착수 전 실측). maru 는 고른 것을 `context_menu_command` 로 답한다. 페이지가 `contextmenu` 를 막으면 오지 않는다.
    context_menu = 50,
    /// 그 메뉴가 끝났다 — 고른 명령을 마쳤거나, 페이지가 이동·닫혀 CEF 가 메뉴를 거뒀다(`on_context_menu_dismissed`). maru 는 떠
    /// 있는 메뉴를 닫는다. 메뉴마다 한 번.
    context_menu_closed = 51,
    /// 페이지가 받아들이는 끌기 동작이 바뀌었다(W6d① — CEF `update_drag_cursor`). 0 이면 놓아도 받지 않는다. maru 는 탭마다
    /// 마지막 값을 끌기 커서(`draggingUpdated`)로 돌려준다.
    drag_operation = 52,
    /// 페이지가 시작한 끌기의 한 조각(W6d② — 글·HTML·주소·주소 제목·끌기 그림 PNG). `drag_out` 앞에 보낸다 — 글·HTML·그림은
    /// 나눠 여러 번 오면 이어 붙인다.
    drag_out_data = 53,
    /// 페이지가 끌기를 시작했다(W6d② — CEF `start_dragging`). maru 는 아직 누르고 있으면 macOS 끌기 세션을 시작하고, 끝나면
    /// `drag_source_end` 로 답한다(떼기를 이미 했으면 곧바로 취소로). 끌기는 sidecar 에 하나 — 새 끌기가 오면 앞 끌기는 sidecar 가
    /// 취소로 끝냈다.
    drag_out = 54,
    /// 청한 파일 내용의 끝(W6d③) — 보낸 크기와 성공 여부. 그 번호의 내용이 없으면(다음 끌기가 시작됐다·브라우저가 닫혔다) 실패.
    drag_file_ready = 55,
    /// 페이지가 새 탭을 열려 한다(W6e — `target=_blank`·`window.open`·⌘/가운데 클릭·메뉴 「새 탭에서 링크 열기」). sidecar 는 CEF 의
    /// 팝업을 취소하고(창을 만들지 않는다) 주소만 보낸다 — maru 는 그 탭 오른쪽에 새 탭을 만든다. 원래 페이지와는 이어지지 않는다
    /// (`window.opener` 없음 — 이어 받기는 다음 단계). sidecar 는 사용자 입력 하나에 하나만 보낸다.
    open_tab = 56,
    /// 페이지가 연 팝업을 맡긴 번호(`browser`)로 만들었다(W6f). 그 브라우저는 이미 돌고 있다(`browser_created` 는 오지 않는다) —
    /// maru 는 연 탭(`opener`) 오른쪽에 그 번호의 탭을 붙이거나, 붙일 수 없으면 `destroy_browser` 로 닫는다(페이지에는 팝업이 닫힌
    /// 것으로 보인다). 주소는 처음 이동할 곳(빈 팝업은 `about:blank`).
    popup_created = 57,
    /// 제안 목록(datalist)이 붙은 칸의 목록을 보이라(W6m① — CEF Alloy 에는 Chromium 의 datalist 팝업이 없다, §7 실측). 대리
    /// 스크립트가 칸을 누르거나·↓·글자를 칠 때 거른 항목(값·레이블)을 보낸다 — 같은 칸이 다시 거르면 새 `list` 번호로 다시 온다.
    /// 사각형은 그 탭 view DIP(칸 자리 — sidecar 가 view 안으로 자른다), 항목은 `datalist_items` 덩어리.
    datalist_show = 58,
    /// 그 목록을 닫으라(칸이 초점을 잃음·일치 없음·빈 칸·페이지 이동·고름). `list` 가 0 이면 그 브라우저의 어느 목록이든.
    datalist_hide = 59,
    /// 페이지가 파일을 내려받으려 한다(W10a — `on_before_download`). sidecar 는 maru 의 `download_decide` 까지 그 다운로드를 붙든다.
    /// 주소는 보이기만 하고(판단에 쓰지 않는다 — sidecar 가 글자 경계에서 자른다), 이름은 서버·페이지가 정한 것을 sidecar 가 다듬은
    /// 파일 이름 하나다(maru 가 다시 다듬고 경로는 maru 만 정한다).
    download_begin = 60,
    /// 다운로드의 진행·끝(W10a — `on_download_updated`). 진행은 다운로드마다 초당 4 번까지, 상태가 바뀌면 늘. `interrupted` 는
    /// 끝이 아니다(Chromium 이 스스로 다시 받기도 한다 — 실측 이유 38). `browser_closed` 는 탭이 닫혀 멈춘 것(CEF 는 알리지 않는다
    /// — 실측, sidecar 가 알린다).
    download_update = 61,
    /// 주 프레임에 새 문서가 커밋됐다(W10a — CEF `on_load_start`). 주소 길이와 상관없이 오고, 같은 문서 안의 이동(pushState·해시)과
    /// 다운로드가 된 이동에는 오지 않는다 — maru 는 이것으로 「이 탭에서 누른 것이 지금 문서의 사용자 동작인가」를 가른다(누른 링크가
    /// 연 페이지가 곧바로 실행 파일을 받게 하는 것을 막는다, 적대 리뷰 1·2 회차).
    page_started = 62,
    /// 페이지가 스스로(`window.close`) 또는 연 페이지가(`w.close()`) 브라우저를 닫으려 했는데 받는 중인 다운로드가 있어 sidecar 가 닫지
    /// 않았다(W10d — 닫으면 Chromium 이 서버 연결을 끊고 받던 파일을 지운다, 판정 `dl-closed`·`dl-selfclose`). maru 는 그 탭을 닫고
    /// 브라우저는 주차해 끝까지 받는다(W10c). maru 가 닫는 것(`destroy_browser`·shutdown)은 그대로 닫힌다.
    page_close_kept = 63,

    /// 사용자가 제안 목록의 한 항목을 골랐다(W6m①). `list` 는 마지막으로 받은 `datalist_show` 의 번호다 — sidecar 는 그 번호가
    /// 지금 목록이 아니면 버리고, 맞으면 그 문서의 대리 스크립트가 칸에 값을 넣고 `input`·`change` 를 보낸다. 둘째 구간의 첫 번호.
    datalist_pick = 128,
    /// maru 가 다운로드를 받을 경로를 정했다(W10a). 빈 경로는 받지 않는다(취소). 경로는 maru 가 미리 만든 임시 파일이다.
    download_decide = 129,
    /// 사용자가 다운로드를 취소하거나 다시 받으라 했다(W10a).
    download_control = 130,
    /// 그 브라우저의 프로세스 안 DevTools 에 메서드 하나를 부른다(W9-0b — CDP, 원격 디버깅 포트는 열지 않는다). 인자(JSON 객체)는
    /// `params_size` 만큼 `devtools_call_data` 조각으로 뒤따른다(0 이면 인자 없이 곧바로 부른다). 답은 `devtools_result` 하나 —
    /// 호출 번호는 maru 가 매긴다(0 이 아니다).
    devtools_call = 131,
    /// `devtools_call` 인자의 한 조각(W9-0b) — 다 모이면 sidecar 가 부른다.
    devtools_call_data = 132,
    /// 그 브라우저에 새 탭 장 하나(W9b③) — 에이전트가 **자기가 연 탭에** DevTools 로 진짜 누름·키 누름을 보내기 직전에 maru 가 보낸다(같은
    /// 관이라 그 입력보다 먼저 닿는다). sidecar 는 DevTools 입력에서 장을 짐작하지 않는다 — 짐작하면 사용자 탭에서도 팝업 브라우저를
    /// 만들어 그 페이지가 돌았다(maru 가 장이 없다며 닫기 전에 — 적대 리뷰 1 회차).
    new_tab_credit = 133,
    /// 그 탭의 네트워크를 지켜보기 시작하거나 그만둔다(W9d① — maru 가 `browser_network` grant 를 넣거나 에이전트 탭이 태어날 때 켜고, 마지막
    /// grant 가 사라지거나 탭이 닫히면 끈다). `full` 은 설정 `browser.agent-network-full` — 거짓이면 sidecar 가 보내기 전에 헤더 값·주소의
    /// 사용자 정보를 덜어 낸다(`net_policy`). `any_host` 는 어느 호스트든 grant(에이전트 탭 — 요청의 첫 사이트로 덮는다), `hosts` 는 사이트에
    /// 묶인 grant 호스트(넷까지 — 둘은 합친다). 둘 다 없으면 아무것도 덮지 않는다.
    net_watch = 134,
    /// 그 탭의 응답 본문 기록을 켜거나 끈다(W9d② — maru 가 `browser.networkRecord` 를 받아 `browser_network_body` grant 가 있을 때).
    /// 켜면 sidecar 는 그 탭에만 CDP `Network.enable`(버퍼 2 MiB·8 MiB, postData 1 바이트)을 걸고, CEF 요청과 CDP 요청을 맞춰(`net_body_table`)
    /// 글 응답의 본문을 `getResponseBody` 로 받아 `net_body_data`·`net_body_end` 로 보낸다. 끄면 `Network.disable` 이고 기다리던 본문은
    /// `recording_stopped` 로 끝난다. `session` 은 maru 가 켤 때마다 매기는 0 아닌 번호(끄면 0) — 돌아오는 본문 frame 이 그것을 싣는다(늦게 온
    /// 옛 기록의 본문을 새 기록에 붙이지 않게).
    net_record = 135,
    /// 그 탭의 요청 막기 규칙과 엄격 모드(W9d③ — maru 가 `browser.networkBlock` 으로 바꿀 때마다·브라우저가 새로 만들어질 때 **통째로**
    /// 보낸다 — 다시 보내도 같다). 규칙은 정규형 패턴(`net_block`)·종류 마스크·추가한 때의 페이지 사이트(그 사이트에서만 일한다 — 계획 §5).
    /// `strict_site` 가 비지 않으면 엄격 모드(그 사이트에 묶인 서비스 워커 우회 — sidecar 의 `net_domain` 이 그 탭에 CDP
    /// `Network.setBypassServiceWorker` 를 건다). 답은 `net_block_state`. sidecar 는 지켜보기(`net_watch`)가 꺼지면 그 탭의 규칙을 버린다.
    net_block = 136,
    /// 그 탭의 가짜 응답 규칙 하나(W9d④ — maru 가 `browser.networkMock` 으로 바꿀 때마다·브라우저가 새로 만들어질 때 세대의 규칙을 **하나씩**
    /// 보내고 `net_mock_commit` 으로 맺는다 — 규칙 하나가 머리 8 KiB 까지라 한 frame 에 모두 싣지 못한다). 규칙은 정규형 패턴·종류·메서드·추가한
    /// 때의 사이트·실행 출처(문서 가짜의 사이트 묶기 — 계획 §5)와 응답(상태·content_type·Location·허용 목록 머리·본문 번호와 길이). 본문은
    /// `net_mock_body` 로 따로 온다(규칙 frame 이 먼저 — 재생 이동 앞에 선다).
    net_mock_rule = 137,
    /// 가짜 응답 본문의 한 조각(W9d④ — 16 KiB). maru 는 앱 전체에서 확인받지 않은 본문을 256 KiB 안으로 둔다(실측 M28 — 1 MiB 명령 상자가
    /// 넘치면 관이 닫힌다). sidecar 는 64 KiB 마다·본문을 다 받으면 `net_mock_ack` 으로 확인한다.
    net_mock_body = 138,
    /// 그 세대의 규칙을 맺는다(W9d④) — `count` 개가 모두 왔으면 sidecar 가 규칙 묶음을 바꾸고(아니면 `net_mock_state.ok` 거짓) 가짜 엄격
    /// 모드(`strict_site`)를 맞춘다. 답은 `net_mock_state`.
    net_mock_commit = 139,
    /// 그 탭의 기기 흉내(W9e① — maru 가 `browser.emulate` 로 바꿀 때마다·브라우저가 새로 만들어질 때 **전체 상태**를 한 frame 으로 — 덧쓰기는
    /// maru 가 합쳤다). sidecar 의 `emulation.zig` 가 한 주인으로 CDP 를 스스로 낸다(렌더러가 없는 동안은 쌓는다 — 실측 E11). `site` 가 비지
    /// 않으면 그 호스트(와 하위 도메인)를 맨 위 페이지가 보일 때만 건다(사용자 탭 — 사용자 결정 Q1). `geo_restore` 는 옛 sidecar 가 대신 허용한
    /// 위치 출처(재생 때만 — 새 sidecar 가 저장된 허용을 기본으로 되돌린다, 사용자 결정 Q2). 답은 `emulation_state`.
    emulation = 140,
    /// 그 탭의 성능 trace 를 시작·멈춤·버림(W9e② — maru 가 `browser.trace` 로). sidecar 의 `tracing.zig` 가 한 주인으로 CDP `Tracing.*`·`IO.*`
    /// 를 스스로 낸다(브라우저 전체에 trace 하나 — 실측 t2). 숨은 탭이면 측정하는 동안만 focus 흉내를 켠다(사용자 결정 5). 답은 `trace_state`,
    /// 바이트는 `trace_data`, 그 탭 가족의 프레임 id 는 `trace_frames`.
    trace = 141,
    /// 그 탭의 페이지 찾기(P0-2 — 사용자의 ⌘F 글·Enter·⌘G). sidecar 는 CEF `find`(대소문자 무시, `findNext=1`)를 부른다 — 글이 바뀌었거나
    /// 멈춘 뒤면 CEF 가 새로 찾아 첫 일치를, 같은 글이 이어지면 다음·이전 일치를 고른다(실측 — `findNext=0` 은 일치를 칠하기만 하고 지금
    /// 일치를 고르지 않는다: 차례 0). `request` 는 maru 가 매긴 0 아닌 번호로, 답(`find_result`)이 그것을 싣는다.
    find = 142,
    /// 그 탭의 찾기를 멈추고 하이라이트를 지운다(P0-2 — CEF `stop_finding`). 오버레이를 닫거나 열 때·검색어를 비울 때·다른 탭으로 옮겨 다시
    /// 낼 때는 지금 일치의 선택까지 지우고(`keep_selection` 거짓), 닫힌 오버레이에서 ⌘G 가 찾은 뒤에는 칠한 것만 지우고 그 일치를 선택으로
    /// 남긴다(참 — WebKit 탭의 ⌘G 처럼 어디인지는 남고 노란 칠은 남지 않는다). 그 뒤의 늦은 답은 sidecar 가 버린다.
    find_stop = 143,
    /// 사이트 권한 목록을 묻는다(2026-11-18 — 사람의 「Site Permissions…」 창). `reset_kind` 가 있으면 먼저 그 출처의 그 종류를 기본(묻기)으로 되돌린다
    /// (CEF `set_content_setting(…, DEFAULT)`). 답은 `site_permissions_list` 하나.
    site_permissions = 144,
    /// 그 탭을 인쇄한다(⌘P·메뉴) — 주 프레임을 PDF 로 만들어 `print_ready` 로 답한다(늘 하나). 페이지의 `window.print()` 는 이것 없이 `print_ready` 만 온다.
    print = 145,
    /// 그 탭(`target`)에 Chromium DevTools 를 붙인다(사용자 결정 2026-12-23) — sidecar 가 DevTools 화면을 `browser` 번호의 창 없는 브라우저로 만들고 대상
    /// 탭의 CDP 세션에 잇는다. 그 뒤 `browser` 는 보통 브라우저처럼 크기·입력·`destroy_browser` 를 받는다(이동은 받지 않는다).
    devtools_open = 146,
    /// DevTools 가 붙은 탭(`browser`)의 그 자리 요소를 Elements 에서 고른다(우클릭 「검사」). 붙는 중이면 붙은 뒤에 고른다.
    devtools_inspect = 147,

    /// 주 프레임의 이동이 시작된다(W9a 적대 리뷰 5 회차 — CEF `on_before_browse`, 리다이렉트마다도). 확정(`page_started`)·끝(`load_finished`)·
    /// 불러오기 끝까지 그 탭은 「확정되지 않은 이동 중」 이다 — 그동안 보낸 DevTools 의 페이지 호출은 Chromium 이 붙잡았다가 새 문서에서 돌렸다.
    /// 탭 전체의 「불러오는 중」(`nav_state`)은 iframe 도 세고, 이미 불러오는 중에 시작된 이동은 가르지 못했다.
    main_frame_navigating = 66,
    /// 페이지의 콘솔 줄 하나(W9c① — CEF `on_console_message`, iframe·worker 의 것도 온다 — CEF 는 프레임을 주지 않는다). sidecar 가 탭마다
    /// 양동이로 조절해 버린 수를 함께 싣는다 — 버린 수만 실은 frame(`has_entry` 거짓)도 있다. 글은 `max_console_text_bytes`.
    console_message = 67,
    /// 주 프레임의 이동이 실패해 오류 페이지가 옛 문서를 바꿨다(W9c① — CEF `on_load_error`, ERR_ABORTED 는 빼고). 그 이동에는 `page_started` 가
    /// 없다(실측) — maru 는 콘솔의 문서 경계로만 쓴다(다운로드의 몸짓 판정·에이전트 이동은 건드리지 않는다). W9d③: 오류 번호와, 막기 규칙이
    /// 그 이동을 막았으면 그 규칙 번호(`ErrorPage`) — maru 의 navigate 결과 `blocked`·사용자 알림.
    error_page = 68,
    /// 지켜보는 탭(W9d① — `net_watch`)의 요청 하나가 시작된다(CEF `on_before_resource_load` — 리다이렉트를 넘어 같은 요청 번호). 주소·메서드·
    /// 종류·요청 헤더(앞부분 — `max_net_*`)와 누가 일으켰나(initiator 출처)·첫 사이트 호스트. 서비스 워커가 대신 보낸 요청(CEF 의 브라우저가
    /// 없다)은 그 출처를 연 지켜보는 탭마다 하나씩 온다.
    net_begin = 69,
    /// 그 요청이 다른 주소로 옮겨 간다(W9d① — `on_resource_redirect`, 홉마다 하나). HSTS 가 바꾼 내부 이동은 `hsts`.
    net_redirect = 70,
    /// 그 요청의 응답 머리(W9d① — `on_resource_response`). 401 뒤 다시 보낸 인증 요청은 같은 번호로 다시 온다(뒤의 것이 이긴다).
    net_response = 71,
    /// 그 요청의 끝(W9d① — `on_resource_load_complete`): 결과·오류 번호·받은 바이트(압축된 그대로).
    net_end = 72,
    /// sidecar 가 그 탭의 요청을 적지 않고 넘긴 수(W9d① — 양동이·동시 요청·넘김 상자 상한).
    net_dropped = 73,
    /// 기록하는 탭(W9d② — `net_record`)의 응답 본문 한 조각 — `net_body_end` 앞에 차례로 온다(오프셋이 이어진다). 글이면 UTF-8, 바이너리면
    /// 받은 그대로(`net_body_end.flags.binary`).
    net_body_data = 74,
    /// 그 요청의 본문 끝(W9d②) — `body_expected` 로 시작한 요청마다 **꼭 하나**(잡았든 못 잡았든 — `NetBodyState`).
    net_body_end = 75,
    /// 그 탭의 기록 상태(W9d② — 켜짐·꺼짐·쏟아짐으로 멈춤·켜지 못함).
    net_record_state = 76,
    /// `net_block` 을 받았다(W9d③) — 그 세대를 적용했는가와 엄격 모드의 지금 상태(꺼짐·켜짐·켜지 못함). 엄격 상태가 바뀌면(CDP 답) 같은 세대로
    /// 다시 온다.
    net_block_state = 77,
    /// 막기의 수(W9d③ — 보내는 task 가 모아 **차이만**): 규칙마다 탭 길 막음·서비스 워커 길 막음·서비스 워커 길 적용 안 됨, 문을 지나지 못해
    /// 기록 없이 막은 수, 페이지를 몰라 막지 않은 수, 이 문서에서 서비스 워커를 규칙 없는 탭과 나눴는가. maru 가 누적한다(sidecar 가 다시 뜨면
    /// 0 부터 — 차이라 맞다).
    net_block_hits = 78,
    /// `net_mock_commit` 을 받았다(W9d④) — 그 세대를 적용했는가와 엄격 모드의 지금 상태(막기와 나누는 Network 도메인 — 가짜 엄격 사이트가
    /// 있을 때만 그 상태를 싣는다). 엄격 상태가 바뀌면 같은 세대로 다시 온다.
    net_mock_state = 79,
    /// 가짜 응답 본문을 받은 만큼(W9d④ — 그 본문 번호의 누적 바이트). maru 는 그만큼 보내기 창을 연다.
    net_mock_ack = 80,
    /// 가짜의 수(W9d④ — 보내는 task 가 모아 **차이만**): 규칙마다 맞음·서비스 워커 길에서 맞았지만 가짜로 바꾸지 않은 수, 문을 지나지 못해 기록
    /// 없이 가짜를 준 수, 가짜를 줄 수 없어(풀이 참·본문 시한) `-12` 로 끝낸 수, 페이지를 몰라 맞추지 않은 수, 서비스 워커가 다스리는 페이지였는가.
    net_mock_hits = 81,
    /// 흉내의 지금 상태(W9e①) — 그 세대를 걸었는가(무리마다 걸림·실패와 까닭), 사이트 안인가, 렌더러가 살아 있는가(죽은 동안은 쌓았다),
    /// 사용자가 보는 줄임(`fit_scale` — W9b 입력 좌표에도), 위치를 대신 허용한 출처(maru 가 기억해 재시작 때 되돌린다).
    emulation_state = 82,
    /// trace 의 지금 상태(W9e②) — 시작 중·기록 중·받는 중·끝·버림·실패와 까닭, focus 흉내를 켰는가, 덮은 시간, 잃은 자료가 있는가, 보낸 gzip
    /// 바이트 수.
    trace_state = 83,
    /// trace 의 gzip 바이트 한 조각(W9e② — `Tracing.tracingComplete` 의 압축 없는 스트림을 `IO.read` 로 읽어 sidecar 가 gzip 으로 묶은 바이트, 16 KiB). 오프셋이 이어진다.
    trace_data = 84,
    /// 그 탭 가족(그 탭·그 탭이 연 팝업)의 프레임 id(W9e② — 시작 전 `Page.getFrameTree` 와 trace 동안의 `Page.frameAttached`·`frameNavigated`).
    /// maru 의 거르기(F3)가 이 집합 밖의 프레임을 보면 trace 를 통째로 버린다. 64 개씩 나눠 `trace_state` 의 `done` 앞에 온다.
    trace_frames = 85,
    /// 찾기의 답(P0-2 — CEF `on_find_result`). 일치 수와 지금 일치의 차례(1 부터, 일치가 없으면 0)·마지막 답인가. Chromium 은 수를 세는
    /// 동안 여러 번 답한다. sidecar 는 **그 탭의 지금 찾기**의 답만 보낸다(앞 질의의 늦은 답·멈춘 뒤의 답은 버린다 — `find.zig`).
    find_result = 86,
    /// 사이트 권한 목록(2026-11-18) — Chromium 이 출처마다 기억한 허용·차단(`profile.content_settings.exceptions` — 사람의 답과 에이전트의 답이
    /// 같은 자리에 같은 모양으로 있다). `site_permissions` 의 답.
    site_permissions_list = 87,
    /// 사람이 누른 ⌘←(거짓)·⌘→(참)를 페이지도 글을 쓰는 칸도 쓰지 않았다(CEF `on_key_event`) — maru 가 그 탭을 뒤로·앞으로 보낸다. 칸 안이면
    /// 줄 처음·끝으로 가고 이 알림은 오지 않는다(`edit_keys.zig`).
    history_key = 88,
    /// 인쇄할 PDF 가 됐거나(`<프로필>/print/<job>.pdf` — maru 가 읽고 지운다) 만들지 못했다.
    print_ready = 89,
    /// DevTools 화면이 페이지를 그릴 자리를 정했다(위치 단추·경계 끌기·휴대폰 화면 — `setInspectedPageBounds`·`setIsDocked`). maru 는 그 탭의 페이지를
    /// 그 사각형에, 나머지를 DevTools 로 그린다.
    devtools_dock = 90,
    /// 분리한 DevTools 가 페이지 탭 밑에 깔 틀(휴대폰 화면의 크기 도구 — Chromium 의 `device_mode_emulation_frame.html`)을 열었다. maru 가 맡긴 번호
    /// (`popup_reserve`)로 만들었다. 닫는 것은 sidecar 가 한다(화면이 닫히거나 다시 불리면).
    devtools_frame = 91,
    /// DevTools 화면이 앞으로 나오려 한다(요소를 골랐다·`debugger` 에서 멈췄다) — 분리한 창이면 그 창을 앞으로 가져온다.
    devtools_raise = 92,

    /// `devtools_call` 결과의 한 조각(W9-0b) — `devtools_result` 앞에 온다. 결과는 CDP 가 준 JSON(`result` 또는 `error` 객체)이다.
    devtools_result_data = 64,
    /// `devtools_call` 의 끝(W9-0b) — 상태와 보낸 결과 크기. 결과가 있는 상태(`ok`·`cdp_error`)만 크기가 0 이 아닐 수 있다.
    devtools_result = 65,

    pub fn direction(self: Tag) Direction {
        const v = @backingInt(self);
        return if (v < 32 or (v >= 128 and v < 192)) .to_sidecar else .to_maru;
    }
};

pub const Direction = enum { to_sidecar, to_maru };

pub const RendererGoneReason = enum(u8) {
    abnormal = 0,
    killed = 1,
    crashed = 2,
    out_of_memory = 3,
    launch_failed = 4,
    /// 코드 무결성 검사 실패(CEF TS_INTEGRITY_FAILURE).
    integrity_failure = 5,
};

pub const FailureCode = enum(u8) {
    /// 같은 프로필을 다른 프로세스가 쥐고 있다(CEF process singleton — §13.1 exit 24).
    profile_in_use = 0,
    cef_initialize_failed = 1,
    browser_create_failed = 2,
    unknown_browser = 3,
    duplicate_browser = 4,
    /// sidecar 가 maru 의 frame 을 풀지 못했다. 이 뒤 sidecar 는 채널을 닫는다.
    protocol_violation = 5,
    /// `frame_channel` 의 이름으로 port 를 못 찾았다(W2).
    frame_channel_failed = 6,
    /// GPU 경로(`on_accelerated_paint`)가 아니라 CPU 버퍼(`on_paint`)로 그렸다 — 이 브라우저는 그리지 않는다(D9 — 거부하고
    /// 안내). 실측으로는 `--disable-gpu` 에서도 GPU 경로였다(W3b 착수 전) — 드문 경우다.
    gpu_unavailable = 7,
};

pub const NavActionKind = enum(u8) {
    back = 0,
    forward = 1,
    reload = 2,
    stop = 3,
};

pub const BrowserId = u64;

/// 대화상자·파일 선택 요청 번호(W5a). sidecar 가 0 이 아닌 값으로 매긴다 — 답은 이 번호로 짝을 찾는다.
pub const RequestId = u32;

pub const JsDialogKind = enum(u8) {
    alert = 0,
    confirm = 1,
    prompt = 2,
    /// 떠나기 확인(`beforeunload`) — 답이 참이면 떠난다.
    before_unload = 3,
};

/// CEF `cef_file_dialog_mode_t` 와 같은 값.
pub const FileDialogMode = enum(u8) {
    open = 0,
    open_multiple = 1,
    open_folder = 2,
    save = 3,
};

/// 대화상자 글: 줄바꿈·탭은 받는다(`alert("a\nb")` 가 흔하다). 나머지 제어 문자는 sidecar 가 바꿔 보내고 받는 쪽은 거절한다.
pub const JsDialog = struct {
    browser: BrowserId,
    request: RequestId,
    kind: JsDialogKind,
    /// 요청한 쪽의 출처(`https://example.com:8080`) — 사용자가 누가 띄웠는지 알게(위장 방지). `scheme://host[:port]` 만 받는다
    /// (`fields.checkOrigin`) — 경로·사용자 정보(`https://apple.com@evil.test`)·불투명 출처(`data:`)는 빈 글로 온다.
    origin: []const u8,
    message: []const u8,
    /// `prompt` 의 기본 글. 다른 종류는 빈 글.
    default_text: []const u8 = "",
    /// 이 페이지가 이동 없이 두 번째 이상 띄우는 대화상자다 — maru 는 「이 페이지가 대화상자를 더 띄우지 못하게」를 보인다(Chrome
    /// 과 같다 — `while(1) alert()` 에서 빠져나갈 길).
    offer_suppress: bool = false,
};

pub const FileDialog = struct {
    browser: BrowserId,
    request: RequestId,
    mode: FileDialogMode,
    /// 페이지가 준 제목(대개 빈 글 — 기본 제목을 쓴다).
    title: []const u8 = "",
    /// 처음 고를 경로·이름(저장이면 파일 이름). 빈 글이면 없다.
    default_path: []const u8 = "",
    /// 받을 형식을 쉼표로 이은 것(`image/*,.png`). 빈 글이면 제한 없음.
    accept: []const u8 = "",
};

pub const Request = struct {
    browser: BrowserId,
    request: RequestId,
};

/// 권한 종류(W5b) — CEF `cef_permission_request_types_t` 와 **같은 비트**(0~28 — sidecar 의 comptime 이 CEF 를 올려 값이
/// 바뀌면 빌드를 멈춘다). 이 밖의 비트는 거절한다(닫힌 필드).
pub const permission_kind_mask: u32 = (1 << 29) - 1;
/// 미디어 권한(W5b) — CEF `cef_media_access_permission_types_t` 와 같은 비트: 소리 입력(마이크)·영상 입력(카메라)·화면 소리·
/// 화면.
pub const permission_media_mask: u8 = 0b1111;

pub const PermissionKind = enum(u5) {
    ar_session = 0,
    camera_pan_tilt_zoom = 1,
    camera = 2,
    captured_surface_control = 3,
    clipboard = 4,
    top_level_storage_access = 5,
    disk_quota = 6,
    local_fonts = 7,
    geolocation = 8,
    hand_tracking = 9,
    identity_provider = 10,
    idle_detection = 11,
    microphone = 12,
    midi_sysex = 13,
    multiple_downloads = 14,
    notifications = 15,
    keyboard_lock = 16,
    pointer_lock = 17,
    protected_media_identifier = 18,
    register_protocol_handler = 19,
    storage_access = 20,
    vr_session = 21,
    web_app_installation = 22,
    window_management = 23,
    file_system_access = 24,
    local_network_access = 25,
    local_network = 26,
    loopback_network = 27,
    sensors = 28,

    pub fn bit(self: PermissionKind) u32 {
        return @as(u32, 1) << @backingInt(self);
    }
};

pub const MediaPermission = enum(u2) {
    microphone = 0,
    camera = 1,
    screen_audio = 2,
    screen = 3,

    pub fn bit(self: MediaPermission) u8 {
        return @as(u8, 1) << @backingInt(self);
    }
};

/// CEF `cef_permission_request_result_t` 와 같은 값. 허용·차단은 Chromium 이 출처별로 기억한다(사용자 결정 2026-09-25).
/// 닫기(사용자가 고른 것)는 허용·차단으로 기억하지 않지만 셋이 쌓이면 Chromium 이 한동안 묻지 않고 막는다(embargo — W5b 실측).
/// `ignore` 는 maru 가 **묻지 못했다**(대기열이 참·탭이 사라짐·창이 닫힘·macOS 가 장치를 막음) — 사용자의 닫기 수에 섞이지 않게
/// 따로 둔다. Chromium 은 이것도 따로 센다 — 넷이면 그 종류를 한동안 묻지 않는다(판정자 `perm-ignore` 실측, Chrome 에서 묻는 중
/// 탭을 닫은 것과 같다). 미디어 요청은 어느 쪽도 세지 않는다.
pub const PermissionResult = enum(u8) {
    accept = 0,
    deny = 1,
    dismiss = 2,
    ignore = 3,
};

/// 한 요청은 `kinds`(프롬프트 — `on_show_permission_prompt`)와 `media`(카메라·마이크·화면 — `on_request_media_access_permission`)
/// 중 **하나만** 싣는다(둘 다 0 이거나 둘 다 있으면 거절). 한 요청에 종류가 여럿일 수 있다(카메라+마이크).
pub const PermissionRequest = struct {
    browser: BrowserId,
    request: RequestId,
    /// `js_dialog` 와 같은 규칙의 출처(빈 글이면 maru 는 「이 페이지」).
    origin: []const u8,
    kinds: u32 = 0,
    media: u8 = 0,
    /// W5b2: Chromium 이 이 출처의 위치를 허용으로 기억한다 — Chromium 은 위치를 부를 때마다 다시 묻는다. maru 는 이 표시를 믿지
    /// 않고, 자기 sheet 에서 그 탭이 허용받은 출처일 때만 sheet 없이 좌표를 구한다. 위치만 청한 요청에만 선다(그 밖이면 거절).
    remembered: bool = false,
};

/// 위치 요청의 좌표(W5b2). `available` 이 거짓이면 좌표는 모두 0 이고 페이지는 「위치를 알 수 없음」을 받는다.
/// 위도 -90~90, 경도 -180~180, 정확도(m)는 0 보다 크고 `max_geolocation_accuracy` 이하 — 그 밖(NaN·무한대 포함)은 거절한다.
pub const Geolocation = struct {
    browser: BrowserId,
    request: RequestId,
    available: bool,
    latitude: f64 = 0,
    longitude: f64 = 0,
    accuracy: f64 = 0,
};

pub const max_geolocation_accuracy: f64 = 10_000_000;

/// 웹 알림(W5c). `notification` 은 sidecar 가 매긴 번호(0 은 누를 수 없는 알림 — 서비스 워커 등록의 알림), 글은 대화상자 글
/// 규칙(줄바꿈·탭은 받고 4 KiB), 출처는 `scheme://host[:port]`(빈 글 금지 — 출처를 모르는 알림은 넘기지 않는다).
pub const WebNotification = struct {
    browser: BrowserId,
    notification: u32,
    origin: []const u8,
    title: []const u8,
    body: []const u8 = "",
};

pub const WebNotificationClick = struct {
    browser: BrowserId,
    notification: u32,
};

pub const PermissionReply = struct {
    browser: BrowserId,
    request: RequestId,
    result: PermissionResult,
    /// 사람이 maru 의 sheet 로 답했다(W9e② v20c N3 — `human_use.touchOf` 가 사람이 그 탭을 쓴 것으로 센다). 에이전트·maru 의 자동 답은 거짓.
    user: bool = false,
};

pub const DialogReply = struct {
    browser: BrowserId,
    request: RequestId,
    /// 확인·떠나기면 참, 취소·머무르기면 거짓.
    accept: bool,
    /// `prompt` 에 친 글. 다른 종류는 빈 글.
    text: []const u8 = "",
    /// 이 페이지가 이동할 때까지 대화상자를 더 띄우지 못하게 한다(sidecar 가 억제한다).
    suppress: bool = false,
    /// 사람이 maru 의 sheet 로 답했다(W9e② v20c N3 — 에이전트의 `browser.handleDialog`·자동 답은 거짓).
    user: bool = false,
};

pub const FileDialogPath = struct {
    browser: BrowserId,
    request: RequestId,
    path: []const u8,
};

pub const FileDialogReply = struct {
    browser: BrowserId,
    request: RequestId,
    /// 거짓이면 취소 — 앞서 보낸 경로는 버린다.
    accept: bool,
    /// 사람이 maru 의 파일 창으로 골랐다(W9e② v20c N3 — 에이전트·자동 취소는 거짓).
    user: bool = false,
};

/// 입력 좌표·스크롤 양의 상한(절댓값, DIP). 제스처 주인은 view 밖까지 끌 수 있어(C5 — rect 밖 클램프 없음) 음수와 view
/// 크기 너머를 받되, 이보다 크면 쓰레기로 보고 거절한다.
pub const max_pointer_extent: i32 = 64 * 1024;

pub const MouseKind = enum(u8) {
    move = 0,
    /// 포인터가 view 를 떠났다(hover 해제).
    leave = 1,
    down = 2,
    up = 3,
};

pub const MouseButton = enum(u8) {
    left = 0,
    middle = 1,
    right = 2,
};

/// 입력의 수식자·눌린 버튼. 정의되지 않은 비트는 거절한다(닫힌 필드). 끄는 동안의 move 는 눌린 버튼 비트를 실어야
/// 페이지가 드래그(선택)로 본다.
pub const Modifiers = packed struct(u16) {
    shift: bool = false,
    control: bool = false,
    alt: bool = false,
    command: bool = false,
    caps_lock: bool = false,
    left_button: bool = false,
    middle_button: bool = false,
    right_button: bool = false,
    is_repeat: bool = false,
    /// 트랙패드처럼 픽셀 단위로 정밀한 스크롤 양이다.
    precise_scroll: bool = false,
    /// 숫자패드 키(DOM `location` 3).
    key_pad: bool = false,
    /// 왼쪽·오른쪽 수식키(DOM `location` 1·2 — Shift·Control·Option·Command).
    is_left: bool = false,
    is_right: bool = false,
    _reserved: u3 = 0,
};

pub const Point = struct {
    x: i32,
    y: i32,
};

pub const Mouse = struct {
    browser: BrowserId,
    kind: MouseKind,
    /// down·up 만 쓴다(move·leave 는 `left`).
    button: MouseButton = .left,
    point: Point,
    modifiers: Modifiers = .{},
    /// down·up 은 1 이상(macOS `clickCount` 그대로 — 네 번 이상도 Blink 가 받는다), move·leave 는 0.
    click_count: u8 = 0,
};

pub const Wheel = struct {
    browser: BrowserId,
    point: Point,
    delta_x: i32,
    delta_y: i32,
    modifiers: Modifiers = .{},
};

pub const KeyKind = enum(u8) {
    /// 글자로 바뀌기 전의 누름 — 글자는 따로 `char` 로 보낸다.
    raw_down = 0,
    down = 1,
    up = 2,
    char = 3,
};

/// 키 하나. macOS 의 keyCode·글자를 그대로 싣는다 — CEF 는 이것으로 NSEvent 를 다시 지어 DOM `key`·`code` 를 정한다
/// (W4a 변이 실측): `code` 는 `native_key_code` 에서, `key` 는 `character`·`unmodified_character` 에서 온다. Ctrl chord 는
/// `character` 에 제어 문자, `unmodified_character` 에 원 글자를 함께 싣는다 — 둘 다 0 이면 `key` 를 못 정한다(§13.1 시험기의
/// `Unidentified`). `windows_key_code` 는 macOS 에서 CEF 가 NSEvent 로 다시 정해 쓰지 않는다(실측) — 다른 플랫폼 자리다.
pub const Key = struct {
    browser: BrowserId,
    kind: KeyKind,
    modifiers: Modifiers = .{},
    windows_key_code: u8 = 0,
    native_key_code: u8 = 0,
    character: u16 = 0,
    unmodified_character: u16 = 0,
};

/// UTF-16 단위 범위. `none` 은 「범위 없음」(CEF 의 무효 범위 — `CefRange::InvalidRange`).
pub const TextRange = struct {
    start: u32,
    end: u32,

    pub const none: TextRange = .{ .start = std.math.maxInt(u32), .end = std.math.maxInt(u32) };

    pub fn isNone(self: TextRange) bool {
        return self.start == none.start and self.end == none.end;
    }
};

pub const ImeComposition = struct {
    browser: BrowserId,
    /// 조합 중인 글(빈 글이면 조합을 비운다). 탭·줄바꿈은 받는다(받아쓰기).
    text: []const u8,
    /// 조합 글 안에서 선택할 범위. `none`(무효 범위)이면 CEF 가 조합 글 끝의 캐럿으로 둔다(W4a 실측 — 판정자 `input-ime-cancel`).
    selection: TextRange = .none,
    /// 바꿀 기존 글 범위 — 입력칸 **전체 글** 안의 위치라 글 상한과 무관하다(macOS 만 쓴다).
    replacement: TextRange = .none,
};

pub const ImeCommit = struct {
    browser: BrowserId,
    text: []const u8,
    replacement: TextRange = .none,
};

pub const EditCommandKind = enum(u8) {
    undo = 0,
    redo = 1,
    cut = 2,
    copy = 3,
    paste = 4,
    paste_and_match_style = 5,
    delete = 6,
    select_all = 7,
};

pub const EditCommand = struct {
    browser: BrowserId,
    command: EditCommandKind,
};

/// 페이지가 원하는 커서. CEF 의 50 여 종을 maru 가 보일 수 있는 것으로 줄였다 — 나머지는 `arrow`.
pub const WebCursor = enum(u8) {
    arrow = 0,
    hand = 1,
    ibeam = 2,
    vertical_ibeam = 3,
    crosshair = 4,
    resize_ew = 5,
    resize_ns = 6,
    grab = 7,
    grabbing = 8,
    not_allowed = 9,
    copy = 10,
    alias = 11,
    context_menu = 12,
    wait = 13,
    progress = 14,
    help = 15,
    /// CSS `cursor: none` — 숨긴다.
    none = 16,
};

pub const CursorChanged = struct {
    browser: BrowserId,
    cursor: WebCursor,
};

/// view 좌표(DIP) 사각형.
pub const Rect = struct {
    x: i32,
    y: i32,
    width: u32,
    height: u32,
};

pub const PopupChanged = struct {
    browser: BrowserId,
    visible: bool,
    /// view 좌상단 기준 DIP. 닫혔으면(`visible = false`) 모두 0 이다(닫힌 필드 — 다른 값은 거절).
    bounds: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    /// 이 팝업의 링 세대는 이 값 이상이다(열렸을 때 1 이상, 닫혔으면 0). maru 는 알림(파이프)과 링(mach)이 따로 와 순서가
    /// 섞일 수 있다 — 이보다 작은 세대의 팝업 링은 닫히기 직전 팝업의 것이니 그리지 않는다(W6a① 적대 검증 2 차).
    first_generation: u32 = 0,
};

/// 툴팁 글(W6b). 대화상자 글 규칙(`fields.checkDialogText` — 4 KiB, UTF-8, `\t`·`\n`·`\r` 말고 제어 문자 없음).
pub const TooltipChanged = struct {
    browser: BrowserId,
    text: []const u8,
};

/// 우클릭한 자리와 그 자리에서 할 수 있는 일(W6c). 닫힌 필드 — 쓰지 않는 비트는 0, `image_loaded` 는 `image` 와,
/// `selection_truncated` 는 `selection` 과 함께만, `selection` 은 선택한 글이 있을 때만, `image_openable` 은 `image` 와 함께만,
/// `media_*` 는 `media` 와 함께만이고 `media_video`·`media_audio` 는 둘 중 하나(그 밖의 `media_*` 는 둘 중 하나가 있을 때만).
pub const ContextMenuFlags = packed struct(u32) {
    link: bool = false,
    image: bool = false,
    /// 이미지 픽셀이 있다(「이미지 복사」 — 아직 안 받아진 이미지는 주소만 있다).
    image_loaded: bool = false,
    /// 이미지가 아닌 미디어(동영상·오디오·canvas·플러그인) — 그 자리의 Chrome 메뉴는 미디어 항목이라 페이지 항목(뒤로 등)을 내지 않는다.
    media: bool = false,
    selection: bool = false,
    /// 선택한 글이 글 상한(4 KiB)에서 잘렸다.
    selection_truncated: bool = false,
    editable: bool = false,
    can_undo: bool = false,
    can_redo: bool = false,
    can_cut: bool = false,
    can_copy: bool = false,
    can_paste: bool = false,
    can_select_all: bool = false,
    can_go_back: bool = false,
    can_go_forward: bool = false,
    /// 링크를 새 탭에서 열 수 있다(W6e — 걸러진 링크 주소가 http·https 이고 주소 상한 안이다). `link` 일 때만.
    link_openable: bool = false,
    /// 이미지를 새 탭에서 열 수 있다(W6h① — 이미지 주소가 http·https 이고 주소 상한 안이다). `image` 일 때만.
    image_openable: bool = false,
    /// W6h②: 동영상(`<video>`)이다 — 메뉴 문구가 「동영상」.
    media_video: bool = false,
    /// W6h②: 오디오(`<audio>`, 소리만 있는 `<video>` 도 — Chromium 이 그렇게 준다)다 — 메뉴 문구가 「오디오」.
    media_audio: bool = false,
    /// 연속 재생이 켜져 있다(체크 표시)·켜고 끌 수 있다(Chrome 「연속 재생」 — CEF `CM_MEDIAFLAG_LOOP`·`CAN_LOOP`).
    media_loop: bool = false,
    media_can_loop: bool = false,
    /// 제어 기능이 보인다(체크 표시)·켜고 끌 수 있다(Chrome 「모든 제어 기능 표시」 — `CONTROLS`·`CAN_TOGGLE_CONTROLS`, 오디오는 끌 수 없다).
    media_controls: bool = false,
    media_can_toggle_controls: bool = false,
    /// 미디어 주소를 새 탭에서 열 수 있다(http·https, 주소 상한 안).
    media_openable: bool = false,
    /// 미디어 주소를 복사할 수 있다(비지 않았고 `blob:` 이 아니다 — Chrome 154 실측: `blob:` 동영상은 꺼져 있었다).
    media_copyable: bool = false,
    /// 동영상의 지금 프레임을 복사할 수 있다(Chrome 「동영상 프레임 복사」) — 그림이 있는 동영상이고, 맨 위 문서나 그와 같은 출처의 iframe 안이다.
    media_frame: bool = false,
    _reserved: u6 = 0,
};

pub const ContextMenu = struct {
    browser: BrowserId,
    /// 브라우저마다 1 부터 오르는 번호(0 은 없다). 명령·닫힘을 이 번호로 짝짓는다 — 늦게 온 명령이 다음 메뉴에 붙지 않게.
    menu: u32,
    /// 우클릭한 자리 — view 좌상단 기준 DIP(iframe 안이어도 view 좌표, 실측).
    point: Point,
    flags: ContextMenuFlags,
    /// 선택한 글(대화상자 글 규칙 — 4 KiB, UTF-8, `\t`·`\n`·`\r` 말고 제어 문자 없음). 「'…' 찾기」·음성·서비스가 쓴다.
    selection: []const u8 = "",
};

pub const ContextMenuClosed = struct {
    browser: BrowserId,
    menu: u32,
};

/// 우클릭 메뉴에서 고른 것. CEF 명령(뒤로~모두 선택)은 sidecar 가 CEF 메뉴 콜백으로 실행한다 — 초점이 있는 frame 에 간다(우클릭은
/// 그 자리에 초점을 준다 — iframe 안 입력 칸도 그 iframe 에 갔다, 실측). 기본 메뉴 모델에 없는 번호도 실행된다(새로고침 — 변이 실측). 복사 셋은 sidecar 가 클립보드에 쓴다(주소·이미지는 maru 에 오지 않는다 — 이미지는 frame 상한보다 크다).
pub const ContextMenuCommandKind = enum(u8) {
    cancel = 0,
    back = 1,
    forward = 2,
    reload = 3,
    undo = 4,
    redo = 5,
    cut = 6,
    copy = 7,
    paste = 8,
    paste_and_match_style = 9,
    select_all = 10,
    copy_link_address = 11,
    copy_image_address = 12,
    copy_image = 13,
    /// 링크를 새 탭(뒤)에서 연다(W6e — Chrome 「새 탭에서 링크 열기」). `link_openable` 일 때만.
    open_link_new_tab = 14,
    /// 링크를 새 창에서 연다(W6h① — Chrome 「새 창에서 링크 열기」, maru 는 새 창의 웹 탭). `link_openable` 일 때만.
    open_link_new_window = 15,
    /// 이미지를 새 탭(뒤)에서 연다(W6h① — Chrome 「새 탭에서 이미지 열기」). `image_openable` 일 때만.
    open_image_new_tab = 16,
    /// W6h②: 우클릭한 미디어의 연속 재생을 켜고 끈다. `media_can_loop` 일 때만.
    media_loop = 17,
    /// W6h②: 우클릭한 미디어의 제어 기능 표시를 켜고 끈다. `media_can_toggle_controls` 일 때만.
    media_controls = 18,
    /// W6h②: 미디어 주소를 새 탭(뒤)에서 연다. `media_openable` 일 때만.
    open_media_new_tab = 19,
    /// W6h②: 미디어 주소를 복사한다(sidecar 가 클립보드에 쓴다). `media_copyable` 일 때만.
    copy_media_address = 20,
    /// 우클릭한 동영상의 지금 프레임을 그림으로 복사한다(sidecar 가 클립보드에 쓴다). `media_frame` 일 때만.
    copy_media_frame = 21,
};

/// 새 탭을 앞에 둘지(그 탭으로 옮긴다) 뒤에 둘지(W6e — Chrome 과 같다: ⌘·가운데 클릭과 메뉴는 뒤, 그 밖은 앞), 새 창에 둘지
/// (W6h① — 우클릭 메뉴 「새 창에서 링크 열기」에서만. 페이지가 연 창은 탭이다 — `new_tab.placement`). 팝업 이어 받기는 새 창이 아니다.
pub const NewTabPlacement = enum(u8) {
    foreground = 0,
    background = 1,
    new_window = 2,
};

pub const PopupReserve = struct {
    browser: BrowserId,
};

/// sidecar 가 쥐는 맡긴 번호 상한(W6f) — 입력 하나에 팝업 하나라 둘이면 넉넉하다. 넘는 것은 버린다(번호는 다시 쓰이지 않는다).
pub const max_popup_reserve = 4;

pub const PopupCreated = struct {
    opener: BrowserId,
    browser: BrowserId,
    placement: NewTabPlacement,
    url: []const u8,
};

pub const OpenTab = struct {
    browser: BrowserId,
    placement: NewTabPlacement,
    /// http·https 주소(maru 가 다시 거른다).
    url: []const u8,
};

/// 끌어 온 것의 종류(W6d①). 경로는 파일·폴더 하나(절대 경로), 글·HTML 은 이어 붙이는 조각, 주소와 그 제목은 하나씩.
pub const DragDataKind = enum(u8) {
    path = 0,
    text = 1,
    html = 2,
    url = 3,
    url_title = 4,
};

pub const DragData = struct {
    browser: BrowserId,
    kind: DragDataKind,
    bytes: []const u8,
};

pub const DragTargetKind = enum(u8) {
    enter = 0,
    over = 1,
    leave = 2,
    drop = 3,
};

/// 끌기 동작 비트(macOS `NSDragOperation` 과 CEF `cef_drag_operations_mask_t` 가 같은 값 — sidecar 가 comptime 으로 맞춘다).
pub const drag_operation_mask: u32 = 1 | 2 | 4 | 8 | 16 | 32;

pub const DragTarget = struct {
    browser: BrowserId,
    kind: DragTargetKind,
    /// enter 에서만: 0 이 아니면 쌓인 조각 대신 그 번호의 페이지 끌기(`drag_out`) 데이터를 쓴다 — maru 안의 Chromium 탭으로 놓을
    /// 때 페이지가 정한 형식(사용자 정의 MIME 등)이 pasteboard 를 거치며 사라지지 않게(W6d②).
    source: u32 = 0,
    /// leave 는 쓰지 않는다(0).
    point: Point = .{ .x = 0, .y = 0 },
    modifiers: Modifiers = .{},
    /// 끌어 온 쪽이 허용한 동작(`drag_operation_mask` 안). leave·drop 은 0.
    allowed: u32 = 0,
};

/// 페이지가 시작한 끌기의 조각 종류(W6d②). 그림은 PNG 바이트(조각을 이어 붙인다). 이미지 끌기면 파일 이름(W6d③ — Chromium 이
/// 정한 것, `drag_out` 앞에), 파일 내용은 maru 가 청할 때만(`drag_file_request` — 바이트 그대로 이어 붙인다).
pub const DragOutDataKind = enum(u8) {
    text = 0,
    html = 1,
    url = 2,
    url_title = 3,
    image_png = 4,
    file_name = 5,
    file_contents = 6,
};

pub const DragOutData = struct {
    browser: BrowserId,
    drag: u32,
    kind: DragOutDataKind,
    bytes: []const u8,
};

pub const DragOut = struct {
    browser: BrowserId,
    /// 0 이 아니다 — sidecar 전체에서 오른다.
    drag: u32,
    /// 페이지가 허용한 동작(`drag_operation_mask` 안).
    allowed: u32,
    /// 끌기가 시작된 자리(view DIP).
    point: Point,
    /// 그림 안에서 포인터가 잡은 자리와 그림 크기(DIP — 그림이 없으면 0).
    hotspot: Point = .{ .x = 0, .y = 0 },
    image_width: u32 = 0,
    image_height: u32 = 0,
    /// 이미지 끌기면 sidecar 가 받아 둔 파일 내용의 크기(W6d③ — `max_drag_file_bytes` 안, 0 = 파일 없음).
    file_size: u32 = 0,
};

/// 끌어낸 이미지 파일 내용 상한(W6d③) — 넘으면 파일 없이(주소만) 간다.
pub const max_drag_file_bytes: u32 = 32 * 1024 * 1024;

pub const DragFileRequest = struct {
    browser: BrowserId,
    drag: u32,
};

pub const DragFileReady = struct {
    browser: BrowserId,
    drag: u32,
    /// 보낸 크기(실패면 0).
    size: u32,
    ok: bool,
};

pub const DragSourceEnd = struct {
    browser: BrowserId,
    drag: u32,
    point: Point,
    /// 받은 동작 하나(또는 0 — 취소).
    operation: u32,
};

pub const DragOperation = struct {
    browser: BrowserId,
    /// 페이지가 받아들이는 동작 하나(또는 0).
    operation: u32,
};

pub const ContextMenuCommand = struct {
    browser: BrowserId,
    menu: u32,
    command: ContextMenuCommandKind,
};

/// 그 메뉴에서 할 수 있는 명령인가 — maru 는 이 규칙대로 항목을 보이고(W6c②), sidecar 는 이 규칙을 지나지 못한 명령을 취소로
/// 바꾼다. Chrome 메뉴를 따른다(착수 전 실측): 뒤로·앞으로·새로고침은 빈 페이지에서만, 편집 명령은 입력 칸에서만(복사는 선택한
/// 글에서도), 복사 셋은 그 대상이 있을 때만.
pub fn contextMenuAllows(flags: ContextMenuFlags, command: ContextMenuCommandKind) bool {
    const page = !flags.link and !flags.image and !flags.media and !flags.selection and !flags.editable;
    return switch (command) {
        .cancel => true,
        .back => page and flags.can_go_back,
        .forward => page and flags.can_go_forward,
        .reload => page,
        .undo => flags.editable and flags.can_undo,
        .redo => flags.editable and flags.can_redo,
        .cut => flags.editable and flags.can_cut,
        .copy => flags.can_copy and (flags.selection or flags.editable),
        .paste, .paste_and_match_style => flags.editable and flags.can_paste,
        .select_all => flags.editable and flags.can_select_all,
        .copy_link_address => flags.link,
        .copy_image_address => flags.image,
        .copy_image => flags.image_loaded,
        .open_link_new_tab, .open_link_new_window => flags.link_openable,
        .open_image_new_tab => flags.image_openable,
        .media_loop => flags.media_can_loop,
        .media_controls => flags.media_can_toggle_controls,
        .open_media_new_tab => flags.media_openable,
        .copy_media_address => flags.media_copyable,
        .copy_media_frame => flags.media_frame,
    };
}

test "context menu commands follow what the menu showed — page items only on the page, edit items where they apply, copies need their target" {
    const page: ContextMenuFlags = .{ .can_go_back = true, .can_select_all = true };
    try std.testing.expect(contextMenuAllows(page, .back) and contextMenuAllows(page, .reload) and !contextMenuAllows(page, .forward));
    try std.testing.expect(!contextMenuAllows(page, .select_all)); // 페이지의 모두 선택은 Chrome 메뉴에 없다
    const link: ContextMenuFlags = .{ .link = true, .selection = true, .can_copy = true, .can_go_back = true };
    try std.testing.expect(contextMenuAllows(link, .copy_link_address) and contextMenuAllows(link, .copy));
    try std.testing.expect(!contextMenuAllows(link, .back) and !contextMenuAllows(link, .reload) and !contextMenuAllows(link, .copy_image_address));
    try std.testing.expect(!contextMenuAllows(link, .open_link_new_tab)); // 걸러진 주소가 http·https 가 아니면 새 탭 없음
    try std.testing.expect(contextMenuAllows(.{ .link = true, .link_openable = true }, .open_link_new_tab));
    // W6h②: 미디어의 복사·열기는 각자의 표지로(`data:` 오디오는 복사만, 열기는 http·https 이고 저장할 수 있을 때만).
    const data_audio: ContextMenuFlags = .{ .media = true, .media_audio = true, .media_copyable = true };
    try std.testing.expect(contextMenuAllows(data_audio, .copy_media_address) and !contextMenuAllows(data_audio, .open_media_new_tab));
    const open_only: ContextMenuFlags = .{ .media = true, .media_video = true, .media_openable = true };
    try std.testing.expect(!contextMenuAllows(open_only, .copy_media_address) and contextMenuAllows(open_only, .open_media_new_tab));
    try std.testing.expect(!contextMenuAllows(data_audio, .media_loop) and contextMenuAllows(.{ .media = true, .media_audio = true, .media_can_loop = true }, .media_loop));
    try std.testing.expect(contextMenuAllows(.{ .image = true }, .copy_image_address) and !contextMenuAllows(.{ .image = true }, .copy_image));
    try std.testing.expect(contextMenuAllows(.{ .image = true, .image_loaded = true }, .copy_image));
    const input: ContextMenuFlags = .{ .editable = true, .can_paste = true, .can_select_all = true };
    try std.testing.expect(contextMenuAllows(input, .paste) and contextMenuAllows(input, .paste_and_match_style) and contextMenuAllows(input, .select_all));
    try std.testing.expect(!contextMenuAllows(input, .undo) and !contextMenuAllows(input, .cut) and !contextMenuAllows(input, .copy) and !contextMenuAllows(input, .reload));
    try std.testing.expect(contextMenuAllows(.{ .selection = true }, .cancel) and !contextMenuAllows(.{ .selection = true }, .copy)); // 복사는 can_copy 를 본다
    try std.testing.expect(!contextMenuAllows(.{ .media = true, .can_go_back = true }, .back) and !contextMenuAllows(.{ .media = true }, .reload)); // 동영상 자리
}

pub const ImeRange = struct {
    browser: BrowserId,
    /// 조합 글자들의 사각형을 모두 합친 것.
    bounds: Rect,
};

pub const Hello = struct {
    instance: u64,
    nonce: u64,
};

pub const ViewSize = struct {
    width: u32,
    height: u32,
    scale: f32,
};

pub const CreateBrowser = struct {
    browser: BrowserId,
    size: ViewSize,
    hidden: bool,
    url: []const u8,
};

pub const Resize = struct {
    browser: BrowserId,
    size: ViewSize,
};

pub const BrowserFlag = struct {
    browser: BrowserId,
    value: bool,
};

pub const DevtoolsOpen = struct {
    /// maru 가 매긴 DevTools 화면의 번호(탭 번호와 겹치지 않는다).
    browser: BrowserId,
    target: BrowserId,
    size: ViewSize,
};

pub const DevtoolsInspect = struct {
    /// 대상 탭(DevTools 화면이 아니다)과 그 view 의 자리(DIP).
    browser: BrowserId,
    point: Point,
};

pub const DevtoolsDock = struct {
    /// DevTools 화면의 번호.
    browser: BrowserId,
    /// 거짓이면 「별도 창으로 분리」를 골랐다.
    docked: bool,
    /// 페이지 자리 — DevTools 화면의(분리했으면 틀의) 왼쪽 위에서 잰 DIP. 아직 모르면 0×0.
    page: Rect,
};

pub const DevtoolsFrame = struct {
    /// DevTools 화면의 번호.
    front: BrowserId,
    /// 틀의 번호.
    browser: BrowserId,
};

/// `print_ready` — `job` 은 sidecar 가 매긴 번호로 파일 이름이다(경로를 싣지 않는다 — maru 가 아는 폴더 안의 그 이름만 연다). 못 만들었으면 0.
pub const PrintReady = struct {
    browser: BrowserId,
    job: u32,

    /// 그 번호의 파일이 있는 프로필 안의 폴더.
    pub const dir_name = "print";
};

/// 링 알림을 받을 mach port 의 bootstrap 이름과, 알림마다 실어 보낼 128 비트 비밀 토큰(C3).
pub const FrameChannel = struct {
    service: []const u8,
    token: [16]u8,
};

pub const Navigate = struct {
    browser: BrowserId,
    url: []const u8,
    /// 사용자가 주소창에 친 이동이다 — sidecar 는 사람의 탭 사용으로만 센다(`human_use.touchOf` — 흉내의 사람 입력 풀림). 막기·가짜 규칙의 예외는
    /// 아니다(옛 W9d③ D2 — 사용자 결정 2026-11-18 「그것까지 넓히기」·「막기도 넓히기」 로 걷었다; 칸은 바이트 꼴 그대로). 에이전트 이동·sidecar
    /// 재시작 뒤 재생 이동은 거짓.
    user: bool = false,
};

/// 주 프레임 주소가 바뀌었다(`url_changed` — W3b). `Navigate` 와 칸이 같았지만 W9d③ 이 이동에 `user` 를 더해 갈랐다.
pub const UrlChanged = struct {
    browser: BrowserId,
    url: []const u8,
};

pub const BrowserText = struct {
    browser: BrowserId,
    text: []const u8,
};

/// 페이지 찾기(P0-2 — `find`). 대소문자는 늘 무시한다(WebKit 탭의 찾기와 같은 규칙 — 칸을 두지 않는다). 새 찾기와 다음 일치를 가르는 칸도
/// 없다 — CEF 가 글로 가른다(글이 바뀌었거나 멈춘 뒤면 새 찾기).
pub const Find = struct {
    browser: BrowserId,
    /// maru 가 매긴 0 아닌 번호 — 답이 싣는다.
    request: u32,
    /// 앞으로(글을 침·Enter·⌘G) — 거짓이면 뒤로(⇧Enter·⌘⇧G).
    forward: bool = true,
    /// 찾을 글 — 비지 않은 UTF-8, 제어 문자 없음, `wire.max_find_text_bytes` 까지.
    text: []const u8,
};

/// 찾기 멈춤(P0-2 — `find_stop`).
pub const FindStop = struct {
    browser: BrowserId,
    /// 지금 일치를 선택으로 남긴다(CEF `clearSelection` 의 반대).
    keep_selection: bool = false,
};

/// 사이트 권한의 종류(2026-11-18 — 「Site Permissions…」 창). sidecar 의 표가 Chromium 의 설정 이름·CEF 형으로 잇는다(`site_settings.zig`).
pub const SitePermissionKind = enum(u8) {
    notifications = 1,
    geolocation = 2,
    camera = 3,
    microphone = 4,
    midi_sysex = 5,
    local_fonts = 6,
    window_management = 7,
    clipboard = 8,
    idle_detection = 9,
    sensors = 10,
    camera_pan_tilt_zoom = 11,
    automatic_downloads = 12,
    storage_access = 13,
    ar = 14,
    vr = 15,
    hand_tracking = 16,
    keyboard_lock = 17,
    pointer_lock = 18,
};

/// 기억한 결정 — Chromium 의 `CONTENT_SETTING_ALLOW`(1)·`BLOCK`(2)과 같은 값.
pub const SitePermissionSetting = enum(u8) { allow = 1, block = 2 };

pub const SitePermissions = struct {
    request: u32,
    /// 0 이 아니면 목록 전에 그 출처의 그 종류를 지운다.
    reset_kind: u8 = 0,
    reset_origin: []const u8 = "",
};

pub const max_site_permission_entries = 100;

pub const SitePermissionEntry = struct {
    kind: SitePermissionKind,
    setting: SitePermissionSetting,
    /// `scheme://host[:port]`(비지 않음 — `fields.checkOrigin`).
    origin: []const u8,
};

pub const SitePermissionsList = struct {
    request: u32,
    /// 실을 수 있었던 결정의 수 — `count` 보다 크면 상한에서 잘렸다.
    total: u32,
    /// 이 표에 싣지 않은 결정의 수(와일드카드·임베드 패턴, 출처 꼴이 아님, 수가 아닌 값) — 창이 「표에 없는 결정」 으로 알린다.
    unlisted: u32,
    count: u8 = 0,
    entries: [max_site_permission_entries]SitePermissionEntry = undefined,

    pub fn slice(self: *const SitePermissionsList) []const SitePermissionEntry {
        return self.entries[0..self.count];
    }
};

/// 찾기의 답(P0-2 — `find_result`).
pub const FindResult = struct {
    browser: BrowserId,
    request: u32,
    /// 일치 수.
    count: u32,
    /// 지금 일치의 차례(1 부터). 일치가 없거나 아직 모르면 0 — `count` 보다 크지 않다.
    active: u32,
    /// 이 찾기의 마지막 답이다(Chromium 이 수 세기를 끝냈다).
    final: bool,
};

pub const NavAction = struct {
    browser: BrowserId,
    action: NavActionKind,
    /// 사용자의 뒤로·앞으로·새로고침이다 — sidecar 는 사람의 탭 사용으로만 센다(`human_use.touchOf`). 막기·가짜 규칙의 예외는 아니다(옛 D2 —
    /// 2026-11-18 걷었다).
    user: bool = false,
};

pub const NavState = struct {
    browser: BrowserId,
    can_go_back: bool,
    can_go_forward: bool,
    loading: bool,
};

pub const LoadFinished = struct {
    browser: BrowserId,
    http_status: i32,
};

pub const RendererGone = struct {
    browser: BrowserId,
    reason: RendererGoneReason,
};

/// 제안 목록 상한(W6m①) — 항목 수, 값·레이블 하나의 바이트(넘으면 sidecar 가 글자 경계에서 자른다 — 넣을 값은 대리 스크립트가
/// 쥔 원래 값이라 보이는 글만 짧아진다), 덩어리 전체 바이트(frame 상한 안).
pub const max_datalist_items: u16 = 256;
pub const max_datalist_text_bytes: usize = 512;
pub const max_datalist_bytes: usize = 24 * 1024;

pub const DatalistShow = struct {
    browser: BrowserId,
    /// sidecar 가 매기는 0 이 아닌 번호 — 보일 때마다 새로.
    list: u32,
    /// 칸의 사각형(view DIP).
    field: Rect,
    count: u16,
    /// `count` 개의 `[u16 값 길이][값][u16 레이블 길이][레이블]` — 값은 비지 않고, 레이블은 값과 다를 때만(아니면 빈 글).
    /// 글은 UTF-8, 제어 문자 없음. `fields.checkDatalistItems` 가 본다.
    items: []const u8,
};

pub const DatalistHide = struct {
    browser: BrowserId,
    list: u32,
};

pub const DatalistPick = struct {
    browser: BrowserId,
    list: u32,
    index: u16,
};

/// 다운로드 상한(W10a) — 보이는 주소, 제안 이름(APFS 이름 하나 255 바이트), MIME. 넘치면 sidecar 가 글자 경계에서 자른다.
pub const max_download_url_bytes: usize = 2048;
pub const max_download_name_bytes: usize = 255;
pub const max_download_mime_bytes: usize = 127;

pub const DownloadBegin = struct {
    browser: BrowserId,
    /// sidecar 수명 동안 유일한 0 이 아닌 번호(CEF 다운로드 id).
    download: u32,
    /// 보이는 주소 — 비어도 된다(판단에 쓰지 않는다).
    url: []const u8,
    /// 제안 파일 이름 — 비지 않고, `/` 와 제어 문자가 없고, `.`·`..` 가 아니다.
    name: []const u8,
    mime: []const u8,
    /// 크기(바이트), -1 은 모름.
    total: i64,
};

pub const DownloadState = enum(u8) {
    in_progress = 0,
    complete = 1,
    canceled = 2,
    interrupted = 3,
    browser_closed = 4,
};

pub const DownloadUpdate = struct {
    browser: BrowserId,
    download: u32,
    state: DownloadState,
    /// 받은 양(0 이상) — 크기보다 클 수 있다(서버가 길이를 거짓으로 알린다).
    received: i64,
    /// -1 은 모름.
    total: i64,
    /// CEF 중단 이유(0 = 없음).
    reason: u16,
};

pub const DownloadDecide = struct {
    browser: BrowserId,
    download: u32,
    /// 빈 글 = 받지 않는다(취소), 아니면 절대 경로.
    path: []const u8,
};

/// DevTools 호출(W9-0b) 상한 — 메서드 이름(`Domain.method`), 인자, 결과, 조각.
pub const max_devtools_method_bytes: usize = 128;
/// 호출을 보낼 frame(다른 사이트 iframe — OOPIF 의 DevTools 타깃 id = 그 frame id, 사용자 결정 2026-11-20 「iframe·폴더 둘 다」)의 상한 —
/// Chromium 의 frame id 는 32 자리 16 진이다(넉넉히 64). 빈 글이면 그 탭의 root 연결이다.
pub const max_devtools_frame_bytes: usize = 64;
/// sidecar 의 명령 상자(1 MiB)를 넘지 않게: 동시 호출 `max_devtools_calls` 개가 다 차도 640 KiB(62.5 %) 안이다(codec comptime).
pub const max_devtools_params_bytes: u32 = 64 * 1024;
/// 인자 JSON 의 중첩 깊이 상한 — Chromium 의 CDP 파서는 깊이 한도가 있어 넘으면 번호 없이 오류를 내고(그 호출은 답을 받지
/// 못한다), Zig `std.json.validate` 는 깊이를 보지 않는다(W9-0b 적대 리뷰).
pub const max_devtools_params_depth: usize = 64;
/// 페이지가 결과 크기를 정할 수 있다(스크린샷·DOM) — 넘으면 sidecar 가 결과 없이 `too_large` 로 답한다.
pub const max_devtools_result_bytes: u32 = 16 * 1024 * 1024;
pub const devtools_chunk_bytes: usize = 16 * 1024;
/// 동시 호출 상한 — 전체와 탭마다(maru·sidecar 같은 값, 넘으면 maru `Busy`·sidecar `busy`). 탭마다 상한이 있어 렌더러를 멈춘
/// 페이지 하나가 다른 탭의 호출을 막지 못한다(W9-0b 적대 리뷰 — 전체 4 개만 두었을 때는 막았다).
pub const max_devtools_calls: usize = 8;
pub const max_devtools_calls_per_browser: usize = 2;
/// sidecar 가 답을 기다리는 시한 — 렌더러가 멈추면 CDP 는 답도 detach 도 주지 않는다. sidecar 는 주기적으로(kick 시한의 1/4 — 750 ms) 넘은
/// 호출을 `expired` 로 답하고 버린다 — 그래서 실제로는 35~35.75 초. maru 는 30 초(control-plane 시한)에 호출을 끝내지만 sidecar 의 답이 올 때까지 그 자리를 쥔다(늦은 큰 결과를 읽는
/// 예산도) — 그래서 이 값은 maru 시한보다 조금 길다.
pub const devtools_stale_ms: i64 = 35_000;
/// 숨은 탭을 깨우는 작은 스크린샷(kick, W9b②-3) — maru 가 주 호출 바로 뒤에 보내고 답은 버린다. sidecar 는 메서드와 인자가 이 바이트와
/// 꼭 같은 호출을 kick 으로 알아보고 `devtools_kick_stale_ms` 에 `expired` 로 놓는다(이동하는 순간에 보낸 kick 은 답이 영영 오지 않아 —
/// 실측 20 번 가운데 3–5 번 — 탭의 둘째 자리를 35 초 쥐었다, 적대 리뷰 3 회차). Chromium 안의 요청은 그대로 산다(sidecar 가 잊을 뿐 —
/// 늦게 오는 프레임도 주 호출을 푼다).
pub const devtools_kick_method = "Page.captureScreenshot";
pub const devtools_kick_params = "{\"format\":\"jpeg\",\"quality\":1,\"clip\":{\"x\":0,\"y\":0,\"width\":1,\"height\":1,\"scale\":1}}";
/// kick 을 쥐는 시한 — 답은 보통 0–52 ms 에 온다(숨은 2.5 만 요소 탭에서도). sidecar 의 검사 주기(이 시한의 1/4) 때문에 실제로는 3–3.75 초.
pub const devtools_kick_stale_ms: i64 = 3_000;

pub const DevtoolsCall = struct {
    browser: BrowserId,
    /// 0 이 아니다 — maru 가 매긴다.
    call: u32,
    /// `Domain.method` — 영숫자와 `.` 만(JSON 으로 감쌀 때 이스케이프가 필요 없다).
    method: []const u8,
    /// 뒤따를 인자 크기(0 = 인자 없음).
    params_size: u32,
    /// wire 30(사용자 결정 2026-11-20): 빈 글이 아니면 그 frame(다른 사이트 iframe)의 DevTools 세션으로 보낸다 — sidecar 가 붙인다
    /// (`web_sidecar/devtools_frames.zig`). 16 진 글자 1..`max_devtools_frame_bytes`(JSON 에 그대로 싣는다 — 이스케이프가 필요 없다).
    frame: []const u8 = "",
};

/// 인자·결과 조각 — 비지 않고 `devtools_chunk_bytes` 안(바이트 그대로 — JSON 검사는 다 모은 쪽이 한다).
pub const DevtoolsData = struct {
    browser: BrowserId,
    call: u32,
    bytes: []const u8,
};

pub const DevtoolsStatus = enum(u8) {
    /// CDP 가 성공으로 답했다 — 결과는 `result` 객체.
    ok = 0,
    /// CDP 가 오류로 답했다 — 결과는 `error` 객체(`code`·`message`).
    cdp_error = 1,
    unknown_browser = 2,
    /// 메서드 이름·인자(JSON 객체가 아님)·조각 순서가 틀렸다.
    invalid_request = 3,
    /// 결과가 `max_devtools_result_bytes` 를 넘었다.
    too_large = 4,
    /// DevTools 가 떨어졌다(렌더러 죽음·브라우저 닫힘) — 답은 오지 않는다.
    detached = 5,
    /// CEF 가 보내지 못했다.
    send_failed = 6,
    /// 동시 호출 상한.
    busy = 7,
    /// sidecar 가 시한(`devtools_stale_ms`) 넘게 답을 못 받아 버렸다.
    expired = 8,

    pub fn carriesResult(self: DevtoolsStatus) bool {
        return self == .ok or self == .cdp_error;
    }
};

pub const DevtoolsResult = struct {
    browser: BrowserId,
    call: u32,
    status: DevtoolsStatus,
    /// 앞서 보낸 결과 조각의 합(결과가 없는 상태면 0).
    size: u32,
};

/// 콘솔 수준(W9c① — 닫힌 enum). sidecar 가 CEF 의 심각도에서 고른다: VERBOSE → debug(`console.debug`·`count`·`timeEnd`), INFO → log
/// (`console.info` 도 — CEF 는 둘을 가르지 않는다), WARNING → warn, ERROR 이상 → error. `info` 는 받기만 한다.
pub const ConsoleLevel = enum(u8) {
    log = 0,
    info = 1,
    warn = 2,
    @"error" = 3,
    debug = 4,
};

/// 콘솔 줄 하나(W9c①). 닫힌 필드: 버린 수만 싣는 frame(`has_entry` 거짓)은 수준 log·빈 글·`docs_back` 0·버린 수(셋 중 하나)가 있다.
/// `dropped_old_back` 은 `dropped_old` 가 0 이 아닐 때만, 그때는 반드시 0 이 아니다.
pub const ConsoleMessage = struct {
    browser: BrowserId,
    level: ConsoleLevel = .log,
    /// 줄이 몇 문서 앞의 것인가 — 0 은 지금 문서의 제 줄, 1 이상은 그만큼 앞의 주 프레임 문서(`page_started`·`error_page` 로 센다,
    /// 255 에서 멈춘다)가 남긴 줄. 다른 사이트로 옮길 때 앞 문서의 unload 줄은 새 문서의 시작 **뒤에** 온다(실측 5/5). sidecar 가 줄의
    /// `source` 출처를 방금 떠난 출처들과 견주고, 그 출처를 떠난 문서까지의 차를 단다. maru 는 처음 읽는 쪽에게 0 이 아닌 줄을 보이지
    /// 않고, 묶인 쪽에게는 묶이기 전 문서에서 온 줄을 보이지 않는다(W9c① 적대 리뷰 2 회차 — 「앞 문서」 표시 하나로는 A → B → C 에서
    /// C 에 온 A 의 줄을 B 의 것과 가르지 못했다).
    docs_back: u8 = 0,
    /// 이 줄 앞에 sidecar 가 버린 줄 수(양동이 초과) — 오류·경고와 그 밖. 보낸 뒤 sidecar 는 0 으로 되돌린다.
    dropped_errors: u32 = 0,
    dropped_other: u32 = 0,
    /// 앞 문서의 줄(`docs_back` ≥ 1)을 버린 수(두 갈래 함께 — 4 회차 A: 전에는 세지 않아 묶인 쪽이 빠진 줄을 몰랐다). 새 문서의 수와 따로다 —
    /// 거기에 섞이면 처음 읽는 쪽에게 앞 사이트의 양이 드러난다(2 회차).
    dropped_old: u32 = 0,
    /// 그 버린 줄 가운데 가장 앞 문서의 `docs_back` — maru 는 표지를 그 문서에서 나온 줄로 둔다(보이는 규칙이 줄과 같게).
    dropped_old_back: u8 = 0,
    has_entry: bool = true,
    /// 대화상자 글 규칙(탭·줄바꿈만 — `fields.checkConsoleText`)에 상한만 `max_console_text_bytes`.
    text: []const u8 = "",
};

// ── 네트워크(W9d①) ─────────────────────────────────────────────────────────────────────────────────────────────

/// 요청 주소 앞부분 상한(바이트) — 넘는 주소는 sidecar 가 글자 경계에서 자르고 `url_truncated`. 상한 안에서 끝나는 글은 그대로다.
pub const max_net_url_bytes: usize = 2048;
/// 메서드 상한 — HTTP 토큰 글자만(`net_fields.checkMethod`).
pub const max_net_method_bytes: usize = 32;
/// initiator 출처·첫 사이트 호스트 상한.
pub const max_net_origin_bytes: usize = 256;
/// 응답 MIME 상한.
pub const max_net_mime_bytes: usize = 128;
/// 헤더 이름 수 상한(넘으면 `headers_truncated`).
pub const max_net_header_count: usize = 64;
/// 한 요청(또는 응답·리다이렉트 홉)의 헤더 이름 + 값 바이트 합 상한 — 넘는 헤더는 싣지 않고 `headers_truncated`.
pub const max_net_headers_bytes: usize = 8 * 1024;
/// 헤더 이름 하나의 상한(헤더 덩어리 안에서 u8 길이).
pub const max_net_header_name_bytes: usize = 255;
/// `net_watch` 가 싣는 grant 호스트 수 상한 — 넘는 호스트는 maru 가 싣지 않는다(덮이지 않는 것으로 — 덜어 내는 쪽, 넓히지 않는다). 한 탭에
/// 다른 사이트로 묶인 grant 가 다섯 pane 넘게 있는 일은 드물어 늘리지 않았다(W9d① 적대 리뷰 3 회차 P1a).
pub const max_net_watch_hosts: usize = 4;
/// 호스트 칸(`net_begin.host`·`net_redirect.host`) 상한 — DNS 이름 상한(RFC 1035).
pub const max_net_host_bytes: usize = 253;
/// CEF `cef_resource_type_t` 의 마지막 값(RT_NAVIGATION_PRELOAD_SUB_FRAME). 18 은 비었다(CEF 154 헤더).
pub const max_net_resource_type: u8 = 20;

/// 요청의 출처(W9d①). `main_frame`·`subframe` 은 CEF 가 준 프레임(없으면 둘 다 거짓 — worker 등), `service_worker` 는 CEF 의 브라우저가
/// 없는 요청(서비스·공유 워커가 대신 보냈다 — initiator 출처로 탭에 붙였다). `stripped` — 설정이 꺼져 sidecar 가 값을 덜었다.
/// `previous_document`(W9d① 적대 리뷰 5 회차 B1) — 주 프레임에 새 문서가 시작되기 **전**의 문서에 속한 iframe 이 보낸 요청이다(sidecar 가
/// 프레임마다 그 프레임이 문서를 연 때의 주 문서 세대를 기억한다 — 떠난 문서의 iframe 이 `pagehide` 에 보낸 비콘이 새 문서의 `page_started`·
/// `url_changed` 뒤에 온다, 실측). 하위 프레임에만 선다. maru 는 그 요청의 맨 위 문서 호스트를 모른다로 친다(덮지 않는 쪽).
pub const NetFlags = packed struct(u8) {
    navigation: bool = false,
    main_frame: bool = false,
    subframe: bool = false,
    service_worker: bool = false,
    url_truncated: bool = false,
    headers_truncated: bool = false,
    stripped: bool = false,
    previous_document: bool = false,
};

/// 리다이렉트·응답의 표시(W9d①). `hsts` — `Non-Authoritative-Reason: HSTS` 인 내부 이동(서버가 보낸 것이 아니다).
pub const NetHopFlags = packed struct(u8) {
    hsts: bool = false,
    url_truncated: bool = false,
    headers_truncated: bool = false,
    stripped: bool = false,
    _reserved: u4 = 0,
};

/// 헤더 덩어리 — `[u8 이름 길이][이름][u16 값 길이][값]` 의 되풀이(`count` 개). frame 을 빌린다(할당 없음). 모양 검사는
/// `net_fields.checkHeaders`, 읽기는 `net_fields.HeaderIterator`, 만들기는 `net_fields.HeaderBuilder`.
pub const NetHeaderBlock = struct {
    count: u8 = 0,
    bytes: []const u8 = "",
};

/// 요청 시작의 둘째 표시(W9d② — `NetFlags` 가 찼다). `body_expected` — 그 탭이 본문을 기록하는 중에 시작한 요청이다: sidecar 가 이 요청의
/// `net_body_end` 를 꼭 하나 보낸다(본문을 잡지 못한 까닭이라도 — 맞는 CDP 요청이 없으면 `unmatched`).
pub const NetFlags2 = packed struct(u8) {
    body_expected: bool = false,
    /// W9d④: 처리기 고르기에서 이미 가짜(리다이렉트가 아닌)로 골랐다 — sidecar 는 이 요청의 본문을 CDP 로 받으러 가지 않고(`body_expected`
    /// 거짓), maru 는 제 원본을 본문으로 보인다(`body_state:"mocked"`).
    mocked: bool = false,
    _reserved: u6 = 0,
};

pub const NetBegin = struct {
    browser: BrowserId,
    /// CEF 요청 번호(0 아님 — 다운로드의 0 은 sidecar 가 적지 않는다). 프로세스 안에서 유일하고 리다이렉트·인증 재시도에도 같다.
    request: u64,
    flags: NetFlags = .{},
    /// W9d②: 둘째 표시(`body_expected`).
    flags2: NetFlags2 = .{},
    /// `cef_resource_type_t`(0..20, 18 제외).
    resource_type: u8 = 0,
    /// 시작 시각(유닉스 ms).
    time_ms: u64 = 0,
    method: []const u8 = "GET",
    url: []const u8,
    /// 요청을 일으킨 출처(`scheme://host[:port]` — 없으면 빈 글).
    initiator: []const u8 = "",
    /// 첫 사이트(쿠키의 첫 사이트 주소)의 호스트 — 없으면 빈 글.
    site: []const u8 = "",
    /// 요청 주소의 호스트(소문자 — http(s) 가 아니거나 모르면 빈 글). sidecar 가 **자르기 전의 온 주소**에서 읽는다(W9d① 적대 리뷰 3 회차 T1 —
    /// 2 KiB 에서 자른 주소는 긴 사용자 정보 안에서 끊겨 `https://yyy…a.test` 꼴이 되고, 그 호스트가 덮이는 사이트로 읽혀 은행의 쿠키가 보였다).
    /// 덮이는지는 이 칸으로만 가른다 — 주소(`url`)에서 호스트를 다시 읽지 않는다.
    host: []const u8 = "",
    headers: NetHeaderBlock = .{},
};

pub const NetRedirect = struct {
    browser: BrowserId,
    request: u64,
    /// 리다이렉트 응답의 상태(100..599 — HSTS 내부 이동은 307).
    status: u16,
    flags: NetHopFlags = .{},
    time_ms: u64 = 0,
    /// 옮겨 갈 주소.
    url: []const u8,
    /// 옮겨 갈 주소의 호스트(`NetBegin.host` 와 같은 규칙 — 자르기 전의 온 주소에서).
    host: []const u8 = "",
    /// 리다이렉트 응답의 헤더.
    headers: NetHeaderBlock = .{},
};

pub const NetResponse = struct {
    browser: BrowserId,
    request: u64,
    /// HTTP 상태(0 은 상태가 없는 응답 — 실패·`file:` 등, 999 까지).
    status: u16,
    flags: NetHopFlags = .{},
    time_ms: u64 = 0,
    mime: []const u8 = "",
    headers: NetHeaderBlock = .{},
};

/// 요청의 끝(W9d — CEF `cef_urlrequest_status_t` 에서): 성공·취소·실패.
pub const NetOutcome = enum(u8) {
    success = 0,
    canceled = 1,
    failed = 2,
};

pub const NetEnd = struct {
    browser: BrowserId,
    request: u64,
    outcome: NetOutcome = .success,
    /// net 오류 번호(0 이하 — 0 은 오류 없음, 예 -3 ERR_ABORTED). 성공이면 0.
    error_code: i32 = 0,
    /// 받은 바이트(압축된 그대로 — CEF `received_content_length`).
    received: u64 = 0,
    time_ms: u64 = 0,
    /// W9d③: 막기 규칙이 이 요청을 막았다(`blocked` — 표시가 권위다: 오류 -20 만으로는 「막힘」 이 아니다, 페이지가 고른 주소를 다른 확장 기능이
    /// 막았을 수 있다), 서비스 워커 길에서 맞는 규칙이 있었지만 규칙 없는 탭과 나눠 막지 않았다(`sw_not_applied`). 둘 중 하나면 `rule_id` 가 그 규칙.
    flags: NetEndFlags = .{},
    rule_id: u32 = 0,
    /// W9d④: `flags.mocked` 일 때만 — 그 가짜가 실제로 준 본문의 번호(0 = 빈 본문). maru 는 기록의 `body_state:"mocked"` 본문을 이 번호로 짝짓는다
    /// (v2 검증 R11 곁: 끝날 때 maru 가 쥔 **지금** 번호를 찍으면, 그 사이 바뀐 응답이나 맺지 못한 세대 뒤에 sidecar 가 계속 준 옛 본문 대신 새
    /// 본문이 기록에 붙었다). wire 에는 `mocked` 일 때만 싣는다.
    mock_body_id: u32 = 0,
};

/// 요청 끝의 표시(W9d③).
pub const NetEndFlags = packed struct(u8) {
    blocked: bool = false,
    sw_not_applied: bool = false,
    /// W9d④: 마지막 응답을 가짜 규칙이 줬다(`rule_id` 가 그 규칙 — 상태·mime·받은 바이트가 가짜의 것이다). CORS 로 떨어진 가짜도(실패 -2).
    mocked: bool = false,
    /// W9d④: 가짜 규칙이 리다이렉트 홉을 줬다(마지막 응답은 진짜일 수 있다 — `mocked` 가 함께 없으면 진짜). `mocked` 가 없으면 `rule_id` 가 그
    /// 리다이렉트 규칙.
    mock_redirected: bool = false,
    _reserved: u4 = 0,
};

pub const NetDropped = struct {
    browser: BrowserId,
    /// 문이 넘긴 요청 수(쏟아짐·동시 요청 상한·넘김 상자). `count` 와 `sw_inflight_cap` 이 둘 다 0 은 아니다.
    count: u32,
    /// W9d② 재검증 5 차 (B): 서비스 워커 몫이 차서 적지 않은 서비스 워커 갈래 요청 수(maru 의 `dropped_sw_inflight_cap`). 몫은 그 요청을 낸
    /// 서비스 워커의 출처마다 128·전체 512 다(sidecar `net_gate.max_sw_in_flight_per_origin`·`max_sw_in_flight` — 재검증 6 차 F14a·7 차 N12). 본문
    /// 기록과 무관하게 지켜보는 동안 늘 센다(F14b) — 끝나지 않는 fetch(워커가 본문을 읽지 않았다 — 기록 중이면 maru 가 워커를 붙잡아 두어 흔하다)가
    /// 몫을 쥔다. 그 출처를 보이는 지켜보는 탭이 없어지면 그 fetch 는 몫에서 놓는다(N14).
    sw_inflight_cap: u32 = 0,
};

pub const NetWatch = struct {
    browser: BrowserId,
    on: bool,
    /// 설정 `browser.agent-network-full`(켜짐이 기본). `on` 이 거짓이면 거짓.
    full: bool = false,
    /// 어느 호스트든 grant 가 있다(에이전트가 연 탭의 태어날 때 grant — 요청의 첫 사이트로 덮는다). `on` 이 거짓이면 거짓. 사이트에 묶인
    /// `hosts` 와 함께 올 수 있다(둘을 합친다 — 덮는 쪽을 덜지 않게, maru 가 읽는 쪽마다 다시 투영한다). 이 칸 없이는 「호스트 없음」 을
    /// 「어느 사이트든」 으로 읽어 빈 사이트로 좁힌 grant 에 `invalid` 를 실었다(W9d① 적대 리뷰 3 회차 — 이제 빈 목록은 아무것도 덮지 않는다).
    any_host: bool = false,
    host_count: u8 = 0,
    /// 앞 `host_count` 개만 쓴다(소문자 호스트 — `on` 이 거짓이면 0 개).
    hosts: [max_net_watch_hosts][]const u8 = @splat(""),
};

// ── 응답 본문 기록(W9d②) ────────────────────────────────────────────────────────────────────────────────

/// 본문 조각 상한 — DevTools 결과 조각과 같다(frame 상한 32 KiB 안).
pub const net_body_chunk_bytes: usize = 16 * 1024;
/// 본문 하나의 상한(maru 의 `BodyStore` 와 같다) — sidecar 는 CDP `dataReceived` 의 합(풀어 낸 크기)이 이것을 넘으면 받지 않고 `over_cap`.
pub const max_net_body_bytes: u32 = 1024 * 1024;

/// 본문을 잡았는가, 못 잡았으면 왜(W9d② — 닫힌 enum, 모르는 값은 거절한다).
pub const NetBodyState = enum(u8) {
    /// 잡았다 — 앞서 보낸 조각이 본문 전부다.
    captured = 0,
    /// 풀어 낸 크기가 `max_net_body_bytes` 를 넘었다(받지 않았다).
    over_cap = 1,
    /// 글이 아닌 종류(이미지·영상·글꼴·octet-stream …) — 받지 않았다.
    not_text = 2,
    /// 본문이 없다(204·HEAD·빈 응답).
    no_body = 3,
    /// 응답이 오다가 끊겼다(일부 바이트가 온 뒤 실패·취소) — Chromium 은 그런 본문을 남기지 않는다.
    partial = 4,
    /// 응답 바이트가 오기 전에 실패했다.
    request_failed = 5,
    /// Chromium 이 본문을 주지 않았다(다음 문서로 옮겨 버렸다·캐시에서 밀렸다·스트림).
    unavailable = 6,
    /// 이 CEF 요청과 맞는 CDP 요청이 없다(다른 프로세스 iframe·worker·서비스 워커만의 요청 — 기록하는 탭의 DevTools 가 보지 못한다).
    unmatched = 7,
    /// sidecar 의 상한(동시·초당·보내는 줄)에 걸려 받지 않았다.
    busy = 8,
    /// 그 사이 기록을 껐다.
    recording_stopped = 9,
    /// DevTools 가 떨어졌다(렌더러 죽음·탭 닫힘).
    detached = 10,
    /// 같은 주소의 다른 요청과 가를 수 없어(sidecar 가 그 탭의 요청을 넘긴 창 안·보이는 규칙이 다른 둘) 본문을 붙이지 않았다.
    ambiguous = 11,
    /// 설정 `browser.agent-network-full` 이 꺼졌고 그 응답의 호스트가 지켜보기 호스트에 덮이지 않는다(받지 않았다 — 작성자 결정).
    not_covered = 12,
    /// Chromium 이 이 요청을 같은 CEF 번호로 다시 시작했다(W9d① 적대 리뷰 후 — `Critical-CH`) — 이 끝은 앞 시도의 것이고 다음 시도는 새
    /// `net_begin` 이다. sidecar 는 이 끝을 새 시작보다 먼저 보낸다(같은 번호의 본문 frame 은 그 뒤로 새 시도의 것).
    restarted = 13,
};

pub const NetBodyFlags = packed struct(u8) {
    /// 바이트가 글(UTF-8)이 아니다 — 받은 그대로.
    binary: bool = false,
    /// charset 없는 `text/*` 를 Chromium 이 windows-1252 로 풀어 깨진 글을 UTF-8 로 되돌렸다(J11).
    redecoded: bool = false,
    /// charset 없는 `text/*` 인데 되돌릴 수 없었다 — 글은 Chromium 이 푼 그대로다(페이지가 본 것과 다를 수 있다).
    chromium_decoded: bool = false,
    /// 그 요청에 쿠키나 인증 헤더가 실제로 실렸다(CDP `requestWillBeSentExtraInfo` — UB1: 덮이지 않는 호스트면 쿠키 권한이 있어야 보인다).
    /// 모르면(ExtraInfo 가 없다) 실린 것으로 친다.
    credentialed: bool = false,
    _reserved: u4 = 0,
};

pub const NetRecord = struct {
    browser: BrowserId,
    on: bool,
    /// 켤 때 0 이 아니다(maru 가 매긴다), 끌 때 0.
    session: u32 = 0,
};

pub const NetBodyData = struct {
    browser: BrowserId,
    session: u32,
    /// CEF 요청 번호(`net_begin.request`, 0 아님).
    request: u64,
    /// 이 조각의 시작(앞 조각의 끝과 같다).
    offset: u32,
    /// 비지 않고 `net_body_chunk_bytes` 안.
    bytes: []const u8,
};

pub const NetBodyEnd = struct {
    browser: BrowserId,
    session: u32,
    request: u64,
    state: NetBodyState,
    flags: NetBodyFlags = .{},
    /// 보낸 조각의 합(잡았을 때만 0 이 아닐 수 있다 — `max_net_body_bytes` 안).
    size: u32 = 0,
    /// CDP `dataReceived` 의 합(풀어 낸 응답 크기 — `over_cap` 이 얼마였는지 알린다).
    decoded: u64 = 0,
};

pub const NetRecordStatus = enum(u8) {
    on = 0,
    off = 1,
    /// 이벤트가 쏟아져 sidecar 가 기록을 멈췄다(`Network.disable` — 다시 켜야 한다).
    paused = 2,
    /// 켜지 못했다(DevTools 가 답하지 않거나 거절했다).
    failed = 3,
};

pub const NetRecordState = struct {
    browser: BrowserId,
    session: u32,
    status: NetRecordStatus,
};

// ── 요청 막기(W9d③) ────────────────────────────────────────────────────────────────────────────────────

/// 탭 하나의 규칙 수 상한(`net_block.max_rules` 와 같다).
pub const max_net_block_rules: usize = 32;
/// 패턴 하나의 바이트 상한(`net_block.max_pattern_bytes` 와 같다).
pub const max_net_block_pattern_bytes: usize = 512;

pub const NetBlockRule = struct {
    /// maru 가 매기는 규칙 번호(0 아님 — 탭 안에서 다시 쓰지 않는다). 수(`net_block_hits`)와 끝 표시가 이 번호로 온다.
    id: u32 = 0,
    /// 종류 마스크(CEF 종류 번호의 비트 — `net_block.typeBits`, 0 = 모든 종류). 종류를 단 규칙은 서비스 워커 길에 듣지 않는다.
    types: u32 = 0,
    /// 규칙을 추가한 때의 페이지 호스트(사이트) — 그 사이트의 페이지에서만 일한다(소문자 호스트 — `net_fields.checkHost`).
    site: []const u8 = "",
    /// 정규형 패턴(`net_block.parse(..).norm()` 과 같은 글).
    pattern: []const u8 = "",
};

pub const NetBlock = struct {
    browser: BrowserId,
    /// maru 가 바꿀 때마다 올리는 세대(답 `net_block_state` 가 싣는다).
    generation: u32,
    /// 엄격 모드가 묶인 사이트(빈 글 = 끔).
    strict_site: []const u8 = "",
    count: u8 = 0,
    /// 앞 `count` 개만 쓴다.
    rules: [max_net_block_rules]NetBlockRule = @splat(.{}),
};

pub const NetStrictState = enum(u8) {
    off = 0,
    on = 1,
    /// sidecar 가 엄격 모드를 켜지 못했다(DevTools 가 답하지 않았거나 거절했다) — 오류가 아니라 상태다.
    failed = 2,
};

pub const NetBlockState = struct {
    browser: BrowserId,
    generation: u32,
    /// 그 세대의 규칙을 적용했다(거짓 — 그 브라우저를 모른다·지켜보는 탭이 아니다).
    ok: bool,
    strict: NetStrictState = .off,
};

pub const NetBlockHit = struct {
    rule_id: u32 = 0,
    /// 탭 길에서 막은 수.
    hits: u32 = 0,
    /// 서비스 워커 길에서 막은 수(그 출처를 보이는 탭 모두가 맞는 규칙을 쥐었다).
    sw_hits: u32 = 0,
    /// 서비스 워커 길에서 맞았지만 규칙 없는 탭과 나눠 막지 않은 수.
    sw_not_applied: u32 = 0,
};

pub const NetBlockHits = struct {
    browser: BrowserId,
    /// sidecar 가 그 탭에 마지막으로 적용한 `net_block` 의 세대 — maru 는 모두 버린(지켜보기가 끝났다) 세대보다 앞선 수를 버린다(20 회 검증 B N4).
    generation: u32 = 0,
    /// 문(양동이·동시 요청)을 지나지 못해 기록 없이 막은 수(fail closed — 문이 막기를 끄지 않는다).
    unrecorded: u32 = 0,
    /// 탭의 맨 위 문서를 몰라 막지 않은 수(유일한 의도된 fail-open — 덮지 않는 사이트를 지킨다).
    skipped_unknown_page: u32 = 0,
    /// 엄격 모드: 다른 사이트에서 엄격 사이트로 들어온 리다이렉트가 서비스 워커를 지난 채 닿은 문서 수(Chromium 은 우회 값을 이동이 시작할 때만
    /// 읽는다 — 20 회 검증 A MED-1; 그 문서에서는 엄격이 듣지 않았다).
    strict_redirect_missed: u32 = 0,
    /// 엄격 모드: 엄격 사이트에서 다른 사이트로 나간 리다이렉트가 그 사이트의 서비스 워커를 건너뛴 채 닿은 문서 수(같은 까닭).
    strict_redirect_bypassed: u32 = 0,
    /// 이 차이 안에 서비스 워커 길의 「적용 안 됨」 이 있었다(maru 가 문서마다 표시한다).
    sw_shared_with_unruled_tab: bool = false,
    count: u8 = 0,
    entries: [max_net_block_rules]NetBlockHit = @splat(.{}),
};

/// 주 프레임 오류 페이지(W9c① `error_page` — W9d③ 이 오류 번호와 막은 규칙을 더했다). `blocked_rule` 은 그 이동을 막기 규칙이 막았을 때(실패한
/// 주소의 해시로 짝지었다 — 탭 길 -20·서비스 워커 길 -2 모두) 그 규칙 번호, 아니면 0.
pub const ErrorPage = struct {
    browser: BrowserId,
    error_code: i32 = 0,
    blocked_rule: u32 = 0,
    /// 실패한 주소(사용자 결정 2026-11-18 「사람이 친 주소」 — wire 29): CEF `on_load_error` 의 `failed_url`(리다이렉트면 마지막 홉). 주 프레임이
    /// 정말 그 주소의 오류 페이지가 되었을 때만 싣는다(sidecar 가 확인한다 — 옛 문서 위 주소 위장을 막는다). 모르거나 `max_url_bytes` 를 넘거나
    /// 주소 규칙(`fields.checkUrl`)에 걸리면 빈 글. maru 는 이것을 주소창에 보인다(확정 문서 주소는 바꾸지 않는다).
    url: []const u8 = "",
};

// ── 가짜 응답(W9d④) ───────────────────────────────────────────────────────────────────────────────────────

/// 탭 하나(모든 pane 합)의 가짜 규칙 수 상한(`net_mock_rules.max_rules` 와 같다).
pub const max_net_mock_rules: usize = 32;
/// 본문 하나의 상한(`net_mock_rules.max_body_bytes` 와 같다).
pub const max_net_mock_body_bytes: u32 = 512 * 1024;
/// 본문 조각 상한(`net_mock_rules.body_chunk_bytes` 와 같다).
pub const net_mock_chunk_bytes: usize = 16 * 1024;
/// 응답 머리 수·바이트·`Location`·`content_type` 상한(`net_mock_rules` 와 같다).
pub const max_net_mock_headers: usize = 32;
pub const max_net_mock_headers_bytes: usize = 8 * 1024;
pub const max_net_mock_location_bytes: usize = 2 * 1024;
pub const max_net_mock_content_type_bytes: usize = 256;
/// sidecar 의 명령 상자(`inbox.capacity` — sidecar 쪽 comptime 이 같은지 본다). 가짜 본문 창이 이 안에 든다(codec comptime).
pub const sidecar_inbox_bytes: usize = 1024 * 1024;

pub const NetMockRuleFlags = packed struct(u8) {
    /// 문서 종류(주 프레임·하위 프레임·object)는 `exec_site` 가 요청 호스트를 덮어야 맞는다(사이트에 묶인 grant 의 규칙 — 계획 §5-2).
    exec_site_bound: bool = false,
    /// 이 규칙은 사람이 누른 링크·폼으로 시작한 이동의 **주 문서**에는 맞지 않는다(옛 사용자 결정 Q2 2026-10-21 — 사용자 탭의 규칙; 하위 자원은 그대로
    /// 맞는다). sidecar 의 능력으로 남는다 — maru 는 2026-11-17(A8 「사용자 탭의 가짜도 사람이 누른 이동의 문서를」)부터 이 깃발을 싣지 않는다.
    human_nav_real: bool = false,
    _reserved: u6 = 0,
};

pub const NetMockRule = struct {
    browser: BrowserId,
    /// 이 규칙이 속한 세대(`net_mock_commit` 이 맺는다).
    generation: u32,
    /// 세대 안의 차례(0..count-1 — 맞추기 차례: 앞 규칙이 이긴다).
    index: u8 = 0,
    /// maru 가 매기는 규칙 번호(0 아님 — 탭 안에서 다시 쓰지 않는다). 수와 끝 표시가 이 번호로 온다.
    id: u32 = 0,
    /// 종류 마스크(0 = 모든 종류, `net_mock_rules.types_mask_valid` 안 — 서비스 워커·공유 워커·preload 는 없다).
    types: u32 = 0,
    /// 메서드 마스크(0 = 모든 메서드 — `net_mock_rules.method_names` 의 비트).
    methods: u8 = 0,
    flags: NetMockRuleFlags = .{},
    /// 추가한 때의 페이지 호스트(사이트 — 그 사이트의 페이지에서만 일한다).
    site: []const u8 = "",
    /// 실행 출처의 사이트(`flags.exec_site_bound` 일 때만 — 그 grant 의 호스트).
    exec_site: []const u8 = "",
    /// 정규형 패턴(`net_block.parse(..).norm()`).
    pattern: []const u8 = "",
    status: u16 = 200,
    /// 본문 번호(maru 가 앱 안에서 매긴다 — 0 이면 빈 본문)와 길이(디코드한 바이트).
    body_id: u32 = 0,
    body_len: u32 = 0,
    /// `Content-Type` 머리로 싣는다(실측 M20 — 200 밖에서는 `set_mime_type` 이 버려졌다).
    content_type: []const u8 = "",
    /// 3xx 의 `Location`(빈 글 = 없음).
    location: []const u8 = "",
    /// 허용 목록 안의 머리(`Location` 은 위 칸으로 — 여기에는 없다). 32 개·8 KiB.
    headers: NetHeaderBlock = .{},
};

pub const NetMockBody = struct {
    browser: BrowserId,
    body_id: u32,
    /// 이 조각의 시작(앞 조각의 끝과 같다).
    offset: u32,
    /// 본문 전체 길이(규칙의 `body_len` 과 같다).
    total: u32,
    /// 비지 않고 `net_mock_chunk_bytes` 안.
    bytes: []const u8,
};

pub const NetMockCommit = struct {
    browser: BrowserId,
    generation: u32,
    /// 이 세대의 규칙 수(0 = 모두 지움).
    count: u8 = 0,
    /// 가짜 엄격 모드가 묶인 사이트(빈 글 = 끔).
    strict_site: []const u8 = "",
};

pub const NetMockState = struct {
    browser: BrowserId,
    generation: u32,
    /// 그 세대를 적용했다(거짓 — 브라우저를 모른다·지켜보는 탭이 아니다·규칙이 다 오지 않았다).
    ok: bool,
    strict: NetStrictState = .off,
};

pub const NetMockAck = struct {
    browser: BrowserId,
    body_id: u32,
    /// 그 본문을 받은 누적 바이트(0 아님 — 본문 상한 안).
    received: u32,
};

pub const NetMockHit = struct {
    rule_id: u32 = 0,
    /// 탭 길에서 맞아 가짜를 준 수(맞음 — 페이지가 그 가짜를 썼다는 뜻은 아니다: CORS 로 떨어진 것도 센다, M6).
    hits: u32 = 0,
    /// 서비스 워커 길에서 맞았지만 가짜로 바꾸지 않은 수(서비스 워커는 가짜를 어떤 길로도 보지 않는다 — 사용자 결정 Q1).
    sw_not_mocked: u32 = 0,
    /// 패턴·종류·사이트는 맞았지만 그 가짜가 돌 출처(문서는 주소, 그 밖은 요청을 낸 프레임·워커)를 규칙의 grant 가 덮지 않아 진짜로 보낸 수
    /// (W9d④ v1 검증 SEVERE-1 — 사용자 결정 2026-11-11 「허락 밖 iframe 요청은 모두 진짜」, `net_mock_rules.execSiteAllows`).
    frame_not_mocked: u32 = 0,
};

pub const NetMockHits = struct {
    browser: BrowserId,
    /// 문(양동이·동시 요청)을 지나지 못해 기록 없이 가짜를 준 수(fail closed — 문이 가짜를 끄지 않는다).
    unrecorded: u32 = 0,
    /// 가짜를 줄 수 없어(처리기 풀이 참·본문이 시한 안에 오지 않음) `-12` 로 끝낸 수 — 진짜로 보내지 않았다.
    busy: u32 = 0,
    /// 탭의 맨 위 문서를 몰라 맞추지 않은 수(요청은 진짜로 갔다 — 덮지 않는 사이트를 지킨다).
    skipped_unknown_page: u32 = 0,
    /// 이 차이 안에 서비스 워커 길의 맞음이 있었다(그 페이지는 서비스 워커가 다스린다 — 엄격 모드를 쓰라).
    page_controlled: bool = false,
    count: u8 = 0,
    entries: [max_net_mock_rules]NetMockHit = @splat(.{}),
};

// ── 기기 흉내(W9e①) ────────────────────────────────────────────────────────────────────────────────────────

/// 흉내 화면의 가로·세로 상한(CSS px — 계획 §4).
pub const max_emu_dimension: u16 = 4096;
/// 흉내 화면의 픽셀 상한(width × height × dsf² — W9a 스크린샷 상한 `max_snapshot_pixels` 와 같다: 넘으면 흉내 화면을 찍지 못한다).
pub const max_emu_pixels: f64 = 64 * 1024 * 1024;
pub const min_emu_dsf: f32 = 0.5;
pub const max_emu_dsf: f32 = 4;
pub const max_emu_ua_bytes: usize = 512;
pub const max_emu_platform_bytes: usize = 64;
/// client hints 의 글 하나(브랜드·버전·플랫폼·모델 …) 상한.
pub const max_emu_hint_bytes: usize = 64;
pub const max_emu_brands: usize = 4;
pub const max_emu_accept_language_bytes: usize = 128;
pub const max_emu_icu_locale_bytes: usize = 40;
pub const max_emu_timezone_bytes: usize = 64;
pub const max_emu_accuracy: f64 = 100_000;
/// 탭 하나가 대신 허용한 위치 출처의 상한(가득 차면 가장 오래된 것을 먼저 되돌린다 — sidecar `permissions.zig`).
pub const max_emu_geo_origins: usize = 8;

pub const EmuFlags = packed struct(u16) {
    /// `site` 에 묶였다(사용자 탭 — 그 사이트를 맨 위 페이지가 보일 때만).
    site_bound: bool = false,
    viewport: bool = false,
    touch: bool = false,
    mobile: bool = false,
    landscape: bool = false,
    ua: bool = false,
    locale: bool = false,
    timezone: bool = false,
    geo: bool = false,
    /// 위치를 「없음」 으로(좌표 없이 — 페이지는 POSITION_UNAVAILABLE).
    geo_unavailable: bool = false,
    media: bool = false,
    vision: bool = false,
    /// client hints 를 싣는다(`hints` — 주거나 추정한 것). 없으면 UA 만(진짜 Safari·Firefox 처럼 Sec-CH-UA 가 없다).
    hints: bool = false,
    /// W9e②: CPU 를 느리게(`cpu_rate` — `Emulation.setCPUThrottlingRate`).
    cpu: bool = false,
    /// W9e②: 네트워크 조건(`latency_ms`·`download_kbps`·`upload_kbps` — `Network.emulateNetworkConditionsByRule`).
    network: bool = false,
    /// W9e②: 오프라인 — 요청 막기(ByRule `offline`)와 `navigator.onLine`(`Network.overrideNetworkState` — 사용자 결정 3). `network` 와 함께만.
    offline: bool = false,
};

pub const EmuBrand = struct { brand: []const u8 = "", version: []const u8 = "" };

/// `Emulation.setUserAgentOverride` 의 `userAgentMetadata`(W9e① — 계획 §4). 글은 인쇄 가능한 ASCII 64 B.
pub const EmuHints = struct {
    brand_count: u8 = 0,
    brands: [max_emu_brands]EmuBrand = @splat(.{}),
    full_count: u8 = 0,
    full_list: [max_emu_brands]EmuBrand = @splat(.{}),
    platform: []const u8 = "",
    platform_version: []const u8 = "",
    architecture: []const u8 = "",
    model: []const u8 = "",
    bitness: []const u8 = "",
    mobile: bool = false,
};

pub const EmuMediaType = enum(u8) { none = 0, screen = 1, print = 2 };
pub const EmuColorScheme = enum(u8) { none = 0, light = 1, dark = 2 };
pub const EmuReducedMotion = enum(u8) { none = 0, reduce = 1, no_preference = 2 };
pub const EmuForcedColors = enum(u8) { none = 0, active = 1, off = 2 };
pub const EmuContrast = enum(u8) { none = 0, more = 1, less = 2, no_preference = 3 };

/// 미디어 흉내(W9e①) — `none` 은 그 칸을 흉내 내지 않는다(sidecar 는 늘 다섯 이름을 다 보낸다 — 실측 E17).
pub const EmuMedia = struct {
    type: EmuMediaType = .none,
    color_scheme: EmuColorScheme = .none,
    reduced_motion: EmuReducedMotion = .none,
    forced_colors: EmuForcedColors = .none,
    contrast: EmuContrast = .none,

    pub fn any(self: EmuMedia) bool {
        return self.type != .none or self.color_scheme != .none or self.reduced_motion != .none or self.forced_colors != .none or self.contrast != .none;
    }
};

pub const EmuVision = enum(u8) { none = 0, blurred_vision = 1, reduced_contrast = 2, achromatopsia = 3, deuteranopia = 4, protanopia = 5, tritanopia = 6 };

/// W9e②: CPU 줄이기 상한(Chrome DevTools MCP 의 `cpuThrottlingRate` 1–20 과 같다 — 1 은 끔이라 maru 는 보내지 않는다).
pub const max_emu_cpu_rate: f32 = 20;
/// W9e②: 네트워크 조건의 지연 상한(ms)과 처리량(kbps — 0 은 제한 없음, 아니면 이 범위).
pub const max_emu_latency_ms: u32 = 10_000;
pub const min_emu_kbps: u32 = 16;
pub const max_emu_kbps: u32 = 1_000_000;

/// `emulation`(W9e①) — 그 탭의 흉내 **전체 상태**(무리가 없으면 그 무리를 지운다). 무리의 칸은 그 표시가 있을 때만 값을 갖는다(닫힌 칸 —
/// `emu_fields.checkEmulation`).
pub const Emulation = struct {
    browser: BrowserId,
    /// maru 가 바꿀 때마다 올리는 세대(답이 싣는다).
    generation: u32 = 0,
    flags: EmuFlags = .{},
    /// `flags.site_bound` 일 때의 grant 호스트(덮는 호스트 규칙은 `net_policy.hostCovers`).
    site: []const u8 = "",
    /// CSS px(1..4096)와 기기 배율.
    width: u16 = 0,
    height: u16 = 0,
    dsf: f32 = 0,
    ua: []const u8 = "",
    /// `navigator.platform`(빈 글 = 그대로).
    platform: []const u8 = "",
    hints: EmuHints = .{},
    /// `Accept-Language`·`navigator.language` 의 목록(maru 가 만든 것 — q 값 없이, Chromium 이 붙인다: 실측 E7).
    accept_language: []const u8 = "",
    /// ICU 이름(`fr_FR`) — `Emulation.setLocaleOverride`.
    icu_locale: []const u8 = "",
    /// IANA 이름(Chromium 이 모르면 그 무리만 실패).
    timezone: []const u8 = "",
    latitude: f64 = 0,
    longitude: f64 = 0,
    accuracy: f64 = 0,
    media: EmuMedia = .{},
    vision: EmuVision = .none,
    /// 옛 sidecar 가 대신 허용한 위치 출처(재생 때만 — 새 sidecar 가 기본으로 되돌린다).
    restore_count: u8 = 0,
    restore: [max_emu_geo_origins][]const u8 = @splat(""),
    /// W9e②: CPU 를 몇 배 느리게(1 < 값 ≤ 20, `flags.cpu` 일 때만).
    cpu_rate: f32 = 0,
    /// W9e②: 네트워크 조건(`flags.network` 일 때만 — 오프라인이면 모두 0). kbps 는 0(제한 없음) 또는 16..1 000 000.
    latency_ms: u32 = 0,
    download_kbps: u32 = 0,
    upload_kbps: u32 = 0,
};

/// 흉내 무리(마스크의 비트 차례 — `emulation_state` 의 `active_mask`·`failed_mask`).
pub const EmuGroup = enum(u4) { viewport = 0, user_agent = 1, locale = 2, timezone = 3, geolocation = 4, media = 5, vision = 6, cpu = 7, network = 8 };
pub const emu_group_mask_valid: u16 = (1 << 9) - 1;
/// W9e②: sidecar 가 혼자 풀 수 있는 무리(사람이 몸·CPU 를 나누는 남의 프레임 — `released_mask`).
pub const emu_releasable_mask: u16 = (1 << @backingInt(EmuGroup.cpu)) | (1 << @backingInt(EmuGroup.network));

/// W9e②: `process_shared` — CPU 줄이기는 렌더러 프로세스 전체에 걸리는데 그 프로세스에 이 탭 가족 밖의 프레임이 있다(사용자 결정 6 — 이유를 늘 싣는다).
pub const EmuFailReason = enum(u8) { none = 0, timezone_unknown = 1, process_shared_conflict = 2, cdp_error = 3, process_shared = 4 };

/// W9e②: sidecar 가 그 무리를 혼자 푼 까닭 — 사람이 그 탭을 몸(입력·이동), CPU 를 나누는 남의 프레임이 생김.
pub const EmuReleaseReason = enum(u8) { none = 0, human_input = 1, process_shared = 2 };

pub const EmulationState = struct {
    browser: BrowserId,
    generation: u32 = 0,
    /// 맨 위 페이지가 grant 사이트 안이다(사이트에 묶이지 않았으면 늘 참).
    on_site: bool = true,
    /// 렌더러가 살아 있다(거짓 — 죽은 동안의 바뀜은 쌓아 두었다: 실측 E11).
    alive: bool = true,
    /// 아직 답을 받지 못한 흉내 명령이 있다(보냈다 — `state:"sent"`).
    pending: bool = false,
    /// 사용자가 보는 줄임(0 < f ≤ 1 — viewport 흉내가 없으면 1).
    fit_scale: f32 = 1,
    /// 걸려 있는 무리(답이 `ok` 였다)·마지막 명령이 실패한 무리.
    active_mask: u16 = 0,
    failed_mask: u16 = 0,
    reason: EmuFailReason = .none,
    /// 이 탭에서 대신 허용한 위치 출처(흉내가 끝나면 sidecar 가 되돌린다 — maru 는 재시작 때 쓰려고 기억한다).
    auto_count: u8 = 0,
    auto_allowed: [max_emu_geo_origins][]const u8 = @splat(""),
    /// W9e②: sidecar 가 혼자 푼 무리(cpu·network)와 그 까닭 — maru 는 그 무리를 지우고 세대를 올린다(PLAN v2 §5.3 풀림 회차). sidecar 는
    /// 그 뒤 이 세대 이하의 `emulation` 이 싣는 그 무리를 걸지 않는다.
    released_mask: u16 = 0,
    cpu_release: EmuReleaseReason = .none,
    network_release: EmuReleaseReason = .none,
};

// ── W9e② trace ────────────────────────────────────────────────────────────────────────────────────────────

/// trace 길이 상한(Chrome DevTools MCP 의 자동 멈춤 5 초가 기본 — maru 는 1–30 초).
pub const min_trace_duration_ms: u32 = 1_000;
pub const max_trace_duration_ms: u32 = 30_000;
/// gzip 조각 하나(sidecar 의 `IO.read` 결과를 이 크기로 나눠 보낸다).
pub const trace_chunk_bytes: usize = 16 * 1024;
/// 받는 gzip 의 상한 — 적대 페이지 실측 9.65 MB(ATTACK_3 a3_flood). 넘으면 sidecar 가 그만 읽고 `too_large`.
pub const max_trace_gz_bytes: u32 = 16 * 1024 * 1024;
/// `trace_frames` 한 frame 의 id 수와 id 하나의 길이(DevTools 프레임 id 는 32 자 16 진).
pub const max_trace_frame_ids: usize = 64;
pub const max_trace_frame_id_bytes: usize = 64;
/// 가족 프레임 집합 상한 — 넘으면 `frames_overflow`(페이지 탓 — PLAN v2 §4.2).
pub const max_trace_frames_total: u32 = 65_536;

pub const TraceAction = enum(u8) { start = 1, stop = 2, abort = 3 };

pub const Trace = struct {
    browser: BrowserId,
    /// maru 가 trace 마다 올리는 세대(0 아님) — 답·조각이 싣는다(늦게 온 옛 trace 의 것을 버린다).
    generation: u32,
    action: TraceAction,
    /// `start` 만: 자동 멈춤(1 000..30 000). 다른 것은 0.
    duration_ms: u32 = 0,
    /// `start` 만: 스크린샷 범주를 넣는가.
    screenshots: bool = false,
    /// `start` 만: 기록을 시작한 뒤 그 탭을 새로 불러온다.
    reload: bool = false,
};

pub const TraceStateKind = enum(u8) { starting = 1, recording = 2, receiving = 3, done = 4, discarded = 5, failed = 6 };

/// 까닭은 상태마다 쓸 수 있는 것이 정해져 있다(`trace_fields.reasonFits`).
pub const TraceReason = enum(u8) {
    none = 0,
    // done — 왜 멈췄나
    requested = 1,
    duration = 2,
    buffer_full = 3,
    // discarded(sidecar 가 버림)
    human_input = 10,
    frames_overflow = 11,
    aborted = 12,
    // failed
    busy = 20,
    tab_closed = 21,
    cdp_error = 22,
    read_timeout = 23,
    too_large = 24,
    start_timeout = 25,
    not_found = 26,
};

pub const TraceState = struct {
    browser: BrowserId,
    generation: u32,
    state: TraceStateKind,
    reason: TraceReason = .none,
    /// 숨은 탭이라 측정하는 동안 focus 흉내를 켰다(사용자 결정 5).
    focus_emulated: bool = false,
    /// Chromium 이 버퍼가 넘쳐 자료를 잃었다(`dataLossOccurred`).
    data_loss: bool = false,
    /// gzip 상한(`max_trace_gz_bytes`)에 닿을 것 같아 sidecar 가 그 앞에서 잘랐다(`done` 만 — W9e② 적대 검증 4 회차 A4-1). 뒷부분이 없다 —
    /// maru 가 남은 이벤트로 덮은 시간을 다시 잰다.
    truncated: bool = false,
    /// 기록하는 동안 그 탭의 렌더러 프로세스에 가족 밖의 프레임이 들 수 있었다(`done` 만 — sidecar 의 `proc_share` 판정을 기록 시작·프레임이 바뀔
    /// 때·멈출 때 모은 것). 거짓이면 그 프로세스는 가족만 쓴다 — 주 스레드가 기록 내내 막혀 가족 layer tree 를 모르는 trace 도 그 프로세스의 것은
    /// 가족의 것이다(W9e② 사용자 결정 12, 2026-10-30).
    shared_process: bool = false,
    /// 실제로 덮은 시간(ms — 버퍼 90 % 자동 멈춤이면 `duration_ms` 보다 짧다).
    covered_ms: u32 = 0,
    /// 보낸 gzip 바이트(받는 중·끝).
    gz_bytes: u32 = 0,
    /// 보낸 가족 프레임 id 수(끝).
    frames: u32 = 0,
};

pub const TraceData = struct {
    browser: BrowserId,
    generation: u32,
    offset: u32,
    bytes: []const u8,
};

pub const TraceFrames = struct {
    browser: BrowserId,
    generation: u32,
    count: u8,
    ids: [max_trace_frame_ids][]const u8 = @splat(""),
};

pub const DownloadAction = enum(u8) {
    cancel = 0,
    resume_download = 1,
};

pub const DownloadControl = struct {
    browser: BrowserId,
    download: u32,
    action: DownloadAction,
};

/// `browser` 가 0 이면 브라우저에 묶이지 않은 실패(초기화·프로필)다.
pub const Failure = struct {
    browser: BrowserId,
    code: FailureCode,
    detail: []const u8,
};

pub const Message = union(Tag) {
    hello: Hello,
    create_browser: CreateBrowser,
    destroy_browser: BrowserId,
    resize: Resize,
    set_hidden: BrowserFlag,
    set_focus: BrowserFlag,
    navigate: Navigate,
    shutdown: void,
    frame_channel: FrameChannel,
    nav_action: NavAction,
    mouse: Mouse,
    wheel: Wheel,
    key: Key,
    ime_set_composition: ImeComposition,
    ime_commit_text: ImeCommit,
    ime_finish_composing: BrowserFlag,
    ime_cancel_composition: BrowserId,
    edit_command: EditCommand,
    capture_lost: BrowserId,
    dialog_reply: DialogReply,
    file_dialog_path: FileDialogPath,
    file_dialog_reply: FileDialogReply,
    permission_reply: PermissionReply,
    geolocation: Geolocation,
    web_notification_click: WebNotificationClick,
    context_menu_command: ContextMenuCommand,
    drag_data: DragData,
    drag_target: DragTarget,
    drag_source_end: DragSourceEnd,
    drag_file_request: DragFileRequest,
    popup_reserve: PopupReserve,
    close_asking: BrowserId,

    hello_ack: Hello,
    browser_created: BrowserId,
    browser_closed: BrowserId,
    title_changed: BrowserText,
    load_finished: LoadFinished,
    renderer_gone: RendererGone,
    failure: Failure,
    url_changed: UrlChanged,
    nav_state: NavState,
    cursor_changed: CursorChanged,
    ime_range: ImeRange,
    js_dialog: JsDialog,
    file_dialog: FileDialog,
    dialog_closed: Request,
    permission_request: PermissionRequest,
    web_notification: WebNotification,
    popup_changed: PopupChanged,
    tooltip_changed: TooltipChanged,
    context_menu: ContextMenu,
    context_menu_closed: ContextMenuClosed,
    drag_operation: DragOperation,
    drag_out_data: DragOutData,
    drag_out: DragOut,
    drag_file_ready: DragFileReady,
    open_tab: OpenTab,
    popup_created: PopupCreated,
    datalist_show: DatalistShow,
    datalist_hide: DatalistHide,
    download_begin: DownloadBegin,
    download_update: DownloadUpdate,
    page_started: BrowserId,
    page_close_kept: BrowserId,

    datalist_pick: DatalistPick,
    download_decide: DownloadDecide,
    download_control: DownloadControl,
    devtools_call: DevtoolsCall,
    devtools_call_data: DevtoolsData,
    new_tab_credit: BrowserId,
    net_watch: NetWatch,
    net_record: NetRecord,
    net_block: NetBlock,
    net_mock_rule: NetMockRule,
    net_mock_body: NetMockBody,
    net_mock_commit: NetMockCommit,
    emulation: Emulation,
    trace: Trace,
    find: Find,
    find_stop: FindStop,
    site_permissions: SitePermissions,
    print: BrowserId,
    devtools_open: DevtoolsOpen,
    devtools_inspect: DevtoolsInspect,
    main_frame_navigating: BrowserId,
    console_message: ConsoleMessage,
    error_page: ErrorPage,
    net_begin: NetBegin,
    net_redirect: NetRedirect,
    net_response: NetResponse,
    net_end: NetEnd,
    net_dropped: NetDropped,
    net_body_data: NetBodyData,
    net_body_end: NetBodyEnd,
    net_record_state: NetRecordState,
    net_block_state: NetBlockState,
    net_block_hits: NetBlockHits,
    net_mock_state: NetMockState,
    net_mock_ack: NetMockAck,
    net_mock_hits: NetMockHits,
    emulation_state: EmulationState,
    trace_state: TraceState,
    trace_data: TraceData,
    trace_frames: TraceFrames,
    find_result: FindResult,
    site_permissions_list: SitePermissionsList,
    history_key: BrowserFlag,
    print_ready: PrintReady,
    devtools_dock: DevtoolsDock,
    devtools_frame: DevtoolsFrame,
    devtools_raise: BrowserId,

    devtools_result_data: DevtoolsData,
    devtools_result: DevtoolsResult,
};

test "tags split by direction — 0..31 and 128..191 go to the sidecar" {
    inline for (@import("type_info_fields").fields(Tag)) |field| {
        const tag: Tag = @fromBackingInt(@intCast(field.value));
        const expected: Direction = if (field.value < 32 or (field.value >= 128 and field.value < 192)) .to_sidecar else .to_maru;
        try std.testing.expectEqual(expected, tag.direction());
    }
    try std.testing.expectEqual(Direction.to_sidecar, Tag.datalist_pick.direction());
    try std.testing.expectEqual(Direction.to_maru, Tag.datalist_show.direction());
}
