//! 사이드바 「작업」 목록의 그림과 누르는 자리 — 하나의 published UiNode 트리가 그리기·포인터·접근성을 함께 낸다.
//! 글자는 모두 복사해 든다(작업이 사라져도 끝난 프레임이 해제된 메모리를 가리키지 않게).
//!
//! 무엇을 어떤 순서로 놓을지는 `session/task_board.zig` 가 정하고, 여기서는 받은 줄을 그대로 놓는다. 계약: docs/task-list.md.
const std = @import("std");
const tree = @import("../ui/tree.zig");
const layout = @import("../ui/layout.zig");
const interaction = @import("../ui/interaction.zig");
const paint = @import("../ui/paint.zig");
const draw = @import("../draw.zig");
const tokens = @import("../tokens.zig");
const typography = @import("../ui/typography.zig");
const grapheme = @import("../../grapheme.zig");
const text_layout = @import("../text_layout.zig");
const width_rules = @import("../../width.zig");

pub const Mode = enum { tasks, workspaces };
/// 줄 앞의 상태 표시. 기호 하나가 상태 하나다 — 색만으로 가르지 않는다.
pub const Marker = enum {
    running,
    waiting,
    unread,
    idle,
    unknown,
    /// 새 작업의 AI 가 꺼졌다.
    stopped,

    pub fn glyph(self: Marker) []const u8 {
        return switch (self) {
            .running => "", // 도형으로 돈다(`Builder.spinner`)
            .waiting => "?",
            .unread => "", // 원은 도형으로 그린다
            .idle => "",
            .stopped => "■",
            .unknown => "·",
        };
    }
    /// 강조색(주황)은 **답 필요에만** 쓴다. 새 결과까지 같은 색이면 거기도 답해야 하는 줄로 읽힌다(처음 보는 사람의 평가, 2026-12-25).
    fn color(self: Marker) tokens.ColorRole {
        return switch (self) {
            .waiting => .terminal_bg, // 강조색 배지 위의 글자
            .unread => .diagnostic_info,
            .running => .git_added_fg,
            .idle, .unknown, .stopped => .muted_fg,
        };
    }
};
/// 어느 에이전트인가 — 둘째 줄 앞의 기호와 그 브랜드색. 없으면 빈 글.
pub const Agent = enum {
    none,
    claude,
    codex,

    pub fn glyph(self: Agent) []const u8 {
        return switch (self) {
            .none => "",
            .claude => "✶",
            .codex => "◆",
        };
    }
    pub fn color(self: Agent) tokens.ColorRole {
        return switch (self) {
            .none => .muted_fg,
            .claude => .agent_claude_fg,
            .codex => .agent_codex_fg,
        };
    }
};
pub const Intent = union(enum) { mode: Mode, new_task, open: u64, settle: u64, close: u64, restart: u64, changes: u64, finish: u64, tidy: u64, settled: bool, fold: u64, chief: u64, chief_rules: u64, chief_memory: u64, stop: u64, overview, pick: Pick, leftovers: bool, reopen: u64, past_sessions };
/// 고르는 창에 답한다 — 그 작업의 몇 번.
pub const Pick = struct { key: u64, number: u8 };
/// 줄 끝의 단추들. **칸이 따로다** — 같은 자리에서 ✓ 가 ✕ 로 바뀌면 치우려다 닫는다.
pub const Buttons = struct {
    /// 확인하고 치우기.
    settle: bool = false,
    /// 닫기(실행 중이면 묻는다). 늘 맨 끝 칸이다.
    close: bool = false,
};
pub const Task = struct {
    key: u64,
    marker: Marker,
    agent: Agent = .none,
    title: []const u8,
    /// 0 이 아니면 이름을 고치는 중 — 제목 자리를 이만큼(한두 줄) 비워 둔다. 글과 caret 은 host 가 그 위에 그린다.
    edit_lines: u8 = 0,
    /// 둘째 줄: 지난 시간·브랜치·하는 일.
    meta: []const u8,
    /// 셋째 줄(있을 때만): 나에게 물은 말이나 마지막 답.
    detail: []const u8 = "",
    selected: bool = false,
    buttons: Buttons = .{},
    /// 꺼진 작업 — 셋째 줄에 「다시 시작」 단추를 둔다.
    restart: bool = false,
    /// 다시 켜면 하던 대화를 잇는다(아니면 같은 할 일로 처음부터).
    resumes: bool = false,
};
/// 묶음 머리. `key` 가 있으면 눌러서 접고 편다(없으면 늘 펼쳐 있다 — 「답 필요」).
pub const Head = struct {
    label: []const u8,
    accent: bool = false,
    key: ?u64 = null,
    folded: bool = false,
    /// 접힌 묶음 안의 사정 — 모두 몇이고, 안 본 결과가 몇이고, 도는 것이 있나.
    count: u32 = 0,
    unread: u32 = 0,
    running: bool = false,
    /// 총괄 대화를 여는 단추를 둔다.
    offer_chief: bool = false,
    /// 총괄이 있는 프로젝트 — 머리가 곧 프로젝트 화면의 입구다. 작업 줄로는 서지 않는다.
    lead: ?Lead = null,

    pub const Lead = struct { key: u64, marker: Marker, selected: bool = false };
};
/// 멈춘 작업이 바꾼 것 — 그 작업 줄 바로 아래의 띠. 왼쪽을 누르면 변경을 보고, 오른쪽 단추는 합치기 목록을 연다.
pub const Result = struct {
    key: u64,
    files: []const u8 = "",
    added: []const u8 = "",
    removed: []const u8 = "",
    /// 있으면 하는 중이다 — 도는 표시와 이 글만 보이고 누를 것이 없다(누르는 사이 단추의 뜻이 바뀌지 않게).
    note: []const u8 = "",
    /// 합치기가 끝난 뒤의 다음 할 일. 있으면 왼쪽에 `note` 가, 오른쪽에 그 단추가 선다.
    next: Next = .none,
    selected: bool = false,

    pub const Next = enum { none, close, tidy };
};
/// 터미널이 없는 작업 폴더 하나. 누르면 그 폴더에서 이어 간다.
pub const Leftover = struct { key: u64, agent: Agent, title: []const u8, meta: []const u8 };
pub const Line = union(enum) {
    head: Head,
    task: Task,
    result: Result,
    settled: struct { label: []const u8, open: bool },
    /// 「남은 폴더」 머리와 그 줄.
    leftovers: struct { label: []const u8, open: bool },
    leftover: Leftover,
    /// 목록이 비었을 때의 안내.
    hint: []const u8,
    /// 맨 끝의 「이전 대화」 — 목록에 없는 대화를 찾는 입구.
    past: struct { label: []const u8, key: []const u8 },
};
pub const Labels = struct {
    tasks: []const u8,
    workspaces: []const u8,
    new_task: []const u8,
    /// 「새 작업」의 지금 단축키 표시(없으면 빈 글).
    new_task_key: []const u8 = "",
    settle: []const u8,
    close: []const u8,
    restart: []const u8 = "",
    resume_: []const u8 = "",
    changes: []const u8 = "",
    finish: []const u8 = "",
    tidy: []const u8 = "",
    chief: []const u8 = "",
};
pub const Props = struct {
    mode: Mode,
    width: f32,
    height: f32,
    /// 위 헤더(아이콘·검색 줄)가 끝나는 y.
    top: u32,
    nav_height: u32,
    row_height: u32,
    scale_milli: u32 = 1000,
    labels: Labels,
    lines: []const Line = &.{},
    /// 답을 기다리는 작업이 있나 — 카드 화면에 있어도 「작업」 탭이 강조색으로 알린다(수는 `labels.tasks` 에 든다).
    waiting: bool = false,
    scroll_offset: u32 = 0,
    epoch: u64,
};
const Entry = struct { id: u64, intent: Intent };
const TitleEntry = struct { id: u64, key: u64, selected: bool };
/// `tint` 가 있으면 `value` 를 이 토막들로 나눠 색을 달리 그린다.
const TextEntry = struct { id: u64, value: []const u8, role: typography.ChromeTextRole, bold: bool, centered: bool, tint: []const draw.Run = &.{} };

pub const Frame = struct {
    arena: std.heap.ArenaAllocator,
    tree: tree.UiRectTree = .{ .entries = &.{} },
    actions: []const Entry = &.{},
    texts: []const TextEntry = &.{},
    spinners: []const u64 = &.{},
    titles: []const TitleEntry = &.{},
    epoch: ?u64 = null,
    generation: u64 = 0,
    max_scroll: u32 = 0,
    scroll_offset: u32 = 0,
    scale_milli: u32 = 1000,

    pub fn init(a: std.mem.Allocator) Frame {
        return .{ .arena = .init(a) };
    }
    pub fn deinit(self: *Frame) void {
        self.arena.deinit();
        self.* = undefined;
    }
    pub fn invalidate(self: *Frame) void {
        self.epoch = null;
        self.actions = &.{};
        self.texts = &.{};
        self.spinners = &.{};
        self.titles = &.{};
        self.tree = .{ .entries = &.{} };
    }
    pub const Hit = struct { id: u64, intent: Intent };
    pub fn hit(self: *const Frame, x: f64, y: f64) ?Hit {
        if (self.epoch == null) return null;
        const action = interaction.hitAction(self.tree, x, y) orelse return null;
        for (self.actions) |entry| if (entry.id == action.id) return .{ .id = entry.id, .intent = entry.intent };
        return null;
    }

    pub fn rebuild(self: *Frame, p: Props) !void {
        errdefer self.invalidate();
        if (!std.math.isFinite(p.width) or !std.math.isFinite(p.height) or p.width < 0 or p.height < 0 or
            p.width > 1_000_000 or p.height > 1_000_000 or p.top > 1_000_000 or p.nav_height == 0 or p.nav_height > 1_000_000 or
            p.row_height == 0 or p.row_height > 1_000_000) return error.InvalidGeometry;
        var candidate = std.heap.ArenaAllocator.init(self.arena.child_allocator);
        errdefer candidate.deinit();
        const a = candidate.allocator();
        var b: Builder = .{ .a = a, .row = @floatFromInt(p.row_height) };
        const nav: f32 = @floatFromInt(p.nav_height);
        const top: f32 = @floatFromInt(p.top);

        var children: std.ArrayList(tree.UiNode) = .empty;
        try children.append(a, b.spacer(top));
        const tabs = try a.alloc(tree.UiNode, 2);
        const wide = @round(p.width * 0.62); // 「워크스페이스」가 기본 폭(180pt)에서 잘리지 않게
        tabs[0] = try b.tab(p.labels.tasks, .tasks, p.mode, nav, p.width - wide, p.waiting);
        tabs[1] = try b.tab(p.labels.workspaces, .workspaces, p.mode, nav, wide, false);
        try children.append(a, tree.container(.{ .id = b.id(), .direction = .row, .style = fixed(nav) }, tabs));

        var maximum: u32 = 0;
        var offset: u32 = 0;
        if (p.mode == .tasks) {
            const pad = @round(b.row / 3);
            try children.append(a, try b.newTask(p.labels, nav, pad, p.width));
            const viewport = @max(p.height - top - nav - nav, 0);
            var rows: std.ArrayList(tree.UiNode) = .empty;
            var content: f32 = 0;
            for (p.lines) |line| {
                const node = switch (line) {
                    .head => |h| try b.head(h, p.labels, pad, p.width, p.scale_milli),
                    .task => |t| try b.task(t, p.labels, pad, p.width),
                    .result => |r| try b.result(r, p.labels, pad, p.width, p.scale_milli),
                    .settled => |s| try b.settled(s.label, s.open, pad, p.width),
                    .leftovers => |s| try b.leftovers(s.label, s.open, pad, p.width),
                    .leftover => |l| try b.leftover(l, pad, p.width),
                    .hint => |h| try b.hint(h, pad),
                    .past => |x| try b.past(x.label, x.key, pad, p.width),
                };
                content += node.style.height.px;
                try rows.append(a, node);
            }
            const total: u32 = @intFromFloat(@min(@ceil(content), 100_000_000));
            maximum = total -| @as(u32, @intFromFloat(viewport));
            offset = @min(p.scroll_offset, maximum);
            try children.append(a, tree.scrollArea(.{
                .id = b.id(),
                .style = fixed(viewport),
                .scroll = .{ .offset_px = offset, .content_h_px = total, .first_item_origin_y_px = -@as(i32, @intCast(offset)) },
            }, rows.items));
        }
        try self.publish(&candidate, &b, children.items, .{ .width = p.width, .height = p.height, .epoch = p.epoch, .scale_milli = p.scale_milli, .max_scroll = maximum, .scroll_offset = offset });
    }

    pub const Published = struct { width: f32, height: f32, epoch: u64, scale_milli: u32, max_scroll: u32, scroll_offset: u32 };
    /// 지은 것을 한 번에 갈아 끼운다. `candidate` 는 지은 조각들의 arena 이고, 성공하면 이 프레임이 갖는다.
    pub fn publish(self: *Frame, candidate: *std.heap.ArenaAllocator, b: *Builder, children: []const tree.UiNode, p: Published) !void {
        const a = candidate.allocator();
        const root = tree.container(.{ .id = b.id(), .overflow = .clip }, children);
        const count: usize = @intCast(b.next - base);
        var published = try tree.build(root, .{ .root_size = .{ .width = p.width, .height = p.height }, .max_entries = count, .max_depth = 14 }, .{
            .entries = try a.alloc(tree.RectEntry, count),
            .items = try a.alloc(layout.Item, count),
            .flex_scratch = try a.alloc(layout.FlexScratch, count),
            .child_rects = try a.alloc(layout.UiRect, count),
        });
        self.generation +|= 1;
        published.generation = self.generation;
        self.arena.deinit();
        self.arena = candidate.*;
        self.tree = published;
        self.actions = b.actions.items;
        self.texts = b.texts.items;
        self.spinners = b.spinners.items;
        self.titles = b.titles.items;
        self.epoch = p.epoch;
        self.scale_milli = p.scale_milli;
        self.max_scroll = p.max_scroll;
        self.scroll_offset = p.scroll_offset;
    }

    /// 임시 그리기 저장소는 host 의 프레임 arena 것이다(보관하는 publication 이 아니다).
    /// `phase` 는 도는 표시의 위상(한 칸에 점 하나씩 돈다).
    pub fn view(self: *const Frame, a: std.mem.Allocator, hovered: ?u64, phase: u8, tk: *const tokens.Tokens) !draw.ChromeDraw {
        const state: interaction.InteractionState = .{ .hovered = hovered };
        const ops = try a.alloc(draw.Op, self.tree.entries.len * 2 + self.spinnerCapacity());
        const surface = try paint.paint(self.tree, state, tk, .sidebar, .{ .ops = ops });
        var n = surface.ops.len;
        for (self.tree.entries) |entry| {
            if (entry.visual != .text) continue;
            const visible = layout.intersectRect(entry.rect, entry.effective_clip orelse entry.rect);
            if (visible.width <= 0 or visible.height <= 0) continue;
            const label = for (self.texts) |text| {
                if (text.id == entry.id) break text;
            } else return error.MissingLabel;
            if (label.value.len == 0) continue;
            const runs = if (label.tint.len > 0) label.tint else one: {
                const only = try a.alloc(draw.Run, 1);
                only[0] = .{ .text = label.value, .bold = label.bold };
                break :one only;
            };
            const rect = pixelRect(entry.rect);
            const parent = if (entry.parent_index) |i| self.tree.entries[i] else entry;
            const color = if (parent.visual == .button) paint.resolveButton(parent.id, parent.visual.button, parent.action, state, tk).foreground else paint.resolveText(entry.visual.text).foreground;
            const line_h = typography.lineHeightPx(label.role, self.scale_milli);
            ops[n] = .{ .text = .{
                .origin = .{ .x = rect.x, .y = rect.y + @as(i32, @intCast((rect.h -| line_h) / 2)) },
                .runs = runs,
                .role = color,
                .text_role = label.role,
                .max_width_px = rect.w,
                .placement = if (label.centered) .{ .center_in_rect = rect } else .origin,
                .clip = pixelRect(visible),
                .above_scroll = true,
            } };
            n += 1;
        }
        n += self.spinnerOps(ops[n..], phase).len;
        return .{ .layer = .sidebar, .ops = ops[0..n] };
    }
    /// 도는 점들만(`view` 의 맨 끝과 같은 것). 위상이 넘어갈 때는 목록을 다시 그리지 않고 이것만 바꿔 놓는다. `out` 은 `spinnerCapacity` 만큼.
    pub fn spinnerOps(self: *const Frame, out: []draw.Op, phase: u8) []draw.Op {
        var n: usize = 0;
        for (self.spinners) |id| {
            const box = self.visibleSpinner(id) orelse continue;
            n += drawSpinner(out[n..], box, phase);
        }
        return out[0..n];
    }
    pub fn spinnerCapacity(self: *const Frame) usize {
        return self.spinners.len * spinner_dots;
    }
    /// 그 작업의 제목 줄(온전히 보일 때만) — 이름을 고치는 자리.
    pub fn titleRect(self: *const Frame, key: u64) ?layout.UiRect {
        for (self.titles) |title| if (title.key == key) return self.whole(title.id);
        return null;
    }
    pub fn isSelected(self: *const Frame, key: u64) bool {
        for (self.titles) |title| if (title.key == key) return title.selected;
        return false;
    }
    /// 온전히 보이는 도는 표시의 자리(굴러 나가 잘린 것은 null).
    fn visibleSpinner(self: *const Frame, id: u64) ?layout.UiRect {
        return self.whole(id);
    }
    fn whole(self: *const Frame, id: u64) ?layout.UiRect {
        const entry = self.tree.entries[self.tree.find(id) orelse return null];
        const shown = layout.intersectRect(entry.rect, entry.effective_clip orelse entry.rect);
        return if (entry.rect.width > 0 and shown.height == entry.rect.height and shown.width == entry.rect.width) entry.rect else null;
    }
    /// 지금 보이는 도는 표시가 있나 — 없으면 돌리려고 다시 그리지 않는다.
    pub fn spins(self: *const Frame) bool {
        for (self.spinners) |id| if (self.visibleSpinner(id) != null) return true;
        return false;
    }
};

/// 원을 따라 놓인 점들 가운데 머리가 가장 크고 뒤로 갈수록 작아진다. 위상 하나에 머리가 **점 반 칸**을 간다 — 한 칸(51°)씩 가면 뛰어 보인다.
/// 점마다 크기가 조금씩 자랐다 줄어 흐르는 것처럼 보이고, 한 바퀴가 카드 스피너의 파형 한 주기(14)와 같다.
pub const spinner_dots = 7;
pub const spinner_turn = spinner_dots * 2;
fn drawSpinner(out: []draw.Op, box: layout.UiRect, phase: u8) usize {
    const size = @min(box.width, box.height) * 0.7;
    const cx = box.x + size / 2;
    const cy = box.y + box.height / 2;
    const head = phase % spinner_turn;
    for (out[0..spinner_dots], 0..) |*op, i| {
        const behind = (head + spinner_turn - i * 2) % spinner_turn; // 머리에서 뒤로 반 칸 몇 개. 마지막 값은 머리가 반 칸 앞까지 온 점이다
        const coming = behind == spinner_turn - 1;
        const d = @max(size * @as(f32, if (coming) 0.21 else @max(0.3 - 0.03 * @as(f32, @floatFromInt(behind)), 0.12)), 1);
        const angle = std.math.tau * @as(f32, @floatFromInt(i)) / spinner_dots - std.math.pi / 2.0;
        const radius = size * 0.38;
        const rect = pixelRect(.{ .x = cx + @cos(angle) * radius - d / 2, .y = cy + @sin(angle) * radius - d / 2, .width = @max(@round(d), 1), .height = @max(@round(d), 1) });
        op.* = .{ .quad = .{ .rect = rect, .fill_role = if (coming or behind < 6) .git_added_fg else .muted_fg, .corner_radii = @splat(@intCast(rect.w / 2)) } };
    }
    return spinner_dots;
}

/// 긴 제목을 두 줄로 — 낱말 사이에서 가르고, 낱말 하나가 줄보다 길면 글자 사이에서 가른다. 둘째 줄도 넘치면 렌더러가 줄인다.
fn splitTitle(title: []const u8, cols: usize) struct { first: []const u8, rest: []const u8 = "" } {
    if (cols < 4 or text_layout.displayCols(title, null) <= cols) return .{ .first = title };
    var end: usize = 0;
    var space: usize = 0;
    while (end < title.len) {
        const next = grapheme.clusterEnd(title, end);
        if (text_layout.displayCols(title[0..next], null) > cols) break;
        if (title[end] == ' ') space = end;
        end = next;
    }
    if (end < title.len and title[end] == ' ') space = end;
    // 첫 줄이 반도 안 차게 가르느니 글자 사이에서 가른다.
    const cut = if (space * 2 >= end) space else end;
    return .{ .first = title[0..cut], .rest = std.mem.trimStart(u8, title[cut..], " ") };
}

fn fixed(height: f32) layout.UiStyle {
    return .{ .height = .{ .px = height }, .flex = .{ .shrink = 0 } };
}

const base: u64 = 0x5441534b00000000;
/// 프로젝트 화면(`project_overview.zig`)도 이것으로 짓는다.
pub const Builder = struct {
    a: std.mem.Allocator,
    row: f32,
    next: u64 = base,
    actions: std.ArrayList(Entry) = .empty,
    texts: std.ArrayList(TextEntry) = .empty,
    spinners: std.ArrayList(u64) = .empty,
    titles: std.ArrayList(TitleEntry) = .empty,

    pub fn id(self: *Builder) u64 {
        self.next += 1;
        return self.next;
    }
    pub fn spacer(self: *Builder, height: f32) tree.UiNode {
        return tree.container(.{ .id = self.id(), .style = fixed(height) }, &.{});
    }
    const TextOptions = struct { role: typography.ChromeTextRole = .body, tone: tree.TextTone = .primary, color: ?tokens.ColorRole = null, bold: bool = false, centered: bool = false, width: layout.UiLength = .auto };
    pub fn text(self: *Builder, value: []const u8, height: f32, o: TextOptions) !tree.UiNode {
        const node_id = self.id();
        const owned = try self.a.dupe(u8, value);
        try self.texts.append(self.a, .{ .id = node_id, .value = owned, .role = o.role, .bold = o.bold, .centered = o.centered });
        var style = fixed(height);
        style.width = o.width;
        return tree.text(.{ .id = node_id, .value = owned, .tone = o.tone, .paint = .{ .foreground = o.color }, .style = style });
    }
    pub fn action(self: *Builder, node_id: u64, intent: Intent) !tree.UiAction {
        try self.actions.append(self.a, .{ .id = node_id, .intent = intent });
        return .{ .id = node_id, .enabled = true };
    }
    pub fn button(self: *Builder, label: []const u8, value: []const u8, intent: Intent, style: layout.UiStyle, selected: bool, role: typography.ChromeTextRole, look: tree.PaintStyle) !tree.UiNode {
        const node_id = self.id();
        const act = try self.action(node_id, intent);
        const content = try self.a.alloc(tree.UiNode, 1);
        content[0] = try self.text(value, style.height.px, .{ .role = role, .centered = true, .bold = selected });
        return tree.buttonWithLabel(.{
            .id = node_id,
            .action = act,
            .variant = .ghost,
            .cursor = .press,
            .style = style,
            .paint = look,
            .semantics = .{ .role = .button, .label = try self.a.dupe(u8, label), .selected = selected, .focusable = true },
        }, content);
    }
    fn tab(self: *Builder, label: []const u8, mode: Mode, current: Mode, height: f32, width: f32, waiting: bool) !tree.UiNode {
        const inset = @round(self.row / 6);
        var style = fixed(height - inset * 2);
        style.width = .{ .px = @max(width - inset * 2, 0) };
        style.margin = .{ .left = inset, .right = inset, .top = inset, .bottom = inset };
        // 고르지 않은 탭은 흐리다 — 둘 다 밝으면 지금 어느 화면인지 바탕색만으로 읽어야 한다.
        return self.button(label, label, .{ .mode = mode }, style, mode == current, .control, .{
            .background = if (mode == current) .inset_bg else null,
            .foreground = if (waiting) .accent_bar else if (mode == current) .surface_fg else .muted_fg,
        });
    }
    /// 「＋ 새 작업 ⌘⇧N」 — 가운데 맞춘 빈 상자는 입력칸처럼 보여, 더하기 기호로 시작하고 단축키를 함께 가르친다.
    fn newTask(self: *Builder, labels: Labels, height: f32, pad: f32, width: f32) !tree.UiNode {
        const inset = @round(self.row / 6);
        const node_id = self.id();
        const act = try self.action(node_id, .new_task);
        const inner = height - inset * 2;
        const room = @max(width - pad * 4, 0);
        const plus = @round(self.row * 0.95);
        const key: f32 = if (labels.new_task_key.len == 0) 0 else @min(@round(self.row * 2.3), room / 2);
        const nodes = try self.a.alloc(tree.UiNode, 3);
        nodes[0] = try self.text("＋", inner, .{ .role = .control, .color = .accent_bar, .width = .{ .px = plus } });
        nodes[1] = try self.text(labels.new_task, inner, .{ .role = .control, .width = .{ .px = @max(room - plus - key, 0) } });
        nodes[2] = try self.text(labels.new_task_key, inner, .{ .role = .metadata, .tone = .muted, .width = .{ .px = key } });
        var style = fixed(inner);
        style.margin = .{ .left = pad, .right = pad, .top = inset, .bottom = inset };
        style.padding = .{ .left = pad, .right = pad };
        return tree.card(.{
            .id = node_id,
            .action = act,
            .cursor = .press,
            .direction = .row,
            .style = style,
            .paint = .{ .background = .tab_hover_bg, .border = .divider, .border_widths_px = @splat(1), .corner_radii_px = @splat(6) },
            .semantics = .{ .role = .button, .label = nodes[1].props.text.value, .focusable = true },
        }, nodes);
    }
    fn head(self: *Builder, h: Head, labels: Labels, pad: f32, width: f32, scale_milli: u32) !tree.UiNode {
        const height = @round(self.row * 1.4);
        const key = h.key orelse {
            const only = try self.a.alloc(tree.UiNode, 1);
            only[0] = try self.text(h.label, height, .{ .role = .metadata, .tone = if (h.accent) .accent else .muted, .bold = true });
            var plain = fixed(height);
            plain.padding = .{ .left = pad, .right = pad };
            return tree.container(.{ .id = self.id(), .style = plain }, only);
        };
        if (h.lead) |lead| return self.leadHead(h, key, lead, pad, width);
        const node_id = self.id();
        const act = try self.action(node_id, .{ .fold = key });
        const arrow = @round(self.row * 0.8);
        // 접었을 때만 안의 사정을 오른쪽에 보인다: 도는 표시 · 안 본 결과 · 작업 수.
        const spin: f32 = if (h.folded and h.running) self.row else 0;
        const dots: f32 = if (h.folded and h.unread > 0) @round(self.row * 1.6) else 0;
        const total: f32 = if (h.folded) @round(self.row * 1.2) else 0;
        const em = @as(f32, @floatFromInt(typography.token(.metadata).point_size)) * @as(f32, @floatFromInt(scale_milli)) / 1000;
        const chief: f32 = if (h.offer_chief) @min(@ceil(textEms(labels.chief) * em) + self.row * 0.8, width / 2) else 0;
        const nodes = try self.a.alloc(tree.UiNode, 6);
        nodes[0] = try self.text(if (h.folded) "▸" else "▾", height, .{ .role = .metadata, .tone = .muted, .width = .{ .px = arrow } });
        nodes[1] = try self.text(h.label, height, .{ .role = .metadata, .tone = .muted, .bold = true, .width = .{ .px = @max(width - pad * 2 - arrow - spin - dots - total - chief, 0) } });
        nodes[2] = if (spin > 0) try self.spinner(height, spin) else try self.text("", height, .{ .width = .{ .px = 0 } });
        nodes[3] = try self.text(if (dots > 0) try std.fmt.allocPrint(self.a, "● {d}", .{h.unread}) else "", height, .{ .role = .metadata, .color = .diagnostic_info, .width = .{ .px = dots } });
        nodes[4] = try self.text(if (total > 0) try std.fmt.allocPrint(self.a, "{d}", .{h.count}) else "", height, .{ .role = .metadata, .tone = .muted, .centered = true, .width = .{ .px = total } });
        nodes[5] = if (chief == 0) try self.text("", height, .{ .width = .{ .px = 0 } }) else button: {
            const inset = @round(height * 0.12);
            var small = fixed(height - inset * 2);
            small.width = .{ .px = chief };
            small.margin = .{ .top = inset };
            break :button try self.button(labels.chief, labels.chief, .{ .chief = key }, small, false, .metadata, .{ .background = .inset_bg, .foreground = .surface_fg, .border_widths_px = @splat(0), .corner_radii_px = @splat(4) });
        };
        var style = fixed(height);
        style.padding = .{ .left = pad, .right = pad };
        return tree.card(.{ .id = node_id, .action = act, .cursor = .press, .direction = .row, .style = style, .paint = flat(false), .semantics = .{ .role = .button, .label = nodes[1].props.text.value, .selected = !h.folded, .focusable = true } }, nodes);
    }
    /// 프로젝트의 표시 — 이름의 첫 글자를 넣은 네모. 작업 줄의 표시(원·물음표·도는 점)와 모양이 달라 한눈에 프로젝트로 읽힌다.
    pub fn emblem(self: *Builder, name: []const u8, height: f32, width: f32) !tree.UiNode {
        const d = @round(self.row * 1.1);
        const first = name[0..if (name.len == 0) 0 else grapheme.clusterEnd(name, 0)];
        const letter = if (first.len == 1) try std.ascii.allocUpperString(self.a, first) else first;
        const inside = try self.a.alloc(tree.UiNode, 1);
        inside[0] = try self.text(letter, d, .{ .role = .metadata, .color = .terminal_bg, .bold = true, .centered = true, .width = .{ .px = d } });
        const box = try self.a.alloc(tree.UiNode, 1);
        var style = fixed(d);
        style.width = .{ .px = d };
        style.margin = .{ .top = @round((height - d) / 2), .left = @round(self.row * 0.1) };
        box[0] = tree.card(.{ .id = self.id(), .style = style, .paint = .{ .background = .surface_fg, .border_widths_px = @splat(0), .corner_radii_px = @splat(@intFromFloat(@max(@round(d * 0.25), 1))) } }, inside); // 주황은 「답 필요」의 색이다
        var outer = fixed(height);
        outer.width = .{ .px = width };
        return tree.container(.{ .id = self.id(), .style = outer }, box);
    }
    /// 「▾ [S] shop  ?」 — 왼쪽 화살표는 접고 펴고, 나머지는 프로젝트 화면을 연다. 작업 줄보다 크고 굵어 프로젝트로 읽힌다.
    fn leadHead(self: *Builder, h: Head, key: u64, lead: Head.Lead, pad: f32, width: f32) !tree.UiNode {
        const height = @round(self.row * 1.9);
        const arrow_w = pad + @round(self.row * 0.8);
        const symbol_w = @round(self.row * 1.5);
        const mark_w = @round(self.row * 1.3);
        const total: f32 = if (h.folded) @round(self.row * 1.2) else 0;
        var arrow_style = fixed(height);
        arrow_style.width = .{ .px = arrow_w };
        const row = try self.a.alloc(tree.UiNode, 2);
        row[0] = try self.button(h.label, if (h.folded) "▸" else "▾", .{ .fold = key }, arrow_style, false, .metadata, .{ .foreground = .muted_fg, .border_widths_px = @splat(0) });
        const node_id = self.id();
        const act = try self.action(node_id, .{ .open = lead.key });
        const nodes = try self.a.alloc(tree.UiNode, 4);
        nodes[0] = try self.emblem(h.label, height, symbol_w);
        nodes[1] = try self.text(h.label, height, .{ .role = .control, .bold = true, .width = .{ .px = @max(width - arrow_w - symbol_w - total - mark_w - pad, 0) } });
        try self.titles.append(self.a, .{ .id = nodes[1].id, .key = lead.key, .selected = lead.selected });
        nodes[2] = try self.text(if (total > 0) try std.fmt.allocPrint(self.a, "{d}", .{h.count}) else "", height, .{ .role = .metadata, .tone = .muted, .centered = true, .width = .{ .px = total } });
        nodes[3] = try self.mark(lead.marker, height, mark_w);
        var style = fixed(height);
        style.width = .{ .px = @max(width - arrow_w - pad * 0.5, 0) };
        var look = flat(lead.selected);
        look.background = if (lead.selected) .tab_active_bg else .surface_bg;
        row[1] = tree.card(.{ .id = node_id, .action = act, .cursor = .press, .direction = .row, .style = style, .paint = look, .semantics = .{ .role = .button, .label = nodes[1].props.text.value, .selected = lead.selected, .focusable = true } }, nodes);
        return tree.container(.{ .id = self.id(), .direction = .row, .style = fixed(height) }, row);
    }
    /// 도는 표시가 설 빈 자리. 점은 `Frame.view` 가 도형으로 그린다 — 글자를 바꿔 돌리면 매번 목록 전체의 글자를 다시 계산한다.
    fn spinner(self: *Builder, height: f32, width: f32) !tree.UiNode {
        const node_id = self.id();
        try self.spinners.append(self.a, node_id);
        var style = fixed(height);
        style.width = .{ .px = width };
        return tree.container(.{ .id = node_id, .style = style }, &.{});
    }
    fn hint(self: *Builder, label: []const u8, pad: f32) !tree.UiNode {
        const height = @round(self.row * 1.2); // 여러 줄이 한 덩어리로 읽히게 붙인다
        const nodes = try self.a.alloc(tree.UiNode, 1);
        nodes[0] = try self.text(label, height, .{ .role = .metadata, .tone = .muted, .centered = true });
        var style = fixed(height);
        style.padding = .{ .left = pad, .right = pad };
        return tree.container(.{ .id = self.id(), .style = style }, nodes);
    }
    fn settled(self: *Builder, label: []const u8, open: bool, pad: f32, width: f32) !tree.UiNode {
        const height = @round(self.row * 1.4);
        const node_id = self.id();
        const act = try self.action(node_id, .{ .settled = !open });
        const nodes = try self.a.alloc(tree.UiNode, 2);
        nodes[0] = try self.text(if (open) "▾" else "▸", height, .{ .role = .metadata, .tone = .muted, .width = .{ .px = self.row } });
        nodes[1] = try self.text(label, height, .{ .role = .metadata, .tone = .muted, .width = .{ .px = @max(width - pad * 2 - self.row, 0) } });
        var style = fixed(height);
        style.padding = .{ .left = pad, .right = pad };
        return tree.card(.{ .id = node_id, .action = act, .cursor = .press, .direction = .row, .style = style, .paint = flat(false), .semantics = .{ .role = .button, .label = nodes[1].props.text.value, .focusable = true } }, nodes);
    }
    /// 「치운 작업」과 같은 머리 — 누르는 일만 다르다.
    fn leftovers(self: *Builder, label: []const u8, open: bool, pad: f32, width: f32) !tree.UiNode {
        const at = self.actions.items.len;
        const node = try self.settled(label, open, pad, width);
        self.actions.items[at].intent = .{ .leftovers = !open };
        return node;
    }
    /// 남은 폴더 한 줄: 제목, 그리고 저장소와 바뀐 양. 터미널이 없으니 상태 표시도 끝 단추도 없다.
    fn leftover(self: *Builder, l: Leftover, pad: f32, width: f32) !tree.UiNode {
        const line = self.row;
        const mark_w = @round(line * 1.1);
        const body_w = @max(width - pad * 2 - mark_w, 0);
        const node_id = self.id();
        const act = try self.action(node_id, .{ .reopen = l.key });
        const symbol_w = @round(line * 0.8);
        const second = try self.a.alloc(tree.UiNode, 2);
        second[0] = try self.text(l.agent.glyph(), line, .{ .role = .metadata, .color = l.agent.color(), .width = .{ .px = symbol_w } });
        second[1] = try self.text(l.meta, line, .{ .role = .metadata, .tone = .muted, .width = .{ .px = @max(body_w - symbol_w, 0) } });
        const texts = try self.a.alloc(tree.UiNode, 2);
        texts[0] = try self.text(l.title, line, .{ .tone = .muted, .width = .{ .px = body_w } });
        texts[1] = tree.container(.{ .id = self.id(), .direction = .row, .style = fixed(line) }, second);
        var body_style = fixed(line * 2);
        body_style.width = .{ .px = body_w };
        const cells = try self.a.alloc(tree.UiNode, 2);
        cells[0] = try self.text("", line, .{ .width = .{ .px = mark_w } });
        cells[1] = tree.container(.{ .id = self.id(), .style = body_style }, texts);
        var style = fixed(line * 2 + pad * 1.5);
        style.padding = .{ .left = pad, .right = pad, .top = @round(pad * 0.75), .bottom = @round(pad * 0.75) };
        return tree.card(.{
            .id = node_id,
            .action = act,
            .cursor = .press,
            .direction = .row,
            .align_items = .start,
            .style = style,
            .paint = flat(false),
            .semantics = .{ .role = .button, .label = try std.fmt.allocPrint(self.a, "{s}, {s}", .{ l.title, l.meta }), .focusable = true },
        }, cells);
    }
    /// 「↺ 이전 대화 ⌘⇧H」 — 치운 작업과 같은 크기의 흐린 줄. 자주 누르는 것이 아니라 단추처럼 세우지 않는다.
    fn past(self: *Builder, label: []const u8, key: []const u8, pad: f32, width: f32) !tree.UiNode {
        const height = @round(self.row * 1.6);
        const node_id = self.id();
        const act = try self.action(node_id, .past_sessions);
        const room = @max(width - pad * 2 - self.row, 0);
        const key_w: f32 = if (key.len == 0) 0 else @min(@round(self.row * 2.3), room / 2);
        const nodes = try self.a.alloc(tree.UiNode, 3);
        nodes[0] = try self.text("↺", height, .{ .role = .metadata, .tone = .muted, .width = .{ .px = self.row } });
        nodes[1] = try self.text(label, height, .{ .role = .metadata, .tone = .muted, .width = .{ .px = room - key_w } });
        nodes[2] = try self.text(key, height, .{ .role = .metadata, .tone = .muted, .width = .{ .px = key_w } });
        var style = fixed(height);
        style.padding = .{ .left = pad, .right = pad };
        return tree.card(.{ .id = node_id, .action = act, .cursor = .press, .direction = .row, .style = style, .paint = flat(false), .semantics = .{ .role = .button, .label = nodes[1].props.text.value, .focusable = true } }, nodes);
    }
    /// 작업 한 줄. 제목이 폭을 다 쓰게 끝 단추는 둘째 줄에 앉는다.
    ///
    ///   [표시] 제목 …………………………
    ///          ✶ 3분 · main        ✓
    ///          나에게 물은 말
    fn task(self: *Builder, t: Task, labels: Labels, pad: f32, width: f32) !tree.UiNode {
        const line = self.row;
        const mark_w = @round(line * 1.1);
        const body_w = @max(width - pad * 2 - mark_w, 0);
        // 이 폭에 들어갈 칸 수(한글은 두 칸). 글꼴이 좁으면 남을 뿐이고, 넓으면 렌더러가 끝을 줄인다.
        const title = splitTitle(t.title, @intFromFloat(@min(body_w / (line * 0.4), 400)));
        const editing = t.edit_lines > 0;
        const extra: usize = @intFromBool(if (editing) t.edit_lines > 1 else title.rest.len > 0);
        const lines: usize = 2 + extra + @intFromBool(t.restart or t.detail.len > 0);
        const inner = line * @as(f32, @floatFromInt(lines));
        const height = inner + pad * 1.5;
        const waiting = t.marker == .waiting;
        const back: tokens.ColorRole = if (t.selected) .tab_active_bg else .surface_bg; // 밝은 줄은 지금 연 것 하나뿐이다

        const node_id = self.id();
        const act = try self.action(node_id, .{ .open = t.key });

        const symbol_w: f32 = if (t.agent == .none) 0 else @round(line * 0.8);
        const button_w = @round(line);
        const any = t.buttons.settle or t.buttons.close;
        const slots: f32 = if (any) button_w * 2 else 0; // 하나만 보여도 두 칸을 비워 자리가 안 바뀐다
        const second = try self.a.alloc(tree.UiNode, if (any) 4 else 2);
        second[0] = try self.text(t.agent.glyph(), line, .{ .role = .metadata, .color = t.agent.color(), .width = .{ .px = symbol_w } });
        second[1] = try self.text(t.meta, line, .{ .role = .metadata, .tone = .muted, .width = .{ .px = @max(body_w - symbol_w - slots, 0) } });
        if (any) for ([_]bool{ t.buttons.settle, t.buttons.close }, second[2..4], 0..) |shown, *slot, i| {
            var style = fixed(line);
            style.width = .{ .px = button_w };
            // 바탕을 줄과 같게 — 평소에는 글자만 보이고, 올리면 단추가 된다.
            slot.* = if (!shown) tree.container(.{ .id = self.id(), .style = style }, &.{}) else try self.button(if (i == 0) labels.settle else labels.close, if (i == 0) "✓" else "✕", if (i == 0) .{ .settle = t.key } else .{ .close = t.key }, style, false, .metadata, .{ .background = back, .foreground = .muted_fg, .border_widths_px = @splat(0), .corner_radii_px = @splat(4) });
        };
        const texts = try self.a.alloc(tree.UiNode, lines);
        const bold = waiting or t.marker == .unread or t.selected;
        texts[0] = try self.text(if (editing) "" else title.first, line, .{ .bold = bold, .width = .{ .px = body_w } });
        if (extra > 0) texts[1] = try self.text(if (editing) "" else title.rest, line, .{ .bold = bold, .width = .{ .px = body_w } });
        try self.titles.append(self.a, .{ .id = texts[0].id, .key = t.key, .selected = t.selected });
        texts[1 + extra] = tree.container(.{ .id = self.id(), .direction = .row, .style = fixed(line) }, second);
        if (t.restart) {
            var style = fixed(line);
            style.width = .{ .px = @min(@round(line * 5), body_w) };
            const word = if (t.resumes) labels.resume_ else labels.restart;
            const label = try std.fmt.allocPrint(self.a, "↻ {s}", .{word});
            texts[2 + extra] = try self.button(word, label, .{ .restart = t.key }, style, false, .metadata, .{ .background = .inset_bg, .foreground = .surface_fg, .border_widths_px = @splat(0), .corner_radii_px = @splat(4) });
        } else if (t.detail.len > 0) texts[2 + extra] = try self.text(t.detail, line, .{ .role = .metadata, .tone = if (waiting) .primary else .muted, .width = .{ .px = body_w } });
        var body_style = fixed(inner);
        body_style.width = .{ .px = body_w };

        const cells = try self.a.alloc(tree.UiNode, 2);
        cells[0] = try self.mark(t.marker, line, mark_w);
        cells[1] = tree.container(.{ .id = self.id(), .style = body_style }, texts);
        var style = fixed(height);
        style.padding = .{ .left = pad, .right = pad, .top = @round(pad * 0.75), .bottom = @round(pad * 0.75) };
        var look = flat(t.selected);
        look.background = back;
        return tree.card(.{
            .id = node_id,
            .action = act,
            .cursor = .press,
            .direction = .row,
            .align_items = .start,
            .style = style,
            .paint = look,
            .semantics = .{ .role = .button, .label = try std.fmt.allocPrint(self.a, "{s}, {s}, {s}", .{ t.title, t.meta, t.detail }), .selected = t.selected, .focusable = true },
        }, cells);
    }
    /// 결과 띠. 제목 아래로 들여 쓰지 않고 폭을 다 쓴다 — 기본 폭(180pt)에 「파일 3 +340 −12」와 단추가 함께 들어가야 한다(그래서
    /// 가운뎃점 대신 색으로 가른다). 모자라면 파일 수부터 뺀다. 잘린 숫자는 틀린 숫자로 읽힌다.
    fn result(self: *Builder, r: Result, labels: Labels, pad: f32, width: f32, scale_milli: u32) !tree.UiNode {
        const height = @round(self.row * 1.15);
        const inner_w = @max(width - pad * 2, 0);
        const inset = @round(self.row * 0.3);
        var outer = fixed(height + @round(pad * 0.75));
        outer.padding = .{ .left = pad, .right = pad, .bottom = @round(pad * 0.75) };
        const look: tree.PaintStyle = .{ .background = .inset_bg, .border_widths_px = @splat(0), .corner_radii_px = @splat(4) };
        const bar = try self.a.alloc(tree.UiNode, 1);
        const nodes = try self.a.alloc(tree.UiNode, 2);
        if (r.note.len > 0 and r.next == .none) {
            const spin = @round(self.row * 1.1);
            var style = fixed(height);
            style.padding = .{ .left = inset };
            nodes[0] = try self.spinner(height, spin);
            nodes[1] = try self.text(r.note, height, .{ .role = .metadata, .tone = .muted, .width = .{ .px = @max(inner_w - inset - spin, 0) } });
            bar[0] = tree.card(.{ .id = self.id(), .direction = .row, .style = style, .paint = look }, nodes);
            return tree.card(.{ .id = self.id(), .style = outer, .paint = flat(r.selected) }, bar);
        }
        const em = @as(f32, @floatFromInt(typography.token(.metadata).point_size)) * @as(f32, @floatFromInt(scale_milli)) / 1000;
        const label = switch (r.next) {
            .none => labels.finish,
            .close => labels.close,
            .tidy => labels.tidy,
        };
        const press: Intent = switch (r.next) {
            .none => .{ .finish = r.key },
            .close => .{ .close = r.key },
            .tidy => .{ .tidy = r.key },
        };
        const button_w = @min(@ceil(textEms(label) * em) + inset * 1.5, inner_w);
        const left_w = inner_w - button_w;
        const room = @max(left_w - inset * 0.5, 0);

        var right = fixed(height);
        right.width = .{ .px = button_w };
        var left = fixed(height);
        left.width = .{ .px = left_w };
        left.padding = .{ .left = inset * 0.5 };
        if (r.next != .none) {
            const said = try self.a.alloc(tree.UiNode, 1);
            said[0] = try self.text(r.note, height, .{ .role = .metadata, .color = if (r.next == .tidy) .git_deleted_fg else .git_added_fg, .width = .{ .px = room } });
            nodes[0] = tree.card(.{ .id = self.id(), .direction = .row, .style = left, .paint = look }, said);
            nodes[1] = try self.button(label, label, press, right, false, .metadata, .{ .background = .tab_hover_bg, .foreground = .surface_fg, .border_widths_px = @splat(0), .corner_radii_px = @splat(4) });
            bar[0] = tree.container(.{ .id = self.id(), .direction = .row, .style = fixed(height) }, nodes);
            return tree.card(.{ .id = self.id(), .style = outer, .paint = flat(r.selected) }, bar);
        }

        const node_id = self.id();
        const act = try self.action(node_id, .{ .changes = r.key });
        const all = [_]draw.Run{ .{ .text = r.files, .role = .surface_fg }, .{ .text = " " }, .{ .text = r.added, .role = .git_added_fg }, .{ .text = " " }, .{ .text = r.removed, .role = .git_deleted_fg } };
        var used: f32 = 0;
        for (all) |run| used += textEms(run.text) * em;
        const tint = try self.a.dupe(draw.Run, if (used <= room) &all else all[2..]);
        var value: std.ArrayList(u8) = .empty;
        for (tint) |*run| {
            run.text = try self.a.dupe(u8, run.text); // 프레임이 끝난 뒤에도 그린다
            try value.appendSlice(self.a, run.text);
        }
        const inside = try self.a.alloc(tree.UiNode, 1);
        inside[0] = try self.text(value.items, height, .{ .role = .metadata, .width = .{ .px = room } });
        self.texts.items[self.texts.items.len - 1].tint = tint;
        nodes[0] = tree.card(.{
            .id = node_id,
            .action = act,
            .cursor = .press,
            .direction = .row,
            .style = left,
            .paint = look,
            .semantics = .{ .role = .button, .label = try std.fmt.allocPrint(self.a, "{s}: {s} · {s} {s}", .{ labels.changes, r.files, r.added, r.removed }), .focusable = true },
        }, inside);
        nodes[1] = try self.button(label, label, press, right, false, .metadata, .{ .background = .tab_hover_bg, .foreground = .surface_fg, .border_widths_px = @splat(0), .corner_radii_px = @splat(4) });
        bar[0] = tree.container(.{ .id = self.id(), .direction = .row, .style = fixed(height) }, nodes);
        return tree.card(.{ .id = self.id(), .style = outer, .paint = flat(r.selected) }, bar);
    }
    /// 글의 어림 폭(글자 크기의 배수). 여기서는 글꼴을 모른다 — 등폭 글꼴의 한 칸을 0.605 로, 한글은 두 칸으로 센다(실제 화면이 그렇다).
    pub fn textEms(value: []const u8) f32 {
        var ems: f32 = 0;
        var it = (std.unicode.Utf8View.init(value) catch return 0).iterator();
        while (it.nextCodepoint()) |cp| ems += 0.605 * @as(f32, @floatFromInt(@max(width_rules.cellWidth(cp), 1)));
        return ems;
    }
    /// 줄 앞 표시. 답 필요만 색을 채운 배지다.
    pub fn mark(self: *Builder, marker: Marker, line: f32, width: f32) !tree.UiNode {
        if (marker == .running) return self.spinner(line, width);
        if (marker != .waiting and marker != .unread) return self.text(marker.glyph(), line, .{ .role = .metadata, .color = marker.color(), .width = .{ .px = width } });
        // 답 필요 = 물음표 배지, 새 결과 = 작은 원. 크기도 달라 색을 못 가려도 구별된다.
        const waiting = marker == .waiting;
        const d = @round(line * @as(f32, if (waiting) 0.8 else 0.5));
        const inside = try self.a.alloc(tree.UiNode, if (waiting) 1 else 0);
        if (waiting) inside[0] = try self.text(marker.glyph(), d, .{ .role = .overline, .color = marker.color(), .bold = true, .centered = true, .width = .{ .px = d } });
        const badge = try self.a.alloc(tree.UiNode, 1);
        var style = fixed(d);
        style.width = .{ .px = d };
        style.margin = .{ .top = @round((line - d) / 2), .left = if (waiting) 0 else @round(line * 0.15) };
        badge[0] = tree.card(.{ .id = self.id(), .style = style, .paint = .{ .background = if (waiting) .accent_bar else marker.color(), .border_widths_px = @splat(0), .corner_radii_px = @splat(@intFromFloat(d / 2)) } }, inside);
        var box = fixed(line);
        box.width = .{ .px = width };
        return tree.container(.{ .id = self.id(), .style = box }, badge);
    }
    /// 카드 테두리 없는 목록 행. 지금 보고 있는 작업만 바탕을 깐다.
    fn flat(selected: bool) tree.PaintStyle {
        return .{ .background = if (selected) .tab_active_bg else .surface_bg, .border_widths_px = @splat(0), .corner_radii_px = @splat(6) };
    }
};
fn pixelRect(r: layout.UiRect) draw.Rect {
    return .{ .x = @intFromFloat(@round(r.x)), .y = @intFromFloat(@round(r.y)), .w = @intFromFloat(@max(@round(r.width), 0)), .h = @intFromFloat(@max(@round(r.height), 0)) };
}

fn sample(lines: []const Line) Props {
    return .{ .mode = .tasks, .width = 220, .height = 600, .top = 60, .nav_height = 34, .row_height = 20, .labels = .{ .tasks = "작업", .workspaces = "워크스페이스", .new_task = "새 작업", .new_task_key = "⌘⇧N", .settle = "치우기", .close = "닫기", .changes = "변경 보기", .finish = "합치기", .tidy = "Ask AI" }, .lines = lines, .epoch = 1 };
}
fn center(f: *const Frame, want: Intent) !struct { x: f64, y: f64 } {
    for (f.actions) |entry| if (std.meta.eql(entry.intent, want)) {
        const r = f.tree.entries[f.tree.find(entry.id).?].rect;
        return .{ .x = r.x + r.width / 2, .y = r.y + r.height / 2 };
    };
    return error.MissingAction;
}

test "task list UI: 줄은 작업을 열고 끝 단추는 치우며 머리와 빈자리는 아무것도 하지 않는다" {
    var f = Frame.init(std.testing.allocator);
    defer f.deinit();
    const lines = [_]Line{
        .{ .head = .{ .label = "답 필요 1", .accent = true } },
        .{ .task = .{ .key = 7, .marker = .waiting, .agent = .claude, .title = "로그인", .meta = "main · 방금", .detail = "A로 할까요?", .buttons = .{ .settle = true } } },
        .{ .head = .{ .label = "maru" } },
        .{ .task = .{ .key = 9, .marker = .idle, .title = "문서", .meta = "main", .selected = true, .buttons = .{ .close = true }, .restart = true } },
        .{ .settled = .{ .label = "치운 작업 3", .open = false } },
        .{ .leftovers = .{ .label = "남은 폴더 1", .open = true } },
        .{ .leftover = .{ .key = 11, .agent = .codex, .title = "로그인", .meta = "maru · 파일 2개 바뀜" } },
        .{ .past = .{ .label = "이전 대화", .key = "⌘⇧H" } },
    };
    try f.rebuild(sample(&lines));
    for ([_]Intent{ .{ .mode = .workspaces }, .new_task, .{ .settle = 7 }, .{ .close = 9 }, .{ .restart = 9 }, .{ .settled = true }, .{ .leftovers = false }, .{ .reopen = 11 }, .past_sessions }) |want| {
        const c = try center(&f, want);
        try std.testing.expectEqualDeep(want, f.hit(c.x, c.y).?.intent);
    }
    // 줄의 왼쪽(표시·제목)은 여는 자리다.
    const settle = try center(&f, .{ .settle = 7 });
    try std.testing.expectEqualDeep(Intent{ .open = 7 }, f.hit(20, settle.y).?.intent);
    try std.testing.expect(f.hit(100, 599) == null);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gray: @FieldType(tokens.ThemeColors, "foreground") = .{ .r = 80, .g = 80, .b = 80 };
    const tk = tokens.Tokens.rich(.{ .foreground = gray, .sidebar_background = gray, .sidebar_foreground = gray, .sidebar_active = gray, .search_match = gray, .search_match_current = gray, .selection = gray, .cursor = gray, .terminal_background = gray, .accent = gray, .diff_added = gray, .diff_removed = gray });
    const drawn = try f.view(arena.allocator(), null, 0, &tk);
    var texts: usize = 0;
    for (drawn.ops) |op| if (op == .text) {
        texts += 1;
    };
    // 탭 2 · 새 작업 3 · 머리 2 · 첫 줄 6(표시·제목·기호·둘째 줄·단추·물은 말) · 둘째 줄 4(표시·기호 없음 · 다시 시작) · 치운 작업 2 · 남은 폴더 2 · 그 줄 3(제목·기호·둘째 줄) · 이전 대화 3.
    try std.testing.expectEqual(@as(usize, 27), texts);
}

test "task list UI: 긴 제목은 낱말 사이에서 두 줄로 갈린다" {
    try std.testing.expectEqualStrings("짧은 일", splitTitle("짧은 일", 18).first);
    const two = splitTitle("결제 실패 시 재시도 화면 고치기", 18);
    try std.testing.expectEqualStrings("결제 실패 시", two.first);
    try std.testing.expectEqualStrings("재시도 화면 고치기", two.rest);
    // 띄어쓰기가 없거나 너무 앞에 있으면 글자 사이에서 — 한글을 반으로 자르지 않는다.
    const glued = splitTitle("가 나다라마바사아자차카타파하", 10);
    try std.testing.expectEqualStrings("가 나다라", glued.first);
    try std.testing.expect(std.unicode.utf8ValidateSlice(glued.rest) and glued.rest.len > 0);
    try std.testing.expectEqualStrings("", splitTitle("", 18).rest);
}

test "task list UI: 묶음 머리는 접고 펴며, 도는 표시는 보일 때만 돌고 위상만 바꾼다" {
    var f = Frame.init(std.testing.allocator);
    defer f.deinit();
    const open = [_]Line{
        .{ .head = .{ .label = "답 필요 1", .accent = true } },
        .{ .head = .{ .label = "maru", .key = 5 } },
        .{ .task = .{ .key = 9, .marker = .running, .title = "문서", .meta = "main" } },
    };
    try f.rebuild(sample(&open));
    const at = try center(&f, .{ .fold = 5 });
    try std.testing.expectEqualDeep(Intent{ .fold = 5 }, f.hit(at.x, at.y).?.intent);
    try std.testing.expect(f.hit(at.x, at.y - 28) == null); // 「답 필요」 머리는 접히지 않는다
    try std.testing.expect(f.spins());
    // 위상마다 모양이 다르고, 한 번에 많이 바뀌지 않으며(가장 큰 점과 가장 작은 점의 차이의 절반까지), 한 바퀴 뒤 제자리로 온다.
    const box: layout.UiRect = .{ .x = 0, .y = 0, .width = 200, .height = 200 };
    var out: [spinner_turn + 1][spinner_dots]draw.Op = undefined;
    for (&out, 0..) |*ops, phase| try std.testing.expectEqual(@as(usize, spinner_dots), drawSpinner(ops, box, @intCast(phase)));
    var biggest: u32 = 0;
    for (out[0..spinner_turn], out[1..]) |now, next| {
        var moved = false;
        for (now, next) |x, y| {
            const step = @max(x.quad.rect.w, y.quad.rect.w) - @min(x.quad.rect.w, y.quad.rect.w);
            moved = moved or step > 0;
            biggest = @max(biggest, step);
        }
        try std.testing.expect(moved);
    }
    const range = out[0][0].quad.rect.w - out[0][3].quad.rect.w; // 머리 − 꼬리
    try std.testing.expect(biggest * 2 <= range + 1);
    try std.testing.expectEqualDeep(out[0], out[spinner_turn]);
    // 접으면 안의 도는 것이 머리에 남고, 도는 것이 없으면 돌지 않는다.
    var folded = [_]Line{.{ .head = .{ .label = "maru", .key = 5, .folded = true, .count = 3, .unread = 1, .running = true } }};
    try f.rebuild(sample(&folded));
    try std.testing.expect(f.spins());
    folded[0].head.running = false;
    try f.rebuild(sample(&folded));
    try std.testing.expect(!f.spins());
}

test "task list UI: 결과 띠는 왼쪽이 변경 보기, 오른쪽이 합치기이고, 하는 중이면 누를 것이 없다" {
    var f = Frame.init(std.testing.allocator);
    defer f.deinit();
    var lines = [_]Line{
        .{ .task = .{ .key = 7, .marker = .idle, .title = "로그인", .meta = "방금", .selected = true } },
        .{ .result = .{ .key = 7, .files = "파일 3", .added = "+40", .removed = "−12", .selected = true } },
    };
    var p = sample(&lines);
    p.width = 180; // 기본 폭
    try f.rebuild(p);
    for ([_]Intent{ .{ .changes = 7 }, .{ .finish = 7 }, .{ .open = 7 } }) |want| {
        const at = try center(&f, want);
        try std.testing.expectEqualDeep(want, f.hit(at.x, at.y).?.intent);
    }
    const last = struct {
        fn shown(frame: *const Frame) []const u8 {
            for (frame.texts) |text| if (text.tint.len > 0) return text.value;
            return "";
        }
    }.shown;
    try std.testing.expectEqualStrings("파일 3 +40 −12", last(&f));
    lines[1].result.added = "+340";
    try f.rebuild(p);
    try std.testing.expectEqualStrings("파일 3 +340 −12", last(&f));
    // 자리가 모자라면 파일 수를 빼고 숫자는 온전히 둔다.
    lines[1].result.files = "파일 128";
    lines[1].result.added = "+9120";
    lines[1].result.removed = "−4870";
    try f.rebuild(p);
    try std.testing.expectEqualStrings("+9120 −4870", last(&f));
    lines[1].result.note = "합치는 중…";
    try f.rebuild(p);
    try std.testing.expect(f.spins());
    for (f.actions) |entry| try std.testing.expect(entry.intent != .changes and entry.intent != .finish);
    // 끝난 뒤에는 다음 할 일 하나만 남는다.
    for ([_]struct { Result.Next, Intent }{ .{ .close, .{ .close = 7 } }, .{ .tidy, .{ .tidy = 7 } } }) |want| {
        lines[1].result.next = want[0];
        lines[0].task.buttons.close = false;
        try f.rebuild(p);
        const at = try center(&f, want[1]);
        try std.testing.expectEqualDeep(want[1], f.hit(at.x, at.y).?.intent);
        try std.testing.expect(!f.spins());
        for (f.actions) |entry| try std.testing.expect(entry.intent != .changes and entry.intent != .finish);
    }
}

test "task list UI: 길면 목록만 굴러가고 굴러 나간 줄은 눌리지 않는다" {
    var f = Frame.init(std.testing.allocator);
    defer f.deinit();
    var lines: [40]Line = undefined;
    for (&lines, 0..) |*line, i| line.* = .{ .task = .{ .key = i + 1, .marker = .idle, .title = "t", .meta = "m" } };
    var p = sample(&lines);
    try f.rebuild(p);
    try std.testing.expect(f.max_scroll > 0);
    try std.testing.expectEqualDeep(Intent.new_task, f.hit(110, 60 + 34 + 17).?.intent);
    const list_top: f64 = 60 + 34 + 34;
    try std.testing.expectEqual(@as(u64, 1), f.hit(110, list_top + 5).?.intent.open);
    p.scroll_offset = 100_000;
    try f.rebuild(p);
    try std.testing.expectEqual(f.max_scroll, f.scroll_offset);
    try std.testing.expect(f.hit(110, list_top + 5).?.intent.open > 1);
    try std.testing.expectEqualDeep(Intent.new_task, f.hit(110, 60 + 34 + 17).?.intent);
    // 워크스페이스 화면에서는 위 탭 둘만 있다.
    p.mode = .workspaces;
    try f.rebuild(p);
    try std.testing.expect(f.hit(110, 60 + 34 + 17) == null);
    try std.testing.expectEqualDeep(Intent{ .mode = .tasks }, f.hit(40, 60 + 17).?.intent);
    p.width = std.math.nan(f32);
    try std.testing.expectError(error.InvalidGeometry, f.rebuild(p));
    try std.testing.expect(f.hit(40, 77) == null);
}
