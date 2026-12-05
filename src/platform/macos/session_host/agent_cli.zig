//! Direct agent requests use the host named by the current PTY environment.
const std = @import("std");
const maru = @import("maru");
const client = @import("client.zig");
const deadline_mod = @import("client_deadline.zig");
const discovery = @import("discovery.zig");
const recovery = @import("recovery_discovery.zig");
const endpoint = @import("short_endpoint.zig");
const protocol = @import("protocol.zig");

const hooks = maru.session.agent_hook_command;
pub const help = "usage: maru agent self|list|send|receive|reply|status|wait [<json-object>]\n";

pub fn call(io: std.Io, allocator: std.mem.Allocator, command: []const u8, args: ?std.json.Value) anyerror![]u8 {
    try maru.cli.control_client.checkCallCancellation();
    const list_request = std.mem.eql(u8, command, "list");
    const self_request = std.mem.eql(u8, command, "self");
    const wait_seconds = if (std.mem.eql(u8, command, "wait")) try parseWait(args) else null;
    const method = if (self_request) "runtime.verify_origin" else if (list_request) "agent.list" else if (wait_seconds != null) "agent.status" else blk: {
        inline for (std.enums.values(maru.session.control_agent_request.Method)) |method_value| {
            if (std.mem.eql(u8, command, @tagName(method_value))) break :blk method_value.name();
        }
        return error.InvalidCommand;
    };
    if (self_request or list_request) {
        if (args != null and (args.? != .object or args.?.object.count() != 0)) return error.InvalidParams;
    } else if (wait_seconds == null) {
        _ = try maru.session.control_agent_request.parse(
            maru.session.control_agent_request.Method.parse(method).?,
            args,
        );
    }

    const wait_deadline = if (wait_seconds) |seconds| try deadline_mod.AbsoluteDeadline.after(io, @as(i128, seconds) * std.time.ns_per_s) else null;

    const instance = std.c.getenv(hooks.instance_env) orelse return error.AgentRuntimeUnavailable;
    const instance_text = std.mem.span(instance);
    if (!std.mem.startsWith(u8, instance_text, hooks.host_instance_prefix)) return error.AgentRuntimeUnavailable;
    const host_id = parseId(instance_text[hooks.host_instance_prefix.len..]) orelse return error.AgentRuntimeUnavailable;
    const pane = std.c.getenv(hooks.pane_env) orelse return error.AgentRuntimeUnavailable;
    const runtime_id = std.mem.span(pane);
    _ = parseId(runtime_id) orelse return error.AgentRuntimeUnavailable;

    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = try endpoint.currentUserRootPathIn(&root_buffer);
    var dir_buffer: [512]u8 = undefined;
    const dir = try discovery.sessionHostDirPath(&dir_buffer, root);
    var found = recovery.discover(allocator, dir);
    defer found.deinit(allocator);
    const entries = switch (found) {
        .complete => |entries| entries,
        .unavailable => return error.AgentHostUnavailable,
    };
    for (entries) |entry| switch (entry) {
        .unavailable => {},
        .candidate => |candidate| {
            const manifest = candidate.manifest;
            if (manifest.host_id != host_id) continue;
            const socket = try allocator.dupeSentinel(u8, manifest.endpoint, 0);
            defer allocator.free(socket);
            const connect_budget = if (wait_deadline) |limit| @min(limit.remainingNs(), 5 * std.time.ns_per_s) else 5 * std.time.ns_per_s;
            if (connect_budget <= 0) return allocator.dupe(u8, "{\"status\":\"timed_out\"}");
            const deadline = try deadline_mod.AbsoluteDeadline.after(io, connect_budget);
            var connection = client.Client.connectUntil(allocator, socket, .cli_probe, protocol.version_major, deadline) catch |err| {
                if (wait_deadline) |limit| if (limit.remainingNs() <= 0) return allocator.dupe(u8, "{\"status\":\"timed_out\"}");
                return err;
            };
            defer connection.deinit();
            const cancellation = try maru.cli.control_client.registerCancellationFd(connection.fd);
            defer cancellation.deinit();
            if (connection.host_id != host_id or connection.upgrade_epoch != manifest.upgrade_epoch)
                return error.AgentHostChanged;
            const body = try std.json.Stringify.valueAlloc(allocator, .{
                .runtime_id = runtime_id,
                .arguments = if (self_request or list_request) null else args,
            }, .{ .emit_null_optional_fields = false });
            defer allocator.free(body);
            if (wait_seconds != null) {
                const wait_body = try std.json.Stringify.valueAlloc(allocator, .{
                    .runtime_id = runtime_id,
                    .arguments = .{ .request_id = args.?.object.get("request_id").?.integer },
                }, .{});
                defer allocator.free(wait_body);
                return waitForReply(io, allocator, &connection, wait_body, wait_deadline.?);
            }
            try maru.cli.control_client.checkCallCancellation();
            if (!self_request) return connection.callUntil(method, body, deadline);
            const raw = try connection.callUntil(method, body, deadline);
            defer allocator.free(raw);
            const parsed = try std.json.parseFromSlice(std.json.Value, allocator, raw, .{});
            defer parsed.deinit();
            if (parsed.value != .object) return error.InvalidHostResponse;
            const agent = parsed.value.object.get("agent") orelse return error.AgentIdentityUnavailable;
            if (agent != .object) return error.InvalidHostResponse;
            const provider = agent.object.get("provider") orelse return error.InvalidHostResponse;
            const incarnation = agent.object.get("incarnation") orelse return error.InvalidHostResponse;
            return std.json.Stringify.valueAlloc(allocator, .{
                .address = .{ .runtime_id = runtime_id, .incarnation = incarnation },
                .provider = provider,
                .now = @divFloor(std.Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_s),
            }, .{});
        },
    };
    return error.AgentHostUnavailable;
}

fn parseWait(args: ?std.json.Value) error{InvalidParams}!u16 {
    const params = args orelse return error.InvalidParams;
    if (params != .object) return error.InvalidParams;
    const id = params.object.get("request_id") orelse return error.InvalidParams;
    if (id != .integer or id.integer < 0 or id.integer > (1 << 53) - 1) return error.InvalidParams;
    const timeout = params.object.get("timeout_seconds") orelse {
        if (params.object.count() != 1) return error.InvalidParams;
        return 30;
    };
    if (params.object.count() != 2 or timeout != .integer or timeout.integer < 1 or timeout.integer > 300)
        return error.InvalidParams;
    return @intCast(timeout.integer);
}

fn waitForReply(io: std.Io, allocator: std.mem.Allocator, connection: *client.Client, body: []const u8, deadline: deadline_mod.AbsoluteDeadline) ![]u8 {
    while (true) {
        try maru.cli.control_client.checkCallCancellation();
        const remaining = deadline.remainingNs();
        if (remaining <= 0) return allocator.dupe(u8, "{\"status\":\"timed_out\"}");
        const response = connection.callUntil("agent.status", body, deadline) catch |err| switch (err) {
            error.DeadlineExceeded => return allocator.dupe(u8, "{\"status\":\"timed_out\"}"),
            else => return err,
        };
        errdefer allocator.free(response);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, response, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidHostResponse;
        // Preserve a typed server rejection (for example UnknownRequest),
        // rather than misreporting a valid error response as malformed JSON.
        if (parsed.value.object.contains("error")) return response;
        const status = parsed.value.object.get("status") orelse return error.InvalidHostResponse;
        if (status != .string) return error.InvalidHostResponse;
        if (!std.mem.eql(u8, status.string, "pending")) return response;
        const pause = @min(deadline.remainingNs(), 250 * std.time.ns_per_ms);
        if (pause > 0) std.Io.sleep(io, .fromNanoseconds(@intCast(pause)), .awake) catch return error.WaitCanceled;
        allocator.free(response);
    }
}

fn parseId(text: []const u8) ?u128 {
    if (text.len != 32) return null;
    for (text) |ch| {
        if (!std.ascii.isDigit(ch) and !(ch >= 'a' and ch <= 'f')) return null;
    }
    const id = std.fmt.parseInt(u128, text, 16) catch return null;
    return if (id == 0) null else id;
}
