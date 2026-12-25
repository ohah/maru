//! 바뀐 파일의 비교를 **대화를 덮지 않고** 연다(docs/task-list.md 「결과와 합치기」).
//!
//! AI 의 대화가 있는 탭에서는 그 칸을 갈라 비교를 위에(아주 넓으면 오른쪽에) 두고, 키보드는 대화에 남긴다 — 비교를 보면서 바로 고칠 점을
//! 말하기 위해서다. 다음 파일은 같은 자리를 바꿔 쓴다(`Entry.peek`). 대화가 없는 탭은 지금까지대로 탭 하나씩이다.

const std = @import("std");
const maru = @import("maru");
const app_session_mod = @import("../app_session.zig");
const layout_math = app_session_mod.layout_math;
const pane_ops = @import("pane.zig");
const tab_ops = @import("tab.zig");
const term_ops = @import("term.zig");
const task_merge = @import("task_merge.zig");

const AppSession = app_session_mod.AppSession;
const Pane = app_session_mod.Pane;
const Tab = app_session_mod.Tab;
const Term = app_session_mod.Term;
const Opened = AppSession.FileOpenResult;

/// 좌우 비교는 폭을 많이 쓴다 — 나눈 뒤에도 한쪽이 이만큼은 되어야 옆에 둔다.
const beside_cols = 170;
/// 위아래로 나눌 만한 줄 수. 모자라면 나누지 않고 탭으로 연다.
const stacked_rows = 30;

pub fn zoneFor(cols: u32, rows: u32) ?layout_math.PaneDropZone {
    if (cols >= beside_cols) return .right;
    return if (rows >= stacked_rows) .top else null;
}

const Place = struct { pane: *Pane, index: usize };

fn placeOf(tab: *Tab, term: *const Term) ?Place {
    for (tab.panes.items) |pane| for (pane.terms.items, 0..) |t, index| if (t == term) return .{ .pane = pane, .index = index };
    return null;
}

fn hasTalk(tab: *Tab) bool {
    for (tab.panes.items) |pane| for (pane.terms.items) |term| if (task_merge.hasAgent(term)) return true;
    return false;
}

/// 다음 비교가 대신 쓸 자리. 저장하지 않은 것이 있으면 건드리지 않는다.
fn peekIn(tab: *Tab) ?*Term {
    for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        const entry = term.file_entry orelse continue;
        if (entry.kind == .diff and entry.peek and !entry.dirty and !entry.dirty_sync_pending) return term;
    };
    return null;
}

/// 새 비교를 연다.
pub fn open(self: *AppSession, path: []const u8) !Opened {
    if (self.tabs.items.len == 0 or !hasTalk(tab_ops.activeTab(self))) return pane_ops.openFileTermInActivePane(self, path, .diff);
    const tab = tab_ops.activeTab(self);
    const from = tab.activePane();
    const talk = from.activeTerm();
    if (peekIn(tab)) |old| {
        const spot = placeOf(tab, old).?;
        if (spot.pane == from or pane_ops.focusPaneByPtr(self, spot.pane)) {
            defer if (spot.pane != from) {
                _ = pane_ops.focusPaneByPtr(self, from);
            };
            const opened = try pane_ops.openFileTermInActivePane(self, path, .diff);
            keepPeek(opened.term);
            // 새 것이 선 뒤에 옛 것을 닫는다 — 여는 데 실패하면 보던 것이 남고, 칸도 비었다가 다시 생기지 않는다.
            if (placeOf(tab, old)) |at| term_ops.closeTermAt(self, self.app_window.active_tab, at.pane, at.index);
            return opened;
        }
    }
    const zone = if (task_merge.hasAgent(talk)) zoneOf(self, from) else null;
    const opened = try pane_ops.openFileTermInActivePane(self, path, .diff);
    keepPeek(opened.term);
    const at = placeOf(tab, opened.term) orelse return opened;
    pane_ops.moveTermToNewSplit(self, at.pane, at.index, from, zone orelse return opened);
    if (placeOf(tab, talk)) |back| back.pane.active_term = back.index;
    _ = pane_ops.focusPaneByPtr(self, from);
    self.workspaceChanged(.topology);
    return opened;
}

/// 이미 열린 비교를 보인다. 지금 대화와 나란히 서 있으면 키보드는 대화에 둔다 — 같은 파일을 두 번 눌렀다고 자리가 옮겨 가지 않는다.
pub fn show(self: *AppSession, term: *Term) void {
    const tab = tab_ops.activeTab(self);
    const from = tab.activePane();
    _ = self.activateExistingFileTerm(term);
    const spot = placeOf(tab, term) orelse return;
    if (tab_ops.activeTab(self) == tab and spot.pane != from and task_merge.hasAgent(from.activeTerm())) _ = pane_ops.focusPaneByPtr(self, from);
}

/// 그 터미널을 닫으면 곁의 비교만 남는가 — 그러면 비교부터 거둔다. 주인 없는 비교 칸이 워크스페이스로 남지 않게.
pub fn closeWith(self: *AppSession, tab_index: usize, closing: ?*const Term) void {
    const tab = self.tabs.items[tab_index];
    for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        if (term == closing) continue;
        const entry = term.file_entry orelse return;
        if (entry.kind != .diff or !entry.peek or entry.dirty or entry.dirty_sync_pending) return;
    };
    drop(self, tab_index);
}

/// tick 이 부른다. 셸이 스스로 끝나면(`exit`) 닫기를 거치지 않아 비교만 남는다 — 그것도 거둔다. 마지막 탭이면 두는 까닭은 창이 함께 닫혀서다.
pub fn pump(self: *AppSession) void {
    var i = self.tabs.items.len;
    while (i > 0) {
        i -= 1;
        if (self.tabs.items.len > 1 and i < self.tabs.items.len) closeWith(self, i, null);
    }
}

fn drop(self: *AppSession, tab_index: usize) void {
    const tab = self.tabs.items[tab_index];
    var left: usize = 0;
    for (tab.panes.items) |pane| left += pane.terms.items.len;
    while (peekIn(tab)) |peek| : (left -= 1) {
        const at = placeOf(tab, peek).?;
        term_ops.closeTermAt(self, tab_index, at.pane, at.index);
        if (left == 1) return; // 마지막 것이었다 — 탭도 사라졌다
    }
}

fn keepPeek(term: *Term) void {
    if (term.file_entry) |entry| entry.peek = true;
}

fn zoneOf(self: *AppSession, pane: *Pane) ?layout_math.PaneDropZone {
    var rects: std.ArrayList(app_session_mod.PaneTree.LeafRect) = .empty;
    defer rects.deinit(self.allocator);
    tab_ops.activeTabLeafRects(self, self.allocator, self.termRect(), &rects) catch return null;
    for (rects.items) |leaf| {
        if (leaf.leaf != pane) continue;
        const rect = pane_ops.paneTermRect(self, leaf.rect);
        const grid = layout_math.gridFromRectPx(self.cell_width_px, self.cell_height_px, rect.w, rect.h);
        return zoneFor(grid.cols, grid.rows);
    }
    return null;
}
