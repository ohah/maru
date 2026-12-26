//! 끊긴 «maru ssh» 가 **끊기기 전 자리**로 돌아가게 하는 순수 층. 설계·한계는 docs/ssh-integration.md §11.
//!
//! 재접속만 하면 새 로그인 셸이 뜬다. 사용자가 있던 tmux 세션·폴더·Claude/Codex 대화로 돌아가려면 «끊기기 전에
//! 어디 있었나» 를 알아야 하는데, 끊긴 뒤에는 서버의 셸이 이미 죽어 있을 수 있다. 그래서 **연결이 살아 있는 동안
//! 서버 쪽에 적어 두고**(claim·watch), 재접속한 ssh 가 그것을 읽어 돌아간다(resume).
//!
//! 셋은 모두 ssh_resume/remote.sh 한 파일이다. 여기는 그 파일을 실어 보낼 모양으로 바꾸고, 감시 프로세스의 인자와
//! 답을 해석한다. 실제 프로세스를 띄우는 일은 ssh_resume_watch.zig 가 한다.

const std = @import("std");
const remote_shell = @import("../session/remote_shell.zig");

/// 앱이 부르는 숨은 서브커맨드. 사용자가 직접 칠 일이 없어 «__session-host» 와 같은 꼴로 숨긴다.
pub const subcommand = "__ssh-resume-watch";

const source = @embedFile("ssh_resume/remote.sh");

/// 줄바꿈과 느낌표를 대신하는 글자. 서버의 로그인 셸이 csh/tcsh 면 작은따옴표 안에서도 줄바꿈은 «Unmatched '» 로
/// 죽고 느낌표는 히스토리 확장이 된다(remote_shell.zig 머리말의 실측). 그래서 두 글자를 빼고 보내고 sh 안에서 되돌린다.
const newline_stand_in = '`';
const bang_stand_in = '~';

/// 받은 첫 인자를 되돌려 실행한다. 8진수는 순서대로 역따옴표·물결표 → 줄바꿈·느낌표.
const loader = "s=$1; shift; eval \"$(printf %s \"$s\" | tr \"\\140\\176\" \"\\012\\041\")\"";

/// remote.sh 를 한 줄로 바꾼 것. 주석과 들여쓰기는 실행에 필요 없으므로 빼서 전송량을 줄인다.
pub const encoded = blk: {
    @setEvalBranchQuota(source.len * 40);
    var buf: [source.len]u8 = undefined;
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimStart(u8, raw, " ");
        if (line.len == 0 or line[0] == '#') continue;
        for (line, 0..) |c, i| {
            if (c == newline_stand_in or c == bang_stand_in) @compileError("remote.sh contains a backtick or a tilde; those bytes stand in for newline and '!'");
            // fish 는 작은따옴표 안에서도 \\ 와 \' 를 해석한다. 그 두 꼴만 없으면 네 부류의 셸이 같은 글자를 본다.
            if (c == '\\' and (i + 1 == line.len or line[i + 1] == '\\' or line[i + 1] == '\'')) @compileError("remote.sh has a backslash before a backslash, a single quote or a line end; fish reads that differently");
            if (c < 0x20 or c > 0x7e) @compileError("remote.sh has a non-ASCII byte in an executed line");
            buf[n] = if (c == '!') bang_stand_in else c;
            n += 1;
        }
        buf[n] = newline_stand_in;
        n += 1;
    }
    const out = buf[0..n].*;
    break :blk out;
};

pub const Mode = enum { claim, watch, @"resume" };

/// 서버의 로그인 셸에 넘길 명령 하나(호출자가 free). 셸이 보는 것은 인용된 토큰뿐이다.
pub fn commandAlloc(allocator: std.mem.Allocator, mode: Mode, args: []const []const u8) ![]u8 {
    var list: [8][]const u8 = undefined;
    std.debug.assert(args.len + 2 <= list.len);
    list[0] = &encoded;
    list[1] = @tagName(mode);
    for (args, 0..) |a, i| list[i + 2] = a;
    return remote_shell.wrapAlloc(allocator, loader, list[0 .. args.len + 2]);
}

/// «maru ssh» 한 번을 가리키는 이름. pane 신원(LC_MARU_PANE)과 달리 **실행할 때마다 새로** 짓는다. 같은 칸에서
/// ssh 를 끝내고 다시 접속했을 때 지난번 자리로 끌려가지 않게 하기 위해서다. 재접속하는 동안에는 바뀌지 않는다.
pub const token_len = 32;
pub fn formatToken(random: [token_len / 2]u8) [token_len]u8 {
    return std.fmt.bytesToHex(random, .lower);
}
pub fn tokenIsValid(text: []const u8) bool {
    if (text.len != token_len) return false;
    for (text) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

/// 로컬 표식 파일의 이름 앞부분. control socket 과 같은 폴더에 선다. 있으면 «서버에 이 세션의 자리를 적기 시작했다» 는
/// 뜻이고, 래퍼는 **그때만** 재접속에 resume 명령을 붙인다. 없으면 이 기능이 생기기 전과 똑같이 다시 붙는다.
pub const marker_prefix = "ssh-resume-";
/// 이것이 뒤에 붙은 표식은 «이 실행이 서버에 한 번은 붙었다(인증이 끝났다)» 는 뜻이다. 래퍼는 이것이 있으면 재접속을
/// 포기하지 않는다(§10.4). 자리를 적었다는 표식보다 먼저 서고, 자리를 못 적는 서버에서도 선다.
pub const attached_suffix = ".up";

pub const WatchArgs = struct {
    ctl: []const u8,
    dest: []const u8,
    token: []const u8,
    nonce: []const u8,

    /// 감시 프로세스의 인자. 래퍼 스크립트(ssh.zig session_loop)가 같은 순서로 부른다.
    pub fn parse(args: []const []const u8) ?WatchArgs {
        if (args.len != 4) return null;
        const out: WatchArgs = .{ .ctl = args[0], .dest = args[1], .token = args[2], .nonce = args[3] };
        if (out.ctl.len == 0 or out.ctl[0] != '/' or !remote_shell.tokenIsSafe(out.ctl)) return null;
        // 목적지 자리에 옵션이 오면 ssh 가 명령으로 읽는다(remote_shell.sshArgv 와 같은 이유).
        if (out.dest.len == 0 or out.dest[0] == '-' or !remote_shell.tokenIsSafe(out.dest)) return null;
        if (!tokenIsValid(out.token) or !remote_shell.tokenIsSafe(out.nonce)) return null;
        return out;
    }
};

pub const max_ssh_argv = 20;

/// 살아 있는 연결 위에 세션 하나를 더 여는 ssh 인자. **새 연결은 절대 열지 않는다** — 연결이 사라진 순간 비밀번호를
/// 묻는 창이 뒤에서 뜨면 안 된다. ProxyCommand=false 가 그 보증이다. 나눠 쓰는 연결이 있으면 이 값은 쓰이지 않고,
/// 없으면 접속이 그 자리에서 실패한다.
pub fn sshArgv(args: WatchArgs, control_option: []const u8, command: []const u8, buf: *[max_ssh_argv][]const u8) []const []const u8 {
    const fixed = [_][]const u8{
        "ssh",                "-o",           "BatchMode=yes", "-o",                 "ControlMaster=no",
        "-o",                 control_option, "-o",            "ProxyCommand=false", "-o",
        "RemoteCommand=none", "-o",           "RequestTTY=no", "-o",                 "ClearAllForwardings=yes",
    };
    @memcpy(buf[0..fixed.len], &fixed);
    buf[fixed.len] = args.dest;
    buf[fixed.len + 1] = command;
    return buf[0 .. fixed.len + 2];
}

/// claim 의 답. 모르는 답은 unsupported 로 본다 — ForceCommand 처럼 우리 스크립트가 아예 안 도는 서버가 여기로 온다.
pub const Claim = enum {
    /// 이 세션의 셸을 찾아 적었다.
    claimed,
    /// 아직 셸이 안 떴다.
    wait,
    /// 주인을 모르는 셸이 둘 이상이다. 추측하지 않는다.
    ambiguous,
    unsupported,

    pub fn parse(output: []const u8) Claim {
        // 사용자의 셸 설정(.zshenv 등)이 앞에 무언가 찍을 수 있어 마지막 줄만 본다.
        const text = std.mem.trimEnd(u8, output, "\r\n ");
        const at = if (std.mem.lastIndexOfScalar(u8, text, '\n')) |i| i + 1 else 0;
        return std.meta.stringToEnum(Claim, text[at..]) orelse .unsupported;
    }
};

const testing = std.testing;

test "resume 스크립트는 서버의 로그인 셸이 무엇이든 한 줄로 도착한다" {
    const cmd = try commandAlloc(testing.allocator, .@"resume", &.{"0123456789abcdef0123456789abcdef"});
    defer testing.allocator.free(cmd);
    try testing.expect(std.mem.startsWith(u8, cmd, "'sh' '-c' "));
    try testing.expect(std.mem.endsWith(u8, cmd, " 'resume' '0123456789abcdef0123456789abcdef'"));
    for (cmd) |c| {
        try testing.expect(c >= 0x20 and c < 0x7f); // 줄바꿈이 있으면 csh 가 못 읽는다
        try testing.expect(c != '!');
    }
}

test "토큰은 서른두 자리 16진수만 받는다" {
    const token = formatToken(@splat(0xa5));
    try testing.expect(tokenIsValid(&token));
    try testing.expect(!tokenIsValid("../../../../../../../../etc/passwd"));
    try testing.expect(!tokenIsValid(token[0 .. token_len - 1]));
}

test "감시 인자: 옵션으로 읽힐 목적지와 상대 경로 소켓을 거절한다" {
    const token = formatToken(@splat(1));
    const good = WatchArgs.parse(&.{ "/h/.cache/maru/ctl-1", "me@host", &token, "" }).?;
    try testing.expectEqualStrings("me@host", good.dest);
    try testing.expect(WatchArgs.parse(&.{ "/h/ctl", "-oProxyCommand=x", &token, "" }) == null);
    try testing.expect(WatchArgs.parse(&.{ "ctl", "host", &token, "" }) == null);
    try testing.expect(WatchArgs.parse(&.{ "/h/ctl", "host", "short", "" }) == null);
    try testing.expect(WatchArgs.parse(&.{ "/h/ctl", "host", &token }) == null);
}

test "감시가 여는 ssh 는 새 연결을 만들지 못한다" {
    const token = formatToken(@splat(1));
    var buf: [max_ssh_argv][]const u8 = undefined;
    const argv = sshArgv(.{ .ctl = "/h/ctl", .dest = "host", .token = &token, .nonce = "" }, "ControlPath=/h/ctl", "cmd", &buf);
    const joined = try std.mem.join(testing.allocator, " ", argv);
    defer testing.allocator.free(joined);
    for ([_][]const u8{ "-o BatchMode=yes", "-o ControlMaster=no", "-o ControlPath=/h/ctl", "-o ProxyCommand=false" }) |need|
        try testing.expect(std.mem.indexOf(u8, joined, need) != null);
    try testing.expect(std.mem.endsWith(u8, joined, " host cmd"));
}

test "claim 의 답: 앞에 잡담이 있어도 마지막 줄로 읽고 모르는 답은 기능을 끈다" {
    try testing.expectEqual(Claim.claimed, Claim.parse("welcome\nclaimed\n"));
    try testing.expectEqual(Claim.wait, Claim.parse("wait\r\n"));
    try testing.expectEqual(Claim.ambiguous, Claim.parse("ambiguous"));
    try testing.expectEqual(Claim.unsupported, Claim.parse("This account is restricted"));
    try testing.expectEqual(Claim.unsupported, Claim.parse(""));
}
