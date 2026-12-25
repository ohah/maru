//! 「이전 대화」 창(⌘⇧H) — 이 Mac 에서 Claude·Codex 와 나눈 대화를 찾아 잇는다. 닫아 버린 작업도, maru 밖에서 한 대화도 나온다.
//!
//! 팔레트 컴포넌트를 그대로 쓴다. 기록 파일을 훑는 일은 `agent_session_archive_backend`(작업 스레드)가, 재개 명령은
//! `agent.resumeAgentSessionInNewTerm` 이 한다. 여기는 고르는 화면과, 닫으면서 지운 작업 폴더를 되살리는 일만 든다.
//! 계약: docs/agent-session-list.md.
const std = @import("std");
const maru = @import("maru");
const root = @import("../app_session.zig");
const archive_backend = @import("../agent_session_archive_backend.zig");
const format_process = @import("../format_process.zig");
const git_backend = @import("../git_backend.zig");
const agent_ops = @import("agent.zig");
const task_launch = @import("task_launch.zig");
const AppSession = root.AppSession;
const Record = archive_backend.Record;
const chrome = maru.chrome;
const i18n = maru.i18n;
const palette = chrome.components.palette;
const overlay_input = chrome.components.overlay_input;
const pure = maru.session.task_launch;

/// 이만큼 안에 다시 열면 훑지 않고 지난 목록을 보인다.
const fresh_ns: i128 = 15 * std.time.ns_per_s;

pub const State = struct {
    /// 처음 열 때 만든다 — 안 쓰면 값이 없다.
    backend: ?archive_backend.Backend = null,
    /// 마지막 활동이 새것부터(작업 스레드가 정렬해 준다).
    records: std.ArrayList(Record) = .empty,
    /// 보이는 차례(`records` 의 자리) — 지금 프로젝트의 대화가 먼저, 그다음 나머지.
    shown: std.ArrayList(usize) = .empty,
    loading: bool = false,
    completed_ns: i128 = 0,
    scroll: chrome.ui.scroll_area.State = .{},
    followed: ?usize = null,
    /// 연 순간의 프로젝트 — 떠 있는 동안 뒤 터미널의 폴더가 바뀌어도 줄이 밑에서 움직이지 않는다.
    project_buf: [std.fs.max_path_bytes]u8 = undefined,
    project_len: usize = 0,
    reopening: ?Reopening = null,

    pub fn deinit(self: *State, a: std.mem.Allocator) void {
        if (self.backend) |*backend| backend.deinit();
        for (self.records.items) |*record| record.deinit(a);
        self.records.deinit(a);
        self.shown.deinit(a);
        if (self.reopening) |*r| {
            format_process.abandon(r.job);
            r.deinit(a);
        }
        self.* = .{};
    }

    fn project(self: *const State) []const u8 {
        return self.project_buf[0..self.project_len];
    }
};

pub fn open(self: *AppSession) void {
    const picker = &self.chrome_host.past_sessions;
    if (picker.open) return closed(self);
    self.dismissMessageOverlays();
    const state = &self.past_sessions;
    state.project_len = if (task_launch.project(self, &state.project_buf)) |p| p.path.len else 0;
    picker.show();
    newInputOwner(self);
    refresh(self, false);
    fill(self, null);
    self.resetCursorBlink();
}

pub fn closed(self: *AppSession) void {
    const state = &self.past_sessions;
    self.chrome_host.past_sessions.hide();
    newInputOwner(self);
    // 안 보는 목록 때문에 기록을 끝까지 훑지 않는다. 이미 읽은 것은 캐시에 남아 다음에 빠르다.
    if (state.loading and state.backend.?.cancel()) state.loading = false;
    self.metal_dirty = true;
}

/// 입력기의 늦은 콜백이 다음에 연 창의 글이 되지 않게 신원을 바꾼다(`chrome_ime.fixedGeneration`).
fn newInputOwner(self: *AppSession) void {
    self.past_sessions_ime_generation +|= 1;
    self.past_sessions_ime.valid = false;
}

fn refresh(self: *AppSession, force: bool) void {
    const state = &self.past_sessions;
    if (state.loading) return;
    const now = std.Io.Clock.awake.now(self.io).nanoseconds;
    if (!force and state.completed_ns != 0 and now - state.completed_ns < fresh_ns) return;
    const home = std.mem.span(std.c.getenv("HOME") orelse return);
    if (home.len == 0) return;
    if (state.backend == null) state.backend = archive_backend.Backend.init(self.allocator, self.io) catch return;
    const owned = self.allocator.dupe(u8, home) catch return;
    // 보일 것이 없을 때만 찾는 대로 나눠 받는다 — 이미 목록이 있으면 줄었다 다시 차오르는 것으로 보인다.
    if (state.backend.?.submit(owned, state.records.items.len == 0)) {
        state.loading = true;
    } else self.allocator.free(owned);
}

/// 창의 tick 이 부른다. 훑기가 끝난 목록을 받고, 되살리던 폴더가 섰으면 대화를 잇는다.
pub fn pump(self: *AppSession) void {
    const state = &self.past_sessions;
    if (state.reopening != null) pumpReopening(self);
    const backend = if (state.backend) |*b| b else return;
    var result = backend.takeResult() orelse return;
    defer result.deinit(self.allocator);
    const picker = &self.chrome_host.past_sessions;
    self.metal_dirty = true;
    if (result.outcome != .partial_progress) state.loading = false;
    switch (result.outcome) {
        .completed, .partial_progress => {},
        // 닫으며 그만둔 훑기다. 그 사이 다시 열었으면 이제 새로 걸 수 있다.
        .cancelled => return if (picker.open) refresh(self, true),
        .retain_previous => return if (picker.open) self.showNoticeKey(.ad_session_list_apply_failed),
    }
    // 고른 줄은 자리가 아니라 **그 대화**를 따라간다. 맨 위에 그대로 있었으면(고른 적이 없다) 맨 위에 둔다.
    const chosen: ?*const Record = if (picker.selected > 0 and picker.selected < state.shown.items.len) &state.records.items[state.shown.items[picker.selected]] else null;
    var old = state.records;
    state.records = result.records;
    result.records = .empty;
    defer {
        for (old.items) |*record| record.deinit(self.allocator);
        old.deinit(self.allocator);
    }
    const keep: ?usize = if (chosen) |c| for (state.records.items, 0..) |*record, i| {
        if (same(record, c)) break i;
    } else null else null;
    if (result.outcome == .completed) state.completed_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
    fill(self, keep);
}

fn same(a: *const Record, b: *const Record) bool {
    return a.parsed.provider == b.parsed.provider and std.mem.eql(u8, a.parsed.session_id, b.parsed.session_id);
}

/// 검색어가 바뀌었다 — 첫 줄부터 다시 고른다.
pub fn recompute(self: *AppSession) void {
    fill(self, null);
}

/// 보일 줄을 다시 고른다. `keep` 은 계속 골라 둘 대화(`records` 의 자리)다.
fn fill(self: *AppSession, keep: ?usize) void {
    const state = &self.past_sessions;
    const picker = &self.chrome_host.past_sessions;
    self.metal_dirty = true;
    state.shown.clearRetainingCapacity();
    state.shown.ensureTotalCapacity(self.allocator, state.records.items.len) catch return picker.setResultCount(0);
    for ([_]bool{ true, false }) |here| for (state.records.items, 0..) |*record, i| {
        if (inProject(state.project(), record.parsed.cwd) == here and matches(record, picker.input.query.items)) state.shown.appendAssumeCapacity(i);
    };
    picker.setResultCount(state.shown.items.len);
    state.followed = null;
    picker.selected = if (keep) |index| std.mem.indexOfScalar(usize, state.shown.items, index) orelse 0 else 0;
    if (picker.selected == 0) state.scroll = .{};
}

/// 이 프로젝트의 대화인가 — 저장소 안이거나 그 저장소의 작업 폴더(`<저장소>.tasks/…`)다.
fn inProject(project: []const u8, cwd: []const u8) bool {
    if (project.len == 0 or !std.mem.startsWith(u8, cwd, project)) return false;
    const rest = cwd[project.len..];
    return rest.len == 0 or rest[0] == '/' or std.mem.startsWith(u8, rest, pure.container_suffix ++ "/");
}

/// 띄어 쓴 낱말이 **모두** 어딘가에 있으면 보인다 — `shop 로그인 codex`.
fn matches(record: *const Record, query: []const u8) bool {
    const p = &record.parsed;
    var words = std.mem.tokenizeScalar(u8, query, ' ');
    while (words.next()) |word| {
        for ([_][]const u8{ p.title, p.summary, p.cwd, p.model, p.provider.label() }) |text| {
            if (std.ascii.findIgnoreCase(text, word) != null) break;
        } else return false;
    }
    return true;
}

/// 줄에 적을 프로젝트 이름. 작업 폴더는 그 저장소의 이름이다.
fn projectName(project: []const u8, cwd: []const u8) []const u8 {
    if (inProject(project, cwd)) return std.fs.path.basename(project);
    return std.fs.path.basename(if (taskFolderIn(cwd)) |folder| pure.repoForFolder(folder).? else cwd);
}

/// `cwd` 가 든 작업 폴더(`<저장소>.tasks/<이름>`). 아니면 null.
fn taskFolderIn(cwd: []const u8) ?[]const u8 {
    const mark = pure.container_suffix ++ "/";
    const from = (std.mem.indexOf(u8, cwd, mark) orelse return null) + mark.len;
    const end = std.mem.indexOfScalarPos(u8, cwd, from, '/') orelse cwd.len;
    return if (end > from and pure.repoForFolder(cwd[0..end]) != null) cwd[0..end] else null;
}

/// 대화를 시작한 폴더. 기록의 cwd 는 **마지막으로 서 있던** 곳이라, 도중에 하위 폴더로 옮겼으면 시작한 곳과 다르다. Claude 는 시작한
/// 폴더에서만 그 대화를 찾고, 그 폴더의 글자·숫자 밖을 모두 `-` 로 바꾼 이름 아래에 기록을 둔다 — 위로 올라가며 이름이 맞는 곳을
/// 고른다. 못 찾으면 기록 그대로다.
pub fn startFolder(record: *const Record) []const u8 {
    const cwd: []const u8 = record.parsed.cwd;
    if (record.parsed.provider != .claude) return cwd;
    const kept = std.fs.path.basename(std.fs.path.dirname(record.source_path) orelse return cwd);
    var at = cwd;
    while (true) : (at = std.fs.path.dirname(at) orelse return cwd) {
        if (at.len != kept.len) continue;
        for (at, kept) |ch, k| {
            if (k != if (std.ascii.isAlphanumeric(ch)) ch else '-') break;
        } else return at;
    }
}

/// 이 대화가 지금 이 창의 어느 터미널에서 돌고 있나.
fn openSurface(self: *const AppSession, record: *const Record) ?u64 {
    for (self.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        if (!term.rt.live_initialized or term.rt.terminated) continue;
        const running = switch (record.parsed.provider) {
            .claude => term.agent_kind == .claude,
            .codex => term.agent_kind == .codex,
        };
        if (running and std.mem.eql(u8, term.hook.transcript.identity(), record.parsed.session_id)) return term.surface.id;
    };
    return null;
}

/// 고른 대화를 잇는다. 이미 열려 있으면 그리로 간다 — 같은 대화를 둘이 쓰지 않게.
pub fn accept(self: *AppSession) void {
    const state = &self.past_sessions;
    const selected = self.chrome_host.past_sessions.selected;
    if (selected >= state.shown.items.len) return;
    const record = &state.records.items[state.shown.items[selected]];
    closed(self);
    if (openSurface(self, record)) |surface| {
        _ = @import("task_list.zig").openTask(self, surface);
        return;
    }
    if (self.tabsBlocked()) return;
    if (!exists(startFolder(record))) if (taskFolderIn(record.parsed.cwd)) |folder| return reopen(self, record, folder);
    agent_ops.resumeAgentSessionInNewTerm(self, record) catch self.showNoticeKey(.ad_session_resume_failed);
}

fn exists(path: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return false;
    return std.c.access(z.ptr, std.posix.F_OK) == 0;
}

/// 닫은 작업의 폴더를 되살리는 중. 작업을 닫으면 폴더도 지우는데(`task_launch`), Claude 는 그 자리에서만 대화를 찾는다.
const Reopening = struct {
    record: Record,
    folder: []u8,
    job: u64,
    /// 브랜치도 새로 만드는 중(합쳐진 작업은 브랜치까지 지워졌다).
    new_branch: bool = false,

    fn deinit(self: *Reopening, a: std.mem.Allocator) void {
        self.record.deinit(a);
        a.free(self.folder);
    }
};

fn reopen(self: *AppSession, record: *const Record, folder: []const u8) void {
    const state = &self.past_sessions;
    if (state.reopening != null) return;
    var next: Reopening = .{
        .record = clone(self.allocator, record) catch return self.showNoticeKey(.past_reopen_failed),
        .folder = undefined,
        .job = undefined,
    };
    next.folder = self.allocator.dupe(u8, folder) catch {
        next.record.deinit(self.allocator);
        return self.showNoticeKey(.past_reopen_failed);
    };
    next.job = addWorktree(next.folder, false) orelse {
        next.deinit(self.allocator);
        return self.showNoticeKey(.past_reopen_failed);
    };
    state.reopening = next;
    self.showNoticeKey(.past_reopening);
}

fn pumpReopening(self: *AppSession) void {
    const state = &self.past_sessions;
    const at = &state.reopening.?;
    const result = format_process.take(at.job) orelse return;
    result.deinit();
    const ready = exists(at.folder);
    if (!ready and !at.new_branch) if (addWorktree(at.folder, true)) |job| {
        at.job = job;
        at.new_branch = true;
        return;
    };
    var done = at.*;
    state.reopening = null;
    defer done.deinit(self.allocator);
    self.chrome_host.notice.dismiss();
    if (!ready) return self.showNoticeKey(.past_reopen_failed);
    agent_ops.resumeAgentSessionInNewTerm(self, &done.record) catch self.showNoticeKey(.ad_session_resume_failed);
}

/// `git worktree add` 를 작업 스레드에서. 같은 이름의 브랜치가 남아 있으면 그 커밋에서, 없으면 저장소의 지금 자리에서 만든다.
fn addWorktree(folder: []const u8, new_branch: bool) ?u64 {
    var git_buf: [std.fs.max_path_bytes]u8 = undefined;
    const git = git_backend.locate(&git_buf) orelse return null;
    const repo = pure.repoForFolder(folder) orelse return null;
    var branch_buf: [pure.branch_prefix.len + std.fs.max_name_bytes]u8 = undefined;
    const branch = std.fmt.bufPrint(&branch_buf, pure.branch_prefix ++ "{s}", .{std.fs.path.basename(folder)}) catch return null;
    // 앱이 물려받은 `GIT_*` 는 `-C` 를 이긴다 — 남으면 다른 저장소를 만진다.
    const git_argv = [_][]const u8{ "/usr/bin/env", "-u", "GIT_DIR", "-u", "GIT_WORK_TREE", "-u", "GIT_INDEX_FILE", "-u", "GIT_COMMON_DIR", git, "-C", repo, "worktree", "add" };
    const tail: []const []const u8 = if (new_branch) &.{ "-b", branch, folder } else &.{ folder, branch };
    var argv: [git_argv.len + 3][]const u8 = undefined;
    @memcpy(argv[0..git_argv.len], &git_argv);
    @memcpy(argv[git_argv.len..][0..tail.len], tail);
    return format_process.start(.{ .argv = argv[0 .. git_argv.len + tail.len], .cwd = repo, .envp = null, .stdin = "", .timeout_ms = 5 * 60 * 1000 });
}

fn clone(a: std.mem.Allocator, record: *const Record) !Record {
    var parsed = try record.parsed.clone(a);
    errdefer parsed.deinit(a);
    var copy = record.*;
    copy.parsed = parsed;
    copy.source_path = try a.dupe(u8, record.source_path);
    return copy;
}

/// 줄을 누르면 고르고 바로 잇는다. 보이는 패널 밖이면 닫는다(다른 피커와 같다).
pub fn click(self: *AppSession, x: f64, y: f64) void {
    const state = &self.past_sessions;
    const props = self.buildChromeProps();
    const layout = overlay_input.panelLayout(props) orelse return;
    const total = state.shown.items.len;
    const count = @min(total, palette.max_visible);
    switch (palette.panelHit(props, count + @intFromBool(count > 0), x, y) orelse return) {
        .outside => closed(self),
        .panel => {},
        .row => |row| if (row < count) { // 맨 끝 줄은 고른 대화의 설명이다
            self.chrome_host.past_sessions.selected = @min(state.scroll.offset_y_px / layout.ch, total - count) + row;
            accept(self);
            self.swallow_multi_click = true; // 같은 겹클릭의 둘째 누름이 이은 터미널로 새지 않게
        },
    }
}

/// `✶ 제목 ……… shop · 3시간 전` 줄들과, 고른 대화에 마지막으로 시킨 말 한 줄.
pub fn rows(self: *AppSession, arena: std.mem.Allocator) ![]palette.Row {
    const state = &self.past_sessions;
    const picker = &self.chrome_host.past_sessions;
    const total = state.shown.items.len;
    picker.prompt = i18n.t(if (total > 0) .past_prompt else if (state.loading) .past_scanning else if (state.records.items.len == 0) .past_none else .past_no_match);
    const props = self.buildChromeProps();
    const layout = overlay_input.panelLayout(props) orelse return &.{};
    const count = @min(total, palette.max_visible);
    if (count == 0) return &.{};
    const start = @min(state.scroll.offset_y_px / layout.ch, total - count);
    // 스크롤바 자리와 양 끝 여백을 뺀 폭(`palette.view` 와 같은 셈).
    const wide = layout.panel_cols -| (std.math.divCeil(u32, props.metrics.overlay_scroll_gutter_px, layout.cw) catch 0) -| 3;
    const now = std.Io.Clock.real.now(self.io).nanoseconds;
    const result = try arena.alloc(palette.Row, count + 1);
    for (result[0..count], state.shown.items[start..][0..count], start..) |*row, index, at| {
        const record = &state.records.items[index];
        const project = projectName(state.project(), record.parsed.cwd);
        const age = relativeAge(now, archive_backend.lastActivityNs(record.*), try arena.alloc(u8, 48));
        const note = if (openSurface(self, record) != null) i18n.t(.past_open) else if (!record.parsed.cwd_canonical and taskFolderIn(record.parsed.cwd) == null) i18n.t(.past_folder_gone) else "";
        const side = try std.fmt.allocPrint(arena, "{s}{s}{s} · {s}", .{ note, if (note.len > 0) " · " else "", try overlay_input.truncateToCols(arena, project, wide / 4), age });
        const mark = switch (record.parsed.provider) {
            .claude => "✶",
            .codex => "◆",
        };
        row.* = .{
            .title = try std.fmt.allocPrint(arena, "{s} {s}", .{ mark, try overlay_input.truncateToCols(arena, record.parsed.title, wide -| overlay_input.displayCols(side) -| 4) }),
            .binding = side,
            .selected = at == picker.selected,
        };
    }
    const chosen = &state.records.items[state.shown.items[picker.selected]].parsed;
    const last = if (chosen.summary.len > 0 and !std.mem.eql(u8, chosen.summary, chosen.title)) chosen.summary else chosen.cwd;
    result[count] = .{ .title = try std.fmt.allocPrint(arena, "  {s}", .{try overlay_input.truncateToCols(arena, last, wide -| 2)}), .binding = "", .selected = false, .muted = true };
    return result;
}

/// 마지막 활동이 얼마나 지났나. 정렬에 쓴 시각과 **같은 값**을 넘겨야 순서와 글이 어긋나지 않는다. 시계가 되감겨 미래면 「방금」이다.
pub fn relativeAge(now_ns: i128, activity_ns: i96, buf: []u8) []const u8 {
    const minutes = @divFloor(@max(0, now_ns - activity_ns), 60 * std.time.ns_per_s);
    if (minutes == 0) return i18n.t(.ad_time_now);
    if (minutes < 60) return i18n.format(buf, i18n.t(.ad_time_minutes), &.{.{ .d = @intCast(minutes) }});
    const hours = @divFloor(minutes, 60);
    if (hours < 24) return i18n.format(buf, i18n.t(.ad_time_hours), &.{.{ .d = @intCast(hours) }});
    return i18n.format(buf, i18n.t(.ad_time_days), &.{.{ .d = @intCast(@divFloor(hours, 24)) }});
}

const testing = std.testing;

fn sample(a: std.mem.Allocator, provider: maru.agent_role.Provider, id: []const u8, title: []const u8, cwd: []const u8, source: []const u8, ago_min: i64) !Record {
    const now = std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).nanoseconds;
    return .{
        .parsed = .{
            .provider = provider,
            .session_id = try a.dupe(u8, id),
            .title = try a.dupe(u8, title),
            .summary = try a.dupe(u8, "마지막으로 시킨 말"),
            .cwd = try a.dupe(u8, cwd),
            .cwd_canonical = true,
            .model = try a.dupe(u8, ""),
            .message_count = 2,
            .verified_user = true,
            .last_activity_ns = @intCast(now - ago_min * 60 * std.time.ns_per_s),
        },
        .source_path = try a.dupe(u8, source),
        .mtime_ns = 0,
        .inode = 1,
        .device = 1,
    };
}

/// 대화 넷을 든 창. 훑기는 하지 않는다 — 방금 훑은 것으로 두고 연다.
fn testSession(a: std.mem.Allocator) !*AppSession {
    const self = try a.create(AppSession);
    errdefer a.destroy(self);
    try self.init(std.Io.Threaded.global_single_threaded.io(), a, .{ .abi_version = root.abi_version, .cols = 100, .rows = 30, .queue_capacity = 16, .command_kind = @backingInt(root.CommandKind.controlled_smoke) });
    errdefer self.deinit();
    _ = try self.resize(1400, 900, 1000);
    self.chrome_host.notice.dismiss();
    const state = &self.past_sessions;
    const list = [_]struct { maru.agent_role.Provider, []const u8, []const u8, []const u8, i64 }{
        .{ .claude, "aaaa", "로그인 고치기", "/w/other", 1 },
        .{ .codex, "bbbb", "문서 정리", "/w/shop.tasks/docs", 5 },
        .{ .claude, "cccc", "결제 버그", "/w/shop/web", 90 },
        .{ .codex, "dddd", "shop 이름 바꾸기", "/w/shopping", 60 * 24 * 3 },
    };
    for (list) |item| try state.records.append(a, try sample(a, item[0], item[1], item[2], item[3], "/h/x.jsonl", item[4]));
    state.completed_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
    open(self);
    @memcpy(state.project_buf[0.."/w/shop".len], "/w/shop");
    state.project_len = "/w/shop".len;
    recompute(self);
    return self;
}

test "past conversations: 지금 프로젝트의 대화가 먼저고, 낱말이 모두 맞는 것만 남는다" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const a = testing.allocator;
    const lang = i18n.lang();
    defer i18n.setLang(lang);
    const self = try testSession(a);
    defer a.destroy(self);
    defer self.deinit();
    i18n.setLang(.ko); // 창을 만들며 설정의 언어로 바뀐다 — 그 뒤에 고정한다
    const state = &self.past_sessions;
    const picker = &self.chrome_host.past_sessions;
    // shop 과 그 작업 폴더가 먼저, 그 안에서는 새것부터. `shopping` 은 다른 프로젝트다.
    try testing.expectEqualSlices(usize, &.{ 1, 2, 0, 3 }, state.shown.items);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const shown = try rows(self, arena.allocator());
    try testing.expectEqual(@as(usize, 5), shown.len); // 줄 넷과 고른 대화의 설명 하나
    try testing.expectEqualStrings("◆ 문서 정리", shown[0].title);
    try testing.expectEqualStrings("shop · 5분 전", shown[0].binding);
    try testing.expectEqualStrings("shop · 1시간 전", shown[1].binding);
    try testing.expect(shown[0].selected and !shown[1].selected);
    try testing.expect(shown[4].muted);
    try testing.expectEqualStrings("  마지막으로 시킨 말", shown[4].title);

    picker.selected = 2;
    try picker.input.query.appendSlice(a, "shop CODEX");
    recompute(self);
    try testing.expectEqualSlices(usize, &.{ 1, 3 }, state.shown.items);
    try testing.expectEqual(@as(usize, 0), picker.selected);
    picker.input.query.clearRetainingCapacity();
    try picker.input.query.appendSlice(a, "없는 말");
    recompute(self);
    try testing.expectEqual(@as(usize, 0), (try rows(self, arena.allocator())).len);
    try testing.expectEqualStrings(i18n.t(.past_no_match), picker.prompt);
}

test "past conversations: 글자와 한글 조합은 이 창이 받고 터미널로 새지 않는다" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const a = testing.allocator;
    const input_ops = @import("input.zig");
    const self = try testSession(a);
    defer a.destroy(self);
    defer self.deinit();
    const state = &self.past_sessions;
    const field = &self.chrome_host.past_sessions.input;
    try testing.expectEqual(AppSession.InputFocus.past_sessions, self.inputFocus());
    try testing.expect(self.terminalOwnsInput());
    const sent = self.total_terminal_input_bytes;

    input_ops.imeBegin(self);
    input_ops.imeMarked(self, "결");
    input_ops.imeEnd(self, null);
    try testing.expectEqualStrings("결", field.preedit.items);
    try testing.expectEqual(@as(usize, 4), state.shown.items.len); // 조합 중에는 거르지 않는다
    self.commitComposition();
    try testing.expectEqualStrings("결", field.query.items);
    try testing.expectEqualSlices(usize, &.{2}, state.shown.items);
    // 이미 쓴 글자를 바꾸는 입력(한자 변환)은 덧붙지 않는다.
    const ime = @import("chrome_ime.zig");
    try testing.expect(ime.insert(self, "제", .{ .location = 0, .length = 1 }));
    try testing.expectEqualStrings("제", field.query.items);
    try testing.expectEqual(sent, self.total_terminal_input_bytes);

    // 닫고 다시 열면 앞 창을 향한 늦은 글자를 받지 않는다.
    input_ops.imeBegin(self);
    closed(self);
    open(self);
    try testing.expect(ime.insert(self, "늦은 글", null));
    input_ops.imeEnd(self, null);
    try testing.expectEqualStrings("", field.query.items);

    _ = try self.handleKeyEvent(.{ .key = .escape, .modifiers = .{} });
    try testing.expect(!self.chrome_host.past_sessions.open);
    try testing.expectEqual(AppSession.InputFocus.terminal, self.inputFocus());
    try testing.expectEqual(sent, self.total_terminal_input_bytes);
}

test "past conversations: 이미 열려 있는 대화는 새로 띄우지 않고 그 터미널로 간다" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const a = testing.allocator;
    const self = try testSession(a);
    defer a.destroy(self);
    defer self.deinit();
    const pane_ops = @import("pane.zig");
    const term = pane_ops.activePane(self).activeTerm();
    term.agent_kind = .codex;
    term.hook.transcript.setIdentity("bbbb");
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const note = i18n.t(.past_open);
    try testing.expect(std.mem.startsWith(u8, (try rows(self, arena.allocator()))[0].binding, note));
    const count = pane_ops.activePane(self).terms.items.len;
    accept(self);
    try testing.expect(!self.chrome_host.past_sessions.open);
    try testing.expectEqual(count, pane_ops.activePane(self).terms.items.len);
    // 같은 번호라도 다른 AI 의 것이면 그 대화가 아니다.
    term.agent_kind = .claude;
    try testing.expect(openSurface(self, &self.past_sessions.records.items[1]) == null);
}

test "past conversations: 시작한 폴더와 작업 폴더를 가려낸다" {
    const a = testing.allocator;
    var record = try sample(a, .claude, "x", "t", "/w/my shop/src/deep", "/h/.claude/projects/-w-my-shop/x.jsonl", 0);
    defer record.deinit(a);
    try testing.expectEqualStrings("/w/my shop", startFolder(&record)); // 하위 폴더에서 끝났어도 시작한 곳
    record.parsed.provider = .codex;
    try testing.expectEqualStrings("/w/my shop/src/deep", startFolder(&record));
    var moved = try sample(a, .claude, "x", "t", "/elsewhere", "/h/.claude/projects/-w-my-shop/x.jsonl", 0);
    defer moved.deinit(a);
    try testing.expectEqualStrings("/elsewhere", startFolder(&moved)); // 맞는 곳이 없으면 기록 그대로

    try testing.expectEqualStrings("/w/shop.tasks/docs", taskFolderIn("/w/shop.tasks/docs/a/b").?);
    try testing.expect(taskFolderIn("/w/shop/docs") == null);
    try testing.expect(taskFolderIn("/w/shop.tasks/") == null);
    try testing.expectEqualStrings("shop", projectName("", "/w/shop.tasks/docs"));
    try testing.expectEqualStrings("shop", projectName("/w/shop", "/w/shop/web"));
    try testing.expectEqualStrings("web", projectName("/w/other", "/w/shop/web"));
}
