//! Request and reply state shared by the CLI and MCP control plane.
const std = @import("std");

/// The app supplies these identities after checking the live provider session.
/// A host runtime can move between workspaces without changing its address.
/// A provider replacement inside that runtime gets a new incarnation.
pub const Agent = struct {
    runtime_id: u128,
    incarnation: u64,
};

pub const max_body_bytes = 16 * 1024;
pub const max_requests = 128;
pub const max_lifetime_seconds = 3600;
// Both body and reply can expand sixfold under JSON escaping.
pub const max_handoff_bytes = max_requests * (max_body_bytes * 2 * 6 + 1024) + 1024;

pub const Mailbox = struct {
    entries: std.ArrayList(Entry) = .empty,

    pub const Entry = struct {
        sender: Agent,
        recipient: Agent,
        request_id: u64,
        expires_at: u64,
        body: []const u8,
        reply: ?[]const u8 = null,
        recipient_exited: bool = false,
        // Native-only kernel proof, never accepted from request parameters.
        sender_pid: i32 = 0,
        recipient_pid: i32 = 0,
    };

    pub const Status = union(enum) {
        pending,
        answered: []const u8,
        recipient_exited,
        expired,
    };

    pub fn deinit(self: *Mailbox, allocator: std.mem.Allocator) void {
        for (self.entries.items) |entry| freeEntry(allocator, entry);
        self.entries.deinit(allocator);
    }

    /// A caller retry for the same request only succeeds if its payload matches.
    pub fn send(
        self: *Mailbox,
        allocator: std.mem.Allocator,
        sender: Agent,
        recipient: Agent,
        request_id: u64,
        body: []const u8,
        now: u64,
        expires_at: u64,
    ) !void {
        if (std.meta.eql(sender, recipient) or expires_at <= now or
            expires_at - now > max_lifetime_seconds) return error.InvalidRequest;
        try validateBody(body);
        if (self.find(sender, request_id)) |entry| {
            if (now >= entry.expires_at) return error.Expired;
            if (!std.meta.eql(entry.recipient, recipient) or entry.expires_at != expires_at or
                !std.mem.eql(u8, entry.body, body))
                return error.ConflictingRequest;
            return;
        }
        // Retain receipts until expiry or sender departure. Eviction could replay a live request.
        if (self.entries.items.len >= max_requests) return error.MailboxFull;
        const owned = try allocator.dupe(u8, body);
        errdefer allocator.free(owned);
        try self.entries.append(allocator, .{
            .sender = sender,
            .recipient = recipient,
            .request_id = request_id,
            .expires_at = expires_at,
            .body = owned,
        });
    }

    pub fn noteProcesses(self: *Mailbox, sender: Agent, request_id: u64, sender_pid: i32, recipient_pid: i32) void {
        const entry = self.find(sender, request_id) orelse return;
        if (sender_pid > 1) entry.sender_pid = sender_pid;
        if (recipient_pid > 1) entry.recipient_pid = recipient_pid;
    }

    /// Unknown/background providers remain pending. Only a native proof of exit
    /// or PID replacement may revoke a conversation before its TTL.
    pub fn reapProcesses(self: *Mailbox, allocator: std.mem.Allocator, ended: *const fn (i32, u64) bool) void {
        var index: usize = 0;
        while (index < self.entries.items.len) {
            const entry = &self.entries.items[index];
            if (entry.sender_pid > 1 and ended(entry.sender_pid, entry.sender.incarnation)) {
                freeEntry(allocator, self.entries.orderedRemove(index));
                continue;
            }
            if (entry.recipient_pid > 1 and ended(entry.recipient_pid, entry.recipient.incarnation)) entry.recipient_exited = true;
            index += 1;
        }
    }

    /// A read can be retried until the recipient replies.
    pub fn next(self: *const Mailbox, recipient: Agent, now: u64) ?Entry {
        for (self.entries.items) |entry| {
            if (entry.reply == null and !entry.recipient_exited and now < entry.expires_at and
                std.meta.eql(entry.recipient, recipient)) return entry;
        }
        return null;
    }

    pub fn answer(self: *Mailbox, allocator: std.mem.Allocator, recipient: Agent, sender: Agent, request_id: u64, body: []const u8, now: u64) !void {
        const entry = self.find(sender, request_id) orelse return error.UnknownRequest;
        if (!std.meta.eql(entry.recipient, recipient) or entry.recipient_exited) return error.UnknownRequest;
        if (now >= entry.expires_at) return error.Expired;
        try validateBody(body);
        if (entry.reply) |prior| {
            if (!std.mem.eql(u8, prior, body)) return error.ConflictingReply;
            return;
        }
        entry.reply = try allocator.dupe(u8, body);
    }

    pub fn status(self: *Mailbox, sender: Agent, request_id: u64, now: u64) ?Status {
        const entry = self.find(sender, request_id) orelse return null;
        if (now >= entry.expires_at) return .expired;
        if (entry.reply) |body| return .{ .answered = body };
        if (entry.recipient_exited) return .recipient_exited;
        return .pending;
    }

    pub fn agentExited(self: *Mailbox, allocator: std.mem.Allocator, agent: Agent) void {
        self.depart(allocator, agent.runtime_id, agent.incarnation);
    }

    /// A terminated runtime cannot retain any sender or recipient incarnation.
    pub fn runtimeExited(self: *Mailbox, allocator: std.mem.Allocator, runtime_id: u128) void {
        self.depart(allocator, runtime_id, null);
    }

    fn depart(self: *Mailbox, allocator: std.mem.Allocator, runtime_id: u128, incarnation: ?u64) void {
        var index: usize = 0;
        while (index < self.entries.items.len) {
            const entry = &self.entries.items[index];
            if (matches(entry.sender, runtime_id, incarnation)) {
                freeEntry(allocator, self.entries.orderedRemove(index));
                continue;
            }
            if (matches(entry.recipient, runtime_id, incarnation)) entry.recipient_exited = true;
            index += 1;
        }
    }

    fn matches(agent: Agent, runtime_id: u128, incarnation: ?u64) bool {
        return agent.runtime_id == runtime_id and
            (incarnation == null or agent.incarnation == incarnation.?);
    }

    /// Prune elapsed receipts after the caller's retry window has closed.
    pub fn expire(self: *Mailbox, allocator: std.mem.Allocator, now: u64) void {
        var index: usize = 0;
        while (index < self.entries.items.len) {
            if (now >= self.entries.items[index].expires_at) {
                freeEntry(allocator, self.entries.orderedRemove(index));
                continue;
            }
            index += 1;
        }
    }

    /// Allocation-free final capture check. Include lengths and optionality so
    /// concatenated bodies or a changed answer cannot share a logical digest.
    pub fn logicalDigest(self: *const Mailbox) [32]u8 {
        var hash = std.crypto.hash.Blake3.init(.{});
        const count = std.mem.toBytes(std.mem.nativeToBig(u64, self.entries.items.len));
        hash.update(&count);
        for (self.entries.items) |entry| {
            inline for (.{ entry.sender.runtime_id, entry.sender.incarnation, entry.recipient.runtime_id, entry.recipient.incarnation, entry.request_id, entry.expires_at, entry.sender_pid, entry.recipient_pid, @as(u8, @intFromBool(entry.recipient_exited)), @as(u64, entry.body.len) }) |value| {
                const bytes = std.mem.toBytes(std.mem.nativeToBig(@TypeOf(value), value));
                hash.update(&bytes);
            }
            hash.update(entry.body);
            hash.update(&.{@intFromBool(entry.reply != null)});
            if (entry.reply) |reply| {
                const length = std.mem.toBytes(std.mem.nativeToBig(u64, reply.len));
                hash.update(&length);
                hash.update(reply);
            }
        }
        var digest: [32]u8 = undefined;
        hash.final(&digest);
        return digest;
    }

    /// Carry receipts through same-PID host exec; an upgrade is not a new request.
    /// The outer handoff owns integrity and runtime identity admission.
    pub fn encodeHandoff(self: *const Mailbox, allocator: std.mem.Allocator) ![]u8 {
        return std.json.Stringify.valueAlloc(allocator, .{ .version = @as(u8, 1), .entries = self.entries.items }, .{});
    }

    pub fn restoreHandoff(self: *Mailbox, allocator: std.mem.Allocator, bytes: []const u8) !void {
        if (bytes.len > max_handoff_bytes) return error.InvalidHandoff;
        const Wire = struct { version: u8, entries: []const Entry };
        const parsed = try std.json.parseFromSlice(Wire, allocator, bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error" });
        defer parsed.deinit();
        if (parsed.value.version != 1 or parsed.value.entries.len > max_requests) return error.InvalidHandoff;
        var candidate: Mailbox = .{};
        errdefer candidate.deinit(allocator);
        for (parsed.value.entries) |entry| {
            if (entry.sender.runtime_id == 0 or entry.sender.incarnation == 0 or
                entry.recipient.runtime_id == 0 or entry.recipient.incarnation == 0 or
                std.meta.eql(entry.sender, entry.recipient) or entry.request_id > (1 << 53) - 1 or
                entry.sender_pid < 0 or entry.sender_pid == 1 or entry.recipient_pid < 0 or entry.recipient_pid == 1 or
                entry.expires_at == 0 or candidate.find(entry.sender, entry.request_id) != null) return error.InvalidHandoff;
            try validateBody(entry.body);
            if (entry.reply) |reply| try validateBody(reply);
            const body = try allocator.dupe(u8, entry.body);
            errdefer allocator.free(body);
            const reply = if (entry.reply) |reply| try allocator.dupe(u8, reply) else null;
            errdefer if (reply) |value| allocator.free(value);
            var copy = entry;
            copy.body = body;
            copy.reply = reply;
            try candidate.entries.append(allocator, copy);
        }
        // Never mutate the live receipt table until the complete candidate is valid.
        self.deinit(allocator);
        self.* = candidate;
    }

    fn find(self: *Mailbox, sender: Agent, request_id: u64) ?*Entry {
        for (self.entries.items) |*entry| {
            if (entry.request_id == request_id and std.meta.eql(entry.sender, sender)) return entry;
        }
        return null;
    }
};

fn validateBody(body: []const u8) !void {
    if (body.len == 0 or body.len > max_body_bytes or !std.unicode.utf8ValidateSlice(body))
        return error.InvalidBody;
}

fn freeEntry(allocator: std.mem.Allocator, entry: Mailbox.Entry) void {
    allocator.free(entry.body);
    if (entry.reply) |reply| allocator.free(reply);
}

test "mailbox correlates retries and only the addressed incarnation can reply" {
    const allocator = std.testing.allocator;
    const claude: Agent = .{ .runtime_id = 1, .incarnation = 1 };
    const codex: Agent = .{ .runtime_id = 2, .incarnation = 1 };
    const replacement: Agent = .{ .runtime_id = 2, .incarnation = 2 };
    var mailbox: Mailbox = .{};
    defer mailbox.deinit(allocator);

    try mailbox.send(allocator, claude, codex, 7, "Review", 0, 10);
    try mailbox.send(allocator, claude, codex, 7, "Review", 1, 10);
    try std.testing.expectError(error.ConflictingRequest, mailbox.send(allocator, claude, codex, 7, "Review", 1, 11));
    try std.testing.expectError(error.ConflictingRequest, mailbox.send(allocator, claude, codex, 7, "Different", 1, 10));
    try std.testing.expect(mailbox.next(replacement, 1) == null);
    try std.testing.expectEqualStrings("Review", mailbox.next(codex, 1).?.body);
    try std.testing.expectError(error.UnknownRequest, mailbox.answer(allocator, replacement, claude, 7, "Forged", 1));
    try mailbox.answer(allocator, codex, claude, 7, "Reviewed", 2);
    try mailbox.answer(allocator, codex, claude, 7, "Reviewed", 2);
    try std.testing.expectError(error.ConflictingReply, mailbox.answer(allocator, codex, claude, 7, "Changed", 2));
    try std.testing.expectEqualStrings("Reviewed", mailbox.status(claude, 7, 2).?.answered);
    try std.testing.expect(mailbox.next(codex, 2) == null);
    try std.testing.expect(mailbox.status(replacement, 7, 2) == null);

    try mailbox.send(allocator, codex, claude, 7, "Reply to me", 2, 10);
    try mailbox.answer(allocator, claude, codex, 7, "Acknowledged", 3);
    try std.testing.expectEqualStrings("Acknowledged", mailbox.status(codex, 7, 3).?.answered);
}

test "mailbox reports exit and expiration without delivering stale requests" {
    const allocator = std.testing.allocator;
    const sender: Agent = .{ .runtime_id = 1, .incarnation = 1 };
    const recipient: Agent = .{ .runtime_id = 2, .incarnation = 1 };
    var mailbox: Mailbox = .{};
    defer mailbox.deinit(allocator);

    try mailbox.send(allocator, sender, recipient, 1, "Review", 0, 10);
    mailbox.agentExited(allocator, recipient);
    try std.testing.expect(mailbox.next(recipient, 1) == null);
    try std.testing.expect(mailbox.status(sender, 1, 1).? == .recipient_exited);
    try std.testing.expectError(error.UnknownRequest, mailbox.answer(allocator, recipient, sender, 1, "Late", 1));
    try std.testing.expect(mailbox.status(sender, 1, 10).? == .expired);
    mailbox.expire(allocator, 10);
    try std.testing.expect(mailbox.status(sender, 1, 10) == null);
    try std.testing.expectError(error.InvalidRequest, mailbox.send(allocator, sender, sender, 1, "self", 20, 30));
    try std.testing.expectError(error.InvalidRequest, mailbox.send(allocator, sender, recipient, 1, "elapsed", 20, 20));
    try std.testing.expectError(error.InvalidRequest, mailbox.send(allocator, sender, recipient, 1, "too long", 20, 20 + max_lifetime_seconds + 1));
    try std.testing.expectError(error.InvalidBody, mailbox.send(allocator, sender, recipient, 1, "", 20, 30));
    try std.testing.expectError(error.InvalidBody, mailbox.send(allocator, sender, recipient, 1, "\xff", 20, 30));
    const large = try allocator.alloc(u8, max_body_bytes + 1);
    defer allocator.free(large);
    @memset(large, 'x');
    try std.testing.expectError(error.InvalidBody, mailbox.send(allocator, sender, recipient, 1, large, 20, 30));
    try mailbox.send(allocator, sender, recipient, 1, large[0..max_body_bytes], 20, 30);
    for (2..max_requests + 1) |id| try mailbox.send(allocator, sender, recipient, id, "bounded", 20, 30);
    try std.testing.expectError(error.MailboxFull, mailbox.send(allocator, sender, recipient, max_requests + 1, "overflow", 20, 30));
    // Capacity must not turn a retry of an existing request into a new request.
    try mailbox.send(allocator, sender, recipient, 1, large[0..max_body_bytes], 21, 30);
    try std.testing.expectEqual(max_requests, mailbox.entries.items.len);
    mailbox.expire(allocator, 30);
    try std.testing.expectEqual(@as(usize, 0), mailbox.entries.items.len);
}

test "runtime exit revokes all its incarnations and preserves other conversations" {
    const allocator = std.testing.allocator;
    const exited: Agent = .{ .runtime_id = 1, .incarnation = 2 };
    const earlier: Agent = .{ .runtime_id = 1, .incarnation = 1 };
    const surviving: Agent = .{ .runtime_id = 2, .incarnation = 1 };
    const other: Agent = .{ .runtime_id = 3, .incarnation = 1 };
    var mailbox: Mailbox = .{};
    defer mailbox.deinit(allocator);
    try mailbox.send(allocator, earlier, surviving, 1, "old sender", 0, 10);
    try mailbox.send(allocator, surviving, exited, 2, "departing recipient", 0, 10);
    try mailbox.send(allocator, surviving, other, 3, "unrelated", 0, 10);
    mailbox.runtimeExited(allocator, exited.runtime_id);
    try std.testing.expect(mailbox.next(surviving, 1) == null);
    try std.testing.expect(mailbox.status(earlier, 1, 1) == null);
    try std.testing.expect(mailbox.status(surviving, 2, 1).? == .recipient_exited);
    try std.testing.expectEqualStrings("unrelated", mailbox.next(other, 1).?.body);
}

fn handoffAllocations(allocator: std.mem.Allocator) !void {
    const sender: Agent = .{ .runtime_id = std.math.maxInt(u128), .incarnation = 17 };
    const recipient: Agent = .{ .runtime_id = 2, .incarnation = 19 };
    var original: Mailbox = .{};
    defer original.deinit(allocator);
    try original.send(allocator, sender, recipient, 7, "pending", 0, 10);
    try original.send(allocator, sender, recipient, 8, "answered", 0, 10);
    try original.answer(allocator, recipient, sender, 8, "exact\x00reply", 1);
    const bytes = try original.encodeHandoff(allocator);
    defer allocator.free(bytes);
    var restored: Mailbox = .{};
    defer restored.deinit(allocator);
    try restored.send(allocator, sender, recipient, 99, "keep on OOM", 0, 10);
    restored.restoreHandoff(allocator, bytes) catch |err| {
        try std.testing.expectEqual(@as(usize, 1), restored.entries.items.len);
        try std.testing.expectEqualStrings("keep on OOM", restored.entries.items[0].body);
        return err;
    };
    try std.testing.expectEqual(@as(u64, 7), restored.next(recipient, 2).?.request_id);
    try std.testing.expectEqualStrings("exact\x00reply", restored.status(sender, 8, 2).?.answered);
    try restored.send(allocator, sender, recipient, 7, "pending", 2, 10);
    try std.testing.expectEqual(@as(usize, 2), restored.entries.items.len);
    try std.testing.expectError(error.ConflictingRequest, restored.send(allocator, sender, recipient, 7, "replay changed", 2, 10));
}

test "mailbox handoff preserves pending and answered receipts atomically through allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, handoffAllocations, .{});
}

test "mailbox invalid handoff never erases existing requests" {
    const allocator = std.testing.allocator;
    var mailbox: Mailbox = .{};
    defer mailbox.deinit(allocator);
    try mailbox.send(allocator, .{ .runtime_id = 1, .incarnation = 1 }, .{ .runtime_id = 2, .incarnation = 1 }, 7, "keep", 0, 10);
    try std.testing.expectError(error.InvalidHandoff, mailbox.restoreHandoff(allocator, "{\"version\":2,\"entries\":[]}"));
    try std.testing.expectEqual(@as(usize, 1), mailbox.entries.items.len);
    try std.testing.expectEqualStrings("keep", mailbox.entries.items[0].body);
}

test "mailbox final capture digest detects every receipt field mutation" {
    const allocator = std.testing.allocator;
    var mailbox: Mailbox = .{};
    defer mailbox.deinit(allocator);
    try mailbox.send(allocator, .{ .runtime_id = 1, .incarnation = 2 }, .{ .runtime_id = 3, .incarnation = 4 }, 7, "keep", 0, 10);
    const before = mailbox.logicalDigest();
    const saved = mailbox.entries.items[0];
    for (0..11) |attack| {
        const entry = &mailbox.entries.items[0];
        defer entry.* = saved;
        switch (attack) {
            0 => entry.sender.runtime_id += 1,
            1 => entry.sender.incarnation += 1,
            2 => entry.recipient.runtime_id += 1,
            3 => entry.recipient.incarnation += 1,
            4 => entry.request_id += 1,
            5 => entry.expires_at += 1,
            6 => entry.body = "changed",
            7 => entry.reply = "answered",
            8 => entry.recipient_exited = true,
            9 => entry.sender_pid = 10,
            10 => entry.recipient_pid = 20,
            else => unreachable,
        }
        const after = mailbox.logicalDigest();
        try std.testing.expect(!std.mem.eql(u8, &before, &after));
    }
    try std.testing.expectEqualSlices(u8, &before, &mailbox.logicalDigest());
}

// Stale foreground metadata is not an exit. A verified kernel identity change
// does revoke pending delivery; an existing answer remains readable by its sender.
test "mailbox provider proof reaps departed senders and reports recipient exit after handoff" {
    const a = std.testing.allocator;
    const sender: Agent = .{ .runtime_id = 1, .incarnation = 10 };
    const recipient: Agent = .{ .runtime_id = 2, .incarnation = 20 };
    var original: Mailbox = .{};
    defer original.deinit(a);
    try original.send(a, sender, recipient, 1, "pending", 0, 100);
    try original.send(a, sender, recipient, 2, "answered", 0, 100);
    try original.answer(a, recipient, sender, 2, "receipt", 1);
    original.noteProcesses(sender, 1, 10, 20);
    original.noteProcesses(sender, 2, 10, 20);
    const bytes = try original.encodeHandoff(a);
    defer a.free(bytes);
    var restored: Mailbox = .{};
    defer restored.deinit(a);
    try restored.restoreHandoff(a, bytes);
    const Probe = struct {
        fn unknown(_: i32, _: u64) bool {
            return false;
        }
        fn recipientEnded(pid: i32, birth: u64) bool {
            return pid == 20 and birth == 20;
        }
        fn senderEnded(pid: i32, birth: u64) bool {
            return pid == 10 and birth == 10;
        }
    };
    restored.reapProcesses(a, Probe.unknown);
    try std.testing.expect(restored.status(sender, 1, 2).? == .pending);
    restored.reapProcesses(a, Probe.recipientEnded);
    try std.testing.expect(restored.status(sender, 1, 2).? == .recipient_exited);
    try std.testing.expectEqualStrings("receipt", restored.status(sender, 2, 2).?.answered);
    try std.testing.expect(restored.next(recipient, 2) == null);
    restored.reapProcesses(a, Probe.senderEnded);
    try std.testing.expectEqual(@as(usize, 0), restored.entries.items.len);
}
