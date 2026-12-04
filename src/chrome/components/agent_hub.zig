//! The fixed sidebar navigation and agent overview share one published UiNode tree for paint,
//! pointer dispatch and accessibility. Strings are copied so provider/task teardown cannot leave
//! a completed frame pointing into freed transcript or request storage.
const std = @import("std");
const tree = @import("../ui/tree.zig");
const layout = @import("../ui/layout.zig");
const interaction = @import("../ui/interaction.zig");
const paint = @import("../ui/paint.zig");
const draw = @import("../draw.zig");
const tokens = @import("../tokens.zig");
const Role = @import("../../agent_role.zig").Role;
const Provider = @import("../../agent_role.zig").Provider;
pub const fixed_rows = 10;

pub const View = enum { agents, workspaces };
pub const Intent = union(enum) { agents, workspaces, start: Role, select_provider: struct { role: Role, provider: Provider }, open: Role, stop: Role, focus_surface: u64 };
pub const Labels = struct { agents: []const u8, workspaces: []const u8, start: []const u8, open: []const u8, stop: []const u8, panes: []const u8 };
pub const Agent = struct { provider: Provider = .claude, title: []const u8, detail: []const u8, can_start: bool = true, can_open: bool = false, can_stop: bool = false };
pub const Pane = struct { surface: u64, caption: []const u8 };
pub const Props = struct {
    width: f32,
    height: f32,
    top: u32,
    nav_height: u32,
    row_height: u32,
    view: View,
    epoch: u64,
    labels: Labels,
    agents: [2]Agent,
    task_summary: []const u8,
    panes: []const Pane = &.{},
    scroll_offset: u32 = 0,
};
const Entry = struct { id: u64, intent: Intent };
const TextEntry = struct { id: u64, value: []const u8 };

pub const Frame = struct {
    arena: std.heap.ArenaAllocator,
    tree: tree.UiRectTree = .{ .entries = &.{} },
    actions: []const Entry = &.{},
    texts: []const TextEntry = &.{},
    epoch: ?u64 = null,
    generation: u64 = 0,
    max_scroll: u32 = 0,
    scroll_offset: u32 = 0,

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
        self.tree = .{ .entries = &.{} };
    }
    pub fn hit(self: *const Frame, x: f64, y: f64, epoch: u64) ?Intent {
        if (self.epoch == null or self.epoch.? != epoch) return null;
        const action = interaction.hitAction(self.tree, x, y) orelse return null;
        for (self.actions) |entry| if (entry.id == action.id) return entry.intent;
        return null;
    }
    pub fn rebuild(self: *Frame, p: Props) !void {
        errdefer self.invalidate();
        if (!std.math.isFinite(p.width) or !std.math.isFinite(p.height) or p.width < 0 or p.height < 0 or
            p.width > 1_000_000 or p.height > 1_000_000 or p.top > 1_000_000 or p.nav_height == 0 or p.nav_height > 1_000_000 or
            p.row_height == 0 or p.row_height > 1_000_000) return error.InvalidGeometry;
        if (self.generation == std.math.maxInt(u64)) return error.GenerationExhausted;
        var candidate = std.heap.ArenaAllocator.init(self.arena.child_allocator);
        errdefer candidate.deinit();
        const a = candidate.allocator();
        var b: Builder = .{ .a = a };
        const navigation = try a.alloc(tree.UiNode, 2);
        navigation[0] = try b.button(p.labels.agents, .agents, true, @floatFromInt(p.nav_height), p.view == .agents, 0.5);
        navigation[1] = try b.button(p.labels.workspaces, .workspaces, true, @floatFromInt(p.nav_height), p.view == .workspaces, 0.5);
        var children: std.ArrayList(tree.UiNode) = .empty;
        try children.append(a, tree.container(.{ .id = b.id(), .style = .{ .height = .{ .px = @floatFromInt(p.top) }, .flex = .{ .shrink = 0 } } }, &.{}));
        try children.append(a, tree.container(.{ .id = b.id(), .direction = .row, .style = .{ .height = .{ .px = @floatFromInt(p.nav_height) }, .flex = .{ .shrink = 0 } } }, navigation));
        const row: f32 = @floatFromInt(p.row_height);
        var maximum: u32 = 0;
        var offset: u32 = 0;
        if (p.view == .agents) {
            for (p.agents, 0..) |agent, i| {
                const role: Role = @fromBackingInt(@intCast(i));
                const body = try a.alloc(tree.UiNode, 4);
                body[0] = try b.text(agent.title, row, .primary);
                body[1] = try b.text(agent.detail, row, .muted);
                const choices = try a.alloc(tree.UiNode, 2);
                for ([_]Provider{ .claude, .codex }, choices) |provider, *choice| {
                    choice.* = try b.button(provider.label(), .{ .select_provider = .{ .role = role, .provider = provider } }, agent.can_start, row, agent.provider == provider, 0.5);
                }
                body[2] = tree.container(.{ .id = b.id(), .direction = .row, .style = .{ .height = .{ .px = row }, .flex = .{ .shrink = 0 } } }, choices);
                const actions = try a.alloc(tree.UiNode, 3);
                actions[0] = try b.button(p.labels.start, .{ .start = role }, agent.can_start, row, false, 1.0 / 3.0);
                actions[1] = try b.button(p.labels.open, .{ .open = role }, agent.can_open, row, false, 1.0 / 3.0);
                actions[2] = try b.button(p.labels.stop, .{ .stop = role }, agent.can_stop, row, false, 1.0 / 3.0);
                body[3] = tree.container(.{ .id = b.id(), .direction = .row, .style = .{ .height = .{ .px = row }, .flex = .{ .shrink = 0 } } }, actions);
                try children.append(a, tree.card(.{ .id = b.id(), .style = .{ .height = .{ .px = row * 4 }, .flex = .{ .shrink = 0 } } }, body));
            }
            try children.append(a, try b.text(p.task_summary, row, .muted));
            try children.append(a, try b.text(p.labels.panes, row, .primary));
            const reserved: f64 = @as(f64, @floatFromInt(p.top)) + @as(f64, @floatFromInt(p.nav_height)) + row * fixed_rows;
            const viewport: u32 = @intFromFloat(@max(@as(f64, p.height) - reserved, 0));
            const content = std.math.mul(u32, std.math.cast(u32, p.panes.len) orelse return error.TooManyPanes, p.row_height) catch return error.TooManyPanes;
            maximum = content -| viewport;
            offset = @min(p.scroll_offset, maximum);
            const first = @min(p.panes.len, offset / p.row_height);
            const end = @min(p.panes.len, first +| (viewport / p.row_height + 2));
            const rows = try a.alloc(tree.UiNode, end - first);
            for (p.panes[first..end], rows) |pane, *node| {
                if (pane.surface == 0) return error.InvalidSurface;
                const caption = try std.fmt.allocPrint(a, "{d}  {s}", .{ pane.surface, pane.caption });
                node.* = try b.button(caption, .{ .focus_surface = pane.surface }, true, row, false, 1.0);
            }
            try children.append(a, tree.scrollArea(.{
                .id = b.id(),
                .style = .{ .height = .{ .fill = 1 } },
                .scroll = .{ .offset_px = offset, .content_h_px = content, .first_item_origin_y_px = -@as(i32, @intCast(offset % p.row_height)) },
            }, rows));
        }
        const root = tree.container(.{ .id = b.id(), .overflow = .clip }, children.items);
        const count: usize = @intCast(b.next - base);
        var published = try tree.build(root, .{ .root_size = .{ .width = p.width, .height = p.height }, .max_entries = count, .max_depth = 12 }, .{
            .entries = try a.alloc(tree.RectEntry, count),
            .items = try a.alloc(layout.Item, count),
            .flex_scratch = try a.alloc(layout.FlexScratch, count),
            .child_rects = try a.alloc(layout.UiRect, count),
        });
        self.generation += 1;
        published.generation = self.generation;
        self.arena.deinit();
        self.arena = candidate;
        self.tree = published;
        self.actions = b.actions.items;
        self.texts = b.texts.items;
        self.epoch = p.epoch;
        self.max_scroll = maximum;
        self.scroll_offset = offset;
    }

    /// Temporary draw storage belongs to the host frame arena, not this retained publication.
    pub fn view(self: *const Frame, a: std.mem.Allocator, state: interaction.InteractionState, tk: *const tokens.Tokens) !draw.ChromeDraw {
        const ops = try a.alloc(draw.Op, self.tree.entries.len * 2);
        const surface = try paint.paint(self.tree, state, tk, .sidebar, .{ .ops = ops });
        var n = surface.ops.len;
        for (self.tree.entries) |entry| {
            if (entry.visual != .text) continue;
            const visible = layout.intersectRect(entry.rect, entry.effective_clip orelse entry.rect);
            if (visible.width <= 0 or visible.height <= 0) continue;
            const runs = try a.alloc(draw.Run, 1);
            const label = for (self.texts) |text| {
                if (text.id == entry.id) break text.value;
            } else return error.MissingLabel;
            runs[0] = .{ .text = label };
            const rect = pixelRect(entry.rect);
            const parent = if (entry.parent_index) |i| self.tree.entries[i] else entry;
            const button = parent.visual == .button;
            const color = if (button) paint.resolveButton(parent.id, parent.visual.button, parent.action, state, tk).foreground else paint.resolveText(entry.visual.text).foreground;
            ops[n] = .{ .text = .{ .origin = .{ .x = rect.x + if (button) @as(i32, 0) else 8, .y = rect.y }, .runs = runs, .role = color, .text_role = .control, .max_width_px = if (button) rect.w else rect.w -| 16, .placement = if (button) .{ .center_in_rect = rect } else .origin, .clip = pixelRect(visible) } };
            n += 1;
        }
        return .{ .layer = .sidebar, .ops = ops[0..n] };
    }
};

const base: u64 = 0x4147554200000000;
const Builder = struct {
    a: std.mem.Allocator,
    next: u64 = base,
    actions: std.ArrayList(Entry) = .empty,
    texts: std.ArrayList(TextEntry) = .empty,
    fn id(self: *Builder) u64 {
        self.next += 1;
        return self.next;
    }
    fn text(self: *Builder, value: []const u8, height: f32, tone: tree.TextTone) !tree.UiNode {
        const node_id = self.id();
        const owned = try self.a.dupe(u8, value);
        try self.texts.append(self.a, .{ .id = node_id, .value = owned });
        return tree.text(.{ .id = node_id, .value = owned, .tone = tone, .style = .{ .height = .{ .px = height }, .flex = .{ .shrink = 0 } } });
    }
    fn button(self: *Builder, label: []const u8, intent: Intent, enabled: bool, height: f32, selected: bool, fraction: f32) !tree.UiNode {
        const node_id = self.id();
        try self.actions.append(self.a, .{ .id = node_id, .intent = intent });
        const content = try self.a.alloc(tree.UiNode, 1);
        content[0] = try self.text(label, height, if (enabled) .primary else .muted);
        return tree.buttonWithLabel(.{ .id = node_id, .action = .{ .id = node_id, .enabled = enabled }, .variant = if (selected) .primary else .ghost, .cursor = .press, .style = .{ .width = .{ .percent = fraction }, .height = .{ .px = height }, .flex = .{ .shrink = 0 } }, .semantics = .{ .role = .button, .label = content[0].props.text.value, .selected = selected, .focusable = enabled } }, content);
    }
};
fn pixelRect(r: layout.UiRect) draw.Rect {
    return .{ .x = @intFromFloat(@round(r.x)), .y = @intFromFloat(@round(r.y)), .w = @intFromFloat(@max(@round(r.width), 0)), .h = @intFromFloat(@max(@round(r.height), 0)) };
}
fn sample() Props {
    return .{ .width = 240, .height = 600, .top = 30, .nav_height = 32, .row_height = 24, .view = .agents, .epoch = 1, .labels = .{ .agents = "Agents", .workspaces = "Workspaces", .start = "Start", .open = "Open", .stop = "Stop", .panes = "Panes" }, .agents = .{ .{ .title = "Controller", .detail = "Stopped" }, .{ .title = "Supervisor", .detail = "Waiting", .can_start = false } }, .task_summary = "No tasks" };
}
test "agent hub UI owns labels and rejects stale or disabled actions" {
    var f: Frame = .init(std.testing.allocator);
    defer f.deinit();
    var p = sample();
    var label = [_]u8{ 'A', 'I' };
    p.labels.agents = &label;
    try f.rebuild(p);
    label[0] = 'X';
    try std.testing.expectEqualStrings("AI", f.tree.entries[3].semantics.?.label);
    try std.testing.expectEqual(std.meta.Tag(Intent).agents, std.meta.activeTag(f.hit(50, 40, 1).?));
    try std.testing.expect(f.hit(50, 40, 2) == null);
    try std.testing.expect(f.hit(-1, 40, 1) == null);
    try std.testing.expect(f.hit(std.math.nan(f64), 40, 1) == null);
    for (f.tree.entries) |e| if (e.action) |action| {
        if (!action.enabled) try std.testing.expect(f.hit(e.rect.x + 1, e.rect.y + 1, 1) == null);
    };
}
test "agent hub UI virtualizes panes while preserving fixed role and target identities" {
    var f: Frame = .init(std.testing.allocator);
    defer f.deinit();
    var panes: [100]Pane = undefined;
    for (&panes, 0..) |*p, i| p.* = .{ .surface = i + 1, .caption = "pane" };
    var p = sample();
    p.panes = &panes;
    p.scroll_offset = 24 * 20;
    try f.rebuild(p);
    try std.testing.expect(f.tree.entries.len < 100);
    try std.testing.expectEqual(std.meta.Tag(Intent).agents, std.meta.activeTag(f.hit(50, 40, 1).?));
    const viewport_y = p.top + p.nav_height + p.row_height * fixed_rows;
    const target = f.hit(50, viewport_y + 1, 1).?;
    try std.testing.expectEqual(@as(u64, 21), target.focus_surface);
    try std.testing.expect(f.hit(50, 601, 1) == null);
}
test "agent hub UI failed publication invalidates old actions" {
    var f: Frame = .init(std.testing.allocator);
    defer f.deinit();
    var p = sample();
    try f.rebuild(p);
    p.width = std.math.nan(f32);
    try std.testing.expectError(error.InvalidGeometry, f.rebuild(p));
    try std.testing.expect(f.hit(50, 40, 1) == null);
    try std.testing.expectEqual(@as(usize, 0), f.tree.entries.len);
}
test "agent hub UI paint uses published labels clips and button styles" {
    var f: Frame = .init(std.testing.allocator);
    defer f.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try f.rebuild(sample());
    const gray: @import("../../color.zig").Rgb = .{ .r = 50, .g = 50, .b = 50 };
    const tk = tokens.Tokens.rich(.{ .foreground = gray, .sidebar_background = gray, .sidebar_foreground = gray, .sidebar_active = gray, .search_match = gray, .search_match_current = gray, .selection = gray, .cursor = gray, .terminal_background = gray, .accent = gray, .diff_added = gray, .diff_removed = gray });
    const result = try f.view(arena.allocator(), .{}, &tk);
    var found = false;
    for (result.ops) |op| if (op == .text and std.mem.eql(u8, op.text.runs[0].text, "Agents")) {
        found = true;
        try std.testing.expectEqual(@as(i32, 30), op.text.placement.center_in_rect.y);
        try std.testing.expectEqual(@as(u32, 32), op.text.clip.?.h);
    };
    try std.testing.expect(found);
}

test "agent hub UI provider choices publish exact roles selection and busy guards" {
    var f: Frame = .init(std.testing.allocator);
    defer f.deinit();
    var p = sample();
    for ([_]Provider{ .claude, .codex }) |selected| {
        p.agents[0].provider = selected;
        p.agents[1].can_start = false;
        p.epoch += 1;
        try f.rebuild(p);
        var found: usize = 0;
        for (f.actions) |entry| {
            if (entry.intent != .select_provider) continue;
            const choice = entry.intent.select_provider;
            const rect = for (f.tree.entries) |e| {
                if (e.id == entry.id) break e;
            } else unreachable;
            const x = rect.rect.x + rect.rect.width / 2;
            const y = rect.rect.y + rect.rect.height / 2;
            try std.testing.expectEqual(choice.provider == (if (choice.role == .controller) selected else Provider.claude), rect.semantics.?.selected);
            try std.testing.expectEqual(if (rect.semantics.?.selected) @as(@TypeOf(rect.visual.button.variant), .primary) else @as(@TypeOf(rect.visual.button.variant), .ghost), rect.visual.button.variant);
            if (choice.role == .controller) {
                const hit = f.hit(x, y, p.epoch).?.select_provider;
                try std.testing.expectEqual(choice, hit);
            } else try std.testing.expect(f.hit(x, y, p.epoch) == null);
            try std.testing.expect(f.hit(x, y, p.epoch - 1) == null);
            found += 1;
        }
        try std.testing.expectEqual(@as(usize, 4), found);
    }
}
