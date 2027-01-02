//! 헥사고날 전환이 얼마나 왔는지 잰다 — `mise run hexagonal-metrics`.
//! 무엇을 왜 재는지는 docs/plans/hexagonal-architecture.md 「완료 기준」이 갖는다.
//!
//! 글자를 찾지 않고 Zig 문법으로 센다. 최상위 `test` 블록은 뺀다.
//! 단계에 배정하지 않은 파일이 있으면 수를 내지 않고 실패한다 — 새 파일이 표에서 조용히 빠지지 않게 한다.
//!
//! 사용법: zig run tools/hexagonal_metrics.zig -- [저장소 루트] [커밋을 세기 시작할 날짜]
const std = @import("std");
const Ast = std.zig.Ast;

const hub_path = "src/platform/macos/app_session.zig";
const group_dir = "src/platform/macos/app_session";
const default_since = "2026-10-01";

// ── 단계 배정 ───────────────────────────────────────────────────────────────

const Stage = enum { hx1, hx2, hx3, hx4, hx5, hx6, hx7, hx8, fixtures, wiring };

fn stageLabel(stage: Stage) []const u8 {
    return switch (stage) {
        .hx1 => "HX1 작업",
        .hx2 => "HX2 소스 컨트롤",
        .hx3 => "HX3 에이전트·원격",
        .hx4 => "HX4 파일 패널·트리",
        .hx5 => "HX5 웹",
        .hx6 => "HX6 설정·창 둘레",
        .hx7 => "HX7 편집기",
        .hx8 => "HX8 터미널·허브",
        .fixtures => "시험 지원(debug_fixtures)",
        .wiring => "조립 코드(합계에서 뺌)",
    };
}

const assignment = [_]struct { Stage, []const []const u8 }{
    .{ .hx1, &.{ "task_chief", "task_composer", "task_composer_ime", "task_launch", "task_leftover", "task_list", "task_merge", "task_project", "task_remote", "task_setup", "task_usage", "project_view", "lead_menu" } },
    .{ .hx2, &.{ "git", "scm_dock", "review_pane", "scm_commit_ime" } },
    .{ .hx3, &.{ "agent", "agent_view", "remote_agent", "past_sessions" } },
    .{ .hx4, &.{ "file_panel", "file_tree_dock" } },
    .{ .hx5, &.{ "web", "service_view" } },
    .{ .hx6, &.{ "accessibility", "chrome_text_offsets", "dock", "find", "find_ime", "hint", "inspector", "inspector_file_header", "inspector_file_header_details", "inspector_ime", "inspector_picker", "inspector_sidebar_header", "inspector_tabs", "notification", "palette_ime", "quiet_notice", "settings", "settings_ime", "sidebar", "sidebar_ime", "status_bar" } },
    .{ .hx7, &.{ "editor_ime", "editor_preedit_view", "reference_picker_ime", "symbol_picker_ime", "recovery_picker_ime", "trust_picker_ime" } },
    .{ .hx8, &.{ "tab", "pane", "term", "input", "scroll", "workspace", "tab_transfer", "session_host_window", "chrome_ime", "field_ime" } },
    .{ .fixtures, &.{"debug_fixtures"} },
    // 기능을 앱에 잇는 자리라 `*AppSession` 을 쓰는 것이 일이다.
    .{ .wiring, &.{"task_wiring"} },
};

/// `rel` 은 `app_session/` 아래의 경로. 폴더는 지금 `editor/` 하나다.
fn stageOf(rel: []const u8) ?Stage {
    if (std.mem.startsWith(u8, rel, "editor/")) return .hx7;
    if (std.mem.indexOfScalar(u8, rel, '/') != null) return null;
    if (!std.mem.endsWith(u8, rel, ".zig")) return null;
    const name = rel[0 .. rel.len - ".zig".len];
    for (assignment) |row| {
        for (row[1]) |candidate| if (std.mem.eql(u8, candidate, name)) return row[0];
    }
    return null;
}

// ── 파일 하나 ───────────────────────────────────────────────────────────────

const FileStats = struct {
    lines: usize = 0,
    /// `*AppSession`·`*const AppSession` 을 적은 자리.
    app_session_pointers: usize = 0,
    /// 파일이나 타입에 붙은 `var`.
    globals: usize = 0,
    /// 상대 경로 import. `arena` 가 갖는다.
    imports: []const []const u8 = &.{},
};

const Range = struct { start: usize, end: usize };

fn inRanges(ranges: []const Range, at: usize) bool {
    for (ranges) |r| if (at >= r.start and at < r.end) return true;
    return false;
}

fn measure(arena: std.mem.Allocator, text: [:0]const u8) !FileStats {
    var tree = try Ast.parse(arena, text, .{ .mode = .zig });
    if (tree.errors.len != 0) return error.SyntaxError;

    var tests: std.ArrayList(Range) = .empty;
    var test_lines: usize = 0;
    for (tree.rootDecls()) |decl| {
        if (tree.nodeTag(decl) != .test_decl) continue;
        const start = tree.tokenStart(tree.firstToken(decl));
        const end = tree.tokenStart(tree.lastToken(decl)) + 1;
        try tests.append(arena, .{ .start = start, .end = end });
        test_lines += std.mem.count(u8, text[start..end], "\n") + 1;
    }

    var stats: FileStats = .{ .lines = std.mem.count(u8, text, "\n") - test_lines };
    for (0..tree.nodes.len) |index| {
        var buf: [2]Ast.Node.Index = undefined;
        const container = tree.fullContainerDecl(&buf, @fromBackingInt(@intCast(index))) orelse continue;
        for (container.ast.members) |member| {
            const decl = tree.fullVarDecl(member) orelse continue;
            if (!std.mem.eql(u8, tree.tokenSlice(decl.ast.mut_token), "var")) continue;
            if (!inRanges(tests.items, tree.tokenStart(decl.ast.mut_token))) stats.globals += 1;
        }
    }

    var imports: std.ArrayList([]const u8) = .empty;
    const tags = tree.tokens.items(.tag);
    for (tags, 0..) |tag, i| {
        const token: Ast.TokenIndex = @intCast(i);
        if (inRanges(tests.items, tree.tokenStart(token))) continue;
        switch (tag) {
            .asterisk => if (pointsToAppSession(&tree, tags, i)) {
                stats.app_session_pointers += 1;
            },
            .builtin => {
                if (!std.mem.eql(u8, tree.tokenSlice(token), "@import")) continue;
                if (i + 2 >= tags.len or tags[i + 2] != .string_literal) continue;
                const name = std.mem.trim(u8, tree.tokenSlice(@intCast(i + 2)), "\"");
                if (std.mem.endsWith(u8, name, ".zig")) try imports.append(arena, try arena.dupe(u8, name));
            },
            else => {},
        }
    }
    stats.imports = imports.items;
    return stats;
}

/// `*AppSession`·`*const AppSession`·`*root.AppSession`. 곱셈의 `*` 뒤에 이 타입 이름이 오는 일은 없다.
fn pointsToAppSession(tree: *const Ast, tags: []const std.zig.Token.Tag, star: usize) bool {
    var i = star + 1;
    if (i < tags.len and tags[i] == .keyword_const) i += 1;
    while (i < tags.len and tags[i] == .identifier) {
        if (i + 1 < tags.len and tags[i + 1] == .period and i + 2 < tags.len and tags[i + 2] == .identifier) {
            i += 2;
            continue;
        }
        return std.mem.eql(u8, tree.tokenSlice(@intCast(i)), "AppSession");
    }
    return false;
}

const Hub = struct { lines: usize, fields: usize, methods: usize };

fn measureHub(arena: std.mem.Allocator, text: [:0]const u8) !Hub {
    var tree = try Ast.parse(arena, text, .{ .mode = .zig });
    if (tree.errors.len != 0) return error.SyntaxError;
    for (tree.rootDecls()) |decl| {
        const full = tree.fullVarDecl(decl) orelse continue;
        if (!std.mem.eql(u8, tree.tokenSlice(full.ast.mut_token + 1), "AppSession")) continue;
        const init = full.ast.init_node.unwrap() orelse continue;
        var buf: [2]Ast.Node.Index = undefined;
        const container = tree.fullContainerDecl(&buf, init) orelse continue;
        var hub: Hub = .{ .lines = 0, .fields = 0, .methods = 0 };
        const start = tree.tokenStart(tree.firstToken(init));
        const end = tree.tokenStart(tree.lastToken(init));
        hub.lines = std.mem.count(u8, text[start..end], "\n") + 1;
        for (container.ast.members) |member| switch (tree.nodeTag(member)) {
            .container_field, .container_field_init, .container_field_align => hub.fields += 1,
            .fn_decl => hub.methods += 1,
            else => {},
        };
        return hub;
    }
    return error.AppSessionNotFound;
}

// ── 저장소 ──────────────────────────────────────────────────────────────────

const Group = struct { rel: []const u8, stage: Stage, stats: FileStats };

fn readZ(arena: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) ![:0]const u8 {
    const bytes = try dir.readFileAlloc(io, path, arena, .limited(16 << 20));
    return arena.dupeSentinel(u8, bytes, 0);
}

fn listZig(arena: std.mem.Allocator, io: std.Io, root: std.Io.Dir, path: []const u8) ![]const []const u8 {
    var dir = root.openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    var list: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        try list.append(arena, try arena.dupe(u8, entry.path));
    }
    std.mem.sort([]const u8, list.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return list.items;
}

const Links = struct {
    edges: usize = 0,
    mutual: usize = 0,
    /// 서로 import 하는데 단계가 다른 쌍 — 기능 사이 규칙(docs/layering-and-portability.md §2.1)이 없앨 것.
    mutual_across: usize = 0,
};

fn countLinks(arena: std.mem.Allocator, groups: []const Group) !Links {
    const n = groups.len;
    const linked = try arena.alloc(bool, n * n);
    @memset(linked, false);
    for (groups, 0..) |from, i| {
        for (from.stats.imports) |name| {
            const at = try std.fs.path.resolvePosix(arena, &.{ std.fs.path.dirnamePosix(from.rel) orelse "", name });
            for (groups, 0..) |to, j| {
                if (i != j and std.mem.eql(u8, to.rel, at)) linked[i * n + j] = true;
            }
        }
    }
    var links: Links = .{};
    for (0..n) |i| for (0..n) |j| {
        if (!linked[i * n + j]) continue;
        links.edges += 1;
        if (j <= i or !linked[j * n + i]) continue;
        links.mutual += 1;
        if (groups[i].stage != groups[j].stage) links.mutual_across += 1;
    };
    return links;
}

fn countCommits(arena: std.mem.Allocator, io: std.Io, root: []const u8, since: []const u8, path: []const u8) !usize {
    const result = try std.process.run(arena, io, .{
        .argv = &.{ "git", "-C", root, "rev-list", "--count", try std.fmt.allocPrint(arena, "--since={s}T00:00:00", .{since}), "HEAD", "--", path },
    });
    if (result.term != .exited or result.term.exited != 0) return error.GitFailed;
    return std.fmt.parseInt(usize, std.mem.trim(u8, result.stdout, " \n"), 10);
}

pub fn main(init: std.process.Init) !void {
    var arena_state = std.heap.ArenaAllocator.init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    const root_path: []const u8 = if (args.len > 1) args[1] else ".";
    const since: []const u8 = if (args.len > 2) args[2] else default_since;
    var root = try std.Io.Dir.cwd().openDir(io, root_path, .{});
    defer root.close(io);

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    const out = &stdout.interface;

    var groups: std.ArrayList(Group) = .empty;
    var unassigned: usize = 0;
    for (try listZig(arena, io, root, group_dir)) |rel| {
        const stage = stageOf(rel) orelse {
            std.debug.print("단계에 배정하지 않은 파일: {s}/{s}\n", .{ group_dir, rel });
            unassigned += 1;
            continue;
        };
        const text = try readZ(arena, io, root, try std.fs.path.join(arena, &.{ group_dir, rel }));
        try groups.append(arena, .{ .rel = rel, .stage = stage, .stats = try measure(arena, text) });
    }
    if (unassigned != 0) return error.UnassignedFile;

    const hub_text = try readZ(arena, io, root, hub_path);
    const hub = try measureHub(arena, hub_text);
    const hub_file = try measure(arena, hub_text);
    var features: std.ArrayList(Group) = .empty;
    for (groups.items) |g| if (g.stage != .wiring) try features.append(arena, g);
    const links = try countLinks(arena, features.items);

    var total: FileStats = .{};
    for (features.items) |g| {
        total.lines += g.stats.lines;
        total.app_session_pointers += g.stats.app_session_pointers;
        total.globals += g.stats.globals;
    }

    try out.print("| 항목 | 값 |\n|---|---|\n", .{});
    try out.print("| 기능 파일의 *AppSession | {d} |\n", .{total.app_session_pointers});
    try out.print("| 서로 import하는 기능 파일 쌍 | {d} (단계 사이 {d}) |\n", .{ links.mutual, links.mutual_across });
    try out.print("| 기능 파일 사이의 import | {d} |\n", .{links.edges});
    try out.print("| 기능 파일의 전역 var | {d} |\n", .{total.globals});
    try out.print("| AppSession | {d}줄, 필드 {d}개, 메서드 {d}개 |\n", .{ hub.lines, hub.fields, hub.methods });
    try out.print("| app_session.zig 제품 줄 | {d} |\n", .{hub_file.lines});
    const hub_commits = try countCommits(arena, io, root_path, since, hub_path);
    const all_commits = try countCommits(arena, io, root_path, since, "src");
    const percent = if (all_commits == 0) 0 else (hub_commits * 100 + all_commits / 2) / all_commits;
    try out.print("| {s} 이후 src 커밋 중 app_session.zig 를 건드린 것 | {d} / {d} ({d}%) |\n", .{ since, hub_commits, all_commits, percent });

    try out.print("\n| 단계 | 남은 파일 | 제품 줄 | *AppSession | 전역 var |\n|---|---|---|---|---|\n", .{});
    for (std.enums.values(Stage)) |stage| {
        var files: usize = 0;
        var sum: FileStats = .{};
        for (groups.items) |g| {
            if (g.stage != stage) continue;
            files += 1;
            sum.lines += g.stats.lines;
            sum.app_session_pointers += g.stats.app_session_pointers;
            sum.globals += g.stats.globals;
        }
        try out.print("| {s} | {d} | {d} | {d} | {d} |\n", .{ stageLabel(stage), files, sum.lines, sum.app_session_pointers, sum.globals });
    }

    try out.print("\n| 응용 계층 | 파일 | 제품 줄 |\n|---|---|---|\n", .{});
    for ([_][]const u8{ "src/app/feature", "src/app/port" }) |path| {
        var lines: usize = 0;
        const files = try listZig(arena, io, root, path);
        for (files) |rel| lines += (try measure(arena, try readZ(arena, io, root, try std.fs.path.join(arena, &.{ path, rel })))).lines;
        try out.print("| {s} | {d} | {d} |\n", .{ path, files.len, lines });
    }
    try out.flush();
}

// ── 시험 ────────────────────────────────────────────────────────────────────

test "포인터·전역·import 를 세고 시험 블록은 뺀다" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const stats = try measure(arena_state.allocator(),
        \\const root = @import("../app_session.zig");
        \\const AppSession = root.AppSession;
        \\var pending: u32 = 0;
        \\const S = struct {
        \\    var inner: u32 = 0;
        \\};
        \\// *AppSession 은 주석이다
        \\fn a(self: *AppSession, other: ?*const AppSession, third: *root.AppSession) u32 {
        \\    _ = .{ self, other, third };
        \\    var local: u32 = 2;
        \\    local = local * limit;
        \\    return local;
        \\}
        \\const note = "*AppSession";
        \\fn b(self: *AppSessionId) void {
        \\    _ = self;
        \\}
        \\test "x" {
        \\    const T = struct {
        \\        var hit: u32 = 0;
        \\        fn f(self: *AppSession) void {
        \\            _ = self;
        \\        }
        \\    };
        \\    _ = @import("other.zig");
        \\    _ = T;
        \\}
        \\
    );
    try std.testing.expectEqual(3, stats.app_session_pointers);
    try std.testing.expectEqual(2, stats.globals);
    try std.testing.expectEqual(1, stats.imports.len);
    try std.testing.expectEqualStrings("../app_session.zig", stats.imports[0]);
    try std.testing.expectEqual(17, stats.lines);
}

test "AppSession 의 필드와 메서드를 센다" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const hub = try measureHub(arena_state.allocator(),
        \\const Other = struct { a: u32 };
        \\pub const AppSession = struct {
        \\    a: u32,
        \\    b: u32 = 0,
        \\    pub const Inner = struct { c: u32, fn g() void {} };
        \\    pub fn f(self: *AppSession) void {
        \\        _ = self;
        \\    }
        \\};
        \\
    );
    try std.testing.expectEqual(Hub{ .lines = 8, .fields = 2, .methods = 1 }, hub);
}

test "서로 import 하는 쌍을 한 번씩 센다" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const links = try countLinks(arena_state.allocator(), &.{
        .{ .rel = "git.zig", .stage = .hx2, .stats = .{ .imports = &.{ "editor/mod.zig", "scm_dock.zig", "scm_dock.zig", "../app_session.zig" } } },
        .{ .rel = "scm_dock.zig", .stage = .hx2, .stats = .{ .imports = &.{"git.zig"} } },
        .{ .rel = "editor/mod.zig", .stage = .hx7, .stats = .{ .imports = &.{ "../git.zig", "lsp.zig" } } },
        .{ .rel = "editor/lsp.zig", .stage = .hx7, .stats = .{} },
    });
    try std.testing.expectEqual(Links{ .edges = 5, .mutual = 2, .mutual_across = 1 }, links);
}

test "배정표에 같은 파일이 두 번 없고, 모르는 파일은 배정하지 않는다" {
    for (assignment, 0..) |row, i| for (row[1], 0..) |name, j| {
        for (assignment, 0..) |other, k| for (other[1], 0..) |again, m| {
            if (i == k and j == m) continue;
            try std.testing.expect(!std.mem.eql(u8, name, again));
        };
    };
    try std.testing.expectEqual(Stage.hx1, stageOf("task_chief.zig").?);
    try std.testing.expectEqual(Stage.wiring, stageOf("task_wiring.zig").?);
    try std.testing.expectEqual(Stage.hx7, stageOf("editor/search/batch/ui.zig").?);
    try std.testing.expectEqual(null, stageOf("brand_new.zig"));
    try std.testing.expectEqual(null, stageOf("newdir/task_list.zig"));
}
