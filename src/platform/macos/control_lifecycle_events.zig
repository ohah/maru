//! Bounded live metadata notifications. Only the main thread reads product snapshots.
//! Clients receive changes immediately; CLI/MCP collect a finite, verified batch.
//! Observations happen at command boundaries and ticks, not a durable audit log.
const std = @import("std");
const maru = @import("maru");
const cp = maru.session.control_plane;
const surface = maru.session.control_surface;
const server_mod = @import("control_server.zig");
const Ref = @import("control_automation.zig").Ref;
const Entry = struct { id: u64, focused: bool, bytes: []u8 };
const State = struct {
    async_id: u64,
    subscription_id: u64,
    deadline: i128,
    next_poll: i128 = 0,
    max_events: usize,
    previous: std.ArrayList(Entry) = .empty,
    sent: usize = 0,
    retained: usize = 0,
    limited: bool = false,
};
var states: std.ArrayList(State) = .empty;
var next_id: u64 = 1;

pub fn active() bool {
    return states.items.len > 0;
}

fn clearEntries(a: std.mem.Allocator, entries: *std.ArrayList(Entry)) void {
    for (entries.items) |entry| a.free(entry.bytes);
    entries.deinit(a);
    entries.* = .empty;
}

fn snapshotEntries(a: std.mem.Allocator, snapshot: surface.CollectorSnapshot) !std.ArrayList(Entry) {
    if (snapshot.surfaces.len > 2048) return error.ResourceBusy;
    var entries: std.ArrayList(Entry) = .empty;
    errdefer clearEntries(a, &entries);
    var total: usize = 0;
    for (snapshot.surfaces) |dto| {
        const bytes = try surface.serializeSurface(a, dto);
        errdefer a.free(bytes);
        total += bytes.len;
        if (total > 512 * 1024) return error.ResourceBusy;
        try entries.append(a, .{ .id = dto.surface_id, .focused = dto.focused, .bytes = bytes });
    }
    return entries;
}

pub fn start(server: *server_mod.ControlServer, pending: *server_mod.PendingRequest, snapshot: surface.CollectorSnapshot, duration: u32, limit: usize) !void {
    if (states.items.len >= 8 or next_id > maru.session.control_automation.max_safe_id) return error.ResourceBusy;
    const outbound = pending.outbound orelse return error.ConnectionClosed;
    const a = server.cross_gpa;
    try states.ensureUnusedCapacity(a, 1);
    var previous = try snapshotEntries(a, snapshot);
    errdefer clearEntries(a, &previous);
    const request = try cp.parseMessage(a, pending.request_bytes);
    defer request.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const body = try std.json.Stringify.valueAlloc(arena.allocator(), .{ .subscription_id = next_id, .kind = "events" }, .{});
    const value = try std.json.parseFromSlice(std.json.Value, arena.allocator(), body, .{});
    const ack = try cp.serializeMessage(a, .{ .response = .{ .id = request.message.request.id, .result = value.value } });
    errdefer a.free(ack);
    const deadline = std.Io.Clock.awake.now(server.io).nanoseconds + @as(i128, duration) * std.time.ns_per_ms;
    const id = try server.deferRequest(pending, deadline + std.time.ns_per_s);
    // After deferring, resolve through the in-flight owner even when queue admission fails.
    outbound.push(a, .{ .bytes = ack, .purge_key = .{ .lifecycle = next_id } }) catch {
        a.free(ack);
        clearEntries(a, &previous);
        _ = server.abortInFlightConnection(id);
        _ = server.completeInFlight(id, null);
        return;
    };
    states.appendAssumeCapacity(.{ .async_id = id, .subscription_id = next_id, .deadline = deadline, .max_events = limit, .previous = previous });
    next_id += 1;
}

fn find(entries: []const Entry, id: u64) ?Entry {
    for (entries) |entry| if (entry.id == id) return entry;
    return null;
}

fn append(state: *State, server: *server_mod.ControlServer, kind: []const u8, entry: Entry) !void {
    if (state.limited) return;
    if (state.sent >= state.max_events) {
        state.limited = true;
        return;
    }
    const a = server.cross_gpa;
    const parsed = try std.json.parseFromSlice(std.json.Value, a, entry.bytes, .{});
    defer parsed.deinit();
    const bytes = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = cp.jsonrpc_version, .method = maru.session.control_automation.lifecycleEventMethod(kind).?, .params = .{ .subscription_id = state.subscription_id, .seq = state.sent, .kind = kind, .surface = parsed.value } }, .{});
    errdefer a.free(bytes);
    if (bytes.len > 512 * 1024 -| state.retained) {
        a.free(bytes);
        state.limited = true;
        return;
    }
    const pending = server.inFlightPending(state.async_id) orelse return error.ConnectionClosed;
    const outbound = pending.outbound orelse return error.ConnectionClosed;
    try outbound.push(a, .{ .bytes = bytes, .purge_key = .{ .lifecycle = state.subscription_id } });
    state.sent += 1;
    state.retained += bytes.len;
}

fn changedString(before: std.json.Value, after: std.json.Value, key: []const u8) bool {
    const lhs = before.object.get(key);
    const rhs = after.object.get(key);
    if (lhs == null or rhs == null) return (lhs == null) != (rhs == null);
    if (lhs.? != .string or rhs.? != .string) return false;
    return !std.mem.eql(u8, lhs.?.string, rhs.?.string);
}

fn observe(state: *State, server: *server_mod.ControlServer, snapshot: surface.CollectorSnapshot) !void {
    const a = server.cross_gpa;
    var current = try snapshotEntries(a, snapshot);
    errdefer clearEntries(a, &current);
    for (current.items) |entry| {
        if (find(state.previous.items, entry.id)) |old| {
            if (entry.focused != old.focused) try append(state, server, "selection", entry);
            if (!std.mem.eql(u8, entry.bytes, old.bytes)) {
                const before = try std.json.parseFromSlice(std.json.Value, a, old.bytes, .{});
                defer before.deinit();
                const after = try std.json.parseFromSlice(std.json.Value, a, entry.bytes, .{});
                defer after.deinit();
                if (changedString(before.value, after.value, "cwd")) try append(state, server, "cwdChanged", entry);
                if (changedString(before.value, after.value, "url")) try append(state, server, "navigated", entry);
                try append(state, server, "changed", entry);
            }
        } else try append(state, server, "created", entry);
    }
    for (state.previous.items) |entry| if (find(current.items, entry.id) == null) try append(state, server, "closed", entry);
    clearEntries(a, &state.previous);
    state.previous = current;
}

fn remove(server: *server_mod.ControlServer, index: usize) void {
    var state = states.swapRemove(index);
    clearEntries(server.cross_gpa, &state.previous);
}

fn abort(server: *server_mod.ControlServer, index: usize) void {
    _ = server.abortInFlightConnection(states.items[index].async_id);
    _ = server.completeInFlight(states.items[index].async_id, null);
    remove(server, index);
}

pub fn pump(server: *server_mod.ControlServer, refs: []const Ref, force: bool, comptime resolve: fn ([]const Ref, *server_mod.PendingRequest) void, comptime collect: fn ([]const Ref, std.mem.Allocator) std.mem.Allocator.Error!surface.CollectorSnapshot) void {
    if (states.items.len == 0) return;
    var i: usize = 0;
    const now = std.Io.Clock.awake.now(server.io).nanoseconds;
    // Collection is shared across subscribers in this dispatch pass, so eight observers do
    // not perform eight product/OS metadata traversals for the same app state.
    var arena = std.heap.ArenaAllocator.init(server.cross_gpa);
    defer arena.deinit();
    var snapshot: ?surface.CollectorSnapshot = null;
    var collection_attempted = false;
    while (i < states.items.len) {
        const state = &states.items[i];
        const pending = server.inFlightPending(state.async_id) orelse {
            remove(server, i);
            continue;
        };
        var fds = [_]std.c.pollfd{.{ .fd = pending.connection_fd, .events = std.c.POLL.IN, .revents = 0 }};
        _ = std.c.poll(&fds, 1, 0);
        if (fds[0].revents & (std.c.POLL.HUP | std.c.POLL.ERR | std.c.POLL.NVAL) != 0 or
            (pending.outbound != null and pending.outbound.?.isClosed()))
        {
            abort(server, i);
            continue;
        }
        resolve(refs, pending);
        const denied = pending.browser_pane == null or pending.browser_pane.? == 0;
        if (!force and !denied and now < state.next_poll and now < state.deadline) {
            i += 1;
            continue;
        }
        var status: []const u8 = if (denied) "unauthorized" else "ok";
        if (!denied) {
            if (!collection_attempted) {
                collection_attempted = true;
                snapshot = collect(refs, arena.allocator()) catch null;
            }
            if (snapshot) |value| observe(state, server, value) catch |err| {
                status = if (err == error.Full) "subscriber_lagged" else "failed";
            } else status = "failed";
            state.next_poll = now + 25 * std.time.ns_per_ms;
        }
        if (std.mem.eql(u8, status, "ok") and !state.limited and now < state.deadline) {
            i += 1;
            continue;
        }
        if (state.limited and std.mem.eql(u8, status, "ok")) status = "limited";
        const outbound = pending.outbound orelse {
            abort(server, i);
            continue;
        };
        const bytes = std.json.Stringify.valueAlloc(server.cross_gpa, .{ .jsonrpc = cp.jsonrpc_version, .method = "events.complete", .params = .{ .subscription_id = state.subscription_id, .status = status, .count = state.sent } }, .{}) catch {
            abort(server, i);
            continue;
        };
        outbound.push(server.cross_gpa, .{ .bytes = bytes, .class = .terminal, .purge_key = .{ .lifecycle = state.subscription_id } }) catch {
            server.cross_gpa.free(bytes);
            abort(server, i);
            continue;
        };
        _ = server.completeInFlightEnqueued(state.async_id);
        remove(server, i);
    }
}

pub fn stop(server: *server_mod.ControlServer) void {
    while (states.items.len > 0) abort(server, 0);
    states.deinit(server.cross_gpa);
    states = .empty;
}
