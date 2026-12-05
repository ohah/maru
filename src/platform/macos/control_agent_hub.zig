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
const persistence = maru.session.agent_hub_persist;
const store_mod = @import("agent_hub_store.zig");
const origin = @import("control_self_origin_macos.zig");

const Managed = struct { surface: u64, role: model.Role, incarnation: u64 };
const controller_prompt = "You are Maru's controller agent. Talk to the user, plan tasks, and summarize results. " ++
    "Use the maru_hub MCP server. Inspect hub_status and live panes first. Delegate ALL pane/app/browser mutations " ++
    "through hub_submit with a unique key, concise title, and a complete prompt including target surface IDs. " ++
    "The supervisor executes one task at a time. Read hub_task until it finishes and report the result to the user. " ++
    "Never pretend a queued task is complete. Wait for hub_task.settled before reporting completion; " ++
    "then retire the task with hub_forget to keep the queue bounded. " ++
    "Do not bypass delegation using shell commands or other MCP servers. " ++
    "Ask the user before destructive operations outside their request. Preserve existing work and normal close guards.";

pub fn windowForSurface(id: u64) ?*AppSession {
    for (root.liveWindows()) |session| if (term_ops.findTermWhere(session, id, matches) != null) return session;
    return null;
}

fn isNonPaneOperation(method: []const u8) bool {
    for ([_][]const u8{
        "sessions.list",   "session.get",     "session.capture",  "session.subscribeOutput", "session.readOutput",
        "panes.list",      "workspaces.list", "windows.list",     "app.state",               "app.actions",
        "settings.schema", "settings.get",    "events.subscribe", "browser.snapshot",        "browser.screenshot",
        "browser.tabs",    "browser.console", "browser.network",
        // Messages carry data, never another agent's pane permission or writer lease.
         "agent.self",              "agent.list",
        "agent.send",      "agent.receive",   "agent.reply",      "agent.status",            "agent.wait",
    }) |name| if (std.mem.eql(u8, method, name)) return true;
    return false;
}

fn controllerPrompt() []const u8 {
    return controller_prompt;
}

fn matches(id: u64, term: *root.Term) bool {
    return term.surface.id == id;
}

pub const Instance = struct {
    hub: model.Hub = .{},
    owner: ?*AppSession = null,
    armed: bool = false,
    worker: ?model.Lease = null,
    last_surfaces: [2]?u64 = @splat(null),
    managed: std.ArrayList(Managed) = .empty,
    revision: u64 = 0,
    window_id: u64 = 0,
    id: [36]u8 = @splat(0),
    store: ?store_mod.Store = null,
    runtimes: [2]persistence.Runtime = @splat(.{}),
    storage_fault: ?anyerror = null,
    loaded: bool = true,
    previously_saved: bool = false,
    recovering: bool = false,
    pending_gate: ?model.Start = null,
    persisted_revision: u64 = std.math.maxInt(u64),
    fn lookupTask(self: *Instance, arena: std.mem.Allocator, id: u64) !*const model.Task {
        if (self.hub.task(id)) |task| return task;
        if (id == 0 or id >= self.hub.next_task) return error.TaskNotFound;
        const store = if (self.store) |*value| value else return error.TaskNotFound;
        var name_buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrintSentinel(&name_buf, "task-{d}.json", .{id}, 0);
        const bytes = (try store.read(arena, self.owner.?.io, name, persistence.max_task_bytes)) orelse return error.TaskNotFound;
        const parsed = try std.json.parseFromSlice(model.Task, arena, bytes, .{ .allocate = .alloc_always });
        const task = try arena.create(model.Task);
        task.* = parsed.value;
        if (task.id != id or task.key.len == 0 or task.key.len > 128 or task.title.len > 256 or task.prompt.len > model.max_text_bytes or
            task.origin.surface == 0 or task.origin.incarnation == 0 or task.origin.incarnation >= self.hub.next_incarnation or
            (task.status != .succeeded and task.status != .failed and task.status != .cancelled)) return error.HistoryUnreadable;
        if (task.result) |result| if (result.len > model.max_text_bytes) return error.HistoryUnreadable;
        for ([_][]const u8{ task.key, task.title, task.prompt }) |text| {
            if (!std.unicode.utf8ValidateSlice(text) or std.mem.indexOfScalar(u8, text, 0) != null) return error.HistoryUnreadable;
        }
        return task;
    }
    fn archive(self: *Instance, task: *const model.Task) !void {
        const store = if (self.store) |*value| value else return;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const temp = arena.allocator();
        var name_buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrintSentinel(&name_buf, "task-{d}.json", .{task.id}, 0);
        if (try store.read(temp, self.owner.?.io, name, persistence.max_task_bytes)) |bytes| {
            const parsed = try std.json.parseFromSlice(model.Task, temp, bytes, .{});
            const old = parsed.value;
            // Recovery may remap surface numbers; immutable task content stays identical.
            if (old.id != task.id or old.status != task.status or old.stopped != task.stopped or old.retry_of != task.retry_of or
                !std.mem.eql(u8, old.key, task.key) or !std.mem.eql(u8, old.title, task.title) or !std.mem.eql(u8, old.prompt, task.prompt) or
                !optionalTextEqual(old.result, task.result)) return error.HistoryConflict;
            return;
        }
        const bytes = try std.json.Stringify.valueAlloc(temp, task.*, .{});
        try store.write(self.owner.?.io, name, bytes, false);
    }
    fn history(self: *Instance, arena: std.mem.Allocator, before: u64, limit: usize) !std.json.Value {
        var entries: std.array_list.Managed(std.json.Value) = .init(arena);
        var cursor = @min(before, self.hub.next_task);
        var scanned: usize = 0;
        while (cursor > 1 and entries.items.len < limit and scanned < limit + model.max_tasks) : (scanned += 1) {
            cursor -= 1;
            if (self.hub.task(cursor) != null) continue;
            const task = self.lookupTask(arena, cursor) catch |err| switch (err) {
                error.TaskNotFound => continue,
                else => return err,
            };
            try entries.append(try ops.json(arena, .{ .id = task.id, .title = task.title, .status = @tagName(task.status), .retry_of = task.retry_of }));
        }
        return ops.json(arena, .{ .tasks = entries.items, .before = cursor, .has_more = cursor > 1 });
    }
    fn checkpoint(self: *Instance) !void {
        const session = self.owner orelse return;
        if (!self.loaded or self.storage_fault != null) return error.StateStorageFailed;
        if (self.persisted_revision == self.revision) return;
        const store = if (self.store) |*value| value else {
            self.persisted_revision = self.revision;
            return;
        };
        for ([_]model.Role{ .controller, .supervisor }, 0..) |role, index| {
            const bound = self.hub.slot(role).binding;
            const surface_id = if (bound) |binding_value| binding_value.surface else self.last_surfaces[index] orelse {
                self.runtimes[index] = .{};
                continue;
            };
            if (windowForSurface(surface_id)) |window| {
                if (term_ops.findTermWhere(window, surface_id, matches)) |loc| {
                    var actual = runtimeFor(window, loc.pane.terms.items[loc.term_index]);
                    // Native caller proof is independent of transient remote metadata.
                    if (self.runtimes[index].provider_pid > 1 and self.runtimes[index].provider_started_us != 0) {
                        actual.provider_pid = self.runtimes[index].provider_pid;
                        actual.provider_started_us = self.runtimes[index].provider_started_us;
                    }
                    self.runtimes[index] = actual;
                }
            } else if (bound == null) self.runtimes[index] = .{};
        }
        const bytes = persistence.encode(a, &self.hub, .{ .runtimes = self.runtimes, .armed = self.armed }) catch |err| {
            self.storage_fault = err;
            return err;
        };
        defer a.free(bytes);
        store.write(session.io, "state.json", bytes, true) catch |err| {
            self.storage_fault = err;
            return err;
        };
        self.persisted_revision = self.revision;
        self.previously_saved = true;
    }
    fn openGate(self: *Instance, ticket: model.Start) !void {
        try self.checkpoint();
        if (self.store) |*store| {
            var buf: [64]u8 = undefined;
            const name = try std.fmt.bufPrintSentinel(&buf, "launch-{d}.ready", .{ticket.incarnation}, 0);
            store.write(self.owner.?.io, name, "ready", false) catch |err| {
                self.storage_fault = err;
                return err;
            };
        }
        self.pending_gate = null;
    }
    fn recover(self: *Instance) !void {
        const session = self.owner orelse return;
        try self.managed.ensureUnusedCapacity(a, 2);
        var pending = false;
        for ([_]model.Role{ .controller, .supervisor }, 0..) |role, index| {
            const slot = &self.hub.slots[index];
            if (slot.phase == .starting and slot.binding == null) {
                // The ready token is only published after the live binding snapshot.
                // A canonical starting snapshot therefore cannot have executed the CLI.
                if (self.store) |*store| {
                    var buf: [64]u8 = undefined;
                    const name = try std.fmt.bufPrintSentinel(&buf, "launch-{d}.ready", .{slot.incarnation}, 0);
                    if (try store.read(a, session.io, name, 5)) |bytes| {
                        a.free(bytes);
                        return error.UnconfirmedLaunch;
                    }
                }
                try self.hub.failedStart(.{ .role = role, .incarnation = slot.incarnation });
                self.dirty();
                continue;
            }
            const old = slot.binding orelse {
                // Completed transcripts remain ordinary restored terminal sessions;
                // locating one restores Open, but does not mint a live role binding.
                const saved_transcript = self.runtimes[index];
                if (saved_transcript.present) for (root.liveWindows()) |window| {
                    for (window.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
                        const actual = runtimeFor(window, term);
                        if (actual.present and std.mem.eql(u8, &actual.host, &saved_transcript.host) and std.mem.eql(u8, &actual.id, &saved_transcript.id)) {
                            self.last_surfaces[index] = term.surface.id;
                            term.agent_hub_role = role;
                        }
                    };
                };
                continue;
            };
            if (self.actor(old.surface)) |entry| if (entry.incarnation == old.incarnation and entry.role == role) continue;
            const saved = self.runtimes[index];
            var found: ?*root.Term = null;
            if (saved.present) for (root.liveWindows()) |window| {
                for (window.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
                    const actual = runtimeFor(window, term);
                    if (actual.present and std.mem.eql(u8, &actual.host, &saved.host) and std.mem.eql(u8, &actual.id, &saved.id)) {
                        if (found != null) return error.AmbiguousRuntime;
                        found = term;
                    }
                };
            };
            if (found) |term| {
                const rebound: model.Binding = .{ .surface = term.surface.id, .incarnation = old.incarnation };
                for (self.hub.tasks.items) |*task| {
                    if (task.origin.eql(old)) task.origin = rebound;
                    if (task.owner) |owner_binding| if (owner_binding.eql(old)) {
                        task.owner = rebound;
                    };
                }
                slot.binding = rebound;
                term.agent_hub_role = role;
                self.managed.appendAssumeCapacity(.{ .surface = rebound.surface, .incarnation = rebound.incarnation, .role = role });
                self.last_surfaces[index] = rebound.surface;
                if (role == .supervisor) if (self.hub.active) |id| {
                    self.worker = .{ .task = id, .agent = rebound };
                };
                self.dirty();
                continue;
            }
            if (processStopped(saved)) {
                if (role == .supervisor) if (self.hub.active) |id| try self.hub.workerExited(.{ .task = id, .agent = old });
                _ = self.hub.agentStopped(role, old);
                self.dirty();
            } else pending = true;
        }
        if (!pending) {
            self.recovering = false;
            self.dirty();
        }
        try self.checkpoint();
    }
    pub fn version(self: *Instance) u64 {
        return self.revision;
    }

    pub fn ownsWindow(self: *Instance, session: *AppSession) bool {
        return self.owner == null or self.owner == session;
    }

    pub fn state(self: *Instance) *const model.Hub {
        return &self.hub;
    }

    pub fn supervisorArmed(self: *Instance) bool {
        return self.armed;
    }

    pub fn selectedProvider(self: *Instance, role: model.Role) model.Provider {
        return self.hub.slot(role).provider;
    }

    pub fn canSelectProvider(self: *Instance, session: *AppSession, role: model.Role) bool {
        const slot = self.hub.slot(role);
        return !self.recovering and self.storage_fault == null and self.ownsWindow(session) and slot.phase != .live and slot.phase != .starting and
            !(role == .supervisor and (self.armed or self.worker != null));
    }

    pub fn selectProvider(self: *Instance, session: *AppSession, role: model.Role, provider: model.Provider) !void {
        if (!self.ownsWindow(session)) return error.HubInAnotherWindow;
        if (!self.canSelectProvider(session, role)) return error.AlreadyRunning;
        try self.hub.selectProvider(role, provider);
        self.dirty();
        try self.checkpoint();
    }

    pub fn selectModel(self: *Instance, session: *AppSession, role: model.Role, value: []const u8) !void {
        if (!self.canSelectProvider(session, role)) return error.AlreadyRunning;
        try self.hub.selectModel(role, value);
        self.dirty();
        try self.checkpoint();
    }

    pub fn canOpen(self: *Instance, session: *AppSession, role: model.Role) bool {
        return self.ownsWindow(session) and windowForSurface(self.surface(role) orelse return false) != null;
    }

    pub fn surface(self: *Instance, role: model.Role) ?u64 {
        return self.last_surfaces[@backingInt(role)];
    }

    fn actor(self: *Instance, source: u64) ?Managed {
        for (self.managed.items) |entry| if (entry.surface == source) return entry;
        return null;
    }

    fn binding(self: *Instance, source: u64, role: model.Role) !model.Binding {
        const entry = self.actor(source) orelse return error.NotCurrentAgent;
        if (entry.role != role) return error.NotCurrentAgent;
        const current = self.hub.slot(role).binding orelse return error.NotCurrentAgent;
        if (current.surface != source or current.incarnation != entry.incarnation) return error.NotCurrentAgent;
        return current;
    }

    pub fn authorize(self: *Instance, source: ?u64, request: maru.session.control_plane.Request) !void {
        const entry = self.actor(source orelse 0) orelse {
            if (request.maru_hub != null) return error.NotCurrentAgent;
            return;
        };
        const method = request.method;
        if (isNonPaneOperation(method) or std.mem.startsWith(u8, method, "hub.")) return;
        if (entry.role == .controller) return error.DelegationRequired;
        if (self.storage_fault != null or self.recovering) return error.StateStorageFailed;
        const context = request.maru_hub orelse return error.TaskContextRequired;
        try self.hub.authorizeMutation(.{ .task = context.task, .agent = .{ .surface = entry.surface, .incarnation = context.incarnation } });
    }

    pub fn execute(self: *Instance, arena: std.mem.Allocator, refs: []const ops.Ref, source: u64, request: maru.session.control_plane.Request) !std.json.Value {
        if (std.mem.eql(u8, request.method, "hub.save")) {
            if (self.actor(source) != null) return error.OperatorRequired;
            if (!self.loaded) {
                const store = if (self.store) |*value| value else return error.StateUnreadable;
                const bytes = (try store.read(a, self.owner.?.io, "state.json", persistence.max_bytes)) orelse return error.StateMissing;
                defer a.free(bytes);
                const restored = try persistence.decode(a, bytes);
                self.hub.deinit(a);
                self.hub = restored.hub;
                self.runtimes = restored.runtimes;
                self.armed = restored.armed;
                self.recovering = true;
                self.loaded = true;
                self.storage_fault = null;
                self.dirty();
            } else {
                self.storage_fault = null;
                self.persisted_revision = std.math.maxInt(u64);
                try self.checkpoint();
            }
            return self.snapshot(arena);
        }
        const read = std.mem.eql(u8, request.method, "hub.status") or std.mem.eql(u8, request.method, "hub.task") or std.mem.eql(u8, request.method, "hub.history");
        if (!read and self.storage_fault != null) return error.StateStorageFailed;
        if (!read and self.recovering and !std.mem.eql(u8, request.method, "hub.cancel") and !std.mem.eql(u8, request.method, "hub.stop")) return error.RecoveryPending;
        const result = try self.executeUnchecked(arena, refs, source, request);
        if (!read) try self.checkpoint();
        return result;
    }

    pub fn executeUnchecked(self: *Instance, arena: std.mem.Allocator, refs: []const ops.Ref, source: u64, request: maru.session.control_plane.Request) !std.json.Value {
        const method = request.method;
        const p = request.params.?.object;
        const who = self.actor(source);
        if (std.mem.eql(u8, method, "hub.status")) return self.snapshot(arena);
        if (std.mem.eql(u8, method, "hub.task")) {
            const task = try self.lookupTask(arena, ops.integer(p.get("id").?));
            return self.taskValue(arena, task);
        }
        if (std.mem.eql(u8, method, "hub.history")) return self.history(arena, if (p.get("before")) |value| ops.integer(value) else self.hub.next_task, if (p.get("limit")) |value| @intCast(ops.integer(value)) else 32);
        if (std.mem.eql(u8, method, "hub.retry")) {
            if (who != null) _ = try self.binding(source, .controller);
            const previous = try self.lookupTask(arena, ops.integer(p.get("id").?));
            const previous_id = previous.id;
            const id = try self.hub.retry(a, previous, p.get("key").?.string);
            self.dirty();
            return ops.json(arena, .{ .id = id, .retry_of = previous_id, .status = "queued" });
        }
        if (std.mem.eql(u8, method, "hub.submit")) {
            const controller = try self.binding(source, .controller);
            const id = try self.hub.enqueue(a, controller, p.get("key").?.string, p.get("title").?.string, p.get("prompt").?.string);
            self.dirty();
            return ops.json(arena, .{ .id = id, .status = "queued" });
        }
        if (std.mem.eql(u8, method, "hub.complete")) {
            const current = try self.binding(source, .supervisor);
            const context = request.maru_hub orelse return error.TaskContextRequired;
            if (context.incarnation != current.incarnation or context.task != ops.integer(p.get("id").?)) return error.StaleLease;
            try self.hub.finish(a, .{ .task = context.task, .agent = current }, p.get("result").?.string, p.get("succeeded").?.bool);
            self.dirty();
            return ops.json(arena, .{ .status = "reported" });
        }
        if (std.mem.eql(u8, method, "hub.cancel")) {
            const id = ops.integer(p.get("id").?);
            if (who != null) {
                _ = try self.hub.cancel(try self.binding(source, .controller), id);
            } else _ = try self.hub.cancelFromUser(id);
            self.interruptCancelled();
            self.dirty();
            return self.taskValue(arena, self.hub.task(id).?);
        }
        if (std.mem.eql(u8, method, "hub.forget")) {
            if (who != null) _ = try self.binding(source, .controller);
            const id = ops.integer(p.get("id").?);
            const retiring = self.hub.task(id) orelse return error.TaskNotFound;
            if (self.hub.active == id or retiring.status == .queued or retiring.status == .running or retiring.status == .cancelling) return error.TaskActive;
            try self.archive(retiring);
            try self.hub.forget(a, id);
            self.dirty();
            return ops.json(arena, .{ .status = "forgotten" });
        }
        if (who != null) return error.OperatorRequired;
        const session = if (self.owner) |s| s else for (refs) |ref| {
            if (ref.app_session) |s| break s;
        } else return error.TargetClosed;
        const role = std.meta.stringToEnum(model.Role, p.get("role").?.string) orelse return error.InvalidRole;
        if (std.mem.eql(u8, method, "hub.provider")) {
            try self.selectProvider(session, role, std.meta.stringToEnum(model.Provider, p.get("provider").?.string).?);
        } else if (std.mem.eql(u8, method, "hub.model")) {
            try self.selectModel(session, role, p.get("model").?.string);
        } else if (std.mem.eql(u8, method, "hub.start")) {
            const provider = if (p.get("provider")) |v| std.meta.stringToEnum(model.Provider, v.string).? else self.selectedProvider(role);
            try self.start(session, role, provider);
        } else if (std.mem.eql(u8, method, "hub.stop")) {
            self.stop(role);
        } else return error.UnknownMethod;
        return self.snapshot(arena);
    }

    pub fn start(self: *Instance, session: *AppSession, role: model.Role, provider: model.Provider) !void {
        if (session.anyOverlayOpen()) return error.OverlayBusy;
        if (self.recovering) return error.RecoveryPending;
        if (self.storage_fault != null) return error.StateStorageFailed;
        if (self.owner != null and self.owner.? != session) return error.HubInAnotherWindow;
        if (role == .supervisor) {
            if (self.armed) return error.AlreadyRunning;
            self.owner = session;
            try self.hub.selectProvider(.supervisor, provider);
            self.armed = true;
        } else {
            const ticket = try self.hub.beginStart(role, provider);
            errdefer {
                self.hub.failedStart(ticket) catch {};
                self.dirty();
                self.checkpoint() catch {};
            }
            self.dirty();
            try self.checkpoint(); // Durable launch intent precedes any external process.
            _ = try self.spawn(session, ticket, controllerPrompt(), null);
            self.pending_gate = ticket;
            self.owner = session;
            if (!self.armed and self.worker == null) {
                self.armed = true;
            }
        }
        self.dirty();
        if (self.pending_gate) |ticket| try self.openGate(ticket) else try self.checkpoint();
    }

    fn spawn(self: *Instance, session: *AppSession, ticket: model.Start, prompt: []const u8, task: ?u64) !model.Binding {
        try self.managed.ensureUnusedCapacity(a, 1);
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
        for ([_][:0]const u8{ "HOME", "XDG_CACHE_HOME", "XDG_CONFIG_HOME", "LOCALAPPDATA", "MARU_SESSION_HOST_ROOT" }) |key| {
            if (std.c.getenv(key)) |value| try mcp_env.append(temp, .{ .key = key, .value = std.mem.span(value) });
        }
        var launch = try maru.session.agent_hub_launch.Launch.init(temp, .{
            .provider = self.hub.slot(ticket.role).provider,
            .role = ticket.role,
            .maru_executable = executable,
            .prompt = prompt,
            .model = self.hub.slot(ticket.role).selectedModel(),
            .mcp_env = mcp_env.items,
        });
        defer launch.deinit();
        const shell = root.resolveConfiguredShell(session.loaded_config.config.shell.command);
        if (!agent_ops.shellSupportsResumeWrap(shell)) return error.UnsupportedResumeShell;
        var command: std.ArrayList(u8) = .empty;
        if (self.store) |store| {
            const gate = try std.fmt.allocPrint(temp, "{s}/launch-{d}.ready", .{ store.path, ticket.incarnation });
            try command.appendSlice(temp, "while [ ! -f ");
            try maru.pty.types.appendSingleQuoted(temp, &command, gate);
            try command.appendSlice(temp, try std.fmt.allocPrint(temp, " ]; do kill -0 {d} 2>/dev/null || exit 75; /bin/sleep 0.05; done; ", .{std.c.getpid()}));
        }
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
        const bound = try self.hub.bind(ticket, id);
        self.managed.appendAssumeCapacity(.{ .surface = id, .role = ticket.role, .incarnation = ticket.incarnation });
        self.last_surfaces[@backingInt(ticket.role)] = id;
        self.runtimes[@backingInt(ticket.role)] = runtimeFor(session, tab.activePane().activeTerm());
        // A queued worker must not steal focus from the user's current editor or terminal.
        if (task != null and previous_surface != null) {
            _ = session.activateSurfaceById(previous_surface.?);
        }
        return bound;
    }

    pub fn pump(self: *Instance, session: *AppSession) void {
        if (self.owner != session) return;
        if (self.storage_fault != null) return;
        if (self.recovering) {
            self.recover() catch |err| {
                self.storage_fault = err;
            };
            return;
        }
        if (self.pending_gate) |ticket| {
            self.openGate(ticket) catch {};
            return;
        }
        for ([_]model.Role{ .controller, .supervisor }) |role| {
            const bound = self.hub.slot(role).binding orelse continue;
            const current_window = windowForSurface(bound.surface);
            const loc = if (current_window) |s| term_ops.findTermWhere(s, bound.surface, matches) else null;
            const ended = if (loc) |location| blk: {
                const term = location.pane.terms.items[location.term_index];
                const saved = &self.runtimes[@backingInt(role)];
                // Remote spawn metadata can arrive after createTab. Acquire a
                // birth proof while the exec chain is alive, even if this CLI
                // never makes an MCP call or the user never requests a stop.
                if (saved.started_us == 0 and saved.provider_started_us == 0) {
                    const actual = runtimeFor(current_window.?, term);
                    if (actual.started_us != 0 or actual.provider_started_us != 0) {
                        saved.* = actual;
                        self.dirty();
                    }
                }
                // A failed remote reader also latches surface.process_state=exited.
                // Only the terminal lifecycle has confirmed process termination.
                break :blk term.rt.terminated or processStopped(self.runtimes[@backingInt(role)]);
            } else processStopped(self.runtimes[@backingInt(role)]);
            if (!ended) continue;
            if (role == .supervisor) {
                if (self.worker) |lease| self.hub.workerExited(lease) catch {};
                self.worker = null;
            }
            _ = self.hub.agentStopped(role, bound);
            self.dirty();
        }
        self.checkpoint() catch return;
        if (!self.armed or self.worker != null or session.anyOverlayOpen()) return;
        const next = for (self.hub.tasks.items) |task| {
            if (task.status == .queued) break task;
        } else return;
        const ticket = self.hub.beginStart(.supervisor, self.selectedProvider(.supervisor)) catch return;
        self.dirty();
        self.checkpoint() catch {
            self.hub.failedStart(ticket) catch {};
            self.armed = false;
            self.dirty();
            return;
        };
        const prompt = std.fmt.allocPrint(a, "You are Maru's pane supervisor. Execute only task {d}: {s}\n{s}\n" ++
            "Use maru_hub MCP tools to inspect and operate exact live pane IDs. Preserve unrelated user work. " ++
            "Verify observable results before reporting success; queued or dispatched is not verified completion. " ++
            "Finish by calling hub_complete with id {d}, succeeded, and a concrete result. " ++
            "Then exit immediately. Never start another task, bypass task fencing, or launch detached workers.", .{ next.id, next.title, next.prompt, next.id }) catch {
            self.hub.failedStart(ticket) catch {};
            self.hub.failedLaunch(next.id) catch {};
            self.armed = false;
            self.dirty();
            return;
        };
        defer a.free(prompt);
        const bound = self.spawn(session, ticket, prompt, next.id) catch {
            self.hub.failedStart(ticket) catch {};
            self.hub.failedLaunch(next.id) catch {};
            self.armed = false; // An explicit retry avoids spawning a failing process every frame.
            self.dirty();
            return;
        };
        self.worker = self.hub.claim(bound) catch null;
        self.pending_gate = ticket;
        self.dirty();
        self.openGate(ticket) catch {};
    }

    pub fn stop(self: *Instance, role: model.Role) void {
        if (self.owner == null) return;
        if (role == .supervisor) {
            self.armed = false;
            // A role close is subject to the normal close confirmation. Do not revoke the
            // running lease before that confirmation succeeds; cancelling it must preserve work.
        }
        self.dirty();
        self.checkpoint() catch {};
        if (self.hub.slot(role).binding) |bound| {
            // Saved surface numbers are not identities. Never close a new ordinary
            // terminal that happens to reuse an old process's surface number.
            const current = self.actor(bound.surface) orelse return;
            if (current.role != role or current.incarnation != bound.incarnation) return;
            const session = windowForSurface(bound.surface) orelse return;
            if (session.anyOverlayOpen() or !session.activateSurfaceById(bound.surface)) return;
            const loc = term_ops.findTermWhere(session, bound.surface, matches) orelse return;
            for (session.tabs.items[loc.tab_index].panes.items, 0..) |pane, pane_index| {
                if (pane == loc.pane) {
                    // The exact agent-row close keeps confirmation and the last-Term
                    // pane/workspace cascade. active_term intentionally does nothing
                    // for a pane containing only one Term.
                    agent_ops.closeAgentRow(session, loc.tab_index, pane_index, loc.term_index);
                    break;
                }
            }
        }
        self.dirty();
    }

    fn interruptCancelled(self: *Instance) void {
        const lease = self.worker orelse return;
        const task = self.hub.task(lease.task) orelse return;
        if (task.status == .cancelling) if (windowForSurface(lease.agent.surface)) |session| {
            _ = session.enqueueInputBytes(lease.agent.surface, "\x03", false);
        };
    }

    pub fn focus(self: *Instance, role: model.Role) bool {
        const id = self.surface(role) orelse return false;
        const session = windowForSurface(id) orelse return false;
        return session.activateSurfaceById(id);
    }

    pub fn closing(self: *Instance, session: *AppSession) void {
        if (self.owner != session) return;
        if (self.storage_fault == null) self.checkpoint() catch {};
        if (self.store) |*store| store.close();
        self.store = null;
        self.hub.deinit(a);
        self.hub = .{};
        self.managed.deinit(a);
        self.managed = .empty;
        self.owner = null;
        self.armed = false;
        self.worker = null;
        self.last_surfaces = @splat(null);
        self.revision +|= 1;
    }

    fn dirty(self: *Instance) void {
        self.revision +|= 1;
        if (self.owner) |session| session.metal_dirty = true;
    }

    fn taskValue(self: *Instance, arena: std.mem.Allocator, task: *const model.Task) !std.json.Value {
        const settled = self.hub.active != task.id and task.status != .queued and task.status != .running and task.status != .cancelling;
        return ops.json(arena, .{ .id = task.id, .title = task.title, .prompt = task.prompt, .retry_of = task.retry_of, .status = @tagName(task.status), .settled = settled, .result = task.result, .stopped = if (task.stopped) |reason| @tagName(reason) else null });
    }

    fn snapshot(self: *Instance, arena: std.mem.Allocator) !std.json.Value {
        var tasks: std.array_list.Managed(std.json.Value) = .init(arena);
        for (self.hub.tasks.items) |task| try tasks.append(try ops.json(arena, .{ .id = task.id, .title = task.title, .status = @tagName(task.status) }));
        return ops.json(arena, .{
            .window = self.window_id,
            .hub_id = self.id[0..],
            .recovering = self.recovering,
            .storage_error = if (self.storage_fault) |err| @errorName(err) else null,
            .view = if (self.owner) |session| @tagName(session.agent_hub_view) else "workspaces",
            .controller = .{ .phase = @tagName(self.hub.slot(.controller).phase), .provider = @tagName(self.hub.slot(.controller).provider), .model = self.hub.slot(.controller).selectedModel(), .surface = self.surface(.controller) },
            .supervisor = .{ .armed = self.armed, .phase = @tagName(self.hub.slot(.supervisor).phase), .provider = @tagName(self.selectedProvider(.supervisor)), .model = self.hub.slot(.supervisor).selectedModel(), .surface = self.surface(.supervisor) },
            .tasks = tasks.items,
        });
    }

    fn resetTest(self: *Instance) void {
        self.hub.deinit(a);
        self.hub = .{};
        self.managed.deinit(a);
        self.managed = .empty;
        self.owner = null;
        self.armed = false;
        self.worker = null;
        self.last_surfaces = @splat(null);
    }

    fn bindTest(self: *Instance, role: model.Role, id: u64) !model.Binding {
        const bound = try self.hub.bind(try self.hub.beginStart(role, .codex), id);
        try self.managed.append(a, .{ .surface = id, .role = role, .incarnation = bound.incarnation });
        return bound;
    }

    test "agent hub native archive reads valid maximally escaped prompt and result" {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const previous = store_mod.test_root;
        store_mod.test_root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
        defer store_mod.test_root = previous;
        var self: Instance = .{};
        defer self.resetTest();
        const session = try std.testing.allocator.create(AppSession);
        defer std.testing.allocator.destroy(session);
        session.io = io;
        self.owner = session;
        self.store = (try store_mod.open(io, a, "12345678-1234-1234-1234-123456789abc")).?;
        defer self.store.?.close();
        const controller = try self.bindTest(.controller, 101);
        const supervisor = try self.bindTest(.supervisor, 102);
        const text = try std.testing.allocator.alloc(u8, model.max_text_bytes);
        defer std.testing.allocator.free(text);
        @memset(text, 1); // Valid UTF-8, represented as six JSON bytes per input byte.
        const id = try self.hub.enqueue(a, controller, "escaped", "Exact bytes", text);
        const lease = (try self.hub.claim(supervisor)).?;
        try self.hub.finish(a, lease, text, true);
        try self.hub.workerExited(lease);
        try self.archive(self.hub.task(id).?);
        try self.hub.forget(a, id);
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const restored = try self.lookupTask(arena.allocator(), id);
        try std.testing.expectEqualSlices(u8, text, restored.prompt);
        try std.testing.expectEqualSlices(u8, text, restored.result.?);
    }

    test "agent hub native corrupt state stays fenced and retry save rereads repaired bytes" {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const previous = store_mod.test_root;
        store_mod.test_root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
        defer store_mod.test_root = previous;
        const id = "12345678-1234-1234-1234-123456789abc";
        var seed = (try store_mod.open(io, a, id)).?;
        try seed.write(io, "state.json", "broken snapshot", false);
        seed.close();
        const session = try std.testing.allocator.create(AppSession);
        defer std.testing.allocator.destroy(session);
        session.io = io;
        session.metal_dirty = false;
        session.agent_hub_view = .workspaces;
        const instance = try create(session, id);
        defer a.destroy(instance);
        defer instance.closing(session);
        try std.testing.expect(!instance.loaded and instance.recovering and instance.storage_fault != null);
        try std.testing.expectError(error.StateStorageFailed, instance.checkpoint());
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const request: maru.session.control_plane.Request = .{ .id = .{ .number = 1 }, .method = "hub.save" };
        if (instance.execute(arena.allocator(), &.{}, 0, request)) |_| {
            return error.TestUnexpectedResult;
        } else |_| {}
        const unchanged = (try instance.store.?.read(a, io, "state.json", 1024)).?;
        defer a.free(unchanged);
        try std.testing.expectEqualStrings("broken snapshot", unchanged);
        var repaired: model.Hub = .{};
        defer repaired.deinit(a);
        try repaired.selectModel(.controller, "haiku");
        const bytes = try persistence.encode(a, &repaired, .{});
        defer a.free(bytes);
        try instance.store.?.write(io, "state.json", bytes, false);
        _ = try instance.execute(arena.allocator(), &.{}, 0, request);
        try instance.recover();
        try std.testing.expect(instance.loaded and !instance.recovering and instance.storage_fault == null);
        try std.testing.expectEqualStrings("haiku", instance.hub.slot(.controller).selectedModel());
    }

    test "agent hub native controller delegates writes while ordinary verified agents keep their policy" {
        var self: Instance = .{};
        defer self.resetTest();
        const controller = try self.bindTest(.controller, 101);
        const req: maru.session.control_plane.Request = .{ .id = .{ .number = 1 }, .method = "session.sendText" };
        try std.testing.expectError(error.DelegationRequired, self.authorize(controller.surface, req));
        try self.authorize(999, req); // The existing dispatcher still verifies this ordinary caller.
        var read = req;
        read.method = "session.capture";
        try self.authorize(controller.surface, read);
        var restored = req;
        restored.maru_hub = .{ .task = 0, .incarnation = controller.incarnation };
        try std.testing.expectError(error.NotCurrentAgent, self.authorize(999, restored));
        try std.testing.expectError(error.NotCurrentAgent, self.authorize(null, restored));
    }

    test "agent hub native supervisor context is rechecked after cancellation and completion" {
        var self: Instance = .{};
        defer self.resetTest();
        const controller = try self.bindTest(.controller, 101);
        const supervisor = try self.bindTest(.supervisor, 102);
        const id = try self.hub.enqueue(a, controller, "one", "Task", "Inspect panes");
        const lease = (try self.hub.claim(supervisor)).?;
        var req: maru.session.control_plane.Request = .{ .id = .{ .number = 1 }, .method = "app.click" };
        try std.testing.expectError(error.TaskContextRequired, self.authorize(supervisor.surface, req));
        req.maru_hub = .{ .task = id, .incarnation = supervisor.incarnation + 1 };
        try std.testing.expectError(error.NotCurrentAgent, self.authorize(supervisor.surface, req));
        req.maru_hub = .{ .task = id + 1, .incarnation = supervisor.incarnation };
        try std.testing.expectError(error.StaleLease, self.authorize(supervisor.surface, req));
        req.maru_hub = .{ .task = id, .incarnation = supervisor.incarnation };
        try self.authorize(supervisor.surface, req);
        _ = try self.hub.cancelFromUser(id);
        try std.testing.expectError(error.CancellationPending, self.authorize(supervisor.surface, req));
        try self.hub.workerExited(lease);
        try std.testing.expectError(error.StaleLease, self.authorize(supervisor.surface, req));
        const second = try self.hub.enqueue(a, controller, "two", "Next", "Inspect panes");
        const next = (try self.hub.claim(supervisor)).?;
        req.maru_hub.?.task = second;
        try self.authorize(supervisor.surface, req);
        try self.hub.finish(a, next, "done", true);
        try std.testing.expectError(error.StaleLease, self.authorize(supervisor.surface, req));
        try std.testing.expectError(error.SupervisorBusy, self.hub.claim(supervisor));
    }

    test "agent hub native missing pane retains writer until saved process termination is proved" {
        var self: Instance = .{};
        defer self.resetTest();
        const session = try std.testing.allocator.create(AppSession);
        defer std.testing.allocator.destroy(session);
        self.owner = session;
        const controller = try self.bindTest(.controller, 101);
        const supervisor = try self.bindTest(.supervisor, 102);
        const id = try self.hub.enqueue(a, controller, "missing-pane", "Still running", "work");
        self.worker = (try self.hub.claim(supervisor)).?;
        const pid = std.c.getpid();
        const info = origin.procInfo(pid) orelse return error.TestUnexpectedResult;
        self.runtimes[@backingInt(model.Role.supervisor)] = .{ .leader = pid, .started_us = info.start_us };
        self.runtimes[@backingInt(model.Role.supervisor)].provider_pid = pid;
        self.runtimes[@backingInt(model.Role.supervisor)].provider_started_us = info.start_us;
        // A stale PTY-root timestamp must not override the verified live provider.
        self.runtimes[@backingInt(model.Role.supervisor)].started_us += 1;
        self.pump(session);
        try std.testing.expectEqual(@as(?u64, id), self.hub.active);
        try std.testing.expectEqual(model.Status.running, self.hub.task(id).?.status);
        // A different kernel start time proves this numeric PID is no longer the
        // saved process. This is a controlled identity counterexample, not a PID-reuse soak.
        self.runtimes[@backingInt(model.Role.supervisor)].provider_started_us += 1;
        self.pump(session);
        try std.testing.expect(self.hub.active == null);
        try std.testing.expectEqual(model.Status.failed, self.hub.task(id).?.status);
    }

    test "agent hub native RPC cannot claim roles or forge another task completion" {
        var self: Instance = .{};
        defer self.resetTest();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const temp = arena.allocator();
        const controller = try self.bindTest(.controller, 101);
        const supervisor = try self.bindTest(.supervisor, 102);
        const id = try self.hub.enqueue(a, controller, "one", "Task", "Inspect panes");
        _ = try self.hub.claim(supervisor);
        var req: maru.session.control_plane.Request = .{ .id = .{ .number = 1 }, .method = "hub.complete", .params = try ops.json(temp, .{ .id = id, .result = "done", .succeeded = true }) };
        try std.testing.expectError(error.NotCurrentAgent, self.execute(temp, &.{}, controller.surface, req));
        try std.testing.expectError(error.TaskContextRequired, self.execute(temp, &.{}, supervisor.surface, req));
        req.maru_hub = .{ .task = id + 1, .incarnation = supervisor.incarnation };
        try std.testing.expectError(error.StaleLease, self.execute(temp, &.{}, supervisor.surface, req));
        req.maru_hub.?.task = id;
        _ = try self.execute(temp, &.{}, supervisor.surface, req);
        try std.testing.expectEqual(model.Status.succeeded, self.hub.task(id).?.status);
        req.method = "hub.forget";
        req.params = try ops.json(temp, .{ .id = id });
        try std.testing.expectError(error.NotCurrentAgent, self.execute(temp, &.{}, supervisor.surface, req));
        try std.testing.expectError(error.TaskActive, self.execute(temp, &.{}, controller.surface, req));
        try self.hub.workerExited(.{ .task = id, .agent = supervisor });
        _ = try self.execute(temp, &.{}, controller.surface, req);
        try std.testing.expect(self.hub.task(id) == null);
        req.method = "hub.start";
        req.params = try ops.json(temp, .{ .role = "controller" });
        try std.testing.expectError(error.OperatorRequired, self.execute(temp, &.{}, supervisor.surface, req));
    }

    test "agent hub native provider selection rejects armed live and foreign window changes" {
        var self: Instance = .{};
        defer self.resetTest();
        const first = try std.testing.allocator.create(AppSession);
        defer std.testing.allocator.destroy(first);
        const other = try std.testing.allocator.create(AppSession);
        defer std.testing.allocator.destroy(other);
        try std.testing.expectEqual(model.Provider.claude, self.selectedProvider(.controller));
        try std.testing.expectEqual(model.Provider.claude, self.selectedProvider(.supervisor));
        try self.selectProvider(first, .controller, .codex);
        try self.selectProvider(first, .supervisor, .claude);
        try std.testing.expectEqual(model.Provider.codex, self.selectedProvider(.controller));
        self.armed = true;
        try std.testing.expectError(error.AlreadyRunning, self.selectProvider(first, .supervisor, .codex));
        self.armed = false;
        self.worker = .{ .task = 1, .agent = .{ .surface = 99, .incarnation = 1 } };
        try std.testing.expectError(error.AlreadyRunning, self.selectProvider(first, .supervisor, .codex));
        self.worker = null;
        _ = try self.bindTest(.controller, 101);
        try std.testing.expectError(error.AlreadyRunning, self.selectProvider(first, .controller, .claude));
        self.owner = other;
        try std.testing.expectError(error.HubInAnotherWindow, self.selectProvider(first, .supervisor, .codex));
        try std.testing.expectEqual(model.Provider.claude, self.selectedProvider(.supervisor));
    }
};

// Each window owns an independent queue. This registry only resolves OS-proven
// managed sources (including panes moved between windows); it owns no role identity.
var instances: std.ArrayList(*Instance) = .empty;
const empty_hub: model.Hub = .{};
fn find(session: *const AppSession) ?*Instance {
    for (instances.items) |instance| if (instance.owner == session) return instance;
    return null;
}
fn ensure(session: *AppSession) !*Instance {
    if (find(session)) |instance| return instance;
    try instances.ensureUnusedCapacity(a, 1);
    const instance = try create(session, null);
    instances.appendAssumeCapacity(instance);
    return instance;
}
fn sourceInstance(source: u64) ?*Instance {
    for (instances.items) |instance| if (instance.actor(source) != null) return instance;
    return null;
}

fn replaceable(instance: *const Instance) bool {
    // An empty-looking queue may still own archived tasks or saved preferences.
    // Never silently discard another window's independent agent session.
    if (!instance.loaded or instance.recovering or instance.storage_fault != null or instance.armed or
        instance.worker != null or instance.pending_gate != null or instance.managed.items.len != 0 or
        instance.hub.active != null or instance.hub.tasks.items.len != 0 or
        instance.hub.next_task != 1 or instance.hub.next_incarnation != 1) return false;
    for (instance.hub.slots) |slot| {
        if (slot.provider != .claude or slot.phase != .stopped or slot.binding != null or slot.incarnation != 0) return false;
        for (slot.models) |selected| if (selected.len != 0) return false;
    }
    return true;
}

/// Admission precedes every fallible/topology preparation. Commit only changes
/// registry pointers after the physical panes have moved; queue, IDs, writer
/// lease, private store lock and native process proof remain the same objects.
pub const Move = struct {
    destination: *AppSession,
    instance: ?*Instance = null,
    displaced: ?*Instance = null,

    pub fn commit(self: Move) void {
        const instance = self.instance orelse return;
        const previous = instance.owner orelse unreachable;
        if (self.displaced) |old| {
            for (instances.items, 0..) |entry, index| if (entry == old) {
                old.closing(self.destination);
                a.destroy(old);
                _ = instances.swapRemove(index);
                break;
            };
        }
        instance.owner = self.destination;
        instance.window_id = 0; // The next dispatcher snapshot supplies its current OS window token.
        instance.dirty();
        previous.metal_dirty = true;
        // A selection/scroll cursor from the other hub must not address this queue.
        for ([_]*AppSession{ previous, self.destination }) |session| {
            session.agent_hub_task_selected = null;
            session.agent_hub_history_before = null;
            session.agent_hub_model_role = null;
            session.agent_hub_scroll = 0;
            if (session.agent_hub_frame) |*frame| frame.invalidate();
        }
    }
};

pub fn prepareMove(src: *AppSession, dst: *AppSession, tabs: []const *root.Tab) error{HubMoveConflict}!Move {
    var result: Move = .{ .destination = dst };
    if (src == dst) return result;
    // A whole-window move also carries settings and retained history when no
    // current role terminal remains to identify the logical hub.
    if (tabs.len == src.tabs.items.len and tabs.ptr == src.tabs.items.ptr) {
        if (find(src)) |owned| if (!replaceable(owned)) {
            result.instance = owned;
        };
    }
    for (instances.items) |instance| {
        const moved = outer: for (tabs) |tab| {
            for (tab.panes.items) |pane| for (pane.terms.items) |term| {
                for (instance.last_surfaces) |surface| if (surface != null and surface.? == term.surface.id) break :outer true;
            };
        } else false;
        if (!moved) continue;
        // A merged workspace cannot combine two independent logical hubs.
        if (result.instance) |selected| {
            if (selected != instance) return error.HubMoveConflict;
        } else result.instance = instance;
    }
    const selected = result.instance orelse return result;
    if (selected.owner == dst) {
        result.instance = null;
        return result;
    }
    if (find(dst)) |existing| {
        if (!replaceable(existing)) return error.HubMoveConflict;
        result.displaced = existing;
    }
    return result;
}
pub fn version(session: *const AppSession) u64 {
    return if (find(session)) |i| i.revision else 0;
}
pub fn ownsWindow(session: *AppSession) bool {
    _ = session;
    return true;
}
pub fn state(session: *const AppSession) *const model.Hub {
    return if (find(session)) |i| &i.hub else &empty_hub;
}
pub fn supervisorArmed(session: *const AppSession) bool {
    return if (find(session)) |i| i.armed else false;
}
pub fn selectedProvider(session: *const AppSession, role: model.Role) model.Provider {
    return state(session).slot(role).provider;
}
pub fn canSelectProvider(session: *AppSession, role: model.Role) bool {
    return if (find(session)) |i| i.canSelectProvider(session, role) else true;
}
pub fn selectProvider(session: *AppSession, role: model.Role, provider: model.Provider) !void {
    try (try ensure(session)).selectProvider(session, role, provider);
}
pub fn canOpen(session: *AppSession, role: model.Role) bool {
    return if (find(session)) |i| i.canOpen(session, role) else false;
}
pub fn start(session: *AppSession, role: model.Role, provider: model.Provider) !void {
    try (try ensure(session)).start(session, role, provider);
}
pub fn stop(session: *AppSession, role: model.Role) void {
    if (find(session)) |i| i.stop(role);
}
pub fn focus(session: *AppSession, role: model.Role) bool {
    return if (find(session)) |i| i.focus(role) else false;
}
pub fn pump(session: *AppSession) void {
    if (find(session)) |i| i.pump(session);
}
pub fn closing(session: *AppSession) void {
    for (instances.items, 0..) |instance, index| if (instance.owner == session) {
        instance.closing(session);
        a.destroy(instance);
        _ = instances.swapRemove(index);
        if (instances.items.len == 0) {
            instances.deinit(a);
            instances = .empty;
        }
        return;
    };
}
/// The dispatcher supplies a freshly verified OS origin, never request JSON.
/// Capture this before a remote read failure can make metadata unavailable.
pub fn observeOrigin(source: ?u64, proof: maru.session.control_self_origin.Origin) void {
    const instance = sourceInstance(source orelse return) orelse return;
    const actor_entry = instance.actor(source.?) orelse return;
    const binding = instance.hub.slot(actor_entry.role).binding orelse return;
    if (binding.surface != source.? or binding.incarnation != actor_entry.incarnation or
        proof.job_pid <= 1 or proof.job_start_us == 0) return;
    const current = origin.procInfo(proof.job_pid) orelse return;
    if (current.start_us != proof.job_start_us or current.zombie) return;
    const saved = &instance.runtimes[@backingInt(actor_entry.role)];
    if (saved.provider_pid == proof.job_pid and saved.provider_started_us == proof.job_start_us) return;
    saved.provider_pid = proof.job_pid;
    saved.provider_started_us = proof.job_start_us;
    instance.dirty();
}

pub fn authorize(source: ?u64, request: maru.session.control_plane.Request) !void {
    if (sourceInstance(source orelse 0)) |instance| return instance.authorize(source, request);
    if (request.maru_hub != null) return error.NotCurrentAgent;
}
pub fn execute(arena: std.mem.Allocator, refs: []const ops.Ref, source: u64, request: maru.session.control_plane.Request) !std.json.Value {
    const explicit = if (request.params.?.object.get("window")) |value| blk: {
        for (refs) |ref| if (ref.window_id == ops.integer(value)) break :blk ref.app_session orelse return error.TargetClosed;
        return error.TargetClosed;
    } else null;
    const instance = if (sourceInstance(source)) |managed_instance| blk: {
        if (explicit != null and managed_instance.owner != explicit) return error.HubInAnotherWindow;
        break :blk managed_instance;
    } else try ensure(explicit orelse windowForSurface(source) orelse return error.TargetClosed);
    for (refs) |ref| if (ref.app_session == instance.owner) {
        instance.window_id = ref.window_id;
        break;
    };
    return instance.execute(arena, refs, source, request);
}

pub fn selectModel(session: *AppSession, role: model.Role, value: []const u8) !void {
    try (try ensure(session)).selectModel(session, role, value);
}

pub fn modelChoices(session: *AppSession, role: model.Role, choices: *std.ArrayList(model.ModelId)) !void {
    const catalog = maru.session.agent_model_catalog;
    choices.clearRetainingCapacity();
    try catalog.add(session.allocator, choices, .{});
    try catalog.add(session.allocator, choices, try model.ModelId.init(state(session).slot(role).selectedModel()));
    if (selectedProvider(session, role) == .claude) {
        for ([_][]const u8{ "sonnet", "opus", "haiku" }) |name| try catalog.add(session.allocator, choices, try model.ModelId.init(name));
        return;
    }
    var arena = std.heap.ArenaAllocator.init(session.allocator);
    defer arena.deinit();
    const temp = arena.allocator();
    const home = if (std.c.getenv("HOME")) |h| std.mem.span(h) else return;
    const codex_home = if (std.c.getenv("CODEX_HOME")) |h| std.mem.span(h) else try std.fmt.allocPrint(temp, "{s}/.codex", .{home});
    if (!std.fs.path.isAbsolute(codex_home)) return;
    const path = try std.fmt.allocPrint(temp, "{s}/models_cache.json", .{codex_home});
    const text = std.Io.Dir.cwd().readFileAlloc(session.io, path, temp, .limited(2 << 20)) catch return;
    catalog.append(session.allocator, choices, text) catch {};
}

fn runtimeFor(session: *AppSession, term: *root.Term) persistence.Runtime {
    var result: persistence.Runtime = .{};
    if (term.rt.ended_placeholder) {
        if (term.rt.ended_runtime_host_id.len == 32 and term.rt.ended_runtime_id.len == 32) {
            result.present = true;
            @memcpy(&result.host, term.rt.ended_runtime_host_id);
            @memcpy(&result.id, term.rt.ended_runtime_id);
        }
        return result;
    }
    if (!term.rt.live_initialized) return result;
    if (session.backendFor(term).sessionLeaderPid(term.rt.handle)) |pid| {
        result.leader = pid;
        if (origin.procInfo(pid)) |info| result.started_us = info.start_us;
        if (result.started_us == 0) if (origin.sessionChild(pid)) |child| {
            result.provider_pid = child.pid;
            result.provider_started_us = child.start_us;
        };
    }
    if (term.surface.remote != null) if (root.app_remote_backend) |*backend| {
        const id = backend.runtimeIdFor(term.rt.handle) orelse return result;
        const host = backend.runtimeHostId(term.rt.handle) orelse return result;
        _ = std.fmt.bufPrint(&result.host, "{x:0>32}", .{host}) catch return result;
        result.id = id;
        result.present = true;
    };
    return result;
}
fn processStopped(saved: persistence.Runtime) bool {
    const pid = if (saved.provider_pid > 1) saved.provider_pid else saved.leader;
    const started = if (saved.provider_pid > 1) saved.provider_started_us else saved.started_us;
    if (pid <= 1 or started == 0) return false;
    if (origin.procInfo(pid)) |info| return info.start_us != started or info.zombie;
    const rc = std.c.kill(pid, @fromBackingInt(@intCast(0)));
    return rc != 0 and std.posix.errno(rc) == .SRCH;
}
fn makeId(io: std.Io) [36]u8 {
    var random: [16]u8 = undefined;
    io.random(&random);
    const hex = std.fmt.bytesToHex(random, .lower);
    var id: [36]u8 = undefined;
    _ = std.fmt.bufPrint(&id, "{s}-{s}-{s}-{s}-{s}", .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32] }) catch unreachable;
    return id;
}
fn create(session: *AppSession, saved_id: ?[]const u8) !*Instance {
    const instance = try a.create(Instance);
    errdefer a.destroy(instance);
    instance.* = .{ .owner = session, .id = makeId(session.io) };
    if (saved_id) |id| {
        instance.previously_saved = true;
        if (!store_mod.validId(id)) return error.InvalidIdentity;
        for (id, &instance.id) |ch, *out| out.* = std.ascii.toLower(ch);
    }
    instance.store = try store_mod.open(session.io, a, &instance.id);
    errdefer if (instance.store) |*store| store.close();
    if (saved_id != null) if (instance.store) |*store| {
        const bytes = store.read(a, session.io, "state.json", persistence.max_bytes) catch |err| {
            instance.storage_fault = err;
            instance.loaded = false;
            instance.recovering = true;
            return instance;
        } orelse {
            instance.storage_fault = error.StateMissing;
            instance.loaded = false;
            instance.recovering = true;
            return instance;
        };
        defer a.free(bytes);
        const restored = persistence.decode(a, bytes) catch |err| {
            instance.storage_fault = err;
            instance.loaded = false;
            instance.recovering = true;
            return instance;
        };
        instance.hub = restored.hub;
        instance.runtimes = restored.runtimes;
        instance.armed = restored.armed;
        instance.recovering = true;
        instance.persisted_revision = instance.revision;
    };
    return instance;
}
pub fn identity(session: *AppSession) ![]const u8 {
    const instance = try ensure(session);
    instance.checkpoint() catch {};
    // Never bind an ordinary workspace to a brand-new hub whose initial file was
    // not committed. Its unacknowledged launch cannot have passed the ready gate.
    if (!instance.previously_saved and instance.storage_fault != null) return "";
    return &instance.id;
}
pub const Restore = struct {
    candidate: ?*Instance,
    pub fn discard(self: Restore) void {
        if (self.candidate) |instance| {
            instance.hub.deinit(a);
            instance.managed.deinit(a);
            if (instance.store) |*store| store.close();
            a.destroy(instance);
        }
    }
    pub fn commit(self: Restore, session: *AppSession) void {
        const instance = self.candidate orelse return;
        for (instances.items, 0..) |old, index| if (old.owner == session) {
            old.closing(session);
            a.destroy(old);
            instances.items[index] = instance;
            session.metal_dirty = true;
            return;
        };
        instances.appendAssumeCapacity(instance);
        session.metal_dirty = true;
    }
};
pub fn prepareRestore(session: *AppSession, id: []const u8) !Restore {
    if (find(session)) |instance| {
        if (instance.armed or instance.hub.active != null or instance.hub.slots[0].binding != null or instance.hub.slots[1].binding != null) return error.HubBusy;
    }
    if (id.len == 0) return .{ .candidate = null };
    if (!store_mod.validId(id)) return error.InvalidIdentity;
    try instances.ensureUnusedCapacity(a, 1);
    for (instances.items) |instance| {
        if (std.ascii.eqlIgnoreCase(&instance.id, id)) {
            if (instance.owner == session) return .{ .candidate = null };
            // A live duplicate is a workspace clone, never a second owner of the
            // same queue. Copy preferences into a fresh, stopped hub only.
            const candidate = try create(session, null);
            errdefer {
                candidate.closing(session);
                a.destroy(candidate);
            }
            for (&candidate.hub.slots, instance.hub.slots) |*out, source_slot| {
                out.provider = source_slot.provider;
                out.models = source_slot.models;
            }
            candidate.dirty();
            try candidate.checkpoint();
            return .{ .candidate = candidate };
        }
    }
    return .{ .candidate = try create(session, id) };
}

fn optionalTextEqual(left: ?[]const u8, right: ?[]const u8) bool {
    if (left) |text| return if (right) |other| std.mem.eql(u8, text, other) else false;
    return right == null;
}

pub fn recovering(session: *const AppSession) bool {
    return if (find(session)) |i| i.recovering else false;
}
pub fn storageError(session: *const AppSession) ?[]const u8 {
    return if (find(session)) |i| (if (i.storage_fault) |err| @errorName(err) else null) else null;
}

pub const UiTasks = struct {
    items: []const maru.chrome.components.agent_hub.TaskItem = &.{},
    selected: ?*const model.Task = null,
    next: ?u64 = null,
    unreadable: bool = false,
};
pub fn tasksForView(session: *AppSession, arena: std.mem.Allocator, before: ?u64, selected: ?u64) !UiTasks {
    const instance = try ensure(session);
    var items: std.ArrayList(maru.chrome.components.agent_hub.TaskItem) = .empty;
    var index = instance.hub.tasks.items.len;
    while (index > 0) {
        index -= 1;
        try items.append(arena, uiTask(instance, &instance.hub.tasks.items[index]));
    }
    var cursor = @min(before orelse instance.hub.next_task, instance.hub.next_task);
    var count: usize = 0;
    var scanned: usize = 0;
    var unreadable = false;
    while (cursor > 1 and count < 32 and scanned < 32 + model.max_tasks) : (scanned += 1) {
        cursor -= 1;
        if (instance.hub.task(cursor) != null) continue;
        const task = instance.lookupTask(arena, cursor) catch |err| switch (err) {
            error.TaskNotFound => continue,
            else => {
                unreadable = true;
                continue;
            },
        };
        try items.append(arena, uiTask(instance, task));
        count += 1;
    }
    const detail = if (selected) |id| instance.lookupTask(arena, id) catch null else null;
    if (detail) |task| {
        const included = for (items.items) |item| {
            if (item.id == task.id) break true;
        } else false;
        if (!included) try items.append(arena, uiTask(instance, task));
    }
    return .{ .items = items.items, .selected = detail, .next = if (cursor > 1) cursor else null, .unreadable = unreadable or (selected != null and detail == null) };
}
fn uiTask(instance: *Instance, task: *const model.Task) maru.chrome.components.agent_hub.TaskItem {
    const settled = instance.hub.active != task.id and task.status != .queued and task.status != .running and task.status != .cancelling;
    const mutable = !instance.recovering and instance.storage_fault == null;
    const retry_pending = for (instance.hub.tasks.items) |candidate| {
        if (candidate.retry_of == task.id and (candidate.status == .queued or candidate.status == .running or candidate.status == .cancelling)) break true;
    } else false;
    return .{
        .id = task.id,
        .title = task.title,
        .state = maru.i18n.t(if (!settled and (task.status == .succeeded or task.status == .failed)) .hub_finishing else switch (task.status) {
            .queued => .hub_waiting,
            .running => .hub_running,
            .cancelling => .hub_cancelling,
            .succeeded => .hub_succeeded,
            .failed => .hub_failed,
            .cancelled => .hub_cancelled,
        }),
        .can_cancel = instance.storage_fault == null and (task.status == .queued or task.status == .running),
        .can_retry = mutable and settled and !retry_pending and (task.status == .failed or task.status == .cancelled),
        .can_archive = mutable and settled and instance.hub.task(task.id) != null,
    };
}
pub fn userTaskAction(session: *AppSession, method: []const u8, id: ?u64) !void {
    const instance = try ensure(session);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    const params = if (id) |value| blk: {
        if (std.mem.eql(u8, method, "hub.retry")) break :blk try ops.json(temp, .{ .id = value, .key = try std.fmt.allocPrint(temp, "ui-retry-{d}-{d}", .{ value, instance.hub.next_task }) });
        break :blk try ops.json(temp, .{ .id = value });
    } else try ops.json(temp, .{});
    _ = try instance.execute(temp, &.{}, 0, .{ .id = .{ .number = 1 }, .method = method, .params = params });
}
