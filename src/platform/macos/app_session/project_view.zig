//! 총괄 화면 — 총괄 대화를 볼 때는 터미널 탭 하나가 아니라 **작업들의 화면**이 선다: 위에 이름과 모델, 왼쪽에 총괄과의 대화, 오른쪽에 「한눈에 보기」(사용자 결정
//! 2026-12-26 — 총괄이 작업 하나의 창처럼 보였다). 프로젝트 하나만 볼 수도 있다 — 그때는 그 프로젝트의 지침과 기억도 보인다. 그림은
//! `chrome/components/project_overview.zig` 다. 계약: docs/task-chief.md.
//!
//! 대화 칸의 폭은 `AppSession.termRect` 하나에서 준다 — 글자 격자·마우스·입력기가 함께 따라온다.
const std = @import("std");
const maru = @import("maru");
const root = @import("../app_session.zig");
const agent_ops = @import("agent.zig");
const dock_ops = @import("dock.zig");
const pane_ops = @import("pane.zig");
const task_chief = @import("task_chief.zig");
const task_list = @import("task_list.zig");
const task_merge = @import("task_merge.zig");
const task_project = @import("task_project.zig");
const task_schedule = @import("task_schedule.zig");
const task_usage = @import("task_usage.zig");
const list = maru.chrome.components.task_list;
const view = maru.chrome.components.project_overview;
const board = maru.session.task_board;
const i18n = maru.i18n;
const AppSession = root.AppSession;
const Term = root.Term;
const Rect = maru.session.SplitRect;

pub const State = struct {
    frame: ?list.Frame = null,
    text_cache: ?root.MeasuredTextCache = null,
    /// 지난 투영의 도는 점들(`task_list.State.spin_quads` 와 같은 쓰임).
    spin_quads: std.ArrayList(root.metal_frame.GpuQuad) = .empty,
    scroll: u32 = 0,
    hovered: ?u64 = null,
    /// 이 프로젝트만 보인다(묶음의 `foldKey`). null 이면 모두.
    filter: ?u64 = null,
    /// 사용량을 작업별로 펴 보인다.
    usage_open: bool = false,
    /// 다음에 사용량을 볼 때 — 다 센 동안은 잠깐씩 쉰다.
    usage_due_ms: u64 = 0,
    /// 「한눈에 보기」를 접었다(이 창이 사는 동안).
    folded: bool = false,
    /// 마지막으로 터미널 격자를 맞춘 폭.
    applied: u32 = 0,
    /// 파일에서 읽은 지침·기억의 앞부분. 프레임마다 읽지 않는다.
    notes: ?struct { key: u64, at_ms: u64, instructions: [note_bytes]u8 = undefined, rules_len: usize = 0, memory: [note_bytes]u8 = undefined, memory_len: usize = 0 } = null,

    pub fn deinit(self: *State, a: std.mem.Allocator) void {
        if (self.frame) |*frame| frame.deinit();
        root.MeasuredTextCache.clear(&self.text_cache, a);
        self.spin_quads.deinit(a);
    }
};
const note_bytes = 400;
const notes_every_ms = 2000;

/// 그 탭에 선 총괄의 칸. 혼자이거나 작업과 나란히 설 때다 — 총괄의 칸에 터미널을 더 열거나 작업이 아닌 것과 갈라 쓰면 보통 탭이다(탭 줄이 있어야 오간다).
fn leadIn(tab: *const root.Tab) ?*root.Pane {
    const pane = for (tab.panes.items) |pane| {
        if (pane.terms.items.len == 1 and pane.terms.items[0].task.chief and pane.terms.items[0].kind == .terminal) break pane;
    } else return null;
    if (tab.panes.items.len == 1) return pane;
    for (tab.panes.items) |other| for (other.terms.items) |term| if (!term.task.chief and task_list.isTask(term)) return pane;
    return null;
}
/// 지금 보는 탭의 총괄 칸.
pub fn leadPane(self: *const AppSession) ?*root.Pane {
    if (!self.surface_initialized or self.chrome_minimal or self.titlebar_strip_px == 0 or self.app_window.active_tab >= self.tabs.items.len) return null;
    return leadIn(self.tabs.items[self.app_window.active_tab]);
}
/// 지금 총괄 화면인가 — 총괄이 혼자이거나 작업과 나란히 보인다.
pub fn chief(self: *const AppSession) ?*Term {
    return (leadPane(self) orelse return null).terms.items[0];
}
/// 작업과 나란히 서 있나.
pub fn besideTask(self: *const AppSession) bool {
    return leadPane(self) != null and self.tabs.items[self.app_window.active_tab].panes.items.len > 1;
}
/// 우리가 그리는 자리 — 혼자면 터미널 영역 전체, 나란히 서면 총괄의 칸이다.
fn areaOf(self: *const AppSession) Rect {
    const whole = dock_ops.dockGeometry(self).terminal;
    if (!besideTask(self)) return whole;
    const pane = leadPane(self).?;
    var buf: [4096]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buf);
    var rects: std.ArrayList(root.PaneTree.LeafRect) = .empty;
    root.PaneTree.layout(fixed.allocator(), self.tabs.items[self.app_window.active_tab].tree, whole, &rects) catch return .{ .x = whole.x, .y = whole.y, .w = 0, .h = 0 };
    for (rects.items) |leaf| if (leaf.leaf == pane) return leaf.rect;
    return .{ .x = whole.x, .y = whole.y, .w = 0, .h = 0 };
}

/// 그 작업을 총괄 옆에 연다 — 대화를 보면서 그 작업에 바로 답한다. 총괄의 칸이 그 작업의 탭 왼쪽으로 옮겨 가므로 입력기 · 마우스 · 승인 창이 모두 보통 터미널 그대로다.
/// 창이 좁거나 다른 창의 작업이면 그 작업으로 가기만 한다.
pub fn openBeside(self: *AppSession, key: u64) void {
    const pane = leadPane(self) orelse {
        _ = task_list.openTask(self, key);
        return;
    };
    const found = task_list.findTerm(self, key);
    if (found == null or besideTask(self) or self.anyOverlayOpen() or dock_ops.dockGeometry(self).terminal.w < points(self, least_talk) * 2) {
        _ = task_list.openTask(self, key);
        return;
    }
    const target = self.tabs.items[found.?.tab];
    const beside = found.?.term;
    pane_ops.mergePaneIntoWorkspace(self, pane, found.?.tab);
    // 붙이기는 오른쪽에 붙인다 — 대화가 늘 왼쪽이게 바꾼다.
    if (splitHolding(&target.tree, pane)) |split| if (split.b == .leaf and split.b.leaf == pane) std.mem.swap(root.PaneTree.Node, &split.a, &split.b);
    _ = task_list.openTask(self, beside.surface.id);
    pane_ops.resizeTabPanes(self, target);
    pane_ops.recomputeActivePaneRect(self);
    self.metal_dirty = true;
}
fn splitHolding(node: *root.PaneTree.Node, pane: *const root.Pane) ?*root.PaneTree.Split {
    if (node.* != .split) return null;
    const split = node.split;
    for ([_]*root.PaneTree.Node{ &split.a, &split.b }) |child| {
        if (child.* == .leaf and child.leaf == pane) return split;
        if (splitHolding(child, pane)) |inner| return inner;
    }
    return null;
}
/// 나란히 서 있던 총괄을 제 탭으로 돌려보낸다. `activate` 면 그 탭을 본다.
pub fn goHome(self: *AppSession, activate: bool) void {
    for (self.tabs.items, 0..) |tab, i| if (tab.panes.items.len > 1) if (leadIn(tab)) |pane| {
        pane_ops.promotePaneFrom(self, i, pane, activate);
        self.metal_dirty = true;
        return;
    };
}

/// 총괄 화면을 보고 있으면 지금 보이는 프로젝트(안쪽 null = 모두), 아니면 null.
pub fn viewing(self: *AppSession) ??u64 {
    return if (chief(self) != null) @as(?u64, filterOf(self)) else null;
}
/// 만든 프로젝트의 총괄은 늘 제 프로젝트를 보고, 모든 작업을 보는 총괄은 고른 것을 본다.
pub fn filterOf(self: *AppSession) ?u64 {
    if (chief(self)) |lead| if (task_project.get(self, lead.task.bundle)) |e| return task_list.foldKey(e.name);
    return self.project_view.filter;
}
/// 어느 프로젝트를 보일지 정한다. 대화는 그대로이고 오른쪽만 바뀐다.
pub fn show(self: *AppSession, project: ?u64) void {
    if (self.project_view.filter == project) return;
    self.project_view.filter = project;
    self.project_view.scroll = 0;
    self.metal_dirty = true;
}

fn points(self: *const AppSession, pt: u32) u32 {
    return @intCast(@as(u64, pt) * self.scale_milli / 1000);
}
/// 대화가 이보다 좁아지면 옆에 아무것도 두지 않는다.
const least_talk = 430;
/// 「한눈에 보기」의 폭. 대화가 좁아지면 내지 않는다.
pub fn panelWidth(self: *const AppSession) u32 {
    if (self.project_view.folded or chief(self) == null or besideTask(self)) return 0;
    const area = dock_ops.dockGeometry(self).terminal;
    const least = points(self, 260);
    const talk = points(self, least_talk);
    if (area.w < least + talk) return 0;
    return @min(@max(area.w * 34 / 100, least), @min(points(self, 380), area.w - talk));
}
fn headerHeight(self: *const AppSession) u32 {
    return pane_ops.paneBarHeightPx(self);
}

/// 대화 칸 밖의 우리 자리인가(이름 줄과 오른쪽 칸).
fn owns(self: *const AppSession, x: f64, y: f64) bool {
    if (chief(self) == null or !std.math.isFinite(x) or !std.math.isFinite(y)) return false;
    const area = areaOf(self);
    if (!root.layout_math.pointInRect(x, y, area)) return false;
    return y < @as(f64, @floatFromInt(area.y + headerHeight(self))) or x >= @as(f64, @floatFromInt(area.x + area.w - panelWidth(self)));
}
fn hitAt(self: *const AppSession, x: f64, y: f64) ?list.Frame.Hit {
    if (!owns(self, x, y)) return null;
    const area = areaOf(self);
    const frame = if (self.project_view.frame) |*f| f else return null;
    return frame.hit(x - @as(f64, @floatFromInt(area.x)), y - @as(f64, @floatFromInt(area.y)));
}

/// 우리 자리면 커서 모양을 정하고 true.
pub fn hover(self: *AppSession, x: f64, y: f64) ?bool {
    const state = &self.project_view;
    const found = hitAt(self, x, y);
    const id: ?u64 = if (found) |h| h.id else null;
    if (state.hovered != id) {
        state.hovered = id;
        self.metal_dirty = true;
    }
    return if (owns(self, x, y)) found != null else null;
}
pub fn pointer(self: *AppSession, kind: i32, button: i32, x: f64, y: f64) bool {
    if (self.anyOverlayOpen() or !owns(self, x, y)) return false;
    if (kind == 1 and button == 0) if (hitAt(self, x, y)) |h| switch (h.intent) {
        .open => |key| openBeside(self, key),
        else => task_list.run(self, h.intent),
    };
    return true;
}
pub fn scroll(self: *AppSession, lines: i32, x: f64, y: f64) bool {
    if (!owns(self, x, y)) return false;
    const frame = if (self.project_view.frame) |*f| f else return true;
    const next = @as(i64, self.project_view.scroll) - @as(i64, lines) * self.cell_height_px;
    self.project_view.scroll = @intCast(@max(0, @min(@as(i64, frame.max_scroll), next)));
    self.metal_dirty = true;
    return true;
}
pub fn toggle(self: *AppSession) void {
    self.project_view.folded = !self.project_view.folded;
    self.metal_dirty = true;
}

/// 창 좌표로 그 단추의 자리(보일 때만) — 단추가 띄우는 메뉴가 그 아래에 서게.
pub fn rectOf(self: *const AppSession, want: list.Intent) ?maru.chrome.ui.layout.UiRect {
    if (chief(self) == null) return null;
    const frame = if (self.project_view.frame) |*f| f else return null;
    const area = areaOf(self);
    for (frame.actions) |entry| if (std.meta.eql(entry.intent, want)) {
        const at = frame.tree.entries[frame.tree.find(entry.id) orelse return null];
        const r = at.rect;
        const seen = maru.chrome.ui.layout.intersectRect(r, at.effective_clip orelse r);
        if (seen.height < r.height) return null;
        return .{ .x = r.x + @as(f32, @floatFromInt(area.x)), .y = r.y + @as(f32, @floatFromInt(area.y)), .width = r.width, .height = r.height };
    };
    return null;
}

/// tick 이 부른다. 총괄 표식이 서거나 칸을 접어 폭이 달라졌으면 터미널 격자를 다시 맞춘다(탭을 바꿀 때는 `switchTab` 이 한다).
pub fn settle(self: *AppSession) void {
    // 나란히 보던 작업을 떠났으면 총괄은 제 탭으로 돌아간다 — 다음에 그 작업을 열 때 총괄까지 따라오지 않게.
    if (!besideTask(self)) goHome(self, false);
    if (panelWidth(self) > 0) countUsage(self) catch {};
    const want = panelWidth(self);
    if (want == self.project_view.applied) return;
    self.project_view.applied = want;
    if (self.tabs.items.len == 0) return;
    pane_ops.resizeTabPanes(self, self.tabs.items[self.app_window.active_tab]);
    pane_ops.recomputeActivePaneRect(self);
    self.metal_dirty = true;
}

/// 보이는 작업들과 그 총괄의 사용량을 조금씩 센다.
fn countUsage(self: *AppSession) !void {
    const now = root.monotonicMs();
    if (now < self.project_view.usage_due_ms) return;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    switch (task_usage.pump(self, try usageTerms(self, arena.allocator()))) {
        .counted => self.metal_dirty = true,
        .looked => {},
        .idle => self.project_view.usage_due_ms = now + 500,
    }
}
fn usageTerms(self: *AppSession, a: std.mem.Allocator) ![]const *Term {
    var out: std.ArrayList(*Term) = .empty;
    try out.append(a, chief(self) orelse return &.{});
    const project: ?[]const u8 = if (filterOf(self)) |wanted| try task_chief.nameOf(wanted, a) else null;
    for (try task_chief.members(project, a)) |member| try out.append(a, member.term);
    return out.items;
}
pub fn toggleUsage(self: *AppSession) void {
    self.project_view.usage_open = !self.project_view.usage_open;
    self.metal_dirty = true;
}

pub fn spins(self: *const AppSession) bool {
    return chief(self) != null and if (self.project_view.frame) |*frame| frame.epoch != null and frame.spins() else false;
}
/// 도는 점만 새 위상으로(`task_list.stepSpinner` 와 같은 까닭).
pub fn stepSpinner(self: *AppSession) void {
    const state = &self.project_view;
    if (state.spin_quads.items.len == 0 or chief(self) == null) return;
    const frame = if (state.frame) |*frame| frame else return;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const ops = arena.allocator().alloc(maru.chrome.draw.Op, frame.spinnerCapacity()) catch return;
    var next: std.ArrayList(root.metal_frame.GpuQuad) = .empty;
    defer next.deinit(self.allocator);
    appendQuads(self, &next, frame.spinnerOps(ops, self.agent_spin_frame), &self.buildChromeTokens());
    if (self.metal_buffer.swapQuads(state.spin_quads.items, next.items)) {
        std.mem.swap(std.ArrayList(root.metal_frame.GpuQuad), &state.spin_quads, &next);
    } else self.metal_dirty = true;
}
fn appendQuads(self: *AppSession, out: *std.ArrayList(root.metal_frame.GpuQuad), ops: []const maru.chrome.draw.Op, tk: *const maru.chrome.Tokens) void {
    const area = areaOf(self);
    root.chrome_draw_lowering.appendBackgroundQuads(self.allocator, &.{.{ .layer = .sidebar, .ops = ops }}, tk, area.x, area.y, out, root.metal_frame.quad_layer.header);
}

// ── 그리기 ──

/// 판정자가 누를 자리(`hub.controls`). 좌표는 창의 것이다.
pub fn appendControls(self: *AppSession, a: std.mem.Allocator, out: *std.array_list.Managed(std.json.Value)) !void {
    if (chief(self) == null) return;
    const frame = if (self.project_view.frame) |*value| value else return;
    const area = areaOf(self);
    const scale: f64 = 1000.0 / @as(f64, @floatFromInt(@max(self.scale_milli, 1)));
    for (frame.actions) |action| {
        const entry = frame.tree.entries[frame.tree.find(action.id) orelse continue];
        const rect = maru.chrome.ui.layout.intersectRect(entry.rect, entry.effective_clip orelse entry.rect);
        if (rect.width <= 0 or rect.height <= 0) continue;
        const x = if (action.intent == .open) rect.x + 6 else rect.x + rect.width / 2; // 카드 안의 단추를 겨누지 않게
        const y = if (action.intent == .open) rect.y + 6 else rect.y + rect.height / 2;
        try out.append(try @import("../control_automation.zig").json(a, .{
            .control = try std.fmt.allocPrint(a, "p{x}", .{action.id}),
            .intent = try std.fmt.allocPrint(a, "project_{s}", .{@tagName(action.intent)}),
            .label = if (entry.semantics) |sem| sem.label else "",
            .enabled = true,
            .surface = switch (action.intent) {
                .open, .settle, .close, .restart, .changes, .finish, .tidy, .stop, .merge_later, .lead_model, .lead_effort, .lead_projects => |key| @as(?u64, key),
                else => null,
            },
            .x = (@as(f64, x) + @as(f64, @floatFromInt(area.x))) * scale,
            .y = (@as(f64, y) + @as(f64, @floatFromInt(area.y))) * scale,
            .width = @as(f64, rect.width) * scale,
            .height = @as(f64, rect.height) * scale,
        }));
    }
}

/// 지금 상태로 화면을 다시 짓는다(바뀐 것이 없으면 그대로). 프로젝트 화면이 아니면 null.
pub fn refresh(self: *AppSession, a: std.mem.Allocator) !?*list.Frame {
    const state = &self.project_view;
    const term = chief(self) orelse {
        if (state.frame) |*frame| frame.invalidate();
        state.spin_quads.clearRetainingCapacity();
        return null;
    };
    const area = areaOf(self);
    const header = headerHeight(self);
    if (area.w == 0 or area.h <= header or self.cell_width_px == 0 or self.cell_height_px == 0) return null;
    if (state.frame == null) state.frame = list.Frame.init(self.allocator);
    const frame = &state.frame.?;
    var props = try build(self, a, term);
    props.width = @floatFromInt(area.w);
    props.height = @floatFromInt(area.h);
    props.header_height = @floatFromInt(header);
    props.panel_width = @floatFromInt(panelWidth(self));
    props.row_height = task_list.rowHeight(self);
    props.scale_milli = self.scale_milli;
    props.scroll_offset = state.scroll;
    var h = std.hash.Wyhash.init(@backingInt(i18n.lang()));
    for ([_]u32{ area.w, area.h, header, panelWidth(self), props.row_height, props.scale_milli, props.scroll_offset }) |v| h.update(std.mem.asBytes(&v));
    std.hash.autoHashStrat(&h, .{ props.name, props.status, props.marker, props.header, props.sections, props.notes, props.empty }, .Deep);
    props.epoch = h.final();
    if (frame.epoch != props.epoch) try view.rebuild(frame, props);
    state.scroll = frame.scroll_offset;
    return frame;
}

pub fn collect(self: *AppSession, collected: *std.ArrayList(AppSession.CollectedPane)) void {
    const state = &self.project_view;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const frame = (refresh(self, a) catch return) orelse return;
    const area = areaOf(self);
    const tk = self.buildChromeTokens();
    const draws = frame.view(a, state.hovered, self.agent_spin_frame, &tk) catch return;
    appendQuads(self, &self.gpu_quads, draws.ops, &tk);
    state.spin_quads.clearRetainingCapacity();
    appendQuads(self, &state.spin_quads, frame.spinnerOps(a.alloc(maru.chrome.draw.Op, frame.spinnerCapacity()) catch return, self.agent_spin_frame), &tk);
    const cols: u16 = @intCast(@min(area.w / self.cell_width_px, std.math.maxInt(u16)));
    const rows: u16 = @intCast(@min(area.h / self.cell_height_px, std.math.maxInt(u16)));
    const fingerprint = root.chrome_draw_lowering.richTextFingerprint(draws.ops, &tk, self.cell_width_px, self.cell_height_px, cols, rows, 0) ^ self.scale_milli;
    if (!root.MeasuredTextCache.hit(state.text_cache, fingerprint)) {
        var request = root.chrome_system_text.prepareRequest(self.allocator, fingerprint, draws.ops, &tk, self.cell_width_px, .{ .family = self.appearance.font.family, .fallback = self.appearance.font.fallback }) catch return;
        defer request.deinit(self.allocator);
        var shaped = root.chrome_system_text.shapeRequest(self.allocator, &request, self.scale_milli) catch return;
        defer shaped.deinit(self.allocator);
        const artifact = root.chrome_system_text.resolveArtifact(self.allocator, &self.renderer_state.font_registry, shaped) catch return;
        root.MeasuredTextCache.store(&state.text_cache, self.allocator, fingerprint, artifact, 0);
    }
    if (state.text_cache) |*cache| {
        const dl = root.chrome_system_text.emptyDrawList(self.allocator, cache.records.len) catch return;
        self.collectMeasuredTextFromCache(collected, dl, cache, pane_ops.paneFrameBuilder(self), .{ .x = area.x, .y = area.y, .w = area.w, .h = area.h }, .{ .sidebar_search = .{
            .origin_x = area.x,
            .origin_y = area.y,
            .colors = .{ .default_fg = self.appearance.theme.foreground },
        } });
    }
}

fn build(self: *AppSession, a: std.mem.Allocator, term: *Term) !view.Props {
    const key = term.surface.id;
    // 보던 프로젝트의 작업이 모두 닫혔으면 이름을 알 길이 없다 — 모두 보기로 돌아간다.
    if (self.project_view.filter) |wanted| if (try task_chief.nameOf(wanted, a) == null) show(self, null);
    const project: ?[]const u8 = if (filterOf(self)) |wanted| try task_chief.nameOf(wanted, a) else null;
    const many = if (task_project.get(self, term.task.bundle)) |e| e.folders.len > 1 else false; // 폴더가 여럿이면 어느 것인지 적는다
    var answers: std.ArrayList(view.Card) = .empty;
    var review: std.ArrayList(view.Card) = .empty;
    var working: std.ArrayList(view.Card) = .empty;
    var resting: std.ArrayList(view.Card) = .empty;
    for (try task_chief.members(project, a)) |member| {
        if (member.term.task.settled and member.term.agent_state != .blocked) continue; // 치운 것은 왼쪽 목록의 「치운 작업」에 있다
        var card, const group = try describe(a, member);
        if (project == null) card.project = try task_list.projectName(member.owner, member.term, a);
        if (many) if (try task_project.folderOfTerm(a, member)) |folder| {
            card.project = maru.session.task_project.folderName(folder);
        };
        try (switch (group) {
            .answers => &answers,
            .review => &review,
            .working => &working,
            .resting => &resting,
        }).append(a, card);
    }
    if (project == null or many) for ([_][]view.Card{ answers.items, review.items, working.items, resting.items }) |cards| {
        try sortByProject(a, cards); // 한 프로젝트의 것이 이어 서게
    };
    const state = switch (term.agent_state) {
        .running => i18n.t(.task_list_working),
        .blocked => i18n.t(.task_list_approval),
        .idle, .unknown => if (term.agent_kind == .none and term.task.ran) i18n.t(.task_list_stopped) else "",
    };
    // 아직 말을 건 적이 없으면 무엇을 물을 수 있는지 보인다 — AI 에게 먼저 정리시키면 그것부터 사용량이 든다.
    const fresh = term.agent_kind != .none and term.agent_state != .running and term.agent_state != .blocked and !term.task.worked;
    const title = i18n.t(.chief_title);
    const news: ?[]const u8 = if (task_chief.latestOutcome(key)) |text| try a.dupe(u8, text) else null;
    const said = if (news) |text| text else if (fresh) i18n.t(.chief_hint) else state;
    var header: std.ArrayList(view.Press) = .empty;
    if (term.agent_kind == .none and term.task.ran) try header.append(a, .{ .label = i18n.t(.task_list_resume), .intent = .{ .restart = key }, .primary = true });
    const runner: maru.agent_role.Provider = if (task_chief.runnerOf(term) == .codex) .codex else .claude;
    const beside = besideTask(self);
    if (!beside) try header.append(a, .{ .label = try std.fmt.allocPrint(a, "{s} ▾", .{project orelse i18n.t(.chief_all)}), .intent = .{ .lead_projects = key } });
    try header.append(a, .{ .label = try std.fmt.allocPrint(a, "{s} ▾", .{try @import("lead_menu.zig").label(self, a, runner)}), .intent = .{ .lead_model = key } });
    try header.append(a, .{ .label = try std.fmt.allocPrint(a, "{s} ▾", .{try @import("lead_menu.zig").effortLabel(self, a, runner)}), .intent = .{ .lead_effort = key } });
    // 나란히 볼 때는 카드들로 돌아가는 단추다.
    try header.append(a, if (beside)
        .{ .label = i18n.t(.project_overview_show), .intent = if (filterOf(self)) |shown| .{ .project = shown } else .lead }
    else
        .{ .label = i18n.t(if (panelWidth(self) > 0) .project_overview_hide else .project_overview_show), .intent = .overview });
    return .{
        .width = 0,
        .height = 0,
        .header_height = 0,
        .panel_width = 0,
        .row_height = 0,
        .name = project orelse title,
        .status = if (project == null) said else if (said.len > 0) try std.fmt.allocPrint(a, "{s} · {s}", .{ title, said }) else title,
        .marker = switch (term.agent_state) {
            .running => .running,
            .blocked => .waiting,
            else => .idle,
        },
        .header = header.items,
        .sections = try a.dupe(view.Section, &.{
            .{ .label = i18n.t(.task_list_answers), .accent = true, .cards = answers.items },
            .{ .label = i18n.t(.project_review), .cards = review.items },
            .{ .label = i18n.t(.project_working), .cards = working.items },
            .{ .label = i18n.t(.project_resting), .cards = resting.items },
            .{ .label = i18n.t(.schedule_section), .cards = try scheduleCards(self, a, project) },
            .{ .label = i18n.t(.usage_section), .cards = if (self.project_view.usage_open) try usageCards(self, a) else &.{} },
        }),
        .notes = try std.mem.concat(a, view.Note, &.{ if (project) |name| try projectNotes(self, a, name) else &.{}, try usageNote(self, a) }), // 지침과 기억은 프로젝트마다 따로다
        .empty = i18n.t(if (project == null) .chief_empty else .project_empty),
        .epoch = 0,
    };
}

/// 예약해 둔 일. 프로젝트 하나를 볼 때는 그 프로젝트의 것만이다.
fn scheduleCards(self: *AppSession, a: std.mem.Allocator, project: ?[]const u8) ![]view.Card {
    var out: std.ArrayList(view.Card) = .empty;
    for (task_schedule.items(self)) |*e| {
        if (project) |name| if (!std.mem.eql(u8, e.project, name)) continue;
        try out.append(a, .{
            .key = e.id,
            .marker = .idle,
            .title = try a.dupe(u8, e.title),
            .project = if (project == null) try a.dupe(u8, e.project) else "",
            .said = try a.dupe(u8, e.note),
            // 한 번만 할 것은 그때가 곧 다음이다.
            .meta = if (e.on and e.date.len > 0) try task_schedule.when(a, e) else try std.fmt.allocPrint(a, "{s} · {s}", .{ try task_schedule.when(a, e), try task_schedule.nextText(self, a, e) }),
            .presses = try a.dupe(view.Press, &.{
                .{ .label = i18n.t(.schedule_run), .intent = .{ .schedule_run = e.id } },
                .{ .label = i18n.t(if (e.on) .schedule_pause else .schedule_resume), .intent = .{ .schedule_toggle = e.id } },
                .{ .label = i18n.t(.schedule_remove), .intent = .{ .schedule_remove = e.id } },
            }),
            .still = true,
        });
    }
    return out.items;
}
/// 많이 쓴 것부터. 총괄도 함께 센다.
fn usageCards(self: *AppSession, a: std.mem.Allocator) ![]view.Card {
    var sum: u64 = 0;
    const Row = struct { term: *Term, total: u64 };
    var rows: std.ArrayList(Row) = .empty;
    for (try usageTerms(self, a)) |term| if (task_usage.of(term)) |tally| {
        try rows.append(a, .{ .term = term, .total = tally.total() });
        sum += tally.total();
    };
    std.mem.sort(Row, rows.items, {}, struct {
        fn more(_: void, x: Row, y: Row) bool {
            return x.total > y.total;
        }
    }.more);
    var out: std.ArrayList(view.Card) = .empty;
    for (rows.items) |row| try out.append(a, .{
        .key = row.term.surface.id,
        .marker = .idle,
        .agent = if (task_chief.runnerOf(row.term) == .codex) .codex else .claude,
        .title = try a.dupe(u8, for (root.liveWindows()) |window| {
            if (task_list.titleFor(window, row.term.surface.id)) |name| break name;
        } else ""),
        .age = try std.fmt.allocPrint(a, "{s} · {d}%", .{ try task_usage.text(a, row.total), if (sum > 0) row.total * 100 / sum else 0 }),
        .compact = true,
    });
    return out.items;
}
/// 모두 얼마나 썼나 한 줄. 센 것이 없으면 내지 않는다.
fn usageNote(self: *AppSession, a: std.mem.Allocator) ![]const view.Note {
    var sum: task_usage.Tally = .{};
    var remote = false;
    for (try usageTerms(self, a)) |term| {
        if (task_usage.of(term)) |tally| sum = sum.plus(tally);
        remote = remote or root.termCwdIsRemote(term);
    }
    if (sum.total() == 0) return &.{};
    const line = i18n.format(try a.alloc(u8, 512), i18n.t(.usage_line), &.{ .{ .s = try task_usage.text(a, sum.total()) }, .{ .s = try task_usage.text(a, sum.cached) }, .{ .s = try task_usage.text(a, sum.fresh) }, .{ .s = try task_usage.text(a, sum.output) } });
    return a.dupe(view.Note, &.{.{
        .label = i18n.t(.usage_section),
        .text = if (remote) try std.fmt.allocPrint(a, "{s} {s}", .{ line, i18n.t(.usage_no_remote) }) else line,
        .press = .{ .label = i18n.t(if (self.project_view.usage_open) .usage_hide else .usage_show), .intent = .usage },
    }});
}
fn projectNotes(self: *AppSession, a: std.mem.Allocator, project: []const u8) ![]const view.Note {
    const key = task_list.foldKey(project);
    var out: std.ArrayList(view.Note) = .empty;
    if (task_project.byKey(self, key)) |e| {
        try out.append(a, .{ .label = i18n.t(.project_goal), .text = if (e.goal.len > 0) try a.dupe(u8, e.goal) else i18n.t(.project_goal_empty), .press = .{ .label = i18n.t(.project_edit), .intent = .{ .made_edit = key } } });
        var kept: std.ArrayList(u8) = .empty;
        for (e.folders) |folder| try kept.print(a, "{s}{s}", .{ if (kept.items.len > 0) " · " else "", maru.session.task_project.folderName(folder) });
        for (try task_project.files(self, a, e.id)) |name| try kept.print(a, "{s}{s}", .{ if (kept.items.len > 0) " · " else "", name });
        try out.append(a, .{ .label = i18n.t(.project_files), .text = if (kept.items.len > 0) kept.items else i18n.t(.project_files_empty), .press = .{ .label = i18n.t(.project_files_change), .intent = .{ .made_files = key } } });
    }
    // 이 컴퓨터에 폴더가 없으면(SSH) 적어 둘 자리도 없다.
    const dir = task_chief.noteDirFor(self, a, project) catch return out.items;
    refreshNotes(self, a, key, dir);
    const notes = &self.project_view.notes.?;
    const rules = notes.instructions[0..notes.rules_len];
    const memory = notes.memory[0..notes.memory_len];
    try out.appendSlice(a, &.{
        .{ .label = i18n.t(.project_rules), .text = if (rules.len > 0) rules else i18n.t(.project_rules_empty), .press = .{ .label = i18n.t(.project_edit), .intent = .{ .chief_rules = key } } },
        .{ .label = i18n.t(.project_memory), .text = if (memory.len > 0) memory else i18n.t(.project_memory_empty), .press = .{ .label = i18n.t(.project_edit), .intent = .{ .chief_memory = key } } },
    });
    return out.items;
}
/// 같은 프로젝트의 카드를 처음 나온 자리로 모은다. 묶음 안의 차례는 그대로다.
fn sortByProject(a: std.mem.Allocator, cards: []view.Card) !void {
    const from = try a.dupe(view.Card, cards);
    var n: usize = 0;
    for (from, 0..) |first, i| {
        for (from[0..i]) |before| {
            if (std.mem.eql(u8, before.project, first.project)) break;
        } else for (from[i..]) |card| if (std.mem.eql(u8, card.project, first.project)) {
            cards[n] = card;
            n += 1;
        };
    }
}

const Group = enum { answers, review, working, resting };
fn describe(a: std.mem.Allocator, member: task_chief.Found) !struct { view.Card, Group } {
    const owner = member.owner;
    const term = member.term;
    const key = term.surface.id;
    const slot = agent_ops.primaryHookSlot(owner, term);
    const ask = slot.transcript.owned.ask();
    const off = term.agent_kind == .none;
    const running = !off and term.agent_state == .running;
    const need = if (off) board.Need.none else board.need(task_list.boardState(term.agent_state), ask.len > 0, &term.task);
    var card: view.Card = .{
        .key = key,
        .marker = if (off and term.task.ran) .stopped else if (need.answers()) .waiting else if (need == .unread) .unread else if (running) .running else .idle,
        .agent = switch (task_chief.runnerOf(term)) {
            .none => .none,
            .claude => .claude,
            .codex => .codex,
        },
        .title = try a.dupe(u8, task_list.titleFor(owner, key) orelse ""),
        .age = try task_list.agoText(a, owner, term),
    };
    var presses: std.ArrayList(view.Press) = .empty;
    if (need.answers()) {
        // 고르는 창이면 여기서 바로 고른다. 여러 개를 고르는 물음은 그 터미널에서 — 무엇이 켜졌는지 보면서 해야 한다.
        const choice = task_chief.choiceFor(member, a) catch null;
        if (choice) |shown| if (!shown.many()) {
            card.said = try a.dupe(u8, shown.question);
            for (shown.options) |option| if (std.mem.startsWith(u8, option.label, "Type something")) {
                try presses.append(a, .{ .label = i18n.t(.project_open), .intent = .{ .open = key } }); // 직접 쓰는 답은 그 터미널에서
            } else try presses.append(a, .{ .label = try a.dupe(u8, option.label[0..board.clampLen(option.label, 48)]), .intent = .{ .pick = .{ .key = key, .number = option.number } } });
            card.presses = presses.items;
            return .{ card, .answers };
        };
        card.said = if (choice) |shown| try a.dupe(u8, shown.question) else if (term.agent_state == .blocked)
            try std.fmt.allocPrint(a, "{s} · {s}", .{ i18n.t(.task_list_approval), slot.tool.text() })
        else
            try a.dupe(u8, ask);
        try presses.append(a, .{ .label = i18n.t(.project_open), .intent = .{ .open = key }, .primary = true });
        card.presses = presses.items;
        return .{ card, .answers };
    }
    if (running or (off and !term.task.ran)) {
        card.said = try a.dupe(u8, slot.transcript.prompt());
        card.meta = if (off) i18n.t(.task_list_shell) else if (slot.tool.text().len > 0) try a.dupe(u8, slot.tool.text()) else i18n.t(.task_list_working);
        if (running) try presses.append(a, .{ .label = i18n.t(.project_stop), .intent = .{ .stop = key } });
        if (term.task.wrap == .merge or task_merge.mayMerge(owner, term))
            try presses.append(a, .{ .label = i18n.t(if (term.task.wrap == .merge) .project_merge_later_on else .project_merge_later), .intent = .{ .merge_later = key } });
        card.presses = presses.items;
        return .{ card, .working };
    }
    card.said = try a.dupe(u8, slot.transcript.reply());
    card.meta = i18n.t(if (off) .task_list_stopped else if (need == .unread) .task_list_new_result else .task_list_seen);
    // 바뀐 것이 있으면 검토할 것이다. 합치는 중이거나 합친 뒤의 말은 띠와 같다.
    if (try task_merge.line(owner, a, key, false)) |line| {
        const r = line.result;
        card.files, card.added, card.removed = .{ r.files, r.added, r.removed };
        card.meta = r.note;
        switch (r.next) {
            .none => if (r.note.len == 0) {
                try presses.append(a, .{ .label = i18n.t(.task_merge_finish), .intent = .{ .finish = key }, .primary = true });
                try presses.append(a, .{ .label = i18n.t(.task_merge_changes), .intent = .{ .changes = key } });
            },
            .tidy => try presses.append(a, .{ .label = i18n.t(.task_merge_tidy_short), .intent = .{ .tidy = key }, .primary = true }),
            .close => {},
        }
        try presses.append(a, .{ .label = i18n.t(.task_list_close), .intent = .{ .close = key }, .primary = r.next == .close });
        card.presses = presses.items;
        return .{ card, .review };
    }
    if (need != .unread and !off) {
        card.compact = true;
        return .{ card, .resting };
    }
    if (off) try presses.append(a, .{ .label = i18n.t(if (term.task.worked) .task_list_resume else .task_list_restart), .intent = .{ .restart = key }, .primary = true });
    try presses.append(a, .{ .label = i18n.t(.task_list_settle), .intent = .{ .settle = key } });
    try presses.append(a, .{ .label = i18n.t(.task_list_close), .intent = .{ .close = key } });
    card.presses = presses.items;
    return .{ card, if (need == .unread) .review else .resting };
}

fn refreshNotes(self: *AppSession, a: std.mem.Allocator, key: u64, dir: []const u8) void {
    const state = &self.project_view;
    const now = root.monotonicMs();
    if (state.notes) |notes| if (notes.key == key and now -| notes.at_ms < notes_every_ms) return;
    state.notes = .{ .key = key, .at_ms = now };
    const kept = &state.notes.?;
    const notes = task_chief.notesAt(self, a, dir);
    for ([_][]const u8{ notes.instructions, notes.memory }, [_]*[note_bytes]u8{ &kept.instructions, &kept.memory }, [_]*usize{ &kept.rules_len, &kept.memory_len }) |text, buf, len| {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        len.* = board.clampLen(trimmed, note_bytes);
        @memcpy(buf[0..len.*], trimmed[0..len.*]);
    }
}
