//! Bounded live output subscriptions. Only setup/completion belongs to the app thread.
//! Workers own a local read lease or an independent read-only host connection; they never
//! borrow AppSession/Term/ClientSlot pointers, and never make the PTY producer wait for a socket.
const std = @import("std");
const builtin = @import("builtin");
const maru = @import("maru");
const cp = maru.session.control_plane;
const output = maru.session.control_output;
const self_origin = maru.session.control_self_origin;
const server_mod = @import("control_server.zig");
const external = if (builtin.os.tag == .macos) @import("session_host/external_attach.zig") else struct {};
const Prepared = if (builtin.os.tag == .macos) external.Prepared else struct {};

pub const Source = union(enum) {
    local: output.Lease,
    remote: struct { host: u128, runtime: u128 },
    fn release(self: Source) void {
        if (self == .local) self.local.release();
    }
};
const Status = enum(u8) { none, ok, limited, closed, cancelled, unauthorized, process_exited, subscriber_lagged, failed };
var jobs: std.ArrayList(*Job) = .empty;
var running: std.atomic.Value(usize) = .init(0);
var next_id: u64 = 1;

pub const History = struct { offset: u64, epoch: ?u128 = null };

const Job = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    source: Source,
    /// pane 출처(1g) — 외부 호출자(XC2)면 null 이고 `external_generation` 이 대신 철회를 본다.
    origin: ?self_origin.Origin,
    external_generation: ?u64 = null,
    request_id: cp.Id,
    async_id: u64,
    subscription_id: u64,
    target: u64,
    caller: u64,
    duration_ms: u32,
    max_bytes: usize,
    hard_deadline: i128,
    references: std.atomic.Value(u32) = .init(2),
    cancelled: std.atomic.Value(u8) = .init(0),
    done: std.atomic.Value(bool) = .init(false),
    mutex: std.Io.Mutex = .init,
    outbound: ?*server_mod.OutboundChannel,
    caller_fd: std.c.fd_t,
    remote_fd: std.c.fd_t = -1,
    wake: usize,
    terminal_enqueued: bool = false,
    ack_sent: bool = false,
    history: ?History = null,

    fn release(self: *Job) void {
        if (self.references.fetchSub(1, .acq_rel) != 1) return;
        const allocator = self.allocator;
        if (self.request_id == .string) allocator.free(self.request_id.string);
        allocator.destroy(self);
    }

    fn authorized(self: *Job) bool {
        if (comptime builtin.os.tag != .macos) return false;
        // XC2: 외부 호출자는 받은 세대가 지금도 같아야 한다(설정을 끄거나 토큰이 바뀌면 흐름이 끊긴다).
        if (self.external_generation) |generation| return (@import("control_external.zig").generation() orelse return false) == generation;
        const origin = self.origin orelse return false;
        return self_origin.stillForeground(@import("control_self_origin_macos.zig").provider(), origin);
    }

    fn cancel(self: *Job, status: Status) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // Cancellation and frame/terminal admission share one linearization boundary. A worker
        // may already have prepared a frame when the main thread cancels its source.
        if (status == .unauthorized) self.cancelled.store(@backingInt(status), .release) else _ = self.cancelled.cmpxchgStrong(0, @backingInt(status), .acq_rel, .acquire);
        // Shutdown, not close: only the worker owns this descriptor. Deregistration and shutdown
        // share the lock, so a late cancellation cannot act on a reused fd.
        if (self.remote_fd >= 0) _ = std.c.shutdown(self.remote_fd, std.c.SHUT.RDWR);
    }

    fn detachChannel(self: *Job) void {
        self.mutex.lockUncancelable(self.io);
        self.outbound = null;
        self.caller_fd = -1;
        self.mutex.unlock(self.io);
    }

    fn send(self: *Job, bytes: []u8) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.cancelled.load(.acquire) != 0) {
            self.allocator.free(bytes);
            return false;
        }
        if (!self.authorized()) {
            self.cancelled.store(@backingInt(Status.unauthorized), .release);
            self.allocator.free(bytes);
            return false;
        }
        return self.sendLocked(bytes, false);
    }

    // Caller holds the same mutex as cancel/detach. Only finishLocked admits terminal frames.
    fn sendLocked(self: *Job, bytes: []u8, terminal: bool) bool {
        const channel = self.outbound orelse {
            self.allocator.free(bytes);
            return false;
        };
        channel.push(self.allocator, .{ .bytes = bytes, .class = if (terminal) .terminal else .general, .purge_key = .{ .output = self.subscription_id } }) catch {
            self.allocator.free(bytes);
            return false;
        };
        return true;
    }

    fn disconnected(self: *Job) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const channel = self.outbound orelse return true;
        if (channel.isClosed() or self.caller_fd < 0) return true;
        var fds = [_]std.c.pollfd{.{ .fd = self.caller_fd, .events = std.c.POLL.IN, .revents = 0 }};
        _ = std.c.poll(&fds, 1, 0);
        return fds[0].revents & (std.c.POLL.HUP | std.c.POLL.ERR | std.c.POLL.NVAL) != 0;
    }

    fn ack(self: *Job) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.json.Stringify.valueAlloc(a, .{ .subscription_id = self.subscription_id, .kind = "output" }, .{});
        const value = try std.json.parseFromSlice(std.json.Value, a, body, .{});
        const bytes = try cp.serializeMessage(self.allocator, .{ .response = .{ .id = self.request_id, .result = value.value } });
        if (!self.send(bytes)) return error.ConnectionClosed;
        self.ack_sent = true;
    }

    fn finish(self: *Job, status: Status, count: usize, seq: u32, cursor: u64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.finishLocked(self.authorized(), status, count, seq, cursor, null);
    }

    fn finishFailure(self: *Job, err: anyerror) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.finishLocked(self.authorized(), .failed, 0, 0, 0, err);
    }

    // The worker supplies a freshly checked OS proof while holding the admission mutex. Tests
    // model that verified result separately; they do not claim an injected bool proves OS origin.
    fn finishLocked(self: *Job, verified_origin: bool, requested: Status, count: usize, seq: u32, cursor: u64, failure: ?anyerror) void {
        const cancelled = self.cancelled.load(.acquire);
        const status: Status = if (!verified_origin or requested == .unauthorized) .unauthorized else if (cancelled != 0) @fromBackingInt(cancelled) else requested;
        const bytes = if (self.ack_sent)
            std.json.Stringify.valueAlloc(self.allocator, .{ .jsonrpc = cp.jsonrpc_version, .method = "session.output.complete", .params = .{ .subscription_id = self.subscription_id, .status = @tagName(status), .bytes = count, .chunks = seq, .cursor = cursor } }, .{}) catch return
        else
            cp.serializeError(self.allocator, self.request_id, switch (status) {
                .unauthorized => .unauthorized,
                .process_exited, .closed => .process_exited,
                .subscriber_lagged => .resource_busy,
                else => .internal_error,
            }, if (status == .failed and failure != null) @errorName(failure.?) else @tagName(status), null) catch return;
        self.terminal_enqueued = self.sendLocked(bytes, true);
    }

    fn remoteCall(self: *Job, prepared: *Prepared, action: u8, cursor: u64, limit: usize) !std.json.Parsed(std.json.Value) {
        if (comptime builtin.os.tag != .macos) return error.UnsupportedPlatform;
        var buffer: [256]u8 = undefined;
        const params = try std.fmt.bufPrint(&buffer, "{{\"stream_id\":{d},\"action\":{d},\"id\":0,\"offset\":{d},\"max_rows\":100000,\"max_bytes\":{d}}}", .{
            prepared.attachment.streamId(), action, cursor, limit,
        });
        const bytes = try prepared.client.call("runtime.capture", params);
        defer self.allocator.free(bytes);
        const value = try std.json.parseFromSlice(std.json.Value, self.allocator, bytes, .{ .duplicate_field_behavior = .@"error" });
        errdefer value.deinit();
        if (value.value != .object or value.value.object.contains("error")) return error.SourceUnavailable;
        return value;
    }

    fn readRemote(self: *Job, prepared: *Prepared, cursor: u64, limit: usize) !output.Read {
        const parsed = try self.remoteCall(prepared, 3, cursor, limit);
        defer parsed.deinit();
        const object = parsed.value.object;
        if (object.count() != 7) return error.InvalidOutput;
        const data = object.get("data") orelse return error.InvalidOutput;
        const encoding = object.get("encoding") orelse return error.InvalidOutput;
        const gap = object.get("gap") orelse return error.InvalidOutput;
        const closed = object.get("closed") orelse return error.InvalidOutput;
        if (data != .string or encoding != .string or !std.mem.eql(u8, encoding.string, "base64") or gap != .bool or closed != .bool) return error.InvalidOutput;
        const offset = try unsigned(parsed.value, "offset");
        const next = try unsigned(parsed.value, "next_offset");
        const end = try unsigned(parsed.value, "end_offset");
        const decoder = std.base64.standard.Decoder;
        const len = try decoder.calcSizeForSlice(data.string);
        if (len > limit or offset < cursor or (!gap.bool and offset != cursor) or next < offset or next - offset != len or end < next) return error.InvalidOutput;
        const bytes = try self.allocator.alloc(u8, len);
        errdefer self.allocator.free(bytes);
        try decoder.decode(bytes, data.string);
        return .{ .data = bytes, .offset = offset, .next_offset = next, .end_offset = end, .gap = gap.bool, .closed = closed.bool };
    }

    fn run(self: *Job) void {
        defer {
            self.source.release();
            self.done.store(true, .release);
            if (self.wake != 0) {
                const wake: *const fn () callconv(.c) void = @ptrFromInt(self.wake);
                wake();
            }
            _ = running.fetchSub(1, .acq_rel);
            self.release();
        }
        self.work() catch |err| self.finishFailure(err);
    }

    fn work(self: *Job) !void {
        if (!self.authorized()) return error.Unauthorized;
        if (self.cancelled.load(.acquire) != 0) return error.Cancelled;
        var prepared: ?Prepared = null;
        defer if (prepared) |*peer| {
            self.mutex.lockUncancelable(self.io);
            self.remote_fd = -1;
            self.mutex.unlock(self.io);
            if (comptime builtin.os.tag == .macos) peer.deinit();
        };
        var cursor: u64 = 0;
        var epoch: u128 = 0;
        switch (self.source) {
            .local => |lease| {
                cursor = lease.cursor();
                if (self.history != null) epoch = try lease.epoch();
            },
            .remote => |target| {
                if (comptime builtin.os.tag != .macos) return error.UnsupportedPlatform;
                var base_buffer: [std.fs.max_path_bytes]u8 = undefined;
                const base = try @import("session_host/short_endpoint.zig").currentUserRootPathIn(&base_buffer);
                prepared = switch (external.prepareReadOnlyRpc(self.allocator, self.io, base, target.runtime)) {
                    .prepared => |value| value,
                    .failed => return error.SourceUnavailable,
                };
                if (prepared.?.client.host_id != target.host) return error.HostIdentityChanged;
                if (!prepared.?.client.runtime_output_v1) return error.UnsupportedOutputSubscription;
                self.mutex.lockUncancelable(self.io);
                self.remote_fd = prepared.?.client.fd;
                if (self.cancelled.load(.acquire) != 0) _ = std.c.shutdown(self.remote_fd, std.c.SHUT.RDWR);
                self.mutex.unlock(self.io);
                const opened = try self.remoteCall(&prepared.?, if (self.history != null) 6 else 4, 0, 64 * 1024);
                defer opened.deinit();
                cursor = try unsigned(opened.value, "offset");
                if (self.history != null) {
                    const value = opened.value.object.get("epoch") orelse return error.UnsupportedOutputHistory;
                    if (value != .string or value.string.len != 32) return error.InvalidOutput;
                    epoch = try std.fmt.parseInt(u128, value.string, 16);
                }
            },
        }
        if (!self.authorized() or self.cancelled.load(.acquire) != 0) return error.Cancelled;
        if (self.history) |history| {
            if (history.epoch) |expected| {
                if (expected != epoch) return error.OutputEpochChanged;
            } else if (history.offset != 0) return error.OutputEpochRequired;
            const read = switch (self.source) {
                .local => |lease| try lease.read(self.allocator, history.offset, self.max_bytes),
                .remote => try self.readRemote(&prepared.?, history.offset, self.max_bytes),
            };
            defer read.deinit(self.allocator);
            const encoder = std.base64.standard.Encoder;
            const encoded = try self.allocator.alloc(u8, encoder.calcSize(read.data.len));
            defer self.allocator.free(encoded);
            _ = encoder.encode(encoded, read.data);
            const hex = std.fmt.bytesToHex(std.mem.toBytes(std.mem.nativeToBig(u128, epoch)), .lower);
            const body = try std.json.Stringify.valueAlloc(self.allocator, .{ .epoch = @as([]const u8, &hex), .offset = read.offset, .next_offset = read.next_offset, .end_offset = read.end_offset, .gap = read.gap, .closed = read.closed, .encoding = "base64", .data = encoded }, .{});
            defer self.allocator.free(body);
            const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, body, .{});
            defer parsed.deinit();
            const bytes = try cp.serializeMessage(self.allocator, .{ .response = .{ .id = self.request_id, .result = parsed.value } });
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (!self.authorized() or self.cancelled.load(.acquire) != 0) {
                self.allocator.free(bytes);
                self.finishLocked(self.authorized(), .cancelled, 0, 0, 0, error.Cancelled);
                return;
            }
            self.terminal_enqueued = self.sendLocked(bytes, true);
            return;
        }
        try self.ack();
        const deadline = std.Io.Clock.awake.now(self.io).nanoseconds + @as(i128, self.duration_ms) * std.time.ns_per_ms;
        var count: usize = 0;
        var seq: u32 = 0;
        var status: Status = .ok;
        while (std.Io.Clock.awake.now(self.io).nanoseconds < deadline) {
            if (!self.authorized()) {
                status = .unauthorized;
                break;
            }
            const cancelled = self.cancelled.load(.acquire);
            if (cancelled != 0) {
                status = @fromBackingInt(cancelled);
                break;
            }
            if (self.disconnected()) {
                status = .cancelled;
                break;
            }
            const limit = @min(64 * 1024, self.max_bytes - count);
            if (limit == 0) {
                status = .limited;
                break;
            }
            const read = switch (self.source) {
                .local => |lease| try lease.read(self.allocator, cursor, limit),
                .remote => try self.readRemote(&prepared.?, cursor, limit),
            };
            defer read.deinit(self.allocator);
            if (!self.authorized()) {
                status = .unauthorized;
                break;
            }
            if (self.cancelled.load(.acquire) != 0) {
                status = @fromBackingInt(self.cancelled.load(.acquire));
                break;
            }
            if (read.gap) {
                status = .subscriber_lagged;
                break;
            }
            if (read.data.len > 0) {
                const encoder = std.base64.standard.Encoder;
                const encoded = try self.allocator.alloc(u8, encoder.calcSize(read.data.len));
                defer self.allocator.free(encoded);
                _ = encoder.encode(encoded, read.data);
                const bytes = try std.json.Stringify.valueAlloc(self.allocator, .{ .jsonrpc = cp.jsonrpc_version, .method = "session.output", .params = .{ .subscription_id = self.subscription_id, .seq = seq, .offset = cursor, .next_offset = read.next_offset, .encoding = "base64", .data = encoded } }, .{});
                if (!self.send(bytes)) {
                    status = .subscriber_lagged;
                    break;
                }
                seq += 1;
                count += read.data.len;
                cursor = read.next_offset;
            }
            if (read.closed and read.next_offset == read.end_offset) {
                status = .closed;
                break;
            }
            if (read.data.len == 0) std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
        }
        self.finish(status, count, seq, cursor);
    }
};

fn unsigned(value: std.json.Value, key: []const u8) !u64 {
    if (value != .object) return error.InvalidOutput;
    const field = value.object.get(key) orelse return error.InvalidOutput;
    if (field != .integer or field.integer < 0) return error.InvalidOutput;
    return @intCast(field.integer);
}

pub fn active() bool {
    return jobs.items.len > 0;
}

/// Consumes source on success AND failure. All fields that cross threads are owned or scalar.
pub fn start(server: *server_mod.ControlServer, pending: *server_mod.PendingRequest, id: cp.Id, source: Source, target: u64, duration: u32, max_bytes: usize, history: ?History) !void {
    errdefer source.release();
    // pane 출처, 아니면 외부 호출자(XC2 — `resolveSelfOrigin` 이 이미 세대를 확인해 예약 번호를 넣었다). 둘 다 아니면 거절.
    // 다른 터미널(pane 밖)에서 토큰을 낸 프로세스도 peer 출처는 있다 — 권한의 근거가 토큰이므로 예약 번호면 언제나 세대로 본다.
    const external_generation: ?u64 = if (pending.browser_pane == maru.session.control_external_token.caller_id) (if (pending.external) |ext| ext.generation else return error.Unauthorized) else null;
    const proof: ?self_origin.Origin = if (external_generation == null) (pending.peer_origin orelse return error.Unauthorized) else null;
    if (jobs.items.len >= 8 or next_id > maru.session.control_automation.max_safe_id) return error.ResourceBusy;
    if (running.fetchAdd(1, .acq_rel) >= 8) {
        _ = running.fetchSub(1, .acq_rel);
        return error.ResourceBusy;
    }
    errdefer _ = running.fetchSub(1, .acq_rel);
    const a = server.cross_gpa;
    try jobs.ensureUnusedCapacity(a, 1);
    const job = try a.create(Job);
    errdefer a.destroy(job);
    const request_id: cp.Id = if (id == .string) .{ .string = try a.dupe(u8, id.string) } else id;
    errdefer if (request_id == .string) a.free(request_id.string);
    // Generic reaping must not free a PendingRequest while its I/O worker borrows the channel.
    // This owner has a separate hard deadline and clears that borrow before completion/abort.
    const async_id = try server.deferRequest(pending, std.math.maxInt(i128));
    job.* = .{ .allocator = a, .io = server.io, .source = source, .origin = proof, .external_generation = external_generation, .request_id = request_id, .async_id = async_id, .subscription_id = next_id, .target = target, .caller = pending.browser_pane.?, .duration_ms = duration, .max_bytes = max_bytes, .outbound = pending.outbound, .caller_fd = pending.connection_fd, .hard_deadline = std.Io.Clock.awake.now(server.io).nanoseconds + (@as(i128, duration) + 20000) * std.time.ns_per_ms, .wake = server.main_wakeup.load(.acquire), .history = history };
    next_id += 1;
    const thread = std.Thread.spawn(.{}, Job.run, .{job}) catch {
        source.release();
        if (request_id == .string) a.free(request_id.string);
        a.destroy(job);
        _ = running.fetchSub(1, .acq_rel);
        _ = server.completeInFlight(async_id, null);
        return;
    };
    jobs.appendAssumeCapacity(job);
    thread.detach();
}

pub fn pump(server: *server_mod.ControlServer) void {
    if (jobs.items.len == 0) return;
    var i: usize = 0;
    const now = std.Io.Clock.awake.now(server.io).nanoseconds;
    while (i < jobs.items.len) {
        const job = jobs.items[i];
        const done = job.done.load(.acquire);
        if (!done and now < job.hard_deadline) {
            i += 1;
            continue;
        }
        if (!done) job.cancel(.failed);
        job.detachChannel(); // Must precede resolving the reader's stack-owned PendingRequest.
        if (done and job.terminal_enqueued) _ = server.completeInFlightEnqueued(job.async_id) else {
            _ = server.abortInFlightConnection(job.async_id);
            _ = server.completeInFlight(job.async_id, null);
        }
        _ = jobs.swapRemove(i);
        job.release();
    }
}

pub fn surfaceClosed(id: u64) void {
    for (jobs.items) |job| {
        if (job.caller == id) job.cancel(.unauthorized) else if (job.target == id) job.cancel(.process_exited);
    }
}

pub fn stop(server: *server_mod.ControlServer) void {
    while (jobs.items.len > 0) {
        const job = jobs.pop().?;
        job.cancel(.cancelled);
        job.detachChannel();
        _ = server.abortInFlightConnection(job.async_id);
        _ = server.completeInFlight(job.async_id, null);
        job.release(); // Detached workers own the remaining reference; no GUI/session pointer survives.
    }
    jobs.deinit(server.cross_gpa);
    jobs = .empty;
}

// Model the exact interleaving: the worker prepared data, then main cancelled before send.
// The real outbound channel must refuse that late frame and must not commit a success marker.
fn testJob(channel: *server_mod.OutboundChannel) Job {
    return .{ .allocator = std.testing.allocator, .io = std.testing.io, .source = .{ .remote = .{ .host = 0, .runtime = 0 } }, .origin = .{ .ctty_pid = 0, .ctty_start_us = 0, .sid = 0 }, .request_id = .{ .number = 1 }, .async_id = 1, .subscription_id = 1, .target = 1, .caller = 2, .duration_ms = 1, .max_bytes = 1, .hard_deadline = 1, .outbound = channel, .caller_fd = -1, .wake = 0, .ack_sent = true };
}

test "automation native output cancellation rejects a previously prepared chunk" {
    var channel = server_mod.OutboundChannel.init(std.testing.io, 4);
    channel.terminal_wire_reserve = 4096;
    channel.terminal_frame_reserve = 1;
    defer channel.deinit(std.testing.allocator);
    var job = testJob(&channel);
    const bytes = try std.json.Stringify.valueAlloc(std.testing.allocator, .{ .jsonrpc = cp.jsonrpc_version, .method = "session.output", .params = .{ .subscription_id = 1, .seq = 0, .offset = 0, .next_offset = 1, .encoding = "base64", .data = "WA==" } }, .{});
    job.cancel(.process_exited);
    try std.testing.expect(!job.send(bytes));
    try std.testing.expectEqual(@as(usize, 0), channel.totalWireBytes());
}

test "automation native output cancellation wins before terminal success commits" {
    var channel = server_mod.OutboundChannel.init(std.testing.io, 4);
    channel.terminal_wire_reserve = 4096;
    channel.terminal_frame_reserve = 1;
    defer channel.deinit(std.testing.allocator);
    var job = testJob(&channel);
    job.cancel(.process_exited);
    job.mutex.lockUncancelable(job.io);
    job.finishLocked(true, .ok, 0, 0, 0, null);
    job.mutex.unlock(job.io);
    try std.testing.expect(job.terminal_enqueued);
    const frame = channel.popWait().?;
    defer std.testing.allocator.free(frame.bytes);
    defer channel.writeComplete(frame.bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, frame.bytes, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("process_exited", parsed.value.object.get("params").?.object.get("status").?.string);
}
