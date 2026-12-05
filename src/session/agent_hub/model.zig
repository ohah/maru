//! App-owned identities and the single supervisor task queue. No provider process or UI pointers
//! cross this boundary. A binding is supplied only after the platform verifies a live agent pane.
const std = @import("std");
pub const Provider = @import("../../agent_role.zig").Provider;
pub const Role = @import("../../agent_role.zig").Role;
pub const Phase = enum { stopped, starting, live, failed };
pub const Status = enum { queued, running, cancelling, succeeded, failed, cancelled };
pub const StopReason = enum { cancelled, agent_stopped, launch_failed };
pub const max_tasks = 64;
pub const max_workers = 8;
/// Product default; the pure Hub stays serial unless its caller configures it.
pub const default_concurrency = 2;
pub const max_targets = @import("scope.zig").max_targets;
pub const Scope = @import("scope.zig").Scope;
pub const EnqueueOptions = struct { scope: Scope = .{}, priority: i16 = 0 };
pub const max_text_bytes = 64 * 1024;
pub const max_id = 9_007_199_254_740_991;

pub const Binding = struct {
    surface: u64,
    incarnation: u64,
    pub fn eql(a: Binding, b: Binding) bool {
        return a.surface == b.surface and a.incarnation == b.incarnation;
    }
};
pub const Start = struct { role: Role, incarnation: u64 };
pub const ModelId = @import("../../agent_role.zig").ModelId;

pub const Slot = struct {
    provider: Provider = .claude,
    models: [2]ModelId = @splat(.{}),
    phase: Phase = .stopped,
    incarnation: u64 = 0,
    binding: ?Binding = null,
    pub fn selectedModel(self: *const Slot) []const u8 {
        return self.models[@backingInt(self.provider)].slice();
    }
};
pub const Lease = struct { task: u64, agent: Binding };
pub const Task = struct {
    id: u64,
    origin: Binding,
    key: []u8,
    title: []u8,
    prompt: []u8,
    status: Status = .queued,
    owner: ?Binding = null,
    result: ?[]u8 = null,
    stopped: ?StopReason = null,
    retry_of: ?u64 = null,
    scope: Scope = .{},
    priority: i16 = 0,
};

pub const Hub = struct {
    slots: [2]Slot = @splat(.{}),
    tasks: std.ArrayList(Task) = .empty,
    next_incarnation: u64 = 1,
    next_task: u64 = 1,
    // Slot zero preserves the original storage shape; each extra slot has its
    // own canonical binding and active task, never a second copy of task state.
    active: ?u64 = null,
    extra_slots: [max_workers - 1]Slot = @splat(.{}),
    extra_active: [max_workers - 1]?u64 = @splat(null),
    concurrency: u8 = 1,

    pub fn deinit(self: *Hub, a: std.mem.Allocator) void {
        for (self.tasks.items) |t| {
            a.free(t.key);
            a.free(t.title);
            a.free(t.prompt);
            if (t.result) |value| a.free(value);
        }
        self.tasks.deinit(a);
        self.* = undefined;
    }
    pub fn slot(self: *const Hub, role: Role) *const Slot {
        return &self.slots[@backingInt(role)];
    }
    pub fn task(self: *const Hub, id: u64) ?*const Task {
        for (self.tasks.items) |*t| if (t.id == id) return t;
        return null;
    }
    pub fn workerSlot(self: *const Hub, i: usize) *const Slot {
        std.debug.assert(i < max_workers);
        return if (i == 0) self.slot(.supervisor) else &self.extra_slots[i - 1];
    }
    pub fn workerSlotMut(self: *Hub, i: usize) *Slot {
        std.debug.assert(i < max_workers);
        return if (i == 0) &self.slots[1] else &self.extra_slots[i - 1];
    }
    pub fn activeAt(self: *const Hub, i: usize) ?u64 {
        return if (i == 0) self.active else self.extra_active[i - 1];
    }
    fn setActive(self: *Hub, i: usize, value: ?u64) void {
        if (i == 0) self.active = value else self.extra_active[i - 1] = value;
    }
    pub fn workerIndex(self: *const Hub, agent: Binding) ?usize {
        for (0..max_workers) |i| {
            const value = self.workerSlot(i);
            if (value.phase == .live and value.binding != null and value.binding.?.eql(agent)) return i;
        }
        return null;
    }
    pub fn activeCount(self: *const Hub) usize {
        var count: usize = 0;
        for (0..max_workers) |i| if (self.activeAt(i) != null) {
            count += 1;
        };
        return count;
    }
    pub fn startedCount(self: *const Hub) usize {
        var count: usize = 0;
        for (0..max_workers) |i| {
            const phase = self.workerSlot(i).phase;
            if (phase == .starting or phase == .live) count += 1;
        }
        return count;
    }
    pub fn isActive(self: *const Hub, id: u64) bool {
        for (0..max_workers) |i| if (self.activeAt(i) == id) return true;
        return false;
    }
    pub fn setConcurrency(self: *Hub, count: u8) !void {
        if (count == 0 or count > max_workers) return error.InvalidConcurrency;
        self.concurrency = count; // Reducing the limit never kills existing work.
    }
    fn current(self: *const Hub, role: Role, agent: Binding) bool {
        if (role == .supervisor) return self.workerIndex(agent) != null;
        const value = self.slot(role);
        return value.phase == .live and value.binding != null and value.binding.?.eql(agent);
    }
    fn index(self: *const Hub, id: u64) ?usize {
        for (self.tasks.items, 0..) |t, i| if (t.id == id) return i;
        return null;
    }
    /// Changing the next invocation never rewrites an active role's provider identity.
    pub fn selectProvider(self: *Hub, role: Role, provider: Provider) !void {
        const value = &self.slots[@backingInt(role)];
        if (value.phase == .live) return error.AlreadyRunning;
        if (value.phase == .starting) return error.AlreadyStarting;
        if (role == .supervisor and self.startedCount() != 0) return error.AlreadyRunning;
        value.provider = provider;
        value.phase = .stopped; // A newly selected invocation has not failed yet.
    }
    pub fn beginStart(self: *Hub, role: Role, provider: Provider) !Start {
        var value = &self.slots[@backingInt(role)];
        if (role == .supervisor) {
            if (self.startedCount() >= self.concurrency) return if (value.phase == .starting) error.AlreadyStarting else error.AlreadyRunning;
            value = for (0..max_workers) |i| {
                const candidate = self.workerSlotMut(i);
                if (candidate.phase != .starting and candidate.phase != .live) break candidate;
            } else return error.AlreadyRunning;
        }
        if (value.phase == .live) return error.AlreadyRunning;
        if (value.phase == .starting) return error.AlreadyStarting;
        if (self.next_incarnation > max_id) return error.IdExhausted;
        const incarnation = self.next_incarnation;
        self.next_incarnation += 1;
        const models = self.slot(role).models;
        value.* = .{ .provider = provider, .models = models, .phase = .starting, .incarnation = incarnation };
        return .{ .role = role, .incarnation = incarnation };
    }
    fn startingSlot(self: *Hub, start: Start) ?*Slot {
        if (start.role == .controller) return if (self.slots[0].incarnation == start.incarnation) &self.slots[0] else null;
        for (0..max_workers) |i| {
            const value = self.workerSlotMut(i);
            if (value.incarnation == start.incarnation) return value;
        }
        return null;
    }
    /// Keep a separate choice for each provider; switching away never loses it.
    pub fn selectModel(self: *Hub, role: Role, model: []const u8) !void {
        const value = &self.slots[@backingInt(role)];
        if (role == .supervisor and self.startedCount() != 0) return error.AlreadyRunning;
        if (value.phase == .live) return error.AlreadyRunning;
        if (value.phase == .starting) return error.AlreadyStarting;
        value.models[@backingInt(value.provider)] = try ModelId.init(model);
    }
    pub fn bind(self: *Hub, start: Start, surface: u64) !Binding {
        const value = self.startingSlot(start) orelse return error.StaleStart;
        if (value.phase != .starting or value.incarnation != start.incarnation) return error.StaleStart;
        if (surface == 0 or surface > max_id) return error.InvalidSurface;
        for (self.slots) |other| if (other.binding) |b| {
            if (b.surface == surface) return error.SurfaceAlreadyOwned;
        };
        for (self.extra_slots) |other| if (other.binding) |b| {
            if (b.surface == surface) return error.SurfaceAlreadyOwned;
        };
        const agent: Binding = .{ .surface = surface, .incarnation = start.incarnation };
        value.binding = agent;
        value.phase = .live;
        return agent;
    }
    pub fn failedStart(self: *Hub, start: Start) !void {
        const value = self.startingSlot(start) orelse return error.StaleStart;
        if (value.phase != .starting or value.incarnation != start.incarnation) return error.StaleStart;
        value.phase = .failed;
    }
    pub fn enqueue(self: *Hub, a: std.mem.Allocator, origin: Binding, key: []const u8, title: []const u8, prompt: []const u8) !u64 {
        return self.enqueueWith(a, origin, key, title, prompt, .{});
    }
    pub fn enqueueWith(self: *Hub, a: std.mem.Allocator, origin: Binding, key: []const u8, title: []const u8, prompt: []const u8, options: EnqueueOptions) !u64 {
        if (!options.scope.valid() or options.priority < -100 or options.priority > 100) return error.InvalidTargets;
        if (!self.current(.controller, origin)) return error.NotCurrentAgent;
        if (key.len == 0 or key.len > 128 or title.len > 256 or prompt.len == 0 or prompt.len > max_text_bytes or
            std.mem.indexOfScalar(u8, key, 0) != null or std.mem.indexOfScalar(u8, title, 0) != null or std.mem.indexOfScalar(u8, prompt, 0) != null or
            !std.unicode.utf8ValidateSlice(key) or !std.unicode.utf8ValidateSlice(title) or !std.unicode.utf8ValidateSlice(prompt)) return error.InvalidText;
        // A lost transport reply can be retried without scheduling the same action twice.
        for (self.tasks.items) |t| {
            if (!t.origin.eql(origin) or !std.mem.eql(u8, t.key, key)) continue;
            if (!std.mem.eql(u8, t.title, title) or !std.mem.eql(u8, t.prompt, prompt) or !t.scope.eql(options.scope) or t.priority != options.priority) return error.RequestConflict;
            return t.id;
        }
        if (self.tasks.items.len >= max_tasks) return error.QueueFull;
        if (self.next_task > max_id) return error.IdExhausted;
        const owned_key = try a.dupe(u8, key);
        errdefer a.free(owned_key);
        const owned_title = try a.dupe(u8, title);
        errdefer a.free(owned_title);
        const owned_prompt = try a.dupe(u8, prompt);
        errdefer a.free(owned_prompt);
        try self.tasks.ensureUnusedCapacity(a, 1);
        const id = self.next_task;
        self.tasks.appendAssumeCapacity(.{ .id = id, .origin = origin, .key = owned_key, .title = owned_title, .prompt = owned_prompt, .scope = options.scope, .priority = options.priority });
        self.next_task += 1;
        return id;
    }
    pub fn canClaim(self: *const Hub, id: u64) bool {
        const candidate = self.task(id) orelse return false;
        if (candidate.status != .queued or !candidate.scope.valid() or self.activeCount() >= self.concurrency) return false;
        for (0..max_workers) |i| if (self.activeAt(i)) |active_id| {
            const running = self.task(active_id) orelse return false;
            if (candidate.scope.conflicts(running.scope)) return false;
        };
        return true;
    }
    pub fn claimTask(self: *Hub, agent: Binding, id: u64) !Lease {
        const worker = self.workerIndex(agent) orelse return error.NotCurrentAgent;
        if (self.activeAt(worker) != null or !self.canClaim(id)) return error.SupervisorBusy;
        const t = &self.tasks.items[self.index(id) orelse return error.TaskNotFound];
        t.status = .running;
        t.owner = agent;
        self.setActive(worker, id);
        return .{ .task = id, .agent = agent };
    }
    pub fn claim(self: *Hub, agent: Binding) !?Lease {
        const worker = self.workerIndex(agent) orelse return error.NotCurrentAgent;
        if (self.activeAt(worker) != null) return error.SupervisorBusy;
        var next: ?*const Task = null;
        for (self.tasks.items) |*t| if (self.canClaim(t.id)) {
            if (next == null or t.priority > next.?.priority) next = t;
        };
        return if (next) |t| try self.claimTask(agent, t.id) else null;
    }
    /// Native startup failed before a lease existed. No allocation is needed under OOM.
    pub fn failedLaunch(self: *Hub, id: u64) !void {
        const t = &self.tasks.items[self.index(id) orelse return error.TaskNotFound];
        if (t.status != .queued) return error.TaskActive;
        t.status = .failed;
        t.stopped = .launch_failed;
    }
    pub fn finish(self: *Hub, a: std.mem.Allocator, lease: Lease, result: []const u8, succeeded: bool) !void {
        if (!self.current(.supervisor, lease.agent)) return error.NotCurrentAgent;
        const t = &self.tasks.items[self.index(lease.task) orelse return error.StaleLease];
        if (self.activeAt(self.workerIndex(lease.agent) orelse return error.NotCurrentAgent) != lease.task or t.owner == null or !t.owner.?.eql(lease.agent)) return error.StaleLease;
        if (t.status == .cancelling) return error.CancellationPending;
        if (t.status != .running) return error.StaleLease;
        if (result.len > max_text_bytes or !std.unicode.utf8ValidateSlice(result)) return error.InvalidText;
        // Allocation precedes commit: OOM must leave the running lease available for retry.
        const owned = try a.dupe(u8, result);
        t.result = owned;
        t.status = if (succeeded) .succeeded else .failed;
        // A report is not proof that the provider (or its child commands) has stopped.
        // Native process observation releases this slot; the completed lease cannot mutate.
    }
    pub fn cancel(self: *Hub, origin: Binding, id: u64) !bool {
        if (!self.current(.controller, origin)) return error.NotCurrentAgent;
        return self.cancelFromUser(id);
    }
    /// The native UI owns this entry point. RPC callers must use the verified controller path.
    /// A stopped controller must never prevent the user from cancelling its queued work.
    pub fn cancelFromUser(self: *Hub, id: u64) !bool {
        const t = &self.tasks.items[self.index(id) orelse return error.TaskNotFound];
        if (t.status == .cancelled or t.status == .cancelling) return false;
        if (t.status != .queued and t.status != .running) return error.TaskFinished;
        // Cancellation requests do not release the writer. The supervisor must acknowledge
        // that its current operation stopped, or its verified process must actually end.
        t.status = if (t.status == .running) .cancelling else .cancelled;
        t.stopped = .cancelled;
        return true;
    }
    /// Check immediately before executing a queued pane mutation, not just when receiving it.
    /// Cancellation revokes new operations while retaining the active slot until stop is proved.
    pub fn authorizeMutation(self: *const Hub, lease: Lease) !void {
        if (!self.current(.supervisor, lease.agent)) return error.NotCurrentAgent;
        const t = self.task(lease.task) orelse return error.StaleLease;
        if (self.activeAt(self.workerIndex(lease.agent) orelse return error.NotCurrentAgent) != lease.task or t.owner == null or !t.owner.?.eql(lease.agent)) return error.StaleLease;
        if (t.status == .cancelling) return error.CancellationPending;
        if (t.status != .running) return error.StaleLease;
    }
    pub fn acknowledgeCancel(self: *Hub, lease: Lease) !void {
        if (!self.current(.supervisor, lease.agent)) return error.NotCurrentAgent;
        const t = &self.tasks.items[self.index(lease.task) orelse return error.StaleLease];
        if (self.activeAt(self.workerIndex(lease.agent) orelse return error.NotCurrentAgent) != lease.task or t.status != .cancelling or t.owner == null or !t.owner.?.eql(lease.agent)) return error.StaleLease;
        t.status = .cancelled;
        // An acknowledgement revokes writes, but only native exit releases the target lock.
    }
    /// Native-only quiescence notification. Never expose this as an agent's self-reported RPC.
    pub fn workerExited(self: *Hub, lease: Lease) !void {
        if (!self.current(.supervisor, lease.agent)) return error.NotCurrentAgent;
        const t = &self.tasks.items[self.index(lease.task) orelse return error.StaleLease];
        if (self.activeAt(self.workerIndex(lease.agent) orelse return error.NotCurrentAgent) != lease.task or t.owner == null or !t.owner.?.eql(lease.agent)) return error.StaleLease;
        if (t.status == .running or t.status == .cancelling) {
            const cancelled = t.status == .cancelling;
            t.status = if (cancelled) .cancelled else .failed;
            t.stopped = if (cancelled) .cancelled else .agent_stopped;
        }
        self.setActive(self.workerIndex(lease.agent).?, null);
    }
    pub fn agentStopped(self: *Hub, role: Role, agent: Binding) bool {
        if (!self.current(role, agent)) return false;
        const worker = if (role == .supervisor) self.workerIndex(agent).? else 0;
        const value = if (role == .supervisor) self.workerSlotMut(worker) else &self.slots[0];
        if (role == .supervisor) {
            if (self.activeAt(worker)) |id| {
                if (self.index(id)) |i| {
                    const t = &self.tasks.items[i];
                    if (t.status == .running or t.status == .cancelling) {
                        const cancelled = t.status == .cancelling;
                        t.status = if (cancelled) .cancelled else .failed;
                        t.stopped = if (cancelled) .cancelled else .agent_stopped;
                    }
                }
                self.setActive(worker, null);
            }
        }
        value.binding = null;
        value.phase = .stopped;
        return true;
    }
    pub fn retarget(self: *Hub, id: u64, scope: Scope) !void {
        if (!scope.valid()) return error.InvalidTargets;
        const index_value = self.index(id) orelse return error.TaskNotFound;
        if (self.tasks.items[index_value].status != .queued or self.isActive(id)) return error.TaskActive;
        self.tasks.items[index_value].scope = scope;
    }
    pub fn setPriority(self: *Hub, id: u64, priority: i16) !void {
        if (priority < -100 or priority > 100) return error.InvalidPriority;
        const t = &self.tasks.items[self.index(id) orelse return error.TaskNotFound];
        if (t.status != .queued) return error.TaskActive;
        t.priority = priority;
    }
    /// Moving before a task joins its priority band; moving to the tail joins
    /// the lowest band. Existing running jobs and their locks never change.
    pub fn reorder(self: *Hub, id: u64, before: ?u64) !void {
        const from = self.index(id) orelse return error.TaskNotFound;
        if (self.tasks.items[from].status != .queued) return error.TaskActive;
        if (before == id) return;
        var priority = self.tasks.items[from].priority;
        if (before) |target| {
            const to = self.index(target) orelse return error.TaskNotFound;
            if (self.tasks.items[to].status != .queued) return error.TaskActive;
            priority = self.tasks.items[to].priority;
        } else {
            for (self.tasks.items) |other| {
                if (other.status == .queued and other.id != id) priority = @min(priority, other.priority);
            }
        }
        var moved = self.tasks.orderedRemove(from);
        moved.priority = priority;
        if (before) |target| self.tasks.insertAssumeCapacity(self.index(target).?, moved) else self.tasks.appendAssumeCapacity(moved);
    }
    pub fn forget(self: *Hub, a: std.mem.Allocator, id: u64) !void {
        if (self.isActive(id)) return error.TaskActive;
        const i = self.index(id) orelse return error.TaskNotFound;
        if (self.tasks.items[i].status == .queued or self.tasks.items[i].status == .running or self.tasks.items[i].status == .cancelling) return error.TaskActive;
        const t = self.tasks.orderedRemove(i);
        a.free(t.key);
        a.free(t.title);
        a.free(t.prompt);
        if (t.result) |value| a.free(value);
    }
    /// Retrying is a new explicitly requested job. A pending retry of the same job
    /// is returned instead of creating a second writer from a double click.
    pub fn retry(self: *Hub, a: std.mem.Allocator, previous: *const Task, key: []const u8) !u64 {
        if (!previous.scope.valid() or previous.priority < -100 or previous.priority > 100) return error.InvalidTargets;
        if (self.isActive(previous.id) or (previous.status != .failed and previous.status != .cancelled)) return error.TaskActive;
        if (key.len == 0 or key.len > 128 or std.mem.indexOfScalar(u8, key, 0) != null or !std.unicode.utf8ValidateSlice(key)) return error.InvalidText;
        const origin = self.slot(.controller).binding orelse previous.origin;
        for (self.tasks.items) |queued| {
            if (queued.retry_of == previous.id and (queued.status == .queued or queued.status == .running or queued.status == .cancelling)) return queued.id;
            if (queued.origin.eql(origin) and std.mem.eql(u8, queued.key, key)) {
                if (queued.retry_of == previous.id) return queued.id;
                return error.RequestConflict;
            }
        }
        if (self.tasks.items.len >= max_tasks) return error.QueueFull;
        if (self.next_task > max_id) return error.IdExhausted;
        const owned_key = try a.dupe(u8, key);
        errdefer a.free(owned_key);
        const title = try a.dupe(u8, previous.title);
        errdefer a.free(title);
        const prompt = try a.dupe(u8, previous.prompt);
        errdefer a.free(prompt);
        const id = self.next_task;
        try self.tasks.append(a, .{ .id = id, .origin = origin, .key = owned_key, .title = title, .prompt = prompt, .retry_of = previous.id, .scope = previous.scope, .priority = previous.priority });
        self.next_task += 1;
        return id;
    }
};

test "agent hub remembers a separate model per role and provider across start and stop" {
    var h: Hub = .{};
    defer h.deinit(std.testing.allocator);
    try h.selectModel(.controller, "sonnet");
    try h.selectProvider(.controller, .codex);
    try std.testing.expectEqualStrings("", h.slot(.controller).selectedModel());
    try h.selectModel(.controller, "custom/model:v2");
    try h.selectProvider(.controller, .claude);
    try std.testing.expectEqualStrings("sonnet", h.slot(.controller).selectedModel());
    const controller = try boot(&h, .controller, 10);
    // boot selects Codex; its previous choice must survive allocation of an incarnation.
    try std.testing.expectEqualStrings("custom/model:v2", h.slot(.controller).selectedModel());
    try std.testing.expectError(error.AlreadyRunning, h.selectModel(.controller, "haiku"));
    try std.testing.expect(h.agentStopped(.controller, controller));
    try h.selectModel(.controller, "");
    try std.testing.expectEqualStrings("", h.slot(.controller).selectedModel());
    try std.testing.expectEqualStrings("", h.slot(.supervisor).selectedModel());
    for ([_][]const u8{ "-flag", "a b", "a\x00b", "x\n", "$(echo x)", "한글" }) |invalid| {
        try std.testing.expectError(error.InvalidModel, h.selectModel(.controller, invalid));
        try std.testing.expectEqualStrings("", h.slot(.controller).selectedModel());
    }
    try std.testing.expectError(error.InvalidModel, ModelId.init(&@as([129]u8, @splat('x'))));
}

fn retryAllocations(a: std.mem.Allocator) !void {
    var hub: Hub = .{};
    defer hub.deinit(a);
    const controller = try boot(&hub, .controller, 10);
    const id = try hub.enqueue(a, controller, "original", "Retry", "work");
    _ = try hub.cancelFromUser(id);
    const previous = hub.task(id).?;
    const retry_id = try hub.retry(a, previous, "retry-key");
    try std.testing.expect(retry_id != id);
    try std.testing.expectEqual(id, hub.task(retry_id).?.retry_of.?);
    try std.testing.expectEqual(retry_id, try hub.retry(a, hub.task(id).?, "another-double-click"));
    const supervisor = try boot(&hub, .supervisor, 20);
    const lease = (try hub.claim(supervisor)).?;
    try std.testing.expectError(error.TaskActive, hub.retry(a, hub.task(retry_id).?, "while-running"));
    try hub.finish(a, lease, "failed", false);
    try std.testing.expectError(error.TaskActive, hub.retry(a, hub.task(retry_id).?, "before-exit"));
    try hub.workerExited(lease);
    _ = try hub.retry(a, hub.task(retry_id).?, "after-exit");
}
test "agent hub retry preserves failures and deduplicates pending retries across allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, retryAllocations, .{});
}

test "agent hub failed launch terminalizes only its queued task without disturbing a writer" {
    const a = std.testing.allocator;
    var h: Hub = .{};
    defer h.deinit(a);
    const controller = try boot(&h, .controller, 10);
    const supervisor = try boot(&h, .supervisor, 20);
    const first = try h.enqueue(a, controller, "one", "First", "work");
    const second = try h.enqueue(a, controller, "two", "Second", "work");
    const lease = (try h.claim(supervisor)).?;
    try std.testing.expectError(error.TaskActive, h.failedLaunch(first));
    try h.failedLaunch(second);
    try std.testing.expectEqual(StopReason.launch_failed, h.task(second).?.stopped.?);
    try std.testing.expectEqual(Status.failed, h.task(second).?.status);
    try std.testing.expectEqual(first, h.active.?);
    try h.finish(a, lease, "done", true);
    try h.workerExited(lease);
    try std.testing.expect((try h.claim(supervisor)) == null);
}

fn boot(h: *Hub, role: Role, surface: u64) !Binding {
    return h.bind(try h.beginStart(role, .codex), surface);
}
test "agent hub native cancellation survives controller exit and fences delayed mutations" {
    const a = std.testing.allocator;
    var h: Hub = .{};
    defer h.deinit(a);
    const c = try boot(&h, .controller, 10);
    const s = try boot(&h, .supervisor, 20);
    const id = try h.enqueue(a, c, "one", "Task", "Do work");
    const lease = (try h.claim(s)).?;
    try h.authorizeMutation(lease);
    try std.testing.expect(h.agentStopped(.controller, c));
    try std.testing.expectError(error.NotCurrentAgent, h.cancel(c, id));
    try std.testing.expect(try h.cancelFromUser(id));
    try std.testing.expectError(error.CancellationPending, h.authorizeMutation(lease));
    try std.testing.expectError(error.SupervisorBusy, h.claim(s));
    try h.acknowledgeCancel(lease);
    try std.testing.expectError(error.StaleLease, h.authorizeMutation(lease));
}
test "agent hub reported completion retains writer until native worker exit" {
    const a = std.testing.allocator;
    var h: Hub = .{};
    defer h.deinit(a);
    const c = try boot(&h, .controller, 10);
    const s = try boot(&h, .supervisor, 20);
    _ = try h.enqueue(a, c, "one", "First", "Work");
    _ = try h.enqueue(a, c, "two", "Second", "Work");
    const lease = (try h.claim(s)).?;
    try h.finish(a, lease, "Reported done", true);
    try std.testing.expectError(error.SupervisorBusy, h.claim(s));
    try std.testing.expectError(error.StaleLease, h.authorizeMutation(lease));
    try std.testing.expectError(error.TaskActive, h.forget(a, lease.task));
    try h.workerExited(lease);
    try std.testing.expectEqual(Status.succeeded, h.task(lease.task).?.status);
    const next = (try h.claim(s)).?;
    try std.testing.expectError(error.StaleLease, h.workerExited(lease));
    try std.testing.expectEqual(next.task, h.active.?);
}
test "agent hub binds two distinct role surfaces and rejects duplicate starts" {
    var h: Hub = .{};
    defer h.deinit(std.testing.allocator);
    const c = try boot(&h, .controller, 10);
    try std.testing.expectError(error.AlreadyRunning, h.beginStart(.controller, .claude));
    const s = try h.beginStart(.supervisor, .claude);
    try std.testing.expectError(error.AlreadyStarting, h.beginStart(.supervisor, .codex));
    try std.testing.expectError(error.SurfaceAlreadyOwned, h.bind(s, c.surface));
    _ = try h.bind(s, 20);
    try std.testing.expectEqual(Provider.claude, h.slot(.supervisor).provider);
}
test "agent hub late startup cannot bind or fail a newer incarnation" {
    var h: Hub = .{};
    defer h.deinit(std.testing.allocator);
    const old = try h.beginStart(.controller, .codex);
    try h.failedStart(old);
    const fresh = try h.beginStart(.controller, .claude);
    try std.testing.expectError(error.StaleStart, h.bind(old, 10));
    try std.testing.expectError(error.StaleStart, h.failedStart(old));
    try std.testing.expectError(error.InvalidSurface, h.bind(fresh, 0));
    _ = try h.bind(fresh, 10);
    try std.testing.expectError(error.StaleStart, h.bind(fresh, 11));
}
test "agent hub FIFO has one writer and retries preserve request identity" {
    const a = std.testing.allocator;
    var h: Hub = .{};
    defer h.deinit(a);
    const c = try boot(&h, .controller, 10);
    const s = try boot(&h, .supervisor, 20);
    const first = try h.enqueue(a, c, "r1", "first", "inspect panes");
    const second = try h.enqueue(a, c, "r2", "second", "run tests");
    try std.testing.expectEqual(first, try h.enqueue(a, c, "r1", "first", "inspect panes"));
    try std.testing.expectEqual(@as(usize, 2), h.tasks.items.len);
    try std.testing.expectError(error.RequestConflict, h.enqueue(a, c, "r1", "first", "different"));
    const lease = (try h.claim(s)).?;
    try std.testing.expectEqual(first, lease.task);
    try std.testing.expectError(error.SupervisorBusy, h.claim(s));
    try h.finish(a, lease, "done", true);
    try h.workerExited(lease);
    try std.testing.expectEqual(second, (try h.claim(s)).?.task);
}
test "agent hub cancellation rejects a late success without finishing the next job" {
    const a = std.testing.allocator;
    var h: Hub = .{};
    defer h.deinit(a);
    const c = try boot(&h, .controller, 10);
    const s = try boot(&h, .supervisor, 20);
    const first = try h.enqueue(a, c, "r1", "first", "one");
    const second = try h.enqueue(a, c, "r2", "second", "two");
    const stale = (try h.claim(s)).?;
    try std.testing.expect(try h.cancel(c, first));
    try std.testing.expectError(error.SupervisorBusy, h.claim(s));
    try std.testing.expectError(error.CancellationPending, h.finish(a, stale, "late success", true));
    try std.testing.expectEqual(Status.cancelling, h.task(first).?.status);
    try std.testing.expect(!try h.cancel(c, first));
    try h.acknowledgeCancel(stale);
    try std.testing.expectError(error.SupervisorBusy, h.claim(s));
    try h.workerExited(stale);
    const fresh = (try h.claim(s)).?;
    try std.testing.expectError(error.StaleLease, h.finish(a, stale, "late", true));
    try std.testing.expectEqual(second, h.active.?);
    try h.finish(a, fresh, "failed", false);
    try std.testing.expectEqual(Status.failed, h.task(second).?.status);
    try std.testing.expectEqual(Status.cancelled, h.task(first).?.status);
}
test "agent hub stopping supervisor fails its job and rejects a recycled surface identity" {
    const a = std.testing.allocator;
    var h: Hub = .{};
    defer h.deinit(a);
    const c = try boot(&h, .controller, 10);
    const old = try boot(&h, .supervisor, 20);
    const id = try h.enqueue(a, c, "r1", "work", "inspect");
    const lease = (try h.claim(old)).?;
    try std.testing.expect(h.agentStopped(.supervisor, old));
    const fresh = try boot(&h, .supervisor, 20);
    try std.testing.expect(!h.agentStopped(.supervisor, old));
    try std.testing.expectError(error.NotCurrentAgent, h.claim(old));
    try std.testing.expectError(error.NotCurrentAgent, h.finish(a, lease, "late", true));
    try std.testing.expectEqual(Status.failed, h.task(id).?.status);
    try std.testing.expectEqual(StopReason.agent_stopped, h.task(id).?.stopped.?);
    try std.testing.expect((try h.claim(fresh)) == null);
}
test "agent hub controller restart preserves queued work and rejects stale submitters" {
    const a = std.testing.allocator;
    var h: Hub = .{};
    defer h.deinit(a);
    const old = try boot(&h, .controller, 10);
    const id = try h.enqueue(a, old, "r1", "work", "inspect");
    try std.testing.expect(h.agentStopped(.controller, old));
    const fresh = try boot(&h, .controller, 10);
    try std.testing.expectError(error.NotCurrentAgent, h.enqueue(a, old, "r2", "bad", "late"));
    try std.testing.expect(try h.cancel(fresh, id));
}
test "agent hub bounded queue and explicit retirement never reuse task ids" {
    const a = std.testing.allocator;
    var h: Hub = .{};
    defer h.deinit(a);
    const c = try boot(&h, .controller, 10);
    var key: [32]u8 = undefined;
    for (0..max_tasks) |i| _ = try h.enqueue(a, c, try std.fmt.bufPrint(&key, "r{d}", .{i}), "work", "inspect");
    try std.testing.expectError(error.QueueFull, h.enqueue(a, c, "overflow", "work", "inspect"));
    try std.testing.expectError(error.TaskActive, h.forget(a, 1));
    _ = try h.cancel(c, 1);
    try h.forget(a, 1);
    try std.testing.expectEqual(@as(u64, max_tasks + 1), try h.enqueue(a, c, "fresh", "work", "inspect"));
    try std.testing.expect(h.task(1) == null);
}
test "agent hub identifiers exhaust instead of wrapping and invalid text preserves state" {
    const a = std.testing.allocator;
    var h: Hub = .{};
    defer h.deinit(a);
    const c = try boot(&h, .controller, 10);
    try std.testing.expectError(error.InvalidText, h.enqueue(a, c, "", "work", "x"));
    try std.testing.expectError(error.InvalidText, h.enqueue(a, c, "key", "work", "\xff"));
    try std.testing.expectError(error.InvalidText, h.enqueue(a, c, "key", "work", "a\x00b"));
    try std.testing.expectEqual(@as(usize, 0), h.tasks.items.len);
    h.next_task = max_id;
    try std.testing.expectEqual(@as(u64, max_id), try h.enqueue(a, c, "last", "work", "inspect"));
    try std.testing.expectError(error.IdExhausted, h.enqueue(a, c, "extra", "work", "inspect"));
    h.next_incarnation = max_id + 1;
    try std.testing.expectError(error.IdExhausted, h.beginStart(.supervisor, .codex));
}
fn allocationCase(a: std.mem.Allocator) anyerror!void {
    var h: Hub = .{};
    defer h.deinit(a);
    const c = try boot(&h, .controller, 10);
    const s = try boot(&h, .supervisor, 20);
    _ = h.enqueue(a, c, "key", "work", "request") catch |err| {
        try std.testing.expectEqual(@as(usize, 0), h.tasks.items.len);
        try std.testing.expectEqual(@as(u64, 1), h.next_task);
        return err;
    };
    const lease = (try h.claim(s)).?;
    h.finish(a, lease, "result", true) catch |err| {
        try std.testing.expectEqual(lease.task, h.active.?);
        try std.testing.expectEqual(Status.running, h.task(lease.task).?.status);
        return err;
    };
}
test "agent hub allocation failures preserve queue and running ownership" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationCase, .{});
}

test "agent hub provider selection defaults to Claude and cannot rewrite live identities" {
    var h: Hub = .{};
    defer h.deinit(std.testing.allocator);
    for ([_]Role{ .controller, .supervisor }, 0..) |role, i| {
        try std.testing.expectEqual(Provider.claude, h.slot(role).provider);
        try h.selectProvider(role, .codex);
        try std.testing.expectEqual(Provider.codex, h.slot(role).provider);
        const ticket = try h.beginStart(role, h.slot(role).provider);
        try std.testing.expectError(error.AlreadyStarting, h.selectProvider(role, .claude));
        const bound = try h.bind(ticket, i + 1);
        try std.testing.expectError(error.AlreadyRunning, h.selectProvider(role, .claude));
        try std.testing.expectEqual(Provider.codex, h.slot(role).provider);
        _ = h.agentStopped(role, bound);
        try h.selectProvider(role, .claude);
    }
    const ticket = try h.beginStart(.controller, .codex);
    try h.failedStart(ticket);
    try h.selectProvider(.controller, .claude);
    try std.testing.expectEqual(Phase.stopped, h.slot(.controller).phase);
    try std.testing.expectEqual(Provider.claude, h.slot(.supervisor).provider);
}

test "agent hub parallel disjoint targets retain locks through report and cancellation" {
    const a = std.testing.allocator;
    var h: Hub = .{};
    defer h.deinit(a);
    try h.setConcurrency(2);
    const c = try boot(&h, .controller, 10);
    const s1 = try boot(&h, .supervisor, 20);
    const s2 = try boot(&h, .supervisor, 30);
    const one = try h.enqueueWith(a, c, "one", "One", "work", .{ .scope = try Scope.init(&.{1}) });
    const two = try h.enqueueWith(a, c, "two", "Two", "work", .{ .scope = try Scope.init(&.{2}) });
    const conflict = try h.enqueueWith(a, c, "three", "Three", "work", .{ .scope = try Scope.init(&.{1}) });
    const l1 = try h.claimTask(s1, one);
    try std.testing.expectError(error.SupervisorBusy, h.claimTask(s2, conflict));
    const l2 = try h.claimTask(s2, two);
    try std.testing.expectEqual(@as(usize, 2), h.activeCount());
    try h.finish(a, l1, "done", true);
    try std.testing.expect(!h.canClaim(conflict));
    try std.testing.expectError(error.StaleLease, h.authorizeMutation(l1));
    try h.workerExited(l1);
    const l3 = try h.claimTask(s1, conflict);
    try std.testing.expect(try h.cancelFromUser(conflict));
    try h.acknowledgeCancel(l3);
    try std.testing.expect(h.isActive(conflict));
    try h.setConcurrency(1);
    try h.authorizeMutation(l2);
    try std.testing.expectEqual(@as(usize, 2), h.activeCount());
    try h.workerExited(l3);
    try std.testing.expect(h.agentStopped(.supervisor, s1));
    try h.authorizeMutation(l2);
    try std.testing.expectError(error.NotCurrentAgent, h.finish(a, l1, "stale", true));
}

test "agent hub exclusive work and resource changes cannot bypass queued task identity" {
    const a = std.testing.allocator;
    var h: Hub = .{};
    defer h.deinit(a);
    try h.setConcurrency(2);
    const c = try boot(&h, .controller, 10);
    const s1 = try boot(&h, .supervisor, 20);
    const s2 = try boot(&h, .supervisor, 30);
    const one = try h.enqueueWith(a, c, "one", "One", "work", .{ .scope = try Scope.init(&.{1}) });
    try std.testing.expectError(error.RequestConflict, h.enqueueWith(a, c, "one", "One", "work", .{ .scope = try Scope.init(&.{2}) }));
    const global = try h.enqueue(a, c, "global", "Global", "work");
    const lease = try h.claimTask(s1, one);
    try std.testing.expectError(error.SupervisorBusy, h.claimTask(s2, global));
    try h.workerExited(lease);
    _ = try h.claimTask(s2, global);
    try std.testing.expect(!h.canClaim(one));
    try std.testing.expectError(error.InvalidConcurrency, h.setConcurrency(0));
    try std.testing.expectError(error.InvalidConcurrency, h.setConcurrency(max_workers + 1));
}

test "agent hub worker slots are bounded and cannot reuse a live surface" {
    const a = std.testing.allocator;
    var h: Hub = .{};
    defer h.deinit(a);
    try h.setConcurrency(max_workers);
    for (0..max_workers) |i| {
        _ = try boot(&h, .supervisor, 100 + i);
    }
    try std.testing.expectEqual(@as(usize, max_workers), h.startedCount());
    try std.testing.expectError(error.AlreadyRunning, h.beginStart(.supervisor, .claude));
    try std.testing.expect(h.agentStopped(.supervisor, h.workerSlot(7).binding.?));
    const ticket = try h.beginStart(.supervisor, .claude);
    try std.testing.expectError(error.SurfaceAlreadyOwned, h.bind(ticket, 100));
    try h.failedStart(ticket);
}

test "agent hub queued priority and order never rewrite running leases" {
    const a = std.testing.allocator;
    var h: Hub = .{};
    defer h.deinit(a);
    const c = try boot(&h, .controller, 10);
    const worker = try boot(&h, .supervisor, 20);
    const low = try h.enqueue(a, c, "low", "Low", "work");
    const high = try h.enqueueWith(a, c, "high", "High", "work", .{ .priority = 10 });
    const last = try h.enqueueWith(a, c, "last", "Last", "work", .{ .priority = 10 });
    try h.reorder(last, high);
    const lease = (try h.claim(worker)).?;
    try std.testing.expectEqual(last, lease.task);
    try std.testing.expectError(error.TaskActive, h.setPriority(last, 100));
    try std.testing.expectError(error.TaskActive, h.reorder(last, null));
    try h.setPriority(low, 20);
    try h.workerExited(lease);
    try std.testing.expectEqual(low, (try h.claim(worker)).?.task);
}
