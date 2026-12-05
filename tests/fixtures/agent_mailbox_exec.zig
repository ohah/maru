//! Development process fixture: real PTYs and RuntimeManager capture/restore
//! cross an actual same-PID exec into generation 2. This does not exercise Apple
//! release signing, the product upgrade authorizer, or provider authentication.
const std = @import("std");
const maru = @import("maru");
const host = @import("session_host");
const generation = @import("fixture_generation").generation;
const c = std.c;
extern "c" fn execv([*:0]const u8, [*:null]const ?[*:0]const u8) c_int;
extern "c" fn usleep(c_uint) c_int;
const a = std.heap.c_allocator;

fn require(value: bool) !void {
    if (!value) return error.FixtureMismatch;
}

fn waitText(manager: *host.runtime_manager.RuntimeManager, runtime: u128, text: []const u8) !void {
    const ops = manager.runtimeOps();
    for (0..2000) |_| {
        const capture = try ops.capture_text.?(ops.ctx, runtime, .{ .scrollback = true, .max_rows = 100 }, a);
        defer capture.deinit(a);
        if (std.mem.indexOf(u8, capture.text, text) != null) return;
        _ = usleep(1000);
    }
    return error.OutputTimeout;
}

pub fn main(init: std.process.Init) !void {
    var args = try init.minimal.args.iterateAllocator(a);
    defer args.deinit();
    _ = args.next();
    const target = args.next() orelse return error.MissingTarget;
    const root = if (args.next()) |path| path else try std.fmt.allocPrintSentinel(a, "/tmp/maru-mailbox-exec-{d}", .{c.getpid()}, 0);
    const root_z = try a.dupeSentinel(u8, root, 0);
    defer a.free(root_z);
    const state_path = try std.fmt.allocPrint(a, "{s}/handoff.bin", .{root});
    defer a.free(state_path);
    const identity_path = try std.fmt.allocPrint(a, "{s}/before.json", .{root});
    defer a.free(identity_path);
    var registry = host.registry.TerminalRuntimeRegistry.init(a);
    defer registry.deinit();
    var manager: host.runtime_manager.RuntimeManager = undefined;
    manager.init(a, init.io, &registry, null);
    defer manager.deinit();

    if (generation == 1) {
        if (c.mkdir(root_z, 0o700) != 0) return error.CreateDirectoryFailed;
        const ops = manager.runtimeOps();
        const first = try ops.spawn(ops.ctx, .{ .argv = &.{"/bin/cat"}, .cwd = null, .cols = 24, .rows = 6 });
        const second = try ops.spawn(ops.ctx, .{ .argv = &.{"/bin/cat"}, .cwd = null, .cols = 24, .rows = 6 });
        try ops.write_input(ops.ctx, first, "BEFORE_EXEC\n");
        try waitText(&manager, first, "BEFORE_EXEC");
        const lease = try ops.open_output.?(ops.ctx, first);
        const old_epoch = try lease.epoch();
        lease.release();
        const sender: maru.session.control_agent_mailbox.Agent = .{ .runtime_id = first, .incarnation = 11 };
        const recipient: maru.session.control_agent_mailbox.Agent = .{ .runtime_id = second, .incarnation = 22 };
        try manager.agent_mailbox.send(a, sender, recipient, 7, "pending\x00request", 1, 100);
        try manager.agent_mailbox.send(a, sender, recipient, 8, "answered request", 1, 100);
        try manager.agent_mailbox.answer(a, recipient, sender, 8, "saved\x00answer", 2);
        try require(try manager.requestUpgradeQuiesce() == 2);
        for (0..2000) |_| {
            if (manager.upgradeQuiesceReached()) break;
            _ = usleep(1000);
        }
        try require(manager.upgradeQuiesceReached());
        try manager.joinAndValidateUpgradeQuiesce();
        var capture = try manager.prepareQuiescedCapture(a, 0xCAFE, 3, 1, 40);
        defer capture.deinit();
        try manager.revalidateQuiescedCapture(&capture);
        var slots: host.exec_fd_set.PreparedSlots = .{};
        defer slots.rollback();
        for (capture.resources) |resource| try slots.prepare(resource.source_fd, resource.inherited_slot);
        const bytes = try capture.encode(null);
        defer a.free(bytes);
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = state_path, .data = bytes });
        var decoded = try host.handoff_codec.decodeHost(a, bytes);
        defer decoded.deinit();
        var pids: [2]i32 = undefined;
        for (decoded.runtimes, 0..) |runtime, index| pids[index] = runtime.child_pid;
        const before = try std.json.Stringify.valueAlloc(a, .{ .host_pid = c.getpid(), .child_pids = pids, .sender = sender, .recipient = recipient, .epoch = old_epoch }, .{});
        defer a.free(before);
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = identity_path, .data = before });
        const target_z = try a.dupeSentinel(u8, target, 0);
        defer a.free(target_z);
        const argv = [_:null]?[*:0]const u8{ target_z, target_z, root_z };
        _ = execv(target_z, &argv);
        return error.ExecFailed;
    }

    try require(generation == 2);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, state_path, a, .limited(host.upgrade_limits.max_handoff_commit_bytes));
    defer a.free(bytes);
    var decoded = try host.handoff_codec.decodeHost(a, bytes);
    defer decoded.deinit();
    const Before = struct { host_pid: i32, child_pids: [2]i32, sender: maru.session.control_agent_mailbox.Agent, recipient: maru.session.control_agent_mailbox.Agent, epoch: u128 };
    const identity = try std.Io.Dir.cwd().readFileAlloc(init.io, identity_path, a, .limited(4096));
    defer a.free(identity);
    const before = try std.json.parseFromSlice(Before, a, identity, .{});
    defer before.deinit();
    try require(before.value.host_pid == c.getpid() and decoded.host_id == 0xCAFE and decoded.runtimes.len == 2);
    for (decoded.runtimes, 0..) |runtime, index| try require(runtime.child_pid == before.value.child_pids[index] and c.kill(runtime.child_pid, @fromBackingInt(@as(u8, 0))) == 0);
    var graph = try manager.prepareRestoredGraph(&decoded);
    for (0..2000) |_| {
        if (graph.allReadersPrepared()) break;
        _ = usleep(1000);
    }
    try require(graph.allReadersPrepared());
    var validated = try graph.revalidateAll();
    var committed = validated.commitOwnership();
    for (decoded.runtimes) |runtime| _ = c.close(runtime.fd_slot);
    committed.releaseReaders();
    const sender = before.value.sender;
    const recipient = before.value.recipient;
    try require(manager.agent_mailbox.status(sender, 7, 3).? == .pending);
    try require(std.mem.eql(u8, manager.agent_mailbox.status(sender, 8, 3).?.answered, "saved\x00answer"));
    try manager.agent_mailbox.answer(a, recipient, sender, 7, "after exec", 3);
    try manager.agent_mailbox.send(a, sender, recipient, 7, "pending\x00request", 3, 100);
    try require(manager.agent_mailbox.entries.items.len == 2);
    try require(std.mem.eql(u8, manager.agent_mailbox.status(sender, 7, 4).?.answered, "after exec"));
    const ops = manager.runtimeOps();
    const lease = try ops.open_output.?(ops.ctx, sender.runtime_id);
    defer lease.release();
    try require(try lease.epoch() != before.value.epoch);
    try ops.write_input(ops.ctx, sender.runtime_id, "AFTER_EXEC\n");
    try waitText(&manager, sender.runtime_id, "BEFORE_EXEC");
    try waitText(&manager, sender.runtime_id, "AFTER_EXEC");
    const result = try std.json.Stringify.valueAlloc(a, .{ .passed = true, .host_pid = c.getpid(), .generation = generation, .same_children = true, .pending_and_answered_receipts = true, .reply_and_retry_after_exec = true, .screen_and_input = true, .raw_epoch_changed = true, .release_signing_verified = false, .artifacts = root }, .{});
    defer a.free(result);
    const result_path = try std.fmt.allocPrint(a, "{s}/result.json", .{root});
    defer a.free(result_path);
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = result_path, .data = result });
    std.debug.print("{s}\n", .{result});
}
