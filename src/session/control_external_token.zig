//! 외부 제어 토큰의 상태 기계(XC1 — docs/plans/external-control-token.md). 파일 입출력·난수는 호출자(플랫폼)가 맡고,
//! 이 모듈은 「설정 값이 이것일 때 무엇을 해야 하나」와 세대만 정한다(순수 — OS·시계 없음).
//!
//! **세대**는 토큰이 생기거나 사라질 때마다 오른다. 연결은 인증한 때의 세대를 들고, 요청마다 지금 세대와 같을 때만 외부 권한을
//! 쓴다 — 설정을 끄거나 앱이 토큰을 바꾸면 열린 연결의 권한도 곧 사라진다.
const std = @import("std");
const cp = @import("control_plane.zig");

/// 외부 호출자의 예약 번호(XC2). pane 이 없는 외부 연결이 「부른 pane」 자리에 든다 — grant 표·흐름의 철회 확인이 이 값으로
/// 돈다. surface 번호는 1 부터 단조 발급이라 이 값에 닿지 않고, JSON 의 안전한 정수 상한이라 응답에 실려도 깨지지 않는다.
pub const caller_id: u64 = 9_007_199_254_740_991;
/// 토큰을 내는 요청(중계가 첫 `auth.self` 를 보내므로 그 뒤에 온다 — `auth.grant` 와 같은 자리, 다만 응답이 있다).
pub const method = "auth.external";
/// 자기 신고 이름의 상한(기록용 — 권한을 만들지 않는다).
pub const max_client_len = 64;

/// 토큰 바이트 수(256 bit).
pub const token_len = 32;
/// 파일·wire 에 싣는 소문자 hex 길이.
pub const hex_len = token_len * 2;
pub const Token = [token_len]u8;

pub const State = struct {
    /// 지금 유효한 토큰. null 이면 외부 제어가 꺼져 있다.
    token: ?Token = null,
    generation: u64 = 0,
    /// 한 번이라도 설정을 적용했는가. 처음 적용이 「꺼짐」이면 지난 실행이 남긴 파일을 지운다(비정상 종료의 잔재).
    applied: bool = false,

    pub const Action = union(enum) {
        none,
        /// 이 토큰을 파일에 쓴다(새 값).
        write: Token,
        /// 파일을 지운다.
        delete,
    };

    /// 설정 값을 적용한다. `fresh` 는 켜야 할 때만 쓰는 새 무작위 값이다. 이미 켜져 있으면 바꾸지 않는다 —
    /// 토큰은 「앱을 켤 때마다」 바뀌지, 설정을 다시 읽을 때마다 바뀌지 않는다.
    pub fn apply(self: *State, enabled: bool, fresh: Token) Action {
        const first = !self.applied;
        self.applied = true;
        if (enabled) {
            if (self.token != null) return .none;
            self.token = fresh;
            self.generation +%= 1;
            return .{ .write = fresh };
        }
        if (self.token != null) {
            self.token = null;
            self.generation +%= 1;
            return .delete;
        }
        return if (first) .delete else .none;
    }

    /// 파일을 못 썼다 — 아무도 읽을 수 없는 토큰을 남기지 않는다.
    pub fn abandon(self: *State) void {
        if (self.token == null) return;
        self.token = null;
        self.generation +%= 1;
    }

    /// 앱이 끝난다(서버가 멈춘다). 서버가 없으면 토큰은 쓸모가 없으므로 지운다.
    pub fn shutdown(self: *State) Action {
        if (self.token == null) return .none;
        self.token = null;
        self.generation +%= 1;
        return .delete;
    }

    /// 제시된 hex 토큰이 지금 토큰과 같으면 그 세대. 길이·문자가 틀리거나 꺼져 있으면 null. 비교는 상수 시간이다.
    pub fn verify(self: *const State, presented: []const u8) ?u64 {
        const current = self.token orelse return null;
        if (presented.len != hex_len) return null;
        var decoded: Token = undefined;
        _ = std.fmt.hexToBytes(&decoded, presented) catch return null;
        if (!std.crypto.timing_safe.eql(Token, decoded, current)) return null;
        return self.generation;
    }
};

/// 외부 연결이 신고한 이름(기록용). 고정 크기라 연결 스레드에서 할당 없이 들고 다닌다.
pub const Client = struct {
    bytes: [max_client_len]u8 = undefined,
    len: u8 = 0,

    pub fn slice(self: *const Client) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// `auth.external` 을 받아들였다 — 연결이 이 세대 동안 외부 권한을 갖는다.
pub const Accepted = struct { generation: u64, client: Client };

pub const Outcome = struct {
    /// 연결에 보낼 응답(gpa 소유). 알림(id 없음)이면 null.
    response: ?[]u8,
    accepted: ?Accepted,
    /// 신고 이름 — 기록용. 꼴이 맞으면 토큰이 틀려도 싣는다(누가 두드렸나). 꼴이 틀리면 비어 있다.
    client: Client = .{},
};

/// 한 프레임이 `auth.external` 이면 처리한다(아니면 null — 보통 요청이다). `verify` 는 hex 토큰이 맞으면 세대를 돌려준다.
/// 꺼진 설정과 틀린 토큰을 가르지 않는다(균일 unauthorized — 설정 상태를 알아낼 길을 만들지 않는다). `client` 가 틀린 꼴이면
/// invalid_params 지만 토큰을 먼저 보지 않는다 — 꼴 오류가 토큰의 맞고 틀림을 드러내지 않게.
pub fn respond(gpa: std.mem.Allocator, bytes: []const u8, ctx: anytype, comptime verify: fn (@TypeOf(ctx), []const u8) ?u64) std.mem.Allocator.Error!?Outcome {
    if (std.mem.indexOf(u8, bytes, method) == null) return null; // 값싼 거름 — 대부분의 요청은 파싱하지 않는다
    var pm = cp.parseMessage(gpa, bytes) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer pm.deinit();
    const id: ?cp.Id, const params: ?std.json.Value = switch (pm.message) {
        .request => |r| if (std.mem.eql(u8, r.method, method)) .{ r.id, r.params } else return null,
        .notification => |n| if (std.mem.eql(u8, n.method, method)) .{ null, n.params } else return null,
        else => return null,
    };
    const obj = if (params) |p| switch (p) {
        .object => |o| o,
        else => return try reject(gpa, id, .invalid_params),
    } else return try reject(gpa, id, .invalid_params);
    var it = obj.iterator();
    while (it.next()) |e| if (!(std.mem.eql(u8, e.key_ptr.*, "token") or std.mem.eql(u8, e.key_ptr.*, "client"))) return try reject(gpa, id, .invalid_params);
    const token = switch (obj.get("token") orelse return try reject(gpa, id, .invalid_params)) {
        .string => |t| t,
        else => return try reject(gpa, id, .invalid_params),
    };
    var client: Client = .{};
    if (obj.get("client")) |v| {
        const name = switch (v) {
            .string => |t| t,
            else => return try reject(gpa, id, .invalid_params),
        };
        if (name.len > max_client_len or !std.unicode.utf8ValidateSlice(name)) return try reject(gpa, id, .invalid_params);
        for (name) |ch| if (ch < 0x20 or ch == 0x7f) return try reject(gpa, id, .invalid_params);
        @memcpy(client.bytes[0..name.len], name);
        client.len = @intCast(name.len);
    }
    const generation = verify(ctx, token) orelse {
        var refused = try reject(gpa, id, .unauthorized);
        refused.client = client;
        return refused;
    };
    const accepted: Accepted = .{ .generation = generation, .client = client };
    const request_id = id orelse return .{ .response = null, .accepted = accepted, .client = client };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var result: std.json.ObjectMap = .empty;
    try result.put(arena.allocator(), "external", .{ .bool = true });
    return .{ .response = try cp.serializeMessage(gpa, .{ .response = .{ .id = request_id, .result = .{ .object = result } } }), .accepted = accepted, .client = client };
}

fn reject(gpa: std.mem.Allocator, id: ?cp.Id, code: cp.ErrorCode) std.mem.Allocator.Error!Outcome {
    const request_id = id orelse return .{ .response = null, .accepted = null };
    return .{ .response = try cp.serializeError(gpa, request_id, code, code.defaultMessage(), null), .accepted = null };
}

// ── 기록(요구 5 — docs/plans/external-control-token.md 「기록」) ──────────────────────────────────────────────
//
// 줄마다 `‹unix ms›\t‹종류›\t‹연결›\t‹pid›:‹이름›\t‹부모 pid›:‹이름›\t‹신고 이름›\t‹method›\t‹대상›\t‹결과›` 이다(`lsp-trust-log` 와
// 같은 꼴 — 탭으로 칸을 가르고 개행으로 끝난다). **params 본문은 적지 않는다** — 보낸 입력(비밀번호·명령)과 스크립트가 남지 않게 method 와
// 대상 id 만 뽑는다. 중계(`maru control --stdio`)를 거치면 peer 는 `maru` 이고 실제 프로그램은 부모다.

/// 한 줄의 상한(이름·method·대상을 잘라 넣는다).
pub const max_log_line = 512;
/// 기록 파일 상한 — 넘으면 `.1` 로 하나 돌린다.
pub const max_log_file_bytes = 1024 * 1024;
const max_name = 64;
const max_method = 64;
const max_targets = 160;

pub const Party = struct { pid: i32, name: []const u8 };

pub const LogKind = enum { auth, request };

pub const Result = union(enum) {
    /// `auth.external` 을 받아들였다·거절했다.
    accepted,
    refused,
    /// 성공 응답.
    ok,
    /// 오류 응답의 코드.
    err: i64,
    /// 흐름(출력·캡처·이벤트) — 메인이 terminal 을 직접 넣어 결과를 여기서 모른다.
    stream,
};

pub const LogRecord = struct {
    at_ms: i64,
    kind: LogKind,
    connection: u64,
    peer: Party,
    parent: Party,
    client: []const u8,
    /// 요청 바이트(method·대상만 뽑는다). auth 줄은 빈 값.
    request: []const u8 = "",
    result: Result,
};

/// 기록 한 줄(개행 포함). 넘치면 이름·대상을 자른다 — 그래도 안 들어가면 null.
pub fn logLine(gpa: std.mem.Allocator, rec: LogRecord, out: []u8) ?[]const u8 {
    var w: std.Io.Writer = .fixed(out);
    var method_buf: [max_method]u8 = undefined;
    var targets_buf: [max_targets]u8 = undefined;
    const summary = summarize(gpa, rec.request, &method_buf, &targets_buf);
    w.print("{d}\t{s}\t{d}\t", .{ rec.at_ms, @tagName(rec.kind), rec.connection }) catch return null;
    writeParty(&w, rec.peer) catch return null;
    w.writeByte('\t') catch return null;
    writeParty(&w, rec.parent) catch return null;
    w.writeByte('\t') catch return null;
    writeClean(&w, rec.client, max_name) catch return null;
    w.print("\t{s}\t{s}\t", .{ summary.method, summary.targets }) catch return null;
    switch (rec.result) {
        .err => |code| w.print("error:{d}", .{code}) catch return null,
        else => w.writeAll(@tagName(rec.result)) catch return null,
    }
    w.writeByte('\n') catch return null;
    return w.buffered();
}

fn writeParty(w: *std.Io.Writer, party: Party) !void {
    try w.print("{d}:", .{party.pid});
    try writeClean(w, party.name, max_name);
}

/// 제어 문자·탭은 `?` 로 — 칸·줄 경계를 깨지 않게. 상한에서 자른다.
fn writeClean(w: *std.Io.Writer, text: []const u8, limit: usize) !void {
    for (text[0..@min(text.len, limit)]) |ch| try w.writeByte(if (ch < 0x20 or ch == 0x7f) '?' else ch);
}

const Summary = struct { method: []const u8, targets: []const u8 };

/// 요청에서 method 와 대상 id(`id`·`window`·`pane`·`workspace`·`targets`)만. 못 읽으면 `-`.
fn summarize(gpa: std.mem.Allocator, request: []const u8, method_buf: *[max_method]u8, targets_buf: *[max_targets]u8) Summary {
    if (request.len == 0) return .{ .method = method, .targets = "-" };
    var pm = cp.parseMessage(gpa, request) catch return .{ .method = "-", .targets = "-" };
    defer pm.deinit();
    const name: []const u8, const params: ?std.json.Value = switch (pm.message) {
        .request => |r| .{ r.method, r.params },
        .notification => |n| .{ n.method, n.params },
        else => return .{ .method = "-", .targets = "-" },
    };
    var mw: std.Io.Writer = .fixed(method_buf);
    writeClean(&mw, name, max_method) catch {};
    var tw: std.Io.Writer = .fixed(targets_buf);
    var any = false;
    if (params) |p| if (p == .object) {
        for ([_][]const u8{ "id", "window", "pane", "workspace", "targets" }) |key| {
            const v = p.object.get(key) orelse continue;
            if (any) tw.writeByte(',') catch break;
            any = true;
            tw.print("{s}=", .{key}) catch break;
            switch (v) {
                .integer => |i| tw.print("{d}", .{i}) catch break,
                .array => |arr| for (arr.items, 0..) |item, i| {
                    if (i > 0) tw.writeByte('+') catch break;
                    if (item == .integer) tw.print("{d}", .{item.integer}) catch break else tw.writeByte('?') catch break;
                },
                else => tw.writeByte('?') catch break,
            }
        }
    };
    return .{ .method = mw.buffered(), .targets = if (any) tw.buffered() else "-" };
}

/// 응답 바이트에서 결과만 — 오류면 코드, 아니면 성공. 우리 직렬화기의 출력이라 `"error":{` 뒤 `"code":` 를 찾는다.
pub fn resultOf(response: []const u8) Result {
    const at = std.mem.indexOf(u8, response, "\"error\":{") orelse return .ok;
    const rest = response[at..];
    const key = "\"code\":";
    const k = std.mem.indexOf(u8, rest, key) orelse return .{ .err = 0 };
    var end = k + key.len;
    while (end < rest.len and (rest[end] == '-' or std.ascii.isDigit(rest[end]))) end += 1;
    return .{ .err = std.fmt.parseInt(i64, rest[k + key.len .. end], 10) catch 0 };
}

/// 파일 내용 — 소문자 hex 64자와 개행 하나.
pub fn fileBytes(token: Token) [hex_len + 1]u8 {
    var out: [hex_len + 1]u8 = undefined;
    out[0..hex_len].* = std.fmt.bytesToHex(token, .lower);
    out[hex_len] = '\n';
    return out;
}

const testing = std.testing;

fn tok(b: u8) Token {
    return @splat(b);
}

test "control_external_token: 첫 적용이 꺼짐이면 남은 파일을 지우고 그 뒤로는 아무것도 하지 않는다" {
    var s: State = .{};
    try testing.expectEqual(State.Action.delete, s.apply(false, tok(1)));
    try testing.expectEqual(State.Action.none, s.apply(false, tok(2)));
    try testing.expectEqual(@as(u64, 0), s.generation);
    try testing.expect(s.verify(&fileBytes(tok(1))[0..hex_len].*) == null);
}

test "control_external_token: 켜면 새 값을 쓰고 다시 읽어도 바꾸지 않는다, 끄면 지우고 세대가 오른다" {
    var s: State = .{};
    try testing.expectEqualDeep(State.Action{ .write = tok(7) }, s.apply(true, tok(7)));
    try testing.expectEqual(@as(u64, 1), s.generation);
    try testing.expectEqual(State.Action.none, s.apply(true, tok(8)));
    try testing.expectEqual(@as(u64, 1), s.generation);
    const hex = fileBytes(tok(7));
    try testing.expectEqual(@as(?u64, 1), s.verify(hex[0..hex_len]));
    try testing.expectEqual(State.Action.delete, s.apply(false, tok(9)));
    try testing.expectEqual(@as(u64, 2), s.generation);
    try testing.expect(s.verify(hex[0..hex_len]) == null);
    // 다시 켜면 새 값 — 옛 토큰은 통하지 않는다.
    try testing.expectEqualDeep(State.Action{ .write = tok(9) }, s.apply(true, tok(9)));
    try testing.expect(s.verify(hex[0..hex_len]) == null);
    try testing.expectEqual(@as(?u64, 3), s.verify(fileBytes(tok(9))[0..hex_len]));
}

test "control_external_token: 틀린 길이·hex 아님·한 바이트 다름은 거절한다" {
    var s: State = .{};
    _ = s.apply(true, tok(3));
    const good = fileBytes(tok(3));
    try testing.expect(s.verify(good[0..hex_len]) != null);
    try testing.expect(s.verify(good[0 .. hex_len - 1]) == null);
    try testing.expect(s.verify(good[0 .. hex_len + 1]) == null); // 개행까지 실으면 틀린 길이
    var bad = good;
    bad[5] = 'g';
    try testing.expect(s.verify(bad[0..hex_len]) == null);
    var other = tok(3);
    other[31] ^= 1;
    try testing.expect(s.verify(fileBytes(other)[0..hex_len]) == null);
    // 대문자 hex 도 같은 바이트면 통한다(디코드 비교).
    var upper = good;
    for (upper[0..hex_len]) |*ch| ch.* = std.ascii.toUpper(ch.*);
    try testing.expect(s.verify(upper[0..hex_len]) != null);
}

test "control_external_token: 쓰기 실패와 종료는 토큰을 무효로 하고 세대를 올린다" {
    var s: State = .{};
    _ = s.apply(true, tok(4));
    s.abandon();
    try testing.expectEqual(@as(u64, 2), s.generation);
    try testing.expect(s.token == null);
    // 다음 적용이 다시 쓴다(켜짐이 유지되는 동안 파일이 없어서는 안 된다).
    try testing.expectEqualDeep(State.Action{ .write = tok(5) }, s.apply(true, tok(5)));
    try testing.expectEqual(State.Action.delete, s.shutdown());
    try testing.expectEqual(State.Action.none, s.shutdown());
    try testing.expectEqual(@as(u64, 4), s.generation);
}

test "control_external_token: 파일 내용은 소문자 hex 64자와 개행" {
    var t: Token = undefined;
    for (&t, 0..) |*b, i| b.* = @intCast(i * 7 % 256);
    const bytes = fileBytes(t);
    try testing.expectEqual(@as(u8, '\n'), bytes[hex_len]);
    for (bytes[0..hex_len]) |ch| try testing.expect(std.ascii.isDigit(ch) or (ch >= 'a' and ch <= 'f'));
}

const Fake = struct {
    state: *const State,
    calls: *usize,
    fn verify(self: Fake, token: []const u8) ?u64 {
        self.calls.* += 1;
        return self.state.verify(token);
    }
};

fn fakeRespond(state: *const State, calls: *usize, line: []const u8) !?Outcome {
    return respond(testing.allocator, line, Fake{ .state = state, .calls = calls }, Fake.verify);
}

test "control_external_token: auth.external 은 맞는 토큰에 external:true 와 세대를, 틀린 토큰에 균일 unauthorized 를 답한다" {
    var s: State = .{};
    _ = s.apply(true, tok(6));
    const hex = fileBytes(tok(6));
    var calls: usize = 0;
    var buf: [256]u8 = undefined;
    const good = try std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"auth.external\",\"params\":{{\"token\":\"{s}\",\"client\":\"svc\"}}}}", .{hex[0..hex_len]});
    const out = (try fakeRespond(&s, &calls, good)).?;
    defer testing.allocator.free(out.response.?);
    try testing.expect(std.mem.indexOf(u8, out.response.?, "\"external\":true") != null);
    try testing.expect(std.mem.indexOf(u8, out.response.?, "\"id\":7") != null);
    try testing.expectEqual(@as(u64, 1), out.accepted.?.generation);
    try testing.expectEqualStrings("svc", out.accepted.?.client.slice());
    try testing.expectEqualStrings("svc", out.client.slice());

    var wrong = fileBytes(tok(5));
    var bad_buf: [256]u8 = undefined;
    const bad = try std.fmt.bufPrint(&bad_buf, "{{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"auth.external\",\"params\":{{\"token\":\"{s}\"}}}}", .{wrong[0..hex_len]});
    const denied = (try fakeRespond(&s, &calls, bad)).?;
    defer testing.allocator.free(denied.response.?);
    try testing.expect(denied.accepted == null);
    try testing.expect(std.mem.indexOf(u8, denied.response.?, "-32002") != null);
    try testing.expectEqualStrings("", denied.client.slice()); // 신고하지 않았다

    // 꺼진 설정 — 같은 응답(설정 상태를 가르지 않는다).
    _ = s.apply(false, tok(0));
    const off = (try fakeRespond(&s, &calls, good)).?;
    defer testing.allocator.free(off.response.?);
    try testing.expect(off.accepted == null);
    try testing.expectEqualStrings("svc", off.client.slice()); // 거절돼도 신고 이름은 기록용으로 남는다
    try testing.expectEqualStrings(denied.response.?[0..std.mem.indexOf(u8, denied.response.?, "\"id\"").?], off.response.?[0..std.mem.indexOf(u8, off.response.?, "\"id\"").?]);
    wrong = undefined;
}

test "control_external_token: 꼴이 틀린 auth.external 은 토큰을 보기 전에 invalid_params, 다른 요청은 건드리지 않는다" {
    var s: State = .{};
    _ = s.apply(true, tok(2));
    var calls: usize = 0;
    const long_client: [max_client_len + 1]u8 = @splat('c');
    const cases = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"auth.external\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"auth.external\",\"params\":[]}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"auth.external\",\"params\":{\"token\":1}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"auth.external\",\"params\":{\"token\":\"x\",\"extra\":1}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"auth.external\",\"params\":{\"token\":\"x\",\"client\":\"a\\nb\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"auth.external\",\"params\":{\"token\":\"x\",\"client\":\"" ++ long_client ++ "\"}}",
    };
    for (cases) |line| {
        const out = (try fakeRespond(&s, &calls, line)).?;
        defer testing.allocator.free(out.response.?);
        try testing.expect(out.accepted == null);
        try testing.expect(std.mem.indexOf(u8, out.response.?, "-32602") != null);
        try testing.expectEqualStrings("", out.client.slice());
    }
    try testing.expectEqual(@as(usize, 0), calls);
    try testing.expect((try fakeRespond(&s, &calls, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"sessions.list\"}")) == null);
    try testing.expect((try fakeRespond(&s, &calls, "not json auth.external")) == null);
    // 알림은 답이 없다 — 받아들이면 상태만.
    const hex = fileBytes(tok(2));
    var buf: [256]u8 = undefined;
    const note = try std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"method\":\"auth.external\",\"params\":{{\"token\":\"{s}\"}}}}", .{hex[0..hex_len]});
    const out = (try fakeRespond(&s, &calls, note)).?;
    try testing.expect(out.response == null);
    try testing.expect(out.accepted != null);
}

test "control_external_token: 기록 줄은 method·대상·결과만 싣고 params 본문(보낸 글)은 싣지 않는다" {
    var buf: [max_log_line]u8 = undefined;
    const req = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session.sendText\",\"params\":{\"id\":42,\"text\":\"hunter2\\n\"}}";
    const line = logLine(testing.allocator, .{ .at_ms = 1700, .kind = .request, .connection = 9, .peer = .{ .pid = 10, .name = "maru" }, .parent = .{ .pid = 9, .name = "my\tsvc" }, .client = "svc", .request = req, .result = resultOf("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{}}") }, &buf).?;
    try testing.expectEqualStrings("1700\trequest\t9\t10:maru\t9:my?svc\tsvc\tsession.sendText\tid=42\tok\n", line);
    try testing.expect(std.mem.indexOf(u8, line, "hunter2") == null);

    const err_line = logLine(testing.allocator, .{ .at_ms = 1, .kind = .request, .connection = 1, .peer = .{ .pid = 1, .name = "a" }, .parent = .{ .pid = 0, .name = "?" }, .client = "", .request = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"hub.status\",\"params\":{\"targets\":[3,4],\"window\":2}}", .result = resultOf("{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32002,\"message\":\"Unauthorized\"}}") }, &buf).?;
    try testing.expect(std.mem.endsWith(u8, err_line, "\thub.status\twindow=2,targets=3+4\terror:-32002\n"));

    const auth = logLine(testing.allocator, .{ .at_ms = 5, .kind = .auth, .connection = 2, .peer = .{ .pid = 7, .name = "maru" }, .parent = .{ .pid = 6, .name = "launchd-svc" }, .client = "svc", .result = .refused }, &buf).?;
    try testing.expectEqualStrings("5\tauth\t2\t7:maru\t6:launchd-svc\tsvc\tauth.external\t-\trefused\n", auth);
    // 못 읽는 요청은 칸을 비우지 않고 `-`.
    const junk = logLine(testing.allocator, .{ .at_ms = 5, .kind = .request, .connection = 2, .peer = .{ .pid = 7, .name = "x" }, .parent = .{ .pid = 6, .name = "y" }, .client = "", .request = "garbage", .result = .stream }, &buf).?;
    try testing.expect(std.mem.endsWith(u8, junk, "\t-\t-\tstream\n"));
}
