//! Chromium 탭 인쇄의 규칙 — CEF 를 모르는 순수 부분이라 여기 두고 Linux 에서도 시험한다. 인쇄가 도는 길은
//! `platform/macos/web_sidecar/print.zig` 머리 주석.
//!
//! - `parsePageSize`·`paper`: 문서의 `@page { size: … }` 를 용지로. Chromium 의 이 인쇄 길은 그 값을 보지 않고 받은 용지에 맞춰 줄인다
//!   (실측 2026-12-23 — 가로 문서가 세로 A4 에 줄어 찍혔다). 용지를 우리가 정해 넘기면 그대로 나온다(가로 A4·80×200 mm 확인).
//! - `finished`: macOS 는 빈 파일을 먼저 만들고 0.5 초쯤 뒤에 내용을 쓴다(실측) — 끝 표지로 다 썼는지 가린다.

const std = @import("std");
const message = @import("message.zig");

pub const Size = struct { w: f64, h: f64 };

pub const PageSize = struct {
    /// 이름이나 길이가 정한 크기(pt). 없으면 기본 용지에 방향만 준다.
    size: ?Size = null,
    turn: enum { none, portrait, landscape } = .none,
};

/// 렌더러가 보내는 `size` 값의 상한(바이트) — 넘으면 잘못된 값이다.
pub const max_page_size_text = 64;

/// 받는 용지 변의 범위(pt) — 5 mm 남짓에서 PDF 의 상한(200 인치)까지.
const min_side = 14.0;
const max_side = 14_400.0;

const mm = 72.0 / 25.4;
const named = [_]struct { name: []const u8, w: f64, h: f64 }{
    .{ .name = "a3", .w = 297 * mm, .h = 420 * mm },
    .{ .name = "a4", .w = 210 * mm, .h = 297 * mm },
    .{ .name = "a5", .w = 148 * mm, .h = 210 * mm },
    .{ .name = "b4", .w = 250 * mm, .h = 353 * mm },
    .{ .name = "b5", .w = 176 * mm, .h = 250 * mm },
    .{ .name = "jis-b4", .w = 257 * mm, .h = 364 * mm },
    .{ .name = "jis-b5", .w = 182 * mm, .h = 257 * mm },
    .{ .name = "letter", .w = 612, .h = 792 },
    .{ .name = "legal", .w = 612, .h = 1008 },
    .{ .name = "ledger", .w = 792, .h = 1224 },
};

/// CSS `size` 값(`a4 landscape`·`80mm 200mm`·`landscape`). 모르는 글·범위 밖이면 null(기본 용지로 찍는다).
pub fn parsePageSize(text: []const u8) ?PageSize {
    if (text.len > max_page_size_text) return null;
    var out: PageSize = .{};
    var lengths: [2]f64 = undefined;
    var length_count: usize = 0;
    var by_name = false;
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (it.next()) |word| {
        if (std.ascii.eqlIgnoreCase(word, "portrait") or std.ascii.eqlIgnoreCase(word, "landscape")) {
            if (out.turn != .none) return null;
            out.turn = if (std.ascii.eqlIgnoreCase(word, "portrait")) .portrait else .landscape;
        } else if (nameSize(word)) |s| {
            if (by_name) return null;
            by_name = true;
            out.size = s;
        } else {
            if (length_count == lengths.len) return null;
            lengths[length_count] = lengthPt(word) orelse return null;
            length_count += 1;
        }
    }
    if (length_count > 0) {
        if (by_name or out.turn != .none) return null; // CSS 문법에 없는 섞음
        out.size = .{ .w = lengths[0], .h = lengths[length_count - 1] };
    }
    if (out.size == null and out.turn == .none) return null; // 빈 글·`auto`
    return out;
}

fn nameSize(word: []const u8) ?Size {
    for (named) |n| if (std.ascii.eqlIgnoreCase(word, n.name)) return .{ .w = n.w, .h = n.h };
    return null;
}

fn lengthPt(word: []const u8) ?f64 {
    const units = [_]struct { name: []const u8, pt: f64 }{
        .{ .name = "mm", .pt = mm },
        .{ .name = "cm", .pt = mm * 10 },
        .{ .name = "in", .pt = 72 },
        .{ .name = "px", .pt = 0.75 },
        .{ .name = "pt", .pt = 1 },
        .{ .name = "pc", .pt = 12 },
        .{ .name = "q", .pt = mm / 4.0 },
    };
    for (units) |u| {
        if (word.len <= u.name.len or !std.ascii.endsWithIgnoreCase(word, u.name)) continue;
        const digits = word[0 .. word.len - u.name.len];
        for (digits) |ch| if (!std.ascii.isDigit(ch) and ch != '.') return null; // `inf`·`nan`·지수·부호는 받지 않는다
        const pt = (std.fmt.parseFloat(f64, digits) catch return null) * u.pt;
        return if (pt >= min_side and pt <= max_side) pt else null;
    }
    return null;
}

/// 그 문서를 찍을 용지 — `default` 는 macOS 의 기본 용지.
pub fn paper(want: ?PageSize, default: Size) Size {
    const w = want orelse return default;
    const base = w.size orelse default;
    const wide = base.w > base.h;
    return switch (w.turn) {
        .none => base,
        .portrait => if (wide) .{ .w = base.h, .h = base.w } else base,
        .landscape => if (wide) base else .{ .w = base.h, .h = base.w },
    };
}

/// PDF 를 다 썼는가 — 파일의 끝(`tail`)이 `%%EOF`(뒤의 줄바꿈은 있어도 없어도)다.
pub fn finished(tail: []const u8) bool {
    return std.mem.endsWith(u8, std.mem.trimEnd(u8, tail, "\r\n"), "%%EOF");
}

/// 페이지가 쓰지 않고 돌아온 누름이 사람의 ⌘P 인가 — 글자로 보고, 로마자가 아니면(한글 입력 모드) 물리 자리로 본다. 에이전트의 press 는 키 번호가
/// 없다(0).
pub fn isPrintKey(modifiers: message.Modifiers, native_key_code: i32, character: u16) bool {
    if (!modifiers.command or modifiers.control or modifiers.alt or modifiers.shift or modifiers.is_repeat or native_key_code == 0) return false;
    return if (character < 0x80) character == 'p' or character == 'P' else native_key_code == 35;
}

fn expectPaper(text: []const u8, w: f64, h: f64) !void {
    const got = paper(parsePageSize(text), .{ .w = 595, .h = 842 });
    try std.testing.expectApproxEqAbs(w, got.w, 0.6);
    try std.testing.expectApproxEqAbs(h, got.h, 0.6);
}

test "@page size: names, orientation and lengths become paper; anything else keeps the default paper" {
    try expectPaper("a4 landscape", 842, 595);
    try expectPaper("landscape", 842, 595);
    try expectPaper("landscape A3", 1190.6, 841.9);
    try expectPaper("portrait", 595, 842);
    try expectPaper("letter", 612, 792);
    try expectPaper("80mm 200mm", 226.8, 566.9);
    try expectPaper("200mm 80mm", 566.9, 226.8); // 길이는 적은 그대로(가로가 길면 가로 용지)
    try expectPaper("4in", 288, 288);
    try expectPaper("384px 576px", 288, 432);
    for ([_][]const u8{ "", "auto", "a9", "a4 a5", "landscape portrait", "80mm landscape", "1mm 1mm", "80mm 200mm 10mm", "-80mm 200mm", "nanmm infmm", "1e9mm 200mm", "99999mm 200mm", "mm", "80 200", &@as([65]u8, @splat('a')) }) |bad| {
        try std.testing.expect(parsePageSize(bad) == null);
        try expectPaper(bad, 595, 842);
    }
    // 기본 용지가 가로여도 방향 지정이 이긴다.
    try std.testing.expectEqual(Size{ .w = 595, .h = 842 }, paper(.{ .turn = .portrait }, .{ .w = 842, .h = 595 }));
}

test "a PDF is finished only when its end marker is there" {
    try std.testing.expect(finished("startxref\n123\n%%EOF\n") and finished("%%EOF") and finished("%%EOF\r\n"));
    try std.testing.expect(!finished("") and !finished("%%EO") and !finished("%%EOF\nmore") and !finished("\n"));
}

test "only a person's plain Cmd+P that nobody used prints" {
    const cmd: message.Modifiers = .{ .command = true };
    try std.testing.expect(isPrintKey(cmd, 35, 'p') and isPrintKey(cmd, 15, 'p')); // 자판 배열이 달라도 글자를 따른다
    try std.testing.expect(isPrintKey(cmd, 35, 0x3154)); // ㅔ
    try std.testing.expect(isPrintKey(.{ .command = true, .caps_lock = true }, 35, 'P'));
    try std.testing.expect(!isPrintKey(cmd, 35, 'l') and !isPrintKey(cmd, 0, 'p') and !isPrintKey(cmd, 31, 0x3150));
    for ([_]message.Modifiers{ .{}, .{ .command = true, .shift = true }, .{ .command = true, .alt = true }, .{ .command = true, .control = true }, .{ .control = true }, .{ .command = true, .is_repeat = true } }) |m| {
        try std.testing.expect(!isPrintKey(m, 35, 'p'));
    }
}
