//! 사이드바 「작업」 목록을 앱 상태와 잇는다 — 터미널들을 모아 `task_board` 규칙으로 줄을 짓고, 누른 일을 실행한다.
//!
//! 작업 = 에이전트가 도는 터미널 하나다. 어느 창에 있든 모든 창의 목록에 선다. 목록은 자기 상태를 거의 들지 않는다: 줄은 프레임마다 살아 있는 터미널에서 다시
//! 짓고(포인터를 들고 있지 않는다), 안 본 결과·치움·제목만 터미널이 들고 다닌다(`Term.task`). 계약: docs/task-list.md.
const std = @import("std");
const builtin = @import("builtin");
const maru = @import("maru");
const root = @import("../app_session.zig");
const agent_ops = @import("agent.zig");
const git_ops = @import("git.zig");
const pane_ops = @import("pane.zig");
const settings_ops = @import("settings.zig");
const term_ops = @import("term.zig");
const task_leftover = @import("task_leftover.zig");
const command_catalog = @import("../command_catalog.zig");
const sidebar_ops = @import("sidebar.zig");
const task_merge = @import("task_merge.zig");
const task_project = @import("task_project.zig");
const task_wiring = @import("task_wiring.zig");
const task_chief = @import("task_chief.zig");
const lead_menu = @import("lead_menu.zig");
const project_view = @import("project_view.zig");
const tab_ops = @import("tab.zig");
const review_pane = @import("review_pane.zig");
const board = maru.session.task_board;
const c = maru.chrome.components.task_list;
const i18n = maru.i18n;
const AppSession = root.AppSession;
const Term = root.Term;

pub const Mode = c.Mode;
const max_held = 64;
/// 포인터가 이만큼 가만히 있으면 누르려는 것이 아니다 — 붙들던 줄을 놓아 새로 기다리는 작업이 위로 온다.
const hold_ms = 3000;

pub const State = struct {
    frame: ?c.Frame = null,
    /// 지난 투영이 내보낸 도는 점들. 위상이 넘어가면 화면 버퍼에서 이것을 찾아 바꿔 놓는다(`stepSpinner`).
    spin_quads: std.ArrayList(root.metal_frame.GpuQuad) = .empty,
    text_cache: ?root.MeasuredTextCache = null,
    scroll: u32 = 0,
    hovered: ?u64 = null,
    /// 포인터가 올라간 줄의 작업 — 그 줄에도 끝 단추를 보인다.
    hovered_task: ?u64 = null,
    /// 지금 보이는 차례(⌘1–9 와 앞뒤 작업으로 가기가 쓴다).
    order: std.ArrayList(u64) = .empty,
    /// 우클릭 메뉴에 지금 떠 있는 항목들이 할 일(null = 이름 바꾸기). 줄이 밑에서 바뀌어도 고른 말 그대로 한다.
    menu: [6]?c.Intent = @splat(null),
    show_settled: bool = false,
    /// 「남은 폴더」를 펴 두었나.
    show_leftovers: bool = false,
    /// 포인터가 목록 위에 있는 동안의 「답 필요」·「새 결과」 묶음 — 누르려던 줄이 도망가지 않게 붙든다. null = 붙들지 않음. `held_keys` 는 앞이
    /// 「답 필요」, 뒤가 「새 결과」다.
    held: ?struct { answers: u8 = 0, fresh: u8 = 0 } = null,
    held_keys: [max_held]u64 = undefined,
    held_ms: u64 = 0,
    /// 화면을 고른 값. null 이면 설정(`sidebar.view`)을 따른다. 시험은 카드 목록이 기본이다 — 옛 시험들이 그 줄을 본다.
    mode: ?Mode = if (builtin.is_test) .workspaces else null,
    projects: std.AutoHashMapUnmanaged(u64, ProjectName) = .empty,
    /// 다른 창 작업들의 지문 — 그 창에서 바뀐 것을 이 창도 다시 그리게 한다.
    others_marks: u64 = 0,
    /// 마지막으로 저장을 부탁한 표식들의 지문. 처음 한 번은 견줄 것이 없어 부탁하지 않는다.
    saved_marks: ?u64 = null,
    /// 접어 둔 묶음의 이름들(이 창의 것 — workspace 파일의 창 줄에 남는다).
    folded: std.ArrayList([]u8) = .empty,
    /// 이름 상자에 처음 넣은 제목의 지문 — 그대로 확정하면 이름을 붙이지 않는다(저절로 바뀌는 제목을 얼리지 않게).
    rename_seed: u64 = 0,
    /// 「다시 시작」을 누른 작업과 그때. 셸이 입력을 기다린다고 알 때까지 잠깐 기다렸다 명령을 넣는다.
    restart: ?struct { key: u64, at_ms: u64, ready_ms: ?u64 = null } = null,

    pub fn deinit(self: *State, a: std.mem.Allocator) void {
        if (self.frame) |*frame| frame.deinit();
        self.spin_quads.deinit(a);
        root.MeasuredTextCache.clear(&self.text_cache, a);
        self.projects.deinit(a);
        self.order.deinit(a);
        for (self.folded.items) |name| a.free(name);
        self.folded.deinit(a);
    }
};

/// 묶음 이름의 캐시 — 폴더가 바뀔 때만 `.git` 을 다시 찾는다.
const ProjectName = struct {
    /// 사용자가 만든 프로젝트의 번호.
    bundle: u32 = 0,
    cwd_hash: u64,
    root_hash: u64 = 0,
    buf: [64]u8 = undefined,
    len: u8 = 0,
    pub fn text(self: *const ProjectName) []const u8 {
        return self.buf[0..self.len];
    }
};

pub fn mode(self: *const AppSession) Mode {
    if (self.task_list.mode) |chosen| return chosen;
    return switch (self.loaded_config.config.sidebar.view) {
        .tasks => .tasks,
        .workspaces => .workspaces,
    };
}

fn available(self: *const AppSession) bool {
    return self.titlebar_strip_px != 0 and !self.chrome_minimal and !self.devtools_window;
}

/// 작업 목록이 워크스페이스 카드 자리를 덮고 있나. 터미널이 하나도 없으면(복구된 세션만 있는 창) 카드 쪽을 보인다.
pub fn covers(self: *const AppSession) bool {
    return available(self) and self.tabs.items.len > 0 and mode(self) == .tasks;
}

/// 검색 줄 아래에 늘 있는 탭 줄(작업 | 워크스페이스)의 높이.
pub fn navHeight(self: *const AppSession) u32 {
    return if (available(self)) self.chromeBarHeightPx() else 0;
}

fn navTop(self: *const AppSession) u32 {
    return sidebar_ops.sidebarSearchBandTopPx(self) +| self.chromeBarHeightPx();
}

pub fn rowHeight(self: *const AppSession) u32 {
    return maru.chrome.ui.typography.lineHeightPx(.body, self.scale_milli) + @as(u32, @intCast(@divFloor(2 * @as(u64, self.scale_milli) + 999, 1000)));
}

fn bottom(self: *const AppSession) u32 {
    return self.backing_height_px -| @import("status_bar.zig").statusBarHeightPx(self);
}

/// 이 좌표가 작업 화면의 것인가(누를 것이 없는 빈자리 포함 — 뒤의 카드나 창 끌기로 새지 않게).
pub fn isRegion(self: *const AppSession, x: f64, y: f64) bool {
    if (self.sidebar_collapsed or !available(self) or !sidebar_ops.inSidebar(self, x) or !std.math.isFinite(y)) return false;
    const top: f64 = @floatFromInt(navTop(self));
    if (y < top) return false;
    const end = if (covers(self)) bottom(self) else navTop(self) +| navHeight(self);
    return y < @as(f64, @floatFromInt(end));
}

fn hitAt(self: *const AppSession, x: f64, y: f64) ?c.Frame.Hit {
    if (!isRegion(self, x, y)) return null;
    const frame = if (self.task_list.frame) |*f| f else return null;
    return frame.hit(x, y);
}
pub fn isControl(self: *const AppSession, x: f64, y: f64) bool {
    return hitAt(self, x, y) != null;
}

/// 포인터가 움직였다. 목록 위에 머무는 동안에는 「답 필요」 묶음을 붙들어 줄이 움직이지 않는다.
pub fn hover(self: *AppSession, x: f64, y: f64) void {
    const state = &self.task_list;
    const found_hit = hitAt(self, x, y);
    const id: ?u64 = if (found_hit) |h| h.id else null;
    state.hovered_task = if (found_hit) |h| switch (h.intent) {
        .open, .settle, .close, .restart, .changes, .finish, .tidy => |key| key,
        else => null,
    } else null;
    if (state.hovered != id) {
        state.hovered = id;
        self.metal_dirty = true;
    }
    const inside = covers(self) and isRegion(self, x, y);
    if (inside) state.held_ms = self.awakeMs();
    if (inside and state.held == null) {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const found = gather(self, a) catch return;
        // 지금 보이는 차례 그대로 붙든다.
        const lines = board.arrange(a, found.items, null, false) catch return;
        state.held = .{};
        const held = &state.held.?;
        var in_fresh = false;
        for (lines) |line| switch (line) {
            .answers, .chief => {},
            .fresh => in_fresh = true,
            .project, .settled => break,
            .task => |i| {
                const n = held.answers + held.fresh;
                if (n == max_held) break;
                state.held_keys[n] = found.items[i].key;
                if (in_fresh) held.fresh += 1 else held.answers += 1;
            },
        };
    } else if (!inside and state.held != null) {
        state.held = null;
        self.metal_dirty = true;
    }
}

pub fn pointer(self: *AppSession, kind: i32, button: i32, x: f64, y: f64) bool {
    if (self.anyOverlayOpen() or !isRegion(self, x, y)) return false;
    if (kind != 1 or button != 0) return true;
    const found = hitAt(self, x, y);
    if (self.sidebar_search_active) {
        sidebar_ops.blurSidebarSearch(self); // 조합을 확정하고 검색어는 남긴다
        if (self.sidebar_search_active) return true; // 확정을 거절당했다 — 주인을 바꾸지 않는다
    }
    if (found) |h| run(self, h.intent);
    return true;
}

/// 누른 것을 한다(줄·단추·우클릭 메뉴가 함께 쓴다).
pub fn run(self: *AppSession, intent: c.Intent) void {
    // 다른 창의 작업이면 그 창을 앞으로 부르고 거기서 한다 — 확인 창이나 도크가 안 보이는 창에 뜨지 않게.
    switch (intent) {
        .open, .close, .changes, .finish, .tidy, .restart => |key| if (findTerm(self, key) == null) {
            const owner = ownerOf(self, key) orelse return;
            if (!owner.anyOverlayOpen()) run(owner, intent); // 묻고 있는 것이 있으면 그것부터다
            // 끝난 작업을 닫는 것처럼 물을 것이 없으면 창을 부르지 않는다 — 여러 개를 정리하는데 창이 튀지 않게.
            if (intent != .close or owner.anyOverlayOpen()) owner.raise_requested = true;
            self.metal_dirty = true;
            return;
        },
        else => {},
    }
    switch (intent) {
        .mode => |m| setMode(self, m),
        .new_task => self.dispatchAppAction(.new_task),
        .open => |key| _ = openTask(self, key),
        .settle => |key| if (findTerm(ownerOf(self, key) orelse return, key)) |found| {
            found.term.task.settled = true;
            found.term.task.unread = false;
            // 치운 줄은 붙들고 있던 묶음에서도 뺀다 — 눌렀는데 그대로면 안 먹은 것으로 보인다.
            if (self.task_list.held) |*held| {
                const n: usize = held.answers + held.fresh;
                if (std.mem.indexOfScalar(u64, self.task_list.held_keys[0..n], key)) |i| {
                    std.mem.copyForwards(u64, self.task_list.held_keys[i .. n - 1], self.task_list.held_keys[i + 1 .. n]);
                    if (i < held.answers) held.answers -= 1 else held.fresh -= 1;
                }
            }
        },
        .close => |key| if (findTerm(self, key)) |found| agent_ops.closeAgentRow(self, found.tab, found.pane, found.index),
        .settled => |show| self.task_list.show_settled = show,
        .leftovers => |show| task_leftover.show(self, show),
        .reopen => |key| task_leftover.reopen(self, key),
        .fold => |key| toggleFold(self, key),
        .changes => |key| task_merge.run(self, .changes, key),
        .finish => |key| task_merge.run(self, .finish, key),
        .tidy => |key| task_merge.tidy(self, key),
        .past_sessions => self.dispatchAppAction(.past_sessions),
        .project => |project| task_chief.open(self, project),
        .stop => |key| if (findTerm(ownerOf(self, key) orelse return, key)) |found| {
            _ = task_chief.stop(ownerOf(self, key).?, found.term);
        },
        .lead_model => |key| lead_menu.openModels(self, key),
        .lead_effort => |key| lead_menu.openEfforts(self, key),
        .lead_projects => |key| lead_menu.openProjects(self, key),
        .made_files => |project| lead_menu.openFiles(self, project),
        .made_edit => |project| if (task_project.byKey(self, project)) |e| @import("task_composer.zig").openProject(self, e.id),
        .schedule_run => |id| task_wiring.schedules.act(task_wiring.scheduleEnv(self), id, .run),
        .schedule_toggle => |id| task_wiring.schedules.act(task_wiring.scheduleEnv(self), id, .toggle),
        .schedule_remove => |id| task_wiring.schedules.act(task_wiring.scheduleEnv(self), id, .remove),
        .merge_later => |key| if (findTerm(ownerOf(self, key) orelse return, key)) |found| task_chief.mergeLater(found.term),
        .pick => |pick| task_chief.pickOne(ownerOf(self, pick.key) orelse return, pick.key, pick.number),
        .overview => project_view.toggle(self),
        .usage => project_view.toggleUsage(self),
        .lead => task_chief.open(self, null),
        .chief_rules => |key| task_chief.openNote(self, key, .instructions),
        .chief_memory => |key| task_chief.openNote(self, key, .memory),
        .restart => |key| if (openTask(self, key)) {
            if (findTerm(self, key)) |found| if (found.term.task.chief) {
                task_chief.reopen(self, key, "") catch self.showNoticeKey(.chief_failed);
                self.metal_dirty = true;
                return;
            };
            self.task_list.restart = .{ .key = key, .at_ms = root.monotonicMs() };
        },
    }
    self.metal_dirty = true;
}

pub fn setMode(self: *AppSession, wanted: Mode) void {
    if (mode(self) == wanted) return;
    self.task_list.mode = wanted;
    self.task_list.held = null;
    self.task_list.hovered = null;
    self.loaded_config.config.sidebar.view = switch (wanted) {
        .tasks => .tasks,
        .workspaces => .workspaces,
    };
    settings_ops.markConfigKeyDirty(self, "sidebar.view"); // 다음에 켤 때도 이 화면
    sidebar_ops.rebuildSidebar(self) catch {};
    self.metal_dirty = true;
}
pub fn toggle(self: *AppSession) void {
    if (!available(self)) return;
    if (self.sidebar_collapsed) sidebar_ops.toggleSidebarCollapsed(self);
    setMode(self, if (mode(self) == .tasks) .workspaces else .tasks);
}

pub fn scroll(self: *AppSession, lines: i32, y: f64) bool {
    if (!covers(self) or !isRegion(self, 0, y)) return false;
    const frame = if (self.task_list.frame) |*f| f else return true;
    const next = @as(i64, self.task_list.scroll) - @as(i64, lines) * self.cell_height_px;
    self.task_list.scroll = @intCast(@max(0, @min(@as(i64, frame.max_scroll), next)));
    self.metal_dirty = true;
    return true;
}

const Found = struct { term: *Term, tab: usize, pane: usize, index: usize };
pub fn findTerm(self: *AppSession, key: u64) ?Found {
    for (self.tabs.items, 0..) |tab, ti| for (tab.panes.items, 0..) |pane, pi| for (pane.terms.items, 0..) |term, i| {
        if (term.surface.id == key) return .{ .term = term, .tab = ti, .pane = pi, .index = i };
    };
    return null;
}

/// 그 터미널이 있는 창. 포인터를 들고 있지 않고 쓸 때마다 찾는다.
fn ownerOf(self: *AppSession, key: u64) ?*AppSession {
    if (findTerm(self, key) != null) return self;
    for (root.liveWindows()) |window| if (window != self and joins(window) and findTerm(window, key) != null) return window;
    return null;
}
/// 이 창의 작업이 다른 창의 목록에도 서는가. 퀵 터미널과 도구 창은 앞으로 부르는 길이 달라 뺀다.
fn joins(window: *const AppSession) bool {
    return available(window) and !window.is_quick and window.surface_initialized and window.tabs.items.len > 0;
}

/// 그 작업의 터미널을 앞으로. 본 것으로 친다. 다른 창에 있으면 그 창을 부른다.
pub fn openTask(self: *AppSession, key: u64) bool {
    if (findTerm(self, key) == null) {
        const owner = ownerOf(self, key) orelse return false;
        owner.raise_requested = true;
        return owner.anyOverlayOpen() or openTask(owner, key);
    }
    if (!self.activateSurfaceById(key)) return false;
    if (findTerm(self, key)) |found| found.term.task.unread = false;
    task_merge.touch(self, key);
    self.metal_dirty = true;
    return true;
}

fn activeKey(self: *AppSession) ?u64 {
    if (self.tabs.items.len == 0) return null;
    const active = pane_ops.activePane(self).activeTerm();
    if (active.kind != .terminal) {
        // 비교를 누르고 있어도 곁에 보이는 대화가 지금 작업이다.
        for (tab_ops.activeTab(self).panes.items) |pane| if (task_merge.hasAgent(pane.activeTerm())) return pane.activeTerm().surface.id;
        // 낮은 창에서는 비교가 대화를 덮는다 — 그래도 그 작업의 비교다.
        for (pane_ops.activePane(self).terms.items) |term| if (task_merge.hasAgent(term)) return term.surface.id;
    }
    return active.surface.id;
}
/// 지금 보고 있는 작업의 터미널(그 작업의 비교를 보고 있을 때도).
pub fn activeTask(self: *AppSession) ?*Term {
    const found = findTerm(self, activeKey(self) orelse return null) orelse return null;
    return if (task_merge.hasAgent(found.term)) found.term else null;
}
fn visible(self: *AppSession, term: *const Term) bool {
    for (tab_ops.activeTab(self).panes.items) |pane| if (pane.activeTerm() == term) return true;
    return false;
}

/// 지금 앞 창에서 보이는 터미널인가 — 그때 끝난 일은 「안 본 결과」가 아니다.
pub fn watching(self: *AppSession, term: *Term) bool {
    return self.window_focused and self.surface_initialized and activeKey(self) == term.surface.id and visible(self, term);
}

pub fn wallMs(self: *AppSession) i64 {
    return @intCast(@divFloor(std.Io.Clock.real.now(self.io).nanoseconds, std.time.ns_per_ms));
}

pub fn boardState(state: maru.session.agent_observer.State) board.State {
    return switch (state) {
        .running => .running,
        .blocked => .blocked,
        .idle => .idle,
        .unknown => .unknown,
    };
}
/// `agent_state` 를 바꾸는 유일한 자리(`arbitrateAgentState`)가 부른다.
pub fn noteState(self: *AppSession, term: *Term, before: maru.session.agent_observer.State) void {
    if (term.agent_state == before) return;
    term.task.onTransition(boardState(before), boardState(term.agent_state), watching(self, term), wallMs(self));
}

/// 작업을 닫을 때 물을 말 — 어느 작업이고 무엇이 멈추는지. 작업이 아니면 null(보통 문구).
pub fn closeQuestion(self: *AppSession, term: *Term, buf: []u8) ?[]const u8 {
    if (!isTask(term)) return null;
    const title = ownTitle(self, term.surface.id) orelse return null;
    const key: i18n.Key = if (term.agent_kind == .none) .task_close_command else if (term.agent_state == .running) .task_close_working else .task_close_idle;
    return i18n.format(buf, i18n.t(key), &.{.{ .s = title[0..board.clampLen(title, 120)] }});
}

/// 포인터가 올라간 누를 자리(설명 띄우기 — `hint.zig`).
pub fn hoveredControl(self: *const AppSession) ?struct { intent: c.Intent, rect: maru.session.SplitRect } {
    const id = self.task_list.hovered orelse return null;
    const frame = if (self.task_list.frame) |*f| f else return null;
    if (frame.epoch == null or self.sidebar_collapsed) return null;
    for (frame.actions) |entry| if (entry.id == id) {
        const r = frame.tree.entries[frame.tree.find(id) orelse return null].rect;
        if (r.x < 0 or r.y < 0) return null;
        return .{ .intent = entry.intent, .rect = .{ .x = @intFromFloat(r.x), .y = @intFromFloat(r.y), .w = @intFromFloat(r.width), .h = @intFromFloat(r.height) } };
    };
    return null;
}

/// 줄에서 잘려 보이는 제목의 전부. 다 보이면 null. 폭은 글자 칸으로 어림한다 — 앞의 표시와 여백이 네 칸쯤이다.
pub fn cutTitle(self: *const AppSession, key: u64) ?[]const u8 {
    for (root.liveWindows()) |window| if (findTerm(window, key)) |found| {
        const title = titleOf(window, window.tabs.items[found.tab], found.term);
        const cells = maru.chrome.text_layout.displayCols(title, null);
        const row = (self.sidebar_width_px / @max(self.cell_width_px, 1)) -| 4;
        return if (cells > row * 2) title else null;
    };
    return null;
}

/// 이 자리의 작업 줄(단추 위는 아니다) — 더블클릭과 우클릭 「이름 바꾸기」가 함께 쓴다.
pub fn rowAt(self: *const AppSession, x: f64, y: f64) ?u64 {
    const found = hitAt(self, x, y) orelse return null;
    return if (found.intent == .open) found.intent.open else null;
}
fn titleRect(self: *const AppSession, key: u64) ?maru.chrome.ui.layout.UiRect {
    if (!covers(self) or self.sidebar_collapsed) return null;
    const frame = if (self.task_list.frame) |*f| f else return null;
    return frame.titleRect(key);
}
/// 이름을 그 줄의 제목 자리에서 고치게 한다(프레임마다 — 줄이 옮겨 갈 수 있다). 줄은 그동안 제목을 비워 둔다(`c.Task.edit_lines`).
pub fn refreshRenameAnchor(self: *AppSession, key: u64) bool {
    const r = titleRect(self, key) orelse return false;
    const frame = &self.task_list.frame.?;
    const height = r.height * @as(f32, @floatFromInt(editLines(self, key)));
    self.chrome_host.rename_box.showInRow(.{ .x = @intFromFloat(r.x), .y = @intFromFloat(r.y), .w = @intFromFloat(r.width), .h = @intFromFloat(height) }, if (frame.isSelected(key)) .tab_active_bg else .surface_bg);
    return true;
}
/// 고치는 글이 그 줄에서 몇 줄을 쓰나. 고치는 중이 아니면 0.
fn editLines(self: *const AppSession, key: u64) u8 {
    const target = self.rename orelse return 0;
    if (target != .task or target.task != key) return 0;
    const r = titleRect(self, key) orelse return 1;
    const typed = self.rename_input.text.items;
    var buf: [256]u8 = undefined;
    const marked = self.rename_input.preedit.items;
    const text = if (marked.len == 0) typed else std.fmt.bufPrint(&buf, "{s}{s}", .{ typed, marked }) catch typed; // 조합 중 글자의 폭도 센다
    return maru.chrome.components.rename_box.rowLines(text, @intFromFloat(r.width), self.cell_width_px);
}
/// 우클릭 메뉴의 항목. 바뀐 것이 있는 작업이면 결과 띠가 하는 두 일도 넣는다.
pub fn menuItems(self: *AppSession, key: u64, out: [][]const u8) usize {
    var n: usize = 0;
    const put = struct {
        fn f(s: *AppSession, labels: [][]const u8, at: *usize, label: i18n.Key, intent: ?c.Intent) void {
            labels[at.*] = i18n.t(label);
            s.task_list.menu[at.*] = intent;
            at.* += 1;
        }
    }.f;
    const chief = if (ownerOf(self, key)) |owner| findTerm(owner, key).?.term.task.chief else false;
    if (!chief) put(self, out, &n, .task_list_rename, null);
    if (task_merge.offers(ownerOf(self, key) orelse self, key).len > 0) {
        put(self, out, &n, .task_merge_changes, .{ .changes = key });
        put(self, out, &n, .task_merge_finish, .{ .finish = key });
    }
    if (!chief) put(self, out, &n, .task_list_settle, .{ .settle = key });
    put(self, out, &n, .task_list_close, .{ .close = key });
    return n;
}

pub fn renameSeed(self: *AppSession, key: u64) ?[]const u8 {
    const owner = ownerOf(self, key) orelse return null;
    const found = findTerm(owner, key).?;
    if (found.term.task.chief) return null; // 고칠 이름이 아니다
    const title = titleOf(owner, owner.tabs.items[found.tab], found.term);
    self.task_list.rename_seed = std.hash.Wyhash.hash(0, title);
    return title;
}
/// 확정한 이름을 터미널에 붙인다. 비우면 저절로 짓는 제목으로 돌아간다. 그 터미널이 워크스페이스의 전부이고 워크스페이스에도 이름이 있으면
/// 함께 바꾼다 — 카드 화면이 옛 이름을 보이지 않게.
pub fn commitRename(self: *AppSession, key: u64, text: []const u8) void {
    const owner = ownerOf(self, key) orelse return;
    const found = findTerm(owner, key).?;
    const name = std.mem.trim(u8, text, " \t\r\n");
    if (std.hash.Wyhash.hash(0, name) == self.task_list.rename_seed) return;
    const tab = owner.tabs.items[found.tab];
    setName(owner, &found.term.surface.custom_name, name) catch return;
    if (tab.custom_name != null and holdsOneTerminal(tab)) setName(owner, &tab.custom_name, name) catch {};
    sidebar_ops.rebuildSidebar(owner) catch {};
    owner.metal_dirty = true;
    self.metal_dirty = true;
    owner.workspaceChanged(.naming);
}
fn setName(self: *AppSession, slot: *?[]const u8, name: []const u8) !void {
    const next: ?[]const u8 = if (name.len == 0) null else try self.allocator.dupe(u8, name);
    if (slot.*) |old| self.allocator.free(old);
    slot.* = next;
}

pub fn foldKey(name: []const u8) u64 {
    return std.hash.Wyhash.hash(0, name);
}
fn foldedAt(self: *const AppSession, key: u64) ?usize {
    for (self.task_list.folded.items, 0..) |name, i| if (foldKey(name) == key) return i;
    return null;
}
fn toggleFold(self: *AppSession, key: u64) void {
    if (foldedAt(self, key)) |i| {
        self.allocator.free(self.task_list.folded.swapRemove(i));
    } else {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const found = gather(self, arena.allocator()) catch return;
        for (found.items) |item| {
            if (foldKey(item.project) == key) break fold(self, item.project);
        }
    }
    self.workspaceChanged(.agent_session);
}
/// 묶음 하나를 접는다(복원도 이 길). 상한을 넘으면 가장 오래된 것을 편다.
pub fn fold(self: *AppSession, name: []const u8) void {
    if (name.len == 0 or name.len > 255 or foldedAt(self, foldKey(name)) != null) return;
    const list = &self.task_list.folded;
    if (list.items.len >= maru.session.workspace.max_task_folds) self.allocator.free(list.orderedRemove(0));
    const owned = self.allocator.dupe(u8, name) catch return;
    list.append(self.allocator, owned) catch self.allocator.free(owned);
}

/// 지금 보이는 도는 표시가 있나 — 있을 때만 위상을 진행한다(`agent.zig` `anyAgentRunning`).
pub fn spins(self: *const AppSession) bool {
    return if (self.task_list.frame) |*frame| frame.spins() else false;
}

/// 도는 점만 새 위상으로 옮긴다. 사이드바만 다시 그리는 길(`chrome_dirty`)은 **글자 셀**만 바꾸는데 이 점들은 도형이라, 이것이 없으면
/// 터미널 출력 같은 다른 이유로 창 전체를 다시 그릴 때만 띄엄띄엄 움직인다(사용자 보고 2026-12-26). 목록의 글자도 본문도 다시 만들지 않는다.
pub fn stepSpinner(self: *AppSession) void {
    const state = &self.task_list;
    if (!covers(self) or state.spin_quads.items.len == 0) return;
    const frame = if (state.frame) |*frame| frame else return;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const ops = arena.allocator().alloc(maru.chrome.draw.Op, frame.spinnerCapacity()) catch return;
    var next: std.ArrayList(root.metal_frame.GpuQuad) = .empty;
    defer next.deinit(self.allocator);
    appendSpinners(self, &next, frame.spinnerOps(ops, self.agent_spin_frame), &self.buildChromeTokens());
    if (next.items.len == state.spin_quads.items.len) same: {
        for (next.items, state.spin_quads.items) |new, old| if (!std.meta.eql(new, old)) break :same;
        return; // 다른 이유로 온 요청이다 — 위상은 그대로다
    }
    if (self.metal_buffer.swapQuads(state.spin_quads.items, next.items)) {
        std.mem.swap(std.ArrayList(root.metal_frame.GpuQuad), &state.spin_quads, &next);
    } else self.metal_dirty = true; // 화면에 있는 것이 우리가 아는 점들이 아니다 — 전체 투영이 다시 맞춘다
}

fn appendSpinners(self: *AppSession, out: *std.ArrayList(root.metal_frame.GpuQuad), ops: []const maru.chrome.draw.Op, tk: *const maru.chrome.Tokens) void {
    root.chrome_draw_lowering.appendBackgroundQuads(self.allocator, &.{.{ .layer = .sidebar, .ops = ops }}, tk, 0, 0, out, root.metal_frame.quad_layer.header);
}

comptime {
    // 위상이 한 바퀴 돌아 0 으로 갈 때 점들도 제자리여야 한다.
    std.debug.assert(root.spinner_wave.len % c.spinner_turn == 0);
}

/// 새 작업으로 띄운 AI 가 떴다가 끝났나 — 그 자리에는 사용자의 셸이 남아 있다.
fn hasStopped(term: *const Term) bool {
    return term.task.launched and term.task.ran and term.task.provider != .none and term.agent_kind == .none and term.surface.process_state != .exited;
}

/// 셸이 입력을 기다릴 때만 넣는다 — 그 사이 vim 이나 빌드를 띄웠으면 거기에 글자가 박힌다. 끝내 모르면(셸 통합이 없다) 명령을 복사해 준다.
const restart_wait_ms = 4000; // 셸 설정이 길면 첫 프롬프트까지 몇 초 걸린다
const restart_settle_ms = 300;
fn pumpRestart(self: *AppSession) void {
    const asked = self.task_list.restart orelse return;
    const found = findTerm(self, asked.key);
    if (found == null or activeKey(self) != asked.key or !hasStopped(found.?.term)) {
        self.task_list.restart = null;
        return;
    }
    const now = root.monotonicMs();
    switch (term_ops.activeTermShellState(self, self.io)) {
        .unknown => if (now -| asked.at_ms < restart_wait_ms) return,
        // 막 켜진 셸은 첫 프롬프트를 그리는 동안 들어온 글을 버린다(실측 — 세 번 중 한 번 사라졌다). 잠깐 자리 잡기를 기다린다.
        .at_prompt => {
            if (asked.ready_ms == null) self.task_list.restart.?.ready_ms = now;
            if (now -| (asked.ready_ms orelse now) < restart_settle_ms) return;
        },
        .busy => {},
    }
    self.task_list.restart = null;
    const term = found.?.term;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const provider: maru.agent_role.Provider = if (term.task.provider == .codex) .codex else .claude;
    var folder_buf: [std.fs.max_path_bytes]u8 = undefined;
    const line = maru.session.task_launch.restartLine(arena.allocator(), .{
        .provider = provider,
        .shell = root.resolveConfiguredShell(self.loaded_config.config.shell.command),
        .prompted = term.task.prompted,
        .worked = term.task.worked,
        .session_id = agent_ops.endedTalk(term, provider),
        .own_folder = @import("task_launch.zig").taskFolder(self, term, &folder_buf) != null,
        .unattended = @import("task_chief.zig").unattended(self, provider),
    }) catch return;
    switch (term_ops.typeCommandIfAtPrompt(self, line)) {
        .typed => _ = self.enqueueInputBytes(asked.key, "\r", false), // 단추를 눌렀으니 실행까지 한다
        .copied => self.showNoticeKey(.task_list_restart_copied),
        .busy => self.showNoticeKey(.scm_terminal_busy),
        .failed => {},
    }
}

/// 다른 창의 작업이 바뀌었으면 이 창도 다시 그린다. 바꾸는 쪽마다 알리지 않고 결과를 견준다(창이 닫히거나 작업이 옮겨 가도 같다).
fn followOthers(self: *AppSession) void {
    if (!available(self)) return;
    var h = std.hash.Wyhash.init(0);
    for (root.liveWindows()) |window| if (window != self and joins(window)) for (window.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        if (!isTask(term)) continue;
        for ([_]u64{ term.surface.id, @backingInt(term.agent_state), @backingInt(term.agent_kind), @intFromBool(term.task.unread), @intFromBool(term.task.settled), task_merge.mark(window, term.surface.id) }) |v| h.update(std.mem.asBytes(&v));
        h.update(titleOf(window, tab, term));
    };
    const now = h.final();
    if (now == self.task_list.others_marks) return;
    self.task_list.others_marks = now;
    self.metal_dirty = true;
}

/// tick 이 부른다. 표식을 바꾸는 자리가 여럿이라(상태 전이·열기·치우기·지시) 자리마다 저장을 부탁하지 않고 결과를 견준다.
pub fn pump(self: *AppSession) void {
    pumpRestart(self);
    review_pane.pump(self);
    followOthers(self);
    task_chief.pump(self);
    // 줄이 사라졌으면(굴림·접기·닫힘·화면 전환) 이름 상자도 거둔다 — 상자는 안 보이는데 키만 먹는 일을 막는다.
    if (self.rename) |target| if (target == .task and self.task_list.frame != null and titleRect(self, target.task) == null) settings_ops.closeRename(self);
    var h = std.hash.Wyhash.init(0);
    for (self.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        if (term.task.launched and term.agent_kind != .none) term.task.ran = true;
        if (term.agent_kind == .none and !term.rt.restore_orders) term.task.draft = .{}; // 셸에 친 것이다
        const mark = term.task.saved() orelse continue;
        var flags: board.Saved.Flags = undefined;
        h.update(std.mem.asBytes(&term.surface.id));
        h.update(mark.flags(&flags));
        h.update(mark.title);
    };
    const now = h.final();
    const before = self.task_list.saved_marks;
    self.task_list.saved_marks = now;
    if (before != null and before.? != now) self.workspaceChanged(.agent_session);
}

/// ⌘1–9: 작업 화면에서는 보이는 차례의 그 작업으로. 작업 화면이 아니면 false(워크스페이스가 받는다).
pub fn openNth(self: *AppSession, index: usize) bool {
    if (!covers(self)) return false;
    if (index < self.task_list.order.items.len) _ = openTask(self, self.task_list.order.items[index]);
    return true;
}
/// 앞뒤 작업으로(한 바퀴). 작업 화면이 아니면 false.
pub fn cycle(self: *AppSession, back: bool) bool {
    if (!covers(self)) return false;
    const order = self.task_list.order.items;
    if (order.len == 0) return true;
    const at = if (activeKey(self)) |key| std.mem.indexOfScalar(u64, order, key) else null;
    const next = if (at) |i| (if (back) i + order.len - 1 else i + 1) % order.len else if (back) order.len - 1 else 0;
    _ = openTask(self, order[next]);
    return true;
}
/// 그 차례의 작업이 보이는 자리(⌘ 를 누르고 있을 때 숫자를 붙인다).
pub fn nthRect(self: *const AppSession, index: usize) ?maru.chrome.ui.layout.UiRect {
    return if (index < self.task_list.order.items.len) titleRect(self, self.task_list.order.items[index]) else null;
}

pub fn focusNextWaiting(self: *AppSession) void {
    if (self.tabs.items.len == 0) return;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const found = gather(self, arena.allocator()) catch return;
    if (board.nextWaiting(found.items, activeKey(self))) |i| {
        _ = openTask(self, found.items[i].key);
        return;
    }
    self.showNoticeKey(.task_list_none_waiting);
}

/// 검색 Enter — 보이는 첫 작업으로. 카드 목록이면 false(호출자가 하던 일을 한다).
pub fn openFirstMatch(self: *AppSession) bool {
    if (!covers(self)) return false;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const found = gather(self, a) catch return true;
    const lines = board.arrange(a, found.items, null, false) catch return true;
    for (lines) |line| if (line == .task) {
        sidebar_ops.closeSidebarSearch(self);
        _ = openTask(self, found.items[line.task].key);
        return true;
    };
    return true;
}

const Gathered = struct { items: []board.Item, terms: []*Term, owners: []*AppSession };

pub fn hasExited(term: *const Term) bool {
    return term.rt.terminated or term.surface.process_state == .exited;
}

pub fn isTask(term: *const Term) bool {
    return term.agent_kind != .none or term.agent_hub_role != null or term.task.launched;
}

/// 모든 창의 작업들 — 이 창의 것이 먼저다. 검색 중이면 제목·프로젝트로 거른다.
fn gather(self: *AppSession, a: std.mem.Allocator) !Gathered {
    const query = if (self.sidebar_search_active) std.mem.trim(u8, self.sidebar_search_input.query.items, " ") else "";
    var lists: Lists = .{};
    // 창을 그릴 때마다 작업 쌍마다 백엔드를 조회하지 않는다. 이번 목록에 쓰일 이름을 한 번씩 읽는다.
    for (root.liveWindows()) |window| for (window.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        if (!isTask(term) or term.task.chief) continue;
        const name = try rawProject(window, term) orelse continue;
        const slot = try lists.names.getOrPut(a, try a.dupe(u8, name.text()));
        if (!slot.found_existing) slot.value_ptr.* = name.root_hash else if (slot.value_ptr.* != name.root_hash) {
            slot.value_ptr.* = null;
        }
    };
    try gatherWindow(self, a, query, &lists);
    for (root.liveWindows()) |window| if (window != self and joins(window)) try gatherWindow(window, a, query, &lists);
    return .{ .items = lists.items.items, .terms = lists.terms.items, .owners = lists.owners.items };
}
const Lists = struct {
    names: std.StringHashMapUnmanaged(?u64) = .empty,
    items: std.ArrayList(board.Item) = .empty,
    terms: std.ArrayList(*Term) = .empty,
    owners: std.ArrayList(*AppSession) = .empty,
};
/// 한 창의 작업들을 탭 → pane → 터미널 순으로.
fn gatherWindow(self: *AppSession, a: std.mem.Allocator, query: []const u8, out: *Lists) !void {
    // 총괄이 시킨 실행들은 총괄 바로 아래에 온다 — 허브 화면들은 탭 목록의 끝에 모여 있어 그 안의 차례만 바꾸면 된다.
    for ([_]?maru.session.agent_hub.Role{ null, .controller, .supervisor }) |role| for (self.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        if (!isTask(term) or term.agent_hub_role != role) continue;
        const slot = agent_ops.primaryHookSlot(self, term);
        // 실행에 준 지시는 우리가 지어낸 긴 글이라 제목이 되지 않는다 — 시킨 일의 이름을 그대로 둔다. 총괄이 옮긴 말도 제목이 아니다.
        if (role == null and !maru.session.task_chief.isRelayed(slot.transcript.prompt())) term.task.notePrompt(slot.transcript.prompt());
        if (watching(self, term)) term.task.unread = false;
        const project = if (term.task.chief) "" else if (self.task_list.projects.get(term.surface.id)) |known|
            try displayName(self, a, known, if (out.names.get(known.text())) |hash| hash == null else false)
        else
            try projectName(self, term, a);
        if (query.len > 0 and std.ascii.findIgnoreCase(titleOf(self, tab, term), query) == null and std.ascii.findIgnoreCase(project, query) == null) continue;
        try out.items.append(a, .{
            .key = term.surface.id,
            .project = if (term.task.chief) "" else project,
            .need = if (term.agent_kind == .none) .none else board.need(boardState(term.agent_state), slot.transcript.owned.ask().len > 0, &term.task),
            // 끝난 실행은 저절로 치운 작업으로 간다(결과는 총괄이 모은다). 남겨 두면 시킬 때마다 줄이 쌓인다.
            .settled = (term.task.settled and term.agent_state != .blocked) or (role == .supervisor and hasExited(term)),
            .since = term.task.stop_ms,
            .chief = term.task.chief,
        });
        try out.terms.append(a, term);
        try out.owners.append(a, self);
    };
}

/// 묶음 이름: git 저장소의 이름(작업 폴더·연결된 worktree 는 **주 저장소** 이름), 아니면 폴더 이름.
pub fn projectName(self: *AppSession, term: *Term, a: std.mem.Allocator) ![]const u8 {
    const known = try rawProject(self, term) orelse return i18n.t(.task_list_elsewhere);
    if (known.bundle != 0) return a.dupe(u8, known.text());
    // 같은 이름이 실제로 겹칠 때에만 경로 식별자를 붙인다. 현재 작업을 보므로 닫힌 탭의 캐시는 영향을 주지 않는다.
    var collision = task_project.byName(self, known.text()) != null;
    if (!collision) outer: for (root.liveWindows()) |window| for (window.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |other| {
        if (other == term or other.task.chief or !isTask(other)) continue;
        const peer = try rawProject(window, other) orelse continue;
        if (peer.root_hash != known.root_hash and std.mem.eql(u8, peer.text(), known.text())) {
            collision = true;
            break :outer;
        }
    };
    return displayName(self, a, known, collision);
}

fn displayName(self: *AppSession, a: std.mem.Allocator, known: ProjectName, collision: bool) ![]const u8 {
    if (known.bundle == 0 and (collision or task_project.byName(self, known.text()) != null)) return std.fmt.allocPrint(a, "{s} · {x:0>16}", .{ known.text()[0..board.clampLen(known.text(), 38)], known.root_hash });
    return a.dupe(u8, known.text());
}

// 값으로 돌려준다. 다른 창의 캐시를 채우는 동안 해시 맵이 커질 수 있다.
fn rawProject(self: *AppSession, term: *Term) !?ProjectName {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (git_ops.termCwdForDisplay(self, term, &cwd_buf)) |cwd| try rememberProject(self, term, cwd, root.termCwdIsRemote(term));
    return self.task_list.projects.get(term.surface.id);
}

/// 새 터미널을 띄운 폴더로 묶음 이름을 미리 정한다.
pub fn noteSpawn(self: *AppSession, term: *Term, cwd: ?[]const u8) void {
    rememberProject(self, term, cwd orelse return, false) catch {};
}

/// 그 터미널이 든, 사용자가 만든 프로젝트의 번호(없으면 0).
pub fn bundleOf(self: *AppSession, term: *Term, a: std.mem.Allocator) !u32 {
    _ = a;
    return if (try rawProject(self, term)) |known| known.bundle else 0;
}

fn rememberProject(self: *AppSession, term: *Term, cwd: []const u8, remote: bool) !void {
    const seed = if (remote) std.hash.Wyhash.hash(1, git_ops.termRemoteDest(term)) else 0;
    const hash = std.hash.Wyhash.hash(seed, cwd);
    if (self.task_list.projects.count() > 512) self.task_list.projects.clearRetainingCapacity(); // 닫힌 터미널의 자취
    const entry = try self.task_list.projects.getOrPut(self.allocator, term.surface.id);
    if (!entry.found_existing or entry.value_ptr.cwd_hash != hash) {
        entry.value_ptr.* = .{ .cwd_hash = hash };
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const base = if (remote) cwd else mainRepo(self, cwd, &root_buf) orelse cwd;
        // 사용자가 만든 프로젝트에 든 폴더면 그 이름으로 묶인다.
        entry.value_ptr.root_hash = std.hash.Wyhash.hash(seed, base);
        const made = if (remote) task_project.forRemote(self, git_ops.termRemoteDest(term), base) else task_project.forFolder(self, base, false);
        if (made) |e| entry.value_ptr.bundle = e.id;
        const name = std.fs.path.basename(base);
        const shown = if (made) |e| e.name else if (name.len > 0) name else base;
        const n = board.clampLen(shown, entry.value_ptr.buf.len);
        @memcpy(entry.value_ptr.buf[0..n], shown[0..n]);
        entry.value_ptr.len = @intCast(n);
    }
}

/// `cwd` 가 든 저장소의 주 작업 폴더. `.git` 이 파일이면(연결된 worktree) `<주 저장소>/.git/worktrees/<이름>` 을 가리킨다.
pub fn mainRepo(self: *AppSession, cwd: []const u8, buf: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    var here_buf: [std.fs.max_path_bytes]u8 = undefined;
    const here = AppSession.repoRootFor(cwd, &here_buf) orelse return null;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dot_git = std.fmt.bufPrint(&path_buf, "{s}/.git", .{here}) catch return null;
    var content: [std.fs.max_path_bytes + 16]u8 = undefined;
    if (std.Io.Dir.cwd().readFile(self.io, dot_git, &content)) |bytes| {
        var git_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (maru.session.repo_path.gitDirFromDotGitFile(bytes, here, &git_buf)) |git_dir| {
            if (std.mem.lastIndexOf(u8, git_dir, "/.git/worktrees/")) |i| {
                @memcpy(buf[0..i], git_dir[0..i]);
                return buf[0..i];
            }
        }
    } else |_| {} // 폴더면 읽기가 실패한다 — 그것이 주 저장소다
    @memcpy(buf[0..here.len], here);
    return buf[0..here.len];
}

/// 탭의 이름이 곧 이 작업의 이름인가. 곁에 연 비교나 문서, 나란히 선 총괄은 세지 않는다 — 비교를 열었다고 줄의 이름이 바뀌면 안 된다.
fn holdsOneTerminal(tab: *const root.Tab) bool {
    var count: usize = 0;
    for (tab.panes.items) |pane| for (pane.terms.items) |term| if (term.kind == .terminal and !term.task.chief) {
        count += 1;
    };
    return count == 1;
}

/// 줄 제목. 사용자가 붙인 이름 > Claude 가 붙인 요약 > 마지막으로 뜻 있게 시킨 일 > 에이전트 이름.
fn titleOf(self: *AppSession, tab: *root.Tab, term: *Term) []const u8 {
    if (term.surface.custom_name) |name| if (name.len > 0) return name;
    if (holdsOneTerminal(tab)) if (tab.custom_name) |name| if (name.len > 0) return name;
    if (term.task.chief) return if (task_project.get(self, term.task.bundle)) |e| e.name else i18n.t(.chief_title);
    if (term.agent_hub_role == .supervisor and term.task.title().len > 0) return term.task.title();
    if (term.agent_kind == .claude) {
        const summary = stripTitleMark(term.rt.observation.window_title.items);
        if (summary.len > 0 and !std.ascii.eqlIgnoreCase(summary, "Claude Code") and !std.ascii.eqlIgnoreCase(summary, "claude")) return summary;
    }
    if (term.task.title().len > 0) return term.task.title();
    if (term.agent_hub_role) |role| return i18n.t(if (role == .controller) .hub_controller else .hub_supervisor);
    return switch (term.agent_kind) {
        .claude => "Claude Code",
        .codex => "Codex",
        .none => i18n.t(.task_list_starting),
    };
}
/// 줄에 보이는 제목 그대로.
pub fn titleFor(self: *AppSession, key: u64) ?[]const u8 {
    const found = findTerm(self, key) orelse return null;
    return titleOf(self, self.tabs.items[found.tab], found.term);
}
/// 이 작업만의 제목 — 커밋 글과 PR 제목이 된다. 아직 이름이 없으면(어느 AI 인지만 안다) null.
pub fn ownTitle(self: *AppSession, key: u64) ?[]const u8 {
    const found = findTerm(self, key) orelse return null;
    const title = titleOf(self, self.tabs.items[found.tab], found.term);
    for ([_][]const u8{ "Claude Code", "Codex", i18n.t(.task_list_starting) }) |plain| if (std.mem.eql(u8, title, plain)) return null;
    return title;
}
/// Claude 의 창 제목은 「✳ 요약」이거나 점자 스피너 + 요약이다 — 앞의 기호를 걷는다.
pub fn stripTitleMark(title: []const u8) []const u8 {
    var rest = std.mem.trim(u8, title, " ");
    while (rest.len > 0 and rest[0] >= 0xE2) {
        const n = std.unicode.utf8ByteSequenceLength(rest[0]) catch break;
        if (n > rest.len) break;
        const cp = std.unicode.utf8Decode(rest[0..n]) catch break;
        const mark = (cp >= 0x2800 and cp <= 0x28FF) or (cp >= 0x2700 and cp <= 0x27BF) or (cp >= 0x25A0 and cp <= 0x25FF) or cp == 0x00B7;
        if (!mark) break;
        rest = std.mem.trimStart(u8, rest[n..], " ");
    }
    return rest;
}

fn markerOf(item: board.Item, term: *const Term) c.Marker {
    if (hasStopped(term)) return .stopped;
    if (item.need.answers()) return .waiting;
    if (item.need == .unread) return .unread;
    return switch (term.agent_state) {
        .running => .running,
        .blocked => .waiting,
        .idle => .idle,
        .unknown => .unknown,
    };
}

fn taskLine(self: *AppSession, owner: *AppSession, a: std.mem.Allocator, item: board.Item, term: *Term, in_answers: bool) !c.Task {
    const found = findTerm(owner, item.key) orelse return error.TermGone;
    const slot = agent_ops.primaryHookSlot(owner, term);
    const selected = activeKey(self) == item.key;
    const reached = selected or self.task_list.hovered_task == item.key;
    var meta: std.ArrayList(u8) = .empty;
    const add = struct {
        fn f(list: *std.ArrayList(u8), alloc: std.mem.Allocator, text: []const u8) !void {
            if (text.len == 0) return;
            if (list.items.len > 0) try list.appendSlice(alloc, " · ");
            try list.appendSlice(alloc, text);
        }
    }.f;
    if (owner != self) try add(&meta, a, i18n.t(.task_list_other_window)); // 누르면 창이 바뀐다
    // 묶음 밖(답 필요·치움)에서는 어느 프로젝트인지가 먼저다.
    if (in_answers or item.settled) try add(&meta, a, item.project);
    const began = term.task.since(term.agent_state == .running);
    var age_buf: [8]u8 = undefined;
    // 때를 모르는 멈춘 작업(앱을 켰을 때 이미 멈춰 있던 것)만 마지막 출력으로 짐작한다.
    const guess = if (began == 0 and term.agent_state != .running) try sidebar_ops.agentAgeOwned(owner, term) else try owner.allocator.dupe(u8, "");
    defer owner.allocator.free(guess);
    const age = if (began > 0) maru.chrome.components.sidebar.formatRelativeAge(@intCast(@max(wallMs(self) - began, 0)), &age_buf) else guess;
    const stopped = hasStopped(term);
    const since = try ageText(a, age); // 1분이 안 됐으면 빈 글 — 「방금」은 자리만 차지한다
    // 상태를 글로도 말한다 — 기호만으로는 처음 보는 사람이 「쉬는 중」과 「새 결과」를 가르지 못한다. 「답 필요」는 묶음 이름이 말한다.
    if (!in_answers) try add(&meta, a, if (term.agent_kind == .none and term.task.launched)
        i18n.t(if (stopped) .task_list_stopped else .task_list_shell)
    else if (item.need == .unread) i18n.t(.task_list_new_result) else switch (term.agent_state) {
        // 도는 표시가 이미 「일하는 중」을 말한다 — 좁은 줄에서는 얼마나 됐는지가 더 쓸모 있다.
        .running => if (slot.tool.text().len > 0) slot.tool.text() else if (since.len > 0) try i18nLine(a, .task_list_for, since) else i18n.t(.task_list_working),
        .idle => i18n.t(if (term.task.worked) .task_list_seen else .task_list_ready),
        .blocked, .unknown => "",
    });
    if (in_answers or term.agent_state != .running or slot.tool.text().len > 0) try add(&meta, a, since);
    // 브랜치는 알려 주는 것이 있을 때만 — 기본 브랜치는 모두 같고, 작업 브랜치는 제목과 같은 말이다.
    if (!in_answers) if (git_ops.termGitBranch(owner, term)) |branch| if (!isPlainBranch(branch)) try add(&meta, a, branch);
    const ask = slot.transcript.owned.ask();
    const detail: []const u8 = switch (item.need) {
        // 무엇을 승인할지 알면 함께 — 열어 보지 않고도 급한지 가늠한다.
        .blocked => if (slot.tool.text().len > 0) try std.fmt.allocPrint(a, "{s} · {s}", .{ i18n.t(.task_list_approval), slot.tool.text() }) else i18n.t(.task_list_approval),
        .asked => try a.dupe(u8, ask),
        .unread => try a.dupe(u8, slot.transcript.reply()),
        .none => "",
    };
    return .{
        .key = item.key,
        .marker = markerOf(item, term),
        .agent = switch (term.agent_kind) {
            // 꺼졌거나 아직 안 뜬 새 작업도 어느 AI 의 일인지 보인다.
            .none => switch (term.task.provider) {
                .none => .none,
                .claude => .claude,
                .codex => .codex,
            },
            .claude => .claude,
            .codex => .codex,
        },
        .title = try a.dupe(u8, titleOf(owner, owner.tabs.items[found.tab], term)),
        .edit_lines = editLines(self, item.key),
        .meta = meta.items,
        .detail = detail,
        .selected = selected,
        // 보고 있는 작업은 닫을 수 있고, 나를 기다리는 작업은 치울 수 있다.
        .buttons = .{
            // 나를 기다리는 것은 늘, 이미 본 것은 올리거나 골랐을 때. 도는 것은 치울 것이 없다.
            .settle = !item.settled and !item.chief and (item.need == .asked or item.need == .unread or (reached and term.agent_state == .idle)),
            .close = reached,
        },
        .resumes = term.task.worked,
        .restart = stopped and !item.settled,
    };
}

/// 도는 중이면 시작한 때부터, 아니면 멈춘 때부터의 짧은 시각. 1 분이 안 됐거나 모르면 빈 글.
pub fn agoText(a: std.mem.Allocator, owner: *AppSession, term: *Term) ![]const u8 {
    const began = term.task.since(term.agent_state == .running);
    var buf: [8]u8 = undefined;
    return if (began > 0) ageText(a, maru.chrome.components.sidebar.formatRelativeAge(@intCast(@max(wallMs(owner) - began, 0)), &buf)) else "";
}

fn i18nLine(a: std.mem.Allocator, key: i18n.Key, value: []const u8) ![]const u8 {
    return i18n.format(try a.alloc(u8, 64), i18n.t(key), &.{.{ .s = value }});
}

fn isPlainBranch(branch: []const u8) bool {
    return std.mem.eql(u8, branch, "main") or std.mem.eql(u8, branch, "master") or std.mem.startsWith(u8, branch, maru.session.task_launch.branch_prefix);
}

/// 사이드바 카드의 짧은 시각(`now`·`5m`·`3h`·`2d`)을 화면 언어로.
fn ageText(a: std.mem.Allocator, age: []const u8) ![]const u8 {
    if (age.len == 0) return "";
    const n = std.fmt.parseInt(u32, age[0 .. age.len - 1], 10) catch return "";
    const key: i18n.Key = switch (age[age.len - 1]) {
        'm' => .task_list_minutes,
        'h' => .task_list_hours,
        else => .task_list_days,
    };
    return i18n.format(try a.alloc(u8, 32), i18n.t(key), &.{.{ .d = n }});
}

fn hashLine(h: *std.hash.Wyhash, line: c.Line) void {
    std.hash.autoHashStrat(h, line, .Deep);
}

pub fn collect(self: *AppSession, collected: *std.ArrayList(AppSession.CollectedPane)) void {
    const state = &self.task_list;
    // 어느 화면이든 지금 보고 있는 작업은 본 것이다.
    if (self.window_focused and self.tabs.items.len > 0) pane_ops.activePane(self).activeTerm().task.unread = false;
    if (self.sidebar_collapsed or !available(self) or self.sidebar_width_px == 0 or self.cell_width_px == 0 or self.cell_height_px == 0) {
        if (state.frame) |*frame| frame.invalidate();
        state.spin_quads.clearRetainingCapacity(); // 화면에 점이 없다
        return;
    }
    if (state.frame == null) state.frame = c.Frame.init(self.allocator);
    const frame = &state.frame.?;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const height = bottom(self);
    const shown: Mode = if (covers(self)) .tasks else .workspaces;
    var lines: std.ArrayList(c.Line) = .empty;
    const found = gather(self, a) catch return;
    if (shown == .tasks) buildLines(self, a, found, &lines) catch return;
    if (shown == .tasks) appendPast(self, a, &lines) catch return;
    var waiting: usize = 0;
    for (found.items) |item| waiting += @intFromBool(item.need.answers());
    const tasks_label = if (waiting == 0) i18n.t(.task_list_tab) else std.fmt.allocPrint(a, "{s} ●", .{i18n.t(.task_list_tab)}) catch return; // 수를 적으면 작업이 그만큼인 줄 안다
    var key_buf: [command_catalog.max_chord_display_len]u8 = undefined;
    const new_key = if (command_catalog.chordForAction(self.loaded_config.keyBindingResolver(), .new_task)) |chord| command_catalog.formatChord(chord, &key_buf) else "";

    var h = std.hash.Wyhash.init(@backingInt(shown));
    for ([_]u64{ self.sidebar_width_px, height, navTop(self), navHeight(self), self.scale_milli, state.scroll, @backingInt(i18n.lang()) }) |v| h.update(std.mem.asBytes(&v));
    for (lines.items) |line| hashLine(&h, line);
    h.update(tasks_label);
    h.update(new_key);
    const epoch = h.final();
    if (frame.epoch != epoch) frame.rebuild(.{
        .mode = shown,
        .width = @floatFromInt(self.sidebar_width_px),
        .height = @floatFromInt(height),
        .top = navTop(self),
        .nav_height = @max(navHeight(self), 1),
        .row_height = rowHeight(self),
        .scale_milli = self.scale_milli,
        .labels = .{ .tasks = tasks_label, .workspaces = i18n.t(.hub_workspaces), .new_task = i18n.t(.task_list_new), .new_task_key = new_key, .settle = i18n.t(.task_list_settle), .close = i18n.t(.task_list_close), .restart = i18n.t(.task_list_restart), .resume_ = i18n.t(.task_list_resume), .changes = i18n.t(.task_merge_changes), .finish = i18n.t(.task_merge_finish), .tidy = i18n.t(.task_merge_tidy_short) },
        .lines = lines.items,
        .waiting = waiting > 0,
        .scroll_offset = state.scroll,
        .epoch = epoch,
    }) catch return;
    state.scroll = frame.scroll_offset; // 줄이 줄어 끝을 넘었으면 당겨진 값

    const tk = self.buildChromeTokens();
    const draws = frame.view(a, state.hovered, self.agent_spin_frame, &tk) catch return;
    // 사이드바 바탕 띠 위, 글자 아래.
    root.chrome_draw_lowering.appendBackgroundQuads(self.allocator, &.{draws}, &tk, 0, 0, &self.gpu_quads, root.metal_frame.quad_layer.header);
    state.spin_quads.clearRetainingCapacity();
    appendSpinners(self, &state.spin_quads, frame.spinnerOps(a.alloc(maru.chrome.draw.Op, frame.spinnerCapacity()) catch return, self.agent_spin_frame), &tk);
    const cols: u16 = @intCast(@min(self.sidebar_width_px / self.cell_width_px, std.math.maxInt(u16)));
    const rows: u16 = @intCast(@min(height / self.cell_height_px, std.math.maxInt(u16)));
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
        self.collectMeasuredTextFromCache(collected, dl, cache, pane_ops.paneFrameBuilder(self), .{ .x = 0, .y = 0, .w = self.sidebar_width_px, .h = height }, .{ .sidebar_search = .{
            .origin_x = 0,
            .origin_y = 0,
            .colors = .{ .default_fg = self.appearance.theme.foreground },
        } });
    }
}

/// 목록 끝의 「이전 대화」 — 닫은 작업과 maru 밖의 대화는 이 목록에 없다.
fn appendPast(self: *AppSession, a: std.mem.Allocator, out: *std.ArrayList(c.Line)) !void {
    const key_buf = try a.create([command_catalog.max_chord_display_len]u8);
    const chord = command_catalog.chordForAction(self.loaded_config.keyBindingResolver(), .past_sessions);
    try out.append(a, .{ .past = .{ .label = i18n.t(.past_row), .key = if (chord) |ch| command_catalog.formatChord(ch, key_buf) else "" } });
}

fn buildLines(self: *AppSession, a: std.mem.Allocator, found: Gathered, out: *std.ArrayList(c.Line)) !void {
    const state = &self.task_list;
    if (state.held != null and self.awakeMs() -| state.held_ms > hold_ms) state.held = null;
    const held: ?board.Held = if (state.held) |n| .{ .answers = state.held_keys[0..n.answers], .fresh = state.held_keys[n.answers..][0..n.fresh] } else null;
    var in_answers = false; // 묶음 이름이 상태를 말하는 두 묶음 안인가
    state.order.clearRetainingCapacity();
    // 찾는 중에는 접은 묶음도 펴 보인다 — 찾은 것이 안 보이면 없는 것으로 읽힌다.
    const searching = self.sidebar_search_active and self.sidebar_search_input.query.items.len > 0;
    var folded_head: ?usize = null;
    const arranged = try board.arrange(a, found.items, held, state.show_settled);
    // 총괄의 자리는 늘 맨 위다. 살필 작업이 하나라도 있으면 켜기 전에도 보인다.
    const viewing = project_view.viewing(self);
    const made = task_project.items(self);
    if (!searching and (found.items.len > 0 or made.len > 0)) {
        const lead = leadIn(found, 0);
        try out.append(a, .{ .lead = .{
            .key = if (lead) |i| found.items[i].key else null,
            .label = i18n.t(.chief_title),
            .marker = if (lead) |i| markerOf(found.items[i], found.terms[i]) else .idle,
            .selected = viewing != null and viewing.? == null,
        } });
    }
    var shown: std.ArrayList(u64) = .empty; // 머리가 선 프로젝트들
    var bare = false;
    for (arranged) |line| switch (line) {
        .chief => |i| if (!searching) try state.order.append(self.allocator, found.items[i].key), // ⌘1–9 와 앞뒤로 가기에 든다
        .answers => |n| {
            in_answers = true;
            try out.append(a, .{ .head = .{ .label = try std.fmt.allocPrint(a, "{s} {d}", .{ i18n.t(.task_list_answers), n }), .accent = true } });
        },
        .fresh => |n| {
            in_answers = true;
            try out.append(a, .{ .head = .{ .label = try std.fmt.allocPrint(a, "{s} {d}", .{ i18n.t(.task_list_fresh), n }) } });
        },
        .project => |name| {
            in_answers = false;
            const key = foldKey(name);
            const folded = !searching and foldedAt(self, key) != null;
            try shown.append(a, key);
            folded_head = if (folded) out.items.len else null;
            try out.append(a, .{ .head = .{ .label = name, .key = key, .folded = folded, .selected = viewing != null and viewing.? != null and viewing.?.? == key, .made = madeMark(self, found, key) } });
        },
        .settled => |n| {
            in_answers = false;
            folded_head = null;
            if (!searching) try bareProjects(self, a, found, made, viewing, &shown, out);
            bare = true;
            try out.append(a, .{ .settled = .{ .label = try std.fmt.allocPrint(a, "{s} {d}", .{ i18n.t(.task_list_settled), n }), .open = state.show_settled } });
        },
        .task => |i| if (folded_head) |at| {
            const head = &out.items[at].head;
            head.count += 1;
            head.unread += @intFromBool(found.items[i].need == .unread);
            head.running = head.running or found.terms[i].agent_state == .running;
        } else {
            try state.order.append(self.allocator, found.items[i].key);
            try out.append(a, .{ .task = try taskLine(self, found.owners[i], a, found.items[i], found.terms[i], in_answers) });
            if (!found.items[i].settled) if (try task_merge.line(found.owners[i], a, found.items[i].key, activeKey(self) == found.items[i].key)) |result| try out.append(a, result);
        },
    };
    if (!bare and !searching) try bareProjects(self, a, found, made, viewing, &shown, out);
    const tasks = out.items.len;
    try task_leftover.appendLines(self, a, if (searching) std.mem.trim(u8, self.sidebar_search_input.query.items, " ") else "", out);
    if (found.items.len > 0 or (searching and out.items.len > tasks)) return;
    if (!searching and made.len > 0) return;
    if (searching) return out.append(a, .{ .hint = i18n.t(.task_list_no_match) });
    // 처음 여는 사람에게 무엇을 하면 되는지 말한다.
    for ([_]i18n.Key{ .task_list_empty, .task_list_empty_how, .task_list_empty_where }, tasks..) |key, at| try out.insert(a, at, .{ .hint = i18n.t(key) });
}

/// 그 프로젝트의 총괄이 선 자리(0 은 모든 작업을 보는 총괄).
fn leadIn(found: Gathered, bundle: u32) ?usize {
    for (found.items, found.terms, 0..) |item, term, i| if (item.chief and term.task.bundle == bundle) return i;
    return null;
}
/// 사용자가 만든 프로젝트면 그 총괄의 표시(아직 안 켰으면 빈 표시), 아니면 null.
fn madeMark(self: *AppSession, found: Gathered, key: u64) ?c.Marker {
    const e = task_project.byKey(self, key) orelse return null;
    return if (leadIn(found, e.id)) |i| markerOf(found.items[i], found.terms[i]) else .idle;
}
/// 만든 프로젝트는 작업이 없거나 모두 위로 올라갔어도 머리가 선다 — 그 총괄로 가는 자리다.
fn bareProjects(self: *AppSession, a: std.mem.Allocator, found: Gathered, made: []const maru.session.task_project.Entry, viewing: ??u64, shown: *std.ArrayList(u64), out: *std.ArrayList(c.Line)) !void {
    for (made) |*e| {
        const key = foldKey(e.name);
        if (e.archived or std.mem.indexOfScalar(u64, shown.items, key) != null) continue;
        try out.append(a, .{ .head = .{ .label = e.name, .key = key, .selected = viewing != null and viewing.? != null and viewing.?.? == key, .made = madeMark(self, found, key) } });
    }
}

/// 시험이 지금 그려질 줄을 읽는다.
pub fn linesForTest(self: *AppSession, a: std.mem.Allocator) ![]c.Line {
    comptime std.debug.assert(builtin.is_test);
    var lines: std.ArrayList(c.Line) = .empty;
    try buildLines(self, a, try gather(self, a), &lines);
    return lines.items;
}

/// `hub.controls` 가 내는 보이는 누름 자리들 — 포인터가 쓰는 것과 같은 트리에서 읽는다. 좌표는 content point 다.
pub fn controls(self: *AppSession, allocator: std.mem.Allocator) !std.json.Value {
    const ops = @import("../control_automation.zig");
    const frame = if (self.task_list.frame) |*value| value else return error.ViewPending;
    if (frame.epoch == null) return error.ViewPending;
    const scale: f64 = 1000.0 / @as(f64, @floatFromInt(@max(self.scale_milli, 1)));
    var items: std.array_list.Managed(std.json.Value) = .init(allocator);
    if (!self.sidebar_collapsed and available(self)) for (frame.actions) |action| {
        const entry = frame.tree.entries[frame.tree.find(action.id) orelse continue];
        const rect = maru.chrome.ui.layout.intersectRect(entry.rect, entry.effective_clip orelse entry.rect);
        if (rect.width <= 0 or rect.height <= 0) continue;
        const surface: ?u64 = switch (action.intent) {
            .open, .settle, .close, .restart, .changes, .finish, .tidy => |key| key,
            else => null,
        };
        // 줄 전체가 누르는 자리이고 끝에 단추가 앉으므로, 줄은 왼쪽을 겨눈다.
        const x = if (action.intent == .open) rect.x + @min(rect.width / 4, 40) else rect.x + rect.width / 2;
        try items.append(try ops.json(allocator, .{
            .control = try std.fmt.allocPrint(allocator, "{x}", .{action.id}),
            .intent = @tagName(action.intent),
            .label = if (entry.semantics) |sem| sem.label else "",
            .enabled = true,
            .surface = surface,
            .x = @as(f64, x) * scale,
            .y = (@as(f64, rect.y) + @as(f64, rect.height) / 2) * scale,
            .width = @as(f64, rect.width) * scale,
            .height = @as(f64, rect.height) * scale,
        }));
    };
    try project_view.appendControls(self, allocator, &items);
    return ops.json(allocator, .{
        .view = @tagName(mode(self)),
        .controls = items.items,
        .scroll = .{ .offset = @as(f64, @floatFromInt(frame.scroll_offset)) * scale, .max = @as(f64, @floatFromInt(frame.max_scroll)) * scale },
    });
}
