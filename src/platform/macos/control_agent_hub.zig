//! Main-thread owner of managed external CLI panes. All RPC authority comes from the live,
//! OS-proven source pane; names and task IDs supplied by a caller are never role credentials.
const std = @import("std");
const maru = @import("maru");
const root = @import("app_session.zig");
const ops = @import("control_automation.zig");
const tab_ops = @import("app_session/tab.zig");
const term_ops = @import("app_session/term.zig");
const agent_ops = @import("app_session/agent.zig");
const model = maru.session.agent_hub;
const AppSession = root.AppSession;
const a = std.heap.c_allocator;

var hub: model.Hub = .{};
var owner: ?*AppSession = null;
var armed = false;
var worker: ?model.Lease = null;
var last_surfaces: [2]?u64 = @splat(null);
const Managed = struct { surface: u64, role: model.Role, incarnation: u64 };
// Entries remain fenced after completion while their terminal is still visible.
var managed: std.ArrayList(Managed) = .empty;
var revision: u64 = 0;

pub fn version() u64 {
    return revision;
}
pub fn ownsWindow(session: *AppSession) bool {
    return owner == null or owner == session;
}

pub fn state() *const model.Hub {
    return &hub;
}
pub fn supervisorArmed() bool {
    return armed;
}
pub fn selectedProvider(role: model.Role) model.Provider {
    return hub.slot(role).provider;
}
pub fn canSelectProvider(session: *AppSession, role: model.Role) bool {
    const slot = hub.slot(role);
    return ownsWindow(session) and slot.phase != .live and slot.phase != .starting and
        !(role == .supervisor and (armed or worker != null));
}
pub fn selectProvider(session: *AppSession, role: model.Role, provider: model.Provider) !void {
    if (!ownsWindow(session)) return error.HubInAnotherWindow;
    if (!canSelectProvider(session, role)) return error.AlreadyRunning;
    try hub.selectProvider(role, provider);
    dirty();
}

pub fn canOpen(session: *AppSession, role: model.Role) bool {
    return ownsWindow(session) and windowForSurface(surface(role) orelse return false) == session;
}
pub fn windowForSurface(id: u64) ?*AppSession {
    for (root.liveWindows()) |session| if (term_ops.findTermWhere(session, id, matches) != null) return session;
    return null;
}
pub fn surface(role: model.Role) ?u64 {
    return last_surfaces[@backingInt(role)];
}
fn actor(source: u64) ?Managed {
    for (managed.items) |entry| if (entry.surface == source) return entry;
    return null;
}
fn binding(source: u64, role: model.Role) !model.Binding {
    const entry = actor(source) orelse return error.NotCurrentAgent;
    if (entry.role != role) return error.NotCurrentAgent;
    const current = hub.slot(role).binding orelse return error.NotCurrentAgent;
    if (current.surface != source or current.incarnation != entry.incarnation) return error.NotCurrentAgent;
    return current;
}

pub fn authorize(source: ?u64, request: maru.session.control_plane.Request) !void {
    const entry = actor(source orelse 0) orelse {
        if (request.maru_hub != null) return error.NotCurrentAgent;
        return;
    };
    const method = request.method;
    if (readOnly(method) or std.mem.startsWith(u8, method, "hub.")) return;
    if (entry.role == .controller) return error.DelegationRequired;
    const context = request.maru_hub orelse return error.TaskContextRequired;
    try hub.authorizeMutation(.{ .task = context.task, .agent = .{ .surface = entry.surface, .incarnation = context.incarnation } });
}

fn readOnly(method: []const u8) bool {
    for ([_][]const u8{
        "sessions.list",    "session.get",        "session.capture", "session.subscribeOutput",
        "panes.list",       "workspaces.list",    "windows.list",    "app.state",
        "app.actions",      "settings.schema",    "settings.get",    "events.subscribe",
        "browser.snapshot", "browser.screenshot", "browser.tabs",    "browser.console",
        "browser.network",
    }) |name| if (std.mem.eql(u8, method, name)) return true;
    return false;
}

pub fn execute(arena: std.mem.Allocator, refs: []const ops.Ref, source: u64, request: maru.session.control_plane.Request) !std.json.Value {
    const method = request.method;
    const p = request.params.?.object;
    const who = actor(source);
    if (std.mem.eql(u8, method, "hub.status")) return snapshot(arena);
    if (std.mem.eql(u8, method, "hub.task")) {
        const task = hub.task(ops.integer(p.get("id").?)) orelse return error.TaskNotFound;
        return taskValue(arena, task);
    }
    if (std.mem.eql(u8, method, "hub.submit")) {
        const controller = try binding(source, .controller);
        const id = try hub.enqueue(a, controller, p.get("key").?.string, p.get("title").?.string, p.get("prompt").?.string);
        dirty();
        return ops.json(arena, .{ .id = id, .status = "queued" });
    }
    if (std.mem.eql(u8, method, "hub.complete")) {
        const current = try binding(source, .supervisor);
        const context = request.maru_hub orelse return error.TaskContextRequired;
        if (context.incarnation != current.incarnation or context.task != ops.integer(p.get("id").?)) return error.StaleLease;
        try hub.finish(a, .{ .task = context.task, .agent = current }, p.get("result").?.string, p.get("succeeded").?.bool);
        dirty();
        return ops.json(arena, .{ .status = "reported" });
    }
    if (std.mem.eql(u8, method, "hub.cancel")) {
        const id = ops.integer(p.get("id").?);
        if (who != null) {
            _ = try hub.cancel(try binding(source, .controller), id);
        } else _ = try hub.cancelFromUser(id);
        interruptCancelled();
        dirty();
        return taskValue(arena, hub.task(id).?);
    }
    if (std.mem.eql(u8, method, "hub.forget")) {
        if (who != null) _ = try binding(source, .controller);
        try hub.forget(a, ops.integer(p.get("id").?));
        dirty();
        return ops.json(arena, .{ .status = "forgotten" });
    }
    if (who != null) return error.OperatorRequired;
    const session = if (owner) |s| s else for (refs) |ref| {
        if (ref.app_session) |s| break s;
    } else return error.TargetClosed;
    const role = std.meta.stringToEnum(model.Role, p.get("role").?.string) orelse return error.InvalidRole;
    if (std.mem.eql(u8, method, "hub.start")) {
        const provider = if (p.get("provider")) |v| std.meta.stringToEnum(model.Provider, v.string).? else selectedProvider(role);
        try start(session, role, provider);
    } else if (std.mem.eql(u8, method, "hub.stop")) {
        stop(role);
    } else return error.UnknownMethod;
    return snapshot(arena);
}

pub fn start(session: *AppSession, role: model.Role, provider: model.Provider) !void {
    if (session.anyOverlayOpen()) return error.OverlayBusy;
    if (owner != null and owner.? != session) return error.HubInAnotherWindow;
    if (role == .supervisor) {
        if (armed) return error.AlreadyRunning;
        owner = session;
        try hub.selectProvider(.supervisor, provider);
        armed = true;
    } else {
        const ticket = try hub.beginStart(role, provider);
        errdefer hub.failedStart(ticket) catch {};
        _ = try spawn(session, ticket, controllerPrompt(), null);
        owner = session;
        if (!armed and worker == null) {
            armed = true;
        }
    }
    dirty();
}

const controller_prompt = "You are Maru's controller agent. Talk to the user, plan tasks, and summarize results. " ++
    "Use the maru_hub MCP server. Inspect hub_status and live panes first. Delegate ALL pane/app/browser mutations " ++
    "through hub_submit with a unique key, concise title, and a complete prompt including target surface IDs. " ++
    "The supervisor executes one task at a time. Read hub_task until it finishes and report the result to the user. " ++
    "Never pretend a queued task is complete. Wait for hub_task.settled before reporting completion; " ++
    "then retire the task with hub_forget to keep the queue bounded. " ++
    "Do not bypass delegation using shell commands or other MCP servers. " ++
    "Ask the user before destructive operations outside their request. Preserve existing work and normal close guards.";
fn controllerPrompt() []const u8 {
    return controller_prompt;
}

fn spawn(session: *AppSession, ticket: model.Start, prompt: []const u8, task: ?u64) !model.Binding {
    try managed.ensureUnusedCapacity(a, 1);
    var arena = std.heap.ArenaAllocator.init(session.allocator);
    defer arena.deinit();
    const temp = arena.allocator();
    const executable = session.siblingMaruPath(temp) orelse return error.CliNotFound;
    if (!root.isExecutablePath(executable)) return error.CliNotFound;
    var mcp_env: std.ArrayList(maru.session.agent_hub_launch.Environment) = .empty;
    try mcp_env.appendSlice(temp, &.{
        .{ .key = "MARU_HUB_TASK", .value = try std.fmt.allocPrint(temp, "{d}", .{task orelse 0}) },
        .{ .key = "MARU_HUB_INCARNATION", .value = try std.fmt.allocPrint(temp, "{d}", .{ticket.incarnation}) },
    });
    for ([_][:0]const u8{ "HOME", "XDG_CACHE_HOME", "XDG_CONFIG_HOME", "LOCALAPPDATA" }) |key| {
        if (std.c.getenv(key)) |value| try mcp_env.append(temp, .{ .key = key, .value = std.mem.span(value) });
    }
    var launch = try maru.session.agent_hub_launch.Launch.init(temp, .{
        .provider = hub.slot(ticket.role).provider,
        .role = ticket.role,
        .maru_executable = executable,
        .prompt = prompt,
        .mcp_env = mcp_env.items,
    });
    defer launch.deinit();
    const shell = root.resolveConfiguredShell(session.loaded_config.config.shell.command);
    if (!agent_ops.shellSupportsResumeWrap(shell)) return error.UnsupportedResumeShell;
    var command: std.ArrayList(u8) = .empty;
    try command.appendSlice(temp, "exec ");
    for (launch.argv, 0..) |arg, i| {
        if (i > 0) try command.append(temp, ' ');
        try maru.pty.types.appendSingleQuoted(temp, &command, arg);
    }
    const cfg = session.new_tab_config;
    const rect = session.termRect();
    const size = root.layout_math.gridFromRectPx(session.cell_width_px, session.cell_height_px, rect.w, rect.h);
    var req = root.spawnRequest(cfg, session.loaded_config.config.term, session.loaded_config.config.term_program, session.loaded_config.config.shell, session.loaded_config.config.env, session.shellIntegrationZdotdir(), session.new_tab_ssh_bin);
    req.command = shell;
    req.args = &.{ "-l", "-i", "-c", command.items };
    req.login = true;
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (session.tabs.items.len > 0) session.applySpawnCwd(&req, &cwd_buf, true);
    var env: std.ArrayList([]const u8) = .empty;
    try env.appendSlice(temp, req.env_overrides);
    // Task zero marks a managed controller. Restored/orphaned CLIs keep this marker and
    // cannot silently fall back to the ordinary caller's automatic permission policy.
    try env.append(temp, try std.fmt.allocPrint(temp, "MARU_HUB_TASK={d}", .{task orelse 0}));
    try env.append(temp, try std.fmt.allocPrint(temp, "MARU_HUB_INCARNATION={d}", .{ticket.incarnation}));
    req.env_overrides = env.items;
    const previous_surface: ?u64 = if (session.tabs.items.len > 0) @import("app_session/pane.zig").activePane(session).activeTerm().surface.id else null;
    const tab = try tab_ops.createTab(session, req, size, cfg.queue_capacity, maru.i18n.t(if (ticket.role == .controller) .hub_controller else .hub_supervisor), launch.argv[0]);
    const id = tab.activePane().activeTerm().surface.id;
    tab.activePane().activeTerm().agent_hub_role = ticket.role;
    const bound = try hub.bind(ticket, id);
    managed.appendAssumeCapacity(.{ .surface = id, .role = ticket.role, .incarnation = ticket.incarnation });
    last_surfaces[@backingInt(ticket.role)] = id;
    // A queued worker must not steal focus from the user's current editor or terminal.
    if (task != null and previous_surface != null) {
        _ = session.activateSurfaceById(previous_surface.?);
    }
    return bound;
}

pub fn pump(session: *AppSession) void {
    if (owner != session) return;
    for ([_]model.Role{ .controller, .supervisor }) |role| {
        const bound = hub.slot(role).binding orelse continue;
        const current_window = windowForSurface(bound.surface);
        const loc = if (current_window) |s| term_ops.findTermWhere(s, bound.surface, matches) else null;
        const ended = if (loc) |location| blk: {
            const term = location.pane.terms.items[location.term_index];
            break :blk term.rt.terminated or term.surface.process_state == .exited;
        } else true;
        if (!ended) continue;
        if (role == .supervisor) {
            if (worker) |lease| hub.workerExited(lease) catch {};
            worker = null;
        }
        _ = hub.agentStopped(role, bound);
        dirty();
    }
    if (!armed or worker != null or session.anyOverlayOpen()) return;
    const next = for (hub.tasks.items) |task| {
        if (task.status == .queued) break task;
    } else return;
    const ticket = hub.beginStart(.supervisor, selectedProvider(.supervisor)) catch return;
    const prompt = std.fmt.allocPrint(a, "You are Maru's pane supervisor. Execute only task {d}: {s}\n{s}\n" ++
        "Use maru_hub MCP tools to inspect and operate exact live pane IDs. Preserve unrelated user work. " ++
        "Verify observable results before reporting success; queued or dispatched is not verified completion. " ++
        "Finish by calling hub_complete with id {d}, succeeded, and a concrete result. " ++
        "Then exit immediately. Never start another task, bypass task fencing, or launch detached workers.", .{ next.id, next.title, next.prompt, next.id }) catch {
        hub.failedStart(ticket) catch {};
        hub.failedLaunch(next.id) catch {};
        armed = false;
        dirty();
        return;
    };
    defer a.free(prompt);
    const bound = spawn(session, ticket, prompt, next.id) catch {
        hub.failedStart(ticket) catch {};
        hub.failedLaunch(next.id) catch {};
        armed = false; // An explicit retry avoids spawning a failing process every frame.
        dirty();
        return;
    };
    worker = hub.claim(bound) catch null;
    dirty();
}

pub fn stop(role: model.Role) void {
    if (owner == null) return;
    if (role == .supervisor) {
        armed = false;
        // A role close is subject to the normal close confirmation. Do not revoke the
        // running lease before that confirmation succeeds; cancelling it must preserve work.
    }
    if (hub.slot(role).binding) |bound| {
        const session = windowForSurface(bound.surface) orelse return;
        if (!session.anyOverlayOpen() and session.activateSurfaceById(bound.surface)) session.requestClose(.active_term);
    }
    dirty();
}

fn interruptCancelled() void {
    const lease = worker orelse return;
    const task = hub.task(lease.task) orelse return;
    if (task.status == .cancelling) if (windowForSurface(lease.agent.surface)) |session| {
        _ = session.enqueueInputBytes(lease.agent.surface, "\x03", false);
    };
}
pub fn focus(role: model.Role) bool {
    const id = surface(role) orelse return false;
    const session = windowForSurface(id) orelse return false;
    return session.activateSurfaceById(id);
}
pub fn closing(session: *AppSession) void {
    if (owner != session) return;
    hub.deinit(a);
    hub = .{};
    managed.deinit(a);
    managed = .empty;
    owner = null;
    armed = false;
    worker = null;
    last_surfaces = @splat(null);
    revision +|= 1;
}
fn matches(id: u64, term: *root.Term) bool {
    return term.surface.id == id;
}
fn dirty() void {
    revision +|= 1;
    if (owner) |session| session.metal_dirty = true;
}
fn taskValue(arena: std.mem.Allocator, task: *const model.Task) !std.json.Value {
    const settled = hub.active != task.id and task.status != .queued and task.status != .running and task.status != .cancelling;
    return ops.json(arena, .{ .id = task.id, .title = task.title, .status = @tagName(task.status), .settled = settled, .result = task.result, .stopped = if (task.stopped) |reason| @tagName(reason) else null });
}
fn snapshot(arena: std.mem.Allocator) !std.json.Value {
    var tasks: std.array_list.Managed(std.json.Value) = .init(arena);
    for (hub.tasks.items) |task| try tasks.append(try ops.json(arena, .{ .id = task.id, .title = task.title, .status = @tagName(task.status) }));
    return ops.json(arena, .{
        .view = if (owner) |session| @tagName(session.agent_hub_view) else "workspaces",
        .controller = .{ .phase = @tagName(hub.slot(.controller).phase), .provider = @tagName(hub.slot(.controller).provider), .surface = surface(.controller) },
        .supervisor = .{ .armed = armed, .phase = @tagName(hub.slot(.supervisor).phase), .provider = @tagName(selectedProvider(.supervisor)), .surface = surface(.supervisor) },
        .tasks = tasks.items,
    });
}

fn resetTest() void {
    hub.deinit(a);
    hub = .{};
    managed.deinit(a);
    managed = .empty;
    owner = null;
    armed = false;
    worker = null;
    last_surfaces = @splat(null);
}
fn bindTest(role: model.Role, id: u64) !model.Binding {
    const bound = try hub.bind(try hub.beginStart(role, .codex), id);
    try managed.append(a, .{ .surface = id, .role = role, .incarnation = bound.incarnation });
    return bound;
}
test "agent hub native controller delegates writes while ordinary verified agents keep their policy" {
    defer resetTest();
    const controller = try bindTest(.controller, 101);
    const req: maru.session.control_plane.Request = .{ .id = .{ .number = 1 }, .method = "session.sendText" };
    try std.testing.expectError(error.DelegationRequired, authorize(controller.surface, req));
    try authorize(999, req); // The existing dispatcher still verifies this ordinary caller.
    var read = req;
    read.method = "session.capture";
    try authorize(controller.surface, read);
    var restored = req;
    restored.maru_hub = .{ .task = 0, .incarnation = controller.incarnation };
    try std.testing.expectError(error.NotCurrentAgent, authorize(999, restored));
    try std.testing.expectError(error.NotCurrentAgent, authorize(null, restored));
}
test "agent hub native supervisor context is rechecked after cancellation and completion" {
    defer resetTest();
    const controller = try bindTest(.controller, 101);
    const supervisor = try bindTest(.supervisor, 102);
    const id = try hub.enqueue(a, controller, "one", "Task", "Inspect panes");
    const lease = (try hub.claim(supervisor)).?;
    var req: maru.session.control_plane.Request = .{ .id = .{ .number = 1 }, .method = "app.click" };
    try std.testing.expectError(error.TaskContextRequired, authorize(supervisor.surface, req));
    req.maru_hub = .{ .task = id, .incarnation = supervisor.incarnation + 1 };
    try std.testing.expectError(error.NotCurrentAgent, authorize(supervisor.surface, req));
    req.maru_hub = .{ .task = id + 1, .incarnation = supervisor.incarnation };
    try std.testing.expectError(error.StaleLease, authorize(supervisor.surface, req));
    req.maru_hub = .{ .task = id, .incarnation = supervisor.incarnation };
    try authorize(supervisor.surface, req);
    _ = try hub.cancelFromUser(id);
    try std.testing.expectError(error.CancellationPending, authorize(supervisor.surface, req));
    try hub.workerExited(lease);
    try std.testing.expectError(error.StaleLease, authorize(supervisor.surface, req));
    const second = try hub.enqueue(a, controller, "two", "Next", "Inspect panes");
    const next = (try hub.claim(supervisor)).?;
    req.maru_hub.?.task = second;
    try authorize(supervisor.surface, req);
    try hub.finish(a, next, "done", true);
    try std.testing.expectError(error.StaleLease, authorize(supervisor.surface, req));
    try std.testing.expectError(error.SupervisorBusy, hub.claim(supervisor));
}
test "agent hub native RPC cannot claim roles or forge another task completion" {
    defer resetTest();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const temp = arena.allocator();
    const controller = try bindTest(.controller, 101);
    const supervisor = try bindTest(.supervisor, 102);
    const id = try hub.enqueue(a, controller, "one", "Task", "Inspect panes");
    _ = try hub.claim(supervisor);
    var req: maru.session.control_plane.Request = .{ .id = .{ .number = 1 }, .method = "hub.complete", .params = try ops.json(temp, .{ .id = id, .result = "done", .succeeded = true }) };
    try std.testing.expectError(error.NotCurrentAgent, execute(temp, &.{}, controller.surface, req));
    try std.testing.expectError(error.TaskContextRequired, execute(temp, &.{}, supervisor.surface, req));
    req.maru_hub = .{ .task = id + 1, .incarnation = supervisor.incarnation };
    try std.testing.expectError(error.StaleLease, execute(temp, &.{}, supervisor.surface, req));
    req.maru_hub.?.task = id;
    _ = try execute(temp, &.{}, supervisor.surface, req);
    try std.testing.expectEqual(model.Status.succeeded, hub.task(id).?.status);
    req.method = "hub.forget";
    req.params = try ops.json(temp, .{ .id = id });
    try std.testing.expectError(error.NotCurrentAgent, execute(temp, &.{}, supervisor.surface, req));
    try std.testing.expectError(error.TaskActive, execute(temp, &.{}, controller.surface, req));
    try hub.workerExited(.{ .task = id, .agent = supervisor });
    _ = try execute(temp, &.{}, controller.surface, req);
    try std.testing.expect(hub.task(id) == null);
    req.method = "hub.start";
    req.params = try ops.json(temp, .{ .role = "controller" });
    try std.testing.expectError(error.OperatorRequired, execute(temp, &.{}, supervisor.surface, req));
}

test "agent hub native provider selection rejects armed live and foreign window changes" {
    defer resetTest();
    const first = try std.testing.allocator.create(AppSession);
    defer std.testing.allocator.destroy(first);
    const other = try std.testing.allocator.create(AppSession);
    defer std.testing.allocator.destroy(other);
    try std.testing.expectEqual(model.Provider.claude, selectedProvider(.controller));
    try std.testing.expectEqual(model.Provider.claude, selectedProvider(.supervisor));
    try selectProvider(first, .controller, .codex);
    try selectProvider(first, .supervisor, .claude);
    try std.testing.expectEqual(model.Provider.codex, selectedProvider(.controller));
    armed = true;
    try std.testing.expectError(error.AlreadyRunning, selectProvider(first, .supervisor, .codex));
    armed = false;
    worker = .{ .task = 1, .agent = .{ .surface = 99, .incarnation = 1 } };
    try std.testing.expectError(error.AlreadyRunning, selectProvider(first, .supervisor, .codex));
    worker = null;
    _ = try bindTest(.controller, 101);
    try std.testing.expectError(error.AlreadyRunning, selectProvider(first, .controller, .claude));
    owner = other;
    try std.testing.expectError(error.HubInAnotherWindow, selectProvider(first, .supervisor, .codex));
    try std.testing.expectEqual(model.Provider.claude, selectedProvider(.supervisor));
}
