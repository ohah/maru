//! Main-thread automation adapter. Native operations reuse the same product owners as GUI commands.
//! Authorization happens before this module is called; a parsed client selector is never authority.
const std = @import("std");
const maru = @import("maru");
const app_session = @import("app_session.zig");
const AppSession = app_session.AppSession;
const pane_ops = @import("app_session/pane.zig");
const term_ops = @import("app_session/term.zig");
const tab_ops = @import("app_session/tab.zig");
const input_ops = @import("app_session/input.zig");
const command_catalog = @import("command_catalog.zig");
const settings = @import("control_settings.zig");
const registry = maru.session.control_automation;
const keys = maru.session.control_keys;
const text_capture = maru.session.control_text;

pub const Ref = extern struct {
    app_session: ?*AppSession,
    window_id: u64,
    window_kind: u32,
    reserved: u32 = 0,
};
pub const Result = union(enum) {
    value: std.json.Value,
    capture: text_capture.Capture,
    output: @import("control_output_stream.zig").Source,
    /// A validated operation whose actual owner is AppKit. The host must complete it explicitly.
    host,
};

pub fn execute(a: std.mem.Allocator, refs: []const Ref, spec: *const registry.Spec, params: std.json.Value) !Result {
    try registry.validate(spec, params);
    const p = params.object;
    const method = spec.wire;
    if (std.mem.startsWith(u8, method, "settings.")) {
        const session = for (refs) |ref| {
            if (ref.app_session) |s| break s;
        } else return error.TargetClosed;
        if (is(method, "settings.schema")) return .{ .value = try settings.fields(a, session.loaded_config.config) };
        if (is(method, "settings.get")) return .{ .value = try settings.read(a, session, if (p.get("key")) |v| v.string else null) };
        // Saving reloads every window. Guard every owner, including inactive windows,
        // before staging a global write so an in-progress settings edit is preserved.
        for (refs) |ref| {
            const owner = ref.app_session orelse continue;
            if (owner.anyOverlayOpen() or @import("app_session/settings.zig").takeConfigDirty(owner)) return error.OverlayBusy;
        }
        _ = try settings.stage(a, session, method, params); // Validate without changing memory, files or app state.
        return .host;
    }
    if (std.mem.startsWith(u8, method, "window") or is(method, "app.sendKeys") or is(method, "app.type") or
        is(method, "app.click") or is(method, "app.scroll") or is(method, "workspace.move") or is(method, "session.resize")) return .host;

    if (is(method, "app.actions")) {
        var entries: std.array_list.Managed(std.json.Value) = .init(a);
        for (command_catalog.entries) |entry| try entries.append(try json(a, .{ .action = entry.key, .title = entry.title }));
        return .{ .value = .{ .array = entries } };
    }
    if (is(method, "panes.list") or is(method, "workspaces.list") or is(method, "app.state")) {
        var entries: std.array_list.Managed(std.json.Value) = .init(a);
        for (refs) |ref| {
            if (p.get("window")) |value| if (ref.window_id != integer(value)) continue;
            const session = ref.app_session orelse continue;
            for (session.tabs.items, 0..) |tab, ti| {
                if (is(method, "workspaces.list")) {
                    try entries.append(try json(a, .{ .window = ref.window_id, .index = ti, .name = tab.custom_name, .active = session.app_window.active_tab == ti, .category = if (tab.agent_view != null) "agent" else if (tab.service != null) "service" else "workspace" }));
                    continue;
                }
                for (tab.panes.items, 0..) |pane, pi| {
                    var surfaces: std.array_list.Managed(std.json.Value) = .init(a);
                    for (pane.terms.items) |term| try surfaces.append(try json(a, .{ .id = term.surface.id, .kind = @tagName(term.kind), .active = pane.activeTerm() == term }));
                    try entries.append(try json(a, .{
                        .window = ref.window_id,
                        .workspace = ti,
                        .pane = pi,
                        .active = session.app_window.active_tab == ti and tab.active_pane == pi,
                        .surface = pane.activeTerm().surface.id,
                        .surfaces = surfaces.items,
                        .overlay_open = session.anyOverlayOpen(),
                        .input_focus = @tagName(session.inputFocus()),
                    }));
                }
            }
        }
        return .{ .value = .{ .array = entries } };
    }
    if (std.mem.startsWith(u8, method, "workspace.") or is(method, "app.action") or is(method, "app.openFile")) {
        const ref = findWindow(refs, integer(p.get("window").?)) orelse return error.TargetClosed;
        const session = ref.app_session.?;
        if (session.anyOverlayOpen()) return error.OverlayBusy;
        if (is(method, "app.action")) {
            if (!session.runAction(p.get("action").?.string)) return error.UnknownAction;
            return .{ .value = try json(a, .{ .status = "dispatched", .window = ref.window_id }) };
        }
        if (is(method, "app.openFile")) {
            const path = p.get("path").?.string;
            if (!std.fs.path.isAbsolute(path)) return error.InvalidPath;
            // The low-level pane opener attaches a view without inventing a caret. Use the
            // explicit-file product entrypoint, which initializes a fresh insertion point and
            // preserves an existing caret when reopening the same document.
            try @import("app_session/editor/mod.zig").navigateUserFile(session, .{
                .path = try a.dupe(u8, path),
                .raw_len = path.len,
            });
            return .{ .value = try json(a, .{ .status = "applied", .id = pane_ops.activePane(session).activeTerm().surface.id }) };
        }
        if (is(method, "workspace.new")) {
            const tab = try tab_ops.newTab(session);
            return .{ .value = try json(a, .{ .status = "applied", .window = ref.window_id, .id = tab.activePane().activeTerm().surface.id }) };
        }
        const index: usize = @intCast(integer(p.get("index").?));
        if (index >= session.tabs.items.len) return error.TargetClosed;
        if (is(method, "workspace.focus")) {
            if (!tab_ops.switchTab(session, index)) return error.OperationFailed;
            return .host; // Window activation is completed by AppKit, not inferred from Zig focus.
        }
        if (is(method, "workspace.rename")) {
            const owned = try session.allocator.dupe(u8, p.get("name").?.string);
            const tab = session.tabs.items[index];
            if (tab.custom_name) |old| session.allocator.free(old);
            tab.custom_name = owned;
            @import("app_session/sidebar.zig").rebuildSidebar(session) catch {};
            session.workspaceChanged(.naming);
            session.metal_dirty = true;
            return .{ .value = try json(a, .{ .status = "applied" }) };
        }
        if (is(method, "workspace.close")) {
            try session.requestAutomationClose(.{ .tab_index = index });
            return .{ .value = try json(a, .{ .status = "closing" }) };
        }
    }

    if (spec.target != null and is(spec.target.?, "id")) {
        const target = integer(p.get("id").?);
        const ref = findSurface(refs, target) orelse return error.TargetClosed;
        const session = ref.app_session.?;
        const location = term_ops.findTermWhere(session, target, matchesSurface) orelse return error.TargetClosed;
        const term = location.pane.terms.items[location.term_index];
        if (is(method, "session.subscribeOutput") or is(method, "session.readOutput")) {
            if (term.kind != .terminal or !term.rt.live_initialized or term.rt.ended_placeholder) return error.NotTerminal;
            if (term.surface.remote != null) {
                const remote = if (app_session.app_remote_backend) |*value| value else return error.TargetClosed;
                const runtime = remote.runtimeIdFor(term.rt.handle) orelse return error.TargetClosed;
                return .{ .output = .{ .remote = .{ .host = remote.runtimeHostId(term.rt.handle) orelse return error.TargetClosed, .runtime = try std.fmt.parseInt(u128, &runtime, 16) } } };
            }
            return .{ .output = .{ .local = try session.backendFor(term).openOutput(term.rt.handle) } };
        }
        if (is(method, "session.capture")) {
            if (term.kind != .terminal) return error.NotTerminal;
            return .{ .capture = try session.backendFor(term).captureText(term.rt.handle, a, .{
                .scrollback = if (p.get("scrollback")) |v| v.bool else false,
                .max_rows = if (p.get("lines")) |v| @intCast(integer(v)) else 100000,
            }) };
        }
        if (is(method, "session.sendText") or is(method, "session.sendKeys")) {
            if (term.kind != .terminal or !term.rt.live_initialized or term.rt.ended_placeholder) return error.NotTerminal;
            var bytes: std.ArrayList(u8) = .empty;
            if (is(method, "session.sendText")) {
                try bytes.appendSlice(a, p.get("text").?.string);
            } else {
                // Validate every key before encoding or admitting any byte. A bad last key never
                // leaves a partial command in the shell, and the target's modes remain authoritative.
                var events: std.ArrayList(maru.terminal.KeyEvent) = .empty;
                for (p.get("keys").?.array.items) |key| try events.append(a, try keys.parse(key.string));
                var observation: maru.app.term_runtime_backend.RuntimeObservation = .{};
                defer observation.deinit(a);
                try session.backendFor(term).readObservation(term.rt.handle, a, &observation, false);
                if (observation.availability == .unavailable) return error.TargetUnavailable;
                const options: maru.terminal.input.EncodeOptions = .{
                    .application_cursor_keys = observation.app_cursor_keys,
                    .application_keypad = observation.app_keypad,
                    .kitty_flags = observation.kitty_flags,
                    .option_as_meta = true,
                };
                for (events.items) |event| {
                    var buf: [maru.terminal.input.encoded_key_buffer_len]u8 = undefined;
                    try bytes.appendSlice(a, try maru.terminal.input.encodeKey(event, &buf, options));
                }
            }
            if (!session.enqueueInputBytes(target, bytes.items, false)) return error.InputRejected;
            @import("app_session/task_chief.zig").noteTyped(session, target, bytes.items);
            return .{ .value = try json(a, .{ .status = "queued", .id = target, .bytes = bytes.items.len }) };
        }
        if (session.anyOverlayOpen()) return error.OverlayBusy;
        if (is(method, "session.close") or is(method, "pane.close")) {
            const previous = pane_ops.activePane(session).activeTerm().surface.id;
            const whole_pane = is(method, "pane.close");
            if (previous != target and term.kind == .terminal and (!whole_pane or location.pane.terms.items.len == 1)) {
                // A terminal can be removed by identity without changing focus or committing IME.
                try session.requestAutomationTerminalClose(location);
            } else {
                // Editor/browser and multi-term guards resolve the selected native scope.
                const return_to = session.agent_hub_return_workspace;
                if (!session.activateSurfaceById(target)) return error.TargetClosed;
                defer if (!session.ended_seen and previous != target and session.activateSurfaceById(previous)) {
                    if (@import("app_session/agent_view.zig").onApart(session)) {
                        session.agent_hub_return_workspace = for (session.tabs.items) |tab| {
                            if (tab == return_to and !tab.apart()) break tab;
                        } else null;
                    }
                };
                try session.requestAutomationClose(if (whole_pane) .pane_or_tab else .term_or_pane);
            }
            return .{ .value = try json(a, .{ .status = if (term_ops.findTermWhere(session, target, matchesSurface) == null) "closed" else "closing", .id = target }) };
        }
        if (!session.activateSurfaceById(target)) return error.TargetClosed;
        if (is(method, "session.focus") or is(method, "pane.focus")) return .host;
        // A focus of the already active surface is a no-op. Admission must still
        // precede the first mutation or the reply could identify the old terminal.
        if ((is(method, "pane.split") or is(method, "session.spawn") or is(method, "pane.move")) and
            !session.tryCommitComposition()) return error.FocusRejected;
        if (is(method, "pane.split")) {
            try pane_ops.splitActivePane(session, if (is(p.get("direction").?.string, "horizontal")) .horizontal else .vertical);
            return .{ .value = try json(a, .{ .status = "applied", .id = pane_ops.activePane(session).activeTerm().surface.id }) };
        }
        if (is(method, "pane.resize")) {
            const tab = session.tabs.items[location.tab_index];
            const split = parentSplit(tab.tree, location.pane) orelse return error.NoParentSplit;
            split.ratio = @floatCast(number(p.get("ratio").?));
            pane_ops.resizeTabPanes(session, tab);
            pane_ops.recomputeActivePaneRect(session);
            session.workspaceChanged(.topology);
            session.metal_dirty = true;
            return .{ .value = try json(a, .{ .status = "applied" }) };
        }
        if (is(method, "pane.move")) {
            const index: usize = @intCast(integer(p.get("workspace").?));
            if (index >= session.tabs.items.len) return error.TargetClosed;
            const destination = session.tabs.items[index];
            if (index != location.tab_index) pane_ops.mergePaneIntoWorkspace(session, location.pane, index);
            const landed = term_ops.findTermWhere(session, target, matchesSurface) orelse return error.OperationFailed;
            if (session.tabs.items[landed.tab_index] != destination) return error.OperationFailed;
            return .{ .value = try json(a, .{ .status = "applied", .workspace = landed.tab_index, .id = target }) };
        }
        if (is(method, "session.spawn")) {
            const kind = if (p.get("kind")) |v| v.string else "terminal";
            if (is(kind, "terminal")) try pane_ops.newTermInActivePane(session) else if (is(kind, "browser"))
                try pane_ops.newWebTermInActivePane(session, .browser)
            else {
                if (session.tabsBlocked()) return error.OperationFailed;
                _ = try @import("app_session/editor/mod.zig").openUntitledInActivePane(session);
                if (pane_ops.activePane(session).activeTerm() == term) return error.OperationFailed;
            }
            return .{ .value = try json(a, .{ .status = "applied", .id = pane_ops.activePane(session).activeTerm().surface.id }) };
        }
    }
    return error.UnimplementedMethod;
}

fn parentSplit(node: app_session.PaneTree.Node, pane: *app_session.Pane) ?*app_session.PaneTree.Split {
    return switch (node) {
        .leaf => null,
        .split => |split| if ((split.a == .leaf and split.a.leaf == pane) or (split.b == .leaf and split.b.leaf == pane)) split else parentSplit(split.a, pane) orelse parentSplit(split.b, pane),
    };
}

pub fn findWindow(refs: []const Ref, id: u64) ?Ref {
    for (refs) |ref| if (ref.window_id == id and ref.app_session != null) return ref;
    return null;
}

/// Resize the owning window so layout, viewport publication and PTY ioctl stay with their
/// existing owners. Directly resizing a backend here would be undone by the next layout tick.
pub fn resizeGeometry(a: std.mem.Allocator, refs: []const Ref, params: std.json.Value) !std.json.Value {
    const id = integer(params.object.get("id").?);
    const ref = findSurface(refs, id) orelse return error.TargetClosed;
    const session = ref.app_session.?;
    const location = term_ops.findTermWhere(session, id, matchesSurface) orelse return error.TargetClosed;
    if (session.cell_width_px == 0 or session.cell_height_px == 0) return error.GeometryUnavailable;
    const root = session.termRect();
    var leaves: std.ArrayList(app_session.PaneTree.LeafRect) = .empty;
    try app_session.PaneTree.layout(a, session.tabs.items[location.tab_index].tree, root, &leaves);
    for (leaves.items) |leaf| if (leaf.leaf == location.pane) {
        if (leaf.rect.w == 0 or leaf.rect.h == 0) return error.GeometryUnavailable;
        const body = pane_ops.paneTermRect(session, leaf.rect);
        const desired_w: f64 = @floatFromInt(integer(params.object.get("cols").?) * session.cell_width_px);
        const desired_h: f64 = @floatFromInt(integer(params.object.get("rows").?) * session.cell_height_px);
        const width = @as(f64, @floatFromInt(session.backing_width_px)) +
            (desired_w - @as(f64, @floatFromInt(body.w))) * @as(f64, @floatFromInt(root.w)) / @as(f64, @floatFromInt(leaf.rect.w));
        const height = @as(f64, @floatFromInt(session.backing_height_px)) +
            (desired_h - @as(f64, @floatFromInt(body.h))) * @as(f64, @floatFromInt(root.h)) / @as(f64, @floatFromInt(leaf.rect.h));
        if (width <= 0 or height <= 0 or width > 32768 or height > 32768) return error.InvalidGeometry;
        return json(a, .{ .width_px = width, .height_px = height });
    };
    return error.TargetClosed;
}
pub fn findSurface(refs: []const Ref, id: u64) ?Ref {
    for (refs) |ref| if (ref.app_session) |session| if (session.ownsSurface(id)) return ref;
    return null;
}
fn matchesSurface(id: u64, term: *app_session.Term) bool {
    return term.surface.id == id;
}
pub fn integer(v: std.json.Value) u64 {
    return switch (v) {
        .integer => @intCast(v.integer),
        .float => @intFromFloat(v.float),
        else => unreachable,
    };
}
fn number(v: std.json.Value) f64 {
    return switch (v) {
        .integer => @floatFromInt(v.integer),
        .float => v.float,
        else => unreachable,
    };
}
fn is(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
pub fn json(a: std.mem.Allocator, value: anytype) !std.json.Value {
    return (try std.json.parseFromSlice(std.json.Value, a, try std.json.Stringify.valueAlloc(a, value, .{}), .{})).value;
}
