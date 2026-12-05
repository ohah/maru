//! Durable bytes are data, never role credentials. Native recovery must match an
//! exact live host/runtime before reusing a saved incarnation or writer lease.
const std = @import("std");
const model = @import("agent_hub.zig");
// A valid control byte expands to six JSON bytes. Read limits must admit what
// the bounded model can write, including both maximum prompt and result.
pub const max_task_bytes = (model.max_text_bytes * 2 + 128 + 256) * 6 + 8192;
pub const max_bytes = max_task_bytes * model.max_tasks + 8192;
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
    version: u8 = 1,
    slots: [2]Slot,
    tasks: []const model.Task,
    next_incarnation: u64,
    next_task: u64,
    active: ?u64,
    runtimes: [2]Runtime,
    armed: bool = false,
};
pub const Restored = struct {
    hub: model.Hub,
    runtimes: [2]Runtime,
    armed: bool,
    pub fn deinit(self: *Restored, a: std.mem.Allocator) void {
        self.hub.deinit(a);
        self.* = undefined;
    }
};
pub const Extras = struct { runtimes: [2]Runtime = @splat(.{}), armed: bool = false };
pub fn encode(a: std.mem.Allocator, hub: *const model.Hub, extras: Extras) ![]u8 {
    var slots: [2]Slot = undefined;
    for (&hub.slots, &slots) |*slot, *saved| saved.* = .{
        .provider = slot.provider,
        .models = .{ slot.models[0].slice(), slot.models[1].slice() },
        .phase = slot.phase,
        .incarnation = slot.incarnation,
        .binding = slot.binding,
    };
    return std.json.Stringify.valueAlloc(a, Wire{
        .slots = slots,
        .tasks = hub.tasks.items,
        .next_incarnation = hub.next_incarnation,
        .next_task = hub.next_task,
        .active = hub.active,
        .runtimes = extras.runtimes,
        .armed = extras.armed,
    }, .{});
}
fn bindingValid(binding: model.Binding) bool {
    return binding.surface > 0 and binding.surface <= model.max_id and binding.incarnation > 0 and binding.incarnation <= model.max_id;
}
fn textValid(text: []const u8, limit: usize) bool {
    return text.len <= limit and std.unicode.utf8ValidateSlice(text) and std.mem.indexOfScalar(u8, text, 0) == null;
}
pub fn decode(a: std.mem.Allocator, bytes: []const u8) !Restored {
    if (bytes.len > max_bytes) return error.InvalidState;
    const parsed = try std.json.parseFromSlice(Wire, a, bytes, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    const wire = parsed.value;
    if (wire.version != 1 or wire.tasks.len > model.max_tasks or wire.next_incarnation == 0 or
        wire.next_incarnation > model.max_id + 1 or wire.next_task == 0 or wire.next_task > model.max_id + 1) return error.InvalidState;
    var restored: Restored = .{ .hub = .{ .next_incarnation = wire.next_incarnation, .next_task = wire.next_task, .active = wire.active }, .runtimes = wire.runtimes, .armed = wire.armed };
    errdefer restored.deinit(a);
    for (wire.slots, wire.runtimes, &restored.hub.slots) |slot, runtime, *out| {
        if (slot.incarnation >= wire.next_incarnation or (slot.phase != .stopped and slot.incarnation == 0)) return error.InvalidState;
        if (slot.binding) |bound| {
            if (!bindingValid(bound) or bound.incarnation != slot.incarnation or slot.phase != .live) return error.InvalidState;
        } else if (slot.phase == .live) return error.InvalidState;
        if (runtime.provider_pid < 0 or runtime.provider_pid == 1 or
            (runtime.provider_pid == 0) != (runtime.provider_started_us == 0)) return error.InvalidState;
        if (runtime.present) {
            for (runtime.host ++ runtime.id) |ch| if (!std.ascii.isHex(ch)) return error.InvalidState;
        }
        out.* = .{ .provider = slot.provider, .models = .{ try model.ModelId.init(slot.models[0]), try model.ModelId.init(slot.models[1]) }, .phase = slot.phase, .incarnation = slot.incarnation, .binding = slot.binding };
    }
    if (restored.hub.slots[0].binding != null and restored.hub.slots[1].binding != null and
        restored.hub.slots[0].binding.?.surface == restored.hub.slots[1].binding.?.surface) return error.InvalidState;
    var active_found = false;
    for (wire.tasks, 0..) |task, index| {
        if (task.id == 0 or task.id >= wire.next_task or !bindingValid(task.origin) or
            !textValid(task.key, 128) or task.key.len == 0 or !textValid(task.title, 256) or
            !textValid(task.prompt, model.max_text_bytes) or task.prompt.len == 0 or task.origin.incarnation >= wire.next_incarnation) return error.InvalidState;
        if (task.result) |result| if (result.len > model.max_text_bytes or !std.unicode.utf8ValidateSlice(result)) return error.InvalidState;
        if (task.owner) |owner| if (!bindingValid(owner) or owner.incarnation >= wire.next_incarnation) return error.InvalidState;
        if (task.retry_of) |previous| if (previous == 0 or previous >= task.id) return error.InvalidState;
        if (task.status == .queued and (task.owner != null or task.result != null or task.stopped != null)) return error.InvalidState;
        for (wire.tasks[0..index]) |previous| {
            if (previous.id == task.id or (previous.origin.eql(task.origin) and std.mem.eql(u8, previous.key, task.key))) return error.InvalidState;
        }
        if (task.status == .running or task.status == .cancelling or wire.active == task.id) {
            if (task.status == .queued or wire.active != task.id or task.owner == null or restored.hub.slots[1].binding == null or
                !task.owner.?.eql(restored.hub.slots[1].binding.?)) return error.InvalidState;
            active_found = true;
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
    if ((wire.active != null) != active_found) return error.InvalidState;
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
