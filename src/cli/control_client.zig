//! 컨트롤 플레인 **소켓 클라이언트** — 발견 → connect → `auth.self` → 요청 전송 → 응답 수신.
//!
//! **`cli/`에서 유일하게 impure한 모듈이다.** 나머지 `cli/*`(sessions·browser·runtime·trace)는 "파싱과
//! wire만, 소켓/OS 0"을 계약으로 선언한다. 그 계약을 지키려면 syscall 접착이 갈 곳이 필요한데, 예전에는
//! 그 자리가 `main.zig`였다 — 그래서 `main.zig`가 얇은 디스패처여야 한다는 규칙
//! ([docs/project-structure.md](../../docs/project-structure.md) `src/cli/`)과 정면으로 부딪쳤다.
//! 접착을 여기로 모으면 **두 규칙이 동시에 성립한다**: 순수 모듈은 계속 순수하고, main은 디스패치만 한다.
//!
//! **왜 `cli/` 안인가.** 이 코드의 소비자가 CLI 서브커맨드뿐이기 때문이다(`sessions`·`session`·`browser`).
//! GUI 쪽 컨트롤 플레인은 서버이고 `platform/macos/control_socket.zig`가 따로 소유한다 — 클라이언트와
//! 서버를 한 파일에 두면 "누가 누구에게 말하는가"가 흐려진다.
//!
//! 순수 정책(경로 규칙·소켓 선택 판정)은 여전히 [`sessions.zig`](sessions.zig)가 소유한다. 여기는
//! getenv·readdir·socket·connect·read·write **syscall만** 한다(§11 L4).
const std = @import("std");
const cp = @import("../session/control_plane.zig");
const sessions = @import("sessions.zig");
const automation = @import("automation.zig");

/// Installed by native main before serving CLI/MCP. This stateless adapter owns
/// no caller credentials and keeps the shared CLI package independent of host modules.
pub const AgentTransport = *const fn (std.Io, std.mem.Allocator, automation.Request, *std.Io.Writer, *std.Io.Writer) anyerror!void;
var agent_transport: ?AgentTransport = null;
pub fn installAgentTransport(run: AgentTransport) void {
    std.debug.assert(agent_transport == null or agent_transport.? == run);
    agent_transport = run;
}

/// CLI and MCP deliberately share transport, caller proof, response and error semantics.
pub fn runAutomation(io: std.Io, allocator: std.mem.Allocator, req: automation.Request, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    if (req.spec.transport == .agent) {
        try checkCallCancellation();
        const run = agent_transport orelse return error.UnsupportedAgentTransport;
        return run(io, allocator, req, stdout, stderr);
    }
    return runControlAutomation(io, allocator, req, stdout, stderr);
}

/// Client-side wait keeps the application's owner thread free to deliver the reply.
pub fn runLocalAgent(io: std.Io, allocator: std.mem.Allocator, req: automation.Request, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    if (comptime gate != null) return runControlAutomation(io, allocator, req, stdout, stderr);
    if (!std.mem.eql(u8, req.spec.verb, "wait")) return runControlAutomation(io, allocator, req, stdout, stderr);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var params: std.json.ObjectMap = .empty;
    try params.put(a, "request_id", req.params.object.get("request_id").?);
    const status: automation.Request = .{ .spec = @import("../session/control_automation.zig").find("agent.status").?, .params = .{ .object = params } };
    const wire = try status.wire(a, .{ .number = 1 });
    const seconds = if (req.params.object.get("timeout_seconds")) |value| value.integer else 30;
    const end = std.Io.Clock.awake.now(io).nanoseconds + @as(i128, seconds) * std.time.ns_per_s;
    while (std.Io.Clock.awake.now(io).nanoseconds < end) {
        try checkCallCancellation();
        const response = fetchResponseAsUntil(io, allocator, wire, stderr, .pane, .{ .io = io, .end_ns = end }) catch |err| switch (err) {
            error.DeadlineExceeded => break,
            else => return err,
        };
        defer allocator.free(response);
        const parsed = try cp.parseMessage(allocator, response);
        defer parsed.deinit();
        if (parsed.message != .response) return error.InvalidResponse;
        const reply = parsed.message.response;
        const value = reply.result;
        const pending = if (value) |result| result == .object and result.object.get("status") != null and
            result.object.get("status").? == .string and std.mem.eql(u8, result.object.get("status").?.string, "pending") else false;
        if (reply.err != null or !pending) {
            try stdout.writeAll(response);
            try stdout.writeAll("\n");
            try stdout.flush();
            if (reply.err != null) return error.RemoteError;
            return;
        }
        const left = end - std.Io.Clock.awake.now(io).nanoseconds;
        if (left > 0) try std.Io.sleep(io, .fromNanoseconds(@intCast(@min(left, 250 * std.time.ns_per_ms))), .awake);
    }
    try stdout.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"status\":\"timed_out\"}}\n");
    try stdout.flush();
}

/// Also used by the native agent adapter for app-owned (non-host) terminals.
pub fn runControlAutomation(io: std.Io, allocator: std.mem.Allocator, req: automation.Request, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    if (comptime gate != null) {
        try stderr.print("{s}\n", .{gate.?});
        return error.UnsupportedPlatform;
    }
    const bytes = try req.wire(allocator, .{ .number = 1 });
    defer allocator.free(bytes);
    const response = if (std.mem.eql(u8, req.spec.wire, "session.capture"))
        try fetchCaptureResponse(io, allocator, bytes, stderr)
    else if (std.mem.eql(u8, req.spec.wire, "session.subscribeOutput"))
        try fetchOutputResponse(io, allocator, bytes, stderr)
    else if (std.mem.eql(u8, req.spec.wire, "events.subscribe"))
        try fetchEventsResponse(io, allocator, bytes, stderr)
    else
        try fetchResponse(io, allocator, bytes, stderr);
    defer allocator.free(response);
    const parsed = try cp.parseMessage(allocator, response);
    defer parsed.deinit();
    if (parsed.message != .response) return error.InvalidResponse;
    if (!cp.idEql(parsed.message.response.id, .{ .number = 1 })) return error.InvalidResponse;
    try stdout.writeAll(response);
    try stdout.writeAll("\n");
    try stdout.flush();
    if (parsed.message.response.err != null) return error.RemoteError;
}

/// A capture is published only after its exact ID, sequence, byte count and terminal marker
/// agree. EOF/cancellation never turns a partial screen into a successful CLI/MCP result.
fn fetchCaptureResponse(io: std.Io, gpa: std.mem.Allocator, request: []const u8, stderr: *std.Io.Writer) ![]u8 {
    const wire = @import("../session/control_capture.zig");
    const fd = try connectSendAs(io, gpa, request, stderr, .pane);
    defer closeConnection(fd);
    var framer: cp.Framer = .{};
    defer framer.deinit(gpa);
    var ack: ?[]u8 = null;
    defer if (ack) |bytes| gpa.free(bytes);
    var capture_id: u64 = 0;
    var generation: u64 = 0;
    var expected: usize = 0;
    var seq: u32 = 0;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    while (true) {
        while (try framer.next()) |line| {
            const parsed = try cp.parseMessage(gpa, line);
            defer parsed.deinit();
            if (parsed.message == .response) {
                if (ack != null) return error.InvalidCapture;
                const response = parsed.message.response;
                if (!cp.idEql(response.id, .{ .number = 1 })) return error.InvalidCapture;
                if (response.err != null) return gpa.dupe(u8, line);
                const value = response.result orelse return error.InvalidCapture;
                if (value != .object) return error.InvalidCapture;
                if (!value.object.contains("capture_id")) {
                    const content = value.object.get("text") orelse return error.InvalidCapture;
                    const truncated = value.object.get("truncated") orelse return error.InvalidCapture;
                    if (value.object.count() != 4 or content != .string or truncated != .bool or content.string.len > 8 * 1024 * 1024 or
                        try captureInteger(value, "rows") > 100000) return error.InvalidCapture;
                    _ = try captureInteger(value, "first_row");
                    return gpa.dupe(u8, line);
                }
                capture_id = try captureInteger(value, "capture_id");
                generation = try captureInteger(value, "generation");
                expected = std.math.cast(usize, try captureInteger(value, "bytes")) orelse return error.InvalidCapture;
                if (capture_id == 0 or expected > 8 * 1024 * 1024) return error.InvalidCapture;
                ack = try gpa.dupe(u8, line);
            } else if (parsed.message == .notification) {
                const notification = parsed.message.notification;
                if (std.mem.eql(u8, notification.method, "hello") and ack == null) continue;
                if (ack == null) return error.InvalidCapture;
                const params = notification.params orelse return error.InvalidCapture;
                if (try captureInteger(params, "capture_id") != capture_id) return error.InvalidCapture;
                if (std.mem.eql(u8, notification.method, wire.chunk_method)) {
                    if (try captureInteger(params, "generation") != generation or try captureInteger(params, "seq") != seq) return error.InvalidCapture;
                    const encoding = params.object.get("encoding") orelse return error.InvalidCapture;
                    const data = params.object.get("data") orelse return error.InvalidCapture;
                    if (encoding != .string or !std.mem.eql(u8, encoding.string, "base64") or data != .string) return error.InvalidCapture;
                    const decoder = std.base64.standard.Decoder;
                    const len = try decoder.calcSizeForSlice(data.string);
                    if (len == 0 or len > wire.default_chunk_size or len > expected -| text.items.len) return error.InvalidCapture;
                    const offset = text.items.len;
                    try text.resize(gpa, offset + len);
                    try decoder.decode(text.items[offset..], data.string);
                    seq += 1;
                } else if (std.mem.eql(u8, notification.method, wire.complete_method)) {
                    if (try captureInteger(params, "generation") != generation or try captureInteger(params, "chunks") != seq or text.items.len != expected) return error.InvalidCapture;
                    if (!std.unicode.utf8ValidateSlice(text.items)) return error.InvalidCapture;
                    const metadata = try cp.parseMessage(gpa, ack.?);
                    defer metadata.deinit();
                    const object = metadata.message.response.result.?.object;
                    const body = try std.json.Stringify.valueAlloc(gpa, .{ .text = text.items, .truncated = object.get("truncated") orelse return error.InvalidCapture, .first_row = object.get("first_row") orelse return error.InvalidCapture, .rows = object.get("rows") orelse return error.InvalidCapture }, .{});
                    defer gpa.free(body);
                    const result = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
                    defer result.deinit();
                    return cp.serializeMessage(gpa, .{ .response = .{ .id = metadata.message.response.id, .result = result.value } });
                } else return error.CaptureInterrupted;
            } else return error.InvalidCapture;
        }
        var buffer: [16384]u8 = undefined;
        const n = std.c.read(fd, &buffer, buffer.len);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) return error.IncompleteCapture;
        try framer.push(gpa, buffer[0..@intCast(n)]);
    }
}

/// Raw PTY bytes are never interpreted as UTF-8. A broken/revoked stream publishes no partial batch.
fn fetchOutputResponse(io: std.Io, gpa: std.mem.Allocator, request: []const u8, stderr: *std.Io.Writer) ![]u8 {
    const fd = try connectSendAs(io, gpa, request, stderr, .pane);
    defer closeConnection(fd);
    var framer: cp.Framer = .{};
    defer framer.deinit(gpa);
    var subscription: ?u64 = null;
    var cursor: ?u64 = null;
    var seq: u64 = 0;
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    while (true) {
        while (try framer.next()) |line| {
            const parsed = try cp.parseMessage(gpa, line);
            defer parsed.deinit();
            if (parsed.message == .response) {
                const response = parsed.message.response;
                if (subscription != null or !cp.idEql(response.id, .{ .number = 1 })) return error.InvalidOutput;
                if (response.err != null) return gpa.dupe(u8, line);
                const value = response.result orelse return error.InvalidOutput;
                subscription = try captureInteger(value, "subscription_id");
                if (subscription.? == 0 or subscription.? > @import("../session/control_automation.zig").max_safe_id or value != .object or value.object.count() != 2) return error.InvalidOutput;
                const kind = value.object.get("kind") orelse return error.InvalidOutput;
                if (kind != .string or !std.mem.eql(u8, kind.string, "output")) return error.InvalidOutput;
            } else if (parsed.message == .notification) {
                const note = parsed.message.notification;
                if (std.mem.eql(u8, note.method, "hello") and subscription == null) continue;
                const params = note.params orelse return error.InvalidOutput;
                if (subscription == null or try captureInteger(params, "subscription_id") != subscription.?) return error.InvalidOutput;
                if (std.mem.eql(u8, note.method, "session.output")) {
                    if (params.object.count() != 6 or try captureInteger(params, "seq") != seq) return error.InvalidOutput;
                    const offset = try captureInteger(params, "offset");
                    const next = try captureInteger(params, "next_offset");
                    if (cursor) |previous| if (offset != previous) return error.InvalidOutput;
                    const encoding = params.object.get("encoding") orelse return error.InvalidOutput;
                    const encoded = params.object.get("data") orelse return error.InvalidOutput;
                    if (encoding != .string or !std.mem.eql(u8, encoding.string, "base64") or encoded != .string) return error.InvalidOutput;
                    const decoder = std.base64.standard.Decoder;
                    const len = try decoder.calcSizeForSlice(encoded.string);
                    if (len == 0 or len > 64 * 1024 or len > 8 * 1024 * 1024 - data.items.len or next < offset or next - offset != len) return error.InvalidOutput;
                    const old = data.items.len;
                    try data.resize(gpa, old + len);
                    try decoder.decode(data.items[old..], encoded.string);
                    seq += 1;
                    cursor = next;
                } else if (std.mem.eql(u8, note.method, "session.output.complete")) {
                    if (params.object.count() != 5) return error.InvalidOutput;
                    const status = params.object.get("status") orelse return error.InvalidOutput;
                    if (status != .string) return error.InvalidOutput;
                    const ok = std.mem.eql(u8, status.string, "ok");
                    const closed = std.mem.eql(u8, status.string, "closed");
                    const limited = std.mem.eql(u8, status.string, "limited");
                    if (!ok and !closed and !limited) return cp.serializeError(gpa, .{ .number = 1 }, .internal_error, status.string, null);
                    const end = try captureInteger(params, "cursor");
                    if (try captureInteger(params, "chunks") != seq or try captureInteger(params, "bytes") != data.items.len or (cursor != null and cursor.? != end)) return error.InvalidOutput;
                    const encoder = std.base64.standard.Encoder;
                    const encoded = try gpa.alloc(u8, encoder.calcSize(data.items.len));
                    defer gpa.free(encoded);
                    _ = encoder.encode(encoded, data.items);
                    const body = try std.json.Stringify.valueAlloc(gpa, .{ .encoding = "base64", .data = encoded, .bytes = data.items.len, .cursor = end, .closed = closed, .limited = limited }, .{});
                    defer gpa.free(body);
                    const result = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
                    defer result.deinit();
                    return cp.serializeMessage(gpa, .{ .response = .{ .id = .{ .number = 1 }, .result = result.value } });
                } else return error.InvalidOutput;
            } else return error.InvalidOutput;
        }
        var buffer: [16384]u8 = undefined;
        const n = std.c.read(fd, &buffer, buffer.len);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) return error.IncompleteOutput;
        try framer.push(gpa, buffer[0..@intCast(n)]);
    }
}

/// Events are pushed immediately on the socket, but tools return only a verified terminal batch.
fn fetchEventsResponse(io: std.Io, gpa: std.mem.Allocator, request: []const u8, stderr: *std.Io.Writer) ![]u8 {
    const fd = try connectSendAs(io, gpa, request, stderr, .pane);
    defer closeConnection(fd);
    var framer: cp.Framer = .{};
    defer framer.deinit(gpa);
    var subscription: ?u64 = null;
    var events: std.ArrayList([]u8) = .empty;
    defer {
        for (events.items) |bytes| gpa.free(bytes);
        events.deinit(gpa);
    }
    var retained: usize = 0;
    while (true) {
        while (try framer.next()) |line| {
            const parsed = try cp.parseMessage(gpa, line);
            defer parsed.deinit();
            if (parsed.message == .response) {
                const response = parsed.message.response;
                if (subscription != null or !cp.idEql(response.id, .{ .number = 1 })) return error.InvalidEvents;
                if (response.err != null) return gpa.dupe(u8, line);
                const value = response.result orelse return error.InvalidEvents;
                if (value != .object or value.object.count() != 2) return error.InvalidEvents;
                const kind = value.object.get("kind") orelse return error.InvalidEvents;
                if (kind != .string or !std.mem.eql(u8, kind.string, "events")) return error.InvalidEvents;
                subscription = try captureInteger(value, "subscription_id");
                if (subscription.? == 0 or subscription.? > @import("../session/control_automation.zig").max_safe_id) return error.InvalidEvents;
            } else if (parsed.message == .notification) {
                const note = parsed.message.notification;
                if (std.mem.eql(u8, note.method, "hello") and subscription == null) continue;
                const params = note.params orelse return error.InvalidEvents;
                if (subscription == null or try captureInteger(params, "subscription_id") != subscription.?) return error.InvalidEvents;
                if (std.mem.eql(u8, note.method, "events.complete")) {
                    if (params.object.count() != 3) return error.InvalidEvents;
                    const status = params.object.get("status") orelse return error.InvalidEvents;
                    if (status != .string) return error.InvalidEvents;
                    const limited = std.mem.eql(u8, status.string, "limited");
                    if (!limited and !std.mem.eql(u8, status.string, "ok")) return cp.serializeError(gpa, .{ .number = 1 }, if (std.mem.eql(u8, status.string, "unauthorized")) .unauthorized else if (std.mem.eql(u8, status.string, "subscriber_lagged")) .resource_busy else .internal_error, status.string, null);
                    if (try captureInteger(params, "count") != events.items.len) return error.InvalidEvents;
                    var arena = std.heap.ArenaAllocator.init(gpa);
                    defer arena.deinit();
                    const a = arena.allocator();
                    var values: std.array_list.Managed(std.json.Value) = .init(a);
                    for (events.items) |bytes| try values.append((try std.json.parseFromSlice(std.json.Value, a, bytes, .{})).value);
                    const body = try std.json.Stringify.valueAlloc(a, .{ .events = values.items, .limited = limited }, .{});
                    const result = try std.json.parseFromSlice(std.json.Value, a, body, .{});
                    return cp.serializeMessage(gpa, .{ .response = .{ .id = .{ .number = 1 }, .result = result.value } });
                }
                if (params.object.count() != 4 or try captureInteger(params, "seq") != events.items.len or events.items.len >= 256) return error.InvalidEvents;
                const kind = params.object.get("kind") orelse return error.InvalidEvents;
                const surface = params.object.get("surface") orelse return error.InvalidEvents;
                if (kind != .string or surface != .object) return error.InvalidEvents;
                const method = @import("../session/control_automation.zig").lifecycleEventMethod(kind.string) orelse return error.InvalidEvents;
                if (!std.mem.eql(u8, method, note.method)) return error.InvalidEvents;
                const id = surface.object.get("id") orelse return error.InvalidEvents;
                const surface_id = try captureInteger(id, "surface_id");
                if (surface_id == 0 or surface_id > @import("../session/control_automation.zig").max_safe_id) return error.InvalidEvents;
                _ = try captureInteger(id, "generation");
                const bytes = try std.json.Stringify.valueAlloc(gpa, .{ .kind = kind.string, .surface = surface }, .{});
                errdefer gpa.free(bytes);
                if (bytes.len > 512 * 1024 -| retained) return error.InvalidEvents;
                try events.append(gpa, bytes);
                retained += bytes.len;
            } else return error.InvalidEvents;
        }
        var buffer: [16384]u8 = undefined;
        const n = std.c.read(fd, &buffer, buffer.len);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) return error.IncompleteEvents;
        try framer.push(gpa, buffer[0..@intCast(n)]);
    }
}

fn captureInteger(value: std.json.Value, key: []const u8) !u64 {
    if (value != .object) return error.InvalidCapture;
    const field = value.object.get(key) orelse return error.InvalidCapture;
    if (field != .integer or field.integer < 0) return error.InvalidCapture;
    return @intCast(field.integer);
}
const builtin = @import("builtin");
const user_paths = @import("../user_paths.zig"); // 캐시 base·홈 판정(OS 인자 순수 정책 — 계약 §5.3)
const path_shape = @import("../path_shape.zig"); // 입구 구분자 정규화(계약 §5)

/// 컨트롤 소켓이 막힌 호스트에서 **사용자에게 보일 이유**. OS와 무관한 문구 그 자체이며, 단일 출처는 여기다 —
/// `main.zig`의 `HostGatedFeature.control_socket`이 이 값을 되돌려 준다(그 함수는 OS를 인자로 받아 Windows가
/// 아닌 호스트에서도 Windows 갈래를 답해야 하므로 아래 `gate`를 쓸 수 없다).
pub const gate_reason: []const u8 = "the control socket is not supported on Windows yet";

/// **이 빌드**에서 컨트롤 소켓이 막혀 있으면 이유, 열려 있으면 null.
///
/// **파일 스코프 const라 comptime으로 평가된다.** 그래서 `if (gate) |reason| return ...` 뒤의 POSIX 본문이
/// Windows에서 **의미 분석조차 되지 않고**, `socket`·`connect`가 undefined symbol이 되지 않는다(실측). 이것이
/// named pipe 이식 없이 Windows 빌드를 뚫는 방법이라, 런타임 분기로 바꾸면 링크가 깨진다.
pub const gate: ?[]const u8 = if (builtin.os.tag == .windows) gate_reason else null;

/// 서버는 한 줄이 1 MiB(`default_max_frame`)를 넘는 요청을 읽지 않고 연결을 버린다 — 보내다 끊기면 「인스턴스 없음」 으로 보였다
/// (W9f 적대 리뷰 5 회차). 넘으면 stderr 에 이유를 쓰고 참.
pub fn requestTooLarge(request_bytes: []const u8, stderr: *std.Io.Writer) bool {
    if (request_bytes.len <= cp.default_max_frame) return false;
    stderr.print("request too large: {d} bytes; the control channel takes at most {d} bytes per request — send less text at once.\n", .{ request_bytes.len, cp.default_max_frame }) catch {};
    return true;
}

/// 살아있는 maru 인스턴스가 없거나 connect가 실패했을 때의 graceful 종료. stderr에 안내를 쓰고
/// `error.UnknownCommand`(main이 트레이스 없이 exit 1로 접는 sentinel)를 돌려준다 — 사용자 오타/부재에
/// crash처럼 보이지 않게. `detail`은 있으면 괄호로 덧붙인다.
pub fn noInstance(stderr: *std.Io.Writer, detail: ?[]const u8) error{UnknownCommand} {
    stderr.writeAll("no running maru instance found") catch {};
    if (detail) |d| stderr.print(" ({s})", .{d}) catch {};
    stderr.writeAll(".\n") catch {};
    stderr.flush() catch {};
    return error.UnknownCommand;
}

/// 인스턴스에 붙어 요청을 보냈는데 답 없이 연결이 끝났다 — 「인스턴스가 없다」 가 아니다(W9b③ 적대 리뷰 2 회차: 페이지 대화상자에 막힌
/// op 이 30 초 뒤 거둬지자 에이전트는 「maru 가 안 떠 있다」 를 받았다). 서버는 시한(30 초)이 지난 요청을 답 없이 닫는다.
pub fn noAnswer(stderr: *std.Io.Writer) error{UnknownCommand} {
    // 서버가 연결 수 상한(16)을 넘은 연결도 hello 만 보내고 닫는다 — 시한·앱 종료와 가를 수 없어 셋을 다 적는다(W9b③ 적대 리뷰 3 회차).
    stderr.writeAll("error: maru closed the connection without answering this request (it gave up after its time limit, had too many connections open, or the app closed)\n") catch {};
    stderr.flush() catch {};
    return error.UnknownCommand;
}

/// 부분 write를 처리하는 blocking write-all(소켓 stream). 성공하면 true.
/// `platform/macos/control_socket.zig`의 writeAll과 같은 결이지만, 그 파일은 서버 쪽이라 여기 둔다.
pub fn writeAllFd(fd: std.c.fd_t, bytes: []const u8) bool {
    const c = std.c;
    const posix = std.posix;
    var off: usize = 0;
    while (off < bytes.len) {
        const n = c.write(fd, bytes.ptr + off, bytes.len - off);
        if (n < 0) {
            if (posix.errno(n) == .INTR) continue;
            return false;
        }
        if (n == 0) return false;
        off += @intCast(n);
    }
    return true;
}

/// Used only by bounded local agent waits. Ordinary browser requests retain
/// their user-driven approval lifetime. One absolute deadline covers every
/// partial write, notification, fragmented response and retry.
const WaitDeadline = struct {
    io: std.Io,
    end_ns: i128,

    fn ready(self: WaitDeadline, fd: std.c.fd_t, events: i16) !void {
        if (comptime gate != null) return error.UnsupportedTransport;
        while (true) {
            try checkCallCancellation();
            const left = self.end_ns - std.Io.Clock.awake.now(self.io).nanoseconds;
            if (left <= 0) return error.DeadlineExceeded;
            const ms: c_int = @intCast(@min(@divFloor(left + std.time.ns_per_ms - 1, std.time.ns_per_ms), std.math.maxInt(c_int)));
            var fds = [_]std.c.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
            const rc = std.c.poll(&fds, 1, ms);
            if (rc < 0) {
                if (std.posix.errno(rc) == .INTR) continue;
                return error.SocketPollFailed;
            }
            if (rc == 0) continue;
            return; // HUP/ERR is consumed by read/write or SO_ERROR, never mistaken for success.
        }
    }

    fn writeAll(self: WaitDeadline, fd: std.c.fd_t, bytes: []const u8) !bool {
        if (comptime gate != null) return error.UnsupportedTransport;
        var offset: usize = 0;
        while (offset < bytes.len) {
            try self.ready(fd, std.c.POLL.OUT);
            const rc = std.c.write(fd, bytes.ptr + offset, bytes.len - offset);
            if (rc < 0) {
                switch (std.posix.errno(rc)) {
                    .INTR, .AGAIN => continue,
                    else => return false,
                }
            }
            if (rc == 0) return false;
            offset += @intCast(rc);
        }
        return true;
    }

    fn read(self: WaitDeadline, fd: std.c.fd_t, bytes: []u8) !isize {
        if (comptime gate != null) return error.UnsupportedTransport;
        while (true) {
            try self.ready(fd, std.c.POLL.IN);
            const rc = std.c.read(fd, bytes.ptr, bytes.len);
            if (rc < 0) switch (std.posix.errno(rc)) {
                .INTR, .AGAIN => continue,
                else => return rc,
            };
            return rc;
        }
    }
};

fn writeAllUntil(fd: std.c.fd_t, bytes: []const u8, deadline: ?WaitDeadline) !bool {
    return if (deadline) |limit| limit.writeAll(fd, bytes) else writeAllFd(fd, bytes);
}

/// **컨트롤 소켓 발견→connect→auth→요청 전송(sessions/browser/screenshot CLI 공유)**: 결정론 경로(§4.2)에서 살아있는
/// 인스턴스 소켓 하나를 찾아 connect → `auth.self`(selector=`MARU_PANE_ID`·cap_nonce=null) → `request_bytes` 전송까지 한다.
/// 성공 시 **열린 fd**를 반환한다 — caller가 응답/chunk를 읽고 **close**한다(단일 응답=`fetchResponse`, chunk
/// 스트림=screenshot). 인스턴스 없음/connect 실패는 `noInstance`(graceful exit 1); 에러 반환 전 이미 만든 fd는
/// `errdefer`로 닫는다(성공 반환 시엔 caller 소유). 순수 정책(경로·발견 판정)은 `sessions.zig`, 여긴 getenv/readdir/소켓
/// syscall 접착만(§11 L4).
pub fn connectSend(io: std.Io, allocator: std.mem.Allocator, request_bytes: []const u8, stderr: *std.Io.Writer) !std.c.fd_t {
    return connectSendAs(io, allocator, request_bytes, stderr, .pane);
}

/// 셀렉터를 댈 것인가. `.pane` 은 maru 패인 셸이면 `MARU_PANE_ID` 를 자기 surface 로 주장한다(§8.4 — 종전). `.none` 은 대지 않는다 —
/// 앱 전역 상태(언어 서버 신뢰 표 — 계획 WT4b)를 다루는 명령은 자기 패인 하나로 좁힐 근거가 없고, 서버는 셀렉터를 댄 연결을 거절한다
/// (2026-10-09 사용자 결정 — 같은 uid 의 그 사용자 자신).
pub const Anchor = enum { pane, none };

fn connectSendAs(io: std.Io, allocator: std.mem.Allocator, request_bytes: []const u8, stderr: *std.Io.Writer, anchor: Anchor) !std.c.fd_t {
    return connectSendAsUntil(io, allocator, request_bytes, stderr, anchor, null);
}

fn connectSendAsUntil(io: std.Io, allocator: std.mem.Allocator, request_bytes: []const u8, stderr: *std.Io.Writer, anchor: Anchor, deadline: ?WaitDeadline) !std.c.fd_t {
    // Windows에는 이 transport가 아직 없다(백로그 — 계약 §8 "컨트롤 플레인 transport"). **인스턴스 없음으로
    // 접는다**: 그것이 이미 있는 graceful 경로이고(소켓 디렉터리가 없을 때와 같은 결과), CLI가 crash 대신
    // exit 1로 끝난다. 이 early return은 comptime 참이라 아래 POSIX 본문이 **의미 분석조차 되지 않아**
    // `c.socket`이 undefined symbol이 되지 않는다(실측 확인) — 이것이 named pipe 이식 없이 빌드를 뚫는 방법이다.
    if (gate) |reason|
        return noInstance(stderr, reason);
    if (requestTooLarge(request_bytes, stderr)) return error.UnknownCommand;

    const c = std.c;
    const posix = std.posix;

    // ── 소켓 발견: 결정론 경로 <cache>/maru/control에서 살아있는 인스턴스 소켓 하나를 찾는다(§4.2) ──
    // base 판정은 `user_paths`가 소유한다 — terminfo 캐시와 **같은 규칙**이라야 두 캐시가 같은 뿌리에
    // 산다(계약 §5.3: Windows는 `%LOCALAPPDATA%`, 그 위로 `$XDG_CACHE_HOME`이 최우선).
    const home_env: ?[]const u8 = if (c.getenv("HOME")) |h| std.mem.span(h) else null;
    const local: ?[]const u8 = if (c.getenv("LOCALAPPDATA")) |l| std.mem.span(l) else null;
    const xdg: ?[]const u8 = if (c.getenv("XDG_CACHE_HOME")) |x| std.mem.span(x) else null;
    const base_raw = user_paths.cacheBaseFor(builtin.os.tag, xdg, local);
    const home_raw = user_paths.homeDirFor(builtin.os.tag, home_env, local) orelse
        return noInstance(stderr, "cannot locate the control socket: no home directory");
    // **입구 정규화**(계약 §5). 환경변수 값은 native 구분자다 — `%LOCALAPPDATA%`는 역슬래시라 안 하면
    // 같은 뿌리가 두 철자로 갈린다(`…\Local/maru/control`). `main.zig`의 terminfo 경로는 하고 있었고
    // 여기만 빠져 있었다 — 적대적 검증에서 잡았다.
    const base: ?[]const u8 = if (base_raw) |b| try path_shape.normalizeSeparators(allocator, b) else null;
    defer if (base) |b| allocator.free(b);
    const home = try path_shape.normalizeSeparators(allocator, home_raw);
    defer allocator.free(home);
    const control_dir = try sessions.controlDir(allocator, base, home);
    defer allocator.free(control_dir);

    // control dir을 열어 `.sock` 엔트리 이름을 모은다(못 열면 = 인스턴스 없음). readdir는 L4 I/O라 여기서 한다.
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| allocator.free(n);
        names.deinit(allocator);
    }
    {
        var dir = std.Io.Dir.cwd().openDir(io, control_dir, .{ .iterate = true }) catch
            return noInstance(stderr, null);
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            // kind로 거르지 않는다 — 소켓 파일의 dir 엔트리 kind는 `.unix_domain_socket`(≠`.file`)이라 `.file`만
            // 받으면 소켓을 놓친다. `.sock` 접미사로만 거르고(같은 dir의 `<key>.lock`은 제외), 최종 판정은 pickSocket이 한다.
            if (!std.mem.endsWith(u8, entry.name, ".sock")) continue;
            try names.append(allocator, try allocator.dupe(u8, entry.name)); // entry.name은 iterator 버퍼(transient) → 복사
        }
    }

    // 발견 정책은 순수(1d pickSocket): 정확히 하나면 그 소켓, 없으면/여럿이면 graceful.
    const chosen = switch (sessions.pickSocket(names.items)) {
        .none => return noInstance(stderr, null),
        .multiple => return noInstance(stderr, "multiple maru instances found; selecting one is not supported yet"),
        .single => |name| name,
    };
    const socket_path = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ control_dir, chosen }, 0);
    defer allocator.free(socket_path);

    // ── connect(L4 syscall — 1b가 std.c로 소켓을 쓰는 선례) ──
    const fd = c.socket(posix.AF.UNIX, posix.SOCK.STREAM, 0);
    if (fd < 0) return noInstance(stderr, "cannot create the socket");
    errdefer closeConnection(fd); // 에러 반환 시 닫는다 — 성공 반환(return fd) 시엔 caller가 소유·close
    if (deadline != null) {
        const flags = c.fcntl(fd, c.F.GETFL, @as(c_int, 0));
        const nonblocking: c_int = @bitCast(posix.O{ .NONBLOCK = true });
        if (flags < 0 or c.fcntl(fd, c.F.SETFL, flags | nonblocking) < 0) return error.SocketFlagsFailed;
    }
    if (call_cancellation) |token| if (!token.attach(fd)) return error.CallCancelled;
    var addr = posix.sockaddr.un{ .family = posix.AF.UNIX, .path = undefined };
    @memset(&addr.path, 0);
    if (socket_path.len >= addr.path.len) return noInstance(stderr, null); // 경로가 sun_path 초과(비정상) → graceful
    @memcpy(addr.path[0..socket_path.len], socket_path);
    // 서버 부재(ENOENT)·stale 소켓(ECONNREFUSED) 등은 전부 graceful "인스턴스 없음"으로 접는다(crash·트레이스 금지).
    const connected = c.connect(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.un));
    if (connected != 0) {
        if (deadline) |limit| {
            switch (posix.errno(connected)) {
                .INPROGRESS, .AGAIN, .INTR => {},
                else => return noInstance(stderr, null),
            }
            try limit.ready(fd, c.POLL.OUT);
            var socket_error: c_int = 0;
            var length: c.socklen_t = @sizeOf(c_int);
            if (c.getsockopt(fd, posix.SOL.SOCKET, posix.SO.ERROR, &socket_error, &length) != 0 or
                length != @sizeOf(c_int) or socket_error != 0) return noInstance(stderr, null);
        } else return noInstance(stderr, null);
    }

    // Cancellation can win before connect completed, when shutdown had no connected
    // socket to wake. Recheck the latched state before sending any authentication/request.
    if (call_cancellation) |token| if (!token.attach(fd)) return error.CallCancelled;

    // ── A2b auth 셀렉터 전송(§8.4 1단계): caller가 자기 surface를 주장한다. maru 팬 셸엔 MARU_PANE_ID=<surface.id>가
    // 주입돼 있으므로(pty/macos appendParentEnv) 그 값을 self 셀렉터로 보낸다. maru 밖 shell엔 없어 null. cap_nonce=null:
    // CLI는 상속 capability fd(§8.5)를 안 읽는다 — browser 요청은 세션 cap 없이 §9.2 Model B needs_grant→확인 모달로 인가받는다. ──
    const selector: ?u64 = if (anchor == .none) null else if (c.getenv("MARU_PANE_ID")) |pane|
        (std.fmt.parseInt(u64, std.mem.span(pane), 10) catch null)
    else
        null;
    const auth_bytes = try cp.serializeAuthSelf(allocator, selector, null);
    defer allocator.free(auth_bytes);
    if (!try writeAllUntil(fd, auth_bytes, deadline) or !try writeAllUntil(fd, "\n", deadline))
        return noInstance(stderr, "failed to send the auth selector");

    // ── 요청 전송(응답/chunk 읽기는 caller) ──
    // **빈 요청은 안 보낸다.** 중계(`maru control --stdio`)는 자기 요청이 없고 **남의 요청을
    // 흘려 보내는** 것이라, 여기서 빈 줄을 하나 보내면 서버가 그것을 프레임으로 읽고 파싱 오류를
    // 낸다(프로토콜 §4.2 — 프레임은 한 줄이다).
    if (request_bytes.len > 0) {
        // A worker's inherited task context reaches CLI and MCP through this one transport.
        // Never silently discard a partial/malformed context and issue an unfenced request.
        const task_env = c.getenv("MARU_HUB_TASK");
        const incarnation_env = c.getenv("MARU_HUB_INCARNATION");
        var fenced: ?[]u8 = null;
        defer if (fenced) |bytes| allocator.free(bytes);
        if (task_env != null or incarnation_env != null) {
            const task = std.fmt.parseInt(u64, std.mem.span(task_env orelse return error.InvalidHubContext), 10) catch return error.InvalidHubContext;
            const incarnation = std.fmt.parseInt(u64, std.mem.span(incarnation_env orelse return error.InvalidHubContext), 10) catch return error.InvalidHubContext;
            if (incarnation == 0 or task > 9_007_199_254_740_991 or incarnation > 9_007_199_254_740_991) return error.InvalidHubContext;
            const parsed = try cp.parseMessage(allocator, request_bytes);
            defer parsed.deinit();
            if (parsed.message != .request) return error.InvalidHubContext;
            var request = parsed.message.request;
            request.maru_hub = .{ .task = task, .incarnation = incarnation };
            fenced = try cp.serializeMessage(allocator, .{ .request = request });
        }
        if (requestTooLarge(fenced orelse request_bytes, stderr)) return error.UnknownCommand;
        if (!try writeAllUntil(fd, fenced orelse request_bytes, deadline) or !try writeAllUntil(fd, "\n", deadline))
            return noInstance(stderr, "failed to send the request");
    }
    return fd; // 성공 — caller가 읽고 close(errdefer 미발동)
}

/// 소켓을 열고 `auth.self` 까지만 보낸다 — **요청은 caller 가 흘려 보낸다**.
///
/// 중계(`maru control --stdio`)의 자리다: 폰이 보낸 프레임을 그대로 밀어 넣으므로 이 층이 만들
/// 요청이 없다. 발견·연결·auth 규칙은 `connectSend` 와 **한 벌**이라야 한다 — 두 벌이면 한쪽만
/// 고쳐지고, 그 차이는 "CLI 는 붙는데 폰만 못 붙는다" 로 나타난다.
pub fn connectStream(io: std.Io, allocator: std.mem.Allocator, stderr: *std.Io.Writer) !std.c.fd_t {
    return connectSend(io, allocator, "", stderr);
}

/// **단일 응답 소켓 왕복(sessions/browser 단일-응답 CLI 공유)**: `connectSend`로 열고 hello notification skip 후
/// **첫 응답 프레임**을 alloc 소유 슬라이스로 반환(caller free·자기 kind로 render). EOF는 `noInstance`(graceful).
/// browser 요청은 grant 모달로 held될 수 있어 read가 오래 블록될 수 있다(짧은 타임아웃 금지 — §9.6).
pub fn fetchResponse(io: std.Io, allocator: std.mem.Allocator, request_bytes: []const u8, stderr: *std.Io.Writer) ![]u8 {
    return fetchResponseAs(io, allocator, request_bytes, stderr, .pane);
}

/// `fetchResponse` 에 셀렉터 여부를 고르게 한 것(`Anchor`).
pub fn fetchResponseAs(io: std.Io, allocator: std.mem.Allocator, request_bytes: []const u8, stderr: *std.Io.Writer, anchor: Anchor) ![]u8 {
    return fetchResponseAsUntil(io, allocator, request_bytes, stderr, anchor, null);
}

fn fetchResponseAsUntil(io: std.Io, allocator: std.mem.Allocator, request_bytes: []const u8, stderr: *std.Io.Writer, anchor: Anchor, deadline: ?WaitDeadline) ![]u8 {
    const c = std.c;
    const fd = try connectSendAsUntil(io, allocator, request_bytes, stderr, anchor, deadline);
    defer closeConnection(fd);

    var framer: cp.Framer = .{};
    defer framer.deinit(allocator);
    while (true) {
        // 완결 프레임을 소비한다: hello(notification)는 서버가 accept 시 먼저 보내므로 skip, 그 밖(응답)이면 반환.
        while (framer.next() catch null) |line| {
            var pm = cp.parseMessage(allocator, line) catch
                return allocator.dupe(u8, line); // 손상 응답도 caller renderResponse가 안전하게 접는다
            const is_notification = pm.message == .notification;
            pm.deinit();
            if (is_notification) continue; // hello notification skip
            return allocator.dupe(u8, line); // 첫 응답(line은 framer 버퍼라 반환 전 복사)
        }
        var buf: [4096]u8 = undefined;
        const n = if (deadline) |limit| try limit.read(fd, &buf) else c.read(fd, &buf, buf.len); // browser grant held면 사용자 클릭까지 블록(§9.6)
        if (n <= 0) break; // EOF/에러 — 응답 없이 종료(grant 무응답 timeout 서버 reap 포함)
        framer.push(allocator, buf[0..@intCast(n)]) catch return error.OutOfMemory;
    }
    return noAnswer(stderr);
}

test "컨트롤 소켓 gate는 Windows에서만 닫히고, 닫혔으면 이유가 비어 있지 않다" {
    // `gate`는 comptime 값이라 이 단언은 **이 빌드의 호스트**에 대해서만 돈다. 두 갈래를 모두 도는 검증은
    // OS를 인자로 받는 `main.zig`의 `hostGateReason` 테스트가 소유한다(공허참 회피는 거기서 한 번만).
    if (builtin.os.tag == .windows) {
        try std.testing.expect(gate != null);
        try std.testing.expect(gate.?.len > 0);
    } else {
        try std.testing.expect(gate == null);
    }
}

test "W9b③ 적대 리뷰 3 회차: 「답 없음」 은 연결 수 초과도 적는다 — 서버는 상한을 넘은 연결에 hello 만 보내고 닫는다" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try std.testing.expectEqual(error.UnknownCommand, noAnswer(&w));
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "too many connections") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "time limit") != null);
}

test "W9f 적대 리뷰 5 회차: 프레임 상한(1 MiB)을 넘는 요청은 보내기 전에 크기를 알린다 — 「인스턴스 없음」 이 아니다" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const big = try std.testing.allocator.alloc(u8, cp.default_max_frame + 1);
    defer std.testing.allocator.free(big);
    try std.testing.expect(!requestTooLarge(big[0..cp.default_max_frame], &w));
    try std.testing.expectEqual(@as(usize, 0), w.buffered().len);
    try std.testing.expect(requestTooLarge(big, &w));
    try std.testing.expect(std.mem.startsWith(u8, w.buffered(), "request too large: 1048577 bytes"));
}

/// Shared CLI/MCP metadata path: keeps pane authentication and the server's scope decisions.
/// Inspection is intentionally separate because it uses an anchor-free connection.
pub fn runSessionMetadata(io: std.Io, allocator: std.mem.Allocator, req: sessions.Request, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    if (req == .get and (req.get.inspect or req.get.anonymize)) return error.InspectionNotSupported;
    const bytes = try sessions.buildRequestBytes(allocator, req, .{ .number = 1 });
    defer allocator.free(bytes);
    const response = try fetchResponse(io, allocator, bytes, stderr);
    defer allocator.free(response);
    const kind: sessions.ResponseKind = if (req == .list) .list else .get;
    if (!try sessions.renderResponse(allocator, response, kind, stdout)) return error.UnknownCommand;
    try stdout.flush();
}

/// One MCP call owns its socket. Cancellation only shuts it down, never closes a
/// borrowed descriptor: close and deregistration share the lock, preventing fd reuse races.
pub const CallCancellation = struct {
    mutex: if (gate == null) std.c.pthread_mutex_t else struct {} = .{},
    fd: ?std.c.fd_t = null,
    cancelled: bool = false,

    pub fn cancel(self: *CallCancellation) void {
        if (comptime gate != null) {
            self.cancelled = true;
            return;
        }
        _ = std.c.pthread_mutex_lock(&self.mutex);
        defer _ = std.c.pthread_mutex_unlock(&self.mutex);
        self.cancelled = true;
        if (self.fd) |fd| _ = std.c.shutdown(fd, std.c.SHUT.RDWR);
    }

    pub fn attach(self: *CallCancellation, fd: std.c.fd_t) bool {
        if (comptime gate != null) return !self.cancelled;
        _ = std.c.pthread_mutex_lock(&self.mutex);
        defer _ = std.c.pthread_mutex_unlock(&self.mutex);
        if (self.cancelled) return false;
        self.fd = fd;
        return true;
    }

    fn detach(self: *CallCancellation, fd: std.c.fd_t) void {
        if (comptime gate != null) return;
        _ = std.c.pthread_mutex_lock(&self.mutex);
        defer _ = std.c.pthread_mutex_unlock(&self.mutex);
        if (self.fd == fd) self.fd = null;
    }

    pub fn isCancelled(self: *CallCancellation) bool {
        if (comptime gate != null) return self.cancelled;
        _ = std.c.pthread_mutex_lock(&self.mutex);
        defer _ = std.c.pthread_mutex_unlock(&self.mutex);
        return self.cancelled;
    }

    pub fn deinit(self: *CallCancellation) void {
        if (comptime gate != null) return;
        _ = std.c.pthread_mutex_destroy(&self.mutex);
    }
};

// Only the MCP worker installs this. Ordinary CLI calls retain their existing behavior.
threadlocal var call_cancellation: ?*CallCancellation = null;

/// A host Client may poison and close its original fd during a call. Hold a
/// separate CLOEXEC duplicate so cancellation cannot hit a reused descriptor.
/// Shutdown still reaches the same socket; only this registration owns the duplicate.
pub const CancellationFd = struct {
    token: ?*CallCancellation,
    fd: std.c.fd_t,
    pub fn deinit(self: CancellationFd) void {
        const token = self.token orelse return;
        if (comptime gate != null) return;
        _ = std.c.pthread_mutex_lock(&token.mutex);
        defer _ = std.c.pthread_mutex_unlock(&token.mutex);
        if (token.fd == self.fd) token.fd = null;
        _ = std.c.close(self.fd);
    }
};
pub fn registerCancellationFd(fd: std.c.fd_t) !CancellationFd {
    if (comptime gate != null) return error.CallCancelled;
    const token = call_cancellation orelse return .{ .token = null, .fd = fd };
    const duplicate = std.c.fcntl(fd, std.c.F.DUPFD_CLOEXEC, @as(c_int, 3));
    if (duplicate < 0) return error.SocketDuplicateFailed;
    errdefer _ = std.c.close(duplicate);
    if (!token.attach(duplicate)) return error.CallCancelled;
    return .{ .token = token, .fd = duplicate };
}

pub fn setCallCancellation(token: ?*CallCancellation) void {
    call_cancellation = token;
}

pub fn closeConnection(fd: std.c.fd_t) void {
    if (comptime gate != null) {
        _ = std.c.close(fd);
        return;
    }
    if (call_cancellation) |token| {
        _ = std.c.pthread_mutex_lock(&token.mutex);
        defer _ = std.c.pthread_mutex_unlock(&token.mutex);
        if (token.fd == fd) token.fd = null;
        _ = std.c.close(fd);
    } else _ = std.c.close(fd);
}

/// Cooperative checkpoint for local output publication after a socket call completed.
pub fn checkCallCancellation() !void {
    if (call_cancellation) |token| if (token.isCancelled()) return error.CallCancelled;
}

// A host Client owns its original fd; cancellation owns a separate duplicate.
// Detach/close and original-fd reuse must never shut down a new socket owner.
test "automation cancellation relinquishes a separate native fd before owner close" {
    if (comptime gate != null) return error.SkipZigTest;
    var fds: [2]std.c.fd_t = undefined;
    try std.testing.expect(std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds) == 0);
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    var token: CallCancellation = .{};
    defer token.deinit();
    setCallCancellation(&token);
    defer setCallCancellation(null);
    const registration = try registerCancellationFd(fds[0]);
    try std.testing.expect(token.fd != null and token.fd.? != fds[0]);
    registration.deinit();
    token.cancel();
    var poll = [_]std.c.pollfd{.{ .fd = fds[0], .events = std.c.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(c_int, 0), std.c.poll(&poll, 1, 0));
    try std.testing.expectEqual(@as(isize, 1), std.c.write(fds[1], "x", 1));
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(isize, 1), std.c.read(fds[0], &byte, 1));
    try std.testing.expectEqualStrings("x", &byte);
    try std.testing.expectError(error.CallCancelled, registerCancellationFd(fds[0]));
    const Reuse = struct {
        fn run(duplicate: bool) !bool {
            var original: [2]std.c.fd_t = undefined;
            try std.testing.expect(std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &original) == 0);
            var owns_original = true;
            defer if (owns_original) {
                _ = std.c.close(original[0]);
            };
            defer _ = std.c.close(original[1]);
            var replacement: [2]std.c.fd_t = undefined;
            try std.testing.expect(std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &replacement) == 0);
            defer _ = std.c.close(replacement[0]);
            defer _ = std.c.close(replacement[1]);
            var active: CallCancellation = .{};
            defer active.deinit();
            setCallCancellation(&active);
            defer setCallCancellation(null);
            const lease = if (duplicate) try registerCancellationFd(original[0]) else blk: {
                try std.testing.expect(active.attach(original[0]));
                break :blk CancellationFd{ .token = null, .fd = -1 };
            };
            defer if (duplicate) lease.deinit() else active.detach(original[0]);
            // Model native Client poison closing its own fd before this caller returns.
            _ = std.c.close(original[0]);
            owns_original = false;
            try std.testing.expect(std.c.dup2(replacement[0], original[0]) == original[0]);
            owns_original = true;
            active.cancel();
            var ready = [_]std.c.pollfd{.{ .fd = original[0], .events = std.c.POLL.IN, .revents = 0 }};
            return std.c.poll(&ready, 1, 0) != 0;
        }
    };
    // Executed negative control: borrowing the original shuts down its new owner.
    try std.testing.expect(try Reuse.run(false));
    try std.testing.expect(!try Reuse.run(true));
}
