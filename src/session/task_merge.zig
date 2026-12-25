//! 작업의 결과 보기와 합치기 — git 과 gh 를 부르는 고정 스크립트들과 그 답을 읽는 규칙(순수 — IO 없음).
//! 돌리고 화면에 잇는 일은 `platform/macos/app_session/task_merge.zig` 가 한다. 계약: docs/task-list.md 「결과와 합치기」.
//!
//! **일을 잃지 않는다.** `--force`·`-D`·`reset --hard`·`checkout -f`·`stash`·`--no-verify` 를 쓰지 않는다. 경로·브랜치·제목은
//! 모두 위치 인자다 — 셸 글에 끼우지 않는다. `tools/test-task-merge.sh` 가 진짜 git 으로 끝까지 돌린다.
const std = @import("std");
const git_status = @import("git_status.zig");

/// 갈라진 자리(merge-base)부터 **저장 안 한 변경과 새 파일까지** 무엇이 바뀌었나. 인자: 주 저장소, 작업 폴더, git 과 그 앞 옵션들.
///
/// 저장소에는 아무것도 쓰지 않는다: 새 파일은 임시 index 사본에만 올려(`add -N` — 내용은 담지 않는다) 센다. 진짜 index 를 안 잡으므로
/// 같은 폴더에서 도는 AI 의 git 과 부딪치지 않는다. 출력은 `이름 값` 줄들, 빈 줄, `--raw --numstat`(`parse`).
///
/// **스쿼시·리베이스로 합쳐진 것은 갈라진 자리가 그대로**라 파일 줄만 보면 아직 합칠 것처럼 보인다. 그래서 저장 안 한 것이 없을 때 `inside` 가 내용으로
/// 본다: 바뀐 파일이 지금 주 브랜치와 똑같거나, 이 작업의 변경 전체(스쿼시) 또는 커밋 하나하나(리베이스)와 **같은 변경을 한 커밋**이 갈라진 뒤 주
/// 브랜치에 있다. 줄 번호는 달라도 되고 빈칸은 같아야 한다(`patch-id --verbatim`). 그림은 `patch-id` 가 내용을 안 보므로 똑같은지만 본다. 모르면
/// 아니라고 한다. 저장소 설정이 시키는 프로그램을 안 돌리게 저수준 명령만 쓴다 — `merge-tree` 는 병합 프로그램을 부른다.
pub const survey_script =
    \\repo=$1 dir=$2
    \\shift 2
    \\cd "$dir" || exit 3
    \\tip=$("$@" -C "$repo" rev-parse -q --verify 'HEAD^{commit}') || exit 3
    \\fork=$("$@" merge-base HEAD "$tip") || exit 3
    \\head=$("$@" rev-parse -q --verify 'HEAD^{commit}') || exit 3
    \\branch=$("$@" symbolic-ref --short -q HEAD)
    \\loose=$("$@" status --porcelain --untracked-files=all | wc -l)
    \\touched() { "$@" diff-tree -r --name-only --no-renames -z "$fork" "$head"; }
    \\ids() { "$@" patch-id --verbatim 2>/dev/null | cut -d ' ' -f 1; }
    \\inside() {
    \\  touched "$@" | xargs -0 "$@" --literal-pathspecs diff-tree -r --quiet "$tip" "$head" -- && return 0
    \\  ! "$@" diff-tree -r --numstat --no-renames "$fork" "$head" | grep -q '^-' || return 1
    \\  there=$(touched "$@" | xargs -0 "$@" --literal-pathspecs rev-list --no-merges "$fork..$tip" -- |
    \\    "$@" diff-tree --stdin -r -p --no-renames --no-ext-diff --no-textconv | ids "$@")
    \\  whole=$("$@" diff-tree -r -p --no-renames --no-ext-diff --no-textconv "$fork" "$head" | ids "$@")
    \\  [ -n "$there" ] && [ -n "$whole" ] || return 1
    \\  case $there in *"$whole"*) return 0 ;; esac
    \\  each=$("$@" rev-list --no-merges "$fork..$head" | "$@" diff-tree --stdin -r -p --no-renames --no-ext-diff --no-textconv | ids "$@")
    \\  [ -n "$each" ] || return 1
    \\  for id in $each; do case $there in *"$id"*) ;; *) return 1 ;; esac; done
    \\}
    \\printf 'base %s\n' "$("$@" -C "$repo" symbolic-ref --short -q HEAD)"
    \\printf 'branch %s\n' "$branch"
    \\printf 'fork %s\n' "$fork"
    \\printf 'head %s\n' "$head"
    \\printf 'loose %d\n' "$loose"
    \\[ -z "$branch" ] || printf 'pushed %s\n' "$("$@" config "branch.$branch.remote")"
    \\[ "$head" = "$fork" ] || [ "$loose" -gt 0 ] || ! inside "$@" || printf 'inside 1\n'
    \\printf 'remote %s\n\n' "$("$@" remote | head -n 1)"
    \\tmp=$(mktemp -d "${TMPDIR:-/tmp}/maru-task.XXXXXX") || exit 3
    \\trap 'rm -f "$tmp/index" "$tmp/index.lock"; rmdir "$tmp"' EXIT
    \\cp "$("$@" rev-parse --git-path index)" "$tmp/index" || exit 3
    \\GIT_INDEX_FILE=$tmp/index; export GIT_INDEX_FILE
    \\"$@" add -N . 2>/dev/null
    \\"$@" diff --raw --numstat --find-renames --no-ext-diff --no-textconv --no-color "$fork" --
;

/// 합치기(`merge`)와 PR 만들기(`pr`). 인자: 어느 쪽, 주 저장소, 작업 폴더, 기준 브랜치, 작업 브랜치, 커밋해도 되나(빈 글이면 안 된다),
/// 제목, git, gh. 첫 줄이 `Verdict` 이름이고 그 뒤 줄들은 곁들일 글(충돌한 파일·PR 주소)이다. git 과 훅의 말은 stderr 로 간다.
///
/// - 화면이 본 것과 지금이 다르면(브랜치가 바뀌었다 · 저장 안 한 변경이 새로 생겼다) 아무것도 하지 않고 멈춘다.
/// - 하던 merge·rebase 가 남아 있으면 손대지 않는다. 작업 폴더에서는 `add -A` 가 안 푼 충돌을 푼 것으로 만들고, 주 저장소에서는 아래
///   `merge --abort` 가 **사용자의** 합치기를 지운다.
/// - 주 저장소는 추적하는 파일에 변경이 하나도 없을 때만 합친다. 그래야 `merge --abort` 가 정확히 원래대로 돌려놓는다(git 의 약속).
///   추적 안 하는 파일은 git 이 덮어쓰기를 거절한다.
/// - `--commit --no-squash`: `branch.<이름>.mergeOptions` 가 커밋을 미루게 해 두었으면 합쳐진 척만 하고 끝난다.
pub const finish_script =
    \\mode=$1 repo=$2 dir=$3 base=$4 branch=$5 commit=$6 title=$7 git=$8 gh=$9
    \\say() { printf '%s\n' "$@"; exit 0; }
    \\on() { [ "$("$git" -C "$1" symbolic-ref --short -q HEAD)" = "$2" ]; }
    \\edited() {
    \\  seen=$("$git" -C "$1" status --porcelain --untracked-files="$2") || say broken
    \\  [ -n "$seen" ]
    \\}
    \\busy() {
    \\  at=$("$git" -C "$1" rev-parse --absolute-git-dir) || say broken
    \\  for name in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG rebase-merge rebase-apply; do
    \\    [ ! -e "$at/$name" ] || return 0
    \\  done
    \\  return 1
    \\}
    \\on "$dir" "$branch" || say task_moved
    \\! busy "$dir" || say task_busy
    \\if [ "$mode" = merge ]; then
    \\  on "$repo" "$base" || say base_moved
    \\  ! busy "$repo" || say base_busy
    \\  ! edited "$repo" no || say base_edited
    \\else
    \\  cd "$dir" || say broken
    \\  url=$("$gh" pr list --head "$branch" --state open --json url --jq '.[0].url')
    \\  case $? in 0) ;; 4) say pr_login ;; *) say pr_unready ;; esac
    \\fi
    \\if edited "$dir" all; then
    \\  [ -n "$commit" ] || say task_edited
    \\  "$git" -C "$dir" add -A >&2 && "$git" -C "$dir" commit -q -m "$title" >&2 || say commit_failed
    \\fi
    \\if [ "$mode" = merge ]; then
    \\  before=$("$git" -C "$repo" rev-parse HEAD) || say broken
    \\  if "$git" -C "$repo" merge --no-edit --commit --no-squash "$branch" >&2; then
    \\    [ "$("$git" -C "$repo" rev-parse HEAD)" = "$before" ] && say already
    \\    say merged
    \\  fi
    \\  files=$("$git" -C "$repo" diff --name-only --diff-filter=U)
    \\  ! busy "$repo" || "$git" -C "$repo" merge --abort >&2 || say stuck
    \\  [ "$("$git" -C "$repo" rev-parse HEAD)" = "$before" ] && ! edited "$repo" no || say stuck
    \\  [ -z "$files" ] || say conflict "$files"
    \\  say merge_failed
    \\fi
    \\remote=$("$git" -C "$repo" config "branch.$base.remote")
    \\[ -n "$remote" ] && [ "$remote" != . ] || remote=$("$git" -C "$repo" remote | head -n 1)
    \\into=$("$git" -C "$repo" config "branch.$base.merge")
    \\into=${into#refs/heads/}
    \\"$git" -C "$dir" push -u "$remote" "refs/heads/$branch:refs/heads/$branch" >&2 || say push_failed
    \\verdict=pr_updated
    \\[ -n "$url" ] || verdict=pr_made
    \\[ -n "$url" ] || url=$("$gh" pr create --fill --head "$branch" --base "${into:-$base}" --title "$title") || {
    \\  verdict=pr_updated
    \\  url=$("$gh" pr list --head "$branch" --state open --json url --jq '.[0].url' 2>/dev/null)
    \\  [ -n "$url" ] || say pr_failed
    \\}
    \\"$gh" pr view "$branch" --web >&2 || :
    \\say "$verdict" "$url"
;

/// 이 작업의 PR 이 GitHub 에서 합쳐졌나 — 주 브랜치를 아직 받지 않았어도 안다. 인자: 작업 폴더, 작업 브랜치, 지금 커밋, gh. 읽기만 한다.
///
/// **지금 커밋이 그 PR 에 들어 있을 때만** `merged` 다. 스쿼시·리베이스해도 PR 은 원래 커밋들을 기억한다. 올린 뒤 더 한 일이 있거나 같은 이름의 다른
/// PR 이면 아니다. 물어보지 못했으면(로그인·네트워크) 0 이 아닌 값으로 끝난다.
pub const pr_script =
    \\dir=$1 branch=$2 head=$3 gh=$4
    \\cd "$dir" || exit 3
    \\seen=$("$gh" pr list --head "$branch" --state merged --limit 5 --json commits --jq '.[].commits[].oid') || exit 4
    \\case $seen in *"$head"*) echo merged ;; esac
;

/// `survey_script` 의 답. 글은 받은 출력을 빌린다.
pub const Survey = struct {
    /// 주 저장소가 선 브랜치 — 합칠 곳. 브랜치 위가 아니면 빈 글.
    base: []const u8 = "",
    /// 작업 폴더가 선 브랜치. AI 가 `task/<이름>` 이 아닌 것으로 갈아탔으면 그것이다.
    branch: []const u8 = "",
    /// 갈라진 커밋.
    fork: []const u8 = "",
    /// 작업 쪽의 지금 커밋.
    head: []const u8 = "",
    /// 아직 커밋하지 않은 파일 수.
    loose: u32 = 0,
    /// 이 브랜치를 올린 적이 있나 — PR 이 있을 수 있는 것은 이때뿐이다.
    pushed: bool = false,
    /// 갈라진 뒤 한 일이 주 저장소에 이미 다 들어 있다(스쿼시·리베이스로 합쳐진 것을 받았다).
    inside: bool = false,
    /// 원격이 있나(이름은 첫 번째 것).
    remote: []const u8 = "",
    /// `git_status.iterateCommitFiles` 가 읽는 파일 줄들.
    files_text: []const u8 = "",
    files: u32 = 0,
    added: u64 = 0,
    removed: u64 = 0,

    pub fn iterate(self: Survey) git_status.CommitFileIterator {
        return git_status.iterateCommitFiles(self.files_text);
    }
};

pub fn parse(output: []const u8) ?Survey {
    const split = std.mem.indexOf(u8, output, "\n\n") orelse return null;
    var survey: Survey = .{ .files_text = output[split + 2 ..] };
    var lines = std.mem.splitScalar(u8, output[0..split], '\n');
    while (lines.next()) |line| {
        const at = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const name = line[0..at];
        const value = line[at + 1 ..];
        if (std.mem.eql(u8, name, "loose")) {
            survey.loose = std.fmt.parseInt(u32, value, 10) catch return null;
        } else if (std.mem.eql(u8, name, "base")) {
            survey.base = value;
        } else if (std.mem.eql(u8, name, "branch")) {
            survey.branch = value;
        } else if (std.mem.eql(u8, name, "fork")) {
            survey.fork = value;
        } else if (std.mem.eql(u8, name, "head")) {
            survey.head = value;
        } else if (std.mem.eql(u8, name, "pushed")) {
            survey.pushed = value.len > 0 and !std.mem.eql(u8, value, ".");
        } else if (std.mem.eql(u8, name, "inside")) {
            survey.inside = true;
        } else if (std.mem.eql(u8, name, "remote")) {
            survey.remote = value;
        }
    }
    if (survey.fork.len == 0) return null;
    var it = survey.iterate();
    while (it.next()) |file| {
        survey.files += 1;
        survey.added += file.added;
        survey.removed += file.removed;
    }
    return survey;
}

/// `+40 −12`. 만이 넘으면 `+12k` — 사이드바는 좁다.
pub fn delta(buf: []u8, sign: []const u8, n: u64) []const u8 {
    return (if (n < 10_000) std.fmt.bufPrint(buf, "{s}{d}", .{ sign, n }) else std.fmt.bufPrint(buf, "{s}{d}k", .{ sign, n / 1000 })) catch "";
}

/// 「합치기」 목록에 낼 일들.
pub const Choice = enum { merge, pull_request, tidy };
pub fn choices(survey: Survey, has_gh: bool, ai_ready: bool, buf: *[3]Choice) []const Choice {
    var n: usize = 0;
    if (survey.base.len == 0) return buf[0..0]; // 주 저장소가 브랜치 위에 없다 — 어디에 합칠지 모른다
    // 작업 쪽이 브랜치 위에 없으면(하던 리베이스 등) AI 에게 맡기는 길만 남는다.
    const named = survey.branch.len > 0;
    for ([_]Choice{ .merge, .pull_request, .tidy }, [_]bool{ named, named and has_gh and survey.remote.len > 0, ai_ready }) |choice, shown| if (shown) {
        buf[n] = choice;
        n += 1;
    };
    return buf[0..n];
}

/// `finish_script` 가 첫 줄에 내는 말.
pub const Verdict = enum {
    merged,
    /// 이미 모두 들어 있었다.
    already,
    pr_made,
    /// 열린 PR 이 이미 있어 올리기만 했다.
    pr_updated,
    /// 같은 곳을 고쳐 되돌렸다. 곁들인 글 = 충돌한 파일들.
    conflict,
    /// 충돌이 아닌 까닭으로 거절돼 되돌렸다(훅·서명·`merge.ff=only`·덮어쓸 새 파일).
    merge_failed,
    base_edited,
    base_busy,
    base_moved,
    task_edited,
    task_busy,
    task_moved,
    commit_failed,
    push_failed,
    /// `gh` 에 로그인하지 않았다 — 커밋하거나 올리기 전에 멈췄다.
    pr_login,
    /// GitHub 에 물어보지 못했다 — 역시 아무것도 하지 않았다.
    pr_unready,
    pr_failed,
    /// 되돌리지 못했다 — 사람이 봐야 한다.
    stuck,
    /// git 이 답하지 못했다.
    broken,

    /// 이제 주 저장소에 다 들어 있나 — 그러면 작업을 치운다.
    pub fn landed(self: Verdict) bool {
        return self == .merged or self == .already;
    }
};
pub const Finish = struct { verdict: Verdict, extra: []const u8 = "" };

pub fn readFinish(output: []const u8) Finish {
    const end = std.mem.indexOfScalar(u8, output, '\n') orelse output.len;
    const verdict = std.meta.stringToEnum(Verdict, output[0..end]) orelse return .{ .verdict = .broken };
    return .{ .verdict = verdict, .extra = std.mem.trim(u8, output[end..], "\n") };
}

/// 실패했을 때 보일 한 줄. git 은 `fatal:`·`error:` 로 까닭을 말하고(콜론으로 끝나면 다음 줄이 그 대상이다), 훅은 마지막에 말한다.
pub fn reason(text: []const u8, buf: []u8) []const u8 {
    var last: []const u8 = "";
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        if (line.len == 0) continue;
        last = line;
        if (!std.mem.startsWith(u8, line, "fatal: ") and !std.mem.startsWith(u8, line, "error: ")) continue;
        if (!std.mem.endsWith(u8, line, ":")) return line;
        const next = std.mem.trim(u8, lines.next() orelse return line, " \t");
        return std.fmt.bufPrint(buf, "{s} {s}", .{ line, next }) catch line;
    }
    return last;
}

const testing = std.testing;

test "task merge: 살핀 답을 읽는다 — 이름표와 파일 줄, 합계" {
    const got = parse("base main\nbranch task/fix\nfork 0123abc\nhead 4567def\nloose 2\npushed origin\nremote origin\n\n" ++
        ":100644 100644 aaa 000 M\ta.txt\n:000000 100644 000 000 A\tb c.png\n3\t1\ta.txt\n-\t-\tb c.png\n").?;
    try testing.expectEqualStrings("main", got.base);
    try testing.expectEqualStrings("task/fix", got.branch);
    try testing.expectEqualStrings("0123abc", got.fork);
    try testing.expectEqualStrings("origin", got.remote);
    try testing.expectEqualStrings("4567def", got.head);
    try testing.expect(got.pushed and !got.inside);
    const done = parse("base main\nbranch task/fix\nfork 0123abc\nhead 4567def\nloose 0\npushed \ninside 1\nremote \n\n").?;
    try testing.expect(!done.pushed and done.inside);
    try testing.expectEqual(@as(u32, 2), got.loose);
    try testing.expectEqual(@as(u32, 2), got.files);
    try testing.expectEqual([2]u64{ 3, 1 }, [2]u64{ got.added, got.removed });
    // 바뀐 것이 없어도 답은 답이다. 갈라진 자리가 없으면 답이 아니다.
    try testing.expectEqual(@as(u32, 0), parse("base \nbranch \nfork 0123abc\nloose 0\nremote \n\n").?.files);
    for ([_][]const u8{ "", "base main\n", "base main\nloose 0\n\n", "fork abc\nloose x\n\n" }) |bad| try testing.expect(parse(bad) == null);
}

test "task merge: 고를 일 — 브랜치·원격·gh·AI 가 있을 때만" {
    var buf: [3]Choice = undefined;
    const full: Survey = .{ .base = "main", .branch = "task/fix", .remote = "origin" };
    try testing.expectEqualSlices(Choice, &.{ .merge, .pull_request, .tidy }, choices(full, true, true, &buf));
    try testing.expectEqualSlices(Choice, &.{.merge}, choices(full, false, false, &buf));
    var other = full;
    other.remote = "";
    try testing.expectEqualSlices(Choice, &.{ .merge, .tidy }, choices(other, true, true, &buf));
    other = full;
    other.branch = "";
    try testing.expectEqualSlices(Choice, &.{.tidy}, choices(other, true, true, &buf));
    other = full;
    other.base = "";
    try testing.expectEqual(@as(usize, 0), choices(other, true, true, &buf).len);
}

test "task merge: 스크립트가 내는 말은 모두 아는 말이고, 모르는 답은 실패다" {
    // 스크립트의 `say <말>` 과 `verdict=<말>` 이 여기 이름과 어긋나면 성공한 합치기가 실패로 보인다.
    var seen: usize = 0;
    for ([_][]const u8{ "say ", "verdict=" }) |mark| {
        var rest: []const u8 = finish_script;
        while (std.mem.indexOf(u8, rest, mark)) |at| {
            rest = rest[at + mark.len ..];
            const word = rest[0 .. std.mem.indexOfAny(u8, rest, " \n") orelse rest.len];
            if (word[0] == '"') continue;
            errdefer std.debug.print("unknown word: {s}\n", .{word});
            try testing.expect(std.meta.stringToEnum(Verdict, word) != null);
            seen += 1;
        }
    }
    try testing.expect(seen >= std.enums.values(Verdict).len);
    for ([_][]const u8{ "--force", " -D", "reset", "checkout", "stash", "--no-verify", "--no-gpg-sign" }) |banned|
        try testing.expect(std.mem.indexOf(u8, finish_script ++ survey_script ++ pr_script, banned) == null);
    const conflict = readFinish("conflict\na.txt\nb.txt\n");
    try testing.expectEqual(Verdict.conflict, conflict.verdict);
    try testing.expectEqualStrings("a.txt\nb.txt", conflict.extra);
    try testing.expect(readFinish("merged\n").verdict.landed() and readFinish("already\n").verdict.landed() and !conflict.verdict.landed());
    for ([_][]const u8{ "", "hello\n" }) |bad| try testing.expectEqual(Verdict.broken, readFinish(bad).verdict);
}

test "task merge: 짧은 글 — 수와 실패한 까닭" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("+0", delta(&buf, "+", 0));
    try testing.expectEqualStrings("−9999", delta(&buf, "−", 9999));
    try testing.expectEqualStrings("+12k", delta(&buf, "+", 12_345));
    try testing.expectEqualStrings("fatal: x", reason("hint: a\nfatal: x \nhint: b\n\n", &buf));
    try testing.expectEqualStrings("error: overwritten by merge: note.txt", reason("error: overwritten by merge:\n\tnote.txt\nPlease move\nAborting\n", &buf));
    try testing.expectEqualStrings("hook said no", reason("running\nhook said no\n", &buf));
    try testing.expectEqualStrings("", reason(" \n", &buf));
}
