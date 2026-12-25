//! 「남은 폴더」의 순수 부분 — 닫혔는데 지우지 못한 작업 폴더(`<저장소>.tasks/<이름>`)를 훑는 스크립트와 그 답을 읽는 규칙. 언제 훑고 어떻게
//! 보이나는 `platform/macos/app_session/task_leftover.zig` 가 정한다. 계약: docs/task-list.md 「남은 폴더」.
const std = @import("std");
const agent_role = @import("../agent_role.zig");

/// 작업 스레드에서 도는 훑기. 위치 인자: 고친 복사본을 찾는 스크립트(`task_setup.check_script`) · 건너뛸 폴더들(쓰는 중 — 줄마다 하나) ·
/// 저장소들. 폴더마다 한 줄: `<폴더>\t<바뀐 파일 수>\t<AI>\t<제목>`.
///
/// `git worktree list` 가 아니라 폴더를 본다 — 사용자가 다른 데 만든 worktree 는 maru 의 작업이 아니다. 자리와 `.git` 이 그 저장소를 가리키는지가
/// 함께 맞아야 한다(앱의 `isTaskFolder` 와 같은 뜻). 읽기만 하므로 훅·감시 프로그램·index 다시 쓰기를 끈다.
pub const script =
    \\check=$1 skip=$2
    \\shift 2
    \\nl='
    \\'
    \\for repo; do
    \\  for dir in "$repo.tasks"/*; do
    \\    [ -f "$dir/.git" ] && [ ! -L "$dir" ] || continue
    \\    case $nl$skip$nl in *"$nl$dir$nl"*) continue ;; esac
    \\    case $dir in *[[:cntrl:]]*) continue ;; esac
    \\    meta=$(git -C "$dir" rev-parse --absolute-git-dir 2>/dev/null) || continue
    \\    [ "${meta%/*}" -ef "$repo/.git/worktrees" ] || continue
    \\    changed=$(git -C "$dir" --no-optional-locks -c core.fsmonitor=false -c core.hooksPath=/dev/null status --porcelain 2>/dev/null | wc -l)
    \\    edited=$(/bin/sh -c "$check" maru-check "$repo" "$dir" "$meta" 2>/dev/null | wc -l)
    \\    provider= title=
    \\    [ ! -f "$meta/maru-task" ] || { read -r provider; read -r title; } < "$meta/maru-task"
    \\    printf '%s\t%s\t%s\t%s\n' "$dir" "$((changed + edited))" "$provider" "$title"
    \\  done
    \\done
;

pub const Found = struct { folder: []const u8, changes: u32, provider: agent_role.Provider, title: []const u8 };

/// 훑은 답의 한 줄(빌린 조각). 모양이 아니면 null. AI 를 모르면(이 기록이 생기기 전의 폴더) Claude 로 본다.
pub fn parseLine(line: []const u8) ?Found {
    var parts = std.mem.splitScalar(u8, line, '\t');
    const folder = parts.next() orelse return null;
    const changes = std.fmt.parseInt(u32, parts.next() orelse return null, 10) catch return null;
    const provider = parts.next() orelse return null;
    if (folder.len == 0 or folder[0] != '/') return null;
    return .{ .folder = folder, .changes = changes, .provider = std.meta.stringToEnum(agent_role.Provider, provider) orelse .claude, .title = parts.rest() };
}

test "task leftover 줄: 폴더·수·AI·제목, 모르는 AI 와 깨진 줄" {
    const testing = std.testing;
    const got = parseLine("/w/my repo.tasks/fix-2\t3\tcodex\t로그인 고치기").?;
    try testing.expectEqualDeep(Found{ .folder = "/w/my repo.tasks/fix-2", .changes = 3, .provider = .codex, .title = "로그인 고치기" }, got);
    const old = parseLine("/w/r.tasks/x\t0\t\t").?;
    try testing.expectEqualDeep(Found{ .folder = "/w/r.tasks/x", .changes = 0, .provider = .claude, .title = "" }, old);
    for ([_][]const u8{ "", "/w/r.tasks/x", "/w/r.tasks/x\tmany\tclaude\t", "relative\t1\tclaude\t", "/w\t1" }) |line| try testing.expect(parseLine(line) == null);
}
