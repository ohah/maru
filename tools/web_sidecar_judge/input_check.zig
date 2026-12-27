//! W4 판정 — maru 가 보낼 입력 메시지를 실제 브라우저에 넣어 페이지가 받는지 잰다(`/input` 페이지가 마지막 상태를 제목으로
//! 알린다). 좌표는 view DIP 다.
//!
//!   input-click        입력칸 클릭이 페이지 좌표·버튼·클릭 수 그대로 닿는다
//!   input-double-click 클릭 수 1 → 2 가 dblclick(detail 2)로 닿는다
//!   input-typing       raw_down → char → up 두 번이 입력칸에 "ab" 를 넣는다
//!   input-ctrl-chord   Ctrl+E(제어 문자 + 원 글자)가 `key=e`·`code=KeyE` 로 닿는다(`Unidentified` 가 아니다)
//!   input-ime          조합 ㅇ→아→안 이 조합 중 값으로 보이고(isComposing), 조합 사각형(`ime_range`)이 오고, 확정하면
//!                      compositionend 가 "안" 으로 끝난다
//!   input-edit         전체 선택 → 지우기가 값을 비우고, 되돌리기가 되살리고, 다시 하기가 다시 비운다(주 프레임 편집 명령)
//!   input-ime-cancel   조합을 취소하면 조합 글이 사라지고(compositionend 빈 글) 값은 그대로
//!   input-ime-finish   조합 마침(키 대상이 바뀌는 모달 에지)은 조합 글을 그대로 확정한다
//!   input-ime-cancel-idle  Chromium 사실: 조합이 **없을 때** 온 조합 취소는 선택한 글을 지운다(W4c 적대 검증 실측) — 그래서
//!                      maru 는 조합이 열려 있다고 볼 때만 취소를 보낸다(`web_osr` 의 composing). CEF 를 올려 이 동작이
//!                      바뀌면 여기서 드러난다
//!   input-blur         포커스를 거두면 입력칸이 blur 를 받는다
//!   input-right-click  우클릭이 페이지의 contextmenu 로 닿고, sidecar 는 네이티브 메뉴 창을 띄우지 않는다(창 0 개)
//!   input-middle-click 가운데 클릭이 auxclick(button 1)로 닿는다
//!   input-drag-select  왼쪽 버튼 비트를 실은 move 로 끌면 문단 글이 선택된다
//!   input-cursor       링크 위에서 hand, 입력칸 위에서 ibeam 커서를 알린다
//!   input-leave        leave 가 페이지의 mouseleave 로 닿는다
//!   input-wheel        아래로 굴리면 페이지가 스크롤된다
//!   input-ghost        없는 브라우저로 간 입력은 조용히 버린다(실패 알림 없음 — 파괴와 입력의 정상 경합) · host 는 계속 답한다
//!   input-special-keys W4c 가 기대는 Chromium 규칙 — Backspace·←·Tab 은 raw_down 만으로 동작하고(지우기·캐럿·초점 이동),
//!                      Enter 는 char '\r' 이 있어야 textarea 에 줄바꿈이 들어간다(raw_down 만이면 안 들어간다). CEF 를 올려
//!                      이 규칙이 바뀌면 여기서 드러난다
//!   input-edit-keys    macOS 편집 키 — ⌘←·⌃E·⌘⌫ 가 textarea 에서 줄 처음·끝·지우기로 동작하고, 커서가 이미 처음인 ⌘← 도 칸이 쓴다
//!   input-history-key  칸 밖의 안 쓴 ⌘←·⌘→ 만 `history_key` 로 한 번씩 온다(⌘⇧←·⌘↑·에이전트 press 모양은 아니다)
//!   input-time         AppKit 의 지금 이벤트가 문서보다 낡아도 누름·키·휠의 `event.timeStamp` 가 지금이고, 그때마다 주소를 바꾸고
//!                      (`pushState`) 화면을 다시 그리는 페이지의 렌더러가 살아 있다(`event_time.zig` — Slack 이 죽던 길)
//!   input-routed       같은 페이지를 연 둘째 브라우저(입력칸에 포커스까지 둠)는 준비 뒤 제목을 **하나도** 내지 않는다 —
//!                      판정 내내 둘째의 모든 제목을 세고 끝에 한 번 더 비운다

const std = @import("std");
const protocol = @import("web_sidecar_protocol");
const os = @import("os.zig");
const windows = @import("windows.zig");
const Host = @import("host.zig").Host;
const browsers_check = @import("browsers_check.zig");

const Message = protocol.message.Message;
const Mouse = protocol.message.Mouse;
const Key = protocol.message.Key;
const Point = protocol.message.Point;
const Modifiers = protocol.message.Modifiers;
const Report = browsers_check.Report;
const Want = browsers_check.Want;

const wait_ms = 15_000;
const size: protocol.message.ViewSize = .{ .width = 640, .height = 400, .scale = 2 };
const id: protocol.message.BrowserId = 1;
const other: protocol.message.BrowserId = 2;

/// macOS 가상 키코드(kVK_ANSI_*)와 Windows VK — maru 가 NSEvent 에서 그대로 싣는 값.
const mac_a = 0x00;
const mac_b = 0x0B;
const mac_e = 0x0E;

/// 둘째 브라우저가 준비 뒤에 낸 제목 수(입력이 새면 늘어난다). `watching` 이 켜진 뒤부터 센다.
var leaked: usize = 0;
var watching = false;

fn count(message: Message) void {
    if (watching and message == .title_changed and message.title_changed.browser == other) leaked += 1;
}

/// 기대한 알림이 모두 올 때까지 읽는다 — 그 사이 둘째 브라우저의 제목은 모두 샌 것으로 센다.
fn waitAll(host: *Host, wants: []const Want) bool {
    return waitAllWithin(host, wants, wait_ms);
}

fn waitAllWithin(host: *Host, wants: []const Want, ms: u32) bool {
    var got: [8]bool = @splat(false);
    var n: usize = 0;
    const deadline = os.nowMs() + ms;
    while (n < wants.len and os.nowMs() < deadline) {
        const message = (host.next(@intCast(@max(deadline - os.nowMs(), 1))) catch return false) orelse return false;
        count(message);
        for (wants, 0..) |want, i| {
            if (got[i]) continue;
            var ignored: usize = 0;
            if (browsers_check.matchOne(want, message, &ignored)) {
                got[i] = true;
                n += 1;
            }
        }
    }
    return n == wants.len;
}

fn waitFor(host: *Host, want: Want) bool {
    return waitAll(host, &.{want});
}

/// `ms` 동안 알림을 비우며 센다.
fn drain(host: *Host, ms: u32) void {
    const deadline = os.nowMs() + ms;
    while (os.nowMs() < deadline) {
        const message = (host.next(@intCast(@max(deadline - os.nowMs(), 1))) catch return) orelse return;
        count(message);
    }
}

fn title(text: []const u8) browsers_check.Want {
    return .{ .title = .{ .browser = id, .text = text } };
}

fn click(host: *Host, button: protocol.message.MouseButton, point: Point) !void {
    try host.send(.{ .mouse = .{ .browser = id, .kind = .down, .button = button, .point = point, .click_count = 1 } });
    try host.send(.{ .mouse = .{ .browser = id, .kind = .up, .button = button, .point = point, .click_count = 1 } });
}

/// 글자 키 하나: raw_down → char → up(maru 가 수식자 없는 글자를 보내는 순서).
fn typeKey(host: *Host, windows_code: u8, native: u8, ch: u16) !void {
    const key: Key = .{ .browser = id, .kind = .raw_down, .windows_key_code = windows_code, .native_key_code = native, .character = ch, .unmodified_character = ch };
    try host.send(.{ .key = key });
    var char = key;
    char.kind = .char;
    try host.send(.{ .key = char });
    var up = key;
    up.kind = .up;
    try host.send(.{ .key = up });
}

pub fn run(report: Report, host_path: [:0]const u8, profile_arg: [:0]const u8, port: u16) !void {
    var detail_buf: [256]u8 = undefined;
    var u: [256]u8 = undefined;

    var host = try Host.spawn(host_path, profile_arg);
    try browsers_check.handshake(&host);
    try host.send(.{ .create_browser = .{ .browser = id, .size = size, .hidden = false, .url = browsers_check.url(&u, port, "/input") } });
    if (!waitFor(&host, title("input-ready"))) return error.InputPageNotReady;
    // 같은 페이지의 둘째 — 준비 뒤 둘째가 내는 제목은 모두 샌 것으로 센다(`leaked`).
    try host.send(.{ .create_browser = .{ .browser = other, .size = size, .hidden = false, .url = browsers_check.url(&u, port, "/input") } });
    if (!waitFor(&host, .{ .title = .{ .browser = other, .text = "input-ready" } })) return error.InputPageNotReady;
    // 둘째 입력칸에도 포커스를 둔다 — 키·IME 가 새면 `val:` 제목이 난다.
    try host.send(.{ .set_focus = .{ .browser = other, .value = true } });
    try host.send(.{ .mouse = .{ .browser = other, .kind = .down, .point = .{ .x = 20, .y = 20 }, .click_count = 1 } });
    try host.send(.{ .mouse = .{ .browser = other, .kind = .up, .point = .{ .x = 20, .y = 20 }, .click_count = 1 } });
    if (!waitFor(&host, .{ .title = .{ .browser = other, .text = "click:20,20,0,1" } })) return error.InputPageNotReady;
    watching = true;
    // 키 입력은 포커스를 가진 브라우저에만 간다 — maru 는 키 대상이 이 탭이면 포커스를 준다(C5 포커스 주인).
    try host.send(.{ .set_focus = .{ .browser = id, .value = true } });

    try click(&host, .left, .{ .x = 20, .y = 20 });
    report(waitFor(&host, title("click:20,20,0,1")), "input-click", "입력칸 (20,20) 왼쪽 한 번 → click:20,20,0,1");

    const target: Point = .{ .x = 50, .y = 320 };
    try host.send(.{ .mouse = .{ .browser = id, .kind = .down, .point = target, .click_count = 1 } });
    try host.send(.{ .mouse = .{ .browser = id, .kind = .up, .point = target, .click_count = 1 } });
    try host.send(.{ .mouse = .{ .browser = id, .kind = .down, .point = target, .click_count = 2 } });
    try host.send(.{ .mouse = .{ .browser = id, .kind = .up, .point = target, .click_count = 2 } });
    report(waitFor(&host, title("dbl:2")), "input-double-click", "클릭 수 1 → 2 → dblclick detail 2");
    // 입력칸으로 포커스를 되돌린다.
    try click(&host, .left, .{ .x = 20, .y = 20 });
    if (!waitFor(&host, title("click:20,20,0,1"))) return error.RefocusFailed;

    try typeKey(&host, 'A', mac_a, 'a');
    try typeKey(&host, 'B', mac_b, 'b');
    report(waitFor(&host, title("val:ab")), "input-typing", "a·b 를 raw_down → char → up 으로 → val:ab");

    // Ctrl+E — character 는 제어 문자(0x05), unmodified 는 원 글자.
    const chord: Key = .{ .browser = id, .kind = .raw_down, .modifiers = .{ .control = true }, .windows_key_code = 'E', .native_key_code = mac_e, .character = 0x05, .unmodified_character = 'e' };
    try host.send(.{ .key = chord });
    var chord_up = chord;
    chord_up.kind = .up;
    try host.send(.{ .key = chord_up });
    report(waitFor(&host, title("key:e:ctrl:KeyE")), "input-ctrl-chord", "Ctrl+E → key:e:ctrl:KeyE");

    try host.send(.{ .ime_set_composition = .{ .browser = id, .text = "ㅇ", .selection = .{ .start = 1, .end = 1 } } });
    try host.send(.{ .ime_set_composition = .{ .browser = id, .text = "아", .selection = .{ .start = 1, .end = 1 } } });
    try host.send(.{ .ime_set_composition = .{ .browser = id, .text = "안", .selection = .{ .start = 1, .end = 1 } } });
    const composing = waitAll(&host, &.{ title("comp-val:ab안"), .{ .ime_range = id } });
    try host.send(.{ .ime_commit_text = .{ .browser = id, .text = "안" } });
    const committed = waitFor(&host, title("end:안:ab안"));
    report(composing and committed, "input-ime", std.fmt.bufPrint(&detail_buf, "조합 중 comp-val:ab안 + 조합 사각형 {} · 확정 end:안:ab안 {}", .{ composing, committed }) catch "");

    try host.send(.{ .edit_command = .{ .browser = id, .command = .select_all } });
    try host.send(.{ .edit_command = .{ .browser = id, .command = .delete } });
    const emptied = waitFor(&host, title("val:"));
    try host.send(.{ .edit_command = .{ .browser = id, .command = .undo } });
    const restored = waitFor(&host, title("val:ab안"));
    try host.send(.{ .edit_command = .{ .browser = id, .command = .redo } });
    const redone = waitFor(&host, title("val:"));
    try host.send(.{ .edit_command = .{ .browser = id, .command = .undo } });
    const restored_again = waitFor(&host, title("val:ab안"));
    report(emptied and restored and redone and restored_again, "input-edit", std.fmt.bufPrint(&detail_buf, "전체 선택·지우기 → val: {} · 되돌리기 → val:ab안 {} · 다시 하기 → val: {} · 되돌리기 {}", .{ emptied, restored, redone, restored_again }) catch "");

    // 되돌리기 뒤에는 글 전체가 선택돼 있다 — 입력칸 오른쪽 끝을 눌러 캐럿을 끝으로(아니면 조합이 선택을 덮는다).
    try click(&host, .left, .{ .x = 290, .y = 20 });
    if (!waitFor(&host, title("click:290,20,0,1"))) return error.RefocusFailed;
    // 조합 취소: 조합 글이 사라지고 값은 그대로. 선택 범위를 비워 보낸다 — CEF 가 끝 캐럿으로 둔다(실측).
    try host.send(.{ .ime_set_composition = .{ .browser = id, .text = "가" } });
    const cancel_composing = waitFor(&host, title("comp-val:ab안가"));
    try host.send(.{ .ime_cancel_composition = id });
    const cancelled = waitFor(&host, title("end::ab안"));
    report(cancel_composing and cancelled, "input-ime-cancel", std.fmt.bufPrint(&detail_buf, "조합 가(선택 범위 없음) {} · 취소 → end::ab안 {}", .{ cancel_composing, cancelled }) catch "");

    // 조합 마침: 조합 글을 그대로 확정한다.
    try host.send(.{ .ime_set_composition = .{ .browser = id, .text = "나", .selection = .{ .start = 1, .end = 1 } } });
    const finish_composing = waitFor(&host, title("comp-val:ab안나"));
    try host.send(.{ .ime_finish_composing = .{ .browser = id, .value = false } });
    const finished = waitFor(&host, title("end:나:ab안나"));
    // 조합이 없을 때 취소: 전체 선택 → 취소 → 끝 캐럿 → 「!」. 선택이 지워졌으면 「!」 만, 남았으면 「ab안나!」(대조군 실측).
    try host.send(.{ .edit_command = .{ .browser = id, .command = .select_all } });
    try host.send(.{ .ime_cancel_composition = id });
    try click(&host, .left, .{ .x = 290, .y = 20 });
    try typeKey(&host, '1', 18, '!');
    const idle_cancel_deleted = waitFor(&host, title("val:!"));
    report(idle_cancel_deleted, "input-ime-cancel-idle", std.fmt.bufPrint(&detail_buf, "조합 없이 온 취소가 선택을 지운다(Chromium 사실 — maru 가 지키는 이유) {}", .{idle_cancel_deleted}) catch "");

    report(finish_composing and finished, "input-ime-finish", std.fmt.bufPrint(&detail_buf, "조합 나 {} · 마침 → end:나:ab안나 {}", .{ finish_composing, finished }) catch "");

    try host.send(.{ .set_focus = .{ .browser = id, .value = false } });
    report(waitFor(&host, title("blur")), "input-blur", "set_focus(false) → 입력칸 blur");
    try host.send(.{ .set_focus = .{ .browser = id, .value = true } });

    try click(&host, .right, .{ .x = 50, .y = 110 });
    const context = waitFor(&host, title("ctx:50,110"));
    os.sleepMs(1000);
    const menu_windows = windows.ownedBy(host.pid);
    // 메뉴가 떴다면 UI 스레드가 메뉴 루프에 묶여 다음 입력도 안 닿는다 — Esc 대신 다음 판정이 그것까지 본다.
    report(context and menu_windows == 0, "input-right-click", std.fmt.bufPrint(&detail_buf, "우클릭 → ctx:50,110 {} · host 창 {d} 개", .{ context, menu_windows }) catch "");

    try click(&host, .middle, .{ .x = 50, .y = 110 });
    report(waitFor(&host, title("aux:1")), "input-middle-click", "가운데 클릭 → auxclick(button 1)");

    // 문단 왼쪽 끝에서 오른쪽으로 끈다 — move 는 왼쪽 버튼 비트를 싣는다.
    try host.send(.{ .mouse = .{ .browser = id, .kind = .down, .point = .{ .x = 2, .y = 110 }, .click_count = 1 } });
    var x: i32 = 20;
    while (x <= 320) : (x += 30) try host.send(.{ .mouse = .{ .browser = id, .kind = .move, .point = .{ .x = x, .y = 110 }, .modifiers = .{ .left_button = true } } });
    try host.send(.{ .mouse = .{ .browser = id, .kind = .up, .point = .{ .x = 320, .y = 110 }, .click_count = 1 } });
    report(waitFor(&host, title("sel:yes")), "input-drag-select", "(2,110) → (320,110) 끌기 → 선택 5 글자 이상");

    try host.send(.{ .mouse = .{ .browser = id, .kind = .move, .point = .{ .x = 50, .y = 215 } } });
    const hand = waitFor(&host, .{ .cursor = .{ .browser = id, .cursor = .hand } });
    try host.send(.{ .mouse = .{ .browser = id, .kind = .move, .point = .{ .x = 50, .y = 20 } } });
    const ibeam = waitFor(&host, .{ .cursor = .{ .browser = id, .cursor = .ibeam } });
    report(hand and ibeam, "input-cursor", std.fmt.bufPrint(&detail_buf, "링크 위 hand {} · 입력칸 위 ibeam {}", .{ hand, ibeam }) catch "");

    try host.send(.{ .mouse = .{ .browser = id, .kind = .leave, .point = .{ .x = 50, .y = -5 } } });
    report(waitFor(&host, title("leave")), "input-leave", "leave → mouseleave");

    try host.send(.{ .wheel = .{ .browser = id, .point = .{ .x = 300, .y = 300 }, .delta_x = 0, .delta_y = -300 } });
    report(waitFor(&host, title("scroll:down")), "input-wheel", "delta_y -300 → scrollY > 0");

    // 없는 브라우저로 간 입력은 조용히 버린다.
    try host.send(.{ .mouse = .{ .browser = 99, .kind = .move, .point = .{ .x = 1, .y = 1 } } });
    try host.send(.{ .key = .{ .browser = 99, .kind = .raw_down, .windows_key_code = 'A' } });
    try host.send(.{ .edit_command = .{ .browser = 99, .command = .paste } });
    try host.send(.{ .navigate = .{ .browser = id, .url = browsers_check.url(&u, port, "/title?t=after-ghost") } });
    var ghost_failures: usize = 0;
    var alive = false;
    const deadline = os.nowMs() + wait_ms;
    while (!alive and os.nowMs() < deadline) {
        const message = (host.next(@intCast(@max(deadline - os.nowMs(), 1))) catch break) orelse break;
        count(message);
        if (message == .failure and message.failure.browser == 99) ghost_failures += 1;
        if (message == .title_changed and message.title_changed.browser == id and std.mem.eql(u8, message.title_changed.text, "after-ghost")) alive = true;
    }
    report(alive and ghost_failures == 0, "input-ghost", std.fmt.bufPrint(&detail_buf, "없는 브라우저 입력의 실패 알림 {d} · host 계속 답함 {}", .{ ghost_failures, alive }) catch "");
    try specialKeys(report, &host, port, &detail_buf);
    try editKeys(report, &host, port, &detail_buf);

    // 제목은 브라우저마다 조절(50ms)돼 늦게 올 수 있다 — 끝에 한 번 더 비운다.
    drain(&host, 1000);
    report(leaked == 0, "input-routed", std.fmt.bufPrint(&detail_buf, "준비 뒤 둘째 브라우저가 낸 제목 {d}", .{leaked}) catch "");

    try host.send(.shutdown);
    while (host.next(wait_ms) catch null) |_| {}
    _ = host.wait(wait_ms);
    try eventTimes(report, host_path, profile_arg, port, &detail_buf);
}

/// W4c 특수 키 규칙. 브라우저 3·4 에서 따로 잰다(둘째 브라우저 새는 판정과 섞이지 않게 `other` 가 아닌 id).
fn specialKeys(report: Report, host: *Host, port: u16, detail_buf: []u8) !void {
    var u: [256]u8 = undefined;
    const t_id: protocol.message.BrowserId = 3;
    try host.send(.{ .create_browser = .{ .browser = t_id, .size = size, .hidden = false, .url = browsers_check.url(&u, port, "/keys?t") } });
    if (!waitFor(host, .{ .title = .{ .browser = t_id, .text = "keys-ready" } })) return error.KeysPageNotReady;
    try host.send(.{ .set_focus = .{ .browser = t_id, .value = true } });
    const t_focus = try focusWhenReady(host, t_id, .{ .x = 150, .y = 50 }, "focus=t val= caret=0");
    if (t_focus.moves == 0) return notReady(report, host, t_id, "t", detail_buf);
    try typeOn(host, t_id, 0, 'a');
    try typeOn(host, t_id, 11, 'b');
    try typeOn(host, t_id, 8, 'c');
    const typed = waitFor(host, .{ .title = .{ .browser = t_id, .text = "focus=t val=abc caret=3" } });
    try rawOn(host, t_id, 51, 0x7f, false); // Backspace
    const deleted = waitFor(host, .{ .title = .{ .browser = t_id, .text = "focus=t val=ab caret=2" } });
    try rawOn(host, t_id, 123, 0xF702, false); // ←
    const moved = waitFor(host, .{ .title = .{ .browser = t_id, .text = "focus=t val=ab caret=1" } });
    // Enter 를 raw_down 만으로 한 번, raw_down + char '\r' 로 한 번 — 줄바꿈이 **하나**면 raw_down 만으로는 안 들어간 것이다
    // (같은 제목은 조절돼 다시 안 오므로 첫 Enter 뒤 상태를 따로 기다리지 않는다).
    try rawOn(host, t_id, 36, 13, false);
    try rawOn(host, t_id, 36, 13, true);
    const newline = waitFor(host, .{ .title = .{ .browser = t_id, .text = "focus=t val=aNLb caret=2" } });
    try host.send(.{ .destroy_browser = t_id });

    const j_id: protocol.message.BrowserId = 4;
    try host.send(.{ .create_browser = .{ .browser = j_id, .size = size, .hidden = false, .url = browsers_check.url(&u, port, "/keys?j") } });
    if (!waitFor(host, .{ .title = .{ .browser = j_id, .text = "keys-ready" } })) return error.KeysPageNotReady;
    try host.send(.{ .set_focus = .{ .browser = j_id, .value = true } });
    const j_focus = try focusWhenReady(host, j_id, .{ .x = 150, .y = 135 }, "focus=j val= caret=0");
    if (j_focus.moves == 0) return notReady(report, host, j_id, "j", detail_buf);
    try rawOn(host, j_id, 48, 9, false); // Tab — raw_down 만으로 다음 칸
    const tabbed = waitFor(host, .{ .title = .{ .browser = j_id, .text = "focus=k val= caret=0" } });
    try host.send(.{ .destroy_browser = j_id });
    report(t_focus.focused and j_focus.focused and typed and deleted and moved and newline and tabbed, "input-special-keys", std.fmt.bufPrint(detail_buf, "입력 준비(ibeam 이 온 250 ms 창) t {d}·j {d} · 첫 클릭 초점 t {}·j {} · 타이핑 {} · Backspace raw {} · ← raw {} · Enter 두 번(raw 만·raw+char) 뒤 줄바꿈 하나 {} · Tab raw 초점 이동 {}", .{ t_focus.moves, j_focus.moves, t_focus.focused, j_focus.focused, typed, deleted, moved, newline, tabbed }) catch "");
}

/// macOS 편집 키(`protocol.edit_keys`) — sidecar 가 명령을 실어 넣는 길이 이 CEF 에서 그대로인가. ⌘← 는 칸 안이면(커서가 이미 처음이어도)
/// 칸이 쓰고 `history_key` 가 오지 않으며, 칸 밖이면 온다. 에이전트의 press 와 같은 모양(키코드 없음)은 칸 밖에서도 오지 않는다 — 사용자 탭을
/// 뒤로 보내지 않는다.
fn editKeys(report: Report, host: *Host, port: u16, detail_buf: []u8) !void {
    var u: [256]u8 = undefined;
    const b: protocol.message.BrowserId = 5;
    try host.send(.{ .create_browser = .{ .browser = b, .size = size, .hidden = false, .url = browsers_check.url(&u, port, "/keys?t") } });
    if (!waitFor(host, .{ .title = .{ .browser = b, .text = "keys-ready" } })) return error.KeysPageNotReady;
    try host.send(.{ .set_focus = .{ .browser = b, .value = true } });
    const focus = try focusWhenReady(host, b, .{ .x = 150, .y = 50 }, "focus=t val= caret=0");
    try typeOn(host, b, 0, 'a');
    try typeOn(host, b, 11, 'b');
    const typed = waitFor(host, .{ .title = .{ .browser = b, .text = "focus=t val=ab caret=2" } });
    var seen: Unused = .{};
    try chordOn(host, b, 123, 0xF702, .{ .command = true });
    const line_start = seen.untilTitle(host, b, "focus=t val=ab caret=0");
    try chordOn(host, b, 123, 0xF702, .{ .command = true });
    seen.pump(host, b, 700);
    const in_field = seen.back + seen.forward;
    try chordOn(host, b, mac_e, 0x05, .{ .control = true });
    const line_end = seen.untilTitle(host, b, "focus=t val=ab caret=2");
    try chordOn(host, b, 51, 0x7f, .{ .command = true });
    const erased = seen.untilTitle(host, b, "focus=t val= caret=0");
    report(focus.focused and typed and line_start and line_end and erased and in_field == 0, "input-edit-keys", std.fmt.bufPrint(detail_buf, "초점 {} · 타이핑 {} · ⌘← 줄 처음 {} · 처음에서 또 ⌘← 에 안 쓴 키 {d} · ⌃E 끝 {} · ⌘⌫ 비움 {}", .{ focus.focused, typed, line_start, in_field, line_end, erased }) catch "");

    // 칸 밖(빈 자리)을 눌러 초점을 뺀다.
    try host.send(.{ .mouse = .{ .browser = b, .kind = .down, .point = .{ .x = 500, .y = 350 }, .click_count = 1 } });
    try host.send(.{ .mouse = .{ .browser = b, .kind = .up, .point = .{ .x = 500, .y = 350 }, .click_count = 1 } });
    seen.pump(host, b, 300);
    seen = .{};
    const agent = "{\"type\":\"rawKeyDown\",\"key\":\"ArrowLeft\",\"code\":\"ArrowLeft\",\"windowsVirtualKeyCode\":37,\"modifiers\":4,\"commands\":[\"moveToBeginningOfLine\"]}";
    try host.send(.{ .devtools_call = .{ .browser = b, .call = 1, .method = "Input.dispatchKeyEvent", .params_size = agent.len } });
    try host.send(.{ .devtools_call_data = .{ .browser = b, .call = 1, .bytes = agent } });
    seen.pump(host, b, 700);
    const from_agent = seen.back + seen.forward;
    try chordOn(host, b, 123, 0xF702, .{ .command = true });
    try chordOn(host, b, 124, 0xF703, .{ .command = true });
    try chordOn(host, b, 123, 0xF702, .{ .command = true, .shift = true });
    try chordOn(host, b, 126, 0xF700, .{ .command = true });
    seen.pump(host, b, 1000);
    try host.send(.{ .destroy_browser = b });
    report(from_agent == 0 and seen.back == 1 and seen.forward == 1, "input-history-key", std.fmt.bufPrint(detail_buf, "칸 밖: 에이전트 모양 {d} · ⌘←·⌘→·⌘⇧←·⌘↑ 뒤 뒤로 {d}·앞으로 {d}(각 1)", .{ from_agent, seen.back, seen.forward }) catch "");
}

/// 넣은 입력의 시각(`event_time.zig`). `/softnav` 는 누름·키·휠마다 `pushState` 하고 화면을 다시 그린 뒤 「sn <차례> <종류> now」 를 제목으로 낸다 —
/// 시각이 지금에서 0.5 초 넘게 어긋나면 「now」 대신 어긋난 ms 다. host 는 따로 띄운다 — AppKit 이 낡은 이벤트를 쥔 채여야 마우스 쪽도 드러난다.
fn eventTimes(report: Report, host_path: [:0]const u8, profile_arg: [:0]const u8, port: u16, detail_buf: []u8) !void {
    var u: [256]u8 = undefined;
    var stale_host = try Host.spawnWith(host_path, profile_arg, null, &.{"MARU_WEB_TEST_STALE_EVENT=1"});
    const host = &stale_host;
    try browsers_check.handshake(host);
    const b: protocol.message.BrowserId = 1;
    try host.send(.{ .create_browser = .{ .browser = b, .size = size, .hidden = false, .url = browsers_check.url(&u, port, "/softnav") } });
    if (!waitFor(host, .{ .title = .{ .browser = b, .text = "sn-ready" } })) return error.SoftNavPageNotReady;
    try host.send(.{ .set_focus = .{ .browser = b, .value = true } });
    const point: Point = .{ .x = 100, .y = 30 };
    var seen: SoftNav = .{};
    for (0..2) |_| {
        try host.send(.{ .mouse = .{ .browser = b, .kind = .down, .point = point, .click_count = 1 } });
        try host.send(.{ .mouse = .{ .browser = b, .kind = .up, .point = point, .click_count = 1 } });
        seen.step(host, b);
    }
    try typeOn(host, b, 0, 'a');
    seen.step(host, b);
    try host.send(.{ .wheel = .{ .browser = b, .point = point, .delta_x = 0, .delta_y = -40 } });
    seen.step(host, b);
    try host.send(.shutdown);
    while (host.next(wait_ms) catch null) |_| {}
    _ = host.wait(wait_ms);
    const wants = [_][]const u8{ "sn 1 click now", "sn 2 click now", "sn 3 keydown now", "sn 4 wheel now" };
    var ok = !seen.gone and seen.count == wants.len;
    for (wants, 0..) |want, i| ok = ok and std.mem.eql(u8, seen.at(i), want);
    report(ok, "input-time", std.fmt.bufPrint(detail_buf, "누름 「{s}」 · 누름 「{s}」 · 키 「{s}」 · 휠 「{s}」 · 렌더러 죽음 {}", .{ seen.at(0), seen.at(1), seen.at(2), seen.at(3), seen.gone }) catch "");
}

/// `/softnav` 의 제목을 입력마다 하나씩 읽는다 — 렌더러가 죽으면 거기서 멈춘다.
const SoftNav = struct {
    gone: bool = false,
    count: u8 = 0,
    buf: [4][32]u8 = undefined,
    len: [4]usize = @splat(0),

    fn step(self: *SoftNav, host: *Host, browser: protocol.message.BrowserId) void {
        const deadline = os.nowMs() + wait_ms;
        while (!self.gone and os.nowMs() < deadline) {
            const m = (host.next(50) catch null) orelse continue;
            count(m);
            if (m == .renderer_gone and m.renderer_gone.browser == browser) self.gone = true;
            if (m != .title_changed or m.title_changed.browser != browser or !std.mem.startsWith(u8, m.title_changed.text, "sn ")) continue;
            const i = self.count;
            self.len[i] = @min(m.title_changed.text.len, self.buf[i].len);
            @memcpy(self.buf[i][0..self.len[i]], m.title_changed.text[0..self.len[i]]);
            self.count += 1;
            return;
        }
    }
    fn at(self: *const SoftNav, i: usize) []const u8 {
        return self.buf[i][0..self.len[i]];
    }
};

/// 안 쓴 ⌘←·⌘→ 를 세며 읽는다.
const Unused = struct {
    back: u32 = 0,
    forward: u32 = 0,

    fn note(self: *Unused, m: Message, browser: protocol.message.BrowserId) void {
        count(m);
        if (m != .history_key or m.history_key.browser != browser) return;
        if (m.history_key.value) self.forward += 1 else self.back += 1;
    }
    fn pump(self: *Unused, host: *Host, browser: protocol.message.BrowserId, ms: u32) void {
        const deadline = os.nowMs() + ms;
        while (os.nowMs() < deadline) self.note((host.next(20) catch null) orelse continue, browser);
    }
    fn untilTitle(self: *Unused, host: *Host, browser: protocol.message.BrowserId, text: []const u8) bool {
        const deadline = os.nowMs() + wait_ms;
        while (os.nowMs() < deadline) {
            const m = (host.next(50) catch null) orelse continue;
            self.note(m, browser);
            if (m == .title_changed and m.title_changed.browser == browser and std.mem.eql(u8, m.title_changed.text, text)) return true;
        }
        return false;
    }
};

fn chordOn(host: *Host, browser: protocol.message.BrowserId, native: u8, ch: u16, modifiers: Modifiers) !void {
    const k: Key = .{ .browser = browser, .kind = .raw_down, .modifiers = modifiers, .native_key_code = native, .character = ch, .unmodified_character = ch };
    try host.send(.{ .key = k });
    var up = k;
    up.kind = .up;
    try host.send(.{ .key = up });
}

/// 칸 위 포인터에 ibeam 이 끝내 오지 않았다 — 클릭을 보내지 않았으니 「첫 클릭」이 아니라 「준비 안 됨」으로 알리고, 키 판정마다
/// 기한을 다 기다리지 않게 바로 끝낸다(W7b 10 차 — 전에는 「첫 클릭 초점 false」로 85 초 뒤에 엉뚱한 이유를 댔다).
fn notReady(report: Report, host: *Host, browser: protocol.message.BrowserId, field: []const u8, detail_buf: []u8) !void {
    try host.send(.{ .destroy_browser = browser });
    report(false, "input-special-keys", std.fmt.bufPrint(detail_buf, "{s} 칸 입력 준비 안 됨 — 칸 위 포인터에 ibeam 커서가 5 초 동안 오지 않아 누르지 않았다", .{field}) catch "");
}

/// 칸이 입력을 받을 준비가 된 뒤 한 번만 누른다 — 준비는 「칸 위로 옮긴 포인터에 ibeam 커서가 돌아옴」(브라우저가 그 자리를
/// 맞힘 판정했다는 증거)으로 본다. `keys-ready`(두 번의 rAF)는 그보다 이를 수 있다: x86_64 설치물을 Rosetta 로 돌리면 준비 직후
/// 0 ms 의 클릭은 페이지에 닿지 않았고(`mousedown` 도 6 초 동안 없음) t 칸에서 50 ms 뒤면 닿았다 — 불러오기 시작부터 준비까지
/// `/keys` 110~118 ms, `/input` 140~153 ms 였고 `/input` 의 즉시 클릭은 닿았다(입력은 시작에서 110~140 ms 사이부터 받는 듯 —
/// 가설, W7b 7~10 차 실측). 다시 누르지 않는다 — 다시 누름은 「새
/// 브라우저의 첫 클릭이 사라지는」 퇴행을 가렸다(8 차). 몇 번째 250 ms 창에서 ibeam 이 왔는지(0 = 안 옴 — host 는 커서가 바뀔
/// 때만 알리므로 늦게 온 첫 이동의 ibeam 도 뒤 창에서 셀 수 있다)와 첫 클릭의 초점을 돌려준다. 첫 **이벤트** 자체가 사라지는
/// 퇴행은 준비 기다림이 덮는다(의도 — 사람은 누르기 전에 포인터를 옮긴다), 클릭만 사라지는 퇴행은 숨지 않는다.
const FocusResult = struct { moves: u8, focused: bool };

fn focusWhenReady(host: *Host, browser: protocol.message.BrowserId, point: Point, focus_title: []const u8) !FocusResult {
    var moves: u8 = 1;
    while (moves <= 20) : (moves += 1) {
        try host.send(.{ .mouse = .{ .browser = browser, .kind = .move, .point = point } });
        if (waitAllWithin(host, &.{.{ .cursor = .{ .browser = browser, .cursor = .ibeam } }}, 250)) break;
    } else return .{ .moves = 0, .focused = false };
    try host.send(.{ .mouse = .{ .browser = browser, .kind = .down, .point = point, .click_count = 1 } });
    try host.send(.{ .mouse = .{ .browser = browser, .kind = .up, .point = point, .click_count = 1 } });
    return .{ .moves = moves, .focused = waitFor(host, .{ .title = .{ .browser = browser, .text = focus_title } }) };
}

fn typeOn(host: *Host, browser: protocol.message.BrowserId, native: u8, ch: u16) !void {
    const k: Key = .{ .browser = browser, .kind = .raw_down, .native_key_code = native, .character = ch, .unmodified_character = ch };
    try host.send(.{ .key = k });
    var c = k;
    c.kind = .char;
    try host.send(.{ .key = c });
    var up = k;
    up.kind = .up;
    try host.send(.{ .key = up });
}

fn rawOn(host: *Host, browser: protocol.message.BrowserId, native: u8, ch: u16, with_char: bool) !void {
    const k: Key = .{ .browser = browser, .kind = .raw_down, .native_key_code = native, .character = ch, .unmodified_character = ch };
    try host.send(.{ .key = k });
    if (with_char) {
        var c = k;
        c.kind = .char;
        try host.send(.{ .key = c });
    }
    var up = k;
    up.kind = .up;
    try host.send(.{ .key = up });
}
