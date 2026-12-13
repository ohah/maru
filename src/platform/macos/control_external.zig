//! 외부 제어 토큰 파일(XC1 — docs/plans/external-control-token.md). 설정 `control.external-access` 를 적용하면
//! `~/Library/Application Support/maru/control-token` 을 쓰거나 지운다. 언제 무엇을 할지는 L2 `control_external_token.State` 가
//! 정하고, 이 모듈은 파일·난수·잠금만 맡는다.
//!
//! **잠금**: 적용·종료는 메인에서, 확인(`verify`·`generation`)은 연결 스레드에서도 부른다 — 상태는 잠금 아래에서만 읽고 쓴다.
//! **쓰기**: 같은 디렉터리의 임시 파일(`O_CREAT|O_EXCL|O_NOFOLLOW`, 0600)에 쓰고 동기화한 뒤 `renameat` 한다. 읽는 쪽은 반쯤 쓴
//! 파일을 보지 않고, 그 자리에 링크가 있어도 링크 자체가 바뀐다(따라가 다른 파일을 덮지 않는다).
const std = @import("std");
const builtin = @import("builtin");
const maru = @import("maru");
const token_mod = maru.session.control_external_token;
const c = std.c;
const posix = std.posix;

extern "c" fn arc4random_buf(buf: [*]u8, nbytes: usize) void;

const file_name = "control-token";
const tmp_name = ".control-token.tmp";

var mutex: std.Io.Mutex = .init;
var state: token_mod.State = .{};
/// 시험 전용 디렉터리. 시험은 이것을 세우지 않으면 파일을 건드리지 않는다(개발자의 실제 HOME 보호).
pub var test_dir: ?[]const u8 = null;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// 설정 값을 적용한다(메인). 이미 같은 상태면 아무것도 하지 않는다 — 켜진 동안 토큰은 바뀌지 않는다.
pub fn apply(enabled: bool) void {
    var fresh: token_mod.Token = undefined;
    if (enabled) arc4random_buf(&fresh, fresh.len) else @memset(&fresh, 0);
    mutex.lockUncancelable(io());
    defer mutex.unlock(io());
    const action = state.apply(enabled, fresh);
    perform(action);
}

/// 앱 종료(컨트롤 서버 정지). 서버가 없으면 토큰은 쓸모가 없으므로 지운다.
pub fn shutdown() void {
    mutex.lockUncancelable(io());
    defer mutex.unlock(io());
    perform(state.shutdown());
}

/// 제시된 hex 토큰이 맞으면 그 세대(연결 스레드에서도 부른다).
pub fn verify(presented: []const u8) ?u64 {
    mutex.lockUncancelable(io());
    defer mutex.unlock(io());
    return state.verify(presented);
}

/// 지금 세대 — 인증한 연결이 아직 유효한지 요청마다 견준다. 꺼져 있으면 null.
pub fn generation() ?u64 {
    mutex.lockUncancelable(io());
    defer mutex.unlock(io());
    return if (state.token != null) state.generation else null;
}

/// 잠금 아래에서 부른다. 쓰기에 실패하면 토큰을 무효로 한다 — 아무도 읽을 수 없는 토큰을 남기지 않는다.
fn perform(action: token_mod.State.Action) void {
    switch (action) {
        .none => {},
        .write => |token| writeToken(token) catch |err| {
            std.log.scoped(.control).warn("control: external control token write failed ({s}) — external control stays off", .{@errorName(err)});
            state.abandon();
        },
        .delete => removeToken(),
    }
}

/// 토큰을 둘 디렉터리 경로(NUL 종단). 시험은 `test_dir` 가 없으면 null.
fn baseDir(buf: []u8) ?[:0]const u8 {
    if (test_dir) |dir| return std.mem.printSentinel(buf, "{s}", .{dir}, 0) catch null;
    if (builtin.is_test) return null;
    const home = std.mem.span(c.getenv("HOME") orelse return null);
    if (!std.fs.path.isAbsolute(home)) return null;
    return std.mem.printSentinel(buf, "{s}/Library/Application Support/maru", .{home}, 0) catch null;
}

fn openBase(create: bool) !?c_int {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = baseDir(&buf) orelse return null;
    if (create) std.Io.Dir.cwd().createDirPath(io(), base) catch return error.NoTokenDirectory;
    const fd = c.open(base.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .DIRECTORY = true, .NOFOLLOW = true }, @as(c.mode_t, 0));
    if (fd < 0) return if (!create and posix.errno(-1) == .NOENT) null else error.NoTokenDirectory;
    errdefer _ = c.close(fd);
    var stat: posix.Stat = undefined;
    if (c.fstat(fd, &stat) != 0 or !posix.S.ISDIR(stat.mode) or stat.uid != c.getuid()) return error.NoTokenDirectory;
    return fd;
}

fn writeToken(token: token_mod.Token) !void {
    const dir = (try openBase(true)) orelse return;
    defer _ = c.close(dir);
    if (c.unlinkat(dir, tmp_name, 0) != 0 and posix.errno(-1) != .NOENT) return error.TokenWriteFailed;
    const fd = c.openat(dir, tmp_name, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true, .NOFOLLOW = true }, @as(c.mode_t, 0o600));
    if (fd < 0) return error.TokenWriteFailed;
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    var done = false;
    defer {
        file.close(io());
        if (!done) _ = c.unlinkat(dir, tmp_name, 0);
    }
    if (c.fchmod(fd, 0o600) != 0) return error.TokenWriteFailed;
    const bytes = token_mod.fileBytes(token);
    try file.writePositionalAll(io(), &bytes, 0);
    try file.sync(io());
    if (c.renameat(dir, tmp_name, dir, file_name) != 0) return error.TokenWriteFailed;
    done = true;
    _ = c.fsync(dir);
}

fn removeToken() void {
    const dir = (openBase(false) catch return) orelse return;
    defer _ = c.close(dir);
    _ = c.unlinkat(dir, file_name, 0);
    _ = c.unlinkat(dir, tmp_name, 0);
}

// ── 기록(요구 5) — `~/Library/Logs/maru/control-external.log`(0600, 1 MiB 넘으면 `.1` 로 하나 돌린다) ──────────────
//
// 줄 형식은 L2 `control_external_token.logLine` 이 소유한다. 못 남겨도 요청은 막지 않는다 — 기록은 권한의 근거가 아니다.

const log_name = "control-external.log";
const log_rotated_name = log_name ++ ".1";
var log_mutex: std.Io.Mutex = .init;
/// 시험 전용 기록 디렉터리(없으면 시험은 기록하지 않는다).
pub var test_log_dir: ?[]const u8 = null;

/// `auth.external` 의 결과(연결 스레드).
pub fn logAuth(connection: u64, peer_pid: i32, client: []const u8, accepted: bool) void {
    record(.{ .at_ms = 0, .kind = .auth, .connection = connection, .peer = undefined, .parent = undefined, .client = client, .result = if (accepted) .accepted else .refused }, peer_pid);
}

/// 외부 연결의 요청 하나(연결 스레드). `response` 가 null 이면 흐름이다.
pub fn logRequest(connection: u64, client: []const u8, peer_pid: i32, request: []const u8, response: ?[]const u8) void {
    record(.{ .at_ms = 0, .kind = .request, .connection = connection, .peer = undefined, .parent = undefined, .client = client, .request = request, .result = if (response) |r| token_mod.resultOf(r) else .stream }, peer_pid);
}

fn record(base: token_mod.LogRecord, peer_pid: i32) void {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = logDir(&dir_buf) orelse return;
    const self_origin_macos = @import("control_self_origin_macos.zig");
    var peer_name: [64]u8 = undefined;
    var parent_name: [64]u8 = undefined;
    const parent_pid: i32 = if (self_origin_macos.procInfo(peer_pid)) |info| info.ppid else 0;
    var rec = base;
    rec.at_ms = @intCast(@divFloor(std.Io.Clock.real.now(io()).nanoseconds, std.time.ns_per_ms));
    rec.peer = .{ .pid = peer_pid, .name = self_origin_macos.procName(peer_pid, &peer_name) orelse "?" };
    rec.parent = .{ .pid = parent_pid, .name = self_origin_macos.procName(parent_pid, &parent_name) orelse "?" };
    var line_buf: [token_mod.max_log_line]u8 = undefined;
    var fba_buf: [16 * 1024]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&fba_buf);
    const line = token_mod.logLine(fba.allocator(), rec, &line_buf) orelse return;
    log_mutex.lockUncancelable(io());
    defer log_mutex.unlock(io());
    std.Io.Dir.cwd().createDirPath(io(), dir) catch return;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.mem.printSentinel(&path_buf, "{s}/" ++ log_name, .{dir}, 0) catch return;
    if (std.Io.Dir.cwd().statFile(io(), path, .{})) |existing| {
        if (existing.size >= token_mod.max_log_file_bytes) {
            var rotated_buf: [std.fs.max_path_bytes]u8 = undefined;
            const rotated = std.fmt.bufPrint(&rotated_buf, "{s}/" ++ log_rotated_name, .{dir}) catch return;
            std.Io.Dir.cwd().rename(path, std.Io.Dir.cwd(), rotated, io()) catch {};
        }
    } else |_| {}
    const fd = c.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true, .NOFOLLOW = true }, @as(c.mode_t, 0o600));
    if (fd < 0) return;
    defer _ = c.close(fd);
    var st: posix.Stat = undefined;
    if (c.fstat(fd, &st) != 0 or !posix.S.ISREG(st.mode) or st.uid != c.getuid()) return;
    _ = c.fchmod(fd, 0o600);
    var off: usize = 0;
    while (off < line.len) {
        const n = c.write(fd, line[off..].ptr, line.len - off);
        if (n <= 0) return;
        off += @intCast(n);
    }
}

fn logDir(buf: []u8) ?[]const u8 {
    if (test_log_dir) |dir| return std.fmt.bufPrint(buf, "{s}", .{dir}) catch null;
    if (builtin.is_test) return null;
    const home = std.mem.span(c.getenv("HOME") orelse return null);
    if (!std.fs.path.isAbsolute(home)) return null;
    return std.fmt.bufPrint(buf, "{s}/Library/Logs/maru", .{home}) catch null;
}

/// 시험 전용 — 지금 토큰의 hex(꺼져 있으면 null). 서버 왕복 판정자가 클라이언트처럼 낸다.
pub fn tokenHexForTest() ?[token_mod.hex_len]u8 {
    if (!builtin.is_test) @compileError("test-only token read");
    mutex.lockUncancelable(io());
    defer mutex.unlock(io());
    const token = state.token orelse return null;
    return token_mod.fileBytes(token)[0..token_mod.hex_len].*;
}

/// 시험 전용 — 상태를 처음으로 되돌린다(다른 판정자의 토큰이 새지 않게).
pub fn resetForTest() void {
    if (!builtin.is_test) @compileError("test-only reset");
    state = .{};
}

const testing = std.testing;

fn readFile(dir: std.Io.Dir, name: []const u8, buf: []u8) ![]u8 {
    return dir.readFile(testing.io, name, buf);
}

test "control_external: 켜면 0600 파일에 hex 64자+개행을 쓰고 같은 값이 verify 를 통과한다, 끄면 지운다" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    var sub_buf: [std.fs.max_path_bytes]u8 = undefined;
    const sub = try std.fmt.bufPrint(&sub_buf, "{s}/nested/maru", .{root}); // 없는 디렉터리도 만든다
    test_dir = sub;
    defer test_dir = null;
    resetForTest();
    defer resetForTest();

    apply(true);
    var buf: [128]u8 = undefined;
    const nested = try tmp.dir.openDir(testing.io, "nested/maru", .{});
    defer nested.close(testing.io);
    const first = try readFile(nested, file_name, &buf);
    try testing.expectEqual(@as(usize, token_mod.hex_len + 1), first.len);
    try testing.expectEqual(@as(u8, '\n'), first[token_mod.hex_len]);
    const st = try nested.statFile(testing.io, file_name, .{});
    try testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(st.permissions.toMode() & 0o777)));
    const gen = verify(first[0..token_mod.hex_len]) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(gen, generation().?);
    // 다시 적용해도 바뀌지 않는다.
    var keep: [token_mod.hex_len]u8 = first[0..token_mod.hex_len].*;
    apply(true);
    try testing.expectEqualSlices(u8, &keep, (try readFile(nested, file_name, &buf))[0..token_mod.hex_len]);
    // 임시 파일이 남지 않는다.
    try testing.expectError(error.FileNotFound, nested.statFile(testing.io, tmp_name, .{}));

    apply(false);
    try testing.expectError(error.FileNotFound, nested.statFile(testing.io, file_name, .{}));
    try testing.expect(verify(&keep) == null);
    try testing.expect(generation() == null);
    keep = undefined;
}

test "control_external: 새 실행(상태 처음)에서 켜면 다른 값, 꺼진 채 시작하면 지난 실행의 파일을 지운다" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    test_dir = root;
    defer test_dir = null;
    resetForTest();
    defer resetForTest();

    apply(true);
    var buf: [128]u8 = undefined;
    var a: [token_mod.hex_len + 1]u8 = undefined;
    @memcpy(&a, try readFile(tmp.dir, file_name, &buf));
    resetForTest(); // 앱을 다시 켰다(파일은 남아 있다 — 비정상 종료)
    apply(true);
    const b = try readFile(tmp.dir, file_name, &buf);
    try testing.expect(!std.mem.eql(u8, &a, b));
    try testing.expect(verify(a[0..token_mod.hex_len]) == null);

    resetForTest(); // 다시 켰는데 이번엔 꺼진 설정
    apply(false);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, file_name, .{}));
}

test "control_external: 그 자리의 링크는 따라가지 않고 링크 자체를 바꾼다, 종료는 파일을 지운다" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    test_dir = root;
    defer test_dir = null;
    resetForTest();
    defer resetForTest();

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "victim", .data = "keep me\n" });
    try tmp.dir.symLink(testing.io, "victim", file_name, .{});
    apply(true);
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("keep me\n", try readFile(tmp.dir, "victim", &buf));
    const st = try tmp.dir.statFile(testing.io, file_name, .{ .follow_symlinks = false });
    try testing.expect(st.kind == .file);
    shutdown();
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, file_name, .{}));
    try testing.expect(generation() == null);
}

test "control_external: 시험은 test_dir 없이 파일을 건드리지 않는다(상태만 움직인다)" {
    resetForTest();
    defer resetForTest();
    try testing.expect(test_dir == null);
    apply(true);
    // 쓸 자리가 없으면 쓰기가 아무것도 하지 않고 성공한다 — 토큰은 메모리에만 있다(실제 HOME 보호).
    try testing.expect(generation() != null);
    shutdown();
    try testing.expect(generation() == null);
}

test "control_external: 기록은 0600 파일에 한 줄씩 덧붙고 상한을 넘으면 .1 로 돌린다 — 보낸 글은 남지 않는다" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    test_log_dir = root;
    defer test_log_dir = null;
    const me = c.getpid();
    logAuth(3, me, "svc", true);
    logRequest(3, "svc", me, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session.sendText\",\"params\":{\"id\":5,\"text\":\"secret\"}}", "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}");
    var buf: [4096]u8 = undefined;
    const text = try readFile(tmp.dir, log_name, &buf);
    try testing.expect(std.mem.indexOf(u8, text, "\tauth\t3\t") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\tsession.sendText\tid=5\tok\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "secret") == null);
    const st = try tmp.dir.statFile(testing.io, log_name, .{});
    try testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(st.permissions.toMode() & 0o777)));
    // 상한을 넘기면 다음 줄 앞에서 돌린다.
    const big = try testing.allocator.alloc(u8, token_mod.max_log_file_bytes);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    try tmp.dir.writeFile(testing.io, .{ .sub_path = log_name, .data = big });
    logAuth(4, me, "", false);
    const after = try readFile(tmp.dir, log_name, &buf);
    try testing.expect(std.mem.indexOf(u8, after, "\tauth\t4\t") != null);
    try testing.expect(after.len < 1024);
    const rotated = try tmp.dir.statFile(testing.io, log_rotated_name, .{});
    try testing.expectEqual(@as(u64, token_mod.max_log_file_bytes), rotated.size);
}
