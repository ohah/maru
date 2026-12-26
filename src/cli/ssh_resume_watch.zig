//! «maru ssh» 옆에서 도는 감시 프로세스. 서버의 어느 셸이 이 세션인지 적게 하고(claim), 그 셸이 무엇을 하는지
//! 계속 적게 한다(watch). 규칙은 ssh_resume.zig, 설계는 docs/ssh-integration.md §11.
//!
//! **왜 셸 스크립트가 아니라 프로세스인가.** 같은 목적지에 칸이 여럿이면 연결 하나를 나눠 쓰는데, 서버는 연결 하나에
//! 세션을 열 개까지만 받는다(sshd MaxSessions 기본값). 칸마다 감시 세션을 열면 사용자의 새 탭이 거절당한다. 그래서
//! 목적지마다 한 프로세스만 watch 를 돌린다. 그 하나를 고르는 데 flock 이 필요하고, POSIX sh 에는 그것이 없다.
//!
//! **부모(래퍼 셸)보다 오래 살지 않는다.** 래퍼가 신호로 끝내고, 그러지 못하고 죽었으면 부모 pid 가 바뀐 것을 보고
//! 스스로 끝난다. ssh 의 표준 입력을 파이프로 쥐고 있어서, 이 프로세스가 어떻게 죽든 서버의 watch 도 함께 끝난다.

const std = @import("std");
const builtin = @import("builtin");
const resume_plan = @import("ssh_resume.zig");

const tick_ms = 500;
/// 연결 소켓이 생겼는지 보는 간격. 붙자마자 끊긴 접속도 «붙었던 접속» 으로 남기려면 짧아야 한다. 로컬 파일 하나를 볼 뿐이다.
/// 서버에 묻는 때(1초 눈금)는 이것 때문에 앞당기지 않는다. 재접속 직후에는 옛 프로그램이 내려가고 새것이 뜨는 중이라,
/// 그 틈에 watch 가 돌기 시작하면 «셸로 내려갔다» 고 잘못 적는다(실측 2026-12-26: resume_e2e 의 claude/freeze).
const socket_poll_ms = 100;
/// claim 하나에 주는 시간. 넘기면 서버가 멎은 것이다.
const claim_deadline_ms = 20_000;
/// 연결이 생긴 뒤 이만큼 지나면 이 칸의 셸도 떴다고 본다(remote.sh claim 의 settled). 연결이 이미 있으면 셸은
/// 왕복 한두 번 만에 뜨므로 넉넉하다. 짧게 잡으면 거의 같이 연 옆 칸의 셸을 내 것으로 적을 수 있다.
const settle_ms = 4000;
/// 셸을 찾으려고 묻는 횟수. 1초마다 여섯 번 묻고, 그 뒤로는 2→4→…→30초로 물러선다. 모두 합쳐 3분쯤이다.
const max_claim_tries = 14;
const quick_claim_tries = 6;
/// 비정상으로 죽은 래퍼가 남긴 표식을 치우는 나이.
const stale_marker_ns = 30 * std.time.ns_per_day;

const Watch = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    args: resume_plan.WatchArgs,
    parent: std.c.pid_t,
    started: std.Io.Timestamp,
    control_option: []const u8,

    fn abandoned(self: *const Watch) bool {
        return std.c.getppid() != self.parent;
    }
    fn elapsedMs(self: *const Watch, since: std.Io.Timestamp) i64 {
        return since.durationTo(std.Io.Clock.awake.now(self.io)).toMilliseconds();
    }
    /// 부모가 죽으면 false. 길게 자는 동안에도 0.5초마다 부모를 본다.
    fn pause(self: *const Watch, ms: u64) bool {
        var left = ms;
        while (left > 0) {
            if (self.abandoned()) return false;
            const slice = @min(left, tick_ms);
            std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(@intCast(slice)), .awake) catch return false;
            left -= slice;
        }
        return !self.abandoned();
    }

    /// ssh 하나를 돌리고 끝날 때까지 지켜본다. 부모가 죽거나 시간이 다 되면 죽이고 null.
    fn ssh(self: *const Watch, command: []const u8, out: ?[]u8, deadline_ms: ?i64) ?struct { status: u8, output: []const u8 } {
        var buf: [resume_plan.max_ssh_argv][]const u8 = undefined;
        var child = std.process.spawn(self.io, .{
            .argv = resume_plan.sshArgv(self.args, self.control_option, command, &buf),
            // 표준 입력은 파이프로 쥐고만 있는다. 닫히는 것이 곧 «끝내라» 다.
            .stdin = .pipe,
            .stdout = if (out == null) .ignore else .pipe,
            .stderr = .ignore,
        }) catch return null;
        const pid = child.id orelse return null;
        const began = std.Io.Clock.awake.now(self.io);
        var status: c_int = 0;
        while (std.c.waitpid(pid, &status, std.c.W.NOHANG) == 0) {
            const late = if (deadline_ms) |limit| self.elapsedMs(began) > limit else false;
            if (late or !self.pause(if (out == null) tick_ms else 100)) {
                child.kill(self.io);
                return null;
            }
        }
        child.id = null; // 위에서 거뒀다
        defer if (child.stdin) |f| f.close(self.io);
        defer if (child.stdout) |f| f.close(self.io);
        // 답은 한 낱말이라 파이프 버퍼 안에 들어간다. 끝난 뒤에 읽어도 막히지 않는다.
        const n = if (out) |o| child.stdout.?.readStreaming(self.io, &.{o}) catch 0 else 0;
        const unsigned: u32 = @bitCast(status);
        return .{
            .status = if (std.c.W.IFEXITED(unsigned)) @intCast(std.c.W.EXITSTATUS(unsigned)) else 255,
            .output = if (out) |o| o[0..n] else "",
        };
    }

    fn connectionUp(self: *const Watch) bool {
        std.Io.Dir.accessAbsolute(self.io, self.args.ctl, .{}) catch return false;
        return true;
    }

    fn claim(self: *const Watch, dir: std.Io.Dir) bool {
        var tries: u6 = 0;
        var attached = false;
        var connected: ?std.Io.Timestamp = null;
        while (tries < max_claim_tries) {
            // 소켓은 인증이 끝나야 생긴다. 사용자가 비밀번호를 치는 동안은 묻지 않고 기다린다.
            const ready = self.connectionUp();
            if (ready and !attached) attached = self.mark(dir, resume_plan.attached_suffix);
            if (!ready) {
                for (0..1000 / socket_poll_ms) |_| {
                    if (!self.pause(socket_poll_ms)) return false;
                    if (!attached and self.connectionUp()) attached = self.mark(dir, resume_plan.attached_suffix);
                }
                continue;
            }
            var since_buf: [24]u8 = undefined;
            const since = std.fmt.bufPrint(&since_buf, "{d}", .{@divTrunc(self.elapsedMs(self.started), 1000) + 1}) catch return false;
            const settled = if (connected) |at| (if (self.elapsedMs(at) >= settle_ms) "1" else "0") else "0";
            const command = resume_plan.commandAlloc(self.allocator, .claim, &.{ self.args.token, self.args.nonce, since, settled }) catch return false;
            defer self.allocator.free(command);
            var out: [512]u8 = undefined;
            const reply = self.ssh(command, &out, claim_deadline_ms) orelse return false;
            // 255 는 ssh 자신의 실패다. 소켓 파일만 남고 연결은 죽은 경우라 다시 기다린다.
            if (reply.status == 255) {
                if (!self.pause(1000)) return false;
                connected = null;
                continue;
            }
            if (connected == null) connected = std.Io.Clock.awake.now(self.io);
            switch (resume_plan.Claim.parse(reply.output)) {
                .claimed => return true,
                .unsupported => return false,
                .wait, .ambiguous => {},
            }
            const wait: u64 = if (tries < quick_claim_tries) 1000 else @as(u64, 1000) << @intCast(@min(tries - quick_claim_tries + 1, 5));
            if (!self.pause(@min(wait, 30_000))) return false;
            tries += 1;
        }
        return false;
    }

    fn mark(self: *const Watch, dir: std.Io.Dir, suffix: []const u8) bool {
        var name_buf: [resume_plan.marker_prefix.len + resume_plan.token_len + resume_plan.attached_suffix.len]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "{s}{s}{s}", .{ resume_plan.marker_prefix, self.args.token, suffix }) catch return false;
        const file = dir.createFile(self.io, name, .{ .permissions = .fromMode(0o600) }) catch return false;
        file.close(self.io);
        return true;
    }

    fn sweep(self: *const Watch, dir: std.Io.Dir) void {
        const now = std.Io.Clock.real.now(self.io).nanoseconds;
        var it = dir.iterate();
        while (it.next(self.io) catch null) |entry| {
            if (entry.kind != .file or !std.mem.startsWith(u8, entry.name, resume_plan.marker_prefix)) continue;
            const st = dir.statFile(self.io, entry.name, .{}) catch continue;
            if (now - st.mtime.nanoseconds > stale_marker_ns) dir.deleteFile(self.io, entry.name) catch {};
        }
    }

    /// 목적지마다 하나만 watch 를 돌린다. 쥔 프로세스가 죽으면 커널이 잠금을 풀어 다음이 이어받는다.
    fn record(self: *const Watch, dir: std.Io.Dir) void {
        const base = std.fs.path.basename(self.args.ctl);
        var name_buf: [std.fs.max_name_bytes]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "{s}.watch", .{base}) catch return;
        const command = resume_plan.commandAlloc(self.allocator, .watch, &.{self.args.token}) catch return;
        defer self.allocator.free(command);
        while (!self.abandoned()) {
            const lock = dir.createFile(self.io, name, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true, .permissions = .fromMode(0o600) }) catch |err| switch (err) {
                error.WouldBlock => {
                    if (!self.pause(2000)) return;
                    continue;
                },
                else => return,
            };
            defer lock.close(self.io);
            const began = std.Io.Clock.awake.now(self.io);
            _ = self.ssh(command, null, null);
            // 칸 하나가 닫히면 watch 는 바로 끝난다(연결을 붙잡지 않으려고). 남은 칸을 위해 곧 다시 돌리되,
            // 바로 끝나기를 되풀이하면 물러선다.
            if (!self.pause(if (self.elapsedMs(began) < 3000) 5000 else 1000)) return;
        }
    }
};

/// 부모(래퍼)가 끝날 때까지 돈다. 어떤 실패도 사용자에게 말하지 않는다. 실패의 결과는 «재접속하면 새 셸» 이고,
/// 그것은 이 기능이 없을 때의 동작이다.
pub fn run(io: std.Io, allocator: std.mem.Allocator, args: resume_plan.WatchArgs) void {
    // 래퍼가 /bin/sh 스크립트라 Windows 에서는 부를 자리가 없다. 여기서 돌아가면 아래 POSIX 코드는 컴파일되지 않는다.
    if (comptime builtin.os.tag == .windows) return;
    const control_option = std.fmt.allocPrint(allocator, "ControlPath={s}", .{args.ctl}) catch return;
    defer allocator.free(control_option);
    const self: Watch = .{
        .io = io,
        .allocator = allocator,
        .args = args,
        .parent = std.c.getppid(),
        .started = std.Io.Clock.awake.now(io),
        .control_option = control_option,
    };
    var dir = std.Io.Dir.openDirAbsolute(io, std.fs.path.dirname(args.ctl) orelse return, .{ .iterate = true }) catch return;
    defer dir.close(io);
    if (!self.claim(dir)) return;
    if (!self.mark(dir, "")) return;
    self.sweep(dir);
    self.record(dir);
}
