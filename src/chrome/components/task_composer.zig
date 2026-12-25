//! 「새 작업」 창 — 위는 **여러 줄 글 칸**, 아래는 어느 AI 로 어디서 돌릴지 고르는 줄이다(docs/task-list.md 「새 작업」).
//! 편집은 `text_field.TextField`, 접기는 `text_area`, 편집 키는 `text_area_keys`(커밋 상자와 공유)의 것이고 여기는 창 배치·그림·
//! 누른 자리와 「글 ↔ 고르는 줄」 사이의 이동만 든다. 무엇을 띄울지와 줄의 글은 platform 이 정한다.
const std = @import("std");
const draw = @import("../draw.zig");
const input = @import("../input.zig");
const props = @import("../props.zig");
const tokens = @import("../tokens.zig");
const text_layout = @import("../text_layout.zig");
const display_width = @import("../../display_width.zig");
const width = @import("../../width.zig");
const overlay_input = @import("overlay_input.zig");
const text_area = @import("text_area.zig");
const text_area_keys = @import("text_area_keys.zig");
const text_field = @import("text_field.zig");
const text_field_ime = @import("text_field_ime.zig");

pub const layer = draw.Layer.modal;

/// 글 칸은 이만큼에서 시작해 내용을 따라 자라고, 넘으면 안쪽이 구른다.
const min_text_rows = 3;
const max_text_rows = 8;
const max_panel_cols = 72;
/// 글자와 창 가장자리 사이 칸. 글 칸 오른쪽은 줄 끝에 선 커서 한 칸과 막대 자리까지 두 칸이다.
const inset_cols = 1;
const text_right_cols = 2;
/// 고르는 줄의 들여쓰기 — 고른 줄의 표시가 앞에 선다.
const choice_indent_cols = 3;

pub const Focus = enum { text, choices };

pub const State = struct {
    open: bool = false,
    ime_generation: u64 = 1,
    field: text_field.TextField = .{},
    cursor: text_area_keys.Cursor = .{},
    /// 글 칸에 보이는 첫 시각 행.
    first_row: usize = 0,
    focus: Focus = .text,
    selected: usize = 0,
    /// 글 칸에서 누른 채 끌고 있다(선택 늘리기).
    dragging: bool = false,

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        self.field.deinit(allocator);
    }

    /// 창을 연다. **글은 비우지 않는다** — 보내지 못한 글이 다음에 열 때 그대로 보인다.
    pub fn show(self: *State) void {
        self.ime_generation +|= 1;
        self.focus = .text;
        self.selected = 0;
        self.dragging = false;
        self.open = true;
    }

    pub fn hide(self: *State) void {
        if (self.open) self.ime_generation +|= 1;
        self.dragging = false;
        self.open = false;
    }

    /// 적은 글을 버린다.
    pub fn clear(self: *State) void {
        self.field.clear();
        self.cursor = .{};
        self.first_row = 0;
    }
};

pub const Choice = struct { title: []const u8, help: []const u8 };

pub const Content = struct {
    /// 맨 윗줄 — 창 이름과 프로젝트(없으면 "").
    heading: []const u8,
    project: []const u8,
    placeholder: []const u8,
    /// 맨 아랫줄의 키 안내.
    keys: []const u8,
    choices: []const Choice,
};

/// 한 번 그릴 몫.
pub const Frame = struct { now: Shown, content: Content };

/// 창의 칸 배치. 세로 자리는 모두 창 위에서 센 줄 번호다.
pub const Layout = struct {
    x: i32,
    y: i32,
    cw: u32,
    ch: u32,
    cols: u32,
    rows: u32,
    text_cols: u16,
    text_row: u32,
    text_rows: u32,
    choice_row: u32,
    choices: u32,
    /// 창이 낮아 못 넣으면 null.
    keys_row: ?u32,

    fn rowY(self: Layout, row: usize) i32 {
        return self.y + @as(i32, @intCast(row * self.ch));
    }
    fn colX(self: Layout, col: usize) i32 {
        return self.x + @as(i32, @intCast(col * self.cw));
    }
    fn rect(self: Layout) draw.Rect {
        return .{ .x = self.x, .y = self.y, .w = self.cols * self.cw, .h = self.rows * self.ch };
    }
};

fn layoutFor(p: props.ChromeProps, text_cols: u16, lines: usize, choices: usize) Layout {
    const area = props.workspaceRect(p.metrics);
    const cw = @max(p.metrics.cell_width_px, 1);
    const ch = @max(p.metrics.cell_height_px, 1);
    const cols = panelCols(p);
    // 위로 두 줄을 비운다(팔레트와 같은 자리). 아래는 창 여백이 화면 안에 들 만큼 남긴다.
    const room = @max((area.h -| 2 * ch -| p.shape.modal_padding_px) / ch, 1);
    const count: u32 = @intCast(choices);
    // 제목·빈 줄 / 글 / 선 / 고르는 줄 / 빈 줄·키 안내. 화면이 낮으면 제목 아래 빈 줄, 키 안내 순으로 빼고, 그래도 모자랄 때만 글 칸을 세 줄
    // 아래로 줄인다.
    const base = 1 + 1 + count;
    const keys: u32 = if (room >= base + min_text_rows + 2) 2 else 0;
    const gap: u32 = if (room >= base + min_text_rows + keys + 1) 1 else 0;
    const wanted: u32 = @intCast(std.math.clamp(lines, min_text_rows, max_text_rows));
    const text_rows = @max(@min(wanted, room -| (base + gap + keys)), 1);
    const text_row = 1 + gap;
    const choice_row = text_row + text_rows + 1;
    return .{
        .x = @as(i32, @intCast(area.x)) + @as(i32, @intCast((area.w -| cols * cw) / 2)),
        .y = @as(i32, @intCast(area.y)) + 2 * @as(i32, @intCast(ch)),
        .cw = cw,
        .ch = ch,
        .cols = cols,
        .rows = choice_row + count + keys,
        .text_cols = text_cols,
        .text_row = text_row,
        .text_rows = text_rows,
        .choice_row = choice_row,
        .choices = count,
        .keys_row = if (keys > 0) choice_row + count + 1 else null,
    };
}

fn panelCols(p: props.ChromeProps) u32 {
    const avail = (props.workspaceRect(p.metrics).w -| 2 * @as(u32, p.shape.modal_padding_px)) / @max(p.metrics.cell_width_px, 1);
    return @max(@min(max_panel_cols, avail -| 2), 1);
}

/// 한 프레임에 보일 것 — 그림·누른 자리·커서·키 처리가 **같은 접기 결과**를 쓰게 한곳에서 만든다.
pub const Shown = struct {
    layout: Layout,
    /// 조합 중인 글자를 커서 자리에 끼운 글.
    text: []const u8,
    lines: text_area.Wrapped,
    caret: usize,
    caret_row: usize,
    /// 조합 중인 글자의 구간(없으면 길이 0).
    preedit_start: usize,
    preedit_end: usize,
    /// 보이는 첫 행 — 글이 줄거나 창이 커져도 빈 줄을 보이지 않게 가둔 값이다.
    first_row: usize,

    fn lastRow(self: Shown) usize {
        return @min(self.first_row + self.layout.text_rows, self.lines.lines.len);
    }
};

/// 닫혀 있거나 작업 영역이 0칸이면 null.
pub fn shown(state: *const State, p: props.ChromeProps, choices: usize, arena: std.mem.Allocator) !?Shown {
    if (!state.open) return null;
    const area = props.workspaceRect(p.metrics);
    if (area.w / @max(p.metrics.cell_width_px, 1) == 0 or area.h == 0) return null;
    const text_cols: u16 = @intCast(@max(panelCols(p) -| (inset_cols + text_right_cols), 1));

    const field = &state.field;
    const preedit = field.preedit.items;
    const text = if (preedit.len == 0) field.text.items else try std.mem.concat(arena, u8, &.{ field.text.items[0..field.caret], preedit, field.text.items[field.caret..] });
    const caret = text_field_ime.displayCaret(field, text);
    const lines = try wrapAll(arena, text, text_cols);
    const layout = layoutFor(p, text_cols, lines.count(), choices);
    return .{
        .layout = layout,
        .text = text,
        .lines = lines,
        .caret = caret,
        .caret_row = text_area.lineOf(lines, caret, state.cursor.upstream and preedit.len == 0),
        .preedit_start = field.caret,
        .preedit_end = field.caret + preedit.len,
        .first_row = @min(state.first_row, lines.count() -| layout.text_rows),
    };
}

fn wrapAll(arena: std.mem.Allocator, text: []const u8, cols: u16) !text_area.Wrapped {
    var capacity: usize = 64;
    while (true) : (capacity *= 4) {
        const wrapped = text_area.wrap(text, cols, true, try arena.alloc(text_area.VisualLine, capacity));
        if (!wrapped.truncated) return wrapped;
    }
}

/// 커서가 보이게 굴린다 — 글이나 커서가 바뀐 뒤에만 부른다(휠로 굴려 둔 자리는 그대로 둔다).
pub fn follow(state: *State, now: Shown) void {
    state.first_row = text_area.scrollToRow(now.first_row, now.layout.text_rows, now.caret_row);
}

/// 휠 — `rows` 가 양수면 아래로. 움직였으면 true.
pub fn scroll(state: *State, now: Shown, rows: i64) bool {
    const last: i64 = @intCast(now.lines.count() -| now.layout.text_rows);
    const next: usize = @intCast(std.math.clamp(@as(i64, @intCast(now.first_row)) +| rows, 0, last));
    defer state.first_row = next;
    return next != now.first_row;
}

// ── 키 ──

pub const Action = enum { ignored, handled, moved, edited, cut, start, cancel };

/// `now` 는 지금 글의 배치다. 조합 중인 글자는 이미 확정돼 있어야 한다(조합 중 Enter 는 확정만 하고 여기 오지 않는다).
pub fn handle(allocator: std.mem.Allocator, state: *State, k: input.InputEvent.KeyEvent, now: Shown) Action {
    const plain = !k.mods.shift and !k.mods.option and !k.mods.command and !k.mods.control;
    switch (k.key) {
        .escape => return .cancel,
        .enter => {
            if (!k.mods.shift and !k.mods.option) return .start;
            state.focus = .text;
            state.cursor = .{};
            state.field.insertText(allocator, "\n") catch return .handled;
            return .edited;
        },
        // 글 칸에 둔 채 다음 방법을 고른다 — 손을 떼지 않고 고르고 이어 쓸 수 있다.
        .tab => {
            const count = @max(now.layout.choices, 1);
            state.selected = (state.selected + if (k.mods.shift) count - 1 else 1) % count;
            return .handled;
        },
        .up => if (state.focus == .choices) {
            if (state.selected == 0) state.focus = .text else state.selected -= 1;
            return .handled;
        },
        .down => {
            if (state.focus == .choices) {
                if (state.selected + 1 < now.layout.choices) state.selected += 1;
                return .handled;
            }
            // 고른 줄은 그대로 두고 내려가기만 한다 — 글 끝에서 ↓ 를 한 번 더 눌렀다고 AI 가 바뀌면 안 된다.
            if (plain and now.caret_row + 1 >= now.lines.count() and now.layout.choices > 0) {
                state.focus = .choices;
                state.field.clearSelection();
                return .handled;
            }
        },
        else => {},
    }
    const result = text_area_keys.handle(allocator, &state.field, &state.cursor, k, now.lines);
    if (result != .ignored) state.focus = .text; // 고르다가 글을 치면 글로 돌아온다
    return switch (result) {
        .ignored => .ignored,
        .handled => .handled,
        .moved => .moved,
        .edited => .edited,
        .cut => .cut,
    };
}

// ── 누른 자리 ──

pub const Hit = union(enum) {
    /// 보이는 창 밖.
    outside,
    /// 창 안이지만 누를 것이 없다.
    panel,
    text,
    choice: usize,
};

pub fn hit(now: Shown, p: props.ChromeProps, x_px: f64, y_px: f64) Hit {
    const l = now.layout;
    if (!panelQuad(l, p).visibleRect(p.shape.modal_padding_px).containsPx(x_px, y_px)) return .outside;
    const row = @floor((y_px - @as(f64, @floatFromInt(l.y))) / @as(f64, @floatFromInt(l.ch)));
    if (row < 0 or row >= @as(f64, @floatFromInt(l.rows))) return .panel;
    const at: u32 = @intFromFloat(row);
    if (at >= l.text_row and at < l.text_row + l.text_rows) return .text; // 가장자리 띠도 글이다 — 줄 앞뒤를 넉넉히 누른다
    if (at >= l.choice_row and at < l.choice_row + l.choices and l.rect().containsPx(x_px, y_px)) return .{ .choice = at - l.choice_row };
    return .panel;
}

/// 그 점에서 가장 가까운 글자 사이로 커서를 옮긴다(`extend` 면 선택을 늘린다). 글 칸 위아래로 벗어난 점은 바로 바깥 행으로 본다 —
/// 끌면서 벗어나면 한 행씩 굴러간다.
pub fn placeAt(state: *State, now: Shown, x_px: f64, y_px: f64, extend: bool) void {
    const l = now.layout;
    if (std.math.isNan(x_px) or std.math.isNan(y_px)) return;
    const rows: f64 = @floatFromInt(l.text_rows);
    const row = std.math.clamp(@floor((y_px - @as(f64, @floatFromInt(l.rowY(l.text_row)))) / @as(f64, @floatFromInt(l.ch))), -1, rows);
    const index: usize = @intCast(std.math.clamp(@as(i64, @intCast(now.first_row)) + @as(i64, @intFromFloat(row)), 0, @as(i64, @intCast(now.lines.count() - 1))));
    const col: u32 = @intFromFloat(std.math.clamp(@floor((x_px - @as(f64, @floatFromInt(l.colX(inset_cols)))) / @as(f64, @floatFromInt(l.cw))), 0, @as(f64, @floatFromInt(l.text_cols))));
    const line = now.lines.lines[index];
    var offset = text_area.offsetAtColumn(now.text, line, col);
    // 두 칸 글자의 오른쪽 칸을 눌렀으면 그 글자 뒤다.
    if (offset < line.end and text_area.columnAt(now.text, line, offset) < col) offset = text_area.offsetAtColumn(now.text, line, col + 1);
    text_area_keys.place(&state.field, offset, extend);
    state.cursor = .{ .upstream = offset == line.end };
    state.focus = .text;
}

/// 커서 한 칸(backing px) — 그림과 입력기 후보창이 함께 쓴다.
pub fn caretRect(now: Shown) draw.Rect {
    const l = now.layout;
    const col = text_area.columnAt(now.text, now.lines.lines[now.caret_row], now.caret);
    const row = std.math.clamp(now.caret_row, now.first_row, now.first_row + l.text_rows - 1) - now.first_row;
    return .{ .x = l.colX(inset_cols + col), .y = l.rowY(l.text_row + row), .w = l.cw, .h = l.ch };
}

// ── 그림 ──

fn panelQuad(l: Layout, p: props.ChromeProps) draw.Op.Quad {
    const r = p.shape.corner_radius_px;
    const b = p.shape.border_width_px;
    return .{ .rect = l.rect(), .fill_role = .surface_bg, .corner_radii = .{ r, r, r, r }, .border_widths = .{ b, b, b, b }, .border_role = .focus_accent };
}

pub fn view(state: *const State, frame: Frame, p: props.ChromeProps, arena: std.mem.Allocator, out: *std.ArrayList(draw.Op)) !void {
    const now = frame.now;
    const content = frame.content;
    const l = now.layout;
    var pen: Pen = .{ .l = l, .arena = arena, .out = out };
    try out.append(arena, .{ .quad = panelQuad(l, p) });

    // 제목: 창 이름은 흐리게, 프로젝트는 또렷하게.
    try pen.text(0, inset_cols, content.heading, .list_secondary_fg);
    if (content.project.len > 0) {
        const at = inset_cols + overlay_input.displayCols(content.heading);
        try pen.text(0, at, " · ", .list_secondary_fg);
        try pen.text(0, at + 3, content.project, .surface_fg);
    }

    try textRows(state, now, content.placeholder, &pen);

    // 글 칸과 고르는 줄 사이의 선.
    const line: u32 = @max(p.shape.border_width_px, 1);
    try pen.fill(.{ .x = l.x, .y = l.rowY(l.choice_row - 1) + @as(i32, @intCast(l.ch / 2)), .w = l.cols * l.cw, .h = line }, .divider);

    const usable = l.cols -| inset_cols;
    for (content.choices, 0..) |choice, i| {
        const row = l.choice_row + i;
        const picked = i == state.selected;
        const held = picked and state.focus == .choices;
        if (picked) {
            // 고른 줄은 글을 쓰는 동안에도 보인다. 키가 여기 있을 때만 띠와 표시가 진해진다.
            try pen.fill(.{ .x = l.x, .y = l.rowY(row), .w = l.cols * l.cw, .h = l.ch }, if (held) .tab_active_bg else .tab_hover_bg);
            try pen.text(row, inset_cols, "›", if (held) .accent_bar else .muted_fg);
        }
        try pen.text(row, choice_indent_cols, choice.title, if (picked) .surface_fg else .muted_fg);
        // 두 글이 겹치면 도움말을 뺀다 — 잘린 도움말은 뜻이 달라진다.
        const help = overlay_input.displayCols(choice.help);
        if (help > 0 and choice_indent_cols + overlay_input.displayCols(choice.title) + 2 + help <= usable) {
            try pen.text(row, usable - help, choice.help, .list_secondary_fg);
        }
    }
    if (l.keys_row) |row| try pen.text(row, inset_cols, content.keys, .list_secondary_fg);
}

fn textRows(state: *const State, now: Shown, placeholder: []const u8, pen: *Pen) !void {
    const l = now.layout;
    if (now.text.len == 0) {
        const hint = try wrapAll(pen.arena, placeholder, l.text_cols);
        for (hint.lines[0..@min(hint.count(), l.text_rows)], 0..) |line, i| {
            try pen.text(l.text_row + i, inset_cols, placeholder[line.start..line.end], .list_disabled_fg);
        }
    }
    const selection = if (now.preedit_end > now.preedit_start) null else state.field.selection;
    for (now.lines.lines[now.first_row..now.lastRow()], 0..) |line, i| {
        const row = l.text_row + i;
        if (selection) |sel| if (sel.lo() <= line.end and sel.hi() > line.start) {
            const from = text_area.columnAt(now.text, line, sel.lo());
            // 줄바꿈까지 고른 줄은 한 칸 더 칠한다 — 빈 줄도 골라진 것이 보인다.
            const newline = sel.hi() > line.end and line.end < now.text.len and now.text[line.end] == '\n';
            const to = text_area.columnAt(now.text, line, sel.hi()) + @intFromBool(newline);
            if (to > from) try pen.fill(.{ .x = l.colX(inset_cols + from), .y = l.rowY(row), .w = (to - from) * l.cw, .h = l.ch }, .selection);
        };
        try pen.text(row, inset_cols, now.text[line.start..line.end], .surface_fg);
        // 조합 중인 글자의 밑줄.
        if (now.preedit_end > line.start and now.preedit_start < line.end) {
            const from = text_area.columnAt(now.text, line, now.preedit_start);
            const to = text_area.columnAt(now.text, line, now.preedit_end);
            try pen.fill(.{ .x = l.colX(inset_cols + from), .y = l.rowY(row + 1) - 2, .w = (to - from) * l.cw, .h = 1 }, .surface_fg);
        }
    }
    const total = now.lines.count();
    if (total > l.text_rows) {
        const track = l.text_rows * l.ch;
        const thumb: u32 = @max(@as(u32, @intCast(track * @as(usize, l.text_rows) / total)), l.ch / 2);
        const top: i32 = @intCast((track - thumb) * now.first_row / (total - l.text_rows));
        const w = @max(l.cw / 3, 1);
        try pen.fill(.{ .x = l.x + @as(i32, @intCast(l.cols * l.cw - w)), .y = l.rowY(l.text_row) + top, .w = w, .h = thumb }, .list_disabled_fg);
    }
    const seen = now.caret_row >= now.first_row and now.caret_row < now.first_row + l.text_rows;
    if (state.focus == .text and seen) try pen.fill(caretRect(now), .cursor);
}

const Pen = struct {
    l: Layout,
    arena: std.mem.Allocator,
    out: *std.ArrayList(draw.Op),

    fn fill(self: *Pen, rect: draw.Rect, role: tokens.ColorRole) !void {
        try self.out.append(self.arena, .{ .fill = .{ .rect = rect, .role = role } });
    }

    fn op(self: *Pen, row: usize, col: usize, bytes: []const u8, role: tokens.ColorRole) !void {
        if (bytes.len == 0) return;
        const runs = try self.arena.dupe(draw.Run, &.{.{ .text = bytes }});
        try self.out.append(self.arena, .{ .text = .{ .origin = .{ .x = self.l.colX(col), .y = self.l.rowY(row) }, .runs = runs, .role = role } });
    }

    /// 글을 `col` 칸부터 놓는다. 창의 셀 격자는 **코드포인트마다** 칸을 세는데 접기와 커서는 글자 묶음(이모지 가족·①)으로 센다.
    /// 둘이 같은 동안은 한 번에 내고, 다른 묶음은 첫 코드포인트만 제 칸에 놓고 다음 글자의 칸을 다시 맞춘다.
    fn text(self: *Pen, row: usize, col: usize, bytes: []const u8, role: tokens.ColorRole) !void {
        var at = col;
        var run_start: usize = 0;
        var run_col = col;
        var i: usize = 0;
        while (i < bytes.len) {
            const base = text_layout.decodeCodepoint(bytes, i);
            const end = @max(i + 1, @min(text_layout.clusterEndAfter(bytes, i, base.advance), bytes.len));
            const cols = display_width.clusterCols(bytes, i, end);
            const blank = base.cp < 0x20;
            if (blank or end != i + base.advance or cols != @max(1, width.cellWidth(base.cp))) {
                try self.op(row, run_col, bytes[run_start..i], role);
                if (!blank) try self.op(row, at, bytes[i..][0..base.advance], role);
                run_start = end;
                run_col = at + cols;
            }
            at += cols;
            i = end;
        }
        try self.op(row, run_col, bytes[run_start..], role);
    }
};

const testing = std.testing;
const array_repeat = @import("array_repeat");

/// 시험용 창 — 칸 8×16, 글은 `text`, 고르는 줄은 다섯.
const Probe = struct {
    state: State = .{},
    p: props.ChromeProps,
    arena: std.heap.ArenaAllocator = .init(testing.allocator),

    const choices = [_]Choice{
        .{ .title = "Claude - new folder", .help = "untouched" },
        .{ .title = "Codex - new folder", .help = "untouched" },
        .{ .title = "Claude - here", .help = "in place" },
        .{ .title = "Codex - here", .help = "in place" },
        .{ .title = "Split", .help = "" },
    };

    fn init(w: u32, h: u32, text: []const u8) !Probe {
        const tk = tokens.Tokens.rich(std.mem.zeroes(tokens.ThemeColors));
        var self: Probe = .{ .p = .{
            .metrics = .{ .cell_width_px = 8, .cell_height_px = 16, .sidebar_width_px = 0, .backing_width_px = w, .backing_height_px = h },
            .shape = .fromTokens(&tk),
        } };
        self.state.show();
        try self.state.field.setText(testing.allocator, text);
        return self;
    }
    fn deinit(self: *Probe) void {
        self.state.deinit(testing.allocator);
        self.arena.deinit();
    }
    fn now(self: *Probe) !Shown {
        return (try shown(&self.state, self.p, choices.len, self.arena.allocator())).?;
    }
    fn press(self: *Probe, key: input.Key, mods: input.Mods) !Action {
        return self.send(.{ .key = key, .mods = mods });
    }
    fn send(self: *Probe, k: input.InputEvent.KeyEvent) !Action {
        const action = handle(testing.allocator, &self.state, k, try self.now());
        if (action == .edited or action == .moved) follow(&self.state, try self.now());
        return action;
    }
    fn draws(self: *Probe) ![]const draw.Op {
        var out: std.ArrayList(draw.Op) = .empty;
        const content: Content = .{ .heading = "New task", .project = "shop", .placeholder = "What next?", .keys = "enter start", .choices = &choices };
        try view(&self.state, .{ .now = try self.now(), .content = content }, self.p, self.arena.allocator(), &out);
        return out.items;
    }
};

test "새 작업 창: 글 칸은 세 줄에서 시작해 여덟 줄까지 자라고, 그 뒤로는 커서를 따라 구른다" {
    var probe = try Probe.init(1000, 800, "");
    defer probe.deinit();
    try testing.expectEqual(@as(u32, 3), (try probe.now()).layout.text_rows);
    for (0..4) |_| try testing.expectEqual(Action.edited, try probe.press(.enter, .{ .shift = true }));
    try testing.expectEqual(@as(u32, 5), (try probe.now()).layout.text_rows);
    for (0..7) |_| _ = try probe.press(.enter, .{ .option = true });
    const now = try probe.now();
    try testing.expectEqual(@as(u32, 8), now.layout.text_rows);
    try testing.expectEqual(@as(usize, 4), now.first_row);
    // 창이 다시 줄면 빈 줄을 보이지 않게 처음으로 붙는다.
    probe.state.field.clear();
    try testing.expectEqual(@as(usize, 0), (try probe.now()).first_row);
}

test "새 작업 창: 좁거나 낮은 화면에서도 글 한 줄과 고르는 줄이 창 안에 들고, 창은 화면을 넘지 않는다" {
    for ([_][2]u32{ .{ 1000, 800 }, .{ 460, 600 }, .{ 460, 260 }, .{ 300, 220 } }) |size| {
        var probe = try Probe.init(size[0], size[1], comptime array_repeat.repeat("가나다라마바사아자차카타파하", 12));
        defer probe.deinit();
        const now = try probe.now();
        const box = panelQuad(now.layout, probe.p).visibleRect(probe.p.shape.modal_padding_px);
        try testing.expect(box.x >= 0 and box.y >= 0);
        try testing.expect(box.x + @as(i32, @intCast(box.w)) <= size[0]);
        try testing.expect(box.y + @as(i32, @intCast(box.h)) <= size[1]);
        try testing.expect(now.layout.text_rows >= 1);
        // 접힌 줄은 모두 글 칸 폭 안이고, 이어 붙이면 원래 글이다.
        var end: usize = 0;
        for (now.lines.lines) |line| {
            try testing.expectEqual(end, line.start);
            try testing.expect(text_area.columnAt(now.text, line, line.end) <= now.layout.text_cols);
            end = line.end;
        }
        try testing.expectEqual(now.text.len, end);
    }
}

test "새 작업 창: 글 끝에서 ↓ 는 고르는 줄로, 맨 윗줄에서 ↑ 는 글로 — 고른 줄은 바뀌지 않는다" {
    var probe = try Probe.init(1000, 800, "하나\n둘");
    defer probe.deinit();
    probe.state.selected = 2;
    probe.state.field.caret = 0;
    try testing.expectEqual(Action.moved, try probe.press(.down, .{}));
    try testing.expectEqual(Focus.text, probe.state.focus);
    _ = try probe.press(.down, .{});
    try testing.expectEqual(Focus.choices, probe.state.focus);
    try testing.expectEqual(@as(usize, 2), probe.state.selected);
    for (0..9) |_| _ = try probe.press(.down, .{});
    try testing.expectEqual(@as(usize, 4), probe.state.selected);
    for (0..4) |_| _ = try probe.press(.up, .{});
    try testing.expectEqual(Focus.choices, probe.state.focus);
    _ = try probe.press(.up, .{});
    try testing.expectEqual(Focus.text, probe.state.focus);
    try testing.expectEqual(@as(usize, 0), probe.state.selected);
    // Tab 은 글 칸에 둔 채 돌아가며 고른다.
    _ = try probe.press(.tab, .{ .shift = true });
    try testing.expectEqual(@as(usize, 4), probe.state.selected);
    _ = try probe.press(.tab, .{});
    try testing.expectEqual(@as(usize, 0), probe.state.selected);
    try testing.expectEqual(Focus.text, probe.state.focus);
    // 고르다가 글자를 치면 글로 돌아온다.
    probe.state.focus = .choices;
    try testing.expectEqual(Action.edited, try probe.send(.{ .key = .char, .codepoint = 'x' }));
    try testing.expectEqual(Focus.text, probe.state.focus);
    try testing.expectEqual(Action.start, try probe.press(.enter, .{}));
    try testing.expectEqual(Action.cancel, try probe.press(.escape, .{}));
}

test "새 작업 창: 그린 자리와 누른 자리가 같다 — 커서·두 칸 글자·선택·고르는 줄·창 밖" {
    var probe = try Probe.init(1000, 800, "가나다\nabc");
    defer probe.deinit();
    const now = try probe.now();
    const l = now.layout;
    const x0: f64 = @floatFromInt(l.colX(inset_cols));
    const y0: f64 = @floatFromInt(l.rowY(l.text_row) + 8);
    placeAt(&probe.state, now, x0 + 8 * 2 + 1, y0, false); // 「나」 의 왼쪽 칸
    try testing.expectEqual(@as(usize, 3), probe.state.field.caret);
    placeAt(&probe.state, now, x0 + 8 * 3 + 1, y0, false); // 「나」 의 오른쪽 칸
    try testing.expectEqual(@as(usize, 6), probe.state.field.caret);
    const caret = caretRect(try probe.now());
    try testing.expectEqual(l.colX(inset_cols + 4), caret.x);
    placeAt(&probe.state, now, x0 + 8 * 2 + 1, y0 + 16, true); // 아랫줄까지 끈다
    try testing.expectEqualStrings("다\nab", probe.state.field.text.items[probe.state.field.selection.?.lo()..probe.state.field.selection.?.hi()]);
    placeAt(&probe.state, now, x0 + 4000, y0 + 4000, false);
    try testing.expectEqual(now.text.len, probe.state.field.caret);

    try testing.expectEqual(Hit.text, hit(now, probe.p, x0, y0));
    try testing.expectEqual(Hit{ .choice = 1 }, hit(now, probe.p, x0, @floatFromInt(l.rowY(l.choice_row + 1) + 1)));
    try testing.expectEqual(Hit.panel, hit(now, probe.p, x0, @floatFromInt(l.y + 1)));
    const pad: i32 = probe.p.shape.modal_padding_px;
    try testing.expectEqual(Hit.text, hit(now, probe.p, @floatFromInt(l.x - pad + 1), y0));
    try testing.expectEqual(Hit.panel, hit(now, probe.p, @floatFromInt(l.x - pad + 1), @floatFromInt(l.rowY(l.choice_row) + 1))); // 띠는 시작하지 않는다
    try testing.expectEqual(Hit.outside, hit(now, probe.p, @floatFromInt(l.x - pad - 1), y0));
    try testing.expectEqual(Hit.outside, hit(now, probe.p, x0, @floatFromInt(l.rowY(l.rows) + pad)));
}

test "새 작업 창: 비면 안내 글, 조합 중이면 커서 자리에 끼운 글과 밑줄, 고르는 동안에는 커서가 없다" {
    var probe = try Probe.init(1000, 800, "");
    defer probe.deinit();
    const Seen = struct {
        fn text(ops: []const draw.Op, want: []const u8) bool {
            for (ops) |op| if (op == .text and std.mem.eql(u8, op.text.runs[0].text, want)) return true;
            return false;
        }
        fn fill(ops: []const draw.Op, role: tokens.ColorRole) ?draw.Rect {
            for (ops) |op| if (op == .fill and op.fill.role == role) return op.fill.rect;
            return null;
        }
    };
    try testing.expect(Seen.text(try probe.draws(), "What next?"));
    try probe.state.field.setText(testing.allocator, "ab");
    probe.state.field.caret = 1;
    try probe.state.field.setPreedit(testing.allocator, "한");
    const ops = try probe.draws();
    try testing.expect(!Seen.text(ops, "What next?"));
    try testing.expect(Seen.text(ops, "a한b"));
    const l = (try probe.now()).layout;
    try testing.expectEqual(l.colX(inset_cols + 3), Seen.fill(ops, .cursor).?.x); // 조합 글자 뒤
    const line = Seen.fill(ops, .surface_fg).?;
    try testing.expectEqual(l.colX(inset_cols + 1), line.x);
    try testing.expectEqual(@as(u32, 16), line.w);
    probe.state.focus = .choices;
    try testing.expect(Seen.fill(try probe.draws(), .cursor) == null);
}

test "새 작업 창: 글자 묶음과 칸이 다른 글자 뒤에서도 다음 글자가 커서와 같은 칸에 선다" {
    const family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F466}";
    var probe = try Probe.init(1000, 800, family ++ "\tb①c");
    defer probe.deinit();
    const now = try probe.now();
    for (try probe.draws()) |op| if (op == .text) {
        const bytes = op.text.runs[0].text;
        const at = @intFromPtr(bytes.ptr) -% @intFromPtr(now.text.ptr);
        if (at >= now.text.len) continue; // 글 칸의 글자가 아니다
        try testing.expectEqual(now.layout.colX(inset_cols + text_area.columnAt(now.text, now.lines.lines[0], at)), op.text.origin.x);
        try testing.expect(std.mem.indexOfScalar(u8, bytes, '\t') == null);
    };
}

test "새 작업 창: 휠은 넘친 글만 굴리고 커서 자리는 그대로 둔다" {
    var probe = try Probe.init(1000, 800, "1\n2\n3\n4\n5\n6\n7\n8\n9\n10");
    defer probe.deinit();
    follow(&probe.state, try probe.now());
    try testing.expectEqual(@as(usize, 2), probe.state.first_row);
    try testing.expect(scroll(&probe.state, try probe.now(), -9));
    try testing.expectEqual(@as(usize, 0), probe.state.first_row);
    try testing.expect(!scroll(&probe.state, try probe.now(), -1));
    try testing.expectEqual(probe.state.field.text.items.len, probe.state.field.caret);
}
