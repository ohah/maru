//! 웹 OSR sidecar 제어 채널 codec 의 입구(W1a). maru 는 `session.web_sidecar` 로, sidecar 실행 파일은 빌드가 만든
//! `web_sidecar_protocol` 모듈(build/web_sidecar.zig)로 **같은 파일**을 쓴다 — 두 쪽이 frame 을 따로 정의하지 않는다.

/// frame 머리(길이 접두·`MWEB`·버전)·상한·오류 집합·바이트 커서.
pub const wire = @import("wire.zig");
/// tag·방향(0~31 은 maru → sidecar, 32~ 는 sidecar → maru)·메시지 구조체.
pub const message = @import("message.zig");
/// 닫힌 필드 규칙 — browser id·view 크기·bool·URL·글.
pub const fields = @import("fields.zig");
/// encode / decodeExact.
pub const codec = @import("codec.zig");
/// StreamingDecoder — 받는 쪽이 방향까지 확인한다.
pub const stream = @import("stream.zig");
/// clampUtf8 — sidecar 가 제목을 글자 중간에서 자르지 않고 줄인다.
pub const text = @import("text.zig");
/// 픽셀 링의 mailbox 규칙(W2) — 원자 워드 하나에 세대·슬롯·dirty.
pub const mailbox = @import("mailbox.zig");
/// 페이지가 여는 새 탭의 규칙(W6e) — 앞/뒤·주소·자리.
pub const new_tab = @import("new_tab.zig");
/// 네트워크 메시지(W9d①)의 닫힌 필드·헤더 덩어리 — W9d② 본문 기록 넷(`net_record`·`net_body_data`·`net_body_end`·`net_record_state`)도.
pub const net_fields = @import("net_fields.zig");
/// 에이전트에게 보이는 네트워크 기록의 규칙(W9d① — 설정이 꺼졌을 때의 투영·헤더 허용 목록·호스트 덮기, W9d② — 본문이 보이는가 `bodyAccess`).
pub const net_policy = @import("net_policy.zig");
/// 요청 막기의 패턴(W9d③ — 풀기·정규형·맞추기·종류 마스크) — maru 는 인자 검사와 정규형에, sidecar 는 IO 스레드의 맞추기에.
pub const net_block = @import("net_block.zig");
/// 주소의 Chromium 꼴 흉내(W9d③ 20 회 검증 — 주소 비교(흉내 게이트의 대상 주소 — 처음은 D2 토큰), 패턴의 IP 호스트 꼴 검사).
pub const url_canon = @import("url_canon.zig");
/// 가짜 응답의 응답 규칙(W9d④ — 상태·Location·content_type·머리 허용 목록·본문 상한·메서드·실행 출처) — maru 는 인자 검사에, sidecar 는 규칙
/// frame 의 닫힌 칸과 응답 만들기에.
pub const net_mock_rules = @import("net_mock_rules.zig");
/// 기기 흉내(W9e① — wire 25 `emulation`·`emulation_state`)의 닫힌 필드와 몸통 — maru 는 인자로 만든 상태를 보내기 전에, sidecar 는 CDP 글을 만들기
/// 전에 같은 검사를 지난다.
pub const emu_fields = @import("emu_fields.zig");
/// 성능 trace(W9e② — wire 26 `trace`·`trace_state`·`trace_data`·`trace_frames`)의 닫힌 필드와 몸통.
pub const trace_fields = @import("trace_fields.zig");
/// 사람이 그 탭을 쓴·건드린 메시지의 가름(W9e② — sidecar 는 받은 것으로, maru 는 보내는 것으로 같은 규칙을 쓴다: trace 버림·조건 풂).
pub const human_use = @import("human_use.zig");
/// 페이지 찾기(P0-2 — wire 27 `find`·`find_stop`·`find_result`)의 짝 맞추기 — sidecar 가 CEF 의 답을 지금 찾기의 것만 골라 정리한다.
pub const find = @import("find.zig");
/// 사람의 macOS 편집 키(⌃A·⌘←·⌘⌫ …) — sidecar 가 keydown 에 실을 편집 명령과, 안 쓴 ⌘←·⌘→ 가 뒤로·앞으로인지.
pub const edit_keys = @import("edit_keys.zig");
/// 인쇄(wire 32 `print`·`print_ready`)의 규칙 — `@page` 용지·⌘P·PDF 가 다 써졌는지.
pub const print_rules = @import("print_rules.zig");
/// Chromium net 오류 번호의 이름(2026-11-20 — `browser.list`·`getUrl` 의 오류 페이지 표시). sidecar 가 CEF 의 번호와 같은지 comptime 으로 본다.
pub const net_error = @import("net_error.zig");
