//! Shared request parsing and authenticated dispatch for agent conversations.
const std = @import("std");
const messages = @import("control_agent_mailbox.zig");
const Value = std.json.Value;

pub const Request = union(enum) {
    send: struct { recipient: messages.Agent, id: u64, body: []const u8, expires_at: u64 },
    receive,
    reply: struct { sender: messages.Agent, id: u64, body: []const u8 },
    status: u64,
};

pub const Result = union(enum) {
    accepted,
    received: ?messages.Mailbox.Entry,
    replied,
    status: messages.Mailbox.Status,
};

pub const Method = enum {
    send,
    receive,
    reply,
    status,

    pub fn name(self: Method) []const u8 {
        return switch (self) {
            .send => "agent.send",
            .receive => "agent.receive",
            .reply => "agent.reply",
            .status => "agent.status",
        };
    }

    pub fn parse(raw: []const u8) ?Method {
        inline for (@typeInfo(Method).@"enum".field_values) |value| {
            const method: Method = @fromBackingInt(@intCast(value));
            if (std.mem.eql(u8, raw, method.name())) return method;
        }
        return null;
    }
};

/// No method accepts a caller identity as input. A reply's sender is the
/// original request sender, and the mailbox matches the actual replying agent.
pub fn parse(method: Method, params: ?Value) error{InvalidParams}!Request {
    const val = params orelse return if (method == .receive) .receive else error.InvalidParams;
    if (val != .object) return error.InvalidParams;
    const fields = val.object;
    if (method == .receive) return if (fields.count() == 0) .receive else error.InvalidParams;
    const id = integer(fields.get("request_id")) orelse return error.InvalidParams;
    if (id > (1 << 53) - 1) return error.InvalidParams;
    if (method == .status) return if (fields.count() == 1) .{ .status = id } else error.InvalidParams;
    const text = fields.get("body") orelse return error.InvalidParams;
    if (text != .string) return error.InvalidParams;
    if (method == .reply) {
        if (fields.count() != 3) return error.InvalidParams;
        const sender = parseAddress(fields.get("sender")) orelse return error.InvalidParams;
        return .{ .reply = .{ .sender = sender, .id = id, .body = text.string } };
    }
    if (fields.count() != 4) return error.InvalidParams;
    const recipient = parseAddress(fields.get("recipient")) orelse return error.InvalidParams;
    const expires_at = integer(fields.get("expires_at")) orelse return error.InvalidParams;
    return .{ .send = .{ .recipient = recipient, .id = id, .body = text.string, .expires_at = expires_at } };
}

pub fn parseAddress(raw: ?Value) ?messages.Agent {
    const val = raw orelse return null;
    if (val != .object or val.object.count() != 2) return null;
    const runtime_id = hex(u128, val.object.get("runtime_id")) orelse return null;
    const incarnation = hex(u64, val.object.get("incarnation")) orelse return null;
    return .{ .runtime_id = runtime_id, .incarnation = incarnation };
}

fn hex(comptime T: type, raw: ?Value) ?T {
    const val = raw orelse return null;
    if (val != .string or val.string.len != @bitSizeOf(T) / 4) return null;
    for (val.string) |ch| {
        if (!std.ascii.isDigit(ch) and !(ch >= 'a' and ch <= 'f')) return null;
    }
    const parsed = std.fmt.parseInt(T, val.string, 16) catch return null;
    return if (parsed == 0) null else parsed;
}

fn integer(raw: ?Value) ?u64 {
    const val = raw orelse return null;
    if (val != .integer or val.integer < 0) return null;
    return @intCast(val.integer);
}

/// The host supplies the caller and checks a send target against the live
/// agent registry and authorization. Result slices are borrowed from mailbox.
pub const Authority = struct {
    caller: messages.Agent,
    context: *const anyopaque,
    can_send: *const fn (*const anyopaque, messages.Agent, messages.Agent) bool,
};

pub fn execute(
    mailbox: *messages.Mailbox,
    allocator: std.mem.Allocator,
    auth: ?Authority,
    request: Request,
    now: u64,
) !Result {
    const authority = auth orelse return error.Unauthorized;
    const caller = authority.caller;
    return switch (request) {
        .send => |send| blk: {
            if (!authority.can_send(authority.context, caller, send.recipient)) return error.Unauthorized;
            try mailbox.send(allocator, caller, send.recipient, send.id, send.body, now, send.expires_at);
            break :blk .accepted;
        },
        .receive => .{ .received = mailbox.next(caller, now) },
        .reply => |reply| blk: {
            try mailbox.answer(allocator, caller, reply.sender, reply.id, reply.body, now);
            break :blk .replied;
        },
        .status => |id| .{ .status = mailbox.status(caller, id, now) orelse return error.UnknownRequest },
    };
}

pub const WireAddress = struct {
    runtime_id: [32]u8,
    incarnation: [16]u8,

    pub fn fromAgent(agent: messages.Agent) WireAddress {
        return .{
            .runtime_id = std.fmt.bytesToHex(std.mem.toBytes(std.mem.nativeToBig(u128, agent.runtime_id)), .lower),
            .incarnation = formatIncarnation(agent.incarnation),
        };
    }
};

pub fn formatIncarnation(incarnation: u64) [16]u8 {
    return std.fmt.bytesToHex(std.mem.toBytes(std.mem.nativeToBig(u64, incarnation)), .lower);
}

/// Host-generated addresses are fixed-width strings on the wire so neither
/// JavaScript clients nor intermediary parsers can round them.
pub fn serializeResult(allocator: std.mem.Allocator, result: Result) std.mem.Allocator.Error![]u8 {
    return switch (result) {
        .accepted => allocator.dupe(u8, "{\"accepted\":true}"),
        .replied => allocator.dupe(u8, "{\"replied\":true}"),
        .received => |entry| if (entry) |message| std.json.Stringify.valueAlloc(allocator, .{
            .request_id = message.request_id,
            .sender = WireAddress.fromAgent(message.sender),
            .body = message.body,
            .expires_at = message.expires_at,
        }, .{}) else allocator.dupe(u8, "{}"),
        .status => |status| switch (status) {
            .answered => |body| std.json.Stringify.valueAlloc(allocator, .{ .status = "answered", .body = body }, .{}),
            else => std.json.Stringify.valueAlloc(allocator, .{ .status = @tagName(status) }, .{}),
        },
    };
}

test "agent receive and status reject additional identity parameters" {
    const allocator = std.testing.allocator;
    const params = try std.json.parseFromSlice(Value, allocator, "{\"request_id\":7,\"sender\":2}", .{});
    defer params.deinit();
    try std.testing.expectError(error.InvalidParams, parse(.status, params.value));
    try std.testing.expectError(error.InvalidParams, parse(.receive, params.value));
}

test "agent dispatch uses verified caller for send receive reply and status" {
    const allocator = std.testing.allocator;
    const from: messages.Agent = .{ .runtime_id = 1, .incarnation = 1 };
    const to: messages.Agent = .{ .runtime_id = 2, .incarnation = 1 };
    const Check = struct {
        fn canSend(ctx: *const anyopaque, sender: messages.Agent, recipient: messages.Agent) bool {
            const target: *const messages.Agent = @ptrCast(@alignCast(ctx));
            return sender.runtime_id == 1 and std.meta.eql(target.*, recipient);
        }
    };
    const a: Authority = .{ .caller = from, .context = &to, .can_send = Check.canSend };
    const b: Authority = .{ .caller = to, .context = &to, .can_send = Check.canSend };
    var mailbox: messages.Mailbox = .{};
    defer mailbox.deinit(allocator);
    const params = try std.json.parseFromSlice(Value, allocator,
        \\{"recipient":{"runtime_id":"00000000000000000000000000000002","incarnation":"0000000000000001"},"request_id":7,"body":"review","expires_at":10}
    , .{});
    defer params.deinit();
    const send = try parse(Method.parse("agent.send").?, params.value);
    try std.testing.expectError(error.Unauthorized, execute(&mailbox, allocator, null, send, 0));
    try std.testing.expectError(error.Unauthorized, execute(&mailbox, allocator, b, send, 0));
    try std.testing.expect((try execute(&mailbox, allocator, a, send, 0)) == .accepted);
    try std.testing.expect((try execute(&mailbox, allocator, a, .receive, 1)).received == null);
    try std.testing.expectEqualStrings("review", (try execute(&mailbox, allocator, b, .receive, 1)).received.?.body);
    try std.testing.expectError(error.UnknownRequest, execute(&mailbox, allocator, b, .{ .status = 7 }, 1));
    try std.testing.expect((try execute(&mailbox, allocator, b, .{ .reply = .{ .sender = from, .id = 7, .body = "done" } }, 2)) == .replied);
    try std.testing.expectEqualStrings("done", (try execute(&mailbox, allocator, a, .{ .status = 7 }, 2)).status.answered);
}

test "agent wire addresses preserve every bit as fixed hexadecimal strings" {
    const allocator = std.testing.allocator;
    const sender: messages.Agent = .{ .runtime_id = std.math.maxInt(u128), .incarnation = std.math.maxInt(u64) };
    const encoded = try serializeResult(allocator, .{ .received = .{
        .sender = sender,
        .recipient = .{ .runtime_id = 1, .incarnation = 1 },
        .request_id = 7,
        .expires_at = 10,
        .body = "review",
    } });
    defer allocator.free(encoded);
    const parsed = try std.json.parseFromSlice(Value, allocator, encoded, .{});
    defer parsed.deinit();
    const address = parsed.value.object.get("sender").?.object;
    try std.testing.expect(address.get("runtime_id").? == .string);
    try std.testing.expect(address.get("incarnation").? == .string);
    try std.testing.expectEqualStrings("ffffffffffffffffffffffffffffffff", address.get("runtime_id").?.string);
    try std.testing.expectEqualStrings("ffffffffffffffff", address.get("incarnation").?.string);
}
