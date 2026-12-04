//! Metal adapter for the fixed Agents/Workspaces navigation. Geometry and action targets are
//! published by the shared UiNode component; native code only supplies live state and effects.
const std = @import("std");
const maru = @import("maru");
const root = @import("../app_session.zig");
const broker = @import("../control_agent_hub.zig");
const sidebar = @import("sidebar.zig");
const pane_ops = @import("pane.zig");
const AppSession = root.AppSession;
const c = maru.chrome.components.agent_hub;
const i18n = maru.i18n;

pub fn navHeight(session: *const AppSession) u32 {
    if (session.titlebar_strip_px == 0 or session.chrome_minimal) return 0;
    return session.chromeBarHeightPx();
}
fn epoch(session: *const AppSession) u64 {
    const values = [_]u64{ session.sidebar_width_px, session.backing_height_px, session.scale_milli, session.titlebar_strip_px, session.cell_width_px, session.cell_height_px, navHeight(session), @backingInt(i18n.lang()), @backingInt(session.agent_hub_view), broker.version(), session.agent_hub_scroll };
    return std.hash.Wyhash.hash(0, std.mem.asBytes(&values));
}
pub fn agents(session: *const AppSession) bool {
    return session.agent_hub_view == .agents;
}
pub fn isControl(session: *const AppSession, x: f64, y: f64) bool {
    if (session.sidebar_collapsed or session.chrome_minimal) return false;
    const frame = if (session.agent_hub_frame) |*f| f else return false;
    return frame.hit(x, y, epoch(session)) != null;
}
pub fn pointer(session: *AppSession, kind: i32, button: i32, x: f64, y: f64) bool {
    if (session.sidebar_collapsed or session.chrome_minimal or session.anyOverlayOpen() or !sidebar.inSidebar(session, x)) return false;
    const frame = if (session.agent_hub_frame) |*f| f else return false;
    const intent = frame.hit(x, y, epoch(session));
    // Reserve only published component actions and the Agents content region. Icon chrome
    // above the navigation remains with the existing sidebar header owner.
    if (intent == null and (!agents(session) or y < @as(f64, @floatFromInt(session.titlebar_strip_px)))) return false;
    if (kind != 1 or button != 0) return true;
    const action = intent orelse return true;
    if (session.sidebar_search_active) {
        sidebar.blurSidebarSearch(session); // Commits composition and preserves the query.
        if (session.sidebar_search_active) return true; // A rejected IME commit keeps its owner.
    }
    switch (action) {
        .agents => session.agent_hub_view = .agents,
        .workspaces => session.agent_hub_view = .workspaces,
        .start => |role| broker.start(session, role, broker.selectedProvider(role)) catch {
            session.showNoticeKey(.hub_start_failed);
        },
        .select_provider => |choice| broker.selectProvider(session, choice.role, choice.provider) catch {},
        .stop => |role| broker.stop(role),
        .open => |role| _ = broker.focus(role),
        .focus_surface => |id| _ = session.activateSurfaceById(id),
    }
    sidebar.rebuildSidebar(session) catch {};
    session.metal_dirty = true;
    return true;
}

pub fn scroll(session: *AppSession, lines: i32) bool {
    if (!agents(session)) return false;
    const frame = if (session.agent_hub_frame) |*f| f else return true;
    const next = @as(i64, session.agent_hub_scroll) - @as(i64, lines) * session.cell_height_px;
    session.agent_hub_scroll = @intCast(@max(0, @min(@as(i64, frame.max_scroll), next)));
    session.metal_dirty = true;
    return true;
}

pub fn collect(session: *AppSession, collected: *std.ArrayList(AppSession.CollectedPane)) void {
    if (session.sidebar_collapsed or session.chrome_minimal or session.sidebar_width_px == 0 or session.cell_width_px == 0 or session.cell_height_px == 0) {
        if (session.agent_hub_frame) |*frame| frame.invalidate();
        return;
    }
    if (session.agent_hub_frame == null) session.agent_hub_frame = c.Frame.init(session.allocator);
    const frame = &session.agent_hub_frame.?;
    var arena = std.heap.ArenaAllocator.init(session.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    publish: {
        if (!agents(session) and frame.epoch == epoch(session)) break :publish;
        var panes: std.ArrayList(c.Pane) = .empty;
        if (agents(session)) for (session.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
            const label = if (term.agent_hub_role) |role| i18n.t(if (role == .controller) .hub_controller else .hub_supervisor) else if (term.auto_title.items.len != 0) term.auto_title.items else tab.custom_name orelse i18n.t(.hub_pane);
            panes.append(a, .{ .surface = term.surface.id, .caption = label }) catch return;
        };
        var roles: [2]c.Agent = undefined;
        for ([_]maru.session.agent_hub.Role{ .controller, .supervisor }, 0..) |role, index| {
            const slot = broker.state().slot(role);
            const armed = role == .supervisor and broker.supervisorArmed();
            const detail = i18n.t(if (armed and slot.phase != .live) .hub_waiting else switch (slot.phase) {
                .stopped => .hub_stopped,
                .starting, .live => .hub_running,
                .failed => .hub_failed,
            });
            roles[index] = .{
                .provider = broker.selectedProvider(role),
                .title = i18n.t(if (role == .controller) .hub_controller else .hub_supervisor),
                .detail = std.fmt.allocPrint(a, "{s} · {s}", .{ broker.selectedProvider(role).label(), detail }) catch return,
                .can_start = broker.ownsWindow(session) and !armed and slot.phase != .live and slot.phase != .starting,
                .can_open = broker.canOpen(session, role),
                .can_stop = broker.ownsWindow(session) and (armed or slot.binding != null),
            };
        }
        const summary = std.fmt.allocPrint(a, "{s}: {d}", .{ i18n.t(.hub_tasks), broker.state().tasks.items.len }) catch return;
        const height = session.backing_height_px -| @import("status_bar.zig").statusBarHeightPx(session);
        frame.rebuild(.{
            .width = @floatFromInt(session.sidebar_width_px),
            .height = @floatFromInt(height),
            .top = session.titlebar_strip_px,
            .nav_height = navHeight(session),
            .row_height = @max(session.cell_height_px, navHeight(session)),
            .view = session.agent_hub_view,
            .epoch = epoch(session),
            .labels = .{ .agents = i18n.t(.hub_agents), .workspaces = i18n.t(.hub_workspaces), .start = i18n.t(.hub_start), .open = i18n.t(.hub_open), .stop = i18n.t(.hub_stop), .panes = i18n.t(.hub_panes) },
            .agents = roles,
            .task_summary = summary,
            .panes = panes.items,
            .scroll_offset = session.agent_hub_scroll,
        }) catch return;
    }
    const tk = session.buildChromeTokens();
    const height = session.backing_height_px -| @import("status_bar.zig").statusBarHeightPx(session);
    const draws = frame.view(a, .{}, &tk) catch return;
    // Sidebar chrome must sit above its opaque strip and below its glyphs.
    root.chrome_draw_lowering.appendBackgroundQuads(session.allocator, &.{draws}, &tk, 0, 0, &session.gpu_quads, root.metal_frame.quad_layer.header);
    const cols: u16 = @intCast(@min(session.sidebar_width_px / session.cell_width_px, std.math.maxInt(u16)));
    const rows: u16 = @intCast(@min(height / session.cell_height_px, std.math.maxInt(u16)));
    const fingerprint = root.chrome_draw_lowering.richTextFingerprint(draws.ops, &tk, session.cell_width_px, session.cell_height_px, cols, rows, 0) ^ session.scale_milli;
    if (!root.MeasuredTextCache.hit(session.agent_hub_text_cache, fingerprint)) {
        var request = root.chrome_system_text.prepareRequest(session.allocator, fingerprint, draws.ops, &tk, session.cell_width_px, .{ .family = session.appearance.font.family, .fallback = session.appearance.font.fallback }) catch return;
        defer request.deinit(session.allocator);
        var shaped = root.chrome_system_text.shapeRequest(session.allocator, &request, session.scale_milli) catch return;
        defer shaped.deinit(session.allocator);
        const artifact = root.chrome_system_text.resolveArtifact(session.allocator, &session.renderer_state.font_registry, shaped) catch return;
        root.MeasuredTextCache.store(&session.agent_hub_text_cache, session.allocator, fingerprint, artifact, 0);
    }
    if (session.agent_hub_text_cache) |*cache| {
        const dl = root.chrome_system_text.emptyDrawList(session.allocator, cache.records.len) catch return;
        session.collectMeasuredTextFromCache(collected, dl, cache, pane_ops.paneFrameBuilder(session), .{ .x = 0, .y = 0, .w = session.sidebar_width_px, .h = height }, .{ .sidebar_search = .{
            .origin_x = 0,
            .origin_y = 0,
            .colors = .{ .default_fg = session.appearance.theme.foreground },
        } });
    }
}
