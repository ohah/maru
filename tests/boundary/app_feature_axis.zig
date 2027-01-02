// **응용 계층(`src/app/feature`·`src/app/port`)이 바깥을 모른다**는 계약을 강제한다
// (docs/layering-and-portability.md §2.1 — 규칙의 단일 출처. 전환 순서는 docs/plans/hexagonal-architecture.md).
//
// **왜 필요한가.** 기능이 `*AppSession` 하나를 함께 쓰던 것이 유지보수를 어렵게 한 원인이고, 그것을 끊은 결과는
// 지키는 장치가 없으면 되돌아간다. 함수만 파일로 옮겼던 앞선 분해는 6주 만에 걷어낸 양의 두 배가 다시 붙었다.
//
// **폴더를 직접 훑는다.** 등록 목록이 없어 새 파일이 자동으로 규칙을 받는다(`ssh_sans_io`·`editor_ops_sans_io` 와 같은 이유).
// `src/app` 바로 아래 파일은 공통 런타임이라 대상이 아니고, 그 아래 폴더는 `feature`·`port` 둘만 받는다 — 폴더 이름을
// 잘못 적으면 「검사할 파일이 없어 통과」가 아니라 실패가 된다.
//
// **std 와 import 는 허용 목록이다.** 금지 목록은 적어 두지 않은 이름을 통과시킨다.
//
// **이 게이트가 막지 못하는 것 — 정직하게.**
//   - import 한 파일 **안**은 안 본다. `src/session` 에는 `std.c` 를 쓰는 파일이 섞여 있다. 그 호출이 다른 OS 에서
//     컴파일되는지는 `check-targets` 가 본다.
//   - 넘겨받은 값의 메서드는 이름으로 못 가린다. `io.sleep()` 은 `std.Io.sleep` 과 같은 일인데 여기서는 안 보인다.
//   - `comptime T: type` 으로 타입을 받으면 `anytype` 과 같은 구멍이 남는다. 리뷰가 본다.
const std = @import("std");
const posixWalk = @import("posix_walk.zig").posixWalk;

const app_dir = "src/app";

/// 기능과 포트가 만져도 되는 `std` 네임스페이스. 늘릴 때는 **왜 괜찮은지**를 같이 적는다.
/// `members` 가 있으면 그 아래 이름까지 본다 — 네임스페이스 안에 바깥일이 섞여 있다는 뜻이다.
const AllowedStd = struct { name: []const u8, members: ?[]const []const u8 = null, why: []const u8 };
const allowed_std = [_]AllowedStd{
    .{ .name = "mem", .why = "바이트 비교·자르기, 할당자 타입." },
    .{ .name = "math", .why = "정수 한계·포화 연산." },
    .{ .name = "meta", .why = "값 비교와 이름 → enum." },
    .{ .name = "enums", .why = "enum 값 훑기." },
    .{ .name = "fmt", .why = "할당자나 버퍼에 문자열 조립. 출력이 아니다." },
    .{ .name = "json", .why = "바이트 ↔ 값." },
    .{ .name = "hash", .why = "화면이 바뀌었는지 가르는 지문." },
    .{ .name = "unicode", .why = "UTF-8 판정." },
    .{ .name = "ascii", .why = "대소문자·글자 종류." },
    .{ .name = "sort", .why = "비교 함수." },
    .{ .name = "time", .why = "단위 상수와 달력 계산뿐이다. 지금 시각을 읽는 것은 std.Io.Clock 이고 그것은 막는다." },
    .{ .name = "ArrayList", .why = "동적 배열. 할당자는 인자로 받는다." },
    .{ .name = "array_list", .why = "위의 관리형. 할당자는 인자로 받는다." },
    .{ .name = "AutoHashMapUnmanaged", .why = "표. 할당자는 인자로 받는다." },
    .{ .name = "StringHashMapUnmanaged", .why = "표. 할당자는 인자로 받는다." },
    .{ .name = "testing", .why = "단언과 임시 폴더. test 블록에서만 쓴다." },
    .{ .name = "debug", .members = &.{"assert"}, .why = "단언만. 출력은 어댑터 일이다." },
    .{ .name = "heap", .members = &.{ "ArenaAllocator", "FixedBufferAllocator" }, .why = "받은 할당자를 감싸는 것만. 전역 할당자는 인자로 받는다." },
    .{ .name = "fs", .members = &.{ "path", "max_path_bytes", "max_name_bytes" }, .why = "경로 글자 계산과 길이 상한." },
    .{ .name = "Io", .members = &.{ "Dir", "File", "Reader", "Writer", "Limit" }, .why = "파일은 주입받은 std.Io 로 다룬다. 시각은 인자로, 자식 프로세스·스레드·소켓은 포트로 받는다." },
};

/// 응용 계층이 읽어도 되는 안쪽 층.
const allowed_layers = [_][]const u8{ "session", "chrome", "terminal" };

/// 어느 층에도 안 붙는 최상위 잎 가운데 읽어도 되는 것.
const allowed_leaves = [_]struct { path: []const u8, why: []const u8 }{
    .{ .path = "src/i18n.zig", .why = "화면 문자열 표. OS 없음." },
    .{ .path = "src/agent_role.zig", .why = "에이전트 이름 어휘. OS 없음." },
    .{ .path = "src/agent_shell.zig", .why = "셸 명령 조립. 실행은 어댑터가 한다." },
    .{ .path = "src/inline_text_input.zig", .why = "한 줄 입력창 모델. OS 없음." },
};

/// 파일이 아닌 모듈 이름으로 들어오는 것 가운데 괜찮은 것. Zig 0.17 호환 도우미이고 컴파일 시점에만 쓴다.
const allowed_modules = [_][]const u8{ "array_repeat", "type_info_fields" };

/// 이 이름이 보이면 창 전체가 따라 들어온 것이다. `session_model` 은 L2 지만 `Term`·`Pane`·`Tab` 을 만드는 곳이라 막는다 —
/// 세 타입은 macOS 쪽 런타임을 품으므로 터미널은 번호로 가리킨다.
const forbidden_names = [_][]const u8{ "AppSession", "TermRuntime", "session_model" };

const std_binding = "std";

const Violation = struct {
    path: []u8,
    what: []u8,

    fn deinit(self: Violation, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.what);
    }
};

const Violations = std.ArrayList(Violation);

fn freeViolations(allocator: std.mem.Allocator, list: *Violations) void {
    for (list.items) |v| v.deinit(allocator);
    list.deinit(allocator);
}

fn addViolation(allocator: std.mem.Allocator, out: *Violations, path: []const u8, comptime fmt: []const u8, args: anytype) !void {
    const owned_path = try allocator.dupe(u8, path);
    errdefer allocator.free(owned_path);
    const what = try std.fmt.allocPrint(allocator, fmt, args);
    errdefer allocator.free(what);
    try out.append(allocator, .{ .path = owned_path, .what = what });
}

// ── 이 파일이 무엇인가 ──────────────────────────────────────────────────────

const Owner = union(enum) {
    /// `src/app` 바로 아래 — 공통 런타임. 이 규칙의 대상이 아니다.
    runtime,
    port,
    /// 기능 이름. 배럴(`feature/task.zig`)과 구현 폴더(`feature/task/…`)가 같은 기능이다.
    feature: []const u8,
    /// 모르는 폴더.
    unknown,
};

fn ownerOf(path: []const u8) Owner {
    const prefix = app_dir ++ "/";
    if (!std.mem.startsWith(u8, path, prefix)) return .unknown;
    const rest = path[prefix.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return .runtime;
    const folder = rest[0..slash];
    const inside = rest[slash + 1 ..];
    if (std.mem.eql(u8, folder, "port")) return .port;
    if (!std.mem.eql(u8, folder, "feature")) return .unknown;
    const end = std.mem.indexOfScalar(u8, inside, '/') orelse inside.len;
    const name = inside[0..end];
    return .{ .feature = if (std.mem.endsWith(u8, name, ".zig")) name[0 .. name.len - ".zig".len] else name };
}

// ── import ──────────────────────────────────────────────────────────────────

/// `rel` 을 `file` 의 폴더에서 풀어 저장소 상대 경로로 낸다. 절대 경로·빈 조각·저장소 밖이면 null.
fn resolve(buf: []u8, file: []const u8, rel: []const u8) ?[]const u8 {
    if (rel.len == 0 or rel[0] == '/') return null;
    var parts: [64][]const u8 = undefined;
    var n: usize = 0;
    var dir_it = std.mem.splitScalar(u8, file, '/');
    while (dir_it.next()) |p| {
        if (n == parts.len) return null;
        parts[n] = p;
        n += 1;
    }
    if (n == 0) return null;
    n -= 1; // 파일 이름을 뺀다
    var rel_it = std.mem.splitScalar(u8, rel, '/');
    while (rel_it.next()) |p| {
        if (p.len == 0) return null;
        if (std.mem.eql(u8, p, ".")) continue;
        if (std.mem.eql(u8, p, "..")) {
            if (n == 0) return null;
            n -= 1;
            continue;
        }
        if (n == parts.len) return null;
        parts[n] = p;
        n += 1;
    }
    var w = std.Io.Writer.fixed(buf);
    for (parts[0..n], 0..) |p, i| {
        if (i > 0) w.writeByte('/') catch return null;
        w.writeAll(p) catch return null;
    }
    return w.buffered();
}

/// 막을 까닭. null 이면 괜찮다.
fn importProblem(buf: []u8, file: []const u8, name: []const u8) ?[]const u8 {
    for (allowed_modules) |m| if (std.mem.eql(u8, name, m)) return null;
    if (!std.mem.endsWith(u8, name, ".zig")) return "모듈 이름으로 가져온다(무엇이 따라오는지 볼 수 없다)";
    const at = resolve(buf, file, name) orelse return "저장소 밖이다";

    for (allowed_leaves) |leaf| if (std.mem.eql(u8, at, leaf.path)) return null;
    for (allowed_layers) |layer| {
        if (!std.mem.startsWith(u8, at, "src/")) break;
        const rest = at["src/".len..];
        if (!std.mem.startsWith(u8, rest, layer)) continue;
        const tail = rest[layer.len..];
        if (std.mem.eql(u8, tail, ".zig") or std.mem.startsWith(u8, tail, "/")) return null;
    }

    switch (ownerOf(at)) {
        .port => return null,
        .feature => |other| switch (ownerOf(file)) {
            .feature => |mine| return if (std.mem.eql(u8, mine, other)) null else "다른 기능이다. 쓰는 쪽이 포트를 정하고 조립 코드가 잇는다",
            else => return "포트는 기능을 모른다",
        },
        .runtime => return "공통 런타임이다(PTY 를 함께 끌고 온다)",
        .unknown => return "안쪽 층(session·chrome·terminal)과 허용한 잎이 아니다",
    }
}

// ── 글자 훑기 ───────────────────────────────────────────────────────────────

const Token = struct { tag: std.zig.Token.Tag, text: []const u8, start: usize };

fn eq(tokens: []const Token, i: usize, want: []const u8) bool {
    return i < tokens.len and std.mem.eql(u8, tokens[i].text, want);
}

const Range = struct { start: usize, end: usize };

fn inRanges(ranges: []const Range, at: usize) bool {
    for (ranges) |r| if (at >= r.start and at < r.end) return true;
    return false;
}

fn scan(allocator: std.mem.Allocator, text: [:0]const u8, path: []const u8, out: *Violations) !void {
    var tree = try std.zig.Ast.parse(allocator, text, .{ .mode = .zig });
    defer tree.deinit(allocator);
    if (tree.errors.len != 0) {
        try addViolation(allocator, out, path, "문법 오류라 읽을 수 없다", .{});
        return;
    }

    var tests: std.ArrayList(Range) = .empty;
    defer tests.deinit(allocator);
    for (tree.rootDecls()) |decl| {
        if (tree.nodeTag(decl) != .test_decl) continue;
        try tests.append(allocator, .{
            .start = tree.tokenStart(tree.firstToken(decl)),
            .end = tree.tokenStart(tree.lastToken(decl)) + 1,
        });
    }

    try scanContainerVars(allocator, &tree, path, tests.items, out);

    var tokens: std.ArrayList(Token) = .empty;
    defer tokens.deinit(allocator);
    var tokenizer = std.zig.Tokenizer.init(text);
    while (true) {
        const token = tokenizer.next();
        if (token.tag == .eof) break;
        try tokens.append(allocator, .{ .tag = token.tag, .text = text[token.loc.start..token.loc.end], .start = token.loc.start });
    }
    const t = tokens.items;

    for (t, 0..) |token, i| switch (token.tag) {
        .builtin => {
            for ([_][]const u8{ "@cImport", "@cInclude", "@extern", "@export" }) |name| {
                if (std.mem.eql(u8, token.text, name)) try addViolation(allocator, out, path, "{s}", .{name});
            }
            if (!std.mem.eql(u8, token.text, "@import")) continue;
            if (!eq(t, i + 1, "(") or i + 2 >= t.len or t[i + 2].tag != .string_literal) {
                try addViolation(allocator, out, path, "@import 에 글자가 아닌 것을 준다", .{});
                continue;
            }
            const name = std.mem.trim(u8, t[i + 2].text, "\"");
            if (std.mem.eql(u8, name, "std")) {
                const bound = i >= 2 and eq(t, i - 1, "=") and eq(t, i - 2, std_binding);
                if (!bound) try addViolation(allocator, out, path, "@import(\"std\") 를 `const std = …;` 밖에서 쓴다", .{});
                continue;
            }
            var buf: [512]u8 = undefined;
            if (importProblem(&buf, path, name)) |why| try addViolation(allocator, out, path, "`{s}` import — {s}", .{ name, why });
        },
        .keyword_asm => try addViolation(allocator, out, path, "asm", .{}),
        .keyword_threadlocal => try addViolation(allocator, out, path, "threadlocal. 기능은 메인 스레드에서만 돈다", .{}),
        .keyword_export => try addViolation(allocator, out, path, "export. 바깥에서 부르는 자리는 들어오는 어댑터가 갖는다", .{}),
        .keyword_extern => {
            const is_layout = eq(t, i + 1, "struct") or eq(t, i + 1, "union") or eq(t, i + 1, "enum");
            if (!is_layout) try addViolation(allocator, out, path, "extern 선언", .{});
        },
        .keyword_anytype => {
            if (inRanges(tests.items, token.start)) continue;
            try addViolation(allocator, out, path, "anytype. 이름을 안 적고 AppSession 을 받을 수 있고, 세 타깃 컴파일 검사도 그 본문을 못 본다", .{});
        },
        .identifier => {
            for (forbidden_names) |name| {
                if (std.mem.eql(u8, token.text, name)) try addViolation(allocator, out, path, "{s}", .{name});
            }
            if (!std.mem.eql(u8, token.text, std_binding)) continue;
            if (eq(t, i + 1, "=")) continue; // 그 바인딩 자신
            if (i > 0 and eq(t, i - 1, ".")) {
                // `S.std.c` — 다른 이름을 거쳐 온 std 는 아래에서 볼 수 없다.
                try addViolation(allocator, out, path, "다른 이름을 거쳐 std 를 쓴다", .{});
                continue;
            }
            try checkStd(allocator, t, i, path, out);
        },
        else => {},
    };
}

fn checkStd(allocator: std.mem.Allocator, t: []const Token, i: usize, path: []const u8, out: *Violations) !void {
    if (!eq(t, i + 1, ".") or i + 2 >= t.len or t[i + 2].tag != .identifier) {
        return addViolation(allocator, out, path, "std 를 네임스페이스 접근 없이 쓴다(별칭·값 전달)", .{});
    }
    const name = t[i + 2].text;
    const entry = for (allowed_std) |a| {
        if (std.mem.eql(u8, a.name, name)) break a;
    } else return addViolation(allocator, out, path, "std.{s}", .{name});
    const members = entry.members orelse return;

    if (!eq(t, i + 3, ".")) {
        // `io: std.Io` 처럼 타입으로 쓰는 것은 괜찮다. 이름을 붙이면 그 이름으로 막힌 것까지 닿는다.
        if (std.mem.eql(u8, name, "Io") and !eq(t, i + 3, ";")) return;
        return addViolation(allocator, out, path, "std.{s} 를 통째로 쓴다(별칭·값 전달)", .{name});
    }
    if (i + 4 >= t.len) return;
    const member = t[i + 4].text;
    for (members) |m| if (std.mem.eql(u8, m, member)) return;
    return addViolation(allocator, out, path, "std.{s}.{s}", .{ name, member });
}

/// 파일이나 타입에 붙은 `var`. 상태는 기능의 구조체가 갖는다 — 전역은 창·앱 어느 수명에도 안 묶인다.
fn scanContainerVars(allocator: std.mem.Allocator, tree: *const std.zig.Ast, path: []const u8, tests: []const Range, out: *Violations) !void {
    for (0..tree.nodes.len) |index| {
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(index));
        var buf: [2]std.zig.Ast.Node.Index = undefined;
        const container = tree.fullContainerDecl(&buf, node) orelse continue;
        for (container.ast.members) |member| {
            const decl = tree.fullVarDecl(member) orelse continue;
            if (!std.mem.eql(u8, tree.tokenSlice(decl.ast.mut_token), "var")) continue;
            if (inRanges(tests, tree.tokenStart(decl.ast.mut_token))) continue;
            try addViolation(allocator, out, path, "전역 var `{s}`. 상태는 기능의 구조체가 갖는다", .{tree.tokenSlice(decl.ast.mut_token + 1)});
        }
    }
}

// ── 저장소를 훑는다 ─────────────────────────────────────────────────────────

const Seen = struct { runtime: usize = 0, feature: usize = 0, port: usize = 0 };

fn scanRepository(allocator: std.mem.Allocator, out: *Violations) !Seen {
    var dir = try std.Io.Dir.cwd().openDir(std.testing.io, app_dir, .{ .iterate = true });
    defer dir.close(std.testing.io);
    var walker = try posixWalk(dir, allocator);
    defer walker.deinit();

    var seen: Seen = .{};
    while (try walker.next(std.testing.io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ app_dir, entry.path });
        defer allocator.free(path);
        switch (ownerOf(path)) {
            .runtime => {
                seen.runtime += 1;
                continue;
            },
            .unknown => {
                try addViolation(allocator, out, path, "src/app 아래 폴더는 feature 와 port 둘뿐이다", .{});
                continue;
            },
            .feature => seen.feature += 1,
            .port => seen.port += 1,
        }
        const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .limited(1 << 22));
        defer allocator.free(bytes);
        const text = try allocator.dupeSentinel(u8, bytes, 0);
        defer allocator.free(text);
        try scan(allocator, text, path, out);
    }
    return seen;
}

test "응용 계층은 안쪽 층과 포트만 안다" {
    const allocator = std.testing.allocator;
    var violations: Violations = .empty;
    defer freeViolations(allocator, &violations);
    const seen = try scanRepository(allocator, &violations);

    for (violations.items) |v| std.debug.print("응용 계층 위반: {s} — {s}\n", .{ v.path, v.what });
    if (violations.items.len != 0) {
        std.debug.print("규칙은 docs/layering-and-portability.md §2.1 이 소유한다. 허용을 늘리려면 이 판정자의 목록에 이유와 함께 더한다.\n", .{});
    }
    try std.testing.expectEqual(@as(usize, 0), violations.items.len);
    // 엉뚱한 폴더를 보고 「위반 0」이라 하는 것을 막는다.
    try std.testing.expect(seen.runtime >= 20);
}

// ── 판정자가 힘이 있는지 ────────────────────────────────────────────────────

const sample_path = "src/app/feature/task/schedule.zig";

fn countAt(path: []const u8, text: [:0]const u8) !usize {
    const allocator = std.testing.allocator;
    var out: Violations = .empty;
    defer freeViolations(allocator, &out);
    try scan(allocator, text, path, &out);
    return out.items.len;
}

fn expectCount(want: usize, text: [:0]const u8) !void {
    const got = try countAt(sample_path, text);
    if (got != want) std.debug.print("기대 {d}, 실제 {d}: {s}\n", .{ want, got, text });
    try std.testing.expectEqual(want, got);
}

test "파일이 어느 쪽인지 가른다" {
    try std.testing.expect(ownerOf("src/app/live_pty.zig") == .runtime);
    try std.testing.expect(ownerOf("src/app/port/terminals.zig") == .port);
    try std.testing.expectEqualStrings("task", ownerOf("src/app/feature/task/schedule.zig").feature);
    try std.testing.expectEqualStrings("task", ownerOf("src/app/feature/task/view/list.zig").feature);
    try std.testing.expectEqualStrings("task", ownerOf("src/app/feature/task.zig").feature);
    // 오타와 새 폴더는 조용히 넘어가지 않는다.
    try std.testing.expect(ownerOf("src/app/features/task.zig") == .unknown);
    try std.testing.expect(ownerOf("src/app/ports/x.zig") == .unknown);
    try std.testing.expect(ownerOf("src/session/x.zig") == .unknown);
}

test "바깥 import 를 잡는다" {
    try expectCount(1, "const a = @import(\"../../../platform/macos/app_session.zig\");");
    try expectCount(1, "const a = @import(\"../../../pty.zig\");");
    try expectCount(1, "const a = @import(\"../../../pty/types.zig\");");
    try expectCount(1, "const a = @import(\"../../live_pty.zig\");");
    try expectCount(1, "const a = @import(\"../../../app.zig\");");
    try expectCount(1, "const a = @import(\"../../../maru.zig\");");
    try expectCount(1, "const a = @import(\"maru\");");
    try expectCount(1, "const a = @import(\"builtin\");");
    try expectCount(1, "const a = @import(\"root\");");
    try expectCount(1, "const a = @import(\"/etc/x.zig\");");
    try expectCount(1, "const a = @import(\"../../../../../x.zig\");");
    try expectCount(1, "const a = @import(\n    \"../../../pty.zig\",\n);");
    try expectCount(1, "const a = @import(name);");
    // 이름이 층 이름으로 **시작하기만** 하는 파일은 그 층이 아니다.
    try expectCount(1, "const a = @import(\"../../../chrome_theme.zig\");");
    try expectCount(1, "const a = @import(\"../../../terminfo_cache.zig\");");
    // 경로를 돌려 적어도 풀어서 본다.
    try expectCount(1, "const a = @import(\"../../../session/../platform/macos/app_session.zig\");");
}

test "다른 기능 import 를 잡고 같은 기능은 통과시킨다" {
    try expectCount(1, "const a = @import(\"../scm/commit.zig\");");
    try expectCount(1, "const a = @import(\"../scm.zig\");");
    // 이름이 앞부분만 같은 기능도 남이다.
    try expectCount(1, "const a = @import(\"../task_list/x.zig\");");
    try expectCount(0, "const a = @import(\"launch.zig\");");
    try expectCount(0, "const a = @import(\"view/list.zig\");");
    try expectCount(0, "const a = @import(\"../task.zig\");");
    // 배럴은 자기 폴더를 읽는다.
    try std.testing.expectEqual(@as(usize, 0), try countAt("src/app/feature/task.zig", "pub const a = @import(\"task/schedule.zig\");"));
    try std.testing.expectEqual(@as(usize, 1), try countAt("src/app/feature/task.zig", "pub const a = @import(\"scm/commit.zig\");"));
}

test "포트는 기능을 모르고 기능은 포트를 안다" {
    const port = "src/app/port/terminals.zig";
    try expectCount(0, "const a = @import(\"../../port/terminals.zig\");");
    try std.testing.expectEqual(@as(usize, 0), try countAt(port, "const a = @import(\"settings.zig\");\nconst b = @import(\"../../session.zig\");"));
    try std.testing.expectEqual(@as(usize, 1), try countAt(port, "const a = @import(\"../feature/task.zig\");"));
    try std.testing.expectEqual(@as(usize, 1), try countAt(port, "const a = @import(\"../live_pty.zig\");"));
}

test "OS 진입점을 잡는다" {
    try expectCount(1, "const a = std.c.getenv(\"HOME\");");
    try expectCount(4, "const a = std.posix; const b = std.os; const c = std.process; const d = std.Thread;");
    try expectCount(1, "const a = std.Io.Clock.now(.real, io);");
    try expectCount(1, "const a = std.Io.Threaded;");
    try expectCount(1, "const a = std.Io.net.Stream;");
    try expectCount(1, "const a = std.heap.smp_allocator;");
    try expectCount(1, "const a = std.heap.c_allocator;");
    try expectCount(1, "const a = std.fs.cwd();");
    try expectCount(1, "fn f() void { std.debug.print(\"x\", .{}); }");
    // @cInclude 도 따로 세므로 둘이다.
    try expectCount(2, "const c = @cImport(@cInclude(\"x.h\"));");
    try expectCount(1, "extern \"c\" fn getpid() c_int;");
    try expectCount(1, "extern fn getpid() c_int;");
    try expectCount(1, "export fn f() void {}");
    try expectCount(1, "fn f() void { asm volatile (\"svc #0\"); }");
}

test "별칭으로 돌아가는 길을 잡는다" {
    try expectCount(1, "const S = std;");
    try expectCount(1, "const s = @import(\"std\");");
    try expectCount(1, "const Io = std.Io;");
    try expectCount(1, "const heap = std.heap;");
    try expectCount(1, "const dbg = std.debug;");
    try expectCount(1, "const S = struct { const std = @import(\"std\"); };\nconst a = S.std.c;");
    try expectCount(1, "const c = @field(std, \"c\");");
}

test "창 전체를 받는 길을 잡는다" {
    try expectCount(1, "fn f(self: *AppSession) void { _ = self; }");
    try expectCount(1, "const M = session.session_model;");
    try expectCount(1, "fn f(app: anytype) void { _ = app; }");
}

test "전역 상태를 잡는다" {
    try expectCount(1, "var pending: u32 = 0;");
    try expectCount(1, "pub var pending: u32 = 0;");
    try expectCount(1, "const S = struct { var pending: u32 = 0; };");
    // threadlocal 은 그 자체로도 전역 var 다.
    try expectCount(2, "threadlocal var pending: u32 = 0;");
    // 함수 안의 var 와 상수는 상태가 아니다.
    try expectCount(0, "const limit: u32 = 3;\nfn f() u32 { var n: u32 = 0; n += limit; return n; }");
}

test "허용한 것을 오탐하지 않는다" {
    try expectCount(0,
        \\const std = @import("std");
        \\const session = @import("../../../session.zig");
        \\const schedule = @import("../../../session/task_schedule.zig");
        \\const chrome = @import("../../../chrome.zig");
        \\const terminal = @import("../../../terminal.zig");
        \\const i18n = @import("../../../i18n.zig");
        \\const repeat = @import("array_repeat");
        \\const Row = extern struct { a: u32 };
        \\// std.c 와 AppSession 은 여기 없다.
        \\const note = "std.posix 는 어댑터 것이다";
        \\const State = struct { io: std.Io, rows: std.ArrayList(u8) = .empty };
        \\fn save(io: std.Io, gpa: std.mem.Allocator, dir: std.Io.Dir) !void {
        \\    var arena = std.heap.ArenaAllocator.init(gpa);
        \\    defer arena.deinit();
        \\    const at = try std.fs.path.join(arena.allocator(), &.{ "a", "b" });
        \\    std.debug.assert(at.len <= std.fs.max_path_bytes);
        \\    try dir.writeFile(io, .{ .sub_path = at, .data = "" });
        \\}
        \\test "가짜는 전역과 anytype 을 써도 된다" {
        \\    const Fake = struct {
        \\        var called: u32 = 0;
        \\        fn note(args: anytype) void {
        \\            _ = args;
        \\            called += 1;
        \\        }
        \\    };
        \\    Fake.note(.{});
        \\    try std.testing.expectEqual(1, Fake.called);
        \\}
    );
    // 시험 밖의 같은 코드는 막힌다 — 위 예외가 파일 전체로 번지지 않는다.
    try expectCount(2,
        \\const Fake = struct {
        \\    var called: u32 = 0;
        \\    fn note(args: anytype) void {
        \\        _ = args;
        \\    }
        \\};
        \\test "x" {}
    );
}

test "읽을 수 없는 파일은 통과가 아니라 위반이다" {
    try expectCount(1, "const a = ;");
}
