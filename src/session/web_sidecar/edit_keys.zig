//! 사람이 Chromium 탭에서 누른 macOS 편집 키(⌃A·⌃E·⌃K…, ⌘←·⌘⌫…)의 규칙. CEF 의 키 이벤트에는 편집 명령 칸이 없어 이 키들이 페이지에
//! keydown 만 주고 아무 일도 하지 않았다(실측 2026-12-23). Chrome 은 키를 해석해 얻은 편집 명령을 그 keydown 에 실어 보내고, 렌더러는
//! 페이지가 keydown 을 막지 않았고 초점이 글을 쓰는 칸일 때만 명령을 돈다. sidecar 가 같은 keydown 을 DevTools `Input.dispatchKeyEvent`
//! 로 명령과 함께 넣어 그대로 만든다. maru 는 예전처럼 `key` 만 보낸다 — 그래야 사람이 탭을 쓴 것으로 세고(`human_use`), 에이전트의
//! DevTools 자리와 다투지 않는다.
//!
//! ⌘←·⌘→ 는 페이지와 칸이 쓰지 않았을 때만 뒤로·앞으로다(Chrome 과 같다) — CEF 가 안 쓴 키를 돌려주면(`on_key_event`) `historyKey` 가 가른다.
//! CEF 를 모르는 순수 규칙이라 여기 두고 Linux 에서도 시험한다.

const std = @import("std");
const message = @import("message.zig");

const Key = message.Key;

/// macOS 가상 키코드(kVK_*).
const vk_left = 123;
const vk_right = 124;
const vk_down = 125;
const vk_up = 126;
const vk_delete = 51;

const Command = struct { plain: []const u8, shifted: ?[]const u8 = null };

/// `StandardKeyBinding.dict` 의 ⌃ 글자 항목. 이름은 Chrome 이 셀렉터를 Blink 명령으로 바꾸는 규칙(콜론을 빼고 `pageDown:` 은
/// `MovePageDown`)을 따른다. ⇧ 칸이 없으면(⌃⇧D 등) macOS 도 명령이 없다. ⌃L(Blink 명령이 없다)·⌃O(Chrome 은 insert 로 시작하는 명령을
/// 버린다)는 싣지 않는다.
fn controlCommand(letter: u8) ?Command {
    return switch (letter) {
        'a' => .{ .plain = "moveToBeginningOfParagraph", .shifted = "moveToBeginningOfParagraphAndModifySelection" },
        'b' => .{ .plain = "moveBackward", .shifted = "moveBackwardAndModifySelection" },
        'd' => .{ .plain = "deleteForward" },
        'e' => .{ .plain = "moveToEndOfParagraph", .shifted = "moveToEndOfParagraphAndModifySelection" },
        'f' => .{ .plain = "moveForward", .shifted = "moveForwardAndModifySelection" },
        'h' => .{ .plain = "deleteBackward" },
        'k' => .{ .plain = "deleteToEndOfParagraph" },
        'n' => .{ .plain = "moveDown", .shifted = "moveDownAndModifySelection" },
        'p' => .{ .plain = "moveUp", .shifted = "moveUpAndModifySelection" },
        't' => .{ .plain = "transpose" },
        'v' => .{ .plain = "movePageDown", .shifted = "movePageDownAndModifySelection" },
        'y' => .{ .plain = "yank" },
        else => null,
    };
}

/// ⌘ 와 화살표·⌫(⇧ 는 선택 넓히기).
fn commandCommand(native: u8) ?Command {
    return switch (native) {
        vk_left => .{ .plain = "moveToBeginningOfLine", .shifted = "moveToBeginningOfLineAndModifySelection" },
        vk_right => .{ .plain = "moveToEndOfLine", .shifted = "moveToEndOfLineAndModifySelection" },
        vk_up => .{ .plain = "moveToBeginningOfDocument", .shifted = "moveToBeginningOfDocumentAndModifySelection" },
        vk_down => .{ .plain = "moveToEndOfDocument", .shifted = "moveToEndOfDocumentAndModifySelection" },
        vk_delete => .{ .plain = "deleteToBeginningOfLine" },
        else => null,
    };
}

/// US 배열에서 그 물리 자리의 영문자 — 한글 입력 모드의 ⌃ 조합은 글자가 자모라 자리로 읽는다(터미널 단축키와 같은 규칙).
fn letterAtKeyCode(code: u8) ?u8 {
    const row = "asdfhgzxcv\x00bqweryt"; // kVK_ANSI_A(0) … kVK_ANSI_T(17), 10 은 ISO 자리
    if (code < row.len) return if (row[code] == 0) null else row[code];
    return switch (code) {
        31 => 'o',
        32 => 'u',
        34 => 'i',
        35 => 'p',
        37 => 'l',
        38 => 'j',
        40 => 'k',
        45 => 'n',
        46 => 'm',
        else => null,
    };
}

/// 글자가 아닌 키(Return·Tab·Space·⌫·Esc·Enter·⌦) — ⌃⌫ 의 0x08 같은 제어 문자를 ⌃H 로 읽지 않게.
fn namedKeyCode(code: u8) bool {
    return switch (code) {
        36, 48, 49, 51, 53, 76, 117 => true,
        else => false,
    };
}

fn controlLetter(k: Key) ?u8 {
    if (namedKeyCode(k.native_key_code)) return null;
    if (k.character >= 1 and k.character <= 26) return @intCast('a' + k.character - 1);
    if (k.unmodified_character < 0x80 and std.ascii.isAlphabetic(@intCast(k.unmodified_character))) return std.ascii.toLower(@intCast(k.unmodified_character));
    return letterAtKeyCode(k.native_key_code);
}

/// 그 누름에 실을 편집 명령(없으면 null). ⌃ 만 또는 ⌃⇧, ⌘ 만 또는 ⌘⇧ 일 때뿐이다 — 다른 수식키가 섞이면 macOS 도 다른 키다.
pub fn commandOf(k: Key) ?[]const u8 {
    if (k.kind != .raw_down or k.modifiers.alt or k.modifiers.control == k.modifiers.command) return null;
    const found = (if (k.modifiers.control) controlCommand(controlLetter(k) orelse return null) else commandCommand(k.native_key_code)) orelse return null;
    return if (k.modifiers.shift) found.shifted else found.plain;
}

/// `dispatchMessage` 가 넘지 않는 크기(가장 긴 명령 이름으로 시험한다).
pub const max_message_bytes = 320;

/// 편집 명령을 가진 누름이면 그것을 넣을 DevTools 메시지 전체(`buf` 안). 아니면 null — 부른 쪽이 CEF 키로 넣는다. `key`·`code`·keyCode 는
/// Chrome 과 같다(⌃ 는 영문 소문자 key — ⇧ 면 대문자, code 는 물리 자리). `nativeVirtualKeyCode` 는 안 쓴 키가 돌아올 때 사람 키를
/// 가르는 표지이기도 하다(에이전트의 press 는 싣지 않는다).
pub fn dispatchMessage(buf: *[max_message_bytes]u8, id: i32, k: Key) ?[]const u8 {
    const command = commandOf(k) orelse return null;
    var key_buf: [1]u8 = undefined;
    var code_buf: [4]u8 = "Key?".*;
    var name: []const u8 = undefined;
    var code: []const u8 = undefined;
    var vk: u8 = undefined;
    if (k.modifiers.control) {
        const letter = controlLetter(k).?;
        vk = std.ascii.toUpper(letter);
        key_buf[0] = if (k.modifiers.shift) vk else letter;
        name = &key_buf;
        code = if (letterAtKeyCode(k.native_key_code)) |at| blk: {
            code_buf[3] = std.ascii.toUpper(at);
            break :blk &code_buf;
        } else "";
    } else {
        name, vk = switch (k.native_key_code) {
            vk_left => .{ "ArrowLeft", 37 },
            vk_right => .{ "ArrowRight", 39 },
            vk_up => .{ "ArrowUp", 38 },
            vk_down => .{ "ArrowDown", 40 },
            else => .{ "Backspace", 8 },
        };
        code = name;
    }
    const modifiers: u8 = (if (k.modifiers.control) @as(u8, 2) else 4) | (if (k.modifiers.shift) @as(u8, 8) else 0);
    return std.fmt.bufPrint(buf, "{{\"id\":{d},\"method\":\"Input.dispatchKeyEvent\",\"params\":{{\"type\":\"rawKeyDown\",\"key\":\"{s}\",\"code\":\"{s}\",\"windowsVirtualKeyCode\":{d},\"nativeVirtualKeyCode\":{d},\"modifiers\":{d},\"autoRepeat\":{},\"commands\":[\"{s}\"]}}}}", .{ id, name, code, vk, k.native_key_code, modifiers, k.modifiers.is_repeat, command }) catch null;
}

pub const HistoryDirection = enum { back, forward };

/// 페이지도 칸도 쓰지 않고 돌아온 누름이 뒤로·앞으로인가 — ⌘←·⌘→ 만. `editable` 은 CEF 가 알린 「초점이 글을 쓰는 칸」: 명령을 싣지 못하고
/// CEF 키로 넣은 누름은 칸 안에서도 안 쓴 키로 돌아온다 — 그때 뒤로 가면 쓰던 글을 잃는다.
pub fn historyKey(modifiers: message.Modifiers, native_key_code: i32, editable: bool) ?HistoryDirection {
    if (editable or !modifiers.command or modifiers.control or modifiers.alt or modifiers.shift) return null;
    return switch (native_key_code) {
        vk_left => .back,
        vk_right => .forward,
        else => null,
    };
}

fn ctrl(native: u8, character: u16, unmodified: u16) Key {
    return .{ .browser = 1, .kind = .raw_down, .modifiers = .{ .control = true }, .native_key_code = native, .character = character, .unmodified_character = unmodified };
}

fn cmd(native: u8, shift: bool) Key {
    return .{ .browser = 1, .kind = .raw_down, .modifiers = .{ .command = true, .shift = shift, .key_pad = true }, .native_key_code = native, .character = 0xF702, .unmodified_character = 0xF702 };
}

test "macOS editing keys carry their Blink command: control letters by character, then by key position" {
    // 이름이 하나라도 틀리면 Chromium 이 그 키를 조용히 버린다 — 표를 하나씩 못박는다.
    const table = [_]struct { u8, u16, []const u8, ?[]const u8 }{
        .{ 0, 0x01, "moveToBeginningOfParagraph", "moveToBeginningOfParagraphAndModifySelection" },
        .{ 11, 0x02, "moveBackward", "moveBackwardAndModifySelection" },
        .{ 2, 0x04, "deleteForward", null },
        .{ 14, 0x05, "moveToEndOfParagraph", "moveToEndOfParagraphAndModifySelection" },
        .{ 3, 0x06, "moveForward", "moveForwardAndModifySelection" },
        .{ 4, 0x08, "deleteBackward", null },
        .{ 40, 0x0B, "deleteToEndOfParagraph", null },
        .{ 45, 0x0E, "moveDown", "moveDownAndModifySelection" },
        .{ 35, 0x10, "moveUp", "moveUpAndModifySelection" },
        .{ 17, 0x14, "transpose", null },
        .{ 9, 0x16, "movePageDown", "movePageDownAndModifySelection" },
        .{ 16, 0x19, "yank", null },
    };
    for (table) |e| {
        var k = ctrl(e[0], e[1], e[1] + 0x60);
        try std.testing.expectEqualStrings(e[2], commandOf(k).?);
        // 한글 입력 모드(자모) — 물리 자리로 읽는다.
        try std.testing.expectEqualStrings(e[2], commandOf(ctrl(e[0], 0x3141, 0x3141)).?);
        k.modifiers.shift = true;
        if (e[3]) |s| try std.testing.expectEqualStrings(s, commandOf(k).?) else try std.testing.expect(commandOf(k) == null);
    }
    const arrows = [_]struct { u8, []const u8, ?[]const u8 }{
        .{ 123, "moveToBeginningOfLine", "moveToBeginningOfLineAndModifySelection" },
        .{ 124, "moveToEndOfLine", "moveToEndOfLineAndModifySelection" },
        .{ 126, "moveToBeginningOfDocument", "moveToBeginningOfDocumentAndModifySelection" },
        .{ 125, "moveToEndOfDocument", "moveToEndOfDocumentAndModifySelection" },
        .{ 51, "deleteToBeginningOfLine", null },
    };
    for (arrows) |e| {
        try std.testing.expectEqualStrings(e[1], commandOf(cmd(e[0], false)).?);
        if (e[2]) |s| try std.testing.expectEqualStrings(s, commandOf(cmd(e[0], true)).?) else try std.testing.expect(commandOf(cmd(e[0], true)) == null);
    }
    // 물리 자리 표가 26 글자를 하나씩 낸다.
    var seen: [26]u8 = @splat(0);
    for (0..128) |code| if (letterAtKeyCode(@intCast(code))) |l| {
        seen[l - 'a'] += 1;
    };
    for (seen) |n| try std.testing.expectEqual(@as(u8, 1), n);
}

test "macOS editing keys: other keys, key-ups and mixed modifiers carry no command" {
    var k = ctrl(0, 0x01, 'a');
    k.kind = .up;
    try std.testing.expect(commandOf(k) == null);
    k.kind = .char;
    try std.testing.expect(commandOf(k) == null);
    k = ctrl(0, 0x01, 'a');
    k.modifiers.alt = true;
    try std.testing.expect(commandOf(k) == null);
    k = ctrl(0, 0x01, 'a');
    k.modifiers.command = true;
    try std.testing.expect(commandOf(k) == null);
    k = ctrl(0, 'a', 'a');
    k.modifiers = .{};
    try std.testing.expect(commandOf(k) == null);
    for ([_]Key{ ctrl(8, 0x03, 'c'), ctrl(37, 0x0C, 'l'), ctrl(31, 0x0F, 'o'), ctrl(51, 0x08, 0x7F), ctrl(48, 0x09, 0x09), ctrl(36, 0x0D, 0x0D), ctrl(123, 0xF702, 0xF702) }) |other| try std.testing.expect(commandOf(other) == null);
    // ⌘ 글자(⌘A·⌘V …)는 편집 명령 메시지·앱 단축키의 길이다.
    for ([_]u8{ 0, 8, 9, 15, 117, 36, 115 }) |native| try std.testing.expect(commandOf(cmd(native, false)) == null);
}

test "macOS editing keys: the DevTools message matches Chrome's keydown and always fits" {
    var buf: [max_message_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("{\"id\":7,\"method\":\"Input.dispatchKeyEvent\",\"params\":{\"type\":\"rawKeyDown\",\"key\":\"a\",\"code\":\"KeyA\",\"windowsVirtualKeyCode\":65,\"nativeVirtualKeyCode\":0,\"modifiers\":2,\"autoRepeat\":false,\"commands\":[\"moveToBeginningOfParagraph\"]}}", dispatchMessage(&buf, 7, ctrl(0, 0x01, 'a')).?);
    var held = ctrl(14, 0x05, 'E');
    held.modifiers.shift = true;
    held.modifiers.is_repeat = true;
    try std.testing.expectEqualStrings("{\"id\":7,\"method\":\"Input.dispatchKeyEvent\",\"params\":{\"type\":\"rawKeyDown\",\"key\":\"E\",\"code\":\"KeyE\",\"windowsVirtualKeyCode\":69,\"nativeVirtualKeyCode\":14,\"modifiers\":10,\"autoRepeat\":true,\"commands\":[\"moveToEndOfParagraphAndModifySelection\"]}}", dispatchMessage(&buf, 7, held).?);
    try std.testing.expectEqualStrings("{\"id\":7,\"method\":\"Input.dispatchKeyEvent\",\"params\":{\"type\":\"rawKeyDown\",\"key\":\"ArrowLeft\",\"code\":\"ArrowLeft\",\"windowsVirtualKeyCode\":37,\"nativeVirtualKeyCode\":123,\"modifiers\":4,\"autoRepeat\":false,\"commands\":[\"moveToBeginningOfLine\"]}}", dispatchMessage(&buf, 7, cmd(123, false)).?);
    // 명령이 있으면 어떤 키·번호에서도 자리가 모자라지 않는다(모자라면 명령 없이 나가 조용히 옛 동작이 된다).
    for (0..128) |code| for ([_]bool{ false, true }) |shift| for ([_]bool{ false, true }) |control| {
        var k = if (control) ctrl(@intCast(code), 0x3141, 0x3141) else cmd(@intCast(code), shift);
        k.modifiers.shift = shift;
        const got = dispatchMessage(&buf, std.math.maxInt(i32), k);
        try std.testing.expectEqual(commandOf(k) != null, got != null);
        if (got) |json| try std.testing.expect(try std.json.validate(std.testing.allocator, json));
    };
}

test "an unused Cmd+Left/Right goes back or forward — never from an editable field or with other modifiers" {
    try std.testing.expectEqual(HistoryDirection.back, historyKey(.{ .command = true }, 123, false).?);
    try std.testing.expectEqual(HistoryDirection.forward, historyKey(.{ .command = true, .caps_lock = true, .key_pad = true, .is_repeat = true }, 124, false).?);
    try std.testing.expect(historyKey(.{ .command = true }, 123, true) == null);
    try std.testing.expect(historyKey(.{}, 123, false) == null);
    try std.testing.expect(historyKey(.{ .command = true, .shift = true }, 123, false) == null);
    try std.testing.expect(historyKey(.{ .command = true, .alt = true }, 123, false) == null);
    try std.testing.expect(historyKey(.{ .command = true, .control = true }, 123, false) == null);
    // 에이전트의 press 는 키코드를 싣지 않는다(0) — 사용자 탭을 뒤로 보내지 않는다. ⌘↑ 는 이동이 아니다.
    try std.testing.expect(historyKey(.{ .command = true }, 0, false) == null);
    try std.testing.expect(historyKey(.{ .command = true }, 126, false) == null);
}
