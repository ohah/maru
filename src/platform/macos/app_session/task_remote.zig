//! 작업용 SSH 는 사용자가 열어 둔 제어 소켓을 통해서만 실행한다.
//! 새 호스트에 연결하거나 사용자 터미널에 셸 명령을 입력하지 않는다.
const std = @import("std");
const maru = @import("maru");
const root = @import("../app_session.zig");
const git = @import("git.zig");
const chief = @import("task_chief.zig");
const project = @import("task_project.zig");
const shell = maru.session.remote_shell;
const Allocator = std.mem.Allocator;
const Path = [std.fs.max_path_bytes]u8;
pub const Target = git.RemoteTarget;

pub fn identity(dest: []const u8, cwd: []const u8) u64 {
    return std.hash.Wyhash.hash(std.hash.Wyhash.hash(1, dest), cwd);
}

pub fn dir(self: *root.AppSession, a: Allocator, dest: []const u8, cwd: []const u8) ![]const u8 {
    if (dest.len == 0 or !std.fs.path.isAbsolute(cwd)) return error.ProjectIsOnAnotherComputer;
    if (project.forRemote(self, dest, cwd)) |e| return project.dir(self, a, e.id);
    const config = std.fs.path.dirname(self.configPath()) orelse return error.NoConfigFolder;
    return std.fmt.allocPrint(a, "{s}/projects/ssh-{x:0>16}", .{ config, identity(dest, cwd) });
}

pub fn resolve(a: Allocator, f: chief.Found) !Target {
    const target = git.remoteScmTargetFor(f.owner, f.term, try a.create(Path), try a.create(Path), try a.create(Path)) orelse return error.ProjectIsOnAnotherComputer;
    const stat = try std.Io.Dir.cwd().statFile(f.owner.io, target.ctl, .{ .follow_symlinks = false });
    if (stat.kind != .unix_domain_socket) return error.NoControlSocket;
    return target;
}

/// 한 이름에 두 접속이나 두 경로가 겹치면 어느 쪽도 실행하지 않는다.
pub fn named(a: Allocator, name: []const u8) !?Target {
    var chosen: ?Target = null;
    var local = false;
    for (try chief.members(name, a)) |member| {
        if (!root.termCwdIsRemote(member.term)) {
            local = true;
            continue;
        }
        const hit = try resolve(a, member);
        if (chosen) |old| if (!std.mem.eql(u8, old.dest, hit.dest) or !std.mem.eql(u8, old.cwd, hit.cwd)) return error.SayWhichFolderOfTheProject;
        chosen = hit;
    }
    if (local and chosen != null) return error.SayWhichFolderOfTheProject;
    return chosen;
}

// 로그인 셸이 인자 안의 따옴표, 개행, 느낌표를 명령으로 해석하지 않도록
// 값은 8진수로 보내고, 고정된 sh 스크립트 안에서 한 인자씩만 복원한다.
fn encoded(a: Allocator, value: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, value, 0) != null) return error.UnsafeToken;
    const out = try a.alloc(u8, value.len * 4);
    for (value, 0..) |c, i| {
        out[i * 4 ..][0..4].* = .{ '\\', '0' + (c >> 6), '0' + ((c >> 3) & 7), '0' + (c & 7) };
    }
    return out;
}

pub fn command(a: Allocator, cwd: []const u8, args: []const []const u8) ![]const u8 {
    if (!std.fs.path.isAbsolute(cwd) or !shell.tokenIsSafe(cwd)) return error.UnsafeToken;
    var values: std.ArrayList([]const u8) = .empty;
    try values.append(a, try encoded(a, cwd));
    for (args) |arg| try values.append(a, try encoded(a, arg));
    // 끝의 점은 명령 치환 때 맨 끝 개행이 사라지는 것을 막는다. 값은 eval 하지 않는다.
    const script = shell.path_assign ++
        \\for item do v=$(printf "%b." "$item") || exit 1; shift; set -- "$@" "${v%.}"; done; cd "$1" || exit 1; shift; exec "$@"
    ;
    const cmd = try shell.wrapAlloc(a, script, values.items);
    if (cmd.len > 120 * 1024) return error.MessageTooLong;
    return cmd;
}

pub fn argv(a: Allocator, target: Target, launch: maru.session.task_launch.Launch) ![]const []const u8 {
    if (target.dest.len == 0 or target.dest[0] == '-') return error.UnsafeToken;
    for (target.dest) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "._@-:[]%", c) == null) return error.UnsafeToken;
    var args: std.ArrayList([]const u8) = .empty;
    try args.append(a, @tagName(launch.provider));
    try args.appendSlice(a, launch.extra);
    if (try maru.session.task_launch.promptArg(a, launch.prompt)) |prompt| try args.appendSlice(a, &.{ "--", prompt });
    const url = try maru.session.task_launch.folderUrl(a, target.cwd);
    // maru ssh 와 같은 OSC 5379 및 OSC 7 이 원격 폴더와 목적지를 연결한다.
    const script =
        \\printf '\033]5379;ssh;%s\007\033]7;file://remote%s\007' "$1" "$2"
        \\/usr/bin/ssh -F /dev/null -tt -o BatchMode=yes -o ControlMaster=no -o ProxyCommand=false -o ClearAllForwardings=yes -S "$3" -- "$1" "$4"
        \\result=$?; printf '\033]5379;ssh-end\007'; exit "$result"
    ;
    return a.dupe([]const u8, &.{ "/bin/sh", "-c", script, "maru-task-ssh", target.dest, url[7..], target.ctl, try command(a, target.cwd, args.items) });
}

test "agent hub native remote launch: only the named existing connection can receive the quoted prompt" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const launch = maru.session.task_launch.Launch{
        .folder = "/tmp",
        .provider = .codex,
        .prompt = "문장 '$HOME'\nsecond ! \x60pwd\x60",
        .extra = try maru.session.task_chief.taskOptions(a, .codex, .{ .instructions = "rule 1\nrule 2", .memory = "blue" }, .{}),
        .failed_text = "",
        .shell = "/bin/sh",
    };
    const valid = Target{ .dest = "box", .cwd = "/tmp", .ctl = "/tmp/maru-probe-control" };
    var invalid = valid;
    invalid.dest = "-bad";
    try std.testing.expectError(error.UnsafeToken, argv(a, invalid, launch));
    invalid = valid;
    invalid.cwd = "../tmp";
    try std.testing.expectError(error.UnsafeToken, argv(a, invalid, launch));
    const args = try argv(a, valid, launch);
    try std.testing.expect(std.mem.indexOf(u8, args[2], "ProxyCommand=false") != null);
    try std.testing.expect(std.mem.indexOf(u8, args[7], "pwd") == null);
    try std.testing.expect(identity("box", "/tmp") != identity("box2", "/tmp"));
    // 선택 시험만 일회용 sshd 에게 이 인자를 넘긴다. 실제 설정이나 프로젝트는 들어 있지 않다.
    if (std.c.getenv("MARU_TEST_SSH_TASK_FIXTURE")) |path| {
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = std.mem.span(path), .data = try std.json.Stringify.valueAlloc(a, args, .{}) });
    }
}
