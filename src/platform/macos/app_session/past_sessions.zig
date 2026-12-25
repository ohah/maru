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
    /// `shown` 앞쪽에서 지금 프로젝트의 대화가 몇인가.
    here: usize = 0,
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
    state.here = 0;
    state.shown.ensureTotalCapacity(self.allocator, state.records.items.len) catch return picker.setResultCount(0);
    for ([_]bool{ true, false }) |here| for (state.records.items, 0..) |*record, i| {
        if (inProject(state.project(), record.parsed.cwd) != here or !matches(record, picker.input.query.items)) continue;
        state.shown.appendAssumeCapacity(i);
        if (here) state.here += 1;
    };
    picker.setResultCount(state.shown.items.len);
    state.followed = null;
    picker.selected = if (keep) |index| std.mem.indexOfScalar(usize, state.shown.items, index) orelse 0 else 0;
    if (picker.selected == 0) state.scroll = .{};
}

// ── 줄 ──

/// 구르는 줄 하나. 고르는 것은 대화뿐이다 — 위아래 키는 `shown` 의 자리를 옮기므로 나머지를 저절로 건너뛴다.
const Line = union(enum) {
    /// 묶음 제목(참 = 이 프로젝트). 두 묶음이 다 있을 때만 선다.
    heading: bool,
    /// `shown` 의 자리.
    talk: usize,
    /// 고른 대화 바로 아래 — 마지막으로 시킨 말.
    said,
};

/// 목록 아래에 붙박인 줄: 빈 줄과 키 안내.
pub const footer_rows = 2;

fn split(state: *const State) bool {
    return state.here > 0 and state.here < state.shown.items.len;
}

/// 구르는 줄이 모두 몇인가. 휠·막대도 이 수로 센다(`scroll.zig` `listOverlayTotal`).
pub fn lineCount(self: *const AppSession) usize {
    const state = &self.past_sessions;
    if (state.shown.items.len == 0) return 0;
    return state.shown.items.len + 1 + @as(usize, if (split(state)) 2 else 0);
}

/// `shown` 의 `i` 번째 대화가 선 줄.
fn lineOf(self: *const AppSession, i: usize) usize {
    const state = &self.past_sessions;
    const headings: usize = if (!split(state)) 0 else if (i < state.here) 1 else 2;
    return i + headings + @intFromBool(i > self.chrome_host.past_sessions.selected);
}

fn lineAt(self: *const AppSession, line: usize) Line {
    const state = &self.past_sessions;
    const said = lineOf(self, self.chrome_host.past_sessions.selected) + 1;
    if (line == said) return .said;
    const at = line - @intFromBool(line > said);
    if (!split(state)) return .{ .talk = at };
    if (at == 0) return .{ .heading = true };
    if (at == state.here + 1) return .{ .heading = false };
    return .{ .talk = at - @as(usize, if (at <= state.here) 1 else 2) };
}

/// 보이는 첫 줄.
fn firstLine(self: *const AppSession, ch: u32) usize {
    return @min(self.past_sessions.scroll.offset_y_px / @max(ch, 1), lineCount(self) -| palette.max_visible);
}

/// 고른 것이 바뀌었으면 그 아래 말까지 보이게 굴린다. 묶음의 첫 대화면 제목도 함께 — 휠로 굴려 둔 자리는 그대로 둔다.
pub fn follow(self: *AppSession) void {
    const state = &self.past_sessions;
    const selected = self.chrome_host.past_sessions.selected;
    if (state.followed == selected or state.shown.items.len == 0) return;
    state.followed = selected;
    const line = lineOf(self, selected);
    const top = if (line > 0 and lineAt(self, line - 1) == .heading) line - 1 else line;
    const ch = @max(self.cell_height_px, 1);
    var first = firstLine(self, ch);
    for ([_]usize{ line + 1, top }) |must| first = overlay_input.windowStart(lineCount(self), palette.max_visible, must, first);
    state.scroll.offset_y_px = @intCast(first * ch);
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

/// 고르면 일어날 일. 화면에 적는 말과 `accept` 가 하는 일이 갈리지 않게 여기서 함께 정한다.
const Outcome = union(enum) {
    /// 이미 열려 있다 — 그 터미널로 간다. 같은 대화를 둘이 쓰지 않게.
    go: u64,
    /// 제 폴더에서 잇는다.
    here,
    /// 닫으면서 지운 작업 폴더를 되살린 뒤 잇는다.
    revive: []const u8,
    /// 폴더가 없어 홈에서 연다. Codex 는 어디서든 이어지고, Claude 는 시작한 폴더에서만 대화를 찾는다.
    home,
    lost,

    fn note(self: Outcome) []const u8 {
        return switch (self) {
            .go => i18n.t(.past_open),
            .here => "",
            .revive => i18n.t(.past_revive),
            .home => i18n.t(.past_home),
            .lost => i18n.t(.past_folder_gone),
        };
    }

    fn action(self: Outcome) []const u8 {
        return i18n.t(switch (self) {
            .go => .past_do_go,
            .here => .past_do_continue,
            .revive => .past_do_revive,
            .home => .past_do_home,
            .lost => .past_do_lost,
        });
    }
};

/// `standing` = 시작한 폴더가 있다.
fn outcome(self: *const AppSession, record: *const Record, standing: bool) Outcome {
    if (openSurface(self, record)) |surface| return .{ .go = surface };
    if (standing) return .here;
    if (taskFolderIn(record.parsed.cwd)) |folder| return .{ .revive = folder };
    return if (record.parsed.provider == .codex) .home else .lost;
}

/// 그릴 때는 훑으면서(작업 스레드) 본 것을 믿고, 없던 것만 다시 본다 — 마지막에 선 하위 폴더만 사라졌을 수 있다.
fn expected(self: *const AppSession, record: *const Record) Outcome {
    return outcome(self, record, record.parsed.cwd_canonical or exists(startFolder(record)));
}

/// 고른 대화를 잇는다.
pub fn accept(self: *AppSession) void {
    const state = &self.past_sessions;
    const selected = self.chrome_host.past_sessions.selected;
    if (selected >= state.shown.items.len) return;
    const record = &state.records.items[state.shown.items[selected]];
    closed(self);
    const next = outcome(self, record, exists(startFolder(record)));
    if (next == .go) {
        _ = @import("task_list.zig").openTask(self, next.go);
        return;
    }
    if (self.tabsBlocked()) return;
    if (next == .revive) return reopen(self, record, next.revive);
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

/// 대화를 누르면 고르고 바로 잇는다(그 아래 말도 같은 줄이다). 보이는 패널 밖이면 닫는다(다른 피커와 같다).
pub fn click(self: *AppSession, x: f64, y: f64) void {
    const props = self.buildChromeProps();
    const layout = overlay_input.panelLayout(props) orelse return;
    const count = @min(lineCount(self), palette.max_visible);
    switch (palette.panelHit(props, count + footer_rows, x, y) orelse return) {
        .outside => closed(self),
        .panel => {},
        .row => |row| if (row < count) {
            switch (lineAt(self, firstLine(self, layout.ch) + row)) {
                .heading => return,
                .talk => |i| self.chrome_host.past_sessions.selected = i,
                .said => {},
            }
            accept(self);
            self.swallow_multi_click = true; // 같은 겹클릭의 둘째 누름이 이은 터미널로 새지 않게
        },
    }
}

/// 묶음 제목과 `✶ 제목 ……… shop · 3시간 전` 줄들, 고른 대화 바로 아래에 마지막으로 시킨 말, 맨 아래에 키 안내.
pub fn rows(self: *AppSession, arena: std.mem.Allocator) ![]palette.Row {
    const state = &self.past_sessions;
    const picker = &self.chrome_host.past_sessions;
    const found = state.shown.items.len > 0;
    picker.prompt = i18n.t(if (found) .past_prompt else if (state.loading) .past_scanning else if (state.records.items.len == 0) .past_none else .past_no_match);
    const props = self.buildChromeProps();
    const layout = overlay_input.panelLayout(props) orelse return &.{};
    // 스크롤바 자리와 양 끝 여백을 뺀 폭(`palette.view` 와 같은 셈).
    const wide = layout.panel_cols -| (std.math.divCeil(u32, props.metrics.overlay_scroll_gutter_px, layout.cw) catch 0) -| 3;
    const count = @min(lineCount(self), palette.max_visible);
    const result = try arena.alloc(palette.Row, count + footer_rows);
    for (result[0..count], firstLine(self, layout.ch)..) |*row, line| row.* = switch (lineAt(self, line)) {
        .heading => |here| .{ .title = try overlay_input.truncateToCols(arena, i18n.t(if (here) .past_here else .past_elsewhere), wide), .binding = "", .selected = false, .muted = true },
        .talk => |i| try talkRow(self, arena, i, wide),
        .said => .{ .title = try std.fmt.allocPrint(arena, "  {s}", .{try overlay_input.truncateToCols(arena, lastSaid(self), wide -| 2)}), .binding = "", .selected = true, .muted = true },
    };
    result[count] = .{ .title = "", .binding = "", .selected = false };
    result[count + 1] = .{ .title = try keys(arena, if (found) expected(self, &state.records.items[state.shown.items[picker.selected]]) else null, wide), .binding = "", .selected = false, .muted = true };
    return result;
}

/// 제목에 이만큼은 남긴다. 모자라면 오른쪽 글을 앞(고르면 일어날 일)부터 뺀다 — 그 말은 키 안내에도 있다.
const min_title_cols = 16;

fn talkRow(self: *AppSession, arena: std.mem.Allocator, i: usize, wide: u32) !palette.Row {
    const state = &self.past_sessions;
    const record = &state.records.items[state.shown.items[i]];
    const now = std.Io.Clock.real.now(self.io).nanoseconds;
    const age = relativeAge(now, archive_backend.lastActivityNs(record.*), try arena.alloc(u8, 48));
    const where = try std.fmt.allocPrint(arena, "{s} · {s}", .{ try overlay_input.truncateToCols(arena, projectName(state.project(), record.parsed.cwd), wide / 4), age });
    const note = expected(self, record).note();
    const all = if (note.len > 0) try std.fmt.allocPrint(arena, "{s} · {s}", .{ note, where }) else where;
    const mark = switch (record.parsed.provider) {
        .claude => "✶",
        .codex => "◆",
    };
    const room = wide -| 2; // 표시와 빈칸
    const need = @min(overlay_input.displayCols(record.parsed.title), min_title_cols) + 2; // 오른쪽 글과 두 칸 띄운다
    const side = for ([_][]const u8{ all, where, age }) |text| {
        if (need + overlay_input.displayCols(text) <= room) break text;
    } else "";
    const title_cols = if (side.len > 0) room - overlay_input.displayCols(side) - 2 else room;
    return .{
        .title = try std.fmt.allocPrint(arena, "{s} {s}", .{ mark, try overlay_input.truncateToCols(arena, record.parsed.title, title_cols) }),
        .binding = side,
        .selected = i == self.chrome_host.past_sessions.selected,
    };
}

/// 고른 대화에 마지막으로 시킨 말. 제목과 같으면 어느 폴더인지가 더 알려 준다.
fn lastSaid(self: *const AppSession) []const u8 {
    const state = &self.past_sessions;
    const chosen = &state.records.items[state.shown.items[self.chrome_host.past_sessions.selected]].parsed;
    return if (chosen.summary.len > 0 and !std.mem.eql(u8, chosen.summary, chosen.title)) chosen.summary else chosen.cwd;
}

/// `↵ 이어서 하기 · esc 닫기`. 좁으면 esc 를, 그다음 괄호 안의 덧말을 뺀다 — 무엇이 일어날지가 먼저다.
fn keys(arena: std.mem.Allocator, next: ?Outcome, wide: u32) ![]const u8 {
    const close = i18n.t(.past_key_close);
    const what = next orelse return overlay_input.truncateToCols(arena, close, wide); // 고를 것이 없다
    const pick = try std.fmt.allocPrint(arena, "↵ {s}", .{what.action()});
    const short = pick[0 .. std.mem.indexOf(u8, pick, " (") orelse pick.len];
    return for ([_][]const u8{ try std.fmt.allocPrint(arena, "{s} · {s}", .{ pick, close }), pick }) |text| {
        if (overlay_input.displayCols(text) <= wide) break text;
    } else overlay_input.truncateToCols(arena, short, wide);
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

fn expectTitles(got: []const palette.Row, want: []const []const u8) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |title, row| try testing.expectEqualStrings(title, row.title);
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
    try expectTitles(shown, &.{ "이 프로젝트", "◆ 문서 정리", "  마지막으로 시킨 말", "✶ 결제 버그", "다른 프로젝트", "✶ 로그인 고치기", "◆ shop 이름 바꾸기", "", "↵ 이어서 하기 · esc 닫기" });
    try testing.expectEqualStrings("shop · 5분 전", shown[1].binding);
    try testing.expectEqualStrings("shop · 1시간 전", shown[3].binding);
    // 고른 대화와 그 말은 한 띠다. 나머지는 흐리거나 띠가 없다.
    for (shown, 0..) |row, i| {
        try testing.expectEqual(i == 1 or i == 2, row.selected);
        try testing.expectEqual(row.binding.len == 0 and row.title.len > 0, row.muted);
    }

    picker.selected = 2;
    try picker.input.query.appendSlice(a, "shop CODEX");
    recompute(self);
    try testing.expectEqualSlices(usize, &.{ 1, 3 }, state.shown.items);
    try testing.expectEqual(@as(usize, 0), picker.selected);
    try testing.expectEqualStrings("이 프로젝트", (try rows(self, arena.allocator()))[0].title); // 거르는 중에도 묶는다
    picker.input.query.clearRetainingCapacity();
    try picker.input.query.appendSlice(a, "결제");
    recompute(self);
    try expectTitles(try rows(self, arena.allocator()), &.{ "✶ 결제 버그", "  마지막으로 시킨 말", "", "↵ 이어서 하기 · esc 닫기" }); // 한쪽뿐이면 제목이 없다
    picker.input.query.clearRetainingCapacity();
    try picker.input.query.appendSlice(a, "없는 말");
    recompute(self);
    try expectTitles(try rows(self, arena.allocator()), &.{ "", "esc 닫기" });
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
    const shown = try rows(self, arena.allocator());
    try testing.expect(std.mem.startsWith(u8, shown[1].binding, i18n.t(.past_open)));
    try testing.expect(std.mem.indexOf(u8, shown[shown.len - 1].title, i18n.t(.past_do_go)) != null); // Enter 가 무엇을 할지 미리 말한다
    const count = pane_ops.activePane(self).terms.items.len;
    accept(self);
    try testing.expect(!self.chrome_host.past_sessions.open);
    try testing.expectEqual(count, pane_ops.activePane(self).terms.items.len);
    // 같은 번호라도 다른 AI 의 것이면 그 대화가 아니다.
    term.agent_kind = .claude;
    try testing.expect(openSurface(self, &self.past_sessions.records.items[1]) == null);
}

test "past conversations: 폴더가 없는 대화는 고르면 일어날 일을 적는다" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const a = testing.allocator;
    const lang = i18n.lang();
    defer i18n.setLang(lang);
    const self = try testSession(a);
    defer a.destroy(self);
    defer self.deinit();
    i18n.setLang(.ko);
    const state = &self.past_sessions;
    const picker = &self.chrome_host.past_sessions;
    for (state.records.items) |*record| record.parsed.cwd_canonical = false; // 네 폴더 모두 디스크에 없다
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    // `shown` 의 차례: 작업 폴더(codex) · 저장소 안(claude) · 다른 곳(claude) · 다른 곳(codex)
    for ([_][2][]const u8{
        .{ "폴더 되살려 이어요 · shop · 5분 전", "↵ 폴더 되살려 이어서 하기 · esc 닫기" },
        .{ "폴더 없음 · shop · 1시간 전", "↵ 홈 폴더에서 열기 (안 이어질 수 있음) · esc 닫기" },
        .{ "폴더 없음 · other · 1분 전", "↵ 홈 폴더에서 열기 (안 이어질 수 있음) · esc 닫기" },
        .{ "홈에서 이어요 · shopping · 3일 전", "↵ 홈 폴더에서 이어서 하기 · esc 닫기" },
    }, 0..) |want, i| {
        picker.selected = i;
        const shown = try rows(self, arena.allocator());
        try testing.expectEqualStrings(want[0], shown[lineOf(self, i)].binding);
        try testing.expectEqualStrings(want[1], shown[shown.len - 1].title);
    }
    // 마지막에 선 하위 폴더만 사라졌고 시작한 폴더는 있다 — 그냥 이어진다.
    const record = &state.records.items[2];
    a.free(record.source_path);
    record.source_path = try a.dupe(u8, "/h/.claude/projects/-usr/x.jsonl");
    a.free(record.parsed.cwd);
    record.parsed.cwd = try a.dupe(u8, "/usr/사라진 폴더");
    try testing.expect(expected(self, record) == .here);
}

test "past conversations: 위아래 키는 제목을 건너뛰고, 고른 대화의 말과 묶음 제목까지 보이게 구른다" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const a = testing.allocator;
    const self = try testSession(a);
    defer a.destroy(self);
    defer self.deinit();
    const state = &self.past_sessions;
    const picker = &self.chrome_host.past_sessions;
    for (0..12) |i| try state.records.append(a, try sample(a, .claude, "more", "이어진 일", if (i < 6) "/w/shop" else "/w/other", "/h/x.jsonl", 200));
    recompute(self);
    const total = state.shown.items.len;
    try testing.expectEqual(@as(usize, 16), total);
    try testing.expectEqual(@as(usize, 8), state.here);
    try testing.expectEqual(total + 3, lineCount(self));
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    // 끝까지 내려갔다가 다시 올라온다.
    for (0..2 * total) |step| {
        const at = if (step < total) step else 2 * total - 1 - step;
        try testing.expectEqual(at, picker.selected);
        follow(self);
        const shown = try rows(self, arena.allocator());
        try testing.expectEqual(palette.max_visible + footer_rows, shown.len);
        const first = firstLine(self, self.cell_height_px);
        const line = lineOf(self, at) - first;
        try testing.expect(shown[line].selected and shown[line].binding.len > 0);
        try testing.expect(shown[line + 1].selected and shown[line + 1].muted); // 바로 아래가 그 대화의 말이다
        var bands: usize = 0;
        for (shown) |row| bands += @intFromBool(row.selected);
        try testing.expectEqual(@as(usize, 2), bands);
        if (at == 0 or at == state.here) try testing.expect(lineAt(self, first + line - 1) == .heading);
        // 줄 번호와 자리는 서로의 역이다.
        for (0..total) |i| try testing.expectEqual(i, lineAt(self, lineOf(self, i)).talk);
        _ = try self.handleKeyEvent(.{ .key = if (step + 1 < total) .arrow_down else .arrow_up, .modifiers = .{} });
        if (step + 1 == total) picker.selected = total - 1;
    }
    try testing.expectEqual(@as(usize, 0), firstLine(self, self.cell_height_px)); // 맨 위에서는 제목까지 보인다

    // 휠은 줄로 구르고(제목·말도 센다), 고른 것이 그대로면 되돌리지 않는다.
    try testing.expect(@import("scroll.zig").scrollOverlayByLines(self, -100));
    follow(self);
    try testing.expectEqual(lineCount(self) - palette.max_visible, firstLine(self, self.cell_height_px));
}

test "past conversations: 누른 줄이 그 대화이고, 제목과 안내는 눌러도 그대로다" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const a = testing.allocator;
    const self = try testSession(a);
    defer a.destroy(self);
    defer self.deinit();
    const picker = &self.chrome_host.past_sessions;
    const term = @import("pane.zig").activePane(self).activeTerm();
    const layout = overlay_input.panelLayout(self.buildChromeProps()).?;
    const press = struct {
        fn f(session: *AppSession, l: overlay_input.PanelLayout, row: usize) void {
            click(session, @floatFromInt(l.x + 40), @floatFromInt(l.y + @as(i32, @intCast((1 + row) * l.ch + l.ch / 2))));
        }
    }.f;
    // 제목 둘 · 빈 줄 · 키 안내
    for ([_]usize{ 0, 4, 7, 8 }) |row| {
        press(self, layout, row);
        try testing.expect(picker.open and picker.selected == 0);
    }
    // 셋째 대화(다른 프로젝트)와, 고른 대화의 말. 열려 있는 대화로 두어 새 터미널을 띄우지 않는다.
    for ([_]struct { usize, []const u8, @TypeOf(term.agent_kind), usize }{ .{ 5, "aaaa", .claude, 2 }, .{ 2, "bbbb", .codex, 0 } }) |case| {
        term.agent_kind = case[2];
        term.hook.transcript.setIdentity(case[1]);
        if (!picker.open) open(self);
        @memcpy(self.past_sessions.project_buf[0.."/w/shop".len], "/w/shop");
        self.past_sessions.project_len = "/w/shop".len;
        recompute(self);
        press(self, layout, case[0]);
        try testing.expect(!picker.open);
        try testing.expectEqual(case[3], picker.selected);
    }
}

test "past conversations: 좁은 창에서도 글이 제 칸을 넘지 않고, 제목이 먼저 남는다" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const a = testing.allocator;
    const lang = i18n.lang();
    defer i18n.setLang(lang);
    const self = try testSession(a);
    defer a.destroy(self);
    defer self.deinit();
    for (self.past_sessions.records.items) |*record| record.parsed.cwd_canonical = false;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    for ([_]i18n.Lang{ .ko, .en }) |l| for ([_]u32{ 1400, 960, 640, 480, 320 }) |w| {
        _ = try self.resize(w, 600, 1000);
        i18n.setLang(l);
        const props = self.buildChromeProps();
        const layout = overlay_input.panelLayout(props).?;
        const room = layout.panel_cols - 2; // 줄은 두 칸 들여 쓴다
        for (0..4) |i| {
            self.chrome_host.past_sessions.selected = i;
            const shown = try rows(self, arena.allocator());
            for (shown) |row| {
                const title = overlay_input.displayCols(row.title);
                const side = overlay_input.displayCols(row.binding);
                try testing.expect(title + side + @intFromBool(side > 0) <= room);
            }
            // 이만큼만 되어도 고르면 일어날 일과 제목은 온전하다.
            if (layout.panel_cols >= 30) for ([_]usize{ lineOf(self, i), shown.len - 1 }) |line| {
                try testing.expect(std.mem.indexOf(u8, shown[line].title, "…") == null);
            };
        }
    };
}

test "past conversations: 이은 터미널의 탭은 그 대화의 제목이고, 붙인 이름과 Claude 의 요약이 이긴다" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const a = testing.allocator;
    const self = try testSession(a);
    defer a.destroy(self);
    defer self.deinit();
    const term = @import("pane.zig").activePane(self).activeTerm();
    const label = root.termLabel;
    term.task.setTitle("결제 버그 찾기");
    try testing.expect(!std.mem.eql(u8, "결제 버그 찾기", label(term))); // 잇지 않은 터미널은 그대로
    term.task.launched = true;
    term.agent_kind = .codex;
    term.auto_title.clearRetainingCapacity();
    try term.auto_title.appendSlice(a, "shop"); // Codex 는 폴더 이름을 낸다
    try testing.expectEqualStrings("결제 버그 찾기", label(term));
    term.agent_kind = .claude;
    for ([_][2][]const u8{ .{ "✳ Claude Code", "결제 버그 찾기" }, .{ "", "결제 버그 찾기" }, .{ "✳ 영수증 화면 고치기", "✳ 영수증 화면 고치기" } }) |case| {
        term.auto_title.clearRetainingCapacity();
        try term.auto_title.appendSlice(a, case[0]);
        try testing.expectEqualStrings(case[1], label(term));
    }
    term.auto_title.clearRetainingCapacity();
    term.task.prompted = true; // 할 일을 적어 띄운 새 작업은 카드가 그 이름을 든다
    try testing.expect(!std.mem.eql(u8, "결제 버그 찾기", label(term)));
    term.task.prompted = false;
    term.surface.custom_name = try a.dupe(u8, "내 이름");
    try testing.expectEqualStrings("내 이름", label(term));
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
