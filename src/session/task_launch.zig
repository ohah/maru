//! 「새 작업」의 순수 부분 — 폴더·브랜치 이름, 저장소 판정, 터미널 안에서 돌 실행 인자. 파일을 읽거나 프로세스를 띄우는 일은
//! 플랫폼(`platform/macos/app_session/task_launch.zig`)이 한다.
//!
//! 작업 하나 = 독립 폴더(git worktree) 하나 + 브랜치 하나. 자리는 저장소 **옆**이다(`<부모>/<저장소>.tasks/<slug>`) — 저장소
//! 안에 두면 그 저장소의 상태·검색·감시가 작업 폴더까지 훑는다.
const std = @import("std");
const array_repeat = @import("array_repeat");
const agent_role = @import("../agent_role.zig");
const agent_shell = @import("../agent_shell.zig");
const task_setup = @import("task_setup.zig");

pub const max_slug = 32;
/// 번호(`-99`)까지 붙은 이름.
pub const max_name = max_slug + 3;
pub const container_suffix = ".tasks";
pub const branch_prefix = "task/";

/// 폴더를 지운 작업의 브랜치를 거둔다. 인자: 주 저장소, 브랜치, 합쳐졌다고 확인한 커밋(모르면 빈 글), git.
///
/// 먼저 git 에게 맡긴다(`-d`). 스쿼시·리베이스로 합친 것은 git 이 모르므로, 브랜치 끝이 **확인한 바로 그 커밋일 때만** `-D` 로 지운다 — 그 뒤로 더한
/// 커밋이 하나라도 있으면 남는다. 다른 폴더가 그 브랜치에 서 있으면 git 이 둘 다 거절한다.
pub const forget_script =
    \\repo=$1 branch=$2 landed=$3 git=$4
    \\"$git" -C "$repo" branch -d "$branch" && exit 0
    \\[ -n "$landed" ] && [ "$("$git" -C "$repo" rev-parse -q --verify "refs/heads/$branch")" = "$landed" ] || exit 1
    \\"$git" -C "$repo" branch -D "$branch"
;

/// 할 일 글 → 폴더·브랜치 이름. ASCII 글자·숫자만 남긴다 — 브랜치 이름은 셸·원격·웹 주소를 오간다. 세 글자가 안 되면(한글 글 등)
/// null 이고 호출자가 시각(`timeSlug`)을 쓴다.
pub fn slug(prompt: []const u8, buf: *[max_slug]u8) ?[]const u8 {
    var n: usize = 0;
    var letters: usize = 0;
    var gap = false;
    for (prompt) |ch| {
        if (!std.ascii.isAlphanumeric(ch)) {
            gap = n > 0;
            continue;
        }
        if (n + @as(usize, if (gap) 2 else 1) > buf.len) break;
        if (gap) {
            buf[n] = '-';
            n += 1;
            gap = false;
        }
        buf[n] = std.ascii.toLower(ch);
        n += 1;
        letters += 1;
    }
    return if (letters < 3) null else buf[0..n];
}

pub const LocalTime = struct { month: u8, day: u8, hour: u8, minute: u8 };

pub fn timeSlug(t: LocalTime, buf: *[max_slug]u8) []const u8 {
    return std.fmt.bufPrint(buf, "{d:0>2}{d:0>2}-{d:0>2}{d:0>2}", .{ t.month, t.day, t.hour, t.minute }) catch unreachable; // 최대 13 바이트
}

/// `attempt` 번째 후보 — 0 은 그대로, 1 부터 `-2`·`-3`.
pub fn numbered(base: []const u8, attempt: usize, buf: *[max_name]u8) ?[]const u8 {
    return if (attempt == 0)
        std.fmt.bufPrint(buf, "{s}", .{base}) catch null
    else
        std.fmt.bufPrint(buf, "{s}-{d}", .{ base, attempt + 1 }) catch null;
}

/// 새 작업 폴더. `repo` 는 심링크를 푼 주 저장소 루트다.
pub fn folderPath(repo: []const u8, name: []const u8, buf: []u8) ?[]const u8 {
    const base = std.fs.path.basename(repo);
    if (base.len == 0) return null; // 저장소가 `/` — 옆자리가 없다
    return std.fmt.bufPrint(buf, "{s}{s}/{s}", .{ repo, container_suffix, name }) catch null;
}

/// 폴더 자리만 보고 그 작업의 주 저장소를 되짚는다(`<부모>/<이름>.tasks/<slug>` → `<부모>/<이름>`). 모양이 아니면 null. 진짜
/// 우리 작업인지는 호출자가 그 폴더의 `.git` 이 이 저장소를 가리키는지로 정한다.
pub fn repoForFolder(folder: []const u8) ?[]const u8 {
    const container = std.fs.path.dirname(folder) orelse return null;
    if (!std.mem.endsWith(u8, container, container_suffix)) return null;
    const repo = container[0 .. container.len - container_suffix.len];
    if (repo.len == 0 or repo[repo.len - 1] == '/') return null; // 이름이 없다(`/.tasks`)
    return repo;
}

/// 연결된 worktree 의 git 디렉터리 → 주 저장소 루트(`<repo>/.git/worktrees/x` → `<repo>`). submodule(`.git/modules/…`)·bare
/// 저장소(`x.git/worktrees/…`)는 null — 거기에는 `<저장소>.tasks` 를 둘 뚜렷한 자리가 없다.
pub fn mainRepoFromGitDir(git_dir: []const u8) ?[]const u8 {
    const worktrees = std.fs.path.dirname(git_dir) orelse return null;
    const suffix = "/.git/worktrees";
    if (!std.mem.endsWith(u8, worktrees, suffix)) return null;
    const repo = worktrees[0 .. worktrees.len - suffix.len];
    return if (repo.len == 0) null else repo;
}

/// `packed-refs` 에 그 브랜치가 있나 — `git gc` 뒤에는 `refs/heads/…` 파일이 없고 여기에만 있다.
pub fn packedRefsHas(content: []const u8, branch: []const u8) bool {
    const prefix = "refs/heads/";
    var lines = std.mem.tokenizeAny(u8, content, "\r\n");
    while (lines.next()) |line| {
        if (line[0] == '#' or line[0] == '^') continue;
        const at = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const ref = line[at + 1 ..];
        if (std.mem.startsWith(u8, ref, prefix) and std.mem.eql(u8, ref[prefix.len..], branch)) return true;
    }
    return false;
}

/// 탭 이름 — 할 일 글의 첫 줄 앞부분. 비면 "" 이고 이름을 붙이지 않는다.
pub fn title(prompt: []const u8, buf: *[max_title_bytes]u8) []const u8 {
    const ellipsis = "…";
    var lines = std.mem.tokenizeAny(u8, prompt, "\r\n");
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        if (line.len == 0) continue;
        var end: usize = 0;
        var count: usize = 0;
        while (end < line.len and count < max_title_chars) : (count += 1) {
            end += std.unicode.utf8ByteSequenceLength(line[end]) catch 1;
        }
        const head = std.mem.trimEnd(u8, line[0..@min(end, line.len)], " \t");
        @memcpy(buf[0..head.len], head);
        for (buf[0..head.len]) |*ch| if (std.ascii.isControl(ch.*)) {
            ch.* = ' ';
        };
        if (end >= line.len) return buf[0..head.len];
        @memcpy(buf[head.len..][0..ellipsis.len], ellipsis);
        return buf[0 .. head.len + ellipsis.len];
    }
    return "";
}
pub const max_title_chars = 40;
pub const max_title_bytes = max_title_chars * 4 + 3;

pub const Launch = struct {
    /// worktree 를 만들 주 저장소. `branch` 가 비면 안 쓴다.
    repo: []const u8 = "",
    /// AI 가 설 폴더.
    folder: []const u8,
    /// 비면 worktree 를 만들지 않고 `folder` 에서 곧바로 띄운다.
    branch: []const u8 = "",
    provider: agent_role.Provider,
    prompt: []const u8,
    /// AI 이름과 할 일 사이에 놓을 인자(프로젝트의 공통 지침).
    extra: []const []const u8 = &.{},
    /// AI 가 끝난 뒤 남을 사용자의 로그인 셸.
    shell: []const u8,
    /// 폴더를 못 만들었을 때 git 의 말 아래에 보일 한 줄(번역된 글).
    failed_text: []const u8,
    /// 새 폴더의 준비(`task_setup.script` 가 받는 값). `branch` 가 비면 안 쓴다.
    setup: Setup = .{},
    /// 하던 대화를 잇는다 — 비지 않으면 AI 이름과 할 일 대신 이 인자들로 띄운다(「남은 폴더」).
    resume_args: []const []const u8 = &.{},
};

pub const Setup = struct {
    /// 작업의 제목 — 폴더가 남았을 때 무엇이었는지 보인다.
    title: []const u8 = "",
    plan: task_setup.Plan = .{},
    /// 시작할 때 보일 글(신뢰하지 않은 저장소·버린 줄). 비면 보이지 않는다.
    note: []const u8 = "",
    /// 번역된 글: 가져오는 중 · 저장소 밖이라 가져오지 않음 · 명령 실패.
    copying: []const u8 = "",
    outside: []const u8 = "",
    failed: []const u8 = "",
};

/// 새 터미널 안에서 도는 고정 스크립트. **값은 모두 위치 인자다** — 할 일 글·경로를 이 글에 끼워 넣지 않는다.
///
/// - `git worktree add` 가 여기서 돌아 화면이 멈추지 않고, 실패하면 git 의 말이 그대로 보인다. 그때 AI 는 띄우지 않는다(엉뚱한
///   폴더를 고치게 된다) — 저장소에 선 셸만 남긴다.
/// - 끝에 사용자의 로그인 셸을 **이 프로세스가** exec 한다. 바깥 셸(`Plan.keep_shell`)에 맡기면 `cd` 가 자식에서만 일어나,
///   AI 가 끝난 뒤 프롬프트가 주 저장소에 선다.
/// - OSC 7 로 새 폴더를 알린다 — AI 가 도는 동안에는 프롬프트가 없어 셸 통합이 말하지 못하고, 세션 호스트의 터미널은 커널
///   조회도 없다. 안 알리면 이 터미널이 어느 작업인지 앱이 모른다.
/// - `sh -i` 로 돈다(`argv`) — 작업 제어가 켜져 AI 가 제 프로세스 그룹에 서고, ⌃Z 로 멈춘 것을 이 스크립트가 알아채 곧바로 잇는다.
///   아니면 멈춘 AI 를 되살릴 셸이 없어 터미널이 굳는다. `set -m` 만으로는 안 된다 — macOS 의 sh(bash 3.2)는 대화형이 아니면
///   멈춘 자식을 기다리기만 한다(실측).
/// - 마지막 셸에 셸 통합을 **다시** 건다(`agent_shell.integration.renew`). 안 걸면 「다시 시작」이 명령을 못 넣고 닫기 확인도 틀린다(실측 2026-12-25).
/// - 새로 만든 폴더는 AI 를 띄우기 전에 준비한다(`task_setup.script` — 별도 `sh`). 무엇이 틀려도 AI 는 그대로 뜬다. OSC 7 을 먼저 내야
///   준비하는 동안에도 앱이 이 폴더를 쓰는 중으로 안다.
/// - 할 일 글을 마지막 셸의 `MARU_TASK_PROMPT` 에 남긴다 — 「다시 시작」(`restartLine`)이 쓴다. AI 에게는 안 보인다(끝난 뒤에 낸다).
pub const script =
    \\repo=$1 dir=$2 branch=$3 url=$4 shell=$5 login=$6 inter=$7 failed=$8 prepare=$9
    \\shift 9
    \\title=$1 attributes=$2 roots=$3 commands=$4 note=$5 copying=$6 outside=$7 broken=$8
    \\shift 8
    \\trap : INT
    \\resume() { while [ -n "$(jobs -s 2>/dev/null)" ]; do fg >/dev/null 2>&1; done; }
    \\ok=1
    \\if [ -n "$branch" ]; then
    \\  mkdir -p "${dir%/*}" && git -C "$repo" worktree add -b "$branch" "$dir" || ok=
    \\fi
    \\if [ -n "$ok" ] && cd "$dir"; then
    \\  printf '\033]7;%s\033\\' "$url"
    \\  if [ -n "$branch" ]; then
    \\    /bin/sh -c "$prepare" maru-setup "$repo" "$dir" "$1" "$title" "$attributes" "$roots" "$commands" "$note" "$copying" "$outside" "$broken"
    \\    resume
    \\  fi
    \\  "$@"
    \\  resume
    \\else
    \\  printf '\n%s\n' "$failed" >&2
    \\  [ -z "$repo" ] || cd "$repo"
    \\fi
    \\before= last=
    \\for word; do before=$last last=$word; done
    \\if [ "$before" = -- ]; then MARU_TASK_PROMPT=$last; export MARU_TASK_PROMPT; fi
    \\
++ agent_shell.integration.renew ++
    \\exec "$shell" "$login" ${inter:+"$inter"}
;

/// `agent_shell.Plan` 에 넘길 argv. 조각은 `a` 가 소유한다(호출자는 arena 를 준다).
pub fn argv(a: std.mem.Allocator, launch: Launch) ![]const []const u8 {
    const family = agent_shell.family(launch.shell) orelse return error.UnsupportedResumeShell;
    const login: []const u8, const interactive: []const u8 = switch (family) {
        .posix => .{ "-l", "-i" },
        .fish, .nushell => .{ "--login", "--interactive" },
        .csh => .{ "-l", "" }, // `-l` 은 혼자만 받는다
        .powershell => .{ "-Login", "" },
    };
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, &.{
        "/bin/sh",   "-i",          "-c",               script,                          "maru-task",
        launch.repo, launch.folder, launch.branch,      try folderUrl(a, launch.folder), launch.shell,
        login,       interactive,   launch.failed_text,
    });
    const setup = launch.setup;
    try out.appendSlice(a, &.{
        task_setup.script, setup.title,   setup.plan.attributes, setup.plan.roots, setup.plan.commands,
        setup.note,        setup.copying, setup.outside,         setup.failed,
    });
    if (launch.resume_args.len > 0) {
        try out.appendSlice(a, launch.resume_args);
        return out.toOwnedSlice(a);
    }
    try out.append(a, @tagName(launch.provider));
    try out.appendSlice(a, launch.extra);
    if (try promptArg(a, launch.prompt)) |prompt| try out.appendSlice(a, &.{ "--", prompt });
    return out.toOwnedSlice(a);
}

/// 꺼진 작업을 다시 띄우는 한 줄. AI 가 끝난 자리에 남은 사용자의 셸에 그대로 넣는다.
pub const Restart = struct {
    provider: agent_role.Provider,
    shell: []const u8,
    /// 할 일을 적고 띄웠나 — 글은 `script` 가 셸에 남긴 `MARU_TASK_PROMPT` 에 있다(앱을 껐다 켜도 셸과 함께 산다).
    prompted: bool,
    /// 일을 시작한 적이 있나. 있으면 처음부터 다시 시키지 않고 그 대화를 잇는다.
    worked: bool,
    /// 아는 대화 번호(모르면 빈 글).
    session_id: []const u8 = "",
    /// 이 작업만 쓰는 폴더인가 — 그러면 그 폴더의 마지막 대화가 곧 이 작업이다. 아니면 고르게 한다.
    own_folder: bool,
    /// 권한을 묻지 않고 켠다(설정 `agent.task-*-dangerous-mode`).
    unattended: bool = false,
};
pub fn restartLine(a: std.mem.Allocator, r: Restart) ![]const u8 {
    const flag = if (r.unattended) try std.fmt.allocPrint(a, " {s}", .{r.provider.unattendedFlag()}) else "";
    if (r.worked) return std.mem.concat(a, u8, &.{ switch (r.provider) {
        .claude => if (r.session_id.len > 0) try std.fmt.allocPrint(a, "claude --resume {s}", .{r.session_id}) else if (r.own_folder) "claude --continue" else "claude --resume",
        .codex => if (r.session_id.len > 0) try std.fmt.allocPrint(a, "codex resume {s}", .{r.session_id}) else if (r.own_folder) "codex resume --last" else "codex resume",
    }, flag });
    if (!r.prompted) return std.mem.concat(a, u8, &.{ @tagName(r.provider), flag });
    const prompt = switch (agent_shell.family(r.shell) orelse return error.UnsupportedResumeShell) {
        .posix, .fish => "\"$" ++ prompt_env ++ "\"",
        .csh => "$" ++ prompt_env ++ ":q", // 큰따옴표 안의 줄바꿈을 csh 는 못 읽는다
        .nushell => "$env." ++ prompt_env,
        .powershell => "$env:" ++ prompt_env,
    };
    return std.fmt.allocPrint(a, "{s}{s} -- {s}", .{ @tagName(r.provider), flag, prompt });
}
const prompt_env = "MARU_TASK_PROMPT";

/// 남은 작업 폴더에서 하던 대화를 잇는 인자 — 「다시 시작」과 같은 규칙이다(그 폴더의 마지막 대화가 곧 그 작업이다).
pub fn resumeArgs(a: std.mem.Allocator, provider: agent_role.Provider, shell: []const u8, unattended: bool) ![]const []const u8 {
    const line = try restartLine(a, .{ .provider = provider, .shell = shell, .prompted = false, .worked = true, .own_folder = true, .unattended = unattended });
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(a);
    var words = std.mem.tokenizeScalar(u8, line, ' '); // 고정된 낱말들뿐이다 — 대화 번호도 사용자의 글도 들지 않는다
    while (words.next()) |word| try out.append(a, word);
    return out.toOwnedSlice(a);
}

/// `--` 뒤에 놓일 할 일 글(비면 null). `--` 가 옵션 해석을 끝내지만, claude 의 인자 해석기는 `--` 뒤의 첫 낱말도 하위 명령과
/// 견준다 — 할 일이 `update` 한 낱말이면 그 명령이 돈다. 낱말 하나뿐이면 빈칸을 붙여 이름과 어긋나게 한다.
pub fn promptArg(a: std.mem.Allocator, raw: []const u8) !?[]const u8 {
    const text = std.mem.trim(u8, raw, " \t\r\n");
    if (text.len == 0) return null;
    if (std.mem.indexOfAny(u8, text, " \t\r\n") == null) return try std.fmt.allocPrint(a, "{s} ", .{text});
    return text;
}

/// OSC 7 이 나르는 모양. 호스트를 비우면 이 기계다(core 의 `hostIsLocal`).
pub fn folderUrl(a: std.mem.Allocator, folder: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "file://");
    for (folder) |ch| {
        if (std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "/-._~", ch) != null) {
            try out.append(a, ch);
        } else try out.print(a, "%{X:0>2}", .{ch});
    }
    return out.toOwnedSlice(a);
}

const testing = std.testing;

test "task launch slug: 영문·기호·한글·길이" {
    var buf: [max_slug]u8 = undefined;
    try testing.expectEqualStrings("fix-the-login-bug-2", slug("  Fix the LOGIN bug!! (#2)", &buf).?);
    try testing.expectEqualStrings("api", slug("로그인 API 고쳐줘", &buf).?);
    try testing.expectEqualStrings("rm-rf-x", slug("--; rm -rf ../x\n", &buf).?);
    try testing.expect(slug("버튼 색 바꾸기", &buf) == null);
    try testing.expect(slug("UI 정리", &buf) == null);
    try testing.expect(slug("", &buf) == null);
    const long = slug("aaaaaaaaaa bbbbbbbbbb cccccccccc dddddddddd", &buf).?;
    try testing.expectEqualStrings("aaaaaaaaaa-bbbbbbbbbb-cccccccccc", long);
    // 끝이 `-` 로 끝나지 않는다 — 빈칸 뒤에서 자리가 다하면 빈칸째 버린다.
    try testing.expectEqualStrings(array_repeat.repeat("a", 31), slug(array_repeat.repeat("a", 31) ++ " b", &buf).?);
    try testing.expectEqualStrings("0307-0905", timeSlug(.{ .month = 3, .day = 7, .hour = 9, .minute = 5 }, &buf));
}

test "task launch 이름: 번호·폴더·되짚기" {
    var name: [max_name]u8 = undefined;
    try testing.expectEqualStrings("fix", numbered("fix", 0, &name).?);
    try testing.expectEqualStrings("fix-2", numbered("fix", 1, &name).?);
    try testing.expectEqualStrings(array_repeat.repeat("b", max_slug) ++ "-99", numbered(array_repeat.repeat("b", max_slug), 98, &name).?);

    var buf: [256]u8 = undefined;
    const folder = folderPath("/w/my app", "fix-2", &buf).?;
    try testing.expectEqualStrings("/w/my app.tasks/fix-2", folder);
    try testing.expectEqualStrings("/w/my app", repoForFolder(folder).?);
    try testing.expect(folderPath("/", "fix", &buf) == null);
    for ([_][]const u8{ "/w/my app.tasks", "/w/my app/fix", "/.tasks/fix", "/w/.tasks/fix", "fix", "/" }) |path|
        try testing.expect(repoForFolder(path) == null);
}

test "task launch 저장소: 연결된 worktree 만 주 저장소로 되짚는다" {
    try testing.expectEqualStrings("/w/repo", mainRepoFromGitDir("/w/repo/.git/worktrees/x").?);
    try testing.expectEqualStrings("/w/repo.tasks/x/../../repo", mainRepoFromGitDir("/w/repo.tasks/x/../../repo/.git/worktrees/x").?);
    for ([_][]const u8{
        "/w/super/.git/modules/sub", // submodule
        "/w/super/.git/modules/sub/worktrees/x", // submodule 의 worktree
        "/w/bare.git/worktrees/x", // bare 저장소의 worktree
        "/w/repo/.git",
        "/.git/worktrees/x",
        "",
    }) |git_dir| try testing.expect(mainRepoFromGitDir(git_dir) == null);
}

test "task launch packed-refs: 브랜치 이름이 통째로 같을 때만" {
    const content = "# pack-refs with: peeled fully-peeled sorted\n" ++
        "1111 refs/heads/main\n2222 refs/heads/task/fix-2\n3333 refs/remotes/origin/task/other\n^4444\n";
    try testing.expect(packedRefsHas(content, "task/fix-2"));
    try testing.expect(!packedRefsHas(content, "task/fix"));
    try testing.expect(!packedRefsHas(content, "task/other"));
    try testing.expect(!packedRefsHas("", "main"));
}

test "task launch 제목: 첫 줄 40자" {
    var buf: [max_title_bytes]u8 = undefined;
    try testing.expectEqualStrings("로그인 고치기", title("\n  로그인 고치기 \n둘째 줄", &buf));
    try testing.expectEqualStrings(array_repeat.repeat("가", 40) ++ "…", title(array_repeat.repeat("가", 41), &buf));
    try testing.expectEqualStrings(array_repeat.repeat("가", 40), title(array_repeat.repeat("가", 40), &buf));
    try testing.expectEqualStrings("a b", title("a\x1bb", &buf));
    try testing.expectEqualStrings("", title(" \n\t", &buf));
}

test "task launch argv: 값은 위치 인자로만, `-` 로 시작하는 글도 데이터다" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prompt = "--help; $(touch nope) '\"\n둘째 줄";
    for ([_]agent_role.Provider{ .claude, .codex }) |provider| {
        const args = try argv(a, .{
            .repo = "/w/my $repo",
            .folder = "/w/my $repo.tasks/한 x",
            .branch = "task/x",
            .provider = provider,
            .prompt = prompt,
            .shell = "/bin/zsh",
            .failed_text = "nope",
        });
        try testing.expectEqualStrings("-i", args[1]); // 없으면 ⌃Z 로 멈춘 AI 를 이을 수 없다(`script` 주석)
        try testing.expectEqualStrings(script, args[3]);
        try testing.expectEqualStrings("/w/my $repo", args[5]);
        try testing.expectEqualStrings("file:///w/my%20%24repo.tasks/%ED%95%9C%20x", args[8]);
        try testing.expectEqualStrings("-i", args[11]);
        try testing.expectEqualStrings(task_setup.script, args[13]);
        try testing.expectEqualStrings(@tagName(provider), args[22]);
        try testing.expectEqualStrings("--", args[23]); // 켜 두지 않았으면 권한은 사용자의 평소 설정을 따른다 — 플래그를 끼우지 않는다
        try testing.expectEqualStrings(prompt, args[24]);
        try testing.expectEqual(@as(usize, 25), args.len);
        // 기존 셸 계획이 그대로 받는다.
        var plan = try agent_shell.Plan.init(testing.allocator, .{ .shell = "/bin/zsh", .argv = args });
        plan.deinit();
    }
    // 글이 비면 AI 만.
    const bare = try argv(a, .{ .folder = "/w", .provider = .claude, .prompt = " \n", .shell = "/bin/tcsh", .failed_text = "" });
    try testing.expectEqualStrings("claude", bare[bare.len - 1]);
    try testing.expectEqualStrings("", bare[11]); // csh 의 `-l` 은 혼자다
    // 낱말 하나는 하위 명령과 어긋나게 한다.
    const word = try argv(a, .{ .folder = "/w", .provider = .claude, .prompt = "update", .shell = "/bin/zsh", .failed_text = "" });
    try testing.expectEqualStrings("update ", word[word.len - 1]);
    // 남은 폴더를 이어 열 때는 할 일을 다시 주지 않는다.
    const again = try argv(a, .{ .folder = "/w", .provider = .codex, .prompt = "x", .shell = "/bin/zsh", .failed_text = "", .resume_args = try resumeArgs(a, .codex, "/bin/zsh", false) });
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "codex", "resume", "--last" }), again[22..]);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "claude", "--continue" }), try resumeArgs(a, .claude, "/bin/zsh", false));
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "claude", "--continue", "--dangerously-skip-permissions" }), try resumeArgs(a, .claude, "/bin/zsh", true));
    try testing.expectError(error.UnsupportedResumeShell, argv(a, .{ .folder = "/w", .provider = .claude, .prompt = "", .shell = "/bin/elvish", .failed_text = "" }));
}

test "task launch 다시 시작: 시작 전이면 같은 할 일, 일했으면 그 대화" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fresh: Restart = .{ .provider = .claude, .shell = "/bin/zsh", .prompted = true, .worked = false, .own_folder = true };
    try testing.expectEqualStrings("claude -- \"$MARU_TASK_PROMPT\"", try restartLine(a, fresh));
    // 권한을 묻지 않게 켜 두었으면 다시 켤 때도 그렇다 — 할 일을 가르는 `--` 보다 앞이다.
    var open = fresh;
    open.unattended = true;
    try testing.expectEqualStrings("claude --dangerously-skip-permissions -- \"$MARU_TASK_PROMPT\"", try restartLine(a, open));
    open.prompted = false;
    try testing.expectEqualStrings("claude --dangerously-skip-permissions", try restartLine(a, open));
    open.worked = true;
    open.provider = .codex;
    try testing.expectEqualStrings("codex resume --last --dangerously-bypass-approvals-and-sandbox", try restartLine(a, open));
    for ([_][2][]const u8{ .{ "/bin/tcsh", "claude -- $MARU_TASK_PROMPT:q" }, .{ "/opt/homebrew/bin/nu", "claude -- $env.MARU_TASK_PROMPT" } }) |row| {
        var other = fresh;
        other.shell = row[0];
        try testing.expectEqualStrings(row[1], try restartLine(a, other));
    }
    var r = fresh;
    r.prompted = false;
    try testing.expectEqualStrings("claude", try restartLine(a, r));
    r.worked = true;
    try testing.expectEqualStrings("claude --continue", try restartLine(a, r));
    r.session_id = "0f6c1a2e-1111";
    try testing.expectEqualStrings("claude --resume 0f6c1a2e-1111", try restartLine(a, r));
    r.provider = .codex;
    try testing.expectEqualStrings("codex resume 0f6c1a2e-1111", try restartLine(a, r));
    r.session_id = "";
    try testing.expectEqualStrings("codex resume --last", try restartLine(a, r));
    // 남과 함께 쓰는 폴더의 「마지막 대화」는 남의 것일 수 있다 — 고르게 한다.
    r.own_folder = false;
    try testing.expectEqualStrings("codex resume", try restartLine(a, r));
}
