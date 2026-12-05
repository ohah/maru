//! App-owned PTYs use the same mailbox policy as persistent hosts. Caller proof
//! comes from the existing control dispatcher and the live foreground process.
const std = @import("std");
const maru = @import("maru");
const root = @import("app_session.zig");
const ops = @import("control_automation.zig");
const terms = @import("app_session/term.zig");
const messages = maru.session.control_agent_mailbox;
const requests = maru.session.control_agent_request;
const allocator = std.heap.c_allocator;
var mailbox: messages.Mailbox = .{};
const Actor = struct { address: messages.Agent, provider: maru.agent_role.Provider, pid: i32, io: std.Io };

fn sameSurface(id: u64, term: *root.Term) bool {
    return id == term.surface.id;
}
fn actor(refs: []const ops.Ref, id: u64, peer: ?i32) ?Actor {
    for (refs) |ref| {
        const session = ref.app_session orelse continue;
        const loc = terms.findTermWhere(session, id, sameSurface) orelse continue;
        const term = loc.pane.terms.items[loc.term_index];
        if (term.kind != .terminal or term.surface.remote != null or !term.rt.live_initialized or term.rt.terminated) return null;
        const terminal_slot = session.term_backend.terminalForHostLifecycle(term.rt.handle) orelse return null;
        if (terminal_slot.live_pty.session.childExitedWithoutReap() catch true) return null;
        const provider = terminal_slot.live_pty.session.foregroundAgent(peer) orelse return null;
        return .{ .address = .{ .runtime_id = id, .incarnation = provider.birth }, .provider = provider.provider, .pid = provider.pid, .io = session.io };
    }
    return null;
}
const Context = struct {
    refs: []const ops.Ref,
    fn canSend(raw: *const anyopaque, _: messages.Agent, recipient: messages.Agent) bool {
        const self: *const Context = @ptrCast(@alignCast(raw));
        const id = std.math.cast(u64, recipient.runtime_id) orelse return false;
        const found = actor(self.refs, id, null) orelse return false;
        return std.meta.eql(found.address, recipient);
    }
};

pub fn execute(a: std.mem.Allocator, refs: []const ops.Ref, source: u64, peer_pid: i32, spec: *const maru.session.control_automation.Spec, params: std.json.Value) !std.json.Value {
    if (peer_pid <= 1) return error.Unauthorized;
    const caller = actor(refs, source, peer_pid) orelse return error.Unauthorized;
    if (std.mem.eql(u8, spec.verb, "self")) return ops.json(a, .{
        .address = requests.WireAddress.fromAgent(caller.address),
        .provider = @tagName(caller.provider),
        .now = @divFloor(std.Io.Clock.awake.now(caller.io).nanoseconds, std.time.ns_per_s),
    });
    if (std.mem.eql(u8, spec.verb, "list")) {
        const Row = struct { address: requests.WireAddress, provider: []const u8, self: bool };
        var rows: std.ArrayList(Row) = .empty;
        for (refs) |ref| {
            const session = ref.app_session orelse continue;
            for (session.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
                if (actor(refs, term.surface.id, null)) |found| try rows.append(a, .{
                    .address = requests.WireAddress.fromAgent(found.address),
                    .provider = @tagName(found.provider),
                    .self = std.meta.eql(found.address, caller.address),
                });
            };
        }
        return ops.json(a, .{ .agents = rows.items, .truncated = false });
    }
    const method = requests.Method.parse(spec.wire) orelse return error.ClientSideWaitRequired;
    const request = try requests.parse(method, params);
    const now_ns = std.Io.Clock.awake.now(caller.io).nanoseconds;
    const now: u64 = @intCast(@max(0, @divFloor(now_ns, std.time.ns_per_s)));
    if (request == .send) mailbox.expire(allocator, now);
    const context: Context = .{ .refs = refs };
    mailbox.reapProcesses(allocator, maru.pty.session.processHasEnded);
    const recipient = if (request == .send) actor(refs, std.math.cast(u64, request.send.recipient.runtime_id) orelse return error.UnknownRecipient, null) else null;
    const result = try requests.execute(&mailbox, allocator, .{
        .caller = caller.address,
        .context = &context,
        .can_send = Context.canSend,
    }, request, now);
    if (request == .send) if (recipient) |target| mailbox.noteProcesses(caller.address, request.send.id, caller.pid, target.pid);
    const bytes = try requests.serializeResult(a, result);
    return (try std.json.parseFromSlice(std.json.Value, a, bytes, .{})).value;
}

pub fn runtimeEnded(id: u64) void {
    mailbox.runtimeExited(allocator, id);
}
