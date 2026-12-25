//! One wall-clock budget for the complete installed hook, including stdin and writer children.
//!
//! The guard reads stdin itself and hands the shell a line that already fits its limit. The shell reads a pipe one
//! byte at a time, so a 1 MB tool result on a busy machine used up the whole budget: the event was lost and the
//! turn waited for nothing.
const std = @import("std");
const builtin = @import("builtin");
const fold = @import("maru").session.agent_hook_fold;

pub const budget_ms = 1500;

/// Beyond this only the tail is dropped; the folding then records that something oversized happened.
const max_input = 64 * 1024 * 1024;

pub fn run(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len != 1 or args[0].len == 0 or std.mem.indexOfScalar(u8, args[0], 0) != null)
        return error.InvalidArguments;
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.UnsupportedPlatform;
    const deadline = std.Io.Clock.awake.now(io).nanoseconds + budget_ms * std.time.ns_per_ms;
    const input = try readAll(io, allocator, deadline);
    defer allocator.free(input);
    var folded: [fold.max_output]u8 = undefined;
    const line = fold.reduce(input[0 .. std.mem.indexOfScalar(u8, input, '\n') orelse input.len], &folded);
    // Only the script is in argv. The payload goes to the shell through a pipe.
    // pgid=0 creates a private group so timeout also stops a blocked record/receipt child.
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", args[0] },
        .pgid = 0,
        .stdin = .pipe,
        // Codex SessionStart deliberately emits an attribution receipt on stdout.
        .stdout = .inherit,
        .stderr = .ignore,
    });
    defer {
        if (child.id) |pid| _ = std.c.kill(-pid, std.c.SIG.KILL);
        child.kill(io);
    }
    // A shell that exits without reading is not an error; its exit is what we wait for.
    feed(io, child.stdin.?.handle, &.{ line, "\n" }, deadline) catch {};
    child.stdin.?.close(io);
    child.stdin = null;
    while (true) {
        var status: c_int = 0;
        const waited = std.c.waitpid(child.id.?, &status, std.c.W.NOHANG);
        if (waited == child.id.?) {
            child.id = null; // Reaped here; inherited/ignored stdio has no owned pipe handles.
            return;
        }
        if (waited < 0 and std.c._errno().* != @backingInt(std.posix.E.INTR))
            return error.WaitFailed;
        if (std.Io.Clock.awake.now(io).nanoseconds >= deadline) return;
        try std.Io.sleep(io, .fromMilliseconds(2), .awake);
    }
}

/// Everything the provider writes until it closes the pipe, so it never blocks or gets SIGPIPE.
fn readAll(io: std.Io, allocator: std.mem.Allocator, deadline: i96) ![]u8 {
    var input: std.ArrayList(u8) = .empty;
    errdefer input.deinit(allocator);
    var chunk: [64 * 1024]u8 = undefined;
    while (true) {
        try waitFor(io, 0, std.c.POLL.IN, deadline);
        const n = std.c.read(0, &chunk, chunk.len);
        if (n == 0) return input.toOwnedSlice(allocator);
        if (n < 0) switch (std.posix.errno(n)) {
            .INTR, .AGAIN => continue,
            else => return error.ReadFailed,
        };
        const got = chunk[0..@intCast(n)];
        try input.appendSlice(allocator, got[0..@min(got.len, max_input - input.items.len)]);
    }
}

fn feed(io: std.Io, fd: std.c.fd_t, parts: []const []const u8, deadline: i96) !void {
    const flags = std.c.fcntl(fd, std.c.F.GETFL);
    // Our end only: a full pipe must return to the deadline check instead of blocking.
    if (flags < 0 or std.c.fcntl(fd, std.c.F.SETFL, flags | @as(c_int, @bitCast(std.posix.O{ .NONBLOCK = true }))) < 0)
        return error.WriteFailed;
    for (parts) |part| {
        var rest = part;
        while (rest.len > 0) {
            try waitFor(io, fd, std.c.POLL.OUT, deadline);
            const n = std.c.write(fd, rest.ptr, rest.len);
            if (n < 0) switch (std.posix.errno(n)) {
                .INTR, .AGAIN => continue,
                else => return error.WriteFailed,
            };
            rest = rest[@intCast(n)..];
        }
    }
}

fn waitFor(io: std.Io, fd: std.c.fd_t, events: i16, deadline: i96) !void {
    while (true) {
        const left = @divFloor(deadline - std.Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms);
        if (left <= 0) return error.Timeout;
        var ready: std.c.pollfd = .{ .fd = fd, .events = events, .revents = 0 };
        if (std.c.poll(@ptrCast(&ready), 1, @intCast(left)) > 0) return;
    }
}
