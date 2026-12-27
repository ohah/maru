//! Dedicated agent presentation uses existing terminal surfaces, but never treats
//! hiding their view as permission to end a provider process.
const std = @import("std");
const maru = @import("maru");
const root = @import("../app_session.zig");
const tabs = @import("tab.zig");
const sidebar = @import("sidebar.zig");
const panes = @import("pane.zig");
const service_view = @import("service_view.zig");
const AppSession = root.AppSession;
const Tab = root.Tab;
const Identity = maru.session.workspace.AgentView;

pub fn active(session: *const AppSession) ?Identity {
    if (session.tabs.items.len == 0 or session.app_window.active_tab >= session.tabs.items.len) return null;
    return session.tabs.items[session.app_window.active_tab].agent_view;
}

/// 보고 있는 것이 워크스페이스 목록에 서지 않는 화면(에이전트 전용 · 서비스)인가.
pub fn onApart(session: *const AppSession) bool {
    return shown(session) != null;
}

pub fn noteSelection(session: *AppSession, previous: ?*Tab, next: *Tab) void {
    if (previous) |tab| if (!tab.apart()) {
        session.agent_hub_return_workspace = tab;
    };
    if (!next.apart()) session.agent_hub_return_workspace = next;
}

/// 전용 화면에서 돌아갈 일반 워크스페이스: 직전에 보던 것, 없으면 `near` 앞쪽에서 가장 가까운 것, 그것도 없으면 뒤쪽.
/// 일반 워크스페이스가 하나도 없으면 null.
fn returnIndex(session: *const AppSession, near: usize) ?usize {
    // The pointer is compared only against live tabs, never dereferenced after close.
    if (session.agent_hub_return_workspace) |previous| {
        for (session.tabs.items, 0..) |tab, index| if (tab == previous and !tab.apart()) return index;
    }
    const split = @min(near + 1, session.tabs.items.len);
    var index = split;
    while (index > 0) {
        index -= 1;
        if (!session.tabs.items[index].apart()) return index;
    }
    for (session.tabs.items[split..], split..) |tab, later| if (!tab.apart()) return later;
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
///
/// 닫힌 것이 전용 화면이면 이웃이 일반 워크스페이스여도 직전에 보던 것으로 돌아간다 — 전용 화면은 목록 맨 뒤라 이웃은 늘 마지막 카드다.
pub fn settleAfterClose(session: *AppSession, closed_index: usize, was_apart: bool) void {
    if (!was_apart and !onApart(session)) return;
    const index = returnIndex(session, closed_index) orelse return;
    session.app_window.active_tab = index;
    noteSelection(session, null, session.tabs.items[index]);
    _ = @import("service_view.zig").settle(session);
    // 전용 화면을 보는 동안 창 크기가 바뀌었을 수 있다(resize 는 보이는 탭만 맞춘다 — `switchTab` 과 같은 보정).
    panes.resizeTabPanes(session, session.tabs.items[index]);
}

/// 보고 있는 전용 화면(에이전트 · 서비스). 닫기 직전에 불러 `leaveClosed` 와 짝을 이룬다 — 주소 비교에만 쓴다.
pub fn shown(session: *const AppSession) ?*const Tab {
    if (session.app_window.active_tab >= session.tabs.items.len) return null;
    const tab = session.tabs.items[session.app_window.active_tab];
    return if (tab.apart()) tab else null;
}

/// 사람이 전용 화면을 탭째 닫았는데 일반 워크스페이스가 하나도 없으면 숨기기처럼 새로 준비한다. 안 그러면 남은
/// 숨은 화면 중 하나에 서서, 닫을수록 다른 옛 대화가 튀어나온다. 터미널 하나만 닫혀 화면이 살아 있으면 그대로다.
pub fn leaveClosed(session: *AppSession, view: ?*const Tab) void {
    const closed = view orelse return;
    for (session.tabs.items) |tab| if (tab == closed) return;
    _ = hide(session) catch false;
}

pub fn hide(session: *AppSession) !bool {
    if (!onApart(session)) return false;
    if (returnIndex(session, 0)) |index| return tabs.switchTab(session, index);
    // A provider may be the last remaining surface. Prepare an ordinary workspace
    // first; a spawn failure keeps the agent visible and its process untouched.
    _ = try tabs.newTab(session);
    return true;
}

pub fn ordinaryIndex(session: *const AppSession, ordinal: usize) ?usize {
    var seen: usize = 0;
    for (session.tabs.items, 0..) |tab, index| {
        if (tab.apart()) continue;
        if (seen == ordinal) return index;
        seen += 1;
    }
    return null;
}

pub fn cycle(session: *AppSession, backwards: bool) void {
    const count = session.tabs.items.len;
    if (count == 0) return;
    var start = session.app_window.active_tab;
    if (onApart(session)) if (session.agent_hub_return_workspace) |previous| {
        for (session.tabs.items, 0..) |tab, index| if (tab == previous and !tab.apart()) {
            start = index;
            break;
        };
    };
    for (1..count + 1) |offset| {
        const index = if (backwards) (start + count - offset) % count else (start + offset) % count;
        if (!session.tabs.items[index].apart()) {
            _ = tabs.switchTab(session, index);
            return;
        }
    }
    _ = hide(session) catch false;
}

/// The hub creates exactly one terminal per dedicated view. A split, an
/// additional tab (including a background browser), or a detached user pane
/// makes the tree a workspace. Never guess which child of a legacy mixed tree
/// was the provider from the active selection.
pub fn dedicatedTerminal(tab: *Tab) ?*root.Term {
    if (tab.panes.items.len != 1 or tab.panes.items[0].terms.items.len != 1) return null;
    const term = tab.panes.items[0].terms.items[0];
    return if (term.kind == .terminal) term else null;
}

pub fn restore(tab: *Tab, saved: ?Identity) void {
    const view = saved orelse return;
    const term = dedicatedTerminal(tab) orelse return;
    if (term.agent_record) |record| if (!record.eql(view)) return;
    term.agent_record = view;
    if (!tab.pinned and !tab.local_pinned and tab.group_start == null) tab.agent_view = view;
}

/// A live runtime proof can identify an older provider whose snapshot predates
/// display labels. An explicit per-terminal label in a workspace means the user
/// already integrated the pane. Refocusing it must not strip pins or groups.
pub fn rebind(session: *AppSession, tab: *Tab, term: *root.Term, identity: Identity) void {
    const integrated = tab.agent_view == null and term.agent_record != null;
    term.agent_record = identity;
    if (integrated or dedicatedTerminal(tab) != term or tab.pinned or tab.local_pinned or
        tab.group_start != null or tab.custom_name != null or tabs.tabIsInGroup(session, tab)) return;
    if (tab.agent_view) |current| if (current.eql(identity)) return;
    session.cancelPointerGesture();
    session.invalidatePositionalPendingClose();
    if (session.agent_hub_return_workspace == tab) session.agent_hub_return_workspace = null;
    tab.agent_view = identity;
    tab.top_level = true;
    session.sidebar_identity_epoch +%= 1;
    sidebar.rebuildSidebar(session) catch {};
    session.workspaceChanged(.topology);
    session.metal_dirty = true;
}

/// Some append paths (editor, resume, file, adopted web view) publish through
/// focusTerm alone, including cases where IME admission refused the focus.
pub fn afterTermInsert(session: *AppSession) void {
    const tab = tabs.activeTab(session);
    if ((tab.agent_view != null and dedicatedTerminal(tab) == null) or (tab.service != null and !service_view.stays(session, tab)))
        session.workspaceChanged(.topology);
}

/// Keep dedicated views in an internal suffix. Group ranges, workspace insertion
/// and numeric shortcuts then see an uninterrupted ordinary workspace sequence.
/// Both parallel arrays retain their order and capacity; no allocation can fail.
pub fn enforceSuffix(session: *AppSession) bool {
    if (session.tabs.items.len == 0 or session.app_window.active_tab >= session.tabs.items.len or session.tabs.items.len != session.surface_ptrs.items.len) return false;
    const selected = session.tabs.items[session.app_window.active_tab];
    var ordinary: usize = 0;
    var changed = false;
    // Once exposed, keep the workspace even if its last user tab is closed.
    // A provider record follows its Term and never reclassifies the whole tree.
    for (session.tabs.items) |tab| {
        const agent_leaves = tab.agent_view != null and dedicatedTerminal(tab) == null;
        const service_leaves = tab.service != null and !service_view.stays(session, tab);
        if (!agent_leaves and !service_leaves) continue;
        if (!changed) {
            session.cancelPointerGesture();
            session.invalidatePositionalPendingClose();
        }
        if (agent_leaves) tab.agent_view = null;
        if (service_leaves) tab.service = null;
        if (tab == selected and !tab.apart()) session.agent_hub_return_workspace = tab;
        changed = true;
    }
    for (0..session.tabs.items.len) |index| {
        if (session.tabs.items[index].apart()) continue;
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
    panes.recomputeActivePaneRect(session);
    sidebar.rebuildSidebar(session) catch {};
    session.metal_dirty = true;
    return true;
}
