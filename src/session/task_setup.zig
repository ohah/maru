//! 새 작업 폴더의 준비 — 무엇을 복사하고 처음에 무엇을 돌리나. 파일을 읽고 신뢰를 묻는 일은
//! `platform/macos/app_session/task_setup.zig` 가 하고, 여기서는 글을 읽어 스크립트에 넘길 값으로 바꾼다. 계약: docs/task-list.md 「폴더 준비」.
//!
//! 저장소가 정하는 길은 둘이다. `.worktreeinclude`(Claude Code 와 같은 파일 — `.gitignore` 문법으로 복사할 것을 적는다)와
//! `.maru/task.conf`(`copy =`·`run =` — maru 설정과 같은 `키 = 값`). 둘 다 없으면 git 이 무시하는 `.env` 들만 복사한다.
//!
//! 무늬는 우리가 견주지 않고 **git 에게 묻는다** — 줄마다 git attributes 한 줄로 바꿔 `git check-attr` 에 넘긴다. attributes 의 무늬는
//! `.gitignore` 와 같은 규칙(이름만 적으면 어느 깊이든, 뒤에 적은 줄이 이긴다)이라 흉내 낸 해석기를 두지 않아도 된다.
const std = @import("std");

pub const include_path = ".worktreeinclude";
pub const config_path = ".maru/task.conf";
/// 두 파일을 읽는 상한 — 값은 환경 변수로 새 터미널까지 간다(`agent_shell.Plan`).
pub const max_file_bytes = 64 << 10;
/// 저장소가 아무것도 정하지 않았을 때.
const default_copy = [_][]const u8{ ".env", ".env.*" };
const attribute = "maru-copy";

pub const Plan = struct {
    /// `git check-attr` 에 줄 글. 비면 복사할 것이 없다.
    attributes: []const u8 = "",
    /// 통째로 무시된 폴더 **안**을 가리키는 무늬의 고정된 앞부분(줄마다 하나) — git 은 그런 폴더를 이름만 내므로 따로 훑어야 한다.
    roots: []const u8 = "",
    /// 처음에 돌릴 명령들(줄마다 하나).
    commands: []const u8 = "",
    /// 저장소 밖을 가리켜 버린 무늬(쉼표로 이은 글).
    refused: []const u8 = "",
    /// `.maru/task.conf` 에서 못 읽은 첫 줄.
    unknown: []const u8 = "",
};

/// 두 파일의 내용(없으면 null) → 계획. 조각은 `a` 가 소유한다(호출자는 arena 를 준다).
pub fn plan(a: std.mem.Allocator, include: ?[]const u8, config: ?[]const u8) !Plan {
    var b: Builder = .{ .a = a };
    // 어느 파일이든 복사할 것을 말했으면 그 말만 따른다 — 빈 `.worktreeinclude` 나 `copy =` 는 「복사하지 않는다」다.
    var chosen = include != null;
    if (include) |text| {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| try b.pattern(line);
    }
    if (config) |text| {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            const at = std.mem.indexOfScalar(u8, line, '=') orelse {
                b.note(line);
                continue;
            };
            const key = std.mem.trimEnd(u8, line[0..at], " \t");
            const value = std.mem.trimStart(u8, line[at + 1 ..], " \t");
            if (std.mem.eql(u8, key, "copy")) {
                chosen = true;
                try b.pattern(value);
            } else if (std.mem.eql(u8, key, "run") and !hasControl(value)) {
                if (value.len > 0) try b.commands.print(a, "{s}\n", .{value});
            } else b.note(line);
        }
    }
    if (!chosen) for (default_copy) |line| try b.pattern(line);
    return .{ .attributes = b.attributes.items, .roots = b.roots.items, .commands = b.commands.items, .refused = b.refused.items, .unknown = b.unknown };
}

const Builder = struct {
    a: std.mem.Allocator,
    attributes: std.ArrayList(u8) = .empty,
    roots: std.ArrayList(u8) = .empty,
    commands: std.ArrayList(u8) = .empty,
    refused: std.ArrayList(u8) = .empty,
    unknown: []const u8 = "",

    fn note(self: *Builder, line: []const u8) void {
        if (self.unknown.len == 0 and !hasControl(line)) self.unknown = line;
    }

    /// `.gitignore` 문법의 한 줄.
    fn pattern(self: *Builder, raw: []const u8) !void {
        var text = std.mem.trimEnd(u8, raw, "\r");
        // 끝의 빈칸은 `\ ` 로 적었을 때만 이름의 일부다.
        while (text.len > 0 and text[text.len - 1] == ' ' and !(text.len > 1 and text[text.len - 2] == '\\')) text = text[0 .. text.len - 1];
        if (text.len == 0 or text[0] == '#') return;
        const negated = text[0] == '!';
        if (negated) text = text[1..];
        if (text.len == 0 or hasControl(text) or std.mem.startsWith(u8, text, "[attr]")) return;
        // 무늬는 저장소 안에서만 뜻이 있다. 밖을 가리킨 줄은 어차피 맞는 것이 없지만, 말없이 지나가면 복사된 줄 안다.
        var parts = std.mem.tokenizeScalar(u8, text, '/');
        while (parts.next()) |part| if (std.mem.eql(u8, part, "..") or (part.ptr == text.ptr and part[0] == '~')) {
            if (self.refused.items.len > 0) try self.refused.appendSlice(self.a, ", ");
            return self.refused.appendSlice(self.a, text);
        };
        // `폴더/**` 는 그 폴더 전부다 — 파일마다 하나씩이 아니라 폴더째 복사하게 한다.
        const anchored_dir = std.mem.endsWith(u8, text, "/**") and text.len > 3;
        if (anchored_dir) text = text[0 .. text.len - 3];
        const body = std.mem.trimEnd(u8, text, "/");
        if (body.len == 0) return;
        const anchored = anchored_dir or std.mem.indexOfScalar(u8, body, '/') != null;
        const lead: []const u8 = if (anchored and body[0] != '/' and !std.mem.startsWith(u8, body, "**/")) "/" else "";
        try self.attributeLine(&.{ lead, body, if (anchored_dir or body.len < text.len) "/" else "" }, negated);
        // 폴더에 맞으면 그 아래도 맞는다 — attributes 는 이것을 따로 적어야 한다.
        try self.attributeLine(&.{ if (anchored) lead else "**/", body, "/**" }, negated);
        if (anchored and !negated) try self.root(std.mem.trimStart(u8, body, "/"));
    }

    fn attributeLine(self: *Builder, parts: []const []const u8, negated: bool) !void {
        const out = &self.attributes;
        try out.append(self.a, '"'); // 따옴표로 묶어 빈칸이 든 이름도 한 무늬로 읽힌다
        for (parts) |part| for (part) |ch| {
            if (ch == '"' or ch == '\\') try out.append(self.a, '\\');
            try out.append(self.a, ch);
        };
        try out.print(self.a, "\" {s}" ++ attribute ++ "\n", .{if (negated) "-" else ""});
    }

    fn root(self: *Builder, body: []const u8) !void {
        const special = std.mem.indexOfAny(u8, body, "*?[\\") orelse body.len;
        const fixed = if (special == body.len) body else body[0 .. std.mem.lastIndexOfScalar(u8, body[0..special], '/') orelse return];
        try self.roots.print(self.a, "{s}\n", .{fixed});
    }
};

fn hasControl(text: []const u8) bool {
    for (text) |ch| if (ch < 0x20 or ch == 0x7f) return true;
    return false;
}

/// 새 폴더에서 도는 준비. 실행 스크립트(`task_launch.script`)가 따로 띄우는 `sh` 라 여기서 무엇이 틀려도 AI 는 뜬다.
/// **값은 모두 위치 인자다.** 하는 일:
///
/// - git 디렉터리(`.git/worktrees/<이름>`)에 `maru-task`(AI 이름과 제목)를 남긴다 — 「남은 폴더」가 무엇이었는지 알게 하려는 것이다. 폴더와
///   함께 지워진다.
/// - 복사: git 이 **무시하는 것 가운데** 무늬에 맞는 것만. 추적되는 파일은 이미 있고, 무시되지 않은 새 파일은 사용자의 하던 일이다.
///   통째로 무시된 폴더는 폴더째 복제한다(`cp -c` — APFS 에서는 자리를 쓰지 않는다). 권한 비트는 그대로 온다(`-p`).
/// - 밖으로 나가지 않는다: 부모 폴더에 심링크가 끼면 그만두고, 절대 경로나 저장소 밖을 가리키는 심링크는 복사하지 않는다(폴더 안에 든
///   것은 복사한 뒤 새 폴더에서 걷어낸다). 이미 있는 것은 덮지 않는다.
/// - 복사한 파일의 지문을 `maru-copied` 에 남긴다. 정리할 때 고친 것이 있는지 본다(`check_script`). 첫 명령이 고친 것은 사람이 고친 것이
///   아니므로 명령이 끝난 뒤에 다시 적는다.
/// - 명령은 하나씩 보이고 돌린다. 하나가 실패하면(⌃C 포함) 거기서 멈춘다. 주 저장소의 자리는 `MARU_TASK_REPO` 로 알려 준다.
///
/// 이름에 줄바꿈 같은 제어 문자가 든 파일은 복사하지 않는다 — 줄마다 하나로 적는 목록이 깨지고 터미널에 그대로 찍힌다.
/// 지우는 자리는 `:?` 로 적는다 — 변수가 비면 지우지 않고 멈춘다.
pub const script =
    \\repo=$1 dir=$2 provider=$3 title=$4 attributes=$5 roots=$6 commands=$7 note=$8 copying=$9
    \\shift 9
    \\outside=$1 failed=$2
    \\trap : INT
    \\set -f
    \\was=${LC_ALL-}
    \\export LC_ALL=C
    \\nl='
    \\'
    \\say() { printf '\033[2m%s\033[0m\n' "$1"; }
    \\in_repo() { git -C "$repo" -c core.fsmonitor=false "$@"; }
    \\candidates() {
    \\  in_repo ls-files -z -o -i --exclude-standard --directory
    \\  IFS=$nl
    \\  for root in $roots; do
    \\    if [ -d "$repo/$root" ] && in_repo check-ignore -q -- "./$root" && [ -z "$(in_repo ls-files -- ":(top,literal)$root" | head -1)" ]; then
    \\      printf '%s/\0' "$root"
    \\    else
    \\      in_repo ls-files -z -o -i --exclude-standard -- ":(top,literal)$root"
    \\    fi
    \\  done
    \\}
    \\leaving() {
    \\  find "$1/$2" -type l -exec stat -f '%N%t%Y' {} + | base=$1 awk 'BEGIN { FS = "\t"; skip = length(ENVIRON["base"]) + 2 }
    \\    { path = substr($1, skip); bad = NF != 2 || $2 ~ /^\//; depth = split(path, at, "/") - 1; n = split($2, to, "/")
    \\      for (i = 1; i <= n; i++) if (to[i] == "..") { if (--depth < 0) bad = 1 } else if (to[i] != "" && to[i] != ".") depth++
    \\      if (bad) print path }'
    \\}
    \\refuse() { refused=$refused${refused:+, }$1; }
    \\bring() {
    \\  path=${1%/} at= rest=${1%/}
    \\  case $path in *[[:cntrl:]]*) return ;; esac
    \\  while [ "$rest" != "${rest#*/}" ]; do
    \\    at=$at${rest%%/*} rest=${rest#*/}
    \\    if [ -L "$repo/$at" ] || [ -L "$dir/$at" ]; then refuse "$path"; return; fi
    \\    [ -d "$dir/$at" ] || mkdir -m "$(stat -f %Lp "$repo/$at")" "$dir/$at" || return
    \\    at=$at/
    \\  done
    \\  if [ -e "$dir/$path" ] || [ -L "$dir/$path" ]; then return; fi
    \\  if [ -L "$repo/$path" ] && [ -n "$(leaving "$repo" "$path")" ]; then refuse "$path"; return; fi
    \\  if [ -n "$any" ]; then printf ', %s' "$path"; else printf '%s %s' "$copying" "$path"; any=1; fi
    \\  cp -cpPR "$repo/$path" "$dir/$path" || return
    \\  if [ -L "$dir/$path" ]; then return; fi
    \\  if [ -f "$dir/$path" ]; then printf '%s\n' "$path" >&3; return; fi
    \\  IFS=$nl
    \\  for link in $(leaving "$dir" "$path"); do
    \\    if [ -L "$dir/$link" ]; then rm -f "${dir:?}/${link:?}"; refuse "$link"; fi
    \\  done
    \\}
    \\record() {
    \\  while IFS= read -r path; do
    \\    [ ! -f "$dir/$path" ] || printf '%s\t%s\n' "$(cksum < "$dir/$path")" "$path"
    \\  done < "$meta/maru-copying" > "$meta/maru-copied"
    \\}
    \\meta=$(git -C "$dir" rev-parse --absolute-git-dir) || exit 0
    \\printf '%s\n%s\n' "$provider" "$title" > "$meta/maru-task"
    \\[ -z "$note" ] || say "$note"
    \\if [ -n "$attributes" ]; then
    \\  printf '%s' "$attributes" > "$meta/maru-attributes"
    \\  candidates 2>/dev/null | git -C "$repo" -c core.attributesFile="$meta/maru-attributes" check-attr -z --stdin maru-copy | tr '\n\000' '\001\n' | {
    \\    any= refused=
    \\    while IFS= read -r path && IFS= read -r name && IFS= read -r value; do
    \\      [ "$value" != set ] || bring "$path"
    \\    done
    \\    [ -z "$any" ] || printf '\n'
    \\    [ -z "$refused" ] || say "$outside $refused"
    \\  } 3> "$meta/maru-copying"
    \\  record
    \\fi
    \\[ -n "$commands" ] || exit 0
    \\IFS=$nl
    \\for line in $commands; do
    \\  say "\$ $line"
    \\  (if [ -n "$was" ]; then LC_ALL=$was; else unset LC_ALL; fi; cd "$dir" && MARU_TASK_REPO=$repo exec /bin/sh -c "$line") || { printf '%s (%s)\n' "$failed" "$?" >&2; break; }
    \\done
    \\[ -z "$attributes" ] || record
;

/// 정리하기 전에 도는 확인: 복사해 준 파일 가운데 **여기서 고쳐 이 폴더에만 있는 것**을 줄마다 하나씩 낸다. git 은 무시된 파일을 말없이
/// 지우므로 우리가 먼저 본다. 복사한 뒤 손대지 않았거나 원본과 같으면 잃을 것이 없다. 인자: 주 저장소 · 작업 폴더 · 그 git 디렉터리.
pub const check_script =
    \\repo=$1 dir=$2 meta=$3
    \\[ -f "$meta/maru-copied" ] || exit 0
    \\while IFS=$(printf '\t') read -r sum path; do
    \\  if [ -f "$dir/$path" ] && [ "$(cksum < "$dir/$path")" != "$sum" ]; then
    \\    cmp -s "$repo/$path" "$dir/$path" || printf '%s\n' "$path"
    \\  fi
    \\done < "$meta/maru-copied"
;
/// 복사한 파일의 지문 목록이 놓이는 이름(git 디렉터리 안). 없으면 확인할 것도 없다.
pub const copied_name = "maru-copied";

const testing = std.testing;

test "task setup 기본값: 두 파일이 없으면 무시된 .env 들만, 하나라도 정했으면 그것만" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const defaults = "\".env\" maru-copy\n\"**/.env/**\" maru-copy\n\".env.*\" maru-copy\n\"**/.env.*/**\" maru-copy\n";
    try testing.expectEqualStrings(defaults, (try plan(a, null, null)).attributes);
    // 명령만 적은 저장소도 `.env` 는 그대로 받는다.
    const run_only = try plan(a, null, "# 준비\nrun = bun install\r\n\nrun=make  gen \n");
    try testing.expectEqualStrings(defaults, run_only.attributes);
    try testing.expectEqualStrings("bun install\nmake  gen\n", run_only.commands);
    for ([_]Plan{ try plan(a, "", null), try plan(a, "# 없음\n", null), try plan(a, null, "copy =\n") }) |none|
        try testing.expectEqualStrings("", none.attributes);
}

test "task setup 무늬: 이름은 어느 깊이든, 자리는 뿌리에서, 빼기와 따옴표" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { in: []const u8, out: []const u8, roots: []const u8 = "" }{
        .{ .in = "node_modules/", .out = "\"node_modules/\" maru-copy\n\"**/node_modules/**\" maru-copy\n" },
        .{ .in = "config/secrets.json", .out = "\"/config/secrets.json\" maru-copy\n\"/config/secrets.json/**\" maru-copy\n", .roots = "config/secrets.json\n" },
        .{ .in = "vendor/**/a?.json", .out = "\"/vendor/**/a?.json\" maru-copy\n\"/vendor/**/a?.json/**\" maru-copy\n", .roots = "vendor\n" },
        .{ .in = "/.env", .out = "\"/.env\" maru-copy\n\"/.env/**\" maru-copy\n", .roots = ".env\n" },
        .{ .in = "**/x/*.key", .out = "\"**/x/*.key\" maru-copy\n\"**/x/*.key/**\" maru-copy\n" },
        .{ .in = "node_modules/**", .out = "\"/node_modules/\" maru-copy\n\"/node_modules/**\" maru-copy\n", .roots = "node_modules\n" },
        .{ .in = "!.env.test  ", .out = "\".env.test\" -maru-copy\n\"**/.env.test/**\" -maru-copy\n" },
        .{ .in = "my \"a\"\\ ", .out = "\"my \\\"a\\\"\\\\ \" maru-copy\n\"**/my \\\"a\\\"\\\\ /**\" maru-copy\n" },
        .{ .in = "[attr]x", .out = "" },
        .{ .in = "/", .out = "" },
    };
    for (cases) |case| {
        errdefer std.debug.print("pattern {s}\n", .{case.in});
        const got = try plan(a, case.in, null);
        try testing.expectEqualStrings(case.out, got.attributes);
        try testing.expectEqualStrings(case.roots, got.roots);
        try testing.expectEqualStrings("", got.refused);
    }
    // 저장소 밖을 가리킨 줄은 버리고 말한다. 못 읽은 줄도 처음 하나를 말한다.
    const bad = try plan(a, "../secrets/.env\n.env\n", "copy = a/../../b\ncopy = ~/key\nname = x\nrun = printf '\x1b[2J'\n");
    try testing.expectEqualStrings("\".env\" maru-copy\n\"**/.env/**\" maru-copy\n", bad.attributes);
    try testing.expectEqualStrings("../secrets/.env, a/../../b, ~/key", bad.refused);
    try testing.expectEqualStrings("name = x", bad.unknown);
    try testing.expectEqualStrings("", bad.commands);
}
