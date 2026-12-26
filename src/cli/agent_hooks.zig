//! `maru agent-hooks install|uninstall` — **원격 기계에서 그 기계의 provider 설정에 훅을 심는다**
//! ([계획](../../docs/plans/remote-agent-state.md) RA3).
//!
//! **왜 로컬이 원격 파일을 직접 고치지 않나.** 로컬이 `~/.claude/settings.json` 을 ssh 로 읽어 고쳐 쓰면
//! 그 사이에 **그 기계의 claude·codex·maru 가 같은 파일을 쓴다** — 로컬에는 그것을 막을 락이 없다.
//! 그 파일은 사용자의 다른 설정을 함께 담고 있어(claude 는 훅 전용 파일이 아니다) 경합의 대가가
//! «설정이 통째로 날아감» 이다. 그래서 **로직을 원격으로 보낸다**: 그 기계의 `maru` 가 그 기계의 락으로
//! read-modify-write 를 한다. RA4 가 이미 «원격에 maru 가 있다» 를 전제하므로 추가 비용이 없다.
//!
//! **이 파일은 순수하다** — OS 를 안 부른다. 파일 읽기·쓰기·락은 호출자가 한다. 판정(무엇을 심고 뺄지)은
//! `session/agent_hook_install.zig` 가 이미 갖고 있고 여기서는 **인자 해석만** 한다.

const std = @import("std");
const command = @import("../session/agent_hook_command.zig");
const remote_shell = @import("../session/remote_shell.zig");

pub const Action = enum { install, uninstall };

pub const Mode = union(enum) {
    run: Options,
    help,
    /// 인자가 계약과 다르다. **조용히 기본값으로 돌지 않는다** — 그러면 엉뚱한 provider 파일을 고친다.
    usage_error,
};

pub const Options = struct {
    action: Action,
    provider: command.Provider,
    /// 훅이 이벤트를 적을 디렉터리(**절대 경로**). 상대 경로면 훅이 도는 cwd 에 끌려간다 —
    /// 그 cwd 는 사용자가 `cd` 로 아무 때나 바꾸므로 «어제 로그가 어디 있는지 모르는» 상태가 된다.
    dir: []const u8,
};

/// `agent-hooks` 뒤 인자를 해석한다.
///
/// **모르는 플래그는 오류다.** 조용히 무시하면 오타가 «기본값으로 도는» 상태가 되는데, 이 프로그램은
/// 사용자의 provider 설정을 고치므로 그 «기본값» 이 남의 파일을 건드릴 수 있다.
///
/// **`--scope` 를 요구한다.** 지금 쓰이는 값은 `remote` 뿐이지만 기본값으로 두지 않는다 — 로컬 설치는
/// GUI 가 자기 락으로 하는 **다른 경로**이고, 이 CLI 가 우연히 그 일을 하게 되면 두 설치기가 같은 파일을
/// 두 규칙으로 만진다.
pub fn parseArgs(args: []const []const u8) Mode {
    if (args.len == 0) return .usage_error;
    for (args) |a| if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) return .help;

    const action: Action = if (std.mem.eql(u8, args[0], "install"))
        .install
    else if (std.mem.eql(u8, args[0], "uninstall"))
        .uninstall
    else
        return .usage_error;

    var provider: ?command.Provider = null;
    var dir: ?[]const u8 = null;
    var scope_seen = false;

    // A repeated selector must not silently redirect config writes or log creation.
    // Check presence before assignment, including repeated identical values.
    for (args[1..]) |arg| {
        if (std.mem.startsWith(u8, arg, "--provider=")) {
            if (provider != null) return .usage_error;
            const v = arg["--provider=".len..];
            if (std.mem.eql(u8, v, "claude")) {
                provider = .claude;
            } else if (std.mem.eql(u8, v, "codex")) {
                provider = .codex;
            } else return .usage_error;
        } else if (std.mem.startsWith(u8, arg, "--dir=")) {
            if (dir != null) return .usage_error;
            dir = arg["--dir=".len..];
        } else if (std.mem.startsWith(u8, arg, "--scope=")) {
            if (scope_seen) return .usage_error;
            if (!std.mem.eql(u8, arg["--scope=".len..], "remote")) return .usage_error;
            scope_seen = true;
        } else return .usage_error;
    }

    const p = provider orelse return .usage_error;
    if (!scope_seen) return .usage_error;
    const d = dir orelse return .usage_error;
    if (d.len == 0 or d[0] != '/') return .usage_error; // 상대 경로는 cwd 에 끌려간다
    return .{ .run = .{ .action = action, .provider = p, .dir = d } };
}

/// 원격에서 도는 **스크립트**(상수). 변하는 값은 `"$1"`·`"$2"` 로 받는다 — 문자열 안에 끼워 넣으면
/// 껍데기 인용이 한 겹 더 겹치고, 그 겹침을 빠뜨리면 **다른 명령**이 된다.
///
/// ⚠️ **작은따옴표를 쓰지 않는다.** 스크립트 전체가 다시 작은따옴표로 감싸이므로, 안에 `'` 가 있으면
/// 토큰마다 `'\''` 가 붙어 읽을 수 없게 된다. 큰따옴표로 충분하다 — `$HOME` 이 확장되어야 하는 자리라
/// 어차피 큰따옴표였다.
const install_script = remote_shell.path_assign ++
    "command -v maru >/dev/null 2>&1 || { printf \"%s\\n\" \"" ++ no_maru_marker ++ "\"; exit 0; }; " ++
    "maru agent-hooks \"$1\" --provider=\"$2\" --scope=remote --dir=\"$HOME/$3\"";

/// 두 provider 판. `$1`=action, `$2`=dir.
const install_all_script = remote_shell.path_assign ++
    "command -v maru >/dev/null 2>&1 || { printf \"%s\\n\" \"" ++ no_maru_marker ++ "\"; exit 0; }; " ++
    "maru agent-hooks \"$1\" --provider=claude --scope=remote --dir=\"$HOME/$2\"; " ++
    "maru agent-hooks \"$1\" --provider=codex --scope=remote --dir=\"$HOME/$2\"";

/// Constant, quoted POSIX command shared with the SSH session preflight.
pub const native_complete_marker = "!maru-agent-hooks/native-complete-v3";
const native_prepare_script = install_all_script ++ "; printf \"%s\\n\" \"" ++ native_complete_marker ++ "\"";
pub const native_prepare_command = "'sh' '-c' '" ++ native_prepare_script ++ "' 'sh' 'install' '.cache/maru/remote-agent-events'";
comptime {
    if (std.mem.indexOfScalar(u8, native_prepare_script, '\'') != null) @compileError("native prepare script needs shell quote escaping");
}

/// 로컬이 ControlMaster 위에서 실행할 **원격 명령 문자열**([계획](../../docs/plans/remote-agent-state.md)
/// RA3 배선). 이 문자열은 원격 셸이 받으므로 인용 규칙이 전부다.
///
/// ⚠️ **디렉터리는 큰따옴표다.** 작은따옴표로 감싸면 `$HOME` 이 확장되지 않아 원격 maru 가 리터럴
/// `$HOME/...` 이라는 이름의 디렉터리를 만든다 — 그리고 증상은 «훅은 깔렸는데 이벤트가 안 온다» 라
/// 어느 쪽이 틀렸는지 화면에 안 나온다(스트리머 쪽에서 같은 실수를 한 번 했다). 인용을 아예 빼면 홈에
/// 공백이 있는 계정에서 인자가 쪼개진다.
///
/// ⚠️ **`maru` 가 PATH 에 없을 수 있다.** ssh 비대화형 셸의 PATH 는 로그인 셸보다 좁다(실측). 그때는
/// `command -v` 가 실패하고 우리는 **표식을 받아** 그 사실을 안다 — 조용히 «설치했다» 로 넘어가지 않는다.
pub fn remoteShellCommand(
    allocator: std.mem.Allocator,
    action: Action,
    provider_tag: []const u8,
    remote_dir_rel: []const u8,
) ![]u8 {
    return remote_shell.wrapAlloc(allocator, install_script, &.{ @tagName(action), provider_tag, remote_dir_rel });
}

/// **두 provider 를 한 번의 왕복으로** 깐다.
///
/// 나눠 부르면 `ssh` 자식이 둘이 되고, 그 둘이 각각 `MaxSessions` 를 먹는다(기본 10, 다중화 포함) —
/// RA4 가 «host 당 하나» 로 좁혀 둔 예산을 설치가 도로 먹는 셈이다. 그리고 결과를 두 번 기다려야 해서
/// 축이 서는 시각이 늦어진다.
///
/// `maru` 가 없으면 **표식 하나만 내고 끝낸다** — 두 번 낼 이유가 없다.
pub fn remoteShellCommandAll(
    allocator: std.mem.Allocator,
    action: Action,
    remote_dir_rel: []const u8,
) ![]u8 {
    return remote_shell.wrapAlloc(allocator, install_all_script, &.{ @tagName(action), remote_dir_rel });
}

/// 원격에 `maru` 가 없을 때 나가는 표식. **`exit 0` 으로 끝낸다** — 셸이 «명령 없음» 으로 주는 127 은
/// 「연결이 끊겼다」와 구분되지 않기 때문이다(스트리머가 종료 코드를 못 믿는 것과 같은 이유).
/// PATH 처방과 `sh` 껍데기는 [remote_shell](../session/remote_shell.zig) 이 소유한다.
/// 스트리머(`ssh_upload.zig`)도 같은 자리를 쓴다 — 셋이 따로 적혀 있다가 셋 다 틀렸다.
pub const remote_path_prefix = remote_shell.path_prefix;

/// ⚠️ **`!` 로 시작하면 안 된다.** csh/tcsh 는 히스토리 확장을 작은따옴표 안에서도, 비대화형에서도,
/// `sh -c` 껍데기 안에서도 한다(로그인 셸이 우리 문자열을 **먼저** 파싱하므로 껍데기가 닿지 못한다).
/// 옛 표식 `!maru-not-installed` 는 그래서 csh 원격에서 **`maru: Event not found.` 로 바뀌어** 도착했고,
/// 뒤 명령은 `;` 뒤에서 그대로 돌아 **exit 0** 이었다 — 로컬은 「설치됐다」로 읽었다. 위 주석이 약속한
/// 「조용히 «설치했다» 로 넘어가지 않는다」가 정확히 그 자리에서 깨졌다(실측 2026-09-01).
///
/// 토큰의 `!` 는 못 막지만(사용자 경로다) **우리가 고르는 값**은 고를 수 있다.
pub const no_maru_marker = "--maru-not-installed--";

/// 설치 답에 싣는 훅의 판 번호. **옛 maru 의 훅이 사용자의 일을 늦추거나 사건을 잃는 고침**을 했을 때만 올린다 — 앱은 답에 이 줄이
/// 없거나 자기 것보다 낮으면 「그 컴퓨터의 maru 가 오래됐다」고 한 번 알린다. 1 = 큰 결과를 guard 가 먼저 줄인다(2026-12-25).
/// 2 = 훅이 늦어도 Claude 가 도구를 거절하지 않는다(`onFailure`, 2026-12-26).
///
/// 원격의 훅은 **그 컴퓨터의 maru** 가 깔고 돌리므로 앱만 올려서는 고쳐지지 않는다. 석 달 묵은 원격 maru 의 훅이 200 KB 결과마다 2 초를
/// 채우고 있었는데, 설치는 「성공」이라 아무도 몰랐다.
pub const hook_revision: u32 = 2;

/// 판 번호는 답(JSON) 안의 칸이 아니라 **따로 한 줄**로 보낸다. 옛 앱은 답 한 줄을 4 KB 안에서 읽는데 칸이 아홉이면 거기 담기지 않아 답 전체를
/// 버리고, 그 서버의 에이전트 상태를 통째로 닫는다(2026-12-26 에 실제로 그랬다). `{` 로 시작하지 않는 줄은 모든 판이 건너뛴다.
const revision_prefix = "!maru-agent-hooks/revision=";

/// `maru agent-hooks install|uninstall` 의 답. 읽는 쪽은 `parseOutcome` 이다 — 시험이 이 함수가 쓴 바이트를 그대로 읽는다.
pub const Reply = struct {
    provider: []const u8,
    action: []const u8,
    changed: bool,
    native_ready: bool,
    /// `1`·`2`, 아니면 `null`.
    received_format: []const u8,

    pub fn write(self: Reply, out: *std.Io.Writer) std.Io.Writer.Error!void {
        try out.print(revision_prefix ++ "{d}\n", .{hook_revision});
        // ⚠️ 칸을 더하지 않는다(위 `revision_prefix`). 새로 알릴 것은 새 줄로 보낸다.
        try out.print("{{\"maru-agent-hooks\":1,\"provider\":\"{s}\",\"action\":\"{s}\",\"changed\":{},\"transport\":3,\"replay_boundary\":true,\"native_ready\":{},\"received_format\":{s}}}\n", .{
            self.provider, self.action, self.changed, self.native_ready, self.received_format,
        });
    }
};

/// 훅 파일 락을 기다리는 시간.
///
/// ⚠️ **경합을 실패로 보고하면 안 된다.** 임계구역은 작은 파일 하나를 다시 쓰는 일(수 ms)인데, 경합
/// 하나로 나가면 호출자는 그것을 «설치 못 했다» 로 읽고 **그 목적지의 축을 영영 안 연다**(다시 안
/// 두드리는 것이 폭주 방지 규칙이라 더 그렇다). 실측: 동시 여섯 중 다섯이 그렇게 나갔다.
///
/// ⚠️ **그렇다고 무한히 기다리면 안 된다.** 락을 쥔 쪽이 멎으면 이 프로세스도 함께 멎고, 그것은
/// 「멎은 tmux 가 채널을 죽였다」와 같은 실패다. 그래서 상한을 둔다 — 넘기면 그때는 진짜 실패다.
pub const lock_wait_ms: u64 = 2_000;

/// 원격 설치 한 번에 줄 수 있는 시간.
///
/// ⚠️ **시한이 없으면 축이 영영 안 열리고 자식이 남는다.** 결과 판정은 «자식이 stdout 을 닫았는가»
/// (EOF)로 하는데, 원격이 안 닫으면 그 조건이 영영 안 온다 — 적대적 원격이 아니어도 `ForceCommand`
/// 서버나 멎은 링크면 그렇다. 그러면 그 목적지는 «설치 중» 에 머물러 채널이 안 열리고, `ssh` 자식은
/// 세션이 끝날 때까지 살아 있다.
///
/// 이미 선 ControlMaster 위의 exec 하나 + 작은 JSON 편집이라 정상이면 1 초 안쪽이다. 15 초는 느린
/// 링크까지 넉넉히 덮고, 그것을 넘겼다면 **포기하는 쪽이 옳다**.
pub const install_deadline_ms: u64 = 15_000;

/// 설치 출력으로 받아 줄 최대 바이트. 넘으면 «우리 줄이 아니다» 로 접는다 — MOTD 가 이만큼 긴 서버는
/// 없고, 있다면 그것은 우리가 아는 서버가 아니다.
pub const install_output_max: usize = 64 * 1024;

/// 원격이 돌려준 한 줄을 읽는다. **`changed` 까지 본다** — 로컬이 «설치가 끝났다» 를 그것으로 판정한다.
pub const Outcome = union(enum) {
    ok: struct { changed: bool, mixed_ready: bool = false, replay_ready: bool = false, format_forwarded: bool = false, outdated: bool = false },
    /// 원격에 `maru` 가 없다.
    no_maru,
    /// 우리 줄이 아니다(MOTD·rc 잡음, 또는 `ForceCommand` 가 갈아치운 결과).
    unknown,
};

pub fn parseOutcome(out: []const u8) Outcome {
    if (out.len > install_output_max) return .unknown;
    var lines = std.mem.splitScalar(u8, out, '\n');
    var result: Outcome = .unknown;
    var ready: u2 = 0;
    var replay_ready: u2 = 0;
    var forwarded: u2 = 0;
    var seen_native: u2 = 0;
    var revision: u32 = 0;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (std.mem.eql(u8, line, no_maru_marker)) return .no_maru;
        if (std.mem.cutPrefix(u8, line, revision_prefix)) |text| revision = @max(revision, std.fmt.parseInt(u32, text, 10) catch 0);
        if (line[0] != '{') continue; // MOTD is not an installation reply.
        const claims_reply = std.mem.indexOf(u8, line, "\"maru-agent-hooks\"") != null;
        var scratch: [16 * 1024]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&scratch);
        const parsed = std.json.parseFromSlice(std.json.Value, fba.allocator(), line, .{ .parse_numbers = false }) catch {
            if (claims_reply) return .unknown;
            continue;
        };
        defer parsed.deinit();
        if (parsed.value != .object) continue;
        const object = parsed.value.object;
        const version = object.get("maru-agent-hooks") orelse continue;
        if (version != .number_string or !std.mem.eql(u8, version.number_string, "1")) return .unknown;
        const changed = object.get("changed") orelse return .unknown;
        if (changed != .bool) return .unknown;
        // Historical summaries omit provider/action. If present, these typed
        // identities must match the installed protocol rather than arbitrary text.
        if (object.get("provider")) |provider| {
            if (provider != .string) return .unknown;
            if (!std.mem.eql(u8, provider.string, "claude") and !std.mem.eql(u8, provider.string, "codex")) return .unknown;
        }
        if (object.get("action")) |action| {
            if (action != .string) return .unknown;
            if (!std.mem.eql(u8, action.string, "install") and !std.mem.eql(u8, action.string, "uninstall")) return .unknown;
        }
        if (object.get("transport")) |transport| {
            const native = object.get("native_ready") orelse return .unknown;
            if (transport != .number_string or native != .bool) return .unknown;
            const provider = object.get("provider") orelse return .unknown;
            const action = object.get("action") orelse return .unknown;
            if (provider != .string or action != .string) return .unknown;
            const bit: u2 = if (std.mem.eql(u8, provider.string, "claude")) 1 else 2;
            if (seen_native & bit != 0) return .unknown;
            seen_native |= bit;
            const received = object.get("received_format") orelse return .unknown;
            if (received != .null and (received != .number_string or (!std.mem.eql(u8, received.number_string, "1") and !std.mem.eql(u8, received.number_string, "2")))) return .unknown;
            if (std.mem.eql(u8, transport.number_string, "3") and native.bool and std.mem.eql(u8, action.string, "install")) {
                ready |= bit;
                if (object.get("replay_boundary")) |replay| {
                    if (replay != .bool) return .unknown;
                    if (replay.bool) replay_ready |= bit;
                }
                if (received == .number_string and std.mem.eql(u8, received.number_string, "2")) forwarded |= bit;
            }
        } else if (object.get("native_ready") != null or object.get("received_format") != null) return .unknown;
        const previous = switch (result) {
            .ok => |ok| ok.changed,
            else => false,
        };
        result = .{ .ok = .{ .changed = previous or changed.bool } };
    }
    if (result == .ok) {
        result.ok.mixed_ready = ready == 3;
        result.ok.replay_ready = replay_ready == 3;
        result.ok.format_forwarded = forwarded == 3;
        result.ok.outdated = revision < hook_revision;
    }
    return result;
}

pub const usage =
    \\usage: maru agent-hooks install|uninstall --provider=claude|codex --scope=remote --dir=<absolute path>
    \\       maru agent-hooks record --file=<absolute .ndjson path>
    \\       maru agent-hooks check-native
    \\
    \\Installs (or removes) maru's agent hooks in this machine's provider config.
    \\Run this on the machine where the agent runs; maru on the other side reads the
    \\events over its existing ssh connection.
    \\Each option may only be specified once.
    \\record accepts one bounded provider-tab-payload line on stdin in an existing private directory.
    \\It prepares generation logs; installed hooks select the runtime pinned format (1 or 2).
    \\
;

const testing = std.testing;

test "parseArgs: duplicate selectors never become a config operation" {
    const orders = [_][3]usize{ .{ 0, 1, 2 }, .{ 0, 2, 1 }, .{ 1, 0, 2 }, .{ 1, 2, 0 }, .{ 2, 0, 1 }, .{ 2, 1, 0 } };
    for ([_][]const u8{ "install", "uninstall" }) |action| {
        for ([_][]const u8{ "--provider=claude", "--provider=codex" }) |provider| {
            const options = [_][]const u8{ provider, "--dir=/x", "--scope=remote" };
            for (orders) |order| {
                for ([_][]const u8{ "--provider=claude", "--provider=codex", "--dir=/x", "--dir=/y", "--scope=remote" }) |duplicate| {
                    const args = [_][]const u8{ action, options[order[0]], options[order[1]], options[order[2]], duplicate };
                    try testing.expect(parseArgs(args[0..4]) == .run);
                    try testing.expect(parseArgs(&args) == .usage_error);
                }
            }
        }
    }
    // Empty/relative dir values also count as supplied: a later value cannot repair them.
    for ([_][]const u8{ "--dir=", "--dir=relative" }) |first| {
        try testing.expect(parseArgs(&.{ "install", "--provider=claude", "--scope=remote", first, "--dir=/x" }) == .usage_error);
    }
    const literal = parseArgs(&.{ "install", "--provider=claude", "--scope=remote", "--dir=/x/--provider=codex" });
    try testing.expect(literal == .run);
    try testing.expectEqualStrings("/x/--provider=codex", literal.run.dir);
    // Existing help precedence remains side-effect free even with duplicate arguments.
    try testing.expect(parseArgs(&.{ "install", "--provider=claude", "--provider=codex", "--help" }) == .help);
}

test "parseArgs: 계약대로 온 인자만 돈다" {
    const m = parseArgs(&.{ "install", "--provider=claude", "--scope=remote", "--dir=/home/u/.cache/x" });
    try testing.expect(m == .run);
    try testing.expectEqual(Action.install, m.run.action);
    try testing.expectEqual(command.Provider.claude, m.run.provider);
    try testing.expectEqualStrings("/home/u/.cache/x", m.run.dir);

    const u = parseArgs(&.{ "uninstall", "--provider=codex", "--scope=remote", "--dir=/tmp/x" });
    try testing.expectEqual(Action.uninstall, u.run.action);
    try testing.expectEqual(command.Provider.codex, u.run.provider);

    try testing.expect(parseArgs(&.{"--help"}) == .help);
}

test "parseArgs: 빠뜨린 것과 모르는 것은 오류다 — 기본값으로 돌면 남의 파일을 고친다" {
    try testing.expect(parseArgs(&.{}) == .usage_error);
    try testing.expect(parseArgs(&.{"install"}) == .usage_error); // provider·scope·dir 없음
    try testing.expect(parseArgs(&.{ "install", "--provider=claude", "--dir=/x" }) == .usage_error); // scope 없음
    try testing.expect(parseArgs(&.{ "install", "--scope=remote", "--dir=/x" }) == .usage_error); // provider 없음
    try testing.expect(parseArgs(&.{ "install", "--provider=claude", "--scope=remote" }) == .usage_error); // dir 없음
    try testing.expect(parseArgs(&.{ "install", "--provider=gpt", "--scope=remote", "--dir=/x" }) == .usage_error);
    try testing.expect(parseArgs(&.{ "install", "--provider=claude", "--scope=local", "--dir=/x" }) == .usage_error);
    try testing.expect(parseArgs(&.{ "start", "--provider=claude", "--scope=remote", "--dir=/x" }) == .usage_error);
    try testing.expect(parseArgs(&.{ "install", "--provider=claude", "--scope=remote", "--dir=/x", "--force" }) == .usage_error);
}

test "parseArgs: 상대 경로와 빈 경로는 거절한다 — cwd 에 끌려가면 로그가 어디 있는지 모른다" {
    try testing.expect(parseArgs(&.{ "install", "--provider=claude", "--scope=remote", "--dir=" }) == .usage_error);
    try testing.expect(parseArgs(&.{ "install", "--provider=claude", "--scope=remote", "--dir=rel/path" }) == .usage_error);
    try testing.expect(parseArgs(&.{ "install", "--provider=claude", "--scope=remote", "--dir=./x" }) == .usage_error);
}

test "remoteShellCommand: 홈을 원격 셸이 펴게 두고, maru 가 없으면 표식으로 말한다" {
    const a = testing.allocator;
    const cmd = try remoteShellCommand(a, .install, "claude", ".cache/maru/remote-agent-events");
    defer a.free(cmd);

    // **로그인 셸에는 인용된 토큰만 간다** — csh/tcsh 는 `PATH=…` 를 명령으로 읽는다(실측).
    try testing.expect(std.mem.startsWith(u8, cmd, "'sh' '-c' '"));
    // 변하는 값은 `"$1"`·`"$2"`·`"$3"` 로 간다 — 스크립트에 끼워 넣으면 인용이 겹친다.
    try testing.expect(std.mem.endsWith(u8, cmd, " 'install' 'claude' '.cache/maru/remote-agent-events'"));
    // 큰따옴표여야 `$HOME` 이 펴진다. 작은따옴표면 리터럴 디렉터리가 생긴다.
    try testing.expect(std.mem.indexOf(u8, cmd, "--dir=\"$HOME/$3\"") != null);
    try testing.expect(std.mem.indexOf(u8, cmd, "--dir='") == null);
    try testing.expect(std.mem.indexOf(u8, cmd, "--scope=remote") != null);
    try testing.expect(std.mem.indexOf(u8, cmd, "agent-hooks \"$1\"") != null);
    // maru 가 없을 때는 **표식을 내고 0 으로 끝난다** — 127 은 연결 끊김과 구분되지 않는다.
    try testing.expect(std.mem.indexOf(u8, cmd, no_maru_marker) != null);
    try testing.expect(std.mem.indexOf(u8, cmd, "exit 0") != null);
    // 표식에 `!` 가 있으면 csh 원격에서 **도착하지 않는다**(히스토리 확장).
    try testing.expect(std.mem.indexOfScalar(u8, no_maru_marker, '!') == null);

    const rm = try remoteShellCommand(a, .uninstall, "codex", "x/y");
    defer a.free(rm);
    try testing.expect(std.mem.endsWith(u8, rm, " 'uninstall' 'codex' 'x/y'"));
}

test "parseOutcome: 잡음 뒤에 온 우리 줄을 찾고, 없으면 모른다고 말한다" {
    try testing.expect(parseOutcome("") == .unknown);
    try testing.expect(parseOutcome("Welcome to Ubuntu\nLast login: ...\n") == .unknown);
    try testing.expect(parseOutcome("motd\n" ++ no_maru_marker ++ "\n") == .no_maru);

    const ok = parseOutcome("motd 한 줄\n{\"maru-agent-hooks\":1,\"provider\":\"claude\",\"action\":\"install\",\"changed\":true}\n");
    try testing.expect(ok == .ok);
    try testing.expect(ok.ok.changed);

    const same = parseOutcome("{\"maru-agent-hooks\":1,\"provider\":\"claude\",\"action\":\"install\",\"changed\":false}\n");
    try testing.expect(same == .ok);
    try testing.expect(!same.ok.changed);
}

test "락 대기 상한은 임계구역보다 훨씬 크고, 무한하지 않다" {
    // 임계구역은 작은 파일 재작성 하나다 — 밀리초 단위. 2 초는 그 수백 배다.
    try testing.expect(lock_wait_ms >= 1_000);
    // 그리고 유한하다 — 락을 쥔 쪽이 멎어도 이 프로세스는 빠져나온다.
    try testing.expect(lock_wait_ms <= 10_000);
}

test "설치 시한은 유한하고, 락 대기보다 넉넉하다" {
    // 락 대기는 설치 안에서 일어난다 — 시한이 그보다 짧으면 정상 경합에서도 못 끝낸다.
    try testing.expect(install_deadline_ms > lock_wait_ms);
    try testing.expect(install_deadline_ms <= 60_000); // 유한하다
}

test "remoteShellCommandAll: 두 provider 를 한 번에 깔고, maru 가 없으면 표식은 한 번만 낸다" {
    const a = testing.allocator;
    const cmd = try remoteShellCommandAll(a, .install, ".cache/maru/remote-agent-events");
    defer a.free(cmd);

    try testing.expect(std.mem.indexOf(u8, cmd, "--provider=claude") != null);
    try testing.expect(std.mem.indexOf(u8, cmd, "--provider=codex") != null);
    // 왕복은 하나다 — 자식이 둘이면 `MaxSessions` 예산을 설치가 도로 먹는다.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, cmd, no_maru_marker));
    // 홈은 원격 셸이 편다(큰따옴표). 작은따옴표면 리터럴 디렉터리가 생긴다.
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, cmd, "--dir=\"$HOME/"));
    try testing.expect(std.mem.indexOf(u8, cmd, "--dir='") == null);

    // 스크립트는 상수라 action 은 `"$1"` 로 간다 — 두 provider 가 **같은 action** 을 받는다.
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, cmd, "agent-hooks \"$1\""));
    try testing.expect(std.mem.endsWith(u8, cmd, " 'install' '.cache/maru/remote-agent-events'"));

    const rm = try remoteShellCommandAll(a, .uninstall, "x/y");
    defer a.free(rm);
    try testing.expect(std.mem.endsWith(u8, rm, " 'uninstall' 'x/y'"));
}

test "원격 명령은 PATH 를 앞에 붙여 maru 를 찾는다 — 비대화형 PATH 는 좁다" {
    // ⚠️ **실제로 이것 때문에 축이 안 열렸다**(2026-08-30 실측). `maru` 가 `~/.local/bin/maru` 에
    // 있는데 `ssh host cmd` 의 PATH 는 `/usr/bin:/bin:/usr/sbin:/sbin` 뿐이라 못 찾았고, 우리 명령의
    // 첫 줄이 «없다» 표식을 내 로컬이 축을 안 열었다. tmux 역조회는 같은 함정을 이미 배워 이 처방을
    // 쓰고 있었는데 여기에는 안 옮겨져 있었다.
    const a = testing.allocator;
    for ([_][]const u8{
        try remoteShellCommand(a, .install, "claude", "x/y"),
        try remoteShellCommandAll(a, .install, "x/y"),
    }) |cmd| {
        defer a.free(cmd);
        // PATH 를 **덮지 않고 앞에 붙인다** — 사용자가 PATH 로 고른 maru 가 있으면 그쪽이 이긴다.
        try testing.expect(std.mem.indexOf(u8, cmd, "PATH=\"" ++ remote_path_prefix ++ ":$PATH\";") != null);
        // 흔한 두 자리는 반드시 들어 있어야 한다(실측이 걸린 자리와 Homebrew).
        try testing.expect(std.mem.indexOf(u8, cmd, "$HOME/.local/bin") != null);
        try testing.expect(std.mem.indexOf(u8, cmd, "/opt/homebrew/bin") != null);
        // PATH 를 손보는 것이 `command -v` **앞**이어야 뜻이 있다.
        const path_at = std.mem.indexOf(u8, cmd, "PATH=").?;
        const lookup_at = std.mem.indexOf(u8, cmd, "command -v maru").?;
        try testing.expect(path_at < lookup_at);
    }
}

// Readiness must not be inferred from a textual prefix: a restricted remote
// can return malformed JSON or an unsupported version with exit status zero.
test "parseOutcome rejects malformed typed installation results" {
    const invalid = [_][]const u8{
        "{\"maru-agent-hooks\":11,\"changed\":true}",
        "{\"maru-agent-hooks\":1,\"changed\":\"true\"}",
        "{\"maru-agent-hooks\":1,\"changed\":true",
        "{\"maru-agent-hooks\":1,\"changed\":true} trailing",
        "{\"maru-agent-hooks\":1,\"changed\":true,\"changed\":false}",
        "{\"maru-agent-hooks\":1,\"changed\":true,\"provider\":\"other\"}",
        "{\"maru-agent-hooks\":1,\"changed\":true,\"action\":false}",
        "{\"maru-agent-hooks\":1}",
    };
    for (invalid) |line| {
        try testing.expect(parseOutcome(line) == .unknown);
        const mixed = try std.fmt.allocPrint(testing.allocator, "{s}\n{{\"maru-agent-hooks\":1,\"changed\":false}}\n", .{line});
        defer testing.allocator.free(mixed);
        try testing.expect(parseOutcome(mixed) == .unknown);
    }
}

test "parseOutcome accumulates provider changes and accepts JSON key order" {
    const both = "{\"maru-agent-hooks\":1,\"provider\":\"claude\",\"action\":\"install\",\"changed\":true}\n" ++
        "{\"maru-agent-hooks\":1,\"provider\":\"codex\",\"action\":\"install\",\"changed\":false}\n";
    const result = parseOutcome(both);
    try testing.expect(result == .ok);
    try testing.expect(result.ok.changed);
    const reordered = parseOutcome("{\"changed\":false,\"maru-agent-hooks\":1}");
    try testing.expect(reordered == .ok);
    try testing.expect(!reordered.ok.changed);
}

test "우리가 쓰는 답을 앱이 읽는다 — 옛 앱도(답 한 줄을 4 KB 안에서 읽는다)" {
    var buf: [2048]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    for ([_][]const u8{ "claude", "codex" }) |provider| {
        try (Reply{ .provider = provider, .action = "uninstall", .changed = false, .native_ready = false, .received_format = "null" }).write(&out);
    }
    try testing.expect(parseOutcome(out.buffered()).ok.outdated == false);
    out.end = 0;
    for ([_][]const u8{ "claude", "codex" }) |provider| {
        try (Reply{ .provider = provider, .action = "install", .changed = true, .native_ready = true, .received_format = "2" }).write(&out);
    }
    const ok = parseOutcome(out.buffered()).ok;
    try testing.expect(ok.changed and ok.mixed_ready and ok.replay_ready and ok.format_forwarded and !ok.outdated);

    var replies: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, out.buffered(), '\n');
    while (lines.next()) |line| {
        if (line[0] != '{') continue;
        var scratch: [4096]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&scratch);
        const parsed = try std.json.parseFromSlice(std.json.Value, fba.allocator(), line, .{ .parse_numbers = false });
        parsed.deinit();
        replies += 1;
    }
    try testing.expectEqual(@as(usize, 2), replies);
}

test "훅 판 번호가 없거나 낮으면 오래된 maru 다 — 앱보다 새것은 아니다" {
    const line = "{\"maru-agent-hooks\":1,\"provider\":\"claude\",\"action\":\"install\",\"changed\":false}\n";
    const now = std.fmt.comptimePrint(revision_prefix ++ "{d}\n", .{hook_revision});
    const next = std.fmt.comptimePrint(revision_prefix ++ "{d}\n", .{hook_revision + 1});
    try testing.expect(!parseOutcome(now ++ line).ok.outdated);
    try testing.expect(!parseOutcome("motd\n" ++ next ++ line ++ next ++ line).ok.outdated);
    inline for (.{ line, revision_prefix ++ "0\n" ++ line, revision_prefix ++ "x\n" ++ line }) |old| {
        try testing.expect(parseOutcome(old).ok.outdated);
    }
}

test "native installation readiness requires both providers and forwarded format" {
    const claude = "{\"maru-agent-hooks\":1,\"provider\":\"claude\",\"action\":\"install\",\"changed\":false,\"transport\":3,\"native_ready\":true,\"received_format\":2}\n";
    const codex = "{\"maru-agent-hooks\":1,\"provider\":\"codex\",\"action\":\"install\",\"changed\":false,\"transport\":3,\"native_ready\":true,\"received_format\":2}\n";
    try testing.expect(parseOutcome(claude ++ codex).ok.mixed_ready);
    try testing.expect(parseOutcome(claude ++ codex).ok.format_forwarded);
    try testing.expect(!parseOutcome(claude).ok.mixed_ready);
    try testing.expect(parseOutcome(claude ++ claude) == .unknown);
    const no_env = "{\"maru-agent-hooks\":1,\"provider\":\"codex\",\"action\":\"install\",\"changed\":false,\"transport\":3,\"native_ready\":true,\"received_format\":null}\n";
    try testing.expect(parseOutcome(claude ++ no_env).ok.mixed_ready);
    try testing.expect(!parseOutcome(claude ++ no_env).ok.format_forwarded);
}

test "mixed replay capability requires both prepared providers and never guesses from v3" {
    const t = std.testing;
    const c = "{\"maru-agent-hooks\":1,\"provider\":\"claude\",\"action\":\"install\",\"changed\":false,\"transport\":3,\"native_ready\":true,\"received_format\":2,\"replay_boundary\":true}\n";
    const x = "{\"maru-agent-hooks\":1,\"provider\":\"codex\",\"action\":\"install\",\"changed\":false,\"transport\":3,\"native_ready\":true,\"received_format\":2,\"replay_boundary\":true}\n";
    try t.expect(parseOutcome(c ++ x).ok.replay_ready);
    try t.expect(!parseOutcome(c).ok.replay_ready);
    try t.expect(!parseOutcome("{\"maru-agent-hooks\":1,\"changed\":false}\n").ok.replay_ready);
}
