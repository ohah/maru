//! 「남은 폴더」 — 닫혔는데 지우지 못한 작업 폴더를 작업 목록 맨 아래에 모아 보인다. 저장 안 한 변경이 있어 남긴 폴더는 터미널이 없어
//! 목록에서 사라지고, 그대로 잊힌다.
//!
//! 앱 전체에 목록 하나다(폴더는 어느 창의 것도 아니다). 훑는 저장소는 이 실행에서 터미널이 선 적이 있는 것들이고, 디스크와 git 은 작업
//! 스레드가 본다(`format_process`). 훑는 때: 목록이 보이기 시작할 때 · 새 저장소가 나타났을 때 · 작업 폴더에서 터미널이 떠났을 때 · 정리가
//! 끝났을 때 · 펼칠 때. **지우지 않는다** — 남긴 까닭이 있는 폴더다.
const std = @import("std");
const builtin = @import("builtin");
const maru = @import("maru");
const root = @import("../app_session.zig");
const format_process = @import("../format_process.zig");
const git_backend = @import("../git_backend.zig");
const task_launch = @import("task_launch.zig");
const task_list = @import("task_list.zig");
const c = maru.chrome.components.task_list;
const rules = maru.session.task_leftover;
const i18n = maru.i18n;
const AppSession = root.AppSession;
const PathBuf = [std.fs.max_path_bytes]u8;

/// 아래 상태는 창보다 오래 살고 메인 스레드에서만 만진다.
const gpa = std.heap.smp_allocator;
const Item = struct {
    folder: []u8,
    title: []u8,
    changes: u32,
    provider: task_launch.Provider,

    fn name(self: Item) []const u8 {
        return if (self.title.len > 0) self.title else std.fs.path.basename(self.folder);
    }
    fn repoName(self: Item) []const u8 {
        return std.fs.path.basename(maru.session.task_launch.repoForFolder(self.folder) orelse self.folder);
    }
};
var items: std.ArrayList(Item) = .empty;
var repos: std.ArrayList([]u8) = .empty;
/// 터미널이 서 있는 작업 폴더들.
var used: std.ArrayList([]u8) = .empty;
var terminals: u64 = 0;
var stale = true;
var was_visible = false;
var job: u64 = 0;
var polled_ms: u64 = 0;
const poll_ms = 500;
const max_repos = 64;
/// 큰 저장소 여럿의 `git status` 를 차례로 본다. 넘기면 이번 답을 버리고 앞의 목록을 둔다.
const scan_timeout_ms = 2 * 60 * 1000;

/// 시험은 켠 것만 훑는다 — 목록은 앱 전역이라 남의 시험의 저장소가 섞인다.
pub var enabled = !builtin.is_test;

pub fn markStale() void {
    stale = true;
}

/// 창의 tick 이 부른다. 목록이 앱 전역이라 어느 창이 부르는지는 상관없다.
pub fn pump() void {
    if (!enabled) return;
    if (job != 0) if (format_process.take(job)) |result| {
        defer result.deinit();
        job = 0;
        if (result.outcome == .exited and result.outcome.exited.code == 0) accept(result.outcome.exited.stdout);
    };
    const now = root.monotonicMs();
    if (now -| polled_ms < poll_ms) return;
    polled_ms = now;
    const visible = for (root.liveWindows()) |window| {
        if (task_list.covers(window) and !window.sidebar_collapsed) break true;
    } else false;
    if (visible and !was_visible) stale = true;
    was_visible = visible;
    if (!visible) return;
    noteTerminals();
    if (stale and job == 0) scan();
}

/// 터미널들의 자리가 바뀌었으면 쓰는 폴더와 저장소를 다시 센다.
fn noteTerminals() void {
    var h = std.hash.Wyhash.init(0);
    for (root.liveWindows()) |window| for (window.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        var buf: PathBuf = undefined;
        h.update(std.mem.asBytes(&term.surface.id));
        h.update(task_launch.standingAt(window, term, &buf) orelse "");
        h.update("\x00");
    };
    const now = h.final();
    if (now == terminals) return;
    terminals = now;
    var next: std.ArrayList([]u8) = .empty;
    for (root.liveWindows()) |window| for (window.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        var buf: PathBuf = undefined;
        if (task_launch.taskFolder(window, term, &buf)) |folder| if (!has(next.items, folder)) add(&next, folder);
        const cwd = task_launch.standingAt(window, term, &buf) orelse continue;
        var repo_buf: PathBuf = undefined;
        const repo = task_launch.mainRepo(window, cwd, &repo_buf) orelse continue;
        if (has(repos.items, repo) or repos.items.len >= max_repos) continue;
        add(&repos, repo);
        stale = true;
    };
    for (used.items) |folder| {
        if (!has(next.items, folder)) stale = true;
        gpa.free(folder);
    }
    used.deinit(gpa);
    used = next;
    repaint();
}

fn has(list: []const []u8, text: []const u8) bool {
    for (list) |one| if (std.mem.eql(u8, one, text)) return true;
    return false;
}
fn add(list: *std.ArrayList([]u8), text: []const u8) void {
    const owned = gpa.dupe(u8, text) catch return;
    list.append(gpa, owned) catch gpa.free(owned);
}

fn scan() void {
    stale = false;
    if (repos.items.len == 0) return;
    var git_buf: PathBuf = undefined;
    const git = git_backend.locate(&git_buf) orelse return;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const path = std.fmt.allocPrint(a, "PATH={s}:/usr/bin:/bin", .{std.fs.path.dirname(git) orelse "/usr/bin"}) catch return;
    const skip = std.mem.join(a, "\n", used.items) catch return;
    // 앱이 물려받은 `GIT_*` 는 `-C` 를 이긴다. 읽기일 뿐이라 partial clone 의 빠진 것을 원격에서 가져오지도 않는다.
    const head = [_][]const u8{
        "/usr/bin/env",        "-u", "GIT_DIR", "-u", "GIT_WORK_TREE", "-u",            "GIT_INDEX_FILE",                     "-u", "GIT_COMMON_DIR", "LC_ALL=C",
        "GIT_NO_LAZY_FETCH=1", path, "/bin/sh", "-c", rules.script,    "maru-leftover", maru.session.task_setup.check_script, skip,
    };
    const argv = std.mem.concat(a, []const u8, &.{ &head, repos.items }) catch return;
    job = format_process.start(.{ .argv = argv, .cwd = "/", .envp = null, .stdin = "", .timeout_ms = scan_timeout_ms }) orelse 0;
}

fn accept(text: []const u8) void {
    for (items.items) |item| free(item);
    items.clearRetainingCapacity();
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const found = rules.parseLine(line) orelse continue;
        const folder = gpa.dupe(u8, found.folder) catch return;
        const title = gpa.dupe(u8, if (std.unicode.utf8ValidateSlice(found.title)) found.title else "") catch return gpa.free(folder);
        const item: Item = .{ .folder = folder, .title = title, .changes = found.changes, .provider = found.provider };
        // 훑는 사이에 지웠거나 다시 연 것은 담지 않는다 — 담으면 정리가 끝난 순간 없는 폴더가 잠깐 보인다. 떠나면 다시 훑는다.
        if (!idle(item) or !task_launch.exists(folder)) {
            free(item);
            continue;
        }
        items.append(gpa, item) catch return free(item);
    }
    repaint();
}
fn free(item: Item) void {
    gpa.free(item.folder);
    gpa.free(item.title);
}
fn repaint() void {
    for (root.liveWindows()) |window| window.metal_dirty = true;
}

/// 지금 남아 있는가 — 훑은 뒤에 누가 그 폴더를 열었거나, 막 띄우거나 지우는 중이면 아니다.
fn idle(item: Item) bool {
    return !has(used.items, item.folder) and !task_launch.inFlight(item.folder);
}
fn keyOf(item: Item) u64 {
    return std.hash.Wyhash.hash(0, item.folder);
}

/// 목록 맨 아래에 붙인다(`task_list.buildLines`). 찾는 중이면 맞는 것만 펴서 보인다.
pub fn appendLines(self: *AppSession, a: std.mem.Allocator, query: []const u8, out: *std.ArrayList(c.Line)) !void {
    const at = out.items.len;
    var count: usize = 0;
    const open = self.task_list.show_leftovers or query.len > 0;
    try out.append(a, .{ .leftovers = .{ .label = "", .open = open } });
    for (items.items) |item| {
        if (!idle(item)) continue;
        if (query.len > 0 and std.ascii.findIgnoreCase(item.name(), query) == null and std.ascii.findIgnoreCase(item.repoName(), query) == null) continue;
        count += 1;
        if (!open) continue;
        const amount = if (item.changes == 0) i18n.t(.task_list_leftover_clean) else i18n.format(try a.alloc(u8, 96), i18n.t(.task_list_leftover_changed), &.{.{ .d = item.changes }});
        try out.append(a, .{ .leftover = .{
            .key = keyOf(item),
            .agent = switch (item.provider) {
                .claude => .claude,
                .codex => .codex,
            },
            .title = try a.dupe(u8, item.name()),
            .meta = try std.fmt.allocPrint(a, "{s} · {s}", .{ amount, item.repoName() }),
        } });
    }
    if (count == 0) return out.shrinkRetainingCapacity(at);
    out.items[at].leftovers.label = try std.fmt.allocPrint(a, "{s} {d}", .{ i18n.t(.task_list_leftovers), count });
}

/// 접고 편다. 펼 때 다시 훑는다 — 접힌 사이에 밖에서 고쳤거나 지웠을 수 있다.
pub fn show(self: *AppSession, wanted: bool) void {
    self.task_list.show_leftovers = wanted;
    if (wanted) stale = true;
}

/// 그 폴더에서 새 터미널을 열어 하던 대화를 잇는다.
pub fn reopen(self: *AppSession, key: u64) void {
    const item = for (items.items) |item| {
        if (keyOf(item) == key) break item;
    } else return;
    task_launch.resumeFolder(self, item.folder, item.provider, item.name()) catch {
        self.showNoticeFmt(.task_folder_open_failed, &.{.{ .s = std.fs.path.basename(item.folder) }});
        stale = true; // 밖에서 지웠을 수 있다
    };
}
