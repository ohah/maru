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

pub fn hide(session: *AppSession) !bool {
    if (active(session) == null) return false;
    // The pointer is compared only against live tabs, never dereferenced after close.
    if (session.agent_hub_return_workspace) |previous| {
        for (session.tabs.items, 0..) |tab, index| {
            if (tab == previous and tab.agent_view == null) return tabs.switchTab(session, index);
        }
    }
    for (session.tabs.items, 0..) |tab, index| {
        if (tab.agent_view == null) return tabs.switchTab(session, index);
    }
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
    if (session.tabs.items[session.app_window.active_tab] == tab) {
        panes.resizeTabPanes(session, tab);
        panes.recomputeActivePaneRect(session);
    }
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
