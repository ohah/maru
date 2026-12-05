//! Durable bytes are data, never role credentials. Native recovery must match an
//! exact live host/runtime before reusing a saved incarnation or writer lease.
const std = @import("std");
const model = @import("model.zig");
// A valid control byte expands to six JSON bytes. Read limits must admit what
// the bounded model can write, including both maximum prompt and result.
pub const max_task_bytes = (model.max_text_bytes * 2 + 128 + 256) * 6 + 8192;
pub const max_bytes = max_task_bytes * model.max_tasks + 32 * 1024;
pub const Runtime = struct {
    present: bool = false,
    leader: i32 = 0,
    started_us: u64 = 0,
    provider_pid: i32 = 0,
    provider_started_us: u64 = 0,
    host: [32]u8 = @splat(0),
    id: [32]u8 = @splat(0),
};
const Slot = struct {
    provider: model.Provider,
    models: [2][]const u8,
    phase: model.Phase,
    incarnation: u64,
    binding: ?model.Binding,
};
const Wire = struct {
    version: u8 = 2,
    slots: [2]Slot,
    tasks: []const model.Task,
    next_incarnation: u64,
    next_task: u64,
    active: ?u64,
    runtimes: [2]Runtime,
    armed: bool = false,
    concurrency: ?u8 = null,
    extra_slots: ?[model.max_workers - 1]Slot = null,
    extra_active: ?[model.max_workers - 1]?u64 = null,
    extra_runtimes: ?[model.max_workers - 1]Runtime = null,
};
pub const Restored = struct {
    hub: model.Hub,
    runtimes: [2]Runtime,
    extra_runtimes: [model.max_workers - 1]Runtime = @splat(.{}),
    armed: bool,
    pub fn deinit(self: *Restored, a: std.mem.Allocator) void {
        self.hub.deinit(a);
        self.* = undefined;
    }
};
pub const Extras = struct { runtimes: [2]Runtime = @splat(.{}), extra_runtimes: [model.max_workers - 1]Runtime = @splat(.{}), armed: bool = false };
pub fn encode(a: std.mem.Allocator, hub: *const model.Hub, extras: Extras) ![]u8 {
    var slots: [2]Slot = undefined;
    for (&hub.slots, &slots) |*slot, *saved| saved.* = .{
        .provider = slot.provider,
        .models = .{ slot.models[0].slice(), slot.models[1].slice() },
        .phase = slot.phase,
        .incarnation = slot.incarnation,
        .binding = slot.binding,
    };
    var extra_slots: [model.max_workers - 1]Slot = undefined;
    for (hub.extra_slots, &extra_slots) |slot, *saved| saved.* = .{ .provider = slot.provider, .models = .{ slot.models[0].slice(), slot.models[1].slice() }, .phase = slot.phase, .incarnation = slot.incarnation, .binding = slot.binding };
    return std.json.Stringify.valueAlloc(a, Wire{
        .slots = slots,
        .tasks = hub.tasks.items,
        .next_incarnation = hub.next_incarnation,
        .next_task = hub.next_task,
        .active = hub.active,
        .runtimes = extras.runtimes,
        .armed = extras.armed,
        .concurrency = hub.concurrency,
        .extra_slots = extra_slots,
        .extra_active = hub.extra_active,
        .extra_runtimes = extras.extra_runtimes,
    }, .{});
}
fn bindingValid(binding: model.Binding) bool {
    return binding.surface > 0 and binding.surface <= model.max_id and binding.incarnation > 0 and binding.incarnation <= model.max_id;
}
fn textValid(text: []const u8, limit: usize) bool {
    return text.len <= limit and std.unicode.utf8ValidateSlice(text) and std.mem.indexOfScalar(u8, text, 0) == null;
}
fn decodeSlot(slot: Slot, runtime: Runtime, next: u64) !model.Slot {
    if (slot.incarnation >= next or (slot.phase != .stopped and slot.incarnation == 0)) return error.InvalidState;
    if (slot.binding) |bound| {
        if (!bindingValid(bound) or bound.incarnation != slot.incarnation or slot.phase != .live) return error.InvalidState;
    } else if (slot.phase == .live) return error.InvalidState;
    if (runtime.leader < 0 or runtime.leader == 1 or (runtime.leader == 0 and runtime.started_us != 0) or
        runtime.provider_pid < 0 or runtime.provider_pid == 1 or
        (runtime.provider_pid == 0) != (runtime.provider_started_us == 0)) return error.InvalidState;
    if (runtime.present) for (runtime.host ++ runtime.id) |ch| {
        if (!std.ascii.isHex(ch)) return error.InvalidState;
    };
    return .{ .provider = slot.provider, .models = .{ try model.ModelId.init(slot.models[0]), try model.ModelId.init(slot.models[1]) }, .phase = slot.phase, .incarnation = slot.incarnation, .binding = slot.binding };
}
pub fn decode(a: std.mem.Allocator, bytes: []const u8) !Restored {
    if (bytes.len > max_bytes) return error.InvalidState;
    const parsed = try std.json.parseFromSlice(Wire, a, bytes, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    const wire = parsed.value;
    if ((wire.version != 1 and wire.version != 2) or wire.tasks.len > model.max_tasks or wire.next_incarnation == 0 or
        wire.next_incarnation > model.max_id + 1 or wire.next_task == 0 or wire.next_task > model.max_id + 1) return error.InvalidState;
    if (wire.version == 2 and (wire.extra_slots == null or wire.extra_active == null or wire.extra_runtimes == null or wire.concurrency == null)) return error.InvalidState;
    if (wire.version == 1 and (wire.extra_slots != null or wire.extra_active != null or wire.extra_runtimes != null or wire.concurrency != null)) return error.InvalidState;
    var restored: Restored = .{ .hub = .{ .next_incarnation = wire.next_incarnation, .next_task = wire.next_task, .active = wire.active }, .runtimes = wire.runtimes, .armed = wire.armed };
    errdefer restored.deinit(a);
    const concurrency = wire.concurrency orelse model.default_concurrency;
    if (concurrency == 0 or concurrency > model.max_workers) return error.InvalidState;
    restored.hub.concurrency = concurrency;
    for (wire.slots, wire.runtimes, &restored.hub.slots) |slot, runtime, *out| out.* = try decodeSlot(slot, runtime, wire.next_incarnation);
    if (wire.extra_slots) |slots| {
        const runtimes = wire.extra_runtimes.?;
        restored.extra_runtimes = runtimes;
        for (slots, runtimes, &restored.hub.extra_slots) |slot, runtime, *out| out.* = try decodeSlot(slot, runtime, wire.next_incarnation);
        restored.hub.extra_active = wire.extra_active.?;
    }
    const all_slots = restored.hub.slots ++ restored.hub.extra_slots;
    for (all_slots, 0..) |slot, i| for (all_slots[0..i]) |previous| {
        if (slot.incarnation != 0 and slot.incarnation == previous.incarnation) return error.InvalidState;
        if (slot.binding != null and previous.binding != null and slot.binding.?.surface == previous.binding.?.surface) return error.InvalidState;
    };
    var active_found: [model.max_workers]bool = @splat(false);
    for (wire.tasks, 0..) |task, index| {
        if (task.id == 0 or task.id >= wire.next_task or !bindingValid(task.origin) or
            !textValid(task.key, 128) or task.key.len == 0 or !textValid(task.title, 256) or
            !textValid(task.prompt, model.max_text_bytes) or task.prompt.len == 0 or task.origin.incarnation >= wire.next_incarnation or
            !task.scope.valid() or task.priority < -100 or task.priority > 100) return error.InvalidState;
        if (task.result) |result| if (result.len > model.max_text_bytes or !std.unicode.utf8ValidateSlice(result)) return error.InvalidState;
        if (task.owner) |owner| if (!bindingValid(owner) or owner.incarnation >= wire.next_incarnation) return error.InvalidState;
        if (task.retry_of) |previous| if (previous == 0 or previous >= task.id) return error.InvalidState;
        if (task.status == .queued and (task.owner != null or task.result != null or task.stopped != null)) return error.InvalidState;
        for (wire.tasks[0..index]) |previous| {
            if (previous.id == task.id or (previous.origin.eql(task.origin) and std.mem.eql(u8, previous.key, task.key))) return error.InvalidState;
        }
        var active_worker: ?usize = null;
        for (0..model.max_workers) |worker| if (restored.hub.activeAt(worker) == task.id) {
            if (active_worker != null) return error.InvalidState;
            active_worker = worker;
        };
        if (task.status == .running or task.status == .cancelling or active_worker != null) {
            const worker = active_worker orelse return error.InvalidState;
            const slot = restored.hub.workerSlot(worker);
            if (task.status == .queued or task.owner == null or slot.binding == null or !task.owner.?.eql(slot.binding.?)) return error.InvalidState;
            active_found[worker] = true;
        }
        var copy = task;
        copy.key = try a.dupe(u8, task.key);
        errdefer a.free(copy.key);
        copy.title = try a.dupe(u8, task.title);
        errdefer a.free(copy.title);
        copy.prompt = try a.dupe(u8, task.prompt);
        errdefer a.free(copy.prompt);
        copy.result = if (task.result) |result| try a.dupe(u8, result) else null;
        errdefer if (copy.result) |result| a.free(result);
        try restored.hub.tasks.append(a, copy);
    }
    for (active_found, 0..) |found, worker| if ((restored.hub.activeAt(worker) != null) != found) return error.InvalidState;
    return restored;
}

fn roundTrip(a: std.mem.Allocator) !void {
    var hub: model.Hub = .{};
    defer hub.deinit(a);
    try hub.selectModel(.controller, "sonnet");
    const controller = try hub.bind(try hub.beginStart(.controller, .claude), 10);
    const supervisor = try hub.bind(try hub.beginStart(.supervisor, .codex), 20);
    const id = try hub.enqueue(a, controller, "key", "Task", "한글\nwork");
    _ = try hub.claim(supervisor);
    const bytes = try encode(a, &hub, .{ .runtimes = .{ .{ .provider_pid = 123, .provider_started_us = 456 }, .{} } });
    defer a.free(bytes);
    var restored = try decode(a, bytes);
    try std.testing.expectEqual(@as(i32, 123), restored.runtimes[0].provider_pid);
    try std.testing.expectEqual(@as(u64, 456), restored.runtimes[0].provider_started_us);
    defer restored.deinit(a);
    try std.testing.expectEqual(id, restored.hub.active.?);
    try std.testing.expectEqualStrings("sonnet", restored.hub.slot(.controller).selectedModel());
    try std.testing.expectEqualStrings("한글\nwork", restored.hub.task(id).?.prompt);
    try std.testing.expectEqual(hub.next_incarnation, restored.hub.next_incarnation);
}
test "agent hub persistence preserves model queue result and unsettled writer across every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, roundTrip, .{});
}

// Corruption must never turn saved data into a new writer or a reused request.
// Every case starts from the same valid live lease; parsing failures do not count.
test "agent hub persistence rejects corrupt counters roles retries and queue ownership" {
    const a = std.testing.allocator;
    var hub: model.Hub = .{};
    defer hub.deinit(a);
    const controller = try hub.bind(try hub.beginStart(.controller, .claude), 10);
    const supervisor = try hub.bind(try hub.beginStart(.supervisor, .codex), 20);
    _ = try hub.enqueue(a, controller, "one", "First", "work");
    _ = try hub.enqueue(a, controller, "two", "Second", "work");
    _ = try hub.claim(supervisor);
    const bytes = try encode(a, &hub, .{});
    defer a.free(bytes);
    for (0..16) |attack| {
        const parsed = try std.json.parseFromSlice(Wire, a, bytes, .{ .allocate = .alloc_always });
        defer parsed.deinit();
        var wire = parsed.value;
        const tasks = @constCast(wire.tasks);
        switch (attack) {
            0 => wire.next_task = 1,
            1 => wire.next_incarnation = 1,
            2 => wire.slots[0].binding.?.incarnation += 1,
            3 => wire.slots[0].phase = .stopped,
            4 => wire.active = null,
            5 => tasks[0].owner = controller,
            6 => tasks[1].retry_of = tasks[1].id,
            7 => tasks[1].retry_of = 0,
            8 => tasks[1].origin.incarnation = wire.next_incarnation,
            9 => tasks[1].owner = supervisor,
            10 => tasks[1].key = tasks[0].key,
            11 => wire.slots[0].incarnation = 0,
            12 => wire.runtimes[0].provider_started_us = 1,
            13 => wire.runtimes[0].provider_pid = -1,
            14 => wire.runtimes[0].provider_pid = 1,
            15 => wire.runtimes[0].provider_pid = 123,
            else => unreachable,
        }
        const damaged = try std.json.Stringify.valueAlloc(a, wire, .{});
        defer a.free(damaged);
        try std.testing.expectError(error.InvalidState, decode(a, damaged));
    }
    var control = try decode(a, bytes);
    defer control.deinit(a);
    try std.testing.expectEqual(@as(?u64, 1), control.hub.active);
    try std.testing.expectEqual(@as(usize, 2), control.hub.tasks.items.len);
}

fn parallelRoundTrip(a: std.mem.Allocator) !void {
    var hub: model.Hub = .{};
    defer hub.deinit(a);
    try hub.setConcurrency(2);
    const c = try hub.bind(try hub.beginStart(.controller, .claude), 10);
    const s1 = try hub.bind(try hub.beginStart(.supervisor, .codex), 20);
    const s2 = try hub.bind(try hub.beginStart(.supervisor, .codex), 30);
    var scope1 = try model.Scope.init(&.{1});
    scope1.epoch = @splat('a');
    scope1.runtimes[0] = .{ .host = @splat('b'), .id = @splat('c') };
    var scope2 = try model.Scope.init(&.{2});
    scope2.epoch = @splat('a');
    scope2.runtimes[0] = .{ .host = @splat('b'), .id = @splat('d') };
    const one = try hub.enqueueWith(a, c, "one", "One", "work", .{ .scope = scope1, .priority = 5 });
    const two = try hub.enqueueWith(a, c, "two", "Two", "work", .{ .scope = scope2 });
    const lease = try hub.claimTask(s1, one);
    _ = try hub.claimTask(s2, two);
    try hub.finish(a, lease, "reported, still alive", true);
    var extras: Extras = .{};
    extras.extra_runtimes[0] = .{ .provider_pid = 456, .provider_started_us = 789 };
    const bytes = try encode(a, &hub, extras);
    defer a.free(bytes);
    var restored = try decode(a, bytes);
    defer restored.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), restored.hub.activeCount());
    try std.testing.expect(restored.hub.isActive(one) and restored.hub.isActive(two));
    try std.testing.expect(restored.hub.task(one).?.scope.eql(scope1));
    try std.testing.expectEqual(@as(i16, 5), restored.hub.task(one).?.priority);
    try std.testing.expectEqual(@as(i32, 456), restored.extra_runtimes[0].provider_pid);
    try std.testing.expectError(error.StaleLease, restored.hub.authorizeMutation(lease));
    try restored.hub.authorizeMutation(.{ .task = two, .agent = s2 });
}
test "agent hub parallel persistence preserves every unsettled writer and target across OOM" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, parallelRoundTrip, .{});
}

test "agent hub parallel persistence rejects duplicate workers targets and capacity corruption" {
    const a = std.testing.allocator;
    var hub: model.Hub = .{};
    defer hub.deinit(a);
    try hub.setConcurrency(2);
    const c = try hub.bind(try hub.beginStart(.controller, .claude), 10);
    const s1 = try hub.bind(try hub.beginStart(.supervisor, .claude), 20);
    const s2 = try hub.bind(try hub.beginStart(.supervisor, .claude), 30);
    const one = try hub.enqueueWith(a, c, "one", "One", "work", .{ .scope = try model.Scope.init(&.{1}) });
    const two = try hub.enqueueWith(a, c, "two", "Two", "work", .{ .scope = try model.Scope.init(&.{2}) });
    _ = try hub.claimTask(s1, one);
    _ = try hub.claimTask(s2, two);
    const bytes = try encode(a, &hub, .{});
    defer a.free(bytes);
    for (0..12) |attack| {
        const parsed = try std.json.parseFromSlice(Wire, a, bytes, .{ .allocate = .alloc_always });
        defer parsed.deinit();
        var wire = parsed.value;
        const tasks = @constCast(wire.tasks);
        switch (attack) {
            0 => wire.extra_active.?[0] = one,
            1 => wire.extra_active.?[0] = null,
            2 => wire.extra_slots.?[0].binding.?.surface = 20,
            3 => wire.extra_slots.?[0].incarnation = 1,
            4 => tasks[0].scope.len = 17,
            5 => tasks[0].scope.epoch = @splat('!'),
            6 => tasks[0].priority = 101,
            7 => wire.concurrency = 0,
            8 => wire.concurrency = 9,
            9 => wire.extra_active.?[6] = 100,
            10 => wire.extra_runtimes = null,
            11 => wire.version = 1,
            else => unreachable,
        }
        const damaged = try std.json.Stringify.valueAlloc(a, wire, .{});
        defer a.free(damaged);
        try std.testing.expectError(error.InvalidState, decode(a, damaged));
    }
}

test "agent hub persistence migrates the original single worker format without losing work" {
    const a = std.testing.allocator;
    var hub: model.Hub = .{};
    defer hub.deinit(a);
    const c = try hub.bind(try hub.beginStart(.controller, .claude), 10);
    const s = try hub.bind(try hub.beginStart(.supervisor, .claude), 20);
    _ = try hub.enqueue(a, c, "one", "One", "work");
    _ = try hub.claim(s);
    const bytes = try encode(a, &hub, .{});
    defer a.free(bytes);
    const parsed = try std.json.parseFromSlice(Wire, a, bytes, .{});
    defer parsed.deinit();
    var wire = parsed.value;
    wire.version = 1;
    wire.concurrency = null;
    wire.extra_slots = null;
    wire.extra_active = null;
    wire.extra_runtimes = null;
    const legacy = try std.json.Stringify.valueAlloc(a, wire, .{ .emit_null_optional_fields = false });
    defer a.free(legacy);
    var restored = try decode(a, legacy);
    defer restored.deinit(a);
    try std.testing.expectEqual(@as(u8, 2), restored.hub.concurrency);
    try std.testing.expectEqual(@as(?u64, 1), restored.hub.active);
    try std.testing.expectEqualStrings("one", restored.hub.task(1).?.key);
}
