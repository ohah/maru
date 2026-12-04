//! Read-only UTF-8 capture. The caller owns the screen lock; this never changes selection or scrolling.
const std = @import("std");
const terminal = @import("../terminal.zig");

pub const Options = struct { scrollback: bool = false, max_rows: usize = 100000, max_bytes: usize = 8 * 1024 * 1024 };
pub const Capture = struct {
    text: []u8,
    truncated: bool = false,
    first_row: usize = 0,
    rows: usize = 0,
    pub fn deinit(self: Capture, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
    }
};

pub fn fromCore(a: std.mem.Allocator, core: *const terminal.TerminalCore, options: Options) !Capture {
    if (!options.scrollback and core.viewOffset() == 0) return fromSnapshot(a, core.snapshot(), options);
    const history = core.scrollbackLen();
    const total = history + core.size.rows;
    // snapshot() is the live bottom screen, not the user's scrolled viewport. Read the same
    // [history ++ screen] window as rendering, without renderSnapshot's lazy cache mutations.
    const window_rows = if (options.scrollback) total else core.size.rows;
    const end = total - if (options.scrollback) @as(usize, 0) else @min(history, core.viewOffset());
    const start = end - @min(window_rows, options.max_rows);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var count: usize = 0;
    for (start..end) |r| {
        const cells = if (r < history) core.scrollbackRow(r) orelse &.{} else core.screen.cells[(r - history) * core.size.cols ..][0..core.size.cols];
        if (!try appendRow(a, &out, cells, core.grapheme_store.items, options.max_bytes)) break;
        count += 1;
    }
    return .{ .text = try out.toOwnedSlice(a), .truncated = count < end - start, .first_row = if (options.scrollback) start else window_rows - @min(window_rows, options.max_rows), .rows = count };
}

pub fn fromSnapshot(a: std.mem.Allocator, snapshot: terminal.RenderSnapshot, options: Options) !Capture {
    const total = @min(@as(usize, snapshot.size.rows), if (snapshot.size.cols == 0) 0 else snapshot.cells.len / snapshot.size.cols);
    const start = total - @min(total, options.max_rows);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var count: usize = 0;
    for (start..total) |r| {
        const row = snapshot.cells[r * snapshot.size.cols ..][0..snapshot.size.cols];
        if (!try appendRow(a, &out, row, snapshot.graphemes, options.max_bytes)) break;
        count += 1;
    }
    return .{ .text = try out.toOwnedSlice(a), .truncated = count < total - start, .first_row = start, .rows = count };
}

fn appendRow(a: std.mem.Allocator, out: *std.ArrayList(u8), cells: []const terminal.Cell, graphemes: []const []const u21, max_bytes: usize) !bool {
    var end = cells.len;
    while (end > 0) {
        const cell = cells[end - 1];
        if (!cell.continuation and (cell.grapheme_id != 0 or (cell.codepoint != 0 and cell.codepoint != ' '))) break;
        end -= 1;
    }
    // Size the whole row before admission: a bounded capture never splits a UTF-8 grapheme or line.
    var iter: terminal.RowCodepoints = .{ .cells = cells[0..end], .graphemes = graphemes };
    var row_bytes: usize = 1;
    while (iter.next()) |cp| row_bytes = std.math.add(usize, row_bytes, std.unicode.utf8CodepointSequenceLength(cp) catch 3) catch return false;
    if (out.items.len > max_bytes or row_bytes > max_bytes - out.items.len) return false;
    try out.ensureUnusedCapacity(a, row_bytes);
    iter = .{ .cells = cells[0..end], .graphemes = graphemes };
    while (iter.next()) |cp| {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch try std.unicode.utf8Encode(0xfffd, &buf);
        out.appendSliceAssumeCapacity(buf[0..n]);
    }
    out.appendAssumeCapacity('\n');
    return true;
}

test "automation capture keeps history screen blanks and row limits without changing view state" {
    var core = try terminal.TerminalCore.init(std.testing.allocator, .{ .cols = 8, .rows = 2 });
    defer core.deinit();
    try core.write("one\r\ntwo\r\nthree");
    core.selectionStart(0, 0);
    core.selectionExtend(1, 2);
    core.setSelectionBlock(true);
    const anchor = core.selection_anchor;
    const head = core.selection_head;
    const before = core.viewOffset();
    const captured = try fromCore(std.testing.allocator, &core, .{ .scrollback = true });
    defer captured.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("one\ntwo\nthree\n", captured.text);
    try std.testing.expectEqual(before, core.viewOffset());
    try std.testing.expectEqualDeep(anchor, core.selection_anchor);
    try std.testing.expectEqualDeep(head, core.selection_head);
    try std.testing.expect(core.selection_block);
    const last = try fromCore(std.testing.allocator, &core, .{ .scrollback = true, .max_rows = 1 });
    defer last.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("three\n", last.text);
}

test "automation capture never truncates inside Unicode or silently exceeds byte and zero bounds" {
    var core = try terminal.TerminalCore.init(std.testing.allocator, .{ .cols = 8, .rows = 2 });
    defer core.deinit();
    try core.write("한글");
    const capped = try fromCore(std.testing.allocator, &core, .{ .max_bytes = 6 });
    defer capped.deinit(std.testing.allocator);
    try std.testing.expect(capped.truncated);
    try std.testing.expectEqualStrings("", capped.text);
    const exact = try fromCore(std.testing.allocator, &core, .{ .max_rows = 1, .max_bytes = 1 });
    defer exact.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("\n", exact.text);
    const zero = try fromCore(std.testing.allocator, &core, .{ .max_bytes = 0 });
    defer zero.deinit(std.testing.allocator);
    try std.testing.expect(zero.truncated and zero.text.len == 0);
}

// A capture must match the screen the user scrolled to, while history capture remains complete.
test "automation capture follows the visible scrolled viewport without mutating selection or dirty state" {
    var core = try terminal.TerminalCore.init(std.testing.allocator, .{ .cols = 8, .rows = 2 });
    defer core.deinit();
    try core.write("one\r\ntwo\r\nthree");
    core.scrollViewport(1);
    core.selectionStart(0, 0);
    core.selectionExtend(1, 2);
    const anchor = core.selection_anchor;
    const head = core.selection_head;
    const dirty = core.dirty;
    const visible = try fromCore(std.testing.allocator, &core, .{});
    defer visible.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("one\ntwo\n", visible.text);
    const last = try fromCore(std.testing.allocator, &core, .{ .max_rows = 1 });
    defer last.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("two\n", last.text);
    try std.testing.expectEqual(@as(usize, 1), last.first_row);
    const history = try fromCore(std.testing.allocator, &core, .{ .scrollback = true });
    defer history.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("one\ntwo\nthree\n", history.text);
    try std.testing.expectEqual(@as(usize, 1), core.viewOffset());
    try std.testing.expectEqualDeep(anchor, core.selection_anchor);
    try std.testing.expectEqualDeep(head, core.selection_head);
    try std.testing.expectEqualDeep(dirty, core.dirty);
}
