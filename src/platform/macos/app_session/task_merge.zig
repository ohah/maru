//! 작업의 결과(갈라진 뒤 바뀐 것)를 살펴 보이고, 고른 대로 합친다. 스크립트와 그 답을 읽는 규칙은 `maru.session.task_merge` 에 있다.
//!
//! git 은 모두 작업 스레드에서 돈다(`format_process`). 화면 갱신마다 부르지 않는다 — 작업이 멈췄을 때, 그 작업을 열 때, 「변경」 도크가 새로
//! 읽었을 때, 「합치기」를 눌렀을 때뿐이고 한 번에 하나다. PR 이 합쳐졌는지는 그때와 앱으로 돌아올 때 GitHub 에 묻는다 — 올린 작업만, 작업마다
//! 1 분에 한 번까지. 계약: docs/task-list.md 「결과와 합치기」.
const std = @import("std");
const maru = @import("maru");
const root = @import("../app_session.zig");
const dock_ops = @import("dock.zig");
const format_process = @import("../format_process.zig");
const git_backend = @import("../git_backend.zig");
const git_ops = @import("git.zig");
const lsp_client = @import("editor/lsp.zig");
const lsp_process = @import("../lsp_process.zig");
const scm_dock = @import("scm_dock.zig");
const settings_ops = @import("settings.zig");
const task_launch = @import("task_launch.zig");
const task_chief = @import("task_chief.zig");
const task_list = @import("task_list.zig");
const term_ops = @import("term.zig");
const pure = maru.session.task_merge;
const git_command = maru.session.git_command;
const i18n = maru.i18n;
const c = maru.chrome.components.task_list;
const dock_types = maru.chrome.components.scm_dock.types;
const AppSession = root.AppSession;
const Term = root.Term;
const PathBuf = [std.fs.max_path_bytes]u8;

/// AI 가 멈춘 뒤 이만큼 지나 살핀다 — 화면으로 읽는 상태는 잠깐씩 흔들린다.
const quiet_ms = 400;
/// 도크가 보이는 동안 AI 가 계속 고치면 도크도 계속 새로 읽는다. 그때 이보다 자주 살피지 않는다.
const dock_every_ms = 2000;
const survey_timeout_ms = 60 * 1000;
/// 훅이 시험을 다 돌릴 수도 있다 — 중간에 끊으면 합치다 만 저장소가 남아 넉넉히 준다.
const finish_timeout_ms = 30 * 60 * 1000;
const environment_wait_ms = 15 * 1000;
const max_dock_files = 400;
/// 같은 작업의 PR 을 다시 묻기까지. 답을 못 들었으면(로그인·네트워크) 더 오래 쉰다 — GitHub 의 한도는 사용자의 것이다.
const pr_every_ms = 60 * 1000;
const pr_retry_ms = 10 * 60 * 1000;
const pr_timeout_ms = 20 * 1000;

/// 작업(터미널) 하나의 결과.
const Entry = struct {
    key: u64,
    /// 이때가 되면 살핀다. null = 살필 것이 없다.
    due_ms: ?u64 = null,
    surveyed_ms: u64 = 0,
    stopped: bool = false,
    seen: bool = true,
    /// 도크에 이미 알린 비교 기준의 지문.
    dock_base: u64 = 0,
    /// 심링크를 푼 작업 폴더와, 도크가 부르는 같은 폴더의 이름(심링크를 안 풀었다).
    folder: []u8 = &.{},
    dock_name: []u8 = &.{},
    output: []u8 = &.{},
    /// 글은 `output` 을 빌린다.
    survey: ?pure.Survey = null,
    /// 마지막 합치기가 어떻게 끝났나 — 띠가 다음 할 일을 보인다. 그 AI 가 다시 일하거나 바뀐 것이 달라지면 지운다.
    ended: enum { none, landed, pr_landed, conflict } = .none,
    /// 충돌했을 때 바뀐 것의 지문. 사용자가 손으로 풀거나 더 고치면 달라진다.
    ended_at: u64 = 0,
    /// PR 이 합쳐졌는지 물을 차례인가, 언제부터 물어도 되나, 합쳐졌다고 들은 커밋.
    pr_due: bool = false,
    pr_after_ms: u64 = 0,
    pr_landed: Commit = .{},

    fn clear(self: *Entry, a: std.mem.Allocator) void {
        for ([_]*[]u8{ &self.folder, &self.dock_name, &self.output }) |slot| {
            a.free(slot.*);
            slot.* = &.{};
        }
        self.survey = null;
    }
    /// 보일 결과. 바뀐 것이 없으면 없다.
    fn result(self: *const Entry) ?*const pure.Survey {
        const survey = if (self.survey) |*value| value else return null;
        return if (survey.files > 0) survey else null;
    }
    /// 다른 길로 합쳐졌으면 그렇게 적는다 — GitHub 에서 합쳤거나, 스쿼시·리베이스로 합친 것을 받았다. 저장 안 한 일이 있으면 아니다.
    fn settle(self: *Entry) void {
        const survey = self.survey orelse return;
        self.ended = if (survey.inside) .landed else if (survey.loose == 0 and self.pr_landed.is(survey.head)) .pr_landed else return;
    }
    fn shape(self: *const Entry) u64 {
        const survey = self.result() orelse return 0;
        var h = std.hash.Wyhash.init(0);
        for ([_]u64{ survey.files, survey.added, survey.removed }) |v| h.update(std.mem.asBytes(&v));
        h.update(survey.fork);
        return h.final();
    }
};

/// 커밋 하나의 이름(sha1·sha256).
pub const Commit = struct {
    buf: [64]u8 = undefined,
    len: usize = 0,

    fn of(text: []const u8) Commit {
        var commit: Commit = .{ .len = text.len };
        if (text.len > commit.buf.len) return .{};
        @memcpy(commit.buf[0..text.len], text);
        return commit;
    }
    fn is(self: *const Commit, text: []const u8) bool {
        return self.len > 0 and std.mem.eql(u8, self.buf[0..self.len], text);
    }
    pub fn name(self: *const Commit) []const u8 {
        return self.buf[0..self.len];
    }
};

const Menu = struct {
    arena: std.heap.ArenaAllocator,
    key: u64,
    survey: pure.Survey,
    folder: []const u8,
    gh: []const u8,
    choices: [3]pure.Choice = undefined,
    count: usize = 0,
    /// 앞의 고를 수 없는 줄 수.
    headers: usize = 0,
    /// 이 목록이 지금 떠 있는 것인지 — 메뉴들이 한 버퍼를 나눠 써서, 다른 것이 열리면 첫 글이 바뀐다.
    first: [*]const u8 = undefined,
};
const Finishing = struct {
    job: u64,
    key: u64,
    /// 맡긴 총괄의 터미널(0 = 사용자가 직접) — 결과를 그에게 말하고, 합쳤으면 닫을 수 있다.
    lead: u64 = 0,
    /// 미리 맡겨 둔 것이다 — 창을 띄우지 않고 알림으로 말한다. 사용자는 다른 일을 하는 중이다.
    quiet: bool = false,
    close: bool = false,
    choice: pure.Choice,
    base: []u8,
    title: []u8,
    repo: []u8,

    fn deinit(self: Finishing, a: std.mem.Allocator) void {
        for ([_][]u8{ self.base, self.title, self.repo }) |text| a.free(text);
    }
};

pub const State = struct {
    entries: std.ArrayList(Entry) = .empty,
    survey: ?struct { job: u64, key: u64 } = null,
    finishing: ?Finishing = null,
    /// GitHub 에 묻는 중인 작업과 그 커밋.
    pr: ?struct { job: u64, key: u64, head: Commit } = null,
    /// 이 창이 앞에 있었나 — 돌아온 것을 안다.
    focused: bool = false,
    menu: ?Menu = null,
    /// 「합치기」를 눌러 새로 살피는 중인 작업과 목록을 띄울 자리.
    wanted: ?struct { key: u64, x: i32, y: i32, at_ms: u64 } = null,
    /// 총괄이 맡겨 새로 살피는 중인 마무리. 목록을 띄우지 않고 바로 한다.
    ordered: ?struct { key: u64, choice: pure.Choice, close: bool, at_ms: u64 } = null,
    dock_folded: bool = false,
    /// 묶음에서 마지막으로 연 파일(그 작업의 몇 번째).
    dock_selected: ?struct { key: u64, index: u32 } = null,
    /// 도크의 어느 읽기까지 따라 살폈나.
    dock_request: u64 = 0,

    pub fn deinit(self: *State, a: std.mem.Allocator) void {
        for (self.entries.items) |*entry| entry.clear(a);
        self.entries.deinit(a);
        if (self.survey) |s| format_process.abandon(s.job);
        if (self.pr) |p| format_process.abandon(p.job);
        // 합치기는 끊지 않는다 — 띄운 git 은 제 일을 마친다. 답만 안 듣는다.
        if (self.finishing) |f| {
            format_process.abandon(f.job);
            f.deinit(a);
        }
        if (self.menu) |*menu| menu.arena.deinit();
        self.* = undefined;
    }
};

// ── 살피기 ──

/// tick 이 부른다.
pub fn pump(self: *AppSession) void {
    takeFinish(self);
    takeSurvey(self);
    noteTerms(self);
    followDock(self);
    startSurvey(self);
    takePr(self);
    askPr(self);
    openWanted(self);
    runOrdered(self);
}

/// 새 폴더의 결과를 볼 만한 터미널인가 — AI 가 떠 있거나, 새 작업의 AI 가 떴다가 꺼졌다.
pub fn hasAgent(term: *const Term) bool {
    return term.kind == .terminal and (term.agent_kind != .none or (term.task.launched and term.task.ran));
}
/// 제 폴더에서 도는 것으로 보이나 — 카드에 단추를 둘지만 정한다(그릴 때마다 부르므로 디스크를 보지 않는다). 진짜 확인은 `order` 가 한다.
pub fn mayMerge(self: *AppSession, term: *Term) bool {
    var buf: PathBuf = undefined;
    const cwd = git_ops.termCwdForDisplay(self, term, &buf) orelse return false;
    return !root.termCwdIsRemote(term) and std.mem.indexOf(u8, cwd, maru.session.task_launch.container_suffix ++ "/") != null;
}
/// 하던 일이 없나. 승인을 기다리는 것은 일하는 **도중**이다 — 그때의 폴더는 반쯤 고친 것이다.
fn isResting(term: *const Term) bool {
    return hasAgent(term) and (term.agent_kind == .none or (term.agent_state != .running and term.agent_state != .blocked));
}

fn noteTerms(self: *AppSession) void {
    const state = &self.task_merge;
    const now = root.monotonicMs();
    for (state.entries.items) |*entry| entry.seen = false;
    for (self.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        const stopped = isResting(term);
        const entry = entryOf(self, term.surface.id) orelse new: {
            if (!stopped or term.task.settled) continue;
            break :new addEntry(self, term.surface.id) orelse continue;
        };
        entry.seen = true;
        if (stopped and !entry.stopped and !term.task.settled) entry.due_ms = now + quiet_ms;
        entry.stopped = stopped;
        if (!stopped) entry.ended = .none;
    };
    var i = state.entries.items.len;
    while (i > 0) {
        i -= 1;
        if (state.entries.items[i].seen) continue;
        state.entries.items[i].clear(self.allocator);
        _ = state.entries.swapRemove(i);
    }
}

fn entryOf(self: *AppSession, key: u64) ?*Entry {
    for (self.task_merge.entries.items) |*entry| if (entry.key == key) return entry;
    return null;
}
/// 이 작업의 커밋이 다 합쳐졌다고 **지금 커밋을 두고** 확인했으면 그 커밋, 아니면 빈 것. 띠의 글(`ended`)은 근거가 되지 않는다 —
/// 방금 우리가 합친 것도 그렇게 적는데, 그때의 `survey` 는 합치기 전 것이다.
pub fn landed(self: *AppSession, key: u64) Commit {
    const entry = entryOf(self, key) orelse return .{};
    const survey = entry.survey orelse return .{};
    return if (survey.inside or entry.pr_landed.is(survey.head)) .of(survey.head) else .{};
}
fn addEntry(self: *AppSession, key: u64) ?*Entry {
    self.task_merge.entries.append(self.allocator, .{ .key = key }) catch return null;
    return &self.task_merge.entries.items[self.task_merge.entries.items.len - 1];
}

/// 이 작업을 곧 다시 살핀다(그 작업을 열었다 · 합쳤다).
pub fn touch(self: *AppSession, key: u64) void {
    const term = termOf(self, key) orelse return;
    if (!hasAgent(term)) return;
    const entry = entryOf(self, key) orelse addEntry(self, key) orelse return;
    entry.due_ms = root.monotonicMs();
}

/// 「변경」 도크가 작업 폴더를 새로 읽었으면 위 묶음도 따라간다.
fn followDock(self: *AppSession) void {
    const state = &self.task_merge;
    if (self.dock.view != .source_control or !dock_ops.dockVisible(self)) return;
    const read = self.git_result orelse return;
    if (read.request_id == state.dock_request) return;
    state.dock_request = read.request_id;
    const entry = dockEntry(self) orelse {
        const term = term_ops.cwdSourceTerm(self) orelse return;
        return touch(self, term.surface.id);
    };
    entry.due_ms = @max(root.monotonicMs(), entry.surveyed_ms + dock_every_ms);
}

fn startSurvey(self: *AppSession) void {
    const state = &self.task_merge;
    if (state.survey != null or state.finishing != null) return; // 합치는 중에 살피면 하다 만 것을 센다
    const now = root.monotonicMs();
    for (state.entries.items) |*entry| {
        if (entry.due_ms == null or entry.due_ms.? > now) continue;
        entry.due_ms = null;
        const term = termOf(self, entry.key) orelse continue;
        var folder_buf: PathBuf = undefined;
        const folder = task_launch.taskFolder(self, term, &folder_buf) orelse {
            entry.clear(self.allocator);
            continue;
        };
        const repo = maru.session.task_launch.repoForFolder(folder).?; // `taskFolder` 가 이 모양만 낸다
        var git_buf: PathBuf = undefined;
        const git = git_backend.locate(&git_buf) orelse return;
        // 읽기는 저장소 설정이 시키는 프로그램을 돌리지 않는다(`git_command.config_overrides`).
        const args = [_][]const u8{ repo, folder, git } ++ git_command.config_overrides;
        const job = launch(repo, pure.survey_script, &args, &.{"GIT_NO_LAZY_FETCH=1"}, null, survey_timeout_ms) orelse return;
        entry.surveyed_ms = now;
        state.survey = .{ .job = job, .key = entry.key };
        var cwd_buf: PathBuf = undefined;
        var root_buf: PathBuf = undefined;
        const named = if (git_ops.termCwd(self, term, &cwd_buf)) |cwd| AppSession.repoRootFor(cwd, &root_buf) else null;
        remember(self, &entry.folder, folder);
        remember(self, &entry.dock_name, named orelse folder);
        return;
    }
}

fn remember(self: *AppSession, slot: *[]u8, text: []const u8) void {
    if (std.mem.eql(u8, slot.*, text)) return;
    const owned = self.allocator.dupe(u8, text) catch return;
    self.allocator.free(slot.*);
    slot.* = owned;
}

fn takeSurvey(self: *AppSession) void {
    const state = &self.task_merge;
    const asked = state.survey orelse return;
    const result = format_process.take(asked.job) orelse return;
    defer result.deinit();
    state.survey = null;
    self.metal_dirty = true;
    const entry = entryOf(self, asked.key) orelse return;
    self.allocator.free(entry.output);
    entry.output = &.{};
    entry.survey = null;
    if (result.outcome != .exited or result.outcome.exited.code != 0) return;
    entry.output = self.allocator.dupe(u8, result.outcome.exited.stdout) catch return;
    entry.survey = pure.parse(entry.output);
    // 합친 뒤 더 고쳤으면 합쳐진 것이 아니다 — 바뀐 줄 수가 그대로여도. 아직 맞으면 `settle` 이 다시 적는다.
    switch (entry.ended) {
        .none => {},
        .landed, .pr_landed => if (entry.result() != null) {
            entry.ended = .none;
        },
        .conflict => if (entry.shape() != entry.ended_at) {
            entry.ended = .none;
        },
    }
    entry.settle();
    entry.pr_due = true;
    if (entry.result() == null) return;
    // 「합치기」를 처음 누를 때 셸 설정을 읽느라 기다리지 않게 미리 담아 둔다.
    _ = lsp_client.userEnvironment(self);
    // 도크의 `↑ ↓` 도 이 기준으로 다시 센다(`baseFor`) — 기준이 처음 정해졌거나 바뀌었을 때 한 번.
    const base = std.hash.Wyhash.hash(0, entry.survey.?.base);
    if (dockEntry(self) == entry and entry.dock_base != base) {
        entry.dock_base = base;
        self.scm_base_reread_pending = true;
    }
}

/// 올린 작업의 PR 이 합쳐졌는지 GitHub 에 묻는다. 새로 살폈을 때와 앱으로 돌아왔을 때(브라우저에서 합치고 온다)뿐이다 — 가만히 있는 동안 되풀이하지 않는다.
fn askPr(self: *AppSession) void {
    const state = &self.task_merge;
    const back = self.window_focused and !state.focused;
    state.focused = self.window_focused;
    if (back) for (state.entries.items) |*entry| {
        entry.pr_due = true;
    };
    if (state.pr != null or !self.window_focused) return;
    const now = root.monotonicMs();
    for (state.entries.items) |*entry| {
        if (!entry.pr_due or !entry.stopped or entry.pr_after_ms > now or entry.ended == .landed or entry.ended == .pr_landed) continue;
        const survey = entry.survey orelse continue;
        if (!survey.pushed or survey.loose > 0) continue;
        const repo = maru.session.task_launch.repoForFolder(entry.folder) orelse continue;
        const view = lsp_client.userEnvironment(self) orelse return; // 셸 설정을 읽는 중이다 — `gh` 가 거기 있다
        entry.pr_due = false;
        var gh_buf: PathBuf = undefined;
        const gh = lsp_process.locate("gh", view.path, &gh_buf) orelse continue;
        const args = [_][]const u8{ entry.folder, survey.branch, survey.head, gh };
        const job = launch(repo, pure.pr_script, &args, &.{ "GH_PROMPT_DISABLED=1", "GH_NO_UPDATE_NOTIFIER=1" }, view.envp, pr_timeout_ms) orelse return;
        entry.pr_after_ms = now + pr_every_ms;
        state.pr = .{ .job = job, .key = entry.key, .head = .of(survey.head) };
        return;
    }
}

fn takePr(self: *AppSession) void {
    const state = &self.task_merge;
    const asked = state.pr orelse return;
    const result = format_process.take(asked.job) orelse return;
    defer result.deinit();
    state.pr = null;
    const entry = entryOf(self, asked.key) orelse return;
    if (result.outcome != .exited or result.outcome.exited.code != 0) {
        entry.pr_after_ms = root.monotonicMs() + pr_retry_ms;
        return;
    }
    if (!std.mem.eql(u8, std.mem.trim(u8, result.outcome.exited.stdout, "\n"), "merged")) return;
    entry.pr_landed = asked.head;
    entry.settle();
    self.metal_dirty = true;
}

// ── 보이기 ──

/// 이 작업에 지금 할 수 있는 일 — 결과 띠와 우클릭 메뉴가 함께 쓴다. 고른 것은 `c.Intent` 로 실행한다(`run`).
pub const Offer = enum {
    changes,
    finish,

    pub fn label(self: Offer) [:0]const u8 {
        return i18n.t(switch (self) {
            .changes => .task_merge_changes,
            .finish => .task_merge_finish,
        });
    }
    pub fn intent(self: Offer, key: u64) c.Intent {
        return switch (self) {
            .changes => .{ .changes = key },
            .finish => .{ .finish = key },
        };
    }
};
pub fn offers(self: *AppSession, key: u64) []const Offer {
    const entry = entryOf(self, key) orelse return &.{};
    if (!entry.stopped or entry.result() == null or noteFor(self, key) != null) return &.{};
    return &.{ .changes, .finish };
}
pub fn run(self: *AppSession, offer: Offer, key: u64) void {
    switch (offer) {
        .changes => showChanges(self, key),
        .finish => askFinish(self, key),
    }
}

/// 그 작업에 지금 하고 있는 일(없으면 null).
fn noteFor(self: *AppSession, key: u64) ?[]const u8 {
    if (self.task_merge.finishing) |f| if (f.key == key) return i18n.t(if (f.choice == .merge) .task_merge_merging else .task_merge_opening_pr);
    if (self.task_merge.wanted) |w| if (w.key == key) return i18n.t(.task_merge_checking);
    return null;
}

/// 합치기가 끝난 뒤 바로 할 일. 정리는 그 AI 가 입력을 기다릴 때만 시킬 수 있다 — 아니면 보통 띠로 둔다.
fn nextStep(self: *AppSession, key: u64) ?c.Result.Next {
    const entry = entryOf(self, key) orelse return null;
    if (!entry.stopped or entry.survey == null) return null;
    const term = termOf(self, key) orelse return null;
    return switch (entry.ended) {
        .none => null,
        .landed, .pr_landed => .close,
        .conflict => if (term.agent_kind != .none and term.agent_state == .idle) .tidy else null,
    };
}
/// 「정리시키기」.
pub fn tidy(self: *AppSession, key: u64) void {
    const entry = entryOf(self, key) orelse return;
    const survey = entry.survey orelse return;
    sendTidy(self, termOf(self, key) orelse return, survey.base);
}

/// 결과 띠에 보일 것의 지문 — 다른 창의 목록이 견준다. 띠가 없으면 0.
pub fn mark(self: *AppSession, key: u64) u64 {
    if (noteFor(self, key)) |note| return std.hash.Wyhash.hash(1, note);
    if (nextStep(self, key) != null) return std.hash.Wyhash.hash(3, @tagName(entryOf(self, key).?.ended));
    if (offers(self, key).len == 0) return 0;
    const survey = entryOf(self, key).?.result().?;
    return std.hash.Wyhash.hash(2, std.mem.sliceAsBytes(&[_]u64{ survey.files, survey.added, survey.removed }));
}

/// 멈춘 작업이 바꾼 파일 수. 모르거나 없으면 null.
pub fn changedFiles(self: *AppSession, key: u64) ?u64 {
    if (offers(self, key).len == 0) return null;
    return entryOf(self, key).?.result().?.files;
}

/// 작업 줄 아래에 붙을 결과 띠. 도는 중이거나 바뀐 것이 없으면 없다.
pub fn line(self: *AppSession, a: std.mem.Allocator, key: u64, selected: bool) !?c.Line {
    if (noteFor(self, key)) |note| return .{ .result = .{ .key = key, .note = note, .selected = selected } };
    if (nextStep(self, key)) |next| {
        const entry = entryOf(self, key).?;
        const said = switch (entry.ended) {
            .pr_landed => i18n.t(.task_merge_pr_landed),
            .landed => format(a, .task_merge_landed, &.{.{ .s = entry.survey.?.base }}),
            .none, .conflict => i18n.t(.task_merge_clashed),
        };
        return .{ .result = .{ .key = key, .note = said, .next = next, .selected = selected } };
    }
    if (offers(self, key).len == 0) return null;
    const survey = entryOf(self, key).?.result().?;
    return .{ .result = .{
        .key = key,
        .files = i18n.format(try a.alloc(u8, 64), i18n.t(.task_merge_files), &.{.{ .d = survey.files }}),
        .added = pure.delta(try a.alloc(u8, 32), "+", survey.added),
        .removed = pure.delta(try a.alloc(u8, 32), "−", survey.removed),
        .selected = selected,
    } };
}

/// 그 작업으로 가면서 「변경」 도크를 연다. 맨 위 묶음이 갈라진 뒤 바뀐 것 전부다.
pub fn showChanges(self: *AppSession, key: u64) void {
    if (!task_list.openTask(self, key)) return;
    dock_ops.openDockTo(self, .source_control);
    scm_dock.selectScmTab(self, .changes);
    self.scm_scroll = .{};
    self.task_merge.dock_folded = false;
    self.metal_dirty = true;
}

/// 팔레트 「Show Task Changes」 — 지금 보고 있는 작업의 것.
pub fn showActive(self: *AppSession) void {
    if (self.tabs.items.len == 0) return;
    const term = term_ops.cwdSourceTerm(self) orelse return self.showNoticeKey(.task_merge_not_task);
    var folder_buf: PathBuf = undefined;
    if (task_launch.taskFolder(self, term, &folder_buf) == null) return self.showNoticeKey(.task_merge_not_task);
    showChanges(self, term.surface.id);
}

// ── 「변경」 도크의 묶음 ──

/// 도크가 지금 보는 저장소가 작업 폴더이면 그 작업.
fn dockEntry(self: *AppSession) ?*Entry {
    const repo = self.git_repo orelse return null;
    if (self.git_repo_dest != null) return null; // 다른 기계의 같은 경로다
    for (self.task_merge.entries.items) |*entry| {
        if (entry.survey != null and (std.mem.eql(u8, entry.dock_name, repo) or std.mem.eql(u8, entry.folder, repo))) return entry;
    }
    return null;
}

/// 작업 폴더의 비교 기준 — `origin/HEAD` 가 아니라 그 작업이 갈라져 나온 주 저장소의 브랜치다(원격이 없는 저장소도 많다). 모르면 빈 글.
pub fn baseFor(self: *AppSession, repo: []const u8) []const u8 {
    for (self.task_merge.entries.items) |entry| {
        const survey = entry.survey orelse continue;
        if (!std.mem.eql(u8, entry.dock_name, repo) and !std.mem.eql(u8, entry.folder, repo)) continue;
        return if (git_command.isSafeBaseRef(survey.base)) survey.base else "";
    }
    return "";
}

/// 그 묶음의 파일 수. 묶음이 서지 않으면 null.
pub fn dockFiles(self: *AppSession) ?u32 {
    const entry = dockEntry(self) orelse return null;
    return (entry.result() orelse return null).files;
}

/// 「변경 사항」 목록 맨 위에 설 줄들 — 갈라진 자리부터의 커밋과 저장 안 한 변경을 함께 센 파일들. 그 아래의 묶음들은 `HEAD` 와
/// 견주므로 AI 가 커밋까지 끝낸 작업에서는 빈다. 파일 줄 모양은 히스토리의 펼친 커밋과 같은 것을 쓴다.
pub fn dockItems(self: *AppSession, arena: std.mem.Allocator) []const dock_types.Item {
    const entry = dockEntry(self) orelse return &.{};
    const survey = entry.result() orelse return &.{};
    const shown = if (self.task_merge.dock_folded) 0 else @min(survey.files, max_dock_files);
    const items = arena.alloc(dock_types.Item, shown + 2) catch return &.{};
    var added: [24]u8 = undefined;
    var removed: [24]u8 = undefined;
    items[0] = .{
        .task_group = .{
            .title = format(arena, .task_merge_since, &.{.{ .s = if (survey.base.len > 0) survey.base else "HEAD" }}),
            // 수는 아랫줄에 둔다 — 도크의 기본 폭(180pt)에서 제목 옆에 두면 제목이 「mai…」로 잘린다.
            .detail = std.fmt.allocPrint(arena, "{s} · {s} {s}", .{
                format(arena, .task_merge_files, &.{.{ .d = survey.files }}),
                pure.delta(&added, "+", survey.added),
                pure.delta(&removed, "−", survey.removed),
            }) catch "",
            .expanded = !self.task_merge.dock_folded,
        },
    };
    var n: usize = 1;
    var it = survey.iterate();
    while (n <= shown) : (n += 1) {
        const file = it.next() orelse break;
        const name = std.fs.path.basename(file.path);
        items[n] = .{
            .commit_file = .{
                .index = @intCast(n - 1),
                .name = name,
                .dir = file.path[0 .. file.path.len - name.len],
                .status = scm_dock.commitFileStatus(file.letter),
                .letter = file.letter,
                .added = file.added,
                .removed = file.removed,
                .binary = file.binary,
                .has_delta = file.has_delta,
                .selected = if (self.task_merge.dock_selected) |at| at.key == entry.key and at.index == n - 1 else false,
                .from_task = true, // 누르면 `openFile` 로 온다
            },
        };
    }
    if (shown > 0 and survey.files > shown) {
        items[n] = .{ .notice = format(arena, .task_merge_more_files, &.{.{ .d = survey.files - shown }}) };
        n += 1;
    }
    return items[0..n];
}

fn format(arena: std.mem.Allocator, key: i18n.Key, args: []const i18n.Arg) []const u8 {
    return i18n.format(arena.alloc(u8, 512) catch return "", i18n.t(key), args);
}

pub fn toggleDock(self: *AppSession) void {
    self.task_merge.dock_folded = !self.task_merge.dock_folded;
    self.metal_dirty = true;
}

/// 묶음의 파일 하나 — 갈라진 커밋과 지금 파일을 견준다.
pub fn openFile(self: *AppSession, index: u32) void {
    const entry = dockEntry(self) orelse return;
    const survey = entry.result() orelse return;
    const repo = self.git_repo orelse return;
    var it = survey.iterate();
    var i: u32 = 0;
    while (it.next()) |file| : (i += 1) {
        if (i != index) continue;
        if (!maru.session.repo_path.isSafeRelative(file.path)) return self.showNoticeKey(.git_path_outside_repo);
        var abs_buf: PathBuf = undefined;
        const abs = std.fmt.bufPrint(&abs_buf, "{s}/{s}", .{ repo, file.path }) catch return;
        git_ops.openRevDiffTerm(self, .task, repo, abs, file.path, file.orig_path, survey.fork);
        self.task_merge.dock_selected = .{ .key = entry.key, .index = index };
        self.metal_dirty = true;
        return;
    }
}

// ── 합치기 ──

/// 「합치기」 — 지금 상태로 새로 살핀 뒤 고를 일을 보인다(`openWanted`). 앞서 본 값으로 열면 그 사이 고친 것을 모르고 고르게 된다.
fn askFinish(self: *AppSession, key: u64) void {
    const state = &self.task_merge;
    if (state.finishing != null) return self.showNoticeKey(.task_merge_one_at_a_time);
    const at = barRect(self, key);
    state.wanted = .{ .key = key, .x = @intFromFloat(at.x), .y = @intFromFloat(at.y + at.height), .at_ms = root.monotonicMs() };
    touch(self, key);
    self.metal_dirty = true;
}

/// 목록이 뜰 자리 — 결과 띠 바로 아래. 띠가 안 보이면(우클릭 메뉴에서 골랐다) 목록의 왼쪽 위.
fn barRect(self: *AppSession, key: u64) maru.chrome.ui.layout.UiRect {
    if (@import("project_view.zig").rectOf(self, .{ .finish = key })) |rect| return rect; // 프로젝트 화면의 카드
    if (self.task_list.frame) |*frame| for (frame.actions) |entry| {
        if (!std.meta.eql(entry.intent, .{ .changes = key })) continue;
        return frame.tree.entries[frame.tree.find(entry.id) orelse break].rect;
    };
    return .{ .x = 0, .y = @floatFromInt(self.sidebar_header_height_px), .width = 0, .height = 0 };
}

fn openWanted(self: *AppSession) void {
    const state = &self.task_merge;
    const wanted = state.wanted orelse return;
    const entry = entryOf(self, wanted.key) orelse {
        state.wanted = null;
        return;
    };
    if (entry.due_ms != null or (state.survey != null and state.survey.?.key == wanted.key)) return;
    // 셸 설정을 읽는 중이면 기다린다 — `gh` 와 훅이 쓸 도구가 거기 있다. 끝내 못 읽으면 앱의 환경으로 한다.
    const path = if (lsp_client.userEnvironment(self)) |view| view.path else if (root.monotonicMs() -| wanted.at_ms < environment_wait_ms) return else "";
    state.wanted = null;
    self.metal_dirty = true;
    if (self.anyOverlayOpen()) return; // 그 사이 다른 것을 열었다
    const survey = entry.result() orelse return self.showNoticeKey(.task_merge_nothing);
    const term = termOf(self, wanted.key).?;
    openMenu(self, wanted.key, survey.*, entry.folder, path, term.agent_kind != .none and term.agent_state == .idle, wanted.x, wanted.y) catch return;
}

/// 총괄이 맡긴 마무리를 시작한다. 결과는 나중에 총괄에게 온다(`task_chief.report`).
pub fn order(self: *AppSession, key: u64, choice: pure.Choice, close: bool) !void {
    const state = &self.task_merge;
    if (state.finishing != null or state.wanted != null or state.ordered != null) return error.AnotherTaskIsBeingMerged;
    const term = termOf(self, key) orelse return error.TargetClosed;
    if (!isResting(term)) return error.TaskIsStillWorking;
    var folder_buf: PathBuf = undefined;
    if (task_launch.taskFolder(self, term, &folder_buf) == null) return error.TaskHasNoFolderOfItsOwn;
    state.ordered = .{ .key = key, .choice = choice, .close = close, .at_ms = root.monotonicMs() };
    touch(self, key);
}

fn runOrdered(self: *AppSession) void {
    const state = &self.task_merge;
    const asked = state.ordered orelse return;
    const entry = entryOf(self, asked.key) orelse {
        state.ordered = null;
        return task_chief.report(self, asked.key, i18n.t(.chief_finish_failed));
    };
    if (entry.due_ms != null or (state.survey != null and state.survey.?.key == asked.key)) return;
    const path = if (lsp_client.userEnvironment(self)) |view| view.path else if (root.monotonicMs() -| asked.at_ms < environment_wait_ms) return else "";
    state.ordered = null;
    const term = termOf(self, asked.key) orelse return;
    if (!isResting(term)) return task_chief.report(self, asked.key, i18n.t(.task_merge_still_working));
    const survey = entry.result() orelse return task_chief.report(self, asked.key, i18n.t(.task_merge_nothing));
    var gh_buf: PathBuf = undefined;
    const gh = lsp_process.locate("gh", path, &gh_buf) orelse "";
    var buf: [3]pure.Choice = undefined;
    const able = pure.choices(survey.*, gh.len > 0, false, &buf);
    if (std.mem.indexOfScalar(pure.Choice, able, asked.choice) == null)
        return task_chief.report(self, asked.key, i18n.t(if (survey.base.len == 0) .task_merge_no_base else if (asked.choice == .pull_request) .chief_no_pr else .task_merge_still_working));
    const menu: Menu = .{ .arena = undefined, .key = asked.key, .survey = survey.*, .folder = entry.folder, .gh = gh };
    startFinish(self, &menu, asked.choice) catch return task_chief.report(self, asked.key, i18n.t(.chief_finish_failed));
    state.finishing.?.lead = term.task.wrap_lead;
    state.finishing.?.quiet = true;
    state.finishing.?.close = asked.close;
}

fn openMenu(self: *AppSession, key: u64, survey: pure.Survey, folder: []const u8, path: []const u8, ai_ready: bool, x: i32, y: i32) !void {
    const state = &self.task_merge;
    var menu: Menu = .{ .arena = .init(self.allocator), .key = key, .survey = survey, .folder = "", .gh = "" };
    errdefer menu.arena.deinit();
    const a = menu.arena.allocator();
    menu.folder = try a.dupe(u8, folder);
    menu.survey.files_text = "";
    menu.survey.base = try a.dupe(u8, survey.base);
    menu.survey.branch = try a.dupe(u8, survey.branch);
    menu.survey.fork = try a.dupe(u8, survey.fork);
    menu.survey.remote = try a.dupe(u8, survey.remote);
    var gh_buf: PathBuf = undefined;
    if (lsp_process.locate("gh", path, &gh_buf)) |gh| menu.gh = try a.dupe(u8, gh);
    menu.count = pure.choices(survey, menu.gh.len > 0, ai_ready, &menu.choices).len;
    if (menu.count == 0) {
        self.showNoticeKey(if (survey.base.len == 0) .task_merge_no_base else .task_merge_still_working);
        return error.NothingToChoose;
    }
    settings_ops.closeContextMenu(self);
    // 아직 커밋하지 않은 것이 몇 개인지 먼저 말한다 — 「커밋하고」가 무엇을 커밋하는지 알고 고르게.
    if (survey.loose > 0) {
        self.context_menu_items_buf[0] = format(a, .task_merge_loose, &.{.{ .d = survey.loose }});
        menu.headers = 1;
    }
    const base: []const i18n.Arg = &.{.{ .s = menu.survey.base }};
    for (menu.choices[0..menu.count], self.context_menu_items_buf[menu.headers..][0..menu.count]) |choice, *label| label.* = switch (choice) {
        .merge => format(a, if (survey.loose > 0) .task_merge_commit_into else .task_merge_into, base),
        .pull_request => i18n.t(if (survey.loose > 0) .task_merge_commit_pr else .task_merge_pr),
        .tidy => i18n.t(.task_merge_tidy),
    };
    const total = menu.headers + menu.count;
    menu.first = self.context_menu_items_buf[0].ptr;
    self.context_menu_items_len = total;
    if (state.menu) |*old| old.arena.deinit();
    state.menu = menu;
    self.chrome_host.context_menu.showWithHeaders(x, y, total, menu.headers);
    self.metal_dirty = true;
}

/// 컨텍스트 메뉴에서 고른 것이 이 목록의 것이면 하고 true.
pub fn acceptMenu(self: *AppSession) bool {
    const state = &self.task_merge;
    if (state.menu == null or state.menu.?.first != self.context_menu_items_buf[0].ptr) return false;
    var menu = state.menu.?;
    state.menu = null;
    defer menu.arena.deinit();
    const selected = self.chrome_host.context_menu.selected;
    settings_ops.closeContextMenu(self);
    self.context_menu_items_len = 0; // 빌린 글이 곧 사라진다
    if (selected >= menu.headers and selected - menu.headers < menu.count) choose(self, &menu, menu.choices[selected - menu.headers]);
    return true;
}

fn choose(self: *AppSession, menu: *const Menu, choice: pure.Choice) void {
    const term = termOf(self, menu.key) orelse return;
    // 목록이 떠 있는 사이 다시 일하기 시작했을 수 있다.
    if (!isResting(term)) return self.showNoticeKey(.task_merge_still_working);
    if (choice == .tidy) return sendTidy(self, term, menu.survey.base);
    if (self.task_merge.finishing != null) return self.showNoticeKey(.task_merge_one_at_a_time);
    startFinish(self, menu, choice) catch self.showNoticeFmt(.task_merge_broken, &.{ .{ .s = "" }, .{ .s = "" }, .{ .s = "" } });
}

fn startFinish(self: *AppSession, menu: *const Menu, choice: pure.Choice) !void {
    const a = self.allocator;
    const repo = maru.session.task_launch.repoForFolder(menu.folder) orelse return error.NoRepository;
    var git_buf: PathBuf = undefined;
    const git = git_backend.locate(&git_buf) orelse return error.NoGit;
    const view = lsp_client.userEnvironment(self);
    // 커밋 글과 PR 제목은 작업의 제목이다. 이름이 아직 없으면 브랜치 이름이 낫다.
    const title = task_list.ownTitle(self, menu.key) orelse menu.survey.branch;
    const base = try a.dupe(u8, menu.survey.base);
    errdefer a.free(base);
    const named = try a.dupe(u8, title);
    errdefer a.free(named);
    const owned_repo = try a.dupe(u8, repo);
    errdefer a.free(owned_repo);
    const args = [_][]const u8{
        if (choice == .merge) "merge" else "pr", repo,  menu.folder, base,    menu.survey.branch,
        if (menu.survey.loose > 0) "1" else "",  named, git,         menu.gh,
    };
    // 사용자의 훅과 서명 도구가 제 셸에서처럼 돌게 셸 환경으로 띄운다.
    const job = launch(repo, pure.finish_script, &args, &.{ "GH_PROMPT_DISABLED=1", "GH_NO_UPDATE_NOTIFIER=1" }, if (view) |v| v.envp else null, finish_timeout_ms) orelse return error.NotStarted;
    if (entryOf(self, menu.key)) |entry| entry.ended = .none;
    self.task_merge.finishing = .{ .job = job, .key = menu.key, .choice = choice, .base = base, .title = named, .repo = owned_repo };
    self.metal_dirty = true;
}

fn takeFinish(self: *AppSession) void {
    const state = &self.task_merge;
    const done = state.finishing orelse return;
    const result = format_process.take(done.job) orelse return;
    defer result.deinit();
    defer done.deinit(self.allocator);
    state.finishing = null;
    self.metal_dirty = true;
    const ended: pure.Finish = if (result.outcome == .exited and result.outcome.exited.code == 0) pure.readFinish(result.outcome.exited.stdout) else .{ .verdict = .broken };
    var reason_buf: [512]u8 = undefined;
    const said = if (result.outcome == .exited) pure.reason(result.outcome.exited.stderr, &reason_buf) else "";
    // 충돌은 파일 이름이, PR 은 주소가, 나머지는 git 의 말이 까닭이다.
    var files_buf: [256]u8 = undefined;
    const extra = switch (ended.verdict) {
        .conflict => firstNames(ended.extra, &files_buf),
        .pr_made, .pr_updated => pure.reason(ended.extra, &reason_buf),
        else => said,
    };
    if (entryOf(self, done.key)) |entry| {
        // 합친 작업은 치우지 않고 「닫기」를 보인다 — 치우면 폴더를 정리할 자리가 접힌 묶음 속으로 숨는다.
        entry.ended = if (ended.verdict.landed()) .landed else switch (ended.verdict) {
            .conflict, .task_busy => .conflict,
            else => .none,
        };
        entry.ended_at = entry.shape();
    }
    touch(self, done.key);
    git_ops.invalidateTermGitBranches(self);
    git_ops.refreshGitStatus(self);
    // 몇 초 뒤에 오는 답이다 — 그 사이 사용자가 연 입력창·확인창을 닫지 않는다.
    const args: []const i18n.Arg = &.{ .{ .s = done.base }, .{ .s = done.title }, .{ .s = extra }, .{ .s = std.fs.path.basename(done.repo) } };
    // 총괄이 맡긴 것은 총괄이 말한다 — 알림 창까지 띄우면 같은 말이 두 번이고, 떠 있는 동안 닫지도 못한다.
    var said_buf: [1024]u8 = undefined;
    if (!done.quiet or !task_chief.reportAbout(self, done.key, done.lead, done.title, i18n.format(&said_buf, i18n.t(messageKey(ended.verdict)), args)))
        self.showResponseNotice(messageKey(ended.verdict), args);
    if (done.close and ended.verdict.landed()) if (termOf(self, done.key)) |term| {
        term.task.wrap = .close;
    };
}

/// 앞의 두 이름만. 나머지는 수로.
fn firstNames(text: []const u8, buf: []u8) []const u8 {
    var names = std.mem.tokenizeScalar(u8, text, '\n');
    const first = names.next() orelse return "";
    const second = names.next() orelse return first;
    var more: usize = 0;
    while (names.next()) |_| more += 1;
    return (if (more == 0) std.fmt.bufPrint(buf, "{s}, {s}", .{ first, second }) else std.fmt.bufPrint(buf, "{s}, {s} +{d}", .{ first, second, more })) catch first;
}

fn messageKey(verdict: pure.Verdict) i18n.Key {
    return switch (verdict) {
        .merged => .task_merge_merged,
        .already => .task_merge_already,
        .pr_made => .task_merge_pr_made,
        .pr_updated => .task_merge_pr_updated,
        .conflict => .task_merge_conflict,
        .merge_failed => .task_merge_merge_failed,
        .base_edited => .task_merge_base_edited,
        .base_busy => .task_merge_base_busy,
        .base_moved => .task_merge_base_moved,
        .task_edited => .task_merge_task_edited,
        .task_busy => .task_merge_task_busy,
        .task_moved => .task_merge_task_moved,
        .commit_failed => .task_merge_commit_failed,
        .push_failed => .task_merge_push_failed,
        .pr_login => .task_merge_pr_login,
        .pr_unready => .task_merge_pr_unready,
        .pr_failed => .task_merge_pr_failed,
        .stuck => .task_merge_stuck,
        .broken => .task_merge_broken,
    };
}

/// 정리하라는 말을 그 AI 에게 보낸다. 입력을 기다릴 때만 — 승인 창이 떠 있으면 글자가 그 답이 된다. 한 줄이라 여러 번 나뉘어 들어가지 않는다.
fn sendTidy(self: *AppSession, term: *Term, base: []const u8) void {
    const key = term.surface.id;
    if (term.agent_kind == .none or term.agent_state != .idle) return self.showNoticeKey(.task_merge_still_working);
    if (!task_list.openTask(self, key)) return;
    var buf: [2048]u8 = undefined;
    term_ops.submitPaste(self, i18n.format(&buf, i18n.t(.task_merge_tidy_prompt), &.{.{ .s = base }}), true, key);
    _ = self.enqueueInputBytes(key, "\r", false);
}

// ── 실행 ──

/// 고정 스크립트를 작업 스레드에서 띄운다. 값은 모두 위치 인자다. 앱이 물려받은 `GIT_*` 는 `-C` 를 이기므로 걷고, 저장소가 그 사이
/// 사라졌어도 위의 다른 저장소로 올라가지 않게 천장을 둔다(`task_launch.runGit` 과 같다).
fn launch(repo: []const u8, script: []const u8, args: []const []const u8, extra_env: []const []const u8, envp: ?[*:null]const ?[*:0]const u8, timeout_ms: u32) ?u64 {
    var ceiling_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    const ceiling = std.fmt.bufPrint(&ceiling_buf, "GIT_CEILING_DIRECTORIES={s}", .{std.fs.path.dirname(repo) orelse "/"}) catch return null;
    var argv: [64][]const u8 = undefined;
    var n: usize = 0;
    for ([_][]const []const u8{
        &.{ "/usr/bin/env", "-u", "GIT_DIR", "-u", "GIT_WORK_TREE", "-u", "GIT_INDEX_FILE", "-u", "GIT_COMMON_DIR", "GIT_TERMINAL_PROMPT=0", ceiling },
        extra_env,
        &.{ "/bin/sh", "-c", script, "maru-task" },
        args,
    }) |part| {
        @memcpy(argv[n..][0..part.len], part);
        n += part.len;
    }
    return format_process.start(.{ .argv = argv[0..n], .cwd = repo, .envp = envp, .stdin = "", .timeout_ms = timeout_ms });
}

fn termOf(self: *AppSession, key: u64) ?*Term {
    return term_ops.termBySurfaceId(self, key);
}

/// 판정자 관측: 아직 끝나지 않은 git 이 있나.
pub fn busy(self: *const AppSession) bool {
    const state = &self.task_merge;
    if (state.survey != null or state.finishing != null or state.pr != null) return true;
    for (state.entries.items) |entry| if (entry.due_ms != null) return true;
    return false;
}
