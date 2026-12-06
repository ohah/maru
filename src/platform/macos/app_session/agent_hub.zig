//! Metal adapter for the agent controls embedded above the workspace list. Geometry and action targets are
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

fn rowHeight(session: *const AppSession) u32 {
    return @max(maru.chrome.ui.typography.lineHeightPx(.control, session.scale_milli), session.chromeBarHeightPx() / 2);
}
pub fn navHeight(session: *const AppSession) u32 {
    if (session.titlebar_strip_px == 0 or session.chrome_minimal) return 0;
    const row = rowHeight(session);
    const available = session.backing_height_px -| session.titlebar_strip_px -| session.chromeBarHeightPx() -| @import("status_bar.zig").statusBarHeightPx(session);
    const rows: u32 = if (session.agent_hub_advanced or session.agent_hub_task_view or session.agent_hub_model_role != null) 10 else if (@import("agent_view.zig").active(session) != null) 9 else 8;
    return @min(session.chromeBarHeightPx() +| row *| rows, available / 2);
}
fn epoch(session: *const AppSession) u64 {
    const values = [_]u64{ session.sidebar_width_px, session.backing_height_px, session.scale_milli, session.titlebar_strip_px, session.cell_width_px, session.cell_height_px, navHeight(session), @backingInt(i18n.lang()), @backingInt(session.agent_hub_view), broker.version(session), session.agent_hub_scroll, @intFromBool(session.agent_hub_task_view), session.agent_hub_task_selected orelse 0, session.agent_hub_history_before orelse 0, @intFromBool(session.agent_hub_advanced), @intFromBool(session.agent_hub_records), if (@import("agent_view.zig").active(session) != null) pane_ops.activePane(@constCast(session)).activeTerm().surface.id else 0, if (session.agent_hub_model_role) |r| @as(u64, @backingInt(r)) + 1 else 0 };
    return std.hash.Wyhash.hash(0, std.mem.asBytes(&values));
}
pub fn agents(session: *const AppSession) bool {
    _ = session;
    return false; // Agent controls and the existing workspace list are simultaneously visible.
}
pub fn isRegion(session: *const AppSession, x: f64, y: f64) bool {
    if (session.sidebar_collapsed or session.chrome_minimal) return false;
    const frame = if (session.agent_hub_frame) |*f| f else return false;
    return frame.containsContent(x, y, epoch(session));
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
    if (intent == null and !isRegion(session, x, y)) return false;
    if (kind != 1 or button != 0) return true;
    const action = intent orelse return true;
    if (session.sidebar_search_active) {
        sidebar.blurSidebarSearch(session); // Commits composition and preserves the query.
        if (session.sidebar_search_active) return true; // A rejected IME commit keeps its owner.
    }
    switch (action) {
        .hide => _ = @import("agent_view.zig").hide(session) catch false,
        .advanced => |visible| {
            session.agent_hub_advanced = visible;
            session.agent_hub_records = false;
            session.agent_hub_task_view = false;
            session.agent_hub_model_role = null;
            session.agent_hub_scroll = 0;
        },
        .records => |visible| {
            session.agent_hub_records = visible;
            session.agent_hub_advanced = false;
            session.agent_hub_task_view = true;
            session.agent_hub_task_selected = null;
            session.agent_hub_model_role = null;
            session.agent_hub_scroll = 0;
        },
        .select_hub => |id| broker.selectHub(session, &id) catch {},
        .new_hub => _ = broker.createHub(session) catch {
            session.showNoticeKey(.hub_storage_error);
        },
        .concurrency => |value| broker.configureConcurrency(session, value) catch session.showNoticeKey(.hub_task_unavailable),
        .priority => |value| broker.setPriority(session, value.id, value.value) catch session.showNoticeKey(.hub_task_unavailable),
        .reorder => |value| broker.reorder(session, value.id, value.before) catch session.showNoticeKey(.hub_task_unavailable),
        .agents => session.agent_hub_view = .agents,
        .workspaces => session.agent_hub_view = .workspaces,
        .tasks => |visible| {
            session.agent_hub_advanced = false;
            session.agent_hub_records = false;
            session.agent_hub_task_view = visible;
            if (!visible and broker.canOpen(session, .controller)) _ = broker.focus(session, .controller);
            session.agent_hub_task_selected = null;
            session.agent_hub_history_before = null;
            session.agent_hub_model_role = null;
            session.agent_hub_scroll = 0;
        },
        .task => |id| {
            session.agent_hub_task_selected = id;
            session.agent_hub_scroll = 0;
        },
        .history => |before| {
            session.agent_hub_history_before = before;
            session.agent_hub_scroll = 0;
        },
        .cancel_task => |id| broker.userTaskAction(session, "hub.cancel", id) catch session.showNoticeKey(.hub_task_unavailable),
        .retry_task => |id| broker.userTaskAction(session, "hub.retry", id) catch session.showNoticeKey(.hub_task_unavailable),
        .archive_task => |id| broker.userTaskAction(session, "hub.forget", id) catch session.showNoticeKey(.hub_task_unavailable),
        .save => broker.userTaskAction(session, "hub.save", null) catch session.showNoticeKey(.hub_storage_error),
        .models => |role| {
            session.agent_hub_task_view = false;
            if (role) |r| broker.modelChoices(session, r, &session.agent_hub_models) catch return true;
            session.agent_hub_model_role = role;
            session.agent_hub_scroll = 0;
        },
        .select_model => |choice| {
            broker.selectModel(session, choice.role, choice.model.slice()) catch return true;
            session.agent_hub_model_role = null;
            session.agent_hub_scroll = 0;
        },
        .start => |role| broker.start(session, role, broker.selectedProvider(session, role)) catch {
            session.showNoticeKey(.hub_start_failed);
        },
        .select_provider => |choice| broker.selectProvider(session, choice.role, choice.provider) catch {},
        .stop => |role| broker.stop(session, role),
        .open => |role| _ = broker.focus(session, role),
        .focus_surface => |id| _ = session.activateSurfaceById(id),
    }
    sidebar.rebuildSidebar(session) catch {};
    session.metal_dirty = true;
    return true;
}

pub fn scroll(session: *AppSession, lines: i32, y: f64) bool {
    if (!isRegion(session, 0, y)) return false;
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
        if (frame.epoch == epoch(session)) break :publish;
        var panes: std.ArrayList(c.Pane) = .empty;
        const selected_hub = broker.identity(session) catch "";
        const visible_view = @import("agent_view.zig").active(session);
        if (session.agent_hub_records) for (session.tabs.items) |tab| {
            const view = tab.agent_view orelse continue;
            if (!std.mem.eql(u8, &view.hub, selected_hub)) continue;
            for (tab.panes.items) |pane| for (pane.terms.items) |term| {
                const title = root.termLabel(term);
                const caption = std.fmt.allocPrint(a, "{s} · {s}", .{ i18n.t(if (view.role == .controller) .hub_conversation else .hub_records), title }) catch return;
                panes.append(a, .{ .surface = term.surface.id, .caption = caption }) catch return;
            };
        };
        var roles: [2]c.Agent = undefined;
        for ([_]maru.session.agent_hub.Role{ .controller, .supervisor }, 0..) |role, index| {
            const slot = broker.state(session).slot(role);
            const armed = role == .supervisor and broker.supervisorArmed(session);
            const workers_running = role == .supervisor and broker.state(session).startedCount() != 0;
            const detail = i18n.t(if (workers_running) .hub_running else if (broker.recovering(session) or (armed and slot.phase != .live)) .hub_waiting else switch (slot.phase) {
                .stopped => .hub_stopped,
                .starting => .hub_running,
                .live => if (role == .controller) .hub_connected else .hub_running,
                .failed => .hub_failed,
            });
            roles[index] = .{
                .model_label = if (slot.selectedModel().len == 0) i18n.t(.hub_model_default_short) else slot.selectedModel(),
                .state = detail,
                .visible = if (visible_view) |view| view.role == role and std.mem.eql(u8, &view.hub, selected_hub) else false,
                .busy = workers_running or slot.phase == .live or slot.phase == .starting,
                .provider = broker.selectedProvider(session, role),
                .title = i18n.t(if (role == .controller) .hub_controller else .hub_supervisor),
                .detail = std.fmt.allocPrint(a, "{s} · {s}", .{ i18n.t(.hub_model), if (slot.selectedModel().len == 0) i18n.t(.hub_model_default) else slot.selectedModel() }) catch return,
                .can_start = broker.canSelectProvider(session, role),
                .can_open = broker.canOpen(session, role),
                .can_stop = broker.ownsWindow(session) and (armed or workers_running or slot.binding != null),
            };
        }
        var counts: maru.session.agent_hub.presentation.Counts = .{};
        const hub = broker.state(session);
        for (hub.tasks.items) |task| counts.observe(task.status, hub.isActive(task.id));
        const summary = if (broker.storageError(session) != null) i18n.t(.hub_storage_error) else std.fmt.allocPrint(a, "{s} {d} · {s} {d}", .{ i18n.t(.hub_running), counts.running, i18n.t(.hub_waiting), counts.queued }) catch return;
        var tasks: broker.UiTasks = .{};
        var detail_view: ?c.TaskDetail = null;
        if (session.agent_hub_task_view) {
            tasks = broker.tasksForView(session, a, session.agent_hub_history_before, session.agent_hub_task_selected) catch .{ .unreadable = true };
            const text = if (tasks.selected) |task| tryText(a, task) orelse return else if (tasks.unreadable) i18n.t(.hub_task_unavailable) else "";
            if (session.agent_hub_task_selected != null) {
                const area = maru.chrome.components.text_area;
                var capacity: usize = 128;
                while (true) : (capacity *= 2) {
                    const lines = a.alloc(area.VisualLine, capacity) catch return;
                    const wrapped = area.wrap(text, detailColumns(session), true, lines);
                    if (!wrapped.truncated) {
                        detail_view = .{ .text = text, .lines = wrapped.lines };
                        break;
                    }
                }
            }
        }
        const height = sidebar.sidebarHeaderHeightPx(session);
        frame.rebuild(.{
            .view_visible = visible_view != null,
            .advanced_view = session.agent_hub_advanced,
            .records_view = session.agent_hub_records,
            .scale_milli = session.scale_milli,
            .hubs = broker.hubsForView(session, a) catch return,
            .concurrency = broker.state(session).concurrency,
            .max_concurrency = maru.session.agent_hub.max_workers,
            .width = @floatFromInt(session.sidebar_width_px),
            .height = @floatFromInt(height),
            .top = sidebar.sidebarSearchBandTopPx(session) +| session.chromeBarHeightPx(),
            .nav_height = session.chromeBarHeightPx(),
            .row_height = rowHeight(session),
            .view = .agents,
            .embedded = true,
            .model_role = session.agent_hub_model_role,
            .model_options = session.agent_hub_models.items,
            .task_view = session.agent_hub_task_view,
            .tasks = tasks.items,
            .selected_task = session.agent_hub_task_selected,
            .detail = detail_view,
            .history_next = tasks.next,
            .storage_error = broker.storageError(session) != null,
            .notice = if (tasks.unreadable) i18n.t(.hub_task_unavailable) else if (broker.storageError(session) != null) i18n.t(.hub_storage_error) else "",
            .epoch = epoch(session),
            .labels = .{ .advanced = i18n.t(.hub_advanced), .conversation = i18n.t(.hub_conversation), .hide = i18n.t(.hub_hide), .records = i18n.t(.hub_records), .empty_records = i18n.t(.hub_empty_records), .enable_execution = i18n.t(.hub_enable_execution), .disable_execution = i18n.t(.hub_disable_execution), .new_hub = i18n.t(.hub_new), .concurrency = i18n.t(.hub_concurrency), .priority = i18n.t(.hub_priority), .earlier = i18n.t(.hub_earlier), .later = i18n.t(.hub_later), .tasks = i18n.t(.hub_tasks), .cancel = i18n.t(.hub_cancel), .retry = i18n.t(.hub_retry), .archive = i18n.t(.hub_archive), .more = i18n.t(.hub_history_more), .save = i18n.t(.hub_save_retry), .model = i18n.t(.hub_model), .default_model = i18n.t(.hub_model_default), .back = i18n.t(.hub_back), .agents = i18n.t(.hub_agents), .workspaces = i18n.t(.hub_workspaces), .start = i18n.t(.hub_start), .open = i18n.t(.hub_open), .stop = i18n.t(.hub_stop), .panes = i18n.t(.hub_panes) },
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

fn tryText(a: std.mem.Allocator, task: *const maru.session.agent_hub.Task) ?[]const u8 {
    return std.fmt.allocPrint(a, "{s}\n{s}\n\n{s}\n{s}", .{ i18n.t(.hub_prompt), task.prompt, i18n.t(.hub_result), task.result orelse "" }) catch null;
}
fn detailColumns(session: *const AppSession) u16 {
    // TextArea and paint both use the fixed 13pt control role. The native fractional
    // face advance avoids tying wrapping to the user's terminal font size.
    const point_size = session.appearance.font.size;
    const advance = if (point_size > 0 and session.glyph_advance_milli_px != 0)
        @as(f64, @floatFromInt(session.glyph_advance_milli_px)) / 1000.0 / point_size * maru.chrome.ui.typography.token(.control).point_size
    else
        @as(f64, @floatFromInt(@max(session.cell_width_px, 1)));
    return @intFromFloat(@min(@as(f64, @floatFromInt(std.math.maxInt(u16))), @max(1, @floor(@as(f64, @floatFromInt(session.sidebar_width_px -| 16)) / @max(advance, 1)))));
}

/// Snapshot the same publication consumed by pointer dispatch. Coordinates are
/// content points, matching app.click/app.scroll, rather than backing pixels.
pub fn controls(session: *AppSession, allocator: std.mem.Allocator) !std.json.Value {
    const ops = @import("../control_automation.zig");
    const frame = if (session.agent_hub_frame) |*value| value else return error.ViewPending;
    if (frame.epoch != epoch(session)) return error.ViewPending;
    const scale: f64 = 1000.0 / @as(f64, @floatFromInt(@max(session.scale_milli, 1)));
    var items: std.array_list.Managed(std.json.Value) = .init(allocator);
    if (!session.sidebar_collapsed and !session.chrome_minimal) for (frame.actions) |action| {
        const entry = for (frame.tree.entries) |candidate| {
            if (candidate.action != null and candidate.action.?.id == action.id) break candidate;
        } else continue;
        const rect = maru.chrome.ui.layout.intersectRect(entry.rect, entry.effective_clip orelse entry.rect);
        if (rect.width <= 0 or rect.height <= 0) continue;
        var role: ?[]const u8 = null;
        var provider: ?[]const u8 = null;
        var model_value: ?[]const u8 = null;
        var task: ?u64 = null;
        var visible: ?bool = null;
        var surface: ?u64 = null;
        switch (action.intent) {
            .start, .stop, .open => |value| role = @tagName(value),
            .models => |value| if (value) |named| {
                role = @tagName(named);
            },
            .select_model => |value| {
                role = @tagName(value.role);
                model_value = try allocator.dupe(u8, value.model.slice());
            },
            .select_provider => |value| {
                role = @tagName(value.role);
                provider = @tagName(value.provider);
            },
            .focus_surface => |value| surface = value,
            .task => |value| task = value,
            .cancel_task, .retry_task, .archive_task => |value| task = value,
            .priority => |value| task = value.id,
            .reorder => |value| task = value.id,
            .tasks, .advanced, .records => |value| visible = value,
            else => {},
        }
        try items.append(try ops.json(allocator, .{
            .control = try std.fmt.allocPrint(allocator, "{x}", .{action.id}),
            .intent = @tagName(action.intent),
            .label = if (entry.semantics) |sem| sem.label else "",
            .enabled = entry.action.?.enabled,
            .role = role,
            .provider = provider,
            .model = model_value,
            .task = task,
            .visible = visible,
            .surface = surface,
            .x = (@as(f64, rect.x) + @as(f64, rect.width) / 2) * scale,
            .y = (@as(f64, rect.y) + @as(f64, rect.height) / 2) * scale,
            .width = @as(f64, rect.width) * scale,
            .height = @as(f64, rect.height) * scale,
        }));
    };
    const top = sidebar.sidebarSearchBandTopPx(session) +| session.chromeBarHeightPx();
    const bottom = sidebar.sidebarHeaderHeightPx(session) -| rowHeight(session);
    return ops.json(allocator, .{ .epoch = try std.fmt.allocPrint(allocator, "{x}", .{frame.epoch.?}), .controls = items.items, .scroll = .{
        .x = @as(f64, @floatFromInt(session.sidebar_width_px)) * scale / 2,
        .y = @as(f64, @floatFromInt(top + (bottom -| top) / 2)) * scale,
        .offset = frame.scroll_offset,
        .max = frame.max_scroll,
    } });
}
