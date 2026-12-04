//! Bounded immutable terminal capture transport. Main-thread state, existing outbound writer.
//! The source was copied under its owner lock; this snapshot has no evictions or rewraps, so its
//! fixed generation is zero. It never borrows the live core between chunks.
const std = @import("std");
const maru = @import("maru");
const wire = maru.session.control_capture;
const cp = maru.session.control_plane;
const server_mod = @import("control_server.zig");
const Ref = @import("control_automation.zig").Ref;
const timeout_ns = 30 * std.time.ns_per_s;
const State = struct { async_id: u64, target: u64, data: []u8, capture: wire.Capture, deadline: i128 };
var states: std.ArrayList(State) = .empty;
var next_id: u64 = 1;
var retained: usize = 0;

pub fn active() bool {
    return states.items.len != 0;
}

pub fn start(server: *server_mod.ControlServer, pending: *server_mod.PendingRequest, id: cp.Id, target: u64, source: maru.session.control_text.Capture) !void {
    if (states.items.len >= 8 or source.text.len > 32 * 1024 * 1024 -| retained) return error.ResourceBusy;
    const outbound = pending.outbound orelse return error.ConnectionClosed;
    if (next_id > maru.session.control_automation.max_safe_id) return error.ResourceBusy;
    const capture_id = next_id;
    next_id += 1;
    const gpa = server.cross_gpa;
    const data = try gpa.dupe(u8, source.text);
    errdefer gpa.free(data);
    try states.ensureUnusedCapacity(gpa, 1);
    const metadata = try std.json.Stringify.valueAlloc(gpa, .{ .capture_id = capture_id, .generation = 0, .atomic = true, .bytes = data.len, .truncated = source.truncated, .first_row = source.first_row, .rows = source.rows }, .{});
    defer gpa.free(metadata);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, metadata, .{});
    defer parsed.deinit();
    const ack = try cp.serializeMessage(gpa, .{ .response = .{ .id = id, .result = parsed.value } });
    errdefer gpa.free(ack);
    const deadline = std.Io.Clock.awake.now(pending.io).nanoseconds + timeout_ns;
    const async_id = try server.deferRequest(pending, deadline);
    // No fallible operation after ownership moves to in-flight may return to its old caller.
    outbound.push(gpa, .{ .bytes = ack, .purge_key = .{ .capture = capture_id } }) catch {
        gpa.free(ack);
        gpa.free(data);
        _ = server.abortInFlightConnection(async_id);
        _ = server.completeInFlight(async_id, null);
        return;
    };
    states.appendAssumeCapacity(.{ .async_id = async_id, .target = target, .data = data, .capture = wire.Capture.initAtomic(capture_id, 0, wire.default_chunk_size), .deadline = deadline });
    retained += data.len;
    server.output_wakeup.store(true, .release);
}

fn remove(server: *server_mod.ControlServer, index: usize) void {
    const state = states.swapRemove(index);
    retained -= state.data.len;
    server.cross_gpa.free(state.data);
    server.output_wakeup.store(active(), .release);
}

fn abort(server: *server_mod.ControlServer, index: usize) void {
    const id = states.items[index].async_id;
    _ = server.abortInFlightConnection(id);
    _ = server.completeInFlight(id, null);
    remove(server, index);
}

pub fn pump(server: *server_mod.ControlServer, refs: []const Ref, comptime resolve: fn ([]const Ref, *server_mod.PendingRequest) void) void {
    var frames: usize = 0;
    var index: usize = 0;
    while (index < states.items.len and frames < 8) {
        const state = &states.items[index];
        if (@import("control_automation.zig").findSurface(refs, state.target) == null) {
            abort(server, index);
            continue;
        }
        const pending = server.inFlightPending(state.async_id) orelse {
            remove(server, index);
            continue;
        };
        const outbound = pending.outbound orelse {
            abort(server, index);
            continue;
        };
        const now = std.Io.Clock.awake.now(pending.io).nanoseconds;
        if (outbound.isClosed() or now >= state.deadline) {
            abort(server, index);
            continue;
        }
        resolve(refs, pending);
        const revoked = pending.browser_pane == null or pending.browser_pane.? == 0;
        if (revoked) {
            const purged = outbound.purgeDetailed(server.cross_gpa, .{ .capture = state.capture.capture_id });
            if (purged.writer_owned) {
                abort(server, index);
                continue;
            }
        } else if (outbound.shouldPause()) {
            index += 1;
            continue;
        }
        // next() advances its cursor. Commit that copy only after enqueue succeeds.
        var candidate = state.capture;
        const step = candidate.next(state.data, .{ .generation = 0, .revoked = revoked });
        const terminal = step == .terminal;
        const bytes = switch (step) {
            .chunk => |chunk| wire.serializeChunk(server.cross_gpa, chunk),
            .terminal => |end| wire.serializeTerminal(server.cross_gpa, state.capture.capture_id, 0, end),
        } catch {
            abort(server, index);
            continue;
        };
        outbound.push(server.cross_gpa, .{ .bytes = bytes, .purge_key = .{ .capture = state.capture.capture_id }, .class = if (terminal) .terminal else .general }) catch |err| {
            server.cross_gpa.free(bytes);
            if (err == error.Full) {
                index += 1;
                continue;
            }
            abort(server, index);
            continue;
        };
        frames += 1;
        if (terminal) {
            _ = server.completeInFlightEnqueued(state.async_id);
            remove(server, index);
        } else {
            state.capture = candidate;
            state.deadline = now + timeout_ns;
            _ = server.updateInFlightDeadline(state.async_id, state.deadline);
        }
    }
}

pub fn stop(server: *server_mod.ControlServer) void {
    while (active()) abort(server, states.items.len - 1);
    states.deinit(server.cross_gpa);
    states = .empty;
}
