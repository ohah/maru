//! 웹 OSR sidecar 제어 채널의 frame 머리와 바이트 커서(W1a). frame 은 `[u32 길이][MWEB][u16 버전][u8 tag][본문]`
//! 이고 전부 빅엔디언이다. 메시지 모양은 `message.zig`, 필드 규칙은 `fields.zig`, 조립은 `codec.zig` 가 든다.
//!
//! sidecar 는 신뢰할 수 없는 웹을 띄우는 프로세스 트리의 뿌리라, maru 쪽은 sidecar 가 보낸 바이트를 공격
//! 입력으로 다룬다 — 고정 저장소, 상한 초과·방향 위반·닫힌 필드 위반은 전부 거절한다(docs/plans/web-osr-backend.md C2).

const std = @import("std");

pub const magic = "MWEB".*;
/// maru 와 sidecar 는 따로 설치된다(`maru` 와 `maru-chromium` formula — 따로 업그레이드된다). 그래서 Mermaid 처럼
/// 「항상 같은 버전」을 전제하지 않고, 버전이 다르면 첫 frame(hello)에서 `UnsupportedVersion` 으로 드러난다. 메시지 tag 나
/// 본문을 바꾸면 올린다(W7a1 — W5a·W5b·W5c 가 tag 와 본문을 늘려 2, W6a 가 `popup_changed` 로 3, W6b 가 `tooltip_changed` 로 4, W6c 가 우클릭 메뉴 셋으로 5, W6d① 이 끌어 놓기 셋으로 6, W6d② 가 끌어내기 셋과 `drag_target.source` 로 7, W6d③ 이 끌기 조각의 파일 이름·내용으로 8, W6e 가 `open_tab` 으로 9, W6f① 이 팝업 이어 받기 둘로 10, W6h① 이 우클릭 표지를 32 비트로·명령 둘·새 창 자리로 11, W6h② 가 미디어 표지·명령 넷으로 12, W6j 가 `close_asking` 으로 13, W6m① 이 제안 목록 셋과 maru → sidecar 둘째 구간으로 14, W10a 가 다운로드로 15, W10d 가 `page_close_kept` 로 16, W9-0b 가 DevTools 호출 넷으로 17, W9b③ 이 `new_tab_credit` 으로 18, W9a 가 `main_frame_navigating` 으로 19, W9c① 이 콘솔 줄과 `error_page` 로 20, W9d① 이 네트워크 여섯(`net_watch`·`net_begin`·`net_redirect`·`net_response`·`net_end`·`net_dropped`)으로 21, W9d② 가 본문 기록 넷(`net_record`·`net_body_data`·`net_body_end`·`net_record_state`)과 `net_begin` 의 둘째 표시로 22(같은 PR 의 재검증 5 차 (B) 가 `net_dropped.sw_inflight_cap` 을 더했다 — 내보내기 전이라 번호는 그대로), W9d③ 이 요청 막기 셋(`net_block`·`net_block_state`·`net_block_hits`)과 `net_end` 의 막기 표시·`error_page` 의 오류 번호·막은 규칙·`navigate`·`nav_action` 의 `user` 로 23, W9d④ 가 가짜 응답 여섯(`net_mock_rule`·`net_mock_body`·`net_mock_commit`·`net_mock_state`·`net_mock_ack`·`net_mock_hits`)과 `net_end` 의 가짜 표시·`net_begin` 둘째 표시의 `mocked` 로 24, W9e① 이 기기 흉내 둘(`emulation`·`emulation_state`)로 25, W9e② 가 trace 넷(`trace`·`trace_state`·`trace_data`·`trace_frames`)과 흉내의 CPU·네트워크 칸·풀림으로 26, P0-2 가 페이지 찾기 셋(`find`·`find_stop`·`find_result`)으로 27, 사이트 권한 창이 `site_permissions`·`site_permissions_list` 로 28, 실패한 이동의
/// 주소창(사용자 결정 2026-11-18 「사람이 친 주소」)이 `error_page` 의 실패 주소(`url`)로 29, iframe 업로드(사용자 결정 2026-11-20 「iframe·폴더 둘 다」)가
/// `devtools_call` 의 `frame`(다른 사이트 iframe 의 DevTools 세션)으로 30, ⌘←·⌘→ 를 칸·페이지가 먼저 쓰게 하기(사용자 결정 2026-12-23)가 `history_key` 로 31, 인쇄(사용자 결정 2026-12-23)가 `print`·`print_ready` 로 32, DevTools(사용자 결정 2026-12-23)가 `devtools_open`·`devtools_inspect`·`devtools_dock` 으로 33, DevTools 의 별도 창(사용자 결정 2026-12-24)이 `devtools_frame`·`devtools_raise` 와 분리했을 때의 `devtools_dock.page` 로 34, 동영상 프레임 복사(사용자 결정 2026-12-24)가 우클릭 메뉴의 표지·명령 하나씩으로 35).
///
/// **26 은 W9e② 안에서 확정한다 — 출시 전 개발 빌드끼리 섞지 않는다.** 26 은 옛 W9e② 브랜치에서 `main` 에 들기 전(2026-11-03 `origin/main` 은 21)에 정했고, W9e② 의 적대 검증
/// v20c N3 이 같은 26 안에서 `dialog_reply`·`file_dialog_reply`·`permission_reply` 에 `user` 바이트를 더했다. 출시된 적 없는 판이라 올리지 않았지만,
/// 그 앞의 W9e② 개발 빌드(f3ebb8fde 까지)와 그 뒤 빌드는 버전이 같아도 세 답의 본문이 다르다 — 섞으면 hello 는 지나가고 답마다 규칙 위반
/// (`TrailingBytes`·짧은 본문·글 길이 어긋남)으로 sidecar 가 끝난다(코드로 본 판단 — 실측하지 않았다). 26 이 `main` 에 들어간 뒤로는 본문을 바꾸면 반드시 올린다.
///
/// **버전이 바뀌어도 바꾸지 않는 것**(버전이 다른 쪽도 「버전 불일치」를 알아보게):
/// - frame 머리 `[u32 길이][MWEB][u16 버전]` — decoder 는 길이·magic·버전을 tag·본문보다 먼저 본다(`codec.decodeExact`).
/// - `hello`·`hello_ack` 는 어느 버전의 `max_frame_bytes` 보다도 크지 않다 — decoder 는 길이 상한을 버전보다 먼저 본다. 크면
///   버전 불일치 대신 `FrameTooLarge`(규칙 위반 — 재시작)로 보인다(W7a1 적대 검증).
/// sidecar 는 다른 버전의 hello 를 받으면 제 버전으로 `hello_ack`(0·0) 하나를 보내고 끝내고(exit 18), maru 는 handshake 중
/// 버전이 다른 frame 을 받으면 다시 띄우지 않고 안내한다(C2).
pub const version: u16 = 35;

/// maru 가 보내는 URL 상한. 사용자가 친 주소·링크를 싣는 자리라 이 크기면 넉넉하고, 고정 decoder 저장소를
/// 작게 둔다. 이보다 긴 URL(큰 data: URL 등)은 maru 가 보내지 않는다.
pub const max_url_bytes: usize = 32 * 1024;
/// sidecar 가 보내는 글(제목·실패 설명) 상한. sidecar 는 `clampUtf8` 로 잘라서 보낸다.
pub const max_text_bytes: usize = 4 * 1024;
/// sidecar 가 보내는 콘솔 글 상한(W9c①). 제목(4 KiB)보다 크다 — 오류 줄은 길다(스택이 붙은 메시지·JSON 덤프). 넘는 글은 sidecar 가
/// 글자 경계에서 자르고 끝에 「…」 을 단다.
pub const max_console_text_bytes: usize = 8 * 1024;
/// maru 가 보내는 페이지 찾기 글 상한(P0-2 — `find`). 오버레이가 Swift 에 넘기는 WebKit 찾기 질의 상한(`app_session.zig`
/// `web_find_query_cap`)과 같은 값이다 — 두 엔진이 같은 길이까지 찾는다(maru 쪽 comptime 이 두 값을 맞춘다). 넘는 질의는 maru 가 아예 내지 않는다.
pub const max_find_text_bytes: usize = 512;
/// maru 가 보내는 IME 글 상한(W4). 제목용 상한(4 KiB)보다 크다 — 받아쓰기·입력 서비스가 한 번에 긴 글을 넣는다(적대 검증).
/// 이보다 긴 글은 maru 가 글자 경계에서 나눠 보낸다.
pub const max_ime_text_bytes: usize = 16 * 1024;
/// bootstrap 이름 상한 — launchd 이름(`name_t`)이 128 바이트다.
pub const max_service_bytes: usize = 127;
/// 가장 큰 메시지(`create_browser` + URL 상한)의 frame 크기 — 상한을 따로 두면 그 사이 크기의 frame 이 끝까지 쌓였다가
/// 필드 검사에서야 거절된다(적대 검증). 메시지를 더할 때 이보다 크면 `codec.zig` 의 comptime 이 멈춘다.
pub const max_frame_bytes: usize = prefix_len + common_len + largest_body_bytes;
const largest_body_bytes = 8 + 12 + 1 + 4 + max_url_bytes;
/// 스트리밍 저장소 — 가장 큰 frame 하나가 딱 들어간다. 그래서 frame 을 비우는 한 `feed` 는 늘 진행한다.
pub const max_retained_bytes: usize = max_frame_bytes;

pub const prefix_len = 4;
pub const common_len = magic.len + @sizeOf(u16) + @sizeOf(u8);

pub const Error = error{
    InvalidServiceName,
    OutputTooSmall,
    FrameTooLarge,
    UrlTooLarge,
    EmptyUrl,
    TextTooLarge,
    InvalidUtf8,
    InvalidMagic,
    UnsupportedVersion,
    UnknownTag,
    WrongDirection,
    UnknownReason,
    UnknownFailureCode,
    UnknownNavAction,
    UnknownMouseKind,
    UnknownMouseButton,
    UnknownKeyKind,
    UnknownEditCommand,
    UnknownCursor,
    UnknownDialogKind,
    UnknownFileDialogMode,
    InvalidRequestId,
    InvalidPath,
    InvalidOrigin,
    InvalidPermissions,
    InvalidGeolocation,
    InvalidNotification,
    UnknownPermissionResult,
    InvalidModifiers,
    InvalidCoordinate,
    /// 팝업 알림의 닫힌 필드 위반(W6a) — 닫힌 팝업에 0 이 아닌 사각형·세대, 열린 팝업에 세대 0·크기 0.
    InvalidPopup,
    /// 우클릭 메뉴의 닫힌 필드 위반(W6c) — 메뉴 번호 0, 쓰지 않는 비트, 짝 없는 비트(`image_loaded` 만·`selection_truncated` 만),
    /// 선택 비트와 글이 어긋남.
    InvalidContextMenu,
    UnknownContextMenuCommand,
    UnknownNewTabPlacement,
    /// 팝업(W6f)의 닫힌 필드 위반 — 연 탭과 팝업이 같은 번호.
    InvalidPopupAdopt,
    /// 끌기(W6d①)의 닫힌 필드 위반 — 빈 조각, 쓰지 않는 동작 비트, leave 에 자리·수식키·허용 동작, drop 에 허용 동작,
    /// 받아들이는 동작이 둘 이상.
    InvalidDrag,
    UnknownDragKind,
    /// 제안 목록(W6m①)의 닫힌 필드 위반 — 목록 번호 0, 항목 0 개·상한 초과, 덩어리 모양(길이·개수)이 어긋남, 빈 값, 값과 같은
    /// 레이블, 고른 번호가 상한 밖.
    InvalidDatalist,
    /// 다운로드(W10a)의 닫힌 필드 위반 — 번호 0, 빈 이름·`/`·`.`·`..`, 상한 초과, 받은 양 음수·크기 -1 미만, 모르는 상태·동작.
    InvalidDownload,
    /// DevTools 호출(W9-0b)의 닫힌 필드 위반 — 호출 번호 0, 메서드 이름 모양(빈·상한 초과·허용 밖 글자), 인자·결과 크기 상한
    /// 초과, 빈 조각·조각 상한 초과, 결과가 없는 상태에 크기.
    InvalidDevtools,
    /// 콘솔(W9c①)의 닫힌 필드 위반 — 모르는 수준, 버린 수만 싣는 frame 에 수준·글·`docs_back`, 버린 수 없는 빈 frame, 앞 문서의 버린 수와
    /// 그 `docs_back` 중 하나만 0.
    InvalidConsole,
    /// 네트워크(W9d①)의 닫힌 필드 위반 — 요청 번호 0, 짝이 맞지 않는 표시·쓰지 않는 비트, 모르는 자원 종류·결과, 상한 초과(주소·메서드·
    /// 출처·MIME·헤더 개수와 바이트), 토큰이 아닌 메서드·헤더 이름, 개수와 바이트가 어긋난 헤더 덩어리, 꺼진 `net_watch` 에 호스트. W9d② 본문:
    /// 세션·요청 0, 빈 조각·조각·본문 상한 초과, 모르는 본문 상태·기록 상태, 잡지 않은 본문에 크기·글 표시, 켬과 세션이 어긋남.
    InvalidNetwork,
    /// 기기 흉내(W9e①)의 닫힌 필드 위반 — 표시와 값의 짝(표시 없는 무리에 값·값 없는 표시), 범위(가로·세로 1..4096, 배율 0.5..4, 64 Mpx,
    /// 위·경도·정확도, NaN), 글 모양(인쇄 가능한 ASCII·길이·언어·시간대 글자), 모르는 미디어·색각·까닭, 쓰지 않는 비트, 출처 목록.
    InvalidEmulation,
    /// trace 의 닫힌 필드 위반(W9e② — `trace_fields.zig`).
    InvalidTrace,
    /// 페이지 찾기(P0-2)의 닫힌 필드 위반 — 번호 0, 빈 글·상한 초과, 지금 차례가 일치 수보다 큼, 일치가 없는데 차례가 0 이 아님.
    InvalidFind,
    /// 사이트 권한(2026-11-18)의 닫힌 필드 위반 — 번호 0, 모르는 종류·결정, 지우기의 종류와 출처의 짝, 빈 출처, 행 수가 상한·`total` 을 넘음.
    InvalidSitePermissions,
    InvalidClickCount,
    InvalidRange,
    InvalidBool,
    InvalidBrowserId,
    InvalidViewSize,
    InvalidLength,
    TrailingBytes,
    ControlCharacter,
    IncompleteFrame,
};

pub const Cursor = struct {
    bytes: []u8,
    pos: usize = 0,

    pub fn init(bytes: []u8) Cursor {
        return .{ .bytes = bytes };
    }

    pub fn skip(self: *Cursor, len: usize) Error!void {
        _ = try self.reserve(len);
    }

    pub fn writeByte(self: *Cursor, value: u8) Error!void {
        (try self.reserve(1))[0] = value;
    }

    pub fn writeU16(self: *Cursor, value: u16) Error!void {
        std.mem.writeInt(u16, (try self.reserve(2))[0..2], value, .big);
    }

    pub fn writeU32(self: *Cursor, value: u32) Error!void {
        std.mem.writeInt(u32, (try self.reserve(4))[0..4], value, .big);
    }

    pub fn writeU64(self: *Cursor, value: u64) Error!void {
        std.mem.writeInt(u64, (try self.reserve(8))[0..8], value, .big);
    }

    pub fn writeBytes(self: *Cursor, value: []const u8) Error!void {
        @memcpy(try self.reserve(value.len), value);
    }

    pub fn reserve(self: *Cursor, len: usize) Error![]u8 {
        if (len > self.bytes.len -| self.pos) return error.OutputTooSmall;
        const start = self.pos;
        self.pos += len;
        return self.bytes[start..self.pos];
    }
};

pub const ReadCursor = struct {
    bytes: []const u8,
    pos: usize = 0,

    pub fn init(bytes: []const u8) ReadCursor {
        return .{ .bytes = bytes };
    }

    pub fn readByte(self: *ReadCursor) Error!u8 {
        return (try self.readBytes(1))[0];
    }

    pub fn readU16(self: *ReadCursor) Error!u16 {
        return std.mem.readInt(u16, (try self.readBytes(2))[0..2], .big);
    }

    pub fn readU32(self: *ReadCursor) Error!u32 {
        return std.mem.readInt(u32, (try self.readBytes(4))[0..4], .big);
    }

    pub fn readU64(self: *ReadCursor) Error!u64 {
        return std.mem.readInt(u64, (try self.readBytes(8))[0..8], .big);
    }

    pub fn readBytes(self: *ReadCursor, len: usize) Error![]const u8 {
        if (len > self.bytes.len -| self.pos) return error.InvalidLength;
        const start = self.pos;
        self.pos += len;
        return self.bytes[start..self.pos];
    }
};
