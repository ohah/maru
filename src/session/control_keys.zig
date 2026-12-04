//! Automation key names: tmux modifier prefixes and Maru's existing chord vocabulary.
//! Parsing never writes input; callers prepare the whole batch before admission.
const std = @import("std");
const terminal = @import("../terminal.zig");
const keybinding = @import("../config/keybinding.zig");

pub const Error = error{ InvalidKey, KeyTooLong };

pub fn parse(raw: []const u8) Error!terminal.KeyEvent {
    if (raw.len == 0 or !std.unicode.utf8ValidateSlice(raw) or std.mem.indexOfScalar(u8, raw, 0) != null) return error.InvalidKey;
    if (raw.len > 128) return error.KeyTooLong;
    var buffer: [256]u8 = undefined;
    var used: usize = 0;
    var rest = raw;
    while (rest.len >= 2 and rest[1] == '-') {
        const modifier: []const u8 = switch (rest[0]) {
            'C' => "Ctrl+",
            'M' => "Alt+",
            'S' => "Shift+",
            'D' => "Cmd+",
            else => break,
        };
        if (used + modifier.len > buffer.len) return error.KeyTooLong;
        @memcpy(buffer[used..][0..modifier.len], modifier);
        used += modifier.len;
        rest = rest[2..];
    }
    if (rest.len == 0) return error.InvalidKey;
    const spelling = aliases(rest);
    if (used + spelling.len > buffer.len) return error.KeyTooLong;
    @memcpy(buffer[used..][0..spelling.len], spelling);
    used += spelling.len;
    // Keybinding matching canonicalizes ASCII letters to uppercase. Terminal text must
    // retain the caller's actual character rather than borrowing that comparison form.
    const last_plus = std.mem.lastIndexOfScalar(u8, rest, '+');
    const token = if (last_plus) |at| rest[at + 1 ..] else rest;
    const scalar: ?u21 = if (token.len > 0 and std.unicode.utf8CountCodepoints(token) catch 0 == 1)
        std.unicode.utf8Decode(token) catch null
    else
        null;
    const chord = keybinding.KeyChord.parse(buffer[0..used]) catch blk: {
        if (scalar == null) return error.InvalidKey;
        // The named-key parser need not know non-ASCII letters. Reuse its modifier
        // validation with a harmless placeholder, then restore the Unicode scalar.
        const token_len = token.len;
        const prefix_len = used - token_len;
        @memcpy(buffer[prefix_len..][0..5], "Space");
        break :blk keybinding.KeyChord.parse(buffer[0 .. prefix_len + 5]) catch return error.InvalidKey;
    };
    var event: terminal.KeyEvent = .{
        .key = switch (chord.key) {
            inline else => |payload, tag| @unionInit(terminal.Key, @tagName(tag), payload),
        },
        .modifiers = chord.modifiers,
    };
    if (scalar) |cp| {
        const typed: u21 = if (cp < 128 and chord.modifiers.shift) std.ascii.toUpper(@intCast(cp)) else cp;
        event.key = .{ .char = typed };
        event.base_codepoint = cp;
    }
    if (event.key == .char and event.base_codepoint == null) event.base_codepoint = event.key.char;
    return event;
}

fn aliases(raw: []const u8) []const u8 {
    const names = [_][2][]const u8{
        .{ "Return", "Enter" }, .{ "Escape", "Esc" },     .{ "BSpace", "Backspace" },
        .{ "PPage", "PageUp" }, .{ "NPage", "PageDown" }, .{ "BTab", "Shift+Tab" },
        .{ "+", "Plus" },       .{ "=", "Equal" },
    };
    for (names) |pair| if (std.mem.eql(u8, raw, pair[0])) return pair[1];
    return raw;
}

test "automation keys parse tmux and config chords to identical typed events" {
    const pairs = [_][2][]const u8{
        .{ "C-c", "Ctrl+c" },        .{ "M-x", "Alt+x" },         .{ "C-M-x", "Ctrl+Alt+x" },
        .{ "S-Left", "Shift+Left" }, .{ "D-Right", "Cmd+Right" }, .{ "Return", "Enter" },
        .{ "Escape", "Esc" },        .{ "BSpace", "Backspace" },  .{ "PPage", "PageUp" },
        .{ "NPage", "PageDown" },    .{ "BTab", "Shift+Tab" },    .{ "+", "Plus" },
        .{ "=", "Equal" },
    };
    for (pairs) |pair| try std.testing.expect(std.meta.eql(try parse(pair[0]), try parse(pair[1])));
}

test "automation keys reject malformed chords without admitting a partial key batch" {
    for ([_][]const u8{ "", "C-", "C-C-c", "Ctrl+Ctrl+c", "unknown-key", "F0", "F256", "Ctrl++", "Enter+Tab", "x\x00y", "\xff" }) |bad|
        try std.testing.expectError(error.InvalidKey, parse(bad));
    var overlong: [129]u8 = undefined;
    @memset(&overlong, 'a');
    try std.testing.expectError(error.KeyTooLong, parse(&overlong));
}

test "automation keys encode terminal controls and cursor modes through the product encoder" {
    var buf: [terminal.input.encoded_key_buffer_len]u8 = undefined;
    try std.testing.expectEqualStrings("\x03", try terminal.input.encodeKey(try parse("C-c"), &buf, .{}));
    try std.testing.expectEqualStrings("\r", try terminal.input.encodeKey(try parse("Enter"), &buf, .{}));
    try std.testing.expectEqualStrings("\t", try terminal.input.encodeKey(try parse("Tab"), &buf, .{}));
    try std.testing.expectEqualStrings("\x1b", try terminal.input.encodeKey(try parse("Escape"), &buf, .{}));
    try std.testing.expectEqualStrings("\x1b[A", try terminal.input.encodeKey(try parse("Up"), &buf, .{}));
    try std.testing.expectEqualStrings("\x1bOA", try terminal.input.encodeKey(try parse("Up"), &buf, .{ .application_cursor_keys = true }));
    try std.testing.expectEqualStrings("\x00", try terminal.input.encodeKey(try parse("C-Space"), &buf, .{}));
    try std.testing.expectEqualStrings("\x1bx", try terminal.input.encodeKey(try parse("M-x"), &buf, .{ .option_as_meta = true }));
    try std.testing.expectEqualStrings("x", try terminal.input.encodeKey(try parse("x"), &buf, .{}));
    try std.testing.expectEqualStrings("X", try terminal.input.encodeKey(try parse("S-x"), &buf, .{}));
    try std.testing.expectEqualStrings("한", try terminal.input.encodeKey(try parse("한"), &buf, .{}));
}
