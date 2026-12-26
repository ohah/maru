//! 프로젝트 화면의 그림과 누르는 자리 — 위에는 프로젝트 이름과 지침·기억, 왼쪽에는 총괄과의 대화(터미널이 그린다), 오른쪽에는 「한눈에 보기」다.
//! 작업 목록(`task_list.zig`)과 같은 나무·같은 표시를 쓴다. 무엇을 어느 묶음에 놓을지는 host 가 정한다. 계약: docs/task-chief.md.
const std = @import("std");
const tree = @import("../ui/tree.zig");
const layout = @import("../ui/layout.zig");
const draw = @import("../draw.zig");
const typography = @import("../ui/typography.zig");
const grapheme = @import("../../grapheme.zig");
const text_layout = @import("../text_layout.zig");
const list = @import("task_list.zig");

pub const Press = struct { label: []const u8, intent: list.Intent, primary: bool = false };
pub const Card = struct {
    key: u64,
    marker: list.Marker,
    agent: list.Agent = .none,
    title: []const u8,
    /// 어느 프로젝트의 것인가 — 모든 프로젝트를 볼 때만 적는다.
    project: []const u8 = "",
    /// 오른쪽 위의 짧은 시각.
    age: []const u8 = "",
    /// 나에게 물은 말이나 마지막 답 — 세 줄까지.
    said: []const u8 = "",
    /// 상태·브랜치·하는 일.
    meta: []const u8 = "",
    files: []const u8 = "",
    added: []const u8 = "",
    removed: []const u8 = "",
    presses: []const Press = &.{},
    /// 한 줄만 — 할 일이 없는 작업.
    compact: bool = false,
    /// 눌러서 갈 곳이 없다(예약해 둔 일). 단추만 눌린다.
    still: bool = false,
};
pub const Section = struct { label: []const u8, accent: bool = false, cards: []const Card };
/// 지침·기억 한 칸: 이름, 앞부분, 고치기.
pub const Note = struct { label: []const u8, text: []const u8, press: Press };
pub const Props = struct {
    /// 화면 전체(대화 + 한눈에 보기).
    width: f32,
    height: f32,
    header_height: f32,
    /// 오른쪽 칸의 폭. 0 이면 접었거나 자리가 없다.
    panel_width: f32,
    row_height: u32,
    scale_milli: u32 = 1000,
    name: []const u8,
    /// 이름 옆의 한마디(총괄의 상태).
    status: []const u8 = "",
    marker: list.Marker = .idle,
    header: []const Press = &.{},
    sections: []const Section = &.{},
    notes: []const Note = &.{},
    /// 작업이 하나도 없을 때.
    empty: []const u8 = "",
    scroll_offset: u32 = 0,
    epoch: u64,
};
pub const max_said_lines = 3;

pub fn rebuild(frame: *list.Frame, p: Props) !void {
    errdefer frame.invalidate();
    if (!std.math.isFinite(p.width) or !std.math.isFinite(p.height) or p.width <= 0 or p.height <= 0 or p.width > 1_000_000 or p.height > 1_000_000 or
        p.panel_width < 0 or p.panel_width > p.width or p.header_height < 0 or p.header_height > p.height or p.row_height == 0 or p.row_height > 1_000_000) return error.InvalidGeometry;
    var candidate = std.heap.ArenaAllocator.init(frame.arena.child_allocator);
    errdefer candidate.deinit();
    var b: Builder = .{ .in = .{ .a = candidate.allocator(), .row = @floatFromInt(p.row_height) }, .em = @as(f32, @floatFromInt(typography.token(.metadata).point_size)) * @as(f32, @floatFromInt(p.scale_milli)) / 1000 };
    const a = b.in.a;
    const top = try b.header(p);
    var maximum: u32 = 0;
    var offset: u32 = 0;
    const body_h = p.height - p.header_height;
    const columns = try a.alloc(tree.UiNode, 2);
    var gap = fixed(body_h);
    gap.width = .{ .px = p.width - p.panel_width };
    columns[0] = tree.container(.{ .id = b.in.id(), .style = gap }, &.{});
    if (p.panel_width > 0) {
        const rows = try b.panel(p);
        var content: f32 = 0;
        for (rows) |row| content += row.style.height.px;
        const total: u32 = @intFromFloat(@min(@ceil(content), 100_000_000));
        maximum = total -| @as(u32, @intFromFloat(body_h));
        offset = @min(p.scroll_offset, maximum);
        var style = fixed(body_h);
        style.width = .{ .px = p.panel_width };
        const scroll = try a.alloc(tree.UiNode, 1);
        scroll[0] = tree.scrollArea(.{
            .id = b.in.id(),
            .style = style,
            .scroll = .{ .offset_px = offset, .content_h_px = total, .first_item_origin_y_px = -@as(i32, @intCast(offset)) },
        }, rows);
        columns[1] = tree.card(.{ .id = b.in.id(), .style = style, .paint = .{ .background = .surface_bg, .border = .divider, .border_widths_px = .{ 0, 0, 0, 1 }, .corner_radii_px = @splat(0) } }, scroll);
    } else columns[1] = tree.container(.{ .id = b.in.id(), .style = fixed(0) }, &.{});
    const children = try a.alloc(tree.UiNode, 2);
    children[0] = top;
    children[1] = tree.container(.{ .id = b.in.id(), .direction = .row, .style = fixed(body_h) }, columns);
    try frame.publish(&candidate, &b.in, children, .{ .width = p.width, .height = p.height, .epoch = p.epoch, .scale_milli = p.scale_milli, .max_scroll = maximum, .scroll_offset = offset });
}

fn fixed(height: f32) layout.UiStyle {
    return .{ .height = .{ .px = height }, .flex = .{ .shrink = 0 } };
}

const Builder = struct {
    in: list.Builder,
    em: f32,

    fn pressWidth(self: *const Builder, label: []const u8) f32 {
        return @ceil(list.Builder.textEms(label) * self.em) + @round(self.in.row * 0.9);
    }
    fn press(self: *Builder, one: Press, height: f32, max: f32) !tree.UiNode {
        var style = fixed(height);
        style.width = .{ .px = @min(self.pressWidth(one.label), max) };
        style.margin = .{ .right = @round(self.in.row * 0.35) };
        return self.in.button(one.label, one.label, one.intent, style, false, .metadata, .{
            .background = if (one.primary) .tab_active_bg else .inset_bg,
            .foreground = .surface_fg,
            .border = .divider,
            .border_widths_px = @splat(1),
            .corner_radii_px = @splat(5),
        });
    }

    /// 「shop  총괄 · 확인함 ……… [공통 지침][기억][한눈에 보기]」. 터미널 탭 줄이 있던 자리다.
    fn header(self: *Builder, p: Props) !tree.UiNode {
        const row = self.in.row;
        const h = p.header_height;
        const pad = @round(row * 0.6);
        const button_h = @round(@min(row * 1.25, h));
        var presses: f32 = 0;
        for (p.header) |one| presses += self.pressWidth(one.label) + @round(row * 0.35);
        const shown = if (presses <= p.width * 0.6) p.header else p.header[p.header.len -| 1..]; // 좁으면 마지막 것만
        presses = 0;
        for (shown) |one| presses += self.pressWidth(one.label) + @round(row * 0.35);
        const mark_w: f32 = if (p.marker == .idle) 0 else @round(row * 1.1);
        const room = @max(p.width - pad * 2 - presses - mark_w, 0);
        const name_w = @min(@ceil(list.Builder.textEms(p.name) * self.em * 1.25) + row * 0.5, room);
        const badge_w = @round(row * 1.6);
        const nodes = try self.in.a.alloc(tree.UiNode, 4 + shown.len);
        nodes[0] = try self.in.emblem(p.name, h, badge_w);
        nodes[1] = try self.in.text(p.name, h, .{ .role = .control, .bold = true, .width = .{ .px = name_w } });
        nodes[2] = try self.in.mark(p.marker, h, mark_w);
        nodes[3] = try self.in.text(p.status, h, .{ .role = .metadata, .tone = .muted, .width = .{ .px = @max(room - name_w - badge_w, 0) } });
        for (shown, nodes[4..]) |one, *node| {
            node.* = try self.press(one, button_h, p.width);
            node.style.margin.top = @round((h - button_h) / 2);
        }
        var style = fixed(h);
        style.padding = .{ .left = pad, .right = pad };
        return tree.card(.{ .id = self.in.id(), .direction = .row, .style = style, .paint = .{ .background = .surface_bg, .border = .divider, .border_widths_px = .{ 0, 0, 1, 0 }, .corner_radii_px = @splat(0) } }, nodes);
    }

    fn panel(self: *Builder, p: Props) ![]tree.UiNode {
        var out: std.ArrayList(tree.UiNode) = .empty;
        const a = self.in.a;
        const pad = @round(self.in.row * 0.6);
        try out.append(a, self.in.spacer(@round(pad * 0.5)));
        var any = false;
        for (p.sections) |section| {
            if (section.cards.len == 0) continue;
            any = true;
            try out.append(a, try self.heading(try std.fmt.allocPrint(a, "{s} {d}", .{ section.label, section.cards.len }), section.accent, null, pad, p.panel_width));
            for (section.cards) |card| try out.append(a, if (card.compact) try self.lineNode(card, pad, p.panel_width) else try self.cardNode(card, pad, p.panel_width));
        }
        if (!any and p.empty.len > 0) for (try wrap(a, p.empty, self.columns(p.panel_width - pad * 2), 4)) |line| {
            const only = try a.alloc(tree.UiNode, 1);
            only[0] = try self.in.text(line, @round(self.in.row * 1.1), .{ .role = .metadata, .tone = .muted });
            var style = fixed(@round(self.in.row * 1.1));
            style.padding = .{ .left = pad, .right = pad };
            try out.append(a, tree.container(.{ .id = self.in.id(), .style = style }, only));
        };
        if (p.notes.len > 0) try out.append(a, self.in.spacer(pad));
        for (p.notes) |note| {
            try out.append(a, try self.heading(note.label, false, note.press, pad, p.panel_width));
            try out.append(a, try self.noteNode(note, pad, p.panel_width));
        }
        try out.append(a, self.in.spacer(pad));
        return out.items;
    }
    /// 묶음의 이름. 할 일이 있으면 오른쪽 끝에 단추를 둔다.
    fn heading(self: *Builder, value: []const u8, accent: bool, one: ?Press, pad: f32, width: f32) !tree.UiNode {
        const h = @round(self.in.row * 1.6);
        const button_h = @round(self.in.row * 1.2);
        const button_w: f32 = if (one) |o| self.pressWidth(o.label) else 0;
        const nodes = try self.in.a.alloc(tree.UiNode, if (one == null) 1 else 2);
        nodes[0] = try self.in.text(value, h, .{ .role = .metadata, .tone = if (accent) .accent else .muted, .bold = true, .width = .{ .px = @max(width - pad * 2 - button_w, 0) } });
        if (one) |o| {
            nodes[1] = try self.press(o, button_h, width);
            nodes[1].style.margin = .{ .top = @round((h - button_h) / 2) };
        }
        var style = fixed(h);
        style.padding = .{ .left = pad, .right = pad };
        return tree.container(.{ .id = self.in.id(), .direction = .row, .style = style }, nodes);
    }
    /// 쉬는 작업 한 줄: 표시 · 제목 · 시각.
    fn lineNode(self: *Builder, c: Card, pad: f32, width: f32) !tree.UiNode {
        const h = @round(self.in.row * 1.5);
        const inner = @max(width - pad * 2, 0);
        const symbol_w = @round(self.in.row * 1.1);
        const age_w: f32 = if (c.age.len == 0) 0 else @min(@ceil(list.Builder.textEms(c.age) * self.em) + 2, inner / 3);
        const node_id = self.in.id();
        const act = try self.in.action(node_id, .{ .open = c.key });
        const nodes = try self.in.a.alloc(tree.UiNode, 3);
        nodes[0] = if (c.marker == .stopped) try self.in.mark(c.marker, h, symbol_w) else try self.in.text(c.agent.glyph(), h, .{ .role = .metadata, .color = c.agent.color(), .width = .{ .px = symbol_w } });
        nodes[1] = try self.in.text(if (c.project.len > 0) try std.fmt.allocPrint(self.in.a, "{s} · {s}", .{ c.project, c.title }) else c.title, h, .{ .width = .{ .px = @max(inner - symbol_w - age_w, 0) } });
        nodes[2] = try self.in.text(c.age, h, .{ .role = .metadata, .tone = .muted, .width = .{ .px = age_w } });
        var style = fixed(h);
        style.padding = .{ .left = pad, .right = pad };
        return tree.card(.{ .id = node_id, .action = act, .cursor = .press, .direction = .row, .style = style, .paint = .{ .background = .surface_bg, .border_widths_px = @splat(0), .corner_radii_px = @splat(0) }, .semantics = .{ .role = .button, .label = nodes[1].props.text.value, .focusable = true } }, nodes);
    }
    /// 이 폭에 들어가는 칸 수(한글은 두 칸). 모자라게 어림한다 — 넘치면 렌더러가 끝을 줄여 뒤의 낱말이 사라진다.
    fn columns(self: *const Builder, width: f32) usize {
        return @intFromFloat(@max(@floor(width / (self.em * 0.62)), 4));
    }

    fn cardNode(self: *Builder, c: Card, pad: f32, width: f32) !tree.UiNode {
        const a = self.in.a;
        const row = self.in.row;
        const line = @round(row * 1.05);
        const inset = @round(row * 0.55);
        const inner = @max(width - pad * 2 - inset * 2, 0);
        const mark_w: f32 = if (c.marker == .idle) 0 else @round(row * 1.1);
        const waiting = c.marker == .waiting;
        const age_w: f32 = if (c.age.len == 0) 0 else @min(@ceil(list.Builder.textEms(c.age) * self.em) + 2, inner / 3);
        const said = try wrap(a, c.said, self.columns(inner), max_said_lines);
        const button_h = @round(row * 1.25);
        const gap = @round(row * 0.35);

        const node_id = self.in.id();
        const act = if (c.still) null else try self.in.action(node_id, .{ .open = c.key });
        var rows: std.ArrayList(tree.UiNode) = .empty;
        const first = try a.alloc(tree.UiNode, 3);
        first[0] = try self.in.mark(c.marker, line, mark_w);
        first[1] = try self.in.text(c.title, line, .{ .bold = true, .width = .{ .px = @max(inner - mark_w - age_w, 0) } });
        first[2] = try self.in.text(c.age, line, .{ .role = .metadata, .tone = .muted, .width = .{ .px = age_w } });
        try rows.append(a, tree.container(.{ .id = self.in.id(), .direction = .row, .style = fixed(line) }, first));
        for (said) |text| try rows.append(a, try self.in.text(text, line, .{ .role = .metadata, .tone = if (waiting) .primary else .muted, .width = .{ .px = inner } }));
        const symbol_w: f32 = if (c.agent == .none) 0 else @round(row * 0.8);
        if (c.project.len > 0 or c.meta.len > 0 or c.files.len > 0) {
            const meta = try a.alloc(tree.UiNode, 2);
            meta[0] = try self.in.text(c.agent.glyph(), line, .{ .role = .metadata, .color = c.agent.color(), .width = .{ .px = symbol_w } });
            meta[1] = try self.changes(c, line, inner - symbol_w);
            try rows.append(a, tree.container(.{ .id = self.in.id(), .direction = .row, .style = fixed(line) }, meta));
        }
        if (c.presses.len > 0) {
            try rows.append(a, self.in.spacer(gap));
            var fit: std.ArrayList(tree.UiNode) = .empty;
            var used: f32 = 0;
            for (c.presses) |one| {
                const w = self.pressWidth(one.label) + @round(row * 0.35);
                if (fit.items.len > 0 and used + w > inner) break;
                used += w;
                try fit.append(a, try self.press(one, button_h, inner));
            }
            try rows.append(a, tree.container(.{ .id = self.in.id(), .direction = .row, .style = fixed(button_h) }, fit.items));
        }
        var content: f32 = 0;
        for (rows.items) |r| content += r.style.height.px;
        var style = fixed(content + inset * 2);
        style.padding = .{ .left = inset, .right = inset, .top = inset, .bottom = inset };
        const card = try a.alloc(tree.UiNode, 1);
        card[0] = tree.card(.{
            .id = node_id,
            .action = act,
            .cursor = if (c.still) .auto else .press,
            .style = style,
            .paint = .{ .background = .tab_hover_bg, .border = if (waiting) .accent_bar else .divider, .border_widths_px = @splat(1), .corner_radii_px = @splat(8) },
            .semantics = .{ .role = if (c.still) .group else .button, .label = try std.fmt.allocPrint(a, "{s}, {s}, {s}", .{ c.title, c.meta, c.said }), .focusable = !c.still },
        }, rows.items);
        var outer = fixed(style.height.px + gap * 1.4);
        outer.padding = .{ .left = pad, .right = pad };
        return tree.container(.{ .id = self.in.id(), .style = outer }, card);
    }
    /// 상태와 바뀐 양 한 줄. 더한 줄은 초록, 지운 줄은 빨강이다.
    fn changes(self: *Builder, c: Card, line: f32, width: f32) !tree.UiNode {
        const a = self.in.a;
        const sep: []const u8 = if (c.meta.len > 0 and c.files.len > 0) " · " else "";
        const after: []const u8 = if (c.project.len > 0 and (c.meta.len > 0 or c.files.len > 0)) " · " else "";
        const all = [_]draw.Run{ .{ .text = c.project, .role = .surface_fg }, .{ .text = after, .role = .muted_fg }, .{ .text = c.meta, .role = .muted_fg }, .{ .text = sep, .role = .muted_fg }, .{ .text = c.files, .role = .surface_fg }, .{ .text = if (c.files.len > 0) " " else "" }, .{ .text = c.added, .role = .git_added_fg }, .{ .text = if (c.files.len > 0) " " else "" }, .{ .text = c.removed, .role = .git_deleted_fg } };
        const runs = try a.dupe(draw.Run, &all);
        var value: std.ArrayList(u8) = .empty;
        for (runs) |*run| {
            run.text = try a.dupe(u8, run.text);
            try value.appendSlice(a, run.text);
        }
        const node = try self.in.text(value.items, line, .{ .role = .metadata, .tone = .muted, .width = .{ .px = @max(width, 0) } });
        self.in.texts.items[self.in.texts.items.len - 1].tint = runs;
        return node;
    }
    fn noteNode(self: *Builder, n: Note, pad: f32, width: f32) !tree.UiNode {
        const a = self.in.a;
        const line = @round(self.in.row * 1.05);
        var rows: std.ArrayList(tree.UiNode) = .empty;
        for (try wrap(a, n.text, self.columns(width - pad * 2), max_said_lines)) |text| try rows.append(a, try self.in.text(text, line, .{ .role = .metadata, .tone = .muted }));
        try rows.append(a, self.in.spacer(@round(self.in.row * 0.4)));
        var content: f32 = 0;
        for (rows.items) |r| content += r.style.height.px;
        var style = fixed(content);
        style.padding = .{ .left = pad, .right = pad };
        return tree.container(.{ .id = self.in.id(), .style = style }, rows.items);
    }
};

/// 글을 `max` 줄까지 접는다 — 낱말 사이에서, 안 되면 글자 사이에서. 줄바꿈과 이어진 빈칸은 한 칸으로 본다. 남으면 끝줄에 … 를 단다.
pub fn wrap(a: std.mem.Allocator, text: []const u8, cols: usize, max: usize) ![]const []const u8 {
    var flat: std.ArrayList(u8) = .empty;
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (words.next()) |word| {
        if (flat.items.len > 0) try flat.append(a, ' ');
        try flat.appendSlice(a, word);
    }
    var out: std.ArrayList([]const u8) = .empty;
    var rest: []const u8 = flat.items;
    while (rest.len > 0 and out.items.len < max) {
        const last = out.items.len + 1 == max;
        var end: usize = 0;
        var space: usize = 0;
        while (end < rest.len) {
            const next = grapheme.clusterEnd(rest, end);
            if (text_layout.displayCols(rest[0..next], null) > cols) break;
            if (rest[end] == ' ') space = end;
            end = next;
        }
        if (end >= rest.len) {
            try out.append(a, rest);
            break;
        }
        if (rest[end] == ' ') space = end;
        const cut = if (space * 2 >= end) space else end;
        if (last) {
            // … 가 설 한 칸을 비운다.
            var keep = cut;
            while (keep > 0 and text_layout.displayCols(rest[0..keep], null) + 1 > cols) {
                keep -= 1;
                while (keep > 0 and rest[keep] & 0xC0 == 0x80) keep -= 1;
            }
            try out.append(a, try std.fmt.allocPrint(a, "{s}…", .{std.mem.trimEnd(u8, rest[0..keep], " ")}));
            break;
        }
        try out.append(a, rest[0..cut]);
        rest = std.mem.trimStart(u8, rest[cut..], " ");
    }
    return out.items;
}

const testing = std.testing;

test "project overview: 글을 낱말에서 접고, 넘치면 끝줄이 줄임표로 끝난다" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "로그인", "오류를", "고쳤습…" }), try wrap(a, "로그인\n오류를  고쳤습니다 모두", 7, 3));
    try testing.expectEqualDeep(@as([]const []const u8, &.{"짧다"}), try wrap(a, " 짧다 ", 20, 3));
    try testing.expectEqual(@as(usize, 0), (try wrap(a, " \n", 20, 3)).len);
    for (try wrap(a, "가나다라마바사아자차카타파하", 5, 4)) |line| try testing.expect(std.unicode.utf8ValidateSlice(line) and text_layout.displayCols(line, null) <= 5);
}

test "project overview: 카드와 단추가 제 일을 하고, 대화 쪽은 누를 것이 없다" {
    var frame = list.Frame.init(testing.allocator);
    defer frame.deinit();
    const cards = [_]Card{.{ .key = 7, .marker = .waiting, .agent = .claude, .title = "로그인 오류 고치기", .age = "3분", .said = "A로 할까요, B로 할까요?", .meta = "task/login", .files = "파일 3", .added = "+40", .removed = "−12", .presses = &.{ .{ .label = "합치기", .intent = .{ .finish = 7 }, .primary = true }, .{ .label = "닫기", .intent = .{ .close = 7 } } } }};
    const props: Props = .{
        .width = 1200,
        .height = 700,
        .header_height = 40,
        .panel_width = 340,
        .row_height = 20,
        .name = "shop",
        .status = "총괄 · 확인함",
        .header = &.{.{ .label = "공통 지침", .intent = .{ .chief_rules = 3 } }},
        .sections = &.{ .{ .label = "답 필요", .accent = true, .cards = &cards }, .{ .label = "하는 중", .cards = &.{} } },
        .notes = &.{.{ .label = "기억", .text = "배포는 금요일", .press = .{ .label = "고치기", .intent = .{ .chief_memory = 3 } } }},
        .epoch = 1,
    };
    try rebuild(&frame, props);
    const Want = struct {
        fn rect(f: *const list.Frame, want: list.Intent) !layout.UiRect {
            for (f.actions) |entry| if (std.meta.eql(entry.intent, want)) return f.tree.entries[f.tree.find(entry.id).?].rect;
            return error.NotShown;
        }
    };
    for ([_]list.Intent{ .{ .finish = 7 }, .{ .close = 7 }, .{ .chief_memory = 3 }, .{ .chief_rules = 3 } }) |want| {
        const r = try Want.rect(&frame, want);
        try testing.expect(r.x >= 0 and r.x + r.width <= 1200 and r.width > 0);
        try testing.expect(std.meta.eql(frame.hit(r.x + r.width / 2, r.y + r.height / 2).?.intent, want)); // 카드보다 그 위의 단추가 먼저다
    }
    const card = try Want.rect(&frame, .{ .open = 7 });
    try testing.expect(card.x >= 1200 - 340);
    try testing.expect(std.meta.eql(frame.hit(card.x + 6, card.y + 6).?.intent, list.Intent{ .open = 7 }));
    try testing.expect(frame.hit(400, 300) == null);
    // 접으면 오른쪽 칸이 없다.
    var folded = props;
    folded.panel_width = 0;
    folded.epoch = 2;
    try rebuild(&frame, folded);
    try testing.expectError(error.NotShown, Want.rect(&frame, .{ .open = 7 }));
    _ = try Want.rect(&frame, .{ .chief_rules = 3 });
}
