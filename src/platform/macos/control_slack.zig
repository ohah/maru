//! Main-thread connection to one explicitly selected existing Claude session.
const std = @import("std");
const builtin = @import("builtin");
const maru = @import("maru");
const root = @import("app_session.zig");
const chief = @import("app_session/task_chief.zig");
const terms = @import("app_session/term.zig");
const agents = @import("app_session/agent.zig");
const ops = @import("control_automation.zig");
const origin = @import("control_self_origin_macos.zig");

const State = enum { pending, submitted, cancelled };
const Receipt = struct {
    key: [32]u8,
    page: [32]u8,
    expires_ms: u64,
    state: State = .pending,
};
const Target = struct {
    session: *root.AppSession,
    term: *root.Term,
    pid: i32,
    birth: u64,
    identity: [32]u8,
};
const Binding = struct {
    id: u64,
    pid: i32,
    birth: u64,
    identity: [32]u8,
    credential: [32]u8,
    /// Oldest first. A full list drops its oldest settled receipt.
    receipts: [256]Receipt = undefined,
    count: usize = 0,
    /// The prompt Claude has not visibly taken yet.
    entered: ?chief.Entered = null,
    last_poll_ms: u64 = 0,

    fn add(self: *Binding, receipt: Receipt) error{QueueFull}!void {
        if (self.count == self.receipts.len) {
            const oldest = for (self.receipts[0..self.count], 0..) |have, i| {
                if (have.state != .pending) break i;
            } else return error.QueueFull;
            std.mem.copyForwards(Receipt, self.receipts[oldest .. self.count - 1], self.receipts[oldest + 1 .. self.count]);
            self.count -= 1;
        }
        self.receipts[self.count] = receipt;
        self.count += 1;
    }
};
var binding: ?Binding = null;

fn digest(bytes: []const u8) [32]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    return hash;
}

fn matches(id: u64, term: *root.Term) bool {
    return term.surface.id == id;
}

/// The provider conversation in that terminal; empty until a hook reports it.
fn identityFor(session: *root.AppSession, id: u64) []const u8 {
    const location = terms.findTermWhere(session, id, matches) orelse return "";
    return agents.primaryHookSlot(session, location.pane.terms.items[location.term_index]).transcript.identity();
}

fn target(refs: []const ops.Ref, id: u64) ?Target {
    const session = (ops.findSurface(refs, id) orelse return null).app_session orelse return null;
    const location = terms.findTermWhere(session, id, matches) orelse return null;
    const term = location.pane.terms.items[location.term_index];
    if (term.kind != .terminal or term.rt.observation.ssh_remote_dest_present or !term.rt.live_initialized or
        term.rt.terminated or term.rt.ended_placeholder or term.agent_kind != .claude) return null;
    const identity = identityFor(session, id);
    if (identity.len == 0) return null;
    const pid = agents.agentProcessPid(term.rt.observation.foreground_processes.items, .claude) orelse return null;
    const birth = maru.pty.session.processBirth(pid) orelse return null;
    return .{ .session = session, .term = term, .pid = pid, .birth = birth, .identity = digest(identity) };
}

fn foreground(live: Target) bool {
    if (comptime builtin.os.tag != .macos) return false;
    const process = origin.procInfo(live.pid) orelse return false;
    if (process.zombie or !process.has_ctty or process.pgid <= 0 or process.pgid != process.tpgid) return false;
    const sid = origin.sessionOf(live.pid) orelse return false;
    return live.session.surfaceForSessionLeader(sid) == live.term.surface.id and
        maru.pty.session.processBirth(live.pid) == live.birth;
}

fn nowMs(io: std.Io) u64 {
    return @intCast(@max(0, @divFloor(std.Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms)));
}

const notion_page = "https://app.notion.com/p/";

fn pageId(url: []const u8) ?[32]u8 {
    if (!std.mem.startsWith(u8, url, notion_page)) return null;
    const slug = url[notion_page.len..];
    if (slug.len < 32) return null;
    for (slug) |char| {
        if (!std.ascii.isAlphanumeric(char) and char != '-' and char != '_') return null;
    }
    const id = slug[slug.len - 32 ..];
    for (id) |char| if (!std.ascii.isHex(char)) return null;
    return id[0..32].*;
}

pub fn execute(a: std.mem.Allocator, refs: []const ops.Ref, caller: ?u64, spec: *const maru.session.control_automation.Spec, params: std.json.Value) !std.json.Value {
    const p = params.object;
    if (std.mem.eql(u8, spec.verb, "bind")) {
        const id = caller orelse return error.Unauthorized;
        const live = target(refs, id) orelse return error.SlackTargetUnavailable;
        if (!foreground(live)) return error.SlackTargetUnavailable;
        if (binding) |*current| {
            if (current.id != id and ops.findSurface(refs, current.id) != null and !maru.pty.session.processHasEnded(current.pid, current.birth)) return error.ResourceBusy;
        }
        var random: [32]u8 = undefined;
        try live.session.io.randomSecure(&random);
        const token = std.fmt.bytesToHex(random, .lower);
        const value = try ops.json(a, .{ .id = id, .token = &token });
        binding = .{ .id = id, .pid = live.pid, .birth = live.birth, .identity = live.identity, .credential = digest(&token) };
        return value;
    }
    const current = if (binding) |*value| value else return error.Unauthorized;
    if (std.mem.eql(u8, spec.verb, "revoke")) {
        if (caller != current.id) return error.Unauthorized;
        const value = try ops.json(a, .{ .status = "revoked" });
        binding = null;
        return value;
    }
    // A bot can present this narrow credential from outside a Maru pane.
    // The connected pane can also use the same action through its verified origin.
    if (caller != current.id) {
        const token = (p.get("token") orelse return error.Unauthorized).string;
        if (!std.crypto.timing_safe.eql([32]u8, current.credential, digest(token))) return error.Unauthorized;
    }
    const request_id = p.get("request_id").?.string;
    if (request_id.len == 0) return error.InvalidText;
    const key = digest(request_id);
    const submit = std.mem.eql(u8, spec.verb, "submit");
    const page = if (submit) pageId(p.get("url").?.string) orelse return error.InvalidPath else undefined;
    for (current.receipts[0..current.count]) |receipt| {
        if (!std.mem.eql(u8, &key, &receipt.key)) continue;
        if (submit and !std.mem.eql(u8, &page, &receipt.page)) return error.RequestConflict;
        return ops.json(a, .{ .status = @tagName(receipt.state) });
    }
    if (!submit) return error.TaskNotFound;
    const session = (ops.findSurface(refs, current.id) orelse return error.TargetClosed).app_session orelse return error.TargetClosed;
    if (maru.pty.session.processBirth(current.pid) != current.birth or
        !std.mem.eql(u8, &digest(identityFor(session, current.id)), &current.identity)) return error.TargetClosed;
    const value = try ops.json(a, .{ .status = "pending" });
    try current.add(.{ .key = key, .page = page, .expires_ms = nowMs(session.io) + 300 * std.time.ms_per_s });
    return value;
}

pub fn hasPending() bool {
    const current = if (binding) |*value| value else return false;
    if (current.entered != null) return true;
    for (current.receipts[0..current.count]) |receipt| if (receipt.state == .pending) return true;
    return false;
}

pub fn reset() void {
    binding = null;
}

pub fn pump(refs: []const ops.Ref, io: std.Io) void {
    const current = if (binding) |*value| value else return;
    if (!hasPending()) return;
    const now = nowMs(io);
    if (now -| current.last_poll_ms < 250) return;
    current.last_poll_ms = now;
    const session = if (ops.findSurface(refs, current.id)) |ref| ref.app_session else null;
    const closed = session == null or maru.pty.session.processBirth(current.pid) != current.birth or
        !std.mem.eql(u8, &digest(identityFor(session.?, current.id)), &current.identity);
    for (current.receipts[0..current.count]) |*receipt| {
        if (receipt.state == .pending and (closed or now >= receipt.expires_ms)) receipt.state = .cancelled;
    }
    if (closed) {
        current.entered = null;
        return;
    }
    const live = target(refs, current.id) orelse return;
    if (live.pid != current.pid or !foreground(live)) return;
    deliver(current, live.session, live.term);
}

/// Hands over the oldest pending ticket once Claude can take it. Idleness, an unsent draft, an open
/// question and a lost Enter are judged by the lead's delivery path, so both senders behave alike.
fn deliver(current: *Binding, session: *root.AppSession, term: *root.Term) void {
    if (current.entered) |*entered| {
        if (!chief.landed(session, term, entered)) return;
        current.entered = null;
    }
    const receipt = for (current.receipts[0..current.count]) |*receipt| {
        if (receipt.state == .pending) break receipt;
    } else return;
    if (chief.holds(session, term) != null) return;
    const multiline = terms.bracketedPasteFor(session, term.surface.id) orelse return;
    var link: [notion_page.len + 32]u8 = undefined;
    var buf: [512]u8 = undefined;
    const prompt = maru.i18n.format(&buf, maru.i18n.t(.slack_ticket_prompt), &.{.{ .s = std.fmt.bufPrint(&link, notion_page ++ "{s}", .{receipt.page}) catch unreachable }});
    current.entered = chief.enter(session, term, prompt, multiline);
    receipt.state = .submitted;
}

test "Slack ticket target rejects payloads beyond a Notion page reference" {
    const Case = struct { url: []const u8, valid: bool = false };
    for ([_]Case{
        .{ .url = "https://app.notion.com/p/0123456789abcdef0123456789abcdef", .valid = true },
        .{ .url = "https://app.notion.com/p/title-0123456789abcdef0123456789abcdef", .valid = true },
        .{ .url = "https://app.notion.com/p/0123456789abcdef0123456789abcdef?query" },
        .{ .url = "https://other.test/0123456789abcdef0123456789abcdef" },
        .{ .url = "http://app.notion.com/p/0123456789abcdef0123456789abcdef" },
        .{ .url = "https://app.notion.com@other.test/p/0123456789abcdef0123456789abcdef" },
        .{ .url = "https://app.notion.com/p/a/0123456789abcdef0123456789abcdef" },
        .{ .url = "https://app.notion.com/p/0123456789abcdef0123456789abcdeg" },
        .{ .url = "https://app.notion.com/p/123" },
        .{ .url = "https://app.notion.com/p/%0d0123456789abcdef0123456789abcdef" },
        .{ .url = "https://app.notion.com/p/a\r0123456789abcdef0123456789abcdef" },
        .{ .url = "https://app.notion.com/p/a#0123456789abcdef0123456789abcdef" },
    }) |case| try std.testing.expectEqual(case.valid, pageId(case.url) != null);
}

test "Slack ticket receipt requires its credential and rejects conflicting replay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const token = "test-credential";
    const page = "0123456789abcdef0123456789abcdef";
    binding = .{ .id = 12, .pid = 10, .birth = 1, .identity = digest("session"), .credential = digest(token) };
    defer reset();
    binding.?.receipts[0] = .{ .key = digest("test-1"), .page = page.*, .expires_ms = 900, .state = .submitted };
    binding.?.count = 1;

    const spec = maru.session.control_automation.find("slack.submit").?;
    const request = try ops.json(a, .{ .request_id = "test-1", .url = "https://app.notion.com/p/" ++ page, .token = token });
    const wrong_token = try ops.json(a, .{ .request_id = "test-1", .url = "https://app.notion.com/p/" ++ page, .token = "wrong" });
    try std.testing.expectError(error.Unauthorized, execute(a, &.{}, null, spec, wrong_token));
    const replay = try execute(a, &.{}, null, spec, request);
    try std.testing.expectEqualStrings("submitted", replay.object.get("status").?.string);
    const conflict = try ops.json(a, .{ .request_id = "test-1", .url = "https://app.notion.com/p/1123456789abcdef0123456789abcdef", .token = token });
    try std.testing.expectError(error.RequestConflict, execute(a, &.{}, null, spec, conflict));
    try std.testing.expectEqual(@as(usize, 1), binding.?.count);
    try std.testing.expectError(error.Unauthorized, execute(a, &.{}, 13, maru.session.control_automation.find("slack.revoke").?, .{ .object = .empty }));
}

test "Slack ticket receipts make room by dropping the oldest settled one" {
    binding = .{ .id = 12, .pid = 10, .birth = 1, .identity = digest("session"), .credential = digest("t") };
    defer reset();
    const current = &binding.?;
    const page: [32]u8 = @splat('a');
    for (0..current.receipts.len) |i| try current.add(.{ .key = @splat(@intCast(i)), .page = page, .expires_ms = 0 });
    // Every ticket still waits: a new one is refused instead of losing a waiting one.
    try std.testing.expectError(error.QueueFull, current.add(.{ .key = @splat(0), .page = page, .expires_ms = 1 }));
    current.receipts[3].state = .submitted;
    current.receipts[9].state = .cancelled;
    try current.add(.{ .key = @splat(200), .page = page, .expires_ms = 7 });
    try std.testing.expectEqual(current.receipts.len, current.count);
    try std.testing.expectEqual(@as(u8, 2), current.receipts[2].key[0]);
    try std.testing.expectEqual(@as(u8, 4), current.receipts[3].key[0]);
    try std.testing.expectEqual(State.cancelled, current.receipts[8].state);
    try std.testing.expectEqual(@as(u64, 7), current.receipts[current.count - 1].expires_ms);
}

/// The product-window half of the judges lives beside the lead stage in `app_session.zig`.
pub const testing = if (builtin.is_test) struct {
    pub const Ticket = State;
    /// Binds the pane without a live process; `deliver` is what the stage drives.
    pub fn bind(id: u64) void {
        binding = .{ .id = id, .pid = 0, .birth = 0, .identity = digest(""), .credential = digest("") };
    }
    pub fn submit(tag: u8) !void {
        try binding.?.add(.{ .key = @splat(tag), .page = @splat('a'), .expires_ms = std.math.maxInt(u64) });
    }
    pub fn state(tag: u8) Ticket {
        for (binding.?.receipts[0..binding.?.count]) |receipt| if (receipt.key[0] == tag) return receipt.state;
        unreachable;
    }
    /// Makes the last hand-over older than the wait for Claude to react.
    pub fn age() void {
        binding.?.entered.?.at_ms -|= 60_000;
        binding.?.entered.?.wall += 60_000;
    }
    pub fn step(session: *root.AppSession, term: *root.Term) void {
        deliver(&binding.?, session, term);
    }
} else struct {};
