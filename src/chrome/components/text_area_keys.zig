//! 여러 줄 입력의 **키 규칙** — 소스 컨트롤의 커밋 상자와 「새 작업」 글 칸이 함께 쓴다(docs/text-field-editor.md §12).
//! 편집 상태는 `text_field.TextField`, 접기와 위아래 이동은 `text_area` 의 것이고 여기는 「어느 키가 무엇인가」만 든다. Enter·Esc·Tab 은
//! 두 입력칸의 뜻이 달라 받지 않는다(`ignored`). 조합 중인 글자는 부르기 전에 확정돼 있어야 한다.
const std = @import("std");
const input = @import("../input.zig");
const text_area = @import("text_area.zig");
const TextField = @import("text_field.zig").TextField;

/// 오프셋만으로는 모르는 커서의 두 사실.
pub const Cursor = struct {
    /// 접힌 자리에서 앞 행의 끝에 붙어 있다(`text_area.lineOf`).
    upstream: bool = false,
    /// ↑↓ 를 잇는 동안 지키는 열 — 짧은 줄을 지나도 원래 열로 돌아온다.
    goal_col: ?u32 = null,
};

pub const Result = enum {
    /// 이 입력칸의 키가 아니다 — 호출자가 다른 뜻을 찾는다.
    ignored,
    /// 먹었지만 바뀐 것이 없다.
    handled,
    moved,
    edited,
    /// ⌘X — 클립보드는 호출자의 것이라 선택을 담고 지우는 일을 맡긴다.
    cut,
};

/// `w` 는 지금 글(`field.text`)을 접은 것이다. 글이 바뀌면(`edited`) 호출자가 다시 접는다.
pub fn handle(allocator: std.mem.Allocator, field: *TextField, cursor: *Cursor, k: input.InputEvent.KeyEvent, w: text_area.Wrapped) Result {
    const separators = text_area.word_separators;
    const extend = k.mods.shift;
    const goal = cursor.goal_col;
    const row = text_area.lineOf(w, field.caret, cursor.upstream);
    switch (k.key) {
        .left, .right, .up, .down, .backspace, .char => {},
        .enter, .escape, .tab, .other => return .ignored,
    }
    if (k.key == .char) return char(allocator, field, cursor, k, w, row);
    cursor.* = .{};
    switch (k.key) {
        .left => if (k.mods.command) lineHome(field, w, row, extend) // ⌘← 는 **시각 행**의 처음이다(§12.3 ⑤)
        else if (k.mods.option) field.moveWordLeft(separators, extend) else field.moveLeft(extend),
        .right => if (k.mods.command) lineEnd(field, cursor, w, row, extend) else if (k.mods.option) field.moveWordRight(separators, extend) else field.moveRight(extend),
        .up, .down => {
            if (k.mods.command) {
                place(field, if (k.key == .up) 0 else field.text.items.len, extend);
                return .moved;
            }
            if (w.lines.len == 0) return .handled;
            const want = goal orelse text_area.columnAt(field.text.items, w.lines[row], field.caret);
            const next = text_area.step(field.text.items, w, row, want, if (k.key == .up) -1 else 1);
            place(field, next.offset, extend);
            cursor.* = .{ .upstream = next.upstream, .goal_col = want };
        },
        .backspace => {
            if (k.mods.command) deleteToRowStart(field, w, row) else if (k.mods.option) field.deleteWordBackward(separators) else field.deleteBackward();
            return .edited;
        },
        else => unreachable,
    }
    return .moved;
}

fn char(allocator: std.mem.Allocator, field: *TextField, cursor: *Cursor, k: input.InputEvent.KeyEvent, w: text_area.Wrapped, row: usize) Result {
    const letter = if (k.codepoint < 0x80) std.ascii.toLower(@intCast(k.codepoint)) else 0;
    if (k.mods.command) switch (letter) {
        'a' => {
            field.selectAll();
            return .handled;
        },
        'x' => return .cut,
        else => return .ignored,
    };
    if (k.mods.control) {
        if (letter != 'a' and letter != 'e') return .ignored;
        cursor.* = .{};
        if (letter == 'a') lineHome(field, w, row, k.mods.shift) else lineEnd(field, cursor, w, row, k.mods.shift); // 줄 처음·끝(emacs)
        return .moved;
    }
    // 그 밖의 조합은 먹지 않는다 — 앱 단축키가 입력칸 안에서 죽으면 입력칸을 벗어나야만 앱을 쓸 수 있다.
    if (k.mods.option) return .ignored;
    // 제어 글자는 넣지 않는다 — 화면에서는 안 보이는 채 글에만 남는다(붙여넣기 위생과 같은 규칙).
    if (k.codepoint < 0x20 or k.codepoint == 0x7F) return .handled;
    cursor.* = .{};
    field.insertCp(allocator, k.codepoint) catch {};
    return .edited;
}

/// ⇧ 면 선택을 늘리고 아니면 푼다 — `TextField` 의 이동과 같은 규칙이다.
pub fn place(field: *TextField, offset: usize, extend: bool) void {
    if (extend) return field.selectTo(offset);
    field.caret = offset;
    field.clearSelection();
}

fn lineHome(field: *TextField, w: text_area.Wrapped, row: usize, extend: bool) void {
    if (w.lines.len > 0) place(field, w.lines[row].start, extend);
}

fn lineEnd(field: *TextField, cursor: *Cursor, w: text_area.Wrapped, row: usize, extend: bool) void {
    if (w.lines.len == 0) return;
    place(field, w.lines[row].end, extend);
    cursor.upstream = true;
}

/// ⌘⌫ — 보이는 줄의 처음까지 지운다. 이미 처음이면 앞 글자 하나(대개 줄바꿈)를 지워 윗줄에 붙는다(macOS 와 같다).
fn deleteToRowStart(field: *TextField, w: text_area.Wrapped, row: usize) void {
    if (field.selection == null and w.lines.len > 0 and w.lines[row].start < field.caret) {
        field.selection = .{ .anchor = w.lines[row].start, .focus = field.caret };
    }
    field.deleteBackward();
}

const testing = std.testing;

const Probe = struct {
    field: TextField = .{},
    cursor: Cursor = .{},
    cols: u16,

    fn press(self: *Probe, key: input.Key, mods: input.Mods) Result {
        return self.send(.{ .key = key, .mods = mods });
    }
    fn send(self: *Probe, k: input.InputEvent.KeyEvent) Result {
        var lines: [64]text_area.VisualLine = undefined;
        return handle(testing.allocator, &self.field, &self.cursor, k, text_area.wrap(self.field.text.items, self.cols, true, &lines));
    }
};

test "여러 줄 키: ↑↓ 는 짧은 줄을 지나도 원래 열로 돌아온다" {
    var p: Probe = .{ .cols = 40 };
    defer p.field.deinit(testing.allocator);
    try p.field.setText(testing.allocator, "abcdef\nxy\nabcdef");
    p.field.caret = 5;
    try testing.expectEqual(Result.moved, p.press(.down, .{}));
    try testing.expectEqual(@as(usize, 9), p.field.caret); // 짧은 줄의 끝
    _ = p.press(.down, .{});
    try testing.expectEqual(@as(usize, 15), p.field.caret); // 다섯째 열로 돌아왔다
    _ = p.press(.left, .{});
    _ = p.press(.up, .{});
    _ = p.press(.up, .{});
    try testing.expectEqual(@as(usize, 4), p.field.caret); // 옆으로 움직이면 그 열이 새 기준이다
}

test "여러 줄 키: 접힌 줄에서 ↓ 는 한 행씩, ⌘→ 는 그 행 끝에 머문다" {
    var p: Probe = .{ .cols = 4 };
    defer p.field.deinit(testing.allocator);
    try p.field.setText(testing.allocator, "aaaabbbbcccc");
    p.field.caret = 0;
    _ = p.press(.down, .{});
    try testing.expectEqual(@as(usize, 4), p.field.caret);
    _ = p.press(.down, .{}); // 접힌 자리에서 막히거나 끝으로 튀지 않는다
    try testing.expectEqual(@as(usize, 8), p.field.caret);
    _ = p.press(.up, .{});
    _ = p.press(.right, .{ .command = true });
    try testing.expectEqual(@as(usize, 8), p.field.caret);
    try testing.expect(p.cursor.upstream);
    _ = p.press(.right, .{ .command = true }); // 다시 눌러도 다음 행으로 내려가지 않는다
    try testing.expectEqual(@as(usize, 8), p.field.caret);
    _ = p.press(.left, .{ .command = true });
    try testing.expectEqual(@as(usize, 4), p.field.caret);
}

test "여러 줄 키: ⌘⌫ 는 그 줄만 지우고, 줄 처음에서는 윗줄에 붙는다" {
    var p: Probe = .{ .cols = 40 };
    defer p.field.deinit(testing.allocator);
    try p.field.setText(testing.allocator, "first\nsecond");
    try testing.expectEqual(Result.edited, p.press(.backspace, .{ .command = true }));
    try testing.expectEqualStrings("first\n", p.field.text.items);
    _ = p.press(.backspace, .{ .command = true });
    try testing.expectEqualStrings("first", p.field.text.items);
}

test "여러 줄 키: ⇧ 는 줄을 넘어 선택하고, ⌘A·⌘X·앱 단축키를 가른다" {
    var p: Probe = .{ .cols = 40 };
    defer p.field.deinit(testing.allocator);
    try p.field.setText(testing.allocator, "ab\ncd");
    p.field.caret = 1;
    _ = p.press(.down, .{ .shift = true });
    try testing.expectEqual(@as(usize, 1), p.field.selection.?.lo());
    try testing.expectEqual(@as(usize, 4), p.field.selection.?.hi());
    _ = p.press(.up, .{ .command = true });
    try testing.expect(p.field.selection == null and p.field.caret == 0);
    try testing.expectEqual(Result.handled, p.send(.{ .key = .char, .codepoint = 'a', .mods = .{ .command = true } }));
    try testing.expectEqual(@as(usize, 5), p.field.selection.?.hi());
    try testing.expectEqual(Result.cut, p.send(.{ .key = .char, .codepoint = 'x', .mods = .{ .command = true } }));
    try testing.expectEqual(Result.ignored, p.send(.{ .key = .char, .codepoint = 's', .mods = .{ .command = true } }));
    try testing.expectEqual(Result.ignored, p.press(.enter, .{}));
    try testing.expectEqual(Result.handled, p.send(.{ .key = .char, .codepoint = 0x1b }));
    try testing.expectEqualStrings("ab\ncd", p.field.text.items);
}
