//! Dedicated agent presentation uses existing terminal surfaces, but never treats
//! hiding their view as permission to end a provider process.
const std = @import("std");
const maru = @import("maru");
const root = @import("../app_session.zig");
const tabs = @import("tab.zig");
const terms = @import("term.zig");
const sidebar = @import("sidebar.zig");
const panes = @import("pane.zig");
const AppSession = root.AppSession;
const Tab = root.Tab;
const Identity = maru.session.workspace.AgentView;

pub fn active(session: *const AppSession) ?Identity {
    if (session.tabs.items.len == 0 or session.app_window.active_tab >= session.tabs.items.len) return null;
    return session.tabs.items[session.app_window.active_tab].agent_view;
}

pub fn noteSelection(session: *AppSession, previous: ?*Tab, next: *Tab) void {
    if (previous) |tab| if (tab.agent_view == null) {
        session.agent_hub_return_workspace = tab;
    };
    if (next.agent_view == null) session.agent_hub_return_workspace = next;
}

/// 전용 화면에서 돌아갈 일반 워크스페이스: 직전에 보던 것, 없으면 `near` 앞쪽에서 가장 가까운 것, 그것도 없으면 뒤쪽.
/// 일반 워크스페이스가 하나도 없으면 null.
fn returnIndex(session: *const AppSession, near: usize) ?usize {
    // The pointer is compared only against live tabs, never dereferenced after close.
    if (session.agent_hub_return_workspace) |previous| {
        for (session.tabs.items, 0..) |tab, index| if (tab == previous and tab.agent_view == null) return index;
    }
    const split = @min(near + 1, session.tabs.items.len);
    var index = split;
    while (index > 0) {
        index -= 1;
        if (session.tabs.items[index].agent_view == null) return index;
    }
    for (session.tabs.items[split..], split..) |tab, later| if (tab.agent_view == null) return later;
    return null;
}

/// 이 터미널들을 닫으라는 사람의 요청을 숨기기로 바꿔야 하는가 — 허브가 하나라도 붙들고 있을 때만이다.
///
/// 표시(`agent_view`)만 보고 숨기면 **안 닫히는 탭**이 된다: 실행이 끝난 화면은 사용자가 이어서 쓰는 보통
/// 터미널인데, ✕·⌘W 를 눌러도 사라지기만 하고 작업 목록에는 그대로 남아 있었다(2026-12-25 제보).
pub fn closeHides(session: *AppSession, scope: root.CloseScope) bool {
    const view = active(session) orelse return false;
    const Held = struct { hub: [36]u8, any: bool = false };
    var held: Held = .{ .hub = view.hub };
    session.forEachTermInScope(scope, &held, struct {
        fn f(h: *Held, term: *root.Term) void {
            if (@import("../control_agent_hub.zig").holdsTerminal(&h.hub, term.surface.id)) h.any = true;
        }
    }.f);
    return held.any;
}

/// 보고 있던 탭이 `closed_index` 에서 사라진 뒤에 부른다. 이웃을 고르는 보통 규칙은 뒤쪽에 모아 둔 **숨은** 전용
/// 화면을 집을 수 있다 — 사용자가 부르지 않은 남의 대화가 갑자기 뜬다. 일반 워크스페이스가 있으면 그리로 돌린다.
/// 하나도 없으면 그대로 둔다(탭을 새로 만드는 것은 사람의 닫기만의 일이다 — `AppSession.executeClose`).
pub fn settleAfterClose(session: *AppSession, closed_index: usize) void {
    if (active(session) == null) return;
    const index = returnIndex(session, closed_index) orelse return;
    session.app_window.active_tab = index;
    noteSelection(session, null, session.tabs.items[index]);
    // 전용 화면을 보는 동안 창 크기가 바뀌었을 수 있다(resize 는 보이는 탭만 맞춘다 — `switchTab` 과 같은 보정).
    panes.resizeTabPanes(session, session.tabs.items[index]);
}

/// 사람이 탭을 닫기 직전에 보던 전용 화면. `leaveClosed` 와 짝이다 — 주소 비교에만 쓴다.
pub fn shown(session: *const AppSession) ?*const Tab {
    return if (active(session) != null) session.tabs.items[session.app_window.active_tab] else null;
}

/// 사람이 전용 화면을 탭째 닫았는데 일반 워크스페이스가 하나도 없으면 숨기기처럼 새로 준비한다. 안 그러면 남은
/// 숨은 화면 중 하나에 서서, 닫을수록 다른 옛 대화가 튀어나온다. 터미널 하나만 닫혀 화면이 살아 있으면 그대로다.
pub fn leaveClosed(session: *AppSession, view: ?*const Tab) void {
    const closed = view orelse return;
    for (session.tabs.items) |tab| if (tab == closed) return;
    _ = hide(session) catch false;
}

pub fn hide(session: *AppSession) !bool {
    if (active(session) == null) return false;
    if (returnIndex(session, 0)) |index| return tabs.switchTab(session, index);
    // A provider may be the last remaining surface. Prepare an ordinary workspace
    // first; a spawn failure keeps the agent visible and its process untouched.
    _ = try tabs.newTab(session);
    return true;
}

pub fn ordinaryIndex(session: *const AppSession, ordinal: usize) ?usize {
    var seen: usize = 0;
    for (session.tabs.items, 0..) |tab, index| {
        if (tab.agent_view != null) continue;
        if (seen == ordinal) return index;
        seen += 1;
    }
    return null;
}

pub fn cycle(session: *AppSession, backwards: bool) void {
    const count = session.tabs.items.len;
    if (count == 0) return;
    var start = session.app_window.active_tab;
    if (active(session) != null) if (session.agent_hub_return_workspace) |previous| {
        for (session.tabs.items, 0..) |tab, index| if (tab == previous and tab.agent_view == null) {
            start = index;
            break;
        };
    };
    for (1..count + 1) |offset| {
        const index = if (backwards) (start + count - offset) % count else (start + offset) % count;
        if (session.tabs.items[index].agent_view == null) {
            _ = tabs.switchTab(session, index);
            return;
        }
    }
    _ = hide(session) catch false;
}

/// The broker calls this only after associating every contained terminal with
/// the same managed role. Classification is display metadata, never authentication.
pub fn mark(session: *AppSession, surface: u64, identity: Identity) void {
    const loc = terms.findTermWhere(session, surface, struct {
        fn matches(id: u64, term: *root.Term) bool {
            return term.surface.id == id;
        }
    }.matches) orelse return;
    const tab = session.tabs.items[loc.tab_index];
    if (tab.agent_view) |current| {
        if (current.eql(identity) and !tab.pinned and !tab.local_pinned and tab.group_start == null and tab.top_level) return;
    }
    session.cancelPointerGesture();
    session.invalidatePositionalPendingClose();
    if (session.agent_hub_return_workspace == tab) session.agent_hub_return_workspace = null;
    _ = session.inheritGroupMarker(loc.tab_index);
    _ = session.reestablishTopLevelBoundaryOnMove(loc.tab_index);
    if (tab.group_start) |name| session.allocator.free(name);
    tab.group_start = null;
    tab.group_collapsed = false;
    tab.group_depth = 1;
    tab.group_color = 0;
    tab.pinned = false;
    tab.local_pinned = false;
    tab.top_level = true;
    tab.agent_view = identity;
    session.sidebar_identity_epoch +%= 1;
    sidebar.rebuildSidebar(session) catch {};
    session.workspaceChanged(.topology);
    session.metal_dirty = true;
}

/// Keep dedicated views in an internal suffix. Group ranges, workspace insertion
/// and numeric shortcuts then see an uninterrupted ordinary workspace sequence.
/// Both parallel arrays retain their order and capacity; no allocation can fail.
pub fn enforceSuffix(session: *AppSession) bool {
    if (session.tabs.items.len == 0 or session.app_window.active_tab >= session.tabs.items.len or session.tabs.items.len != session.surface_ptrs.items.len) return false;
    const has_agent = for (session.tabs.items) |tab| {
        if (tab.agent_view != null) break true;
    } else false;
    if (!has_agent) return false;
    const selected = session.tabs.items[session.app_window.active_tab];
    var ordinary: usize = 0;
    var changed = false;
    for (0..session.tabs.items.len) |index| {
        if (session.tabs.items[index].agent_view != null) continue;
        if (ordinary != index) {
            if (!changed) {
                session.cancelPointerGesture();
                session.invalidatePositionalPendingClose();
            }
            const tab = session.tabs.orderedRemove(index);
            const surface = session.surface_ptrs.orderedRemove(index);
            session.tabs.insertAssumeCapacity(ordinary, tab);
            session.surface_ptrs.insertAssumeCapacity(ordinary, surface);
            changed = true;
        }
        ordinary += 1;
    }
    if (!changed) return false;
    session.app_window.tabs = session.surface_ptrs.items;
    for (session.tabs.items, 0..) |tab, index| if (tab == selected) {
        session.app_window.active_tab = index;
        break;
    };
    session.sidebar_identity_epoch +%= 1;
    sidebar.rebuildSidebar(session) catch {};
    return true;
}
