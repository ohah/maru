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
const ModelId = @import("../../agent_role.zig").ModelId;
const typography = @import("../ui/typography.zig");
pub const fixed_rows = 10;

pub const View = enum { agents, workspaces };
pub const Intent = union(enum) { hide, advanced: bool, records: bool, select_hub: [36]u8, new_hub, concurrency: u8, priority: struct { id: u64, value: i16 }, reorder: struct { id: u64, before: ?u64 }, agents, workspaces, start: Role, tasks: bool, task: ?u64, cancel_task: u64, retry_task: u64, archive_task: u64, history: u64, save, models: ?Role, select_model: struct { role: Role, model: ModelId }, select_provider: struct { role: Role, provider: Provider }, open: Role, stop: Role, focus_surface: u64 };
pub const Labels = struct { advanced: []const u8 = "Settings", conversation: []const u8 = "Conversation", hide: []const u8 = "Hide", records: []const u8 = "Execution history", empty_records: []const u8 = "No execution history", enable_execution: []const u8 = "Enable execution", disable_execution: []const u8 = "Disable execution", new_hub: []const u8 = "New hub", concurrency: []const u8 = "Concurrency", priority: []const u8 = "Priority", earlier: []const u8 = "Earlier", later: []const u8 = "Later", tasks: []const u8 = "Tasks", cancel: []const u8 = "Cancel", retry: []const u8 = "Retry", archive: []const u8 = "Archive", more: []const u8 = "Older history", save: []const u8 = "Retry saving", model: []const u8 = "Model", default_model: []const u8 = "Provider default", back: []const u8 = "Back", agents: []const u8, workspaces: []const u8, start: []const u8, open: []const u8, stop: []const u8, panes: []const u8 };
pub const Agent = struct { visible: bool = false, model_label: []const u8 = "", state: []const u8 = "", busy: bool = false, provider: Provider = .claude, title: []const u8, detail: []const u8, can_start: bool = true, can_open: bool = false, can_stop: bool = false };
pub const TaskItem = struct { priority: i16 = 0, can_reorder: bool = false, earlier: ?u64 = null, later: ?u64 = null, can_later: bool = false, id: u64, title: []const u8, state: []const u8, can_cancel: bool = false, can_retry: bool = false, can_archive: bool = false };
pub const TaskDetail = struct { text: []const u8, lines: []const @import("text_area.zig").VisualLine };
pub const Pane = struct { surface: u64, caption: []const u8 };
pub const HubItem = struct { id: [36]u8, label: []const u8, selected: bool };
pub const Props = struct {
    view_visible: bool = false,
    advanced_view: bool = false,
    records_view: bool = false,
    scale_milli: u32 = 1000,
    hubs: []const HubItem = &.{},
    concurrency: u8 = 0,
    max_concurrency: u8 = 0,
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
    /// Embedded above the existing workspace list; there is no navigation toggle.
    embedded: bool = false,
    model_role: ?Role = null,
    model_options: []const ModelId = &.{},
    task_view: bool = false,
    tasks: []const TaskItem = &.{},
    selected_task: ?u64 = null,
    detail: ?TaskDetail = null,
    history_next: ?u64 = null,
    storage_error: bool = false,
    notice: []const u8 = "",
};
const Entry = struct { id: u64, intent: Intent };
const TextEntry = struct { id: u64, value: []const u8, role: typography.ChromeTextRole = .control, bold: bool = false, padding_px: u16 = 8 };

pub const Frame = struct {
    scale_milli: u32 = 1000,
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
    /// Content ownership includes disabled buttons and blank card/scroll space. The
    /// native window must not begin dragging behind those published component nodes.
    pub fn containsContent(self: *const Frame, x: f64, y: f64, epoch: u64) bool {
        if (self.epoch == null or self.epoch.? != epoch or !std.math.isFinite(x) or !std.math.isFinite(y)) return false;
        for (self.tree.entries) |entry| {
            if (entry.kind == .container) continue; // Includes the transparent header spacer.
            const rect = layout.intersectRect(entry.rect, entry.effective_clip orelse entry.rect);
            if (x >= rect.x and y >= rect.y and x < rect.x + rect.width and y < rect.y + rect.height) return true;
        }
        return false;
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
        var children: std.ArrayList(tree.UiNode) = .empty;
        try children.append(a, tree.container(.{ .id = b.id(), .style = .{ .height = .{ .px = @floatFromInt(p.top) }, .flex = .{ .shrink = 0 } } }, &.{}));
        if (p.embedded) {
            const heading = try a.alloc(tree.UiNode, 2);
            heading[0] = try b.heading(p.labels.agents, @floatFromInt(p.nav_height), .group_heading);
            heading[0].style.width = .{ .percent = 0.65 };
            const shown = p.view_visible or p.agents[0].visible or p.agents[1].visible;
            heading[1] = try b.button(if (shown) p.labels.hide else if (p.advanced_view) p.labels.back else p.labels.advanced, if (shown) .hide else .{ .advanced = !p.advanced_view }, true, @floatFromInt(p.nav_height), false, 0.35);
            try children.append(a, tree.container(.{ .id = b.id(), .direction = .row, .style = .{ .height = .{ .px = @floatFromInt(p.nav_height) }, .padding = .{ .left = @as(f32, @floatFromInt(p.row_height)) / 3, .right = @as(f32, @floatFromInt(p.row_height)) / 3 }, .flex = .{ .shrink = 0 } } }, heading));
        } else {
            const navigation = try a.alloc(tree.UiNode, 2);
            navigation[0] = try b.button(p.labels.agents, .agents, true, @floatFromInt(p.nav_height), p.view == .agents, 0.5);
            navigation[1] = try b.button(p.labels.workspaces, .workspaces, true, @floatFromInt(p.nav_height), p.view == .workspaces, 0.5);
            try children.append(a, tree.container(.{ .id = b.id(), .direction = .row, .style = .{ .height = .{ .px = @floatFromInt(p.nav_height) }, .flex = .{ .shrink = 0 } } }, navigation));
        }
        const row: f32 = @floatFromInt(p.row_height);
        var maximum: u32 = 0;
        var offset: u32 = 0;
        if (p.view == .agents) {
            if (p.notice.len != 0) try children.append(a, try b.text(p.notice, row, .muted));
            if (p.embedded) {
                const sections = try a.alloc(tree.UiNode, 2);
                sections[0] = try b.button(p.labels.conversation, .{ .tasks = false }, true, row, !p.task_view and !p.advanced_view, 0.5);
                sections[1] = try b.button(p.labels.tasks, .{ .tasks = true }, true, row, p.task_view, 0.5);
                for (sections) |*section| {
                    section.props.button.variant = .ghost;
                    section.props.button.paint.background = if (section.semantics.?.selected) .inset_bg else .surface_bg;
                }
                try children.append(a, tree.container(.{ .id = b.id(), .direction = .row, .style = .{ .height = .{ .px = row }, .padding = .{ .left = row / 3, .right = row / 3 }, .flex = .{ .shrink = 0 } } }, sections));
            }
            if (p.advanced_view and p.hubs.len != 0) try children.append(a, try b.button(p.labels.new_hub, .new_hub, true, row, false, 1.0));
            if (p.hubs.len > 1 and (!p.embedded or p.advanced_view)) {
                for (p.hubs) |hub| {
                    var choice = try b.button(hub.label, .{ .select_hub = hub.id }, true, row, hub.selected, 1.0);
                    choice.props.button.variant = .ghost;
                    choice.props.button.paint.background = if (hub.selected) .inset_bg else .surface_bg;
                    choice.props.button.paint.foreground = if (hub.selected) .surface_fg else .muted_fg;
                    choice.props.button.paint.border = if (hub.selected) .focus_accent else .surface_bg;
                    choice.props.button.paint.border_widths_px = .{ 0, 0, 0, if (hub.selected) 2 else 0 };
                    try children.append(a, choice);
                }
            }
            if (p.concurrency != 0 and ((!p.embedded and p.task_view) or p.advanced_view)) {
                const controls = try a.alloc(tree.UiNode, 3);
                controls[0] = try b.button("−", .{ .concurrency = p.concurrency -| 1 }, p.concurrency > 1, row, false, 0.2);
                controls[1] = try b.text(try std.fmt.allocPrint(a, "{s}: {d}", .{ p.labels.concurrency, p.concurrency }), row, .primary);
                controls[1].style.width = .{ .percent = 0.6 };
                controls[2] = try b.button("+", .{ .concurrency = p.concurrency +| 1 }, p.concurrency < p.max_concurrency, row, false, 0.2);
                try children.append(a, tree.container(.{ .id = b.id(), .direction = .row, .style = .{ .height = .{ .px = row }, .flex = .{ .shrink = 0 } } }, controls));
            }
            if (p.records_view) {
                try children.append(a, try b.button(p.labels.back, .{ .records = false }, true, row, false, 1.0));
                try children.append(a, try b.heading(p.labels.records, row, .control));
                if (p.panes.len == 0) try children.append(a, try b.text(p.labels.empty_records, row, .muted));
                for (p.panes) |pane| try children.append(a, try b.button(pane.caption, .{ .focus_surface = pane.surface }, true, row, false, 1.0));
            } else if (p.task_view) {
                if (p.embedded) try children.append(a, try b.button(p.labels.records, .{ .records = true }, true, row, false, 1.0));
                if (p.selected_task) |selected| {
                    const item: ?TaskItem = for (p.tasks) |candidate_task| {
                        if (candidate_task.id == selected) break candidate_task;
                    } else null;
                    try children.append(a, try b.text(if (item) |value| value.title else p.labels.tasks, row, .primary));
                    try children.append(a, try b.text(if (item) |value| try std.fmt.allocPrint(a, "{s} · {s}: {d}", .{ value.state, p.labels.priority, value.priority }) else "", row, .muted));
                    const actions = try a.alloc(tree.UiNode, 3);
                    actions[0] = try b.button(p.labels.cancel, .{ .cancel_task = selected }, if (item) |value| value.can_cancel else false, row, false, 1.0 / 3.0);
                    actions[1] = try b.button(p.labels.retry, .{ .retry_task = selected }, if (item) |value| value.can_retry else false, row, false, 1.0 / 3.0);
                    actions[2] = try b.button(p.labels.archive, .{ .archive_task = selected }, if (item) |value| value.can_archive else false, row, false, 1.0 / 3.0);
                    try children.append(a, tree.container(.{ .id = b.id(), .direction = .row, .style = .{ .height = .{ .px = row }, .flex = .{ .shrink = 0 } } }, actions));
                    if (item) |value| if (value.can_reorder) {
                        const ordering = try a.alloc(tree.UiNode, 4);
                        ordering[0] = try b.button(try std.fmt.allocPrint(a, "{s} −", .{p.labels.priority}), .{ .priority = .{ .id = selected, .value = value.priority -| 1 } }, value.priority > -100, row, false, 0.25);
                        ordering[1] = try b.button(try std.fmt.allocPrint(a, "{s} +", .{p.labels.priority}), .{ .priority = .{ .id = selected, .value = value.priority +| 1 } }, value.priority < 100, row, false, 0.25);
                        ordering[2] = try b.button(p.labels.earlier, .{ .reorder = .{ .id = selected, .before = value.earlier } }, value.earlier != null, row, false, 0.25);
                        ordering[3] = try b.button(p.labels.later, .{ .reorder = .{ .id = selected, .before = value.later } }, value.can_later, row, false, 0.25);
                        try children.append(a, tree.container(.{ .id = b.id(), .direction = .row, .style = .{ .height = .{ .px = row }, .flex = .{ .shrink = 0 } } }, ordering));
                    };
                    try children.append(a, try b.button(p.labels.back, .{ .task = null }, true, row, false, 1.0));
                    if (p.detail) |detail| {
                        const viewport = @max(p.height - @as(f32, @floatFromInt(p.top)) - row, 0);
                        // Derive the transcript origin from published rows: Settings
                        // controls are absent in embedded task view, even with many hubs.
                        var prefix: f32 = 0;
                        for (children.items[1..]) |node| prefix += switch (node.style.height) {
                            .px => |height| height + node.style.margin.top + node.style.margin.bottom,
                            else => 0,
                        };
                        const content = prefix + row * @as(f32, @floatFromInt(detail.lines.len + 1));
                        const scroll_px = @min(@as(f32, @floatFromInt(p.scroll_offset)), @max(content - viewport, 0));
                        const first: usize = @min(detail.lines.len, @as(usize, @intFromFloat(@floor(@max(scroll_px - prefix, 0) / row))));
                        const end = @min(detail.lines.len, first + @as(usize, @intFromFloat(@ceil(viewport / row))) + 2);
                        try children.append(a, b.spacer(row * @as(f32, @floatFromInt(first))));
                        for (detail.lines[first..end]) |line| try children.append(a, try b.text(detail.text[line.start..line.end], row, .primary));
                        try children.append(a, b.spacer(row * @as(f32, @floatFromInt(detail.lines.len - end))));
                    }
                } else {
                    try children.append(a, try b.button(p.labels.back, .{ .tasks = false }, true, row, false, 1.0));
                    if (p.storage_error) try children.append(a, try b.button(p.labels.save, .save, true, row, false, 1.0));
                    for (p.tasks) |item| {
                        const caption = try std.fmt.allocPrint(a, "{d}  {s} · {s} · {d}", .{ item.id, item.title, item.state, item.priority });
                        try children.append(a, try b.button(caption, .{ .task = item.id }, true, row, false, 1.0));
                    }
                    if (p.history_next) |before| try children.append(a, try b.button(p.labels.more, .{ .history = before }, true, row, false, 1.0));
                }
            } else if (p.model_role) |role| {
                try children.append(a, try b.button(p.labels.back, .{ .models = null }, true, row, false, 1.0));
                for (p.model_options) |option| try children.append(a, try b.button(if (option.len == 0) p.labels.default_model else option.slice(), .{ .select_model = .{ .role = role, .model = option } }, p.agents[@backingInt(role)].can_start, row, false, 1.0));
            } else for (p.agents, 0..) |agent, i| {
                const role: Role = @fromBackingInt(@intCast(i));
                if (p.embedded) {
                    if (role == .supervisor and !p.advanced_view) continue;
                    try children.append(a, try b.agentCard(agent, role, p.labels, row, p.advanced_view));
                    continue;
                }
                const body = try a.alloc(tree.UiNode, 4);
                body[0] = try b.text(agent.title, row, .primary);
                body[1] = try b.button(agent.detail, .{ .models = role }, agent.can_start, row, false, 1.0);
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
            if (p.embedded) {
                try children.append(a, try b.text(p.task_summary, row, .muted));
                if (p.view_visible or p.agents[0].visible or p.agents[1].visible) try children.append(a, try b.button(if (p.advanced_view) p.labels.back else p.labels.advanced, .{ .advanced = !p.advanced_view }, true, row, false, 1.0));
            } else try children.append(a, try b.button(if (p.task_view) p.labels.agents else p.task_summary, .{ .tasks = !p.task_view }, true, row, false, 1.0));
            try children.append(a, try b.text(if (p.embedded) p.labels.workspaces else p.labels.panes, row, .primary));
            const reserved: f64 = @as(f64, @floatFromInt(p.top)) + @as(f64, @floatFromInt(p.nav_height)) + row * fixed_rows;
            const viewport: u32 = @intFromFloat(@max(@as(f64, p.height) - reserved, 0));
            const content = std.math.mul(u32, std.math.cast(u32, p.panes.len) orelse return error.TooManyPanes, p.row_height) catch return error.TooManyPanes;
            maximum = content -| viewport;
            offset = @min(p.scroll_offset, maximum);
            const first = @min(p.panes.len, offset / p.row_height);
            const end = @min(p.panes.len, first +| (viewport / p.row_height + 2));
            const rows = try a.alloc(tree.UiNode, if (p.embedded) 0 else end - first);
            for (p.panes[first .. first + rows.len], rows) |pane, *node| {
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
        if (p.embedded) {
            // The agent region scrolls independently, leaving the workspace heading and
            // workspace list visible even when the window is short or the font is large.
            const viewport: u32 = @intFromFloat(@max(p.height - @as(f32, @floatFromInt(p.top)) - row, 0));
            var content_height: f64 = 0;
            for (children.items[1 .. children.items.len - 2]) |node| content_height += switch (node.style.height) {
                .px => |height| height + node.style.margin.top + node.style.margin.bottom,
                else => 0,
            };
            const content: u32 = @intFromFloat(@min(content_height, @as(f64, @floatFromInt(std.math.maxInt(u32)))));
            maximum = content -| viewport;
            offset = @min(p.scroll_offset, maximum);
            const body = try a.dupe(tree.UiNode, children.items[1 .. children.items.len - 2]);
            // Exclude the pane scroll area and keep the workspace heading outside it.
            const heading = children.items[children.items.len - 2];
            const spacer = children.items[0];
            children.clearRetainingCapacity();
            try children.appendSlice(a, &.{ spacer, tree.scrollArea(.{
                .id = b.id(),
                .style = .{ .height = .{ .px = @floatFromInt(viewport) }, .flex = .{ .shrink = 0 } },
                .scroll = .{ .offset_px = offset, .content_h_px = content, .first_item_origin_y_px = -@as(i32, @intCast(offset)) },
            }, body), heading });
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
        self.scale_milli = p.scale_milli;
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
                if (text.id == entry.id) break text;
            } else return error.MissingLabel;
            runs[0] = .{ .text = label.value, .bold = label.bold };
            const rect = pixelRect(entry.rect);
            const parent = if (entry.parent_index) |i| self.tree.entries[i] else entry;
            const button = parent.visual == .button;
            const color = if (button) paint.resolveButton(parent.id, parent.visual.button, parent.action, state, tk).foreground else paint.resolveText(entry.visual.text).foreground;
            // UiNode already applies scroll to the coordinates. Keep its per-label
            // clip through native measured-text shaping instead of using the full sidebar.
            ops[n] = .{ .text = .{ .origin = .{ .x = rect.x + if (button) @as(i32, 0) else @as(i32, label.padding_px), .y = rect.y + @as(i32, @intCast((rect.h -| typography.lineHeightPx(label.role, self.scale_milli)) / 2)) }, .runs = runs, .role = color, .text_role = label.role, .max_width_px = if (button) rect.w else rect.w -| (@as(u32, label.padding_px) * 2), .placement = if (button) .{ .center_in_rect = rect } else .origin, .clip = pixelRect(visible), .above_scroll = true } };
            n += 1;
        }
        return .{ .layer = .sidebar, .ops = ops[0..n] };
    }
};

const base: u64 = 0x4147554200000000;
const Builder = struct {
    fn spacer(self: *Builder, height: f32) tree.UiNode {
        return tree.container(.{ .id = self.id(), .style = .{ .height = .{ .px = height }, .flex = .{ .shrink = 0 } } }, &.{});
    }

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
    fn heading(self: *Builder, label: []const u8, height: f32, role: typography.ChromeTextRole) !tree.UiNode {
        const node = try self.text(label, height, .primary);
        self.texts.items[self.texts.items.len - 1].role = role;
        self.texts.items[self.texts.items.len - 1].bold = true;
        self.texts.items[self.texts.items.len - 1].padding_px = 0;
        return node;
    }
    fn agentCard(self: *Builder, agent: Agent, role: Role, labels: Labels, row: f32, advanced: bool) !tree.UiNode {
        const inset = row / 3;
        const body = try self.a.alloc(tree.UiNode, 4);
        const heading_nodes = try self.a.alloc(tree.UiNode, 2);
        heading_nodes[0] = try self.heading(agent.title, row, .control);
        heading_nodes[0].style.width = .{ .percent = 0.6 };
        heading_nodes[1] = try self.text(agent.state, row, if (agent.busy) .accent else .muted);
        self.texts.items[self.texts.items.len - 1].role = .metadata;
        self.texts.items[self.texts.items.len - 1].padding_px = 0;
        heading_nodes[1].style.width = .{ .percent = 0.4 };
        body[0] = tree.container(.{ .id = self.id(), .direction = .row, .style = .{ .height = .{ .px = row }, .flex = .{ .shrink = 0 } } }, heading_nodes);
        if (agent.can_start) {
            const choices = try self.a.alloc(tree.UiNode, 2);
            for ([_]Provider{ .claude, .codex }, choices) |provider, *choice| {
                choice.* = try self.button(provider.label(), .{ .select_provider = .{ .role = role, .provider = provider } }, true, row, agent.provider == provider, 0.5);
            }
            body[1] = tree.container(.{ .id = self.id(), .direction = .row, .style = .{ .height = .{ .px = row }, .flex = .{ .shrink = 0 } } }, choices);
            body[2] = try self.button(try std.fmt.allocPrint(self.a, "{s}: {s}", .{ labels.model, agent.model_label }), .{ .models = role }, true, row, false, 1.0);
        } else {
            body[1] = try self.text(agent.provider.label(), row, .muted);
            self.texts.items[self.texts.items.len - 1].role = .metadata;
            self.texts.items[self.texts.items.len - 1].padding_px = 0;
            body[2] = try self.text(try std.fmt.allocPrint(self.a, "{s}: {s}", .{ labels.model, agent.model_label }), row, .muted);
            self.texts.items[self.texts.items.len - 1].role = .metadata;
            self.texts.items[self.texts.items.len - 1].padding_px = 0;
        }
        const secondary = advanced and role == .controller and agent.can_stop;
        const actions = try self.a.alloc(tree.UiNode, if (secondary) 2 else 1);
        if (role == .supervisor) {
            actions[0] = try self.button(if (agent.can_start) labels.enable_execution else labels.disable_execution, if (agent.can_start) .{ .start = role } else .{ .stop = role }, agent.can_start or agent.can_stop, row, false, 1.0);
        } else {
            const label = if (agent.can_start) labels.start else labels.open;
            const intent: Intent = if (agent.can_start) .{ .start = role } else .{ .open = role };
            actions[0] = try self.button(label, intent, agent.can_start or agent.can_open or agent.visible, row, false, if (secondary) 0.65 else 1.0);
            actions[0].props.button.variant = .secondary;
            if (secondary) actions[1] = try self.button(labels.stop, .{ .stop = role }, true, row, false, 0.35);
        }
        body[3] = tree.container(.{ .id = self.id(), .direction = .row, .style = .{ .height = .{ .px = row }, .flex = .{ .shrink = 0 } } }, actions);
        return tree.card(.{ .id = self.id(), .style = .{ .height = .{ .px = row * 4 + inset * 2 }, .padding = .{ .top = inset, .right = inset, .bottom = inset, .left = inset }, .margin = .{ .left = inset, .right = inset, .bottom = inset }, .flex = .{ .shrink = 0 } }, .paint = .{ .border = .divider, .border_widths_px = @splat(1), .corner_radii_px = @splat(@intFromFloat(@min(inset, @as(f32, @floatFromInt(std.math.maxInt(u16)))))) }, .semantics = .{ .role = .group, .label = try std.fmt.allocPrint(self.a, "{s}, {s}, {s}, {s}", .{ agent.title, agent.state, agent.provider.label(), agent.detail }) } }, body);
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
    var controls = sample();
    controls.embedded = true;
    controls.hubs = &.{.{ .id = "12345678-1234-1234-1234-123456789abc".*, .label = "Independent hub", .selected = true }};
    controls.concurrency = 2;
    controls.max_concurrency = 8;
    try f.rebuild(controls);
    try std.testing.expect(f.tree.entries.len > 0);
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

test "agent hub UI embedded agent region keeps workspace heading visible and scrolls controls without navigation" {
    var frame: Frame = .init(std.testing.allocator);
    defer frame.deinit();
    var p = sample();
    p.embedded = true;
    p.advanced_view = true;
    p.height = 190;
    p.top = 60;
    p.agents[1].can_start = true;
    p.scroll_offset = std.math.maxInt(u32);
    try frame.rebuild(p);
    try std.testing.expect(frame.max_scroll > 0);
    try std.testing.expectEqual(frame.max_scroll, frame.scroll_offset);
    var workspace_heading = false;
    var supervisor_start = false;
    for (frame.texts) |text| {
        if (!std.mem.eql(u8, text.value, p.labels.workspaces)) continue;
        for (frame.tree.entries) |entry| if (entry.id == text.id) {
            try std.testing.expectEqual(@as(f32, p.height - @as(f32, @floatFromInt(p.row_height))), entry.rect.y);
            workspace_heading = true;
        };
    }
    for (frame.actions) |action| switch (action.intent) {
        .agents, .workspaces, .focus_surface => return error.UnexpectedNavigation,
        .start => |role| if (role == .supervisor) {
            for (frame.tree.entries) |entry| if (entry.action != null and entry.action.?.id == action.id) {
                const hit = frame.hit(entry.rect.x + 1, entry.rect.y + 1, p.epoch) orelse continue;
                try std.testing.expectEqual(Role.supervisor, hit.start);
                supervisor_start = true;
            };
        },
        else => {},
    };
    try std.testing.expect(workspace_heading and supervisor_start);
    try std.testing.expect(frame.hit(1, 59, p.epoch) == null);
    try std.testing.expect(frame.hit(1, 191, p.epoch) == null);
    p.epoch += 1;
    p.scroll_offset = 0;
    try frame.rebuild(p);
    try std.testing.expectEqual(@as(u32, 0), frame.scroll_offset);
    try std.testing.expect(frame.hit(1, 100, p.epoch - 1) == null);
}

test "agent hub UI model menu owns exact model identity and keeps busy choices inert" {
    var frame: Frame = .init(std.testing.allocator);
    defer frame.deinit();
    var options = [_]ModelId{ .{}, try ModelId.init("sonnet"), try ModelId.init("opus") };
    var p = sample();
    p.embedded = true;
    p.model_role = .controller;
    p.model_options = &options;
    try frame.rebuild(p);
    options[1] = try ModelId.init("changed");
    var found = false;
    for (frame.actions) |action| {
        if (action.intent != .select_model or !std.mem.eql(u8, action.intent.select_model.model.slice(), "sonnet")) continue;
        for (frame.tree.entries) |entry| if (entry.action != null and entry.action.?.id == action.id) {
            const hit = frame.hit(entry.rect.x + 1, entry.rect.y + 1, p.epoch).?;
            try std.testing.expectEqualStrings("sonnet", hit.select_model.model.slice());
            found = true;
        };
    }
    try std.testing.expect(found);
    p.agents[0].can_start = false;
    p.epoch += 1;
    try frame.rebuild(p);
    for (frame.actions) |action| if (action.intent == .select_model) {
        for (frame.tree.entries) |entry| if (entry.action != null and entry.action.?.id == action.id) {
            try std.testing.expect(frame.hit(entry.rect.x + 1, entry.rect.y + 1, p.epoch) == null);
        };
    };
}

test "agent hub UI task details virtualize long content and publish disabled mutation guards" {
    var frame: Frame = .init(std.testing.allocator);
    defer frame.deinit();
    const area = @import("text_area.zig");
    var lines: [5000]area.VisualLine = undefined;
    for (&lines) |*line| line.* = .{ .start = 0, .end = 4, .logical = 0, .piece = 0 };
    lines[lines.len - 1] = .{ .start = 5, .end = 9, .logical = 1, .piece = 0 };
    var p = sample();
    p.embedded = true;
    p.task_view = true;
    p.selected_task = 7;
    p.tasks = &.{.{ .id = 7, .title = "Reported result", .state = "Waiting for exit" }};
    p.detail = .{ .text = "body last", .lines = &lines };
    p.height = 190;
    p.top = 60;
    p.scroll_offset = std.math.maxInt(u32);
    try frame.rebuild(p);
    try std.testing.expect(frame.tree.entries.len < 100);
    try std.testing.expect(frame.max_scroll > 100000);
    const last_present = for (frame.texts) |text| {
        if (std.mem.eql(u8, text.value, "last")) break true;
    } else false;
    try std.testing.expect(last_present);
    // Hub/concurrency controls are hidden outside Settings, including while the
    // transcript is scrolled between its ends. They must not shift its window.
    var hubs: [16]HubItem = undefined;
    for (&hubs, 0..) |*hub, i| {
        hub.* = .{ .id = "00000000-0000-4000-8000-000000000000".*, .label = "Hub", .selected = i == 0 };
        hub.id[35] = "0123456789abcdef"[i];
    }
    p.hubs = &hubs;
    p.concurrency = 2;
    p.scroll_offset = 1000;
    p.epoch += 1;
    try frame.rebuild(p);
    var visible_body = false;
    for (frame.texts) |text| {
        if (!std.mem.eql(u8, text.value, "body")) continue;
        for (frame.tree.entries) |entry| {
            if (entry.id != text.id) continue;
            const clipped = layout.intersectRect(entry.rect, entry.effective_clip orelse entry.rect);
            visible_body = visible_body or (clipped.height > 0 and clipped.width > 0);
        }
    }
    try std.testing.expect(visible_body);
    p.scroll_offset = 0;
    p.epoch += 1;
    try frame.rebuild(p);
    var disabled: usize = 0;
    for (frame.actions) |action| switch (action.intent) {
        .cancel_task, .retry_task, .archive_task => {
            for (frame.tree.entries) |entry| if (entry.action != null and entry.action.?.id == action.id) {
                const x = entry.rect.x + 1;
                const y = entry.rect.y + 1;
                try std.testing.expect(frame.hit(x, y, p.epoch) == null);
                try std.testing.expect(frame.containsContent(x, y, p.epoch));
                disabled += 1;
            };
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 3), disabled);
}

test "agent hub UI main nests conversation tasks and settings without execution internals" {
    var frame: Frame = .init(std.testing.allocator);
    defer frame.deinit();
    var p = sample();
    p.embedded = true;
    p.agents[1].can_start = true;
    try frame.rebuild(p);
    var settings = false;
    var tasks = false;
    var providers: usize = 0;
    for (frame.actions) |entry| switch (entry.intent) {
        .advanced => |visible| settings = settings or visible,
        .tasks => |visible| tasks = tasks or visible,
        .select_provider => |choice| {
            try std.testing.expectEqual(Role.controller, choice.role);
            providers += 1;
        },
        .new_hub, .concurrency, .records => return error.InternalControlOnMain,
        .start, .stop, .open => |role| try std.testing.expectEqual(Role.controller, role),
        else => {},
    };
    try std.testing.expect(settings and tasks and providers == 2);
    p.advanced_view = true;
    p.epoch += 1;
    try frame.rebuild(p);
    var execution_settings = false;
    for (frame.actions) |entry| if (entry.intent == .select_provider and entry.intent.select_provider.role == .supervisor) {
        execution_settings = true;
    };
    try std.testing.expect(execution_settings);
}

test "agent hub UI hide is separate from explicit termination and execution records live under tasks" {
    var frame: Frame = .init(std.testing.allocator);
    defer frame.deinit();
    var p = sample();
    p.embedded = true;
    p.agents[0].can_start = false;
    p.agents[0].can_open = true;
    p.agents[0].can_stop = true;
    p.agents[0].visible = true;
    try frame.rebuild(p);
    var hide = false;
    for (frame.actions) |entry| switch (entry.intent) {
        .hide => hide = true,
        .stop, .records => return error.InternalControlOnMain,
        else => {},
    };
    try std.testing.expect(hide);
    p.task_view = true;
    p.epoch += 1;
    try frame.rebuild(p);
    var records = false;
    for (frame.actions) |entry| if (entry.intent == .records and entry.intent.records) {
        records = true;
    };
    try std.testing.expect(records);
    p.task_view = false;
    p.advanced_view = true;
    p.epoch += 1;
    try frame.rebuild(p);
    var terminate = false;
    for (frame.actions) |entry| if (entry.intent == .stop and entry.intent.stop == .controller) {
        terminate = true;
    };
    try std.testing.expect(terminate);
}

test "agent hub task list never paints or hits the workspace heading" {
    const a = std.testing.allocator;
    var frame = Frame.init(a);
    defer frame.deinit();
    var tasks: [14]TaskItem = undefined;
    for (&tasks, 0..) |*task, i| task.* = .{ .id = i + 1, .title = "로그인 캐시 무효화 WS Claude 위험모드 긴 작업 제목", .state = "완료" };
    var p = sample();
    p.embedded = true;
    p.task_view = true;
    p.tasks = &tasks;
    p.width = 680;
    p.height = 520;
    p.top = 0;
    p.nav_height = 64;
    p.row_height = 40;
    for ([_]u32{ 0, 19, 100, 1000 }) |offset| {
        p.scroll_offset = offset;
        try frame.rebuild(p);
        var heading_y: f32 = p.height;
        for (frame.texts) |label| if (std.mem.eql(u8, label.value, p.labels.workspaces)) {
            for (frame.tree.entries) |entry| if (entry.id == label.id) {
                heading_y = entry.rect.y;
            };
        };
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const gray: @import("../../color.zig").Rgb = .{ .r = 50, .g = 50, .b = 50 };
        const tk = tokens.Tokens.rich(.{ .foreground = gray, .sidebar_background = gray, .sidebar_foreground = gray, .sidebar_active = gray, .search_match = gray, .search_match_current = gray, .selection = gray, .cursor = gray, .terminal_background = gray, .accent = gray, .diff_added = gray, .diff_removed = gray });
        const draws = try frame.view(arena.allocator(), .{}, &tk);
        for (draws.ops) |op| if (op == .text and !std.mem.eql(u8, op.text.runs[0].text, p.labels.workspaces)) {
            const clip = op.text.clip orelse return error.MissingTaskClip;
            try std.testing.expect(@as(f32, @floatFromInt(clip.y)) + @as(f32, @floatFromInt(clip.h)) <= heading_y);
        };
    }
}
