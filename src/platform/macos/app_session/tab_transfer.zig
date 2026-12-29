//! 탭 한 칸을 다른 창으로 옮긴다. AppKit은 좌표만 전달한다. 등록된 Term과 PTY는
//! 그대로 두고, 두 창 모두 이동을 받아들일 수 있을 때만 트리의 소유권을 바꾼다.
const std = @import("std");
const maru = @import("maru");
const root = @import("../app_session.zig");
const tabs = @import("tab.zig");
const panes = @import("pane.zig");
const files = @import("file_panel.zig");
const workspaces = @import("workspace.zig");
const Session = root.AppSession;
const Tree = root.PaneTree;
const Pane = root.Pane;
const Target = struct {
    pane: ?*Pane = null,
    index: usize = 0,
    zone: ?root.layout_math.PaneDropZone = null,
};

fn ordinary(s: *Session) bool {
    if (s.chrome_minimal or !s.surface_initialized or s.tabs.items.len == 0 or s.anyModalOverlayOpen()) return false;
    return !tabs.activeTab(s).apart() and !s.devtools_window;
}
// 사이드바는 이동을 확정할 때까지 원래 순서다. 활성 탭 대신 실제로 잡은 카드의 번호를 쓴다.
pub fn workspaceIndex(s: *Session) ?usize {
    if (!ordinary(s) or !s.pointerGestureIs(.sidebar_tab)) return null;
    const i = s.pointer_gesture_owner.sidebar_tab.index;
    if (!workspaces.isMovableWorkspace(s, i) or s.tabs.items[i].apart()) return null;
    return i;
}
pub fn dragging(s: *Session) u64 {
    if (workspaceIndex(s)) |i| return s.tabs.items[i].activeTerm().surface.id;
    if (!ordinary(s) or !s.pointerGestureIs(.terminal_tab) or tabs.tabDragSetChanged(s)) return 0;
    const drag = s.pointer_gesture_owner.terminal_tab;
    if (drag.pane != panes.activePane(s) or drag.index >= drag.pane.terms.items.len or drag.index >= s.tab_drag_start.items.len) return 0;
    const term = drag.pane.terms.items[drag.index];
    if (s.tab_drag_start.items[drag.index] != @intFromPtr(term)) return 0;
    if (term.rt.ended_placeholder or term.rt.editor_search_report != null) return 0;
    // 저장 충돌 비교는 원본 문서에 종속된다.
    if (term.file_entry) |entry| if (entry.kind == .diff) return 0;
    if (drag.pane.terms.items.len == 1 and tabs.activeTab(s).panes.items.len == 1 and !workspaces.isMovableWorkspace(s, s.app_window.active_tab)) return 0;
    return term.surface.id;
}
fn target(s: *Session, x: f64, y: f64) !Target {
    if (!s.surface_initialized and s.tabs.items.len == 0 and !s.chrome_minimal) return .{};
    if (!ordinary(s)) return error.UnsupportedMove;
    var rects: std.ArrayList(Tree.LeafRect) = .empty;
    defer rects.deinit(s.allocator);
    try tabs.activeTabLeafRects(s, s.allocator, s.termRect(), &rects);
    for (rects.items) |lr| {
        const leaf = lr.leaf;
        if (panes.paneBar(s, lr.rect, leaf)) |bar| {
            if (root.layout_math.pointInRect(x, y, bar.full)) {
                const count = leaf.terms.items.len;
                const metrics = root.barMetrics(bar.tabs, s.cell_width_px, count, s.buildChromeTokens().space.tab_width_cols, leaf.tab_scroll_cols) orelse return error.InvalidCoordinate;
                return .{ .pane = leaf, .index = metrics.tabIndex(count, x) };
            }
        }
        if (root.layout_math.paneDropZone(panes.paneTermRect(s, lr.rect), x, y)) |zone| return .{ .pane = leaf, .zone = zone };
    }
    return error.InvalidCoordinate;
}
pub fn accepts(src: *Session, dst: *Session, x: f64, y: f64) bool {
    if (workspaceIndex(src) != null) return src != dst and (ordinary(dst) or (!dst.surface_initialized and dst.tabs.items.len == 0 and !dst.chrome_minimal));
    _ = target(dst, x, y) catch return false;
    return true;
}
fn refresh(s: *Session) void {
    s.metal_dirty = true;
    workspaces.advanceSessionHostWindowGraph(s);
    if (s.tabs.items.len == 0) return;
    const tab = tabs.activeTab(s);
    s.surface_ptrs.items[s.app_window.active_tab] = tab.activeTerm().surface;
    s.app_window.tabs = s.surface_ptrs.items;
    panes.resizeActiveTabPanes(s) catch {};
    panes.recomputeActivePaneRect(s);
    @import("sidebar.zig").rebuildSidebar(s) catch {};
}

pub fn move(src: *Session, dst: *Session, id: u64, x: f64, y: f64, ids: *[1]u64) !maru.session.MoveOutcome {
    if (src == dst or id == 0 or !src.pointerGestureIs(.terminal_tab) or dragging(src) != id) return error.UnsupportedMove;
    const into = try target(dst, x, y);
    const drag = src.pointer_gesture_owner.terminal_tab;
    const from = drag.pane;
    const term = from.terms.items[drag.index];
    // 공유 문서의 일부만 다른 창으로 보내면 편집과 백업의 소유자가 두 곳이 된다.
    if (term.kind == .editor) {
        if (term.rt.editor_document_lease) |lease| if (lease.owner.viewCount(lease) != 1) {
            src.showNoticeKey(.ws_move_shared_editor);
            return error.UnsupportedMove;
        };
    }
    if (term.file_entry) |entry| {
        if (files.fileEntryForPath(dst, entry.path) != null) {
            src.showNoticeKey(.ws_move_target_has_file);
            return error.UnsupportedMove;
        }
        if (files.fileEntryCount(dst) >= root.dock_panel.max_entries) {
            src.showNoticeKey(.ws_move_target_tabs_full);
            return error.UnsupportedMove;
        }
    }
    const origin = tabs.activeTab(src);
    const a = dst.allocator;

    // PTY를 만들지 않는 빈 컨테이너다. 창 단위 이동의 사전 검사에도 이 한 탭만 보인다.
    const shell = try a.create(root.Tab);
    shell.* = .{};
    var keep_tab = false;
    defer if (!keep_tab) {
        shell.panes.deinit(a);
        a.destroy(shell);
    };
    const leaf = try a.create(Pane);
    leaf.* = .{};
    var keep_leaf = false;
    defer if (!keep_leaf) {
        leaf.terms.deinit(a);
        a.destroy(leaf);
    };
    try leaf.terms.append(a, term);
    try shell.panes.append(a, leaf);
    shell.tree = .{ .leaf = leaf };
    const moved = [_]*root.Tab{shell};
    var hub = try @import("../control_agent_hub.zig").prepareMove(src, dst, &moved);
    defer hub.deinit();
    var branch: ?*Tree.Split = null;
    errdefer if (branch) |b| a.destroy(b);
    if (into.pane) |p| {
        if (into.zone) |zone| {
            const first = zone == .left or zone == .top;
            try tabs.activeTab(dst).panes.ensureUnusedCapacity(a, 1);
            branch = try a.create(Tree.Split);
            branch.?.* = .{
                .direction = if (zone == .left or zone == .right) .horizontal else .vertical,
                .ratio = 0.5,
                .a = .{ .leaf = if (first) leaf else p },
                .b = .{ .leaf = if (first) p else leaf },
            };
        } else try p.terms.ensureUnusedCapacity(a, 1);
    } else {
        try dst.tabs.ensureUnusedCapacity(a, 1);
        try dst.surface_ptrs.ensureUnusedCapacity(a, 1);
    }
    var left = try src.reserveCompositionForStructuralMove();
    errdefer left.rollback();
    var right = try dst.reserveCompositionForStructuralMove();
    errdefer right.rollback();
    var paste = try Session.preparePendingPasteTransfer(src, dst, &moved, left.target_id, left.preedit_len);
    defer paste.deinit();

    // 탐색기와 파일 감시를 준비하는 마지막 할당까지 성공해야 원본에서 뺀다.
    if (term.file_entry != null) try files.adoptMovedFileTermsIntoExplorer(dst, shell, src);

    // 이 아래로는 실패할 수 없다. 양쪽 한글 조합과 밀린 입력은 원래의 터미널로 간다.
    left.commit(false);
    right.commit(true);
    paste.capture(src, dst);
    paste.commit(dst);
    src.cancelPointerGesture();
    dst.cancelPointerGesture();
    tabs.clearStaleUiTargetsForMovedTab(src, shell, true);
    _ = from.terms.orderedRemove(drag.index);
    if (from.terms.items.len > 0) {
        from.active_term = root.activeIndexAfterRemoval(from.active_term, drag.index, from.terms.items.len);
    } else if (origin.panes.items.len > 1) {
        panes.collapsePaneIn(src, origin, from);
    } else {
        _ = tabs.detachTabForMove(src, src.app_window.active_tab, false, true);
        tabs.destroyTabStandalone(src, origin);
    }
    if (into.pane) |p| {
        const tab = tabs.activeTab(dst);
        if (branch) |b| {
            if (!Tree.replaceLeaf(&tab.tree, p, .{ .split = b })) unreachable;
            tab.panes.appendAssumeCapacity(leaf);
            tab.active_pane = tab.panes.items.len - 1;
            keep_leaf = true;
        } else {
            p.terms.insertAssumeCapacity(into.index, term);
            p.active_term = into.index;
            _ = panes.focusPaneByPtr(dst, p);
        }
        if (dst.trace_recorder) |*recorder| {
            dst.runtime.setSurfaceTraceRecorder(id, recorder) catch {};
        } else dst.runtime.clearSurfaceTraceRecorder(id) catch {};
    } else {
        tabs.adoptTab(dst, shell, true) catch unreachable;
        keep_tab = true;
        keep_leaf = true;
        @import("term.zig").finishInitialSurface(dst);
    }
    hub.commit();
    refresh(src);
    refresh(dst);
    const closed = @import("service_view.zig").empty(src);
    if (closed) src.ended_seen = true;
    ids[0] = id;
    return .{ .moved_surfaces = ids, .from_window = @intFromPtr(src), .to_window = @intFromPtr(dst), .cross_window = true, .revoke_caps = false, .source_window_closed = closed };
}
