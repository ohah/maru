//! `maru mcp` **러너**(W9f) — 표준 입력의 JSON-RPC 줄을 [`mcp.zig`](../mcp.zig)에 넘기고, 도구 호출은 `maru browser` 러너를 그대로
//! 돌려 그 출력을 도구 결과로 돌려준다. **표준 출력에는 MCP 메시지만 쓴다**(줄 하나에 메시지 하나 — stdio transport) — CLI 의 출력·
//! 안내(인스턴스 없음 등)는 버퍼로 받아 도구 결과 글에 싣는다. 표준 입력이 닫히면 끝난다.
//!
//! 도구는 한 worker에서 하나씩 처리하고, 입력 스레드는 ping·목록·취소를 계속 받는다. 컨트롤 소켓 연결은 호출마다
//! 새로 맺는다 — pane 신원(1g)이 연결마다 이 프로세스의 조상 사슬로 정해진다.
const std = @import("std");
const mcp = @import("../mcp.zig");
const browser_run = @import("../browser/run.zig");
const browser = @import("../browser.zig");
const control_client = @import("../control_client.zig");
const cp = @import("../../session/control_plane.zig");

/// 한 줄 상한 — 넘는 줄은 버리고 오류로 답한다(끝없는 입력에 메모리를 쓰지 않게). 가장 큰 정상 인자는 type 의 글·exec 의 식이다.
pub const max_line_bytes: usize = 4 * 1024 * 1024;

const SliceArgs = struct {
    items: []const []const u8,
    i: usize = 0,
    pub fn next(self: *SliceArgs) ?[]const u8 {
        if (self.i >= self.items.len) return null;
        defer self.i += 1;
        return self.items[self.i];
    }
};

/// Stdio serving uses a worker; the allocator must support concurrent access (the product passes init.gpa).
pub fn run(io: std.Io, allocator: std.mem.Allocator, args: anytype, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    var collected: std.ArrayList([]const u8) = .empty;
    defer collected.deinit(allocator);
    while (args.next()) |a| try collected.append(allocator, a);
    switch (mcp.invocation(collected.items)) {
        .serve => {},
        .serve_tasks => mcp.toolset = .tasks,
        .help => {
            try stdout.writeAll(mcp.usage);
            return stdout.flush();
        },
        .bad => {
            try stderr.writeAll("maru mcp: unexpected argument\n\n");
            try stderr.writeAll(mcp.usage);
            try stderr.flush();
            return error.UnknownCommand;
        },
    }
    // 컨트롤 소켓이 없는 빌드(Windows) — 도구가 하나도 돌 수 없으니 표준 입력을 읽기 전에 이유를 알리고 끝낸다(W9f 적대 리뷰 5 회차:
    // 그 빌드의 `std.c.read` 는 CRT fd 가 아닌 HANDLE 을 받았다). comptime 이라 아래가 그 빌드에서 분석되지 않는다.
    if (control_client.gate) |reason| return control_client.noInstance(stderr, reason);
    // A closed stdout or a shutdown socket must become EPIPE, not terminate the
    // process before owned work is revoked. Restore the caller's signal policy on exit.
    const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    var previous: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.PIPE, &ignore, &previous);
    defer std.posix.sigaction(std.posix.SIG.PIPE, &previous, null);
    // W9e②: MCP 서버는 연결 동안 사는 세션 — 흉내의 CPU·네트워크 조건은 이 프로세스(연결)와 그 에이전트가 사는 동안만(사용자 결정 7).
    browser_run.session_holder = true;
    // 클라이언트가 표준 출력을 닫았다 — 답할 곳이 없으니 조용히 끝낸다(W9f 적대 리뷰 1 회차: 스택 트레이스와 종료 1).
    return serveQuietly(io, allocator, null, stdout, stderr);
}

/// 클라이언트가 표준 출력을 닫았다 — 답할 곳이 없으니 조용히 끝낸다(W9f 적대 리뷰 1 회차: 스택 트레이스와 종료 1).
fn serveQuietly(io: std.Io, allocator: std.mem.Allocator, fd: ?std.c.fd_t, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    serveFd(io, allocator, fd, stdout, stderr) catch |e| switch (e) {
        error.WriteFailed, error.ReadInterrupted => return,
        else => return e,
    };
}

// One worker owns tool execution, while the input thread promptly handles ping,
// discovery and cancellation. The bounded queue prevents pipelined calls from
// turning stdin into unbounded memory; tool side effects remain serialized.
const ReplySink = struct {
    mutex: std.c.pthread_mutex_t = .{},
    stdout: *std.Io.Writer,
    allocator: std.mem.Allocator = std.heap.smp_allocator,
    failed: bool = false,

    fn write(self: *ReplySink, bytes: []const u8) !void {
        _ = std.c.pthread_mutex_lock(&self.mutex);
        defer _ = std.c.pthread_mutex_unlock(&self.mutex);
        if (self.failed) return error.WriteFailed;
        self.stdout.writeAll(bytes) catch {
            self.failed = true;
            return error.WriteFailed;
        };
        self.stdout.flush() catch {
            self.failed = true;
            return error.WriteFailed;
        };
    }
    // A worker allocation failure must not strand its caller. Encode this small
    // error directly through the existing writer, without allocating a result buffer.
    fn internalError(self: *ReplySink, id: cp.Id) !void {
        _ = std.c.pthread_mutex_lock(&self.mutex);
        defer _ = std.c.pthread_mutex_unlock(&self.mutex);
        errdefer self.failed = true;
        if (self.failed) return error.WriteFailed;
        try self.stdout.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
        switch (id) {
            .null => try self.stdout.writeAll("null"),
            .number => |n| try std.json.Stringify.value(n, .{}, self.stdout),
            .string => |v| try std.json.Stringify.value(v, .{}, self.stdout),
        }
        try self.stdout.writeAll(",\"error\":{\"code\":-32603,\"message\":\"MCP tool worker failed\"}}\n");
        try self.stdout.flush();
    }
    fn line(self: *ReplySink, bytes: []const u8) !void {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        try out.writer.writeAll(bytes);
        try out.writer.writeAll("\n");
        try self.write(out.written());
    }
};

const Work = struct {
    line: []u8,
    id: cp.Id,
    cancellation: control_client.CallCancellation = .{},

    fn init(a: std.mem.Allocator, line: []const u8, id: cp.Id) !*Work {
        const w = try a.create(Work);
        errdefer a.destroy(w);
        const copy = try a.dupe(u8, line);
        errdefer a.free(copy);
        w.* = .{ .line = copy, .id = switch (id) {
            .null => return error.InvalidRequestId,
            .number => id,
            .string => |s| .{ .string = try a.dupe(u8, s) },
        } };
        return w;
    }
    fn memoryBytes(self: *const Work) usize {
        return self.line.len + (if (self.id == .string) self.id.string.len else @as(usize, 0));
    }
    fn deinit(self: *Work, a: std.mem.Allocator) void {
        a.free(self.line);
        if (self.id == .string) a.free(self.id.string);
        self.cancellation.deinit();
        a.destroy(self);
    }
};

fn sameId(a: cp.Id, b: cp.Id) bool {
    return switch (a) {
        .null => false,
        .number => |n| b == .number and b.number == n,
        .string => |s| b == .string and std.mem.eql(u8, b.string, s),
    };
}

const ToolWorker = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    sink: *ReplySink,
    mutex: std.c.pthread_mutex_t = .{},
    ready: std.c.pthread_cond_t = .{},
    queue: [8]?*Work = @splat(null),
    count: usize = 0,
    queued_bytes: usize = 0,
    wake_fd: ?std.c.fd_t = null,
    active: ?*Work = null,
    stopping: bool = false,
    failed: bool = false,

    const max_queued_bytes: usize = 8 * 1024 * 1024;

    fn lock(self: *ToolWorker) void {
        _ = std.c.pthread_mutex_lock(&self.mutex);
    }
    fn unlock(self: *ToolWorker) void {
        _ = std.c.pthread_mutex_unlock(&self.mutex);
    }
    fn take(self: *ToolWorker, i: usize) *Work {
        const w = self.queue[i].?;
        self.queued_bytes -= w.memoryBytes();
        for (i..self.count - 1) |j| self.queue[j] = self.queue[j + 1];
        self.count -= 1;
        self.queue[self.count] = null;
        return w;
    }
    fn enqueue(self: *ToolWorker, w: *Work) enum { accepted, busy, duplicate, closed } {
        self.lock();
        defer self.unlock();
        if (self.stopping) return .closed;
        if (self.active) |active| if (sameId(active.id, w.id)) return .duplicate;
        for (self.queue[0..self.count]) |pending| if (sameId(pending.?.id, w.id)) return .duplicate;
        if (self.count == self.queue.len or w.memoryBytes() > max_queued_bytes - self.queued_bytes) return .busy;
        self.queue[self.count] = w;
        self.queued_bytes += w.memoryBytes();
        self.count += 1;
        _ = std.c.pthread_cond_signal(&self.ready);
        return .accepted;
    }
    fn cancel(self: *ToolWorker, id: cp.Id) void {
        self.lock();
        defer self.unlock();
        if (self.active) |w| if (sameId(w.id, id)) {
            w.cancellation.cancel();
            return;
        };
        for (0..self.count) |i| if (sameId(self.queue[i].?.id, id)) {
            self.take(i).deinit(self.allocator);
            return;
        };
    }
    fn finish(self: *ToolWorker, cancel_pending: bool) void {
        self.lock();
        defer self.unlock();
        self.stopping = true;
        if (cancel_pending) {
            if (self.active) |w| w.cancellation.cancel();
            while (self.count > 0) self.take(0).deinit(self.allocator);
        }
        _ = std.c.pthread_cond_signal(&self.ready);
    }
    fn run(self: *ToolWorker) void {
        while (true) {
            self.lock();
            while (self.count == 0 and !self.stopping) _ = std.c.pthread_cond_wait(&self.ready, &self.mutex);
            if (self.count == 0) {
                self.unlock();
                return;
            }
            const w = self.take(0);
            self.active = w;
            self.unlock();
            var out: std.Io.Writer.Allocating = .init(self.allocator);
            var err: std.Io.Writer.Allocating = .init(self.allocator);
            control_client.setCallCancellation(&w.cancellation);
            var processing_failed = false;
            handle(self.io, self.allocator, w.line, &out.writer, &err.writer) catch {
                processing_failed = true;
            };
            control_client.setCallCancellation(null);
            self.lock();
            var failed = false;
            // Serialize completion with cancellation. A cancellation that wins
            // suppresses the response, as MCP 2025-06-18 recommends.
            if (!w.cancellation.isCancelled()) {
                if (processing_failed) {
                    self.sink.internalError(w.id) catch {
                        failed = true;
                    };
                } else self.sink.write(out.written()) catch {
                    failed = true;
                };
            }
            self.active = null;
            w.deinit(self.allocator);
            out.deinit();
            err.deinit();
            if (failed) {
                self.failed = true;
                self.stopping = true;
                while (self.count > 0) self.take(0).deinit(self.allocator);
                // The input thread may be blocked with stdin still open. Do not
                // borrow-close its descriptor: wake its poll through our own pipe.
                if (self.wake_fd) |fd| _ = control_client.writeAllFd(fd, "x");
                self.unlock();
                return;
            }
            self.unlock();
        }
    }
};

fn createWakePipe() ![2]std.c.fd_t {
    var fds: [2]std.c.fd_t = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    errdefer {
        _ = std.c.close(fds[0]);
        _ = std.c.close(fds[1]);
    }
    for (&fds) |*fd| {
        // Missing stdio must stay missing; an internal pipe must not become stdin.
        if (fd.* < 3) {
            const moved = std.c.fcntl(fd.*, std.c.F.DUPFD_CLOEXEC, @as(c_int, 3));
            if (moved < 0) return error.PipeFailed;
            _ = std.c.close(fd.*);
            fd.* = moved;
        }
        if (std.c.fcntl(fd.*, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC)) < 0) return error.PipeFailed;
    }
    return fds;
}

fn serveFd(io: std.Io, allocator: std.mem.Allocator, fd: ?std.c.fd_t, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    _ = stderr;
    const wake = try createWakePipe();
    defer {
        _ = std.c.close(wake[0]);
        _ = std.c.close(wake[1]);
    }
    var sink: ReplySink = .{ .stdout = stdout, .allocator = allocator };
    defer _ = std.c.pthread_mutex_destroy(&sink.mutex);
    var worker: ToolWorker = .{ .io = io, .allocator = allocator, .sink = &sink, .wake_fd = wake[1] };
    defer _ = std.c.pthread_mutex_destroy(&worker.mutex);
    defer _ = std.c.pthread_cond_destroy(&worker.ready);
    const thread = try std.Thread.spawn(.{}, ToolWorker.run, .{&worker});
    var drained = false;
    defer if (!drained) {
        worker.finish(true);
        thread.join();
    };
    var reader: browser_run.LineReader = .{ .fd = fd, .wake_fd = wake[0], .max = max_line_bytes };
    defer reader.deinit(allocator);
    while (try reader.next(allocator)) |item| switch (item) {
        .too_long => try sink.line("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"message too large\"}}"),
        .line => |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) continue;
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            if (mcp.cancelledRequestId(arena.allocator(), line)) |id| {
                worker.cancel(id);
                continue;
            }
            switch (try mcp.handleLine(allocator, arena.allocator(), line)) {
                .none => {},
                .reply => |r| {
                    defer allocator.free(r);
                    try sink.line(r);
                },
                .call => |c| {
                    const w = try Work.init(allocator, line, c.id);
                    const result = worker.enqueue(w);
                    if (result != .accepted) {
                        w.deinit(allocator);
                        if (result == .closed) return error.WriteFailed;
                        const text = if (result == .busy) "error: MCP tool queue is full; wait for an earlier call" else "error: MCP request id is already in use";
                        const r = try mcp.toolResult(allocator, c.id, text, true);
                        defer allocator.free(r);
                        try sink.line(r);
                    }
                },
            }
        },
    };
    // EOF after a pipelined script still drains its calls, matching the original
    // stdio runner. Error/closed output instead revokes queued and active work.
    worker.finish(false);
    thread.join();
    drained = true;
    if (worker.failed or sink.failed) return error.WriteFailed;
}

fn handle(io: std.Io, allocator: std.mem.Allocator, line: []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    _ = stderr;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    switch (try mcp.handleLine(allocator, arena_state.allocator(), line)) {
        .none => {},
        .reply => |r| {
            defer allocator.free(r);
            try writeLine(stdout, r);
        },
        .call => |c| {
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            var err: std.Io.Writer.Allocating = .init(allocator);
            defer err.deinit();
            if (c.tool.group == .automation) {
                const command = @import("../automation.zig").parse(arena_state.allocator(), c.argv) catch |e| {
                    try err.writer.print("error: {s}\n", .{@errorName(e)});
                    const r = try mcp.toolResult(allocator, c.id, err.written(), true);
                    defer allocator.free(r);
                    return writeLine(stdout, r);
                };
                var failed = false;
                if (command == .request) {
                    control_client.runAutomation(io, allocator, command.request, &out.writer, &err.writer) catch |e| {
                        failed = true;
                        if (out.written().len == 0 and err.written().len == 0) try err.writer.print("error: {s}\n", .{@errorName(e)});
                    };
                } else failed = true;
                try out.writer.writeAll(err.written());
                const r = try mcp.toolResult(allocator, c.id, out.written(), failed);
                defer allocator.free(r);
                return writeLine(stdout, r);
            }
            if (c.tool.group != .browser) {
                const req = mcp.sessionRequest(c.tool, c.argv) catch |e| {
                    try err.writer.print("error: {s}\n", .{@errorName(e)});
                    const r = try mcp.toolResult(allocator, c.id, err.written(), true);
                    defer allocator.free(r);
                    return writeLine(stdout, r);
                };
                var failed = false;
                control_client.runSessionMetadata(io, allocator, req, &out.writer, &err.writer) catch |e| {
                    failed = true;
                    if (out.written().len == 0 and err.written().len == 0) try err.writer.print("error: {s}\n", .{@errorName(e)});
                };
                try out.writer.writeAll(err.written());
                const r = try mcp.toolResult(allocator, c.id, out.written(), failed);
                defer allocator.free(r);
                return writeLine(stdout, r);
            }
            // 인자를 먼저 본다 — CLI 의 도움말 전체 대신 이유 한 줄로 답한다.
            var diag: browser.Diag = .{};
            _ = browser.parseDiag(c.argv, &diag) catch |e| {
                var msg: std.Io.Writer.Allocating = .init(allocator);
                defer msg.deinit();
                try msg.writer.writeAll("error: ");
                try browser_run.writeParseReason(&msg.writer, e, diag);
                try msg.writer.writeAll("\n");
                const r = try mcp.toolResult(allocator, c.id, msg.written(), true);
                defer allocator.free(r);
                return writeLine(stdout, r);
            };
            var args: SliceArgs = .{ .items = c.argv };
            var failed = false;
            browser_run.run(io, allocator, &args, &out.writer, &err.writer, .capture) catch |e| { // 바이트를 받아 이미지로 싣는다(M5 검사 밖)
                failed = true;
                if (err.written().len == 0 and out.written().len == 0) err.writer.print("error: {s}\n", .{@errorName(e)}) catch {};
            };
            if (!failed and mcp.returnsImage(c.tool)) {
                const r = try mcp.imageResult(allocator, c.id, out.written());
                defer allocator.free(r);
                return writeLine(stdout, r);
            }
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(allocator);
            try text.appendSlice(allocator, out.written());
            try text.appendSlice(allocator, err.written());
            const r = try mcp.toolResult(allocator, c.id, text.items, failed);
            defer allocator.free(r);
            try writeLine(stdout, r);
        },
    }
}

fn writeLine(stdout: *std.Io.Writer, bytes: []const u8) !void {
    try stdout.writeAll(bytes);
    try stdout.writeAll("\n");
    try stdout.flush();
}

test "W9f 적대 리뷰 2 회차: 클라이언트가 표준 출력을 닫으면 서버는 오류 없이 끝난다" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest else {
        var fds: [2]std.c.fd_t = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
        defer _ = std.c.close(fds[0]);
        const input = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}\n";
        try std.testing.expectEqual(@as(isize, input.len), std.c.write(fds[1], input, input.len));
        _ = std.c.close(fds[1]);
        var dead = std.Io.Writer.failing;
        var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer err.deinit();
        try serveQuietly(std.testing.io, std.testing.allocator, fds[0], &dead, &err.writer);
    }
}

test "W9f 적대 리뷰 4 회차: CLI 파서가 거절한 도구 호출(로케이터 없음)은 이유 한 줄의 isError 결과다" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest else {
        var fds: [2]std.c.fd_t = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
        defer _ = std.c.close(fds[0]);
        const input = "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"browser_click\",\"arguments\":{\"surface\":1}}}\n";
        try std.testing.expectEqual(@as(isize, input.len), std.c.write(fds[1], input, input.len));
        _ = std.c.close(fds[1]);
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer err.deinit();
        try serveQuietly(std.testing.io, std.testing.allocator, fds[0], &out.writer, &err.writer);
        const line = std.mem.trimEnd(u8, out.written(), "\n");
        const p = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, line, .{});
        defer p.deinit();
        const result = p.value.object.get("result").?.object;
        try std.testing.expect(result.get("isError").?.bool);
        try std.testing.expect(std.mem.indexOf(u8, result.get("content").?.array.items[0].object.get("text").?.string, "needs one of --selector") != null);
    }
}

test "M8·D5: CLI 파서가 거절한 낱말과 스키마에 없는 키를 도구 결과가 이름으로 말한다" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest else {
        var fds: [2]std.c.fd_t = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
        defer _ = std.c.close(fds[0]);
        const input = "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"browser_click\",\"arguments\":{\"surface\":1,\"selectr\":\"a\"}}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/call\",\"params\":{\"name\":\"browser_click\",\"arguments\":{\"surface\":1,\"\\u001b[2Jx\":1}}}\n";
        try std.testing.expectEqual(@as(isize, input.len), std.c.write(fds[1], input, input.len));
        _ = std.c.close(fds[1]);
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer err.deinit();
        try serveQuietly(std.testing.io, std.testing.allocator, fds[0], &out.writer, &err.writer);
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out.written(), "\n"), '\n');
        const want = [_][]const u8{ "error: unknown argument 'selectr' for this tool (see its input schema)", "error: unknown argument '<U+001B>[2Jx' for this tool (see its input schema)" };
        for (want) |w| {
            const p = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, lines.next().?, .{});
            defer p.deinit();
            const result = p.value.object.get("result").?.object;
            try std.testing.expect(result.get("isError").?.bool);
            try std.testing.expectEqualStrings(w, result.get("content").?.array.items[0].object.get("text").?.string);
        }
    }
}

test "MCP lifecycle round 1: cancellation ids are typed and notifications only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const numeric = mcp.cancelledRequestId(a, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":7}}").?;
    const string = mcp.cancelledRequestId(a, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":\"7\"}}").?;
    try std.testing.expect(!sameId(numeric, string));
    for ([_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":null}}",
        "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":7}}",
        "broken",
    }) |bad| try std.testing.expect(mcp.cancelledRequestId(a, bad) == null);
}

test "MCP lifecycle round 2: cancellation wakes sockets without closing borrowed descriptors" {
    if (comptime control_client.gate != null) return error.SkipZigTest else {
        var fds: [2]std.c.fd_t = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds));
        defer _ = std.c.close(fds[1]);
        var token: control_client.CallCancellation = .{};
        defer token.deinit();
        control_client.setCallCancellation(&token);
        defer control_client.setCallCancellation(null);
        // Register through the same ownership seam used by connectSend.
        try std.testing.expect(token.attach(fds[0]));
        token.cancel();
        var byte: [1]u8 = undefined;
        try std.testing.expectEqual(@as(isize, 0), std.c.read(fds[1], &byte, 1));
        try std.testing.expect(std.c.fcntl(fds[0], std.c.F.GETFD) >= 0);
        control_client.closeConnection(fds[0]);
        try std.testing.expect(token.fd == null);
        var pipes: [2]std.c.fd_t = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&pipes));
        defer _ = std.c.close(pipes[0]);
        defer _ = std.c.close(pipes[1]);
        token.cancel();
        try std.testing.expect(std.c.fcntl(pipes[0], std.c.F.GETFD) >= 0);
        try std.testing.expect(!token.attach(pipes[0]));
    }
}

test "MCP lifecycle round 3: queued cancellation never starts work or cancels a different typed id" {
    if (comptime control_client.gate != null) return error.SkipZigTest else {
        const a = std.testing.allocator;
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        var sink: ReplySink = .{ .stdout = &out.writer };
        defer _ = std.c.pthread_mutex_destroy(&sink.mutex);
        var worker: ToolWorker = .{ .io = std.testing.io, .allocator = a, .sink = &sink };
        defer _ = std.c.pthread_mutex_destroy(&worker.mutex);
        defer _ = std.c.pthread_cond_destroy(&worker.ready);
        defer worker.finish(true);
        try std.testing.expectEqual(.accepted, worker.enqueue(try Work.init(a, "unused", .{ .number = 1 })));
        try std.testing.expectEqual(.accepted, worker.enqueue(try Work.init(a, "unused", .{ .string = "1" })));
        worker.cancel(.{ .number = 999 });
        try std.testing.expectEqual(@as(usize, 2), worker.count);
        worker.cancel(.{ .number = 1 });
        try std.testing.expectEqual(@as(usize, 1), worker.count);
        try std.testing.expect(sameId(worker.queue[0].?.id, .{ .string = "1" }));
        try std.testing.expectEqual(@as(usize, 0), out.written().len);
    }
}

test "MCP lifecycle round 4: bounded queue, duplicate ids and closed worker" {
    if (comptime control_client.gate != null) return error.SkipZigTest else {
        const a = std.testing.allocator;
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        var sink: ReplySink = .{ .stdout = &out.writer };
        defer _ = std.c.pthread_mutex_destroy(&sink.mutex);
        var worker: ToolWorker = .{ .io = std.testing.io, .allocator = a, .sink = &sink };
        defer _ = std.c.pthread_mutex_destroy(&worker.mutex);
        defer _ = std.c.pthread_cond_destroy(&worker.ready);
        for (0..8) |i| try std.testing.expectEqual(.accepted, worker.enqueue(try Work.init(a, "unused", .{ .number = @intCast(i) })));
        const duplicate = try Work.init(a, "unused", .{ .number = 1 });
        defer duplicate.deinit(a);
        try std.testing.expectEqual(.duplicate, worker.enqueue(duplicate));
        const overflow = try Work.init(a, "unused", .{ .number = 10 });
        defer overflow.deinit(a);
        try std.testing.expectEqual(.busy, worker.enqueue(overflow));
        worker.finish(true);
        try std.testing.expectEqual(@as(usize, 0), worker.count);
        try std.testing.expectEqual(.closed, worker.enqueue(overflow));
        try std.testing.expectEqual(@as(usize, 0), worker.queued_bytes);
        // Byte pressure is independent of the count limit.
        worker.stopping = false;
        const large = try a.alloc(u8, ToolWorker.max_queued_bytes + 1);
        defer a.free(large);
        @memset(large, 'x');
        const oversized = try Work.init(a, large, .{ .number = 11 });
        defer oversized.deinit(a);
        try std.testing.expectEqual(.busy, worker.enqueue(oversized));
        try std.testing.expectEqual(@as(usize, 0), worker.count);
        worker.finish(true);
    }
}

test "MCP lifecycle round 5: EOF drains accepted work and output stays framed" {
    if (comptime control_client.gate != null) return error.SkipZigTest else {
        const a = std.testing.allocator;
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        var sink: ReplySink = .{ .stdout = &out.writer };
        defer _ = std.c.pthread_mutex_destroy(&sink.mutex);
        var worker: ToolWorker = .{ .io = std.testing.io, .allocator = a, .sink = &sink };
        defer _ = std.c.pthread_mutex_destroy(&worker.mutex);
        defer _ = std.c.pthread_cond_destroy(&worker.ready);
        try std.testing.expectEqual(.accepted, worker.enqueue(try Work.init(a, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}", .{ .number = 1 })));
        try std.testing.expectEqual(.accepted, worker.enqueue(try Work.init(a, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}", .{ .number = 2 })));
        worker.finish(false);
        const thread = try std.Thread.spawn(.{}, ToolWorker.run, .{&worker});
        thread.join();
        try std.testing.expect(!worker.failed);
        var lines = std.mem.tokenizeScalar(u8, out.written(), '\n');
        var count: usize = 0;
        while (lines.next()) |line| {
            const parsed = try std.json.parseFromSlice(std.json.Value, a, line, .{});
            defer parsed.deinit();
            try std.testing.expect(parsed.value.object.contains("result"));
            count += 1;
        }
        try std.testing.expectEqual(@as(usize, 2), count);
    }
}

test "MCP lifecycle internal failure replies with the original id instead of stranding its caller" {
    if (comptime control_client.gate != null) return error.SkipZigTest else {
        const a = std.testing.allocator;
        var failing = std.testing.FailingAllocator.init(a, .{});
        const fa = failing.allocator();
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        var sink: ReplySink = .{ .stdout = &out.writer };
        defer _ = std.c.pthread_mutex_destroy(&sink.mutex);
        var worker: ToolWorker = .{ .io = std.testing.io, .allocator = fa, .sink = &sink };
        defer _ = std.c.pthread_mutex_destroy(&worker.mutex);
        defer _ = std.c.pthread_cond_destroy(&worker.ready);
        const w = try Work.init(fa, "{\"jsonrpc\":\"2.0\",\"id\":\"original\",\"method\":\"ping\"}", .{ .string = "original" });
        try std.testing.expectEqual(.accepted, worker.enqueue(w));
        failing.fail_index = failing.alloc_index;
        worker.finish(false);
        const thread = try std.Thread.spawn(.{}, ToolWorker.run, .{&worker});
        thread.join();
        try std.testing.expect(!worker.failed);
        try std.testing.expect(failing.has_induced_failure);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, out.written(), .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("original", parsed.value.object.get("id").?.string);
        try std.testing.expectEqual(@as(i64, -32603), parsed.value.object.get("error").?.object.get("code").?.integer);
    }
}

test "MCP lifecycle wake pipe stays above stdio and both ends are close-on-exec" {
    if (comptime control_client.gate != null) return error.SkipZigTest else {
        const fds = try createWakePipe();
        defer _ = std.c.close(fds[0]);
        defer _ = std.c.close(fds[1]);
        for (fds) |fd| {
            try std.testing.expect(fd >= 3);
            const flags = std.c.fcntl(fd, std.c.F.GETFD);
            try std.testing.expect(flags >= 0 and flags & std.c.FD_CLOEXEC != 0);
        }
    }
}
