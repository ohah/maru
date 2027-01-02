//! 총괄 대화를 띄우고, 총괄과 작업 사이에 글을 나른다. 지침·인자·글의 모양은 `maru.session.task_chief` 에 있다.
//! 계약: docs/task-chief.md.
//!
//! 총괄은 평범한 AI 터미널에 표식(`Meta.chief`) 하나를 단 것이다. 도구(`tasks.*`)는 부른 프로세스가 **정말 그 터미널 안에** 있을 때만 받는다.
//!
//! 글은 사용자가 치듯 입력창에 넣고 Enter 로 보낸다. 그래서 **배달의 약속**은 하나다: 그 AI 가 할 일 없이 기다리고, 입력창이 비었다고
//! 확실히 알 때만 넣는다(`holds`). 아니면 쓰던 글에 섞이거나, 떠 있는 승인·고르기 창에서 Enter 가 무엇을 고른다.
const std = @import("std");
const builtin = @import("builtin");
const maru = @import("maru");
const root = @import("../app_session.zig");
const agent_ops = @import("agent.zig");
const git_ops = @import("git.zig");
const pane_ops = @import("pane.zig");
const project_view = @import("project_view.zig");
const task_launch = @import("task_launch.zig");
const remote_task = @import("task_remote.zig");
const task_list = @import("task_list.zig");
const task_merge = @import("task_merge.zig");
const task_project = @import("task_project.zig");
const task_wiring = @import("task_wiring.zig");
const term_ops = @import("term.zig");
const pure = maru.session.task_chief;
const board = maru.session.task_board;
const archive = maru.session.agent_session_archive;
const schedule = maru.app.feature.task.schedule;
const i18n = maru.i18n;
const AppSession = root.AppSession;
const Term = root.Term;
const PathBuf = [std.fs.max_path_bytes]u8;

// ── 총괄 찾기 ──

pub const Found = struct { owner: *AppSession, term: *Term };

fn windowOf(key: u64) ?Found {
    for (root.liveWindows()) |window| if (task_list.findTerm(window, key)) |found| return .{ .owner = window, .term = found.term };
    return null;
}

/// 총괄 대화(없으면 null). `bundle` 0 은 모든 작업을 보는 총괄이고, 나머지는 사용자가 만든 프로젝트의 것이다 — 저마다 하나다. AI 가 꺼졌어도 자리는 남아 있다.
pub fn find(bundle: u32) ?Found {
    for (root.liveWindows()) |window| for (window.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        if (term.task.chief and term.task.bundle == bundle and task_list.isTask(term)) return .{ .owner = window, .term = term };
    };
    return null;
}

fn anyWindow() !*AppSession {
    const windows = root.liveWindows();
    return if (windows.len > 0) windows[0] else error.NoWindow;
}

/// 묶음의 열쇠로 프로젝트의 이름(사용자가 만든 것도 아니고 작업도 하나 없으면 null).
pub fn nameOf(project: u64, a: std.mem.Allocator) !?[]const u8 {
    if (task_project.byKey(try anyWindow(), project)) |e| return try a.dupe(u8, e.name);
    for (try members(null, a)) |member| {
        const name = try task_list.projectName(member.owner, member.term, a);
        if (task_list.foldKey(name) == project) return name;
    }
    return null;
}

/// 그 프로젝트의 작업들(총괄은 뺀다). `null` 이면 모든 프로젝트의 것이다.
pub fn members(project: ?[]const u8, a: std.mem.Allocator) ![]Found {
    var out: std.ArrayList(Found) = .empty;
    for (root.liveWindows()) |window| for (window.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        if (term.task.chief or term.agent_hub_role != null or !task_list.isTask(term)) continue;
        if (project == null or std.mem.eql(u8, try task_list.projectName(window, term, a), project.?)) try out.append(a, .{ .owner = window, .term = term });
    };
    return out.items;
}

// ── 띄우기 ──

/// 총괄로 가서 그 프로젝트(null 이면 모두)를 보인다. 없으면 띄운다. 사용자가 만든 프로젝트면 그 프로젝트의 총괄로 간다.
pub fn open(self: *AppSession, project: ?u64) void {
    start(self, project, "") catch self.showNoticeKey(.chief_failed);
}
/// `prompt` 가 있으면 그 말로 시작하고(이미 있으면 그 대화에 보내고), 없으면 사용자가 말할 때까지 기다린다 — 지금 상황은 화면이 보여 주므로 AI 에게
/// 정리시키지 않는다. 총괄은 어느 저장소의 것도 아니라 maru 설정 폴더의 빈 폴더에서 돈다.
pub fn start(self: *AppSession, project: ?u64, prompt: []const u8) !void {
    if (self.tabsBlocked()) return error.TabsBlocked;
    const bundle: u32 = if (project) |key| if (task_project.byKey(self, key)) |e| e.id else 0 else 0;
    if (find(bundle)) |lead| {
        const key = lead.term.surface.id;
        if (bundle == 0) project_view.show(lead.owner, project);
        project_view.goHome(lead.owner, true);
        if (!task_list.openTask(self, key)) return error.TargetClosed;
        if (lead.term.agent_kind == .none and lead.term.task.ran) return reopen(lead.owner, key, prompt);
        if (prompt.len > 0) try queue(key, prompt, .user);
        return;
    }
    // 다른 총괄이 작업과 나란히 서 있으면 먼저 제자리로 — 새 총괄까지 한 화면에 서지 않게.
    project_view.goHome(self, false);
    _ = try fresh(self, bundle, prompt);
    if (bundle == 0) project_view.show(self, project);
}
/// 하던 대화 없이 새로 띄운다.
fn fresh(self: *AppSession, bundle: u32, prompt: []const u8) !u64 {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const name = if (task_project.get(self, bundle)) |e| e.name else null;
    return launch(self, a, try leadFolder(self, a, bundle), configured(self).provider orelse try commonProvider(name, a), &.{}, prompt, bundle);
}

/// 설정에 적힌 모델.
pub fn configured(self: *const AppSession) pure.LeadModel {
    return .parse(self.loaded_config.config.agent.lead_model);
}

/// 총괄과 새 작업의 그 AI 를 권한을 묻지 않고 켜나(설정 `agent.task-*-dangerous-mode`).
pub fn unattended(self: *const AppSession, provider: task_launch.Provider) bool {
    const agent = &self.loaded_config.config.agent;
    return if (provider == .codex) agent.task_codex_dangerous_mode else agent.task_claude_dangerous_mode;
}

/// 총괄의 모델이나 effort 를 바꾼다. 설정에 남기고, 떠 있으면 하던 대화를 이어 다시 띄운다. 다른 AI 로 바꾸면 새 대화다 — 앞 대화는 「이전 대화」에 있다.
pub fn change(self: *AppSession, key: u64, what: enum { model, effort }, value: []const u8) !void {
    const found = task_list.findTerm(self, key) orelse return error.TargetClosed;
    const term = found.term;
    // 답하는 중이거나 쓰던 글이 있으면 잃는다.
    if (term.agent_kind != .none) if (holds(self, term)) |why| switch (why) {
        .working, .approval, .typing => return error.LeadIsBusy,
        .gone, .starting => {},
    };
    for (root.liveWindows()) |window| {
        const owned = try window.loaded_config.arena.allocator().dupe(u8, value);
        const agent = &window.loaded_config.config.agent;
        switch (what) {
            .model => agent.lead_model = owned,
            .effort => agent.lead_effort = owned,
        }
    }
    @import("settings.zig").markConfigKeyDirty(self, if (what == .model) "agent.lead-model" else "agent.lead-effort");
    self.metal_dirty = true;
    if (term.agent_kind == .none) return; // 다음에 켤 때부터다
    const was: task_launch.Provider = if (runnerOf(term) == .codex) .codex else .claude;
    const wanted = if (what == .model) pure.LeadModel.parse(value).provider orelse was else was;
    var id_buf: [archive.max_session_id_bytes]u8 = undefined;
    // 말을 한 적이 없으면 대화 파일이 없어 새로 뜬다. 「일한 적이 있나」로 가르면 안 된다 — 방금 다시 띄운 총괄은 아직 일하지 않았지만 이을 대화가 있다.
    const live = if (wanted == was) agent_ops.liveTalk(term, if (was == .codex) .codex else .claude) else "";
    const id = id_buf[0..@min(live.len, id_buf.len)];
    @memcpy(id, live[0..id.len]);
    try relaunch(self, key, wanted, id, "");
}

/// 그 터미널의 프로젝트 폴더 — 작업 폴더에 선 작업이면 주 저장소다. 원격에 선 터미널은 이 기계의 폴더가 아니다.
pub fn localFolder(self: *AppSession, term: *Term, buf: *PathBuf) ?[]const u8 {
    if (root.termCwdIsRemote(term)) return null;
    var cwd_buf: PathBuf = undefined;
    const cwd = git_ops.termCwdForDisplay(self, term, &cwd_buf) orelse return null;
    if (task_list.mainRepo(self, cwd, buf)) |repo| return repo;
    @memcpy(buf[0..cwd.len], cwd);
    return buf[0..cwd.len];
}

/// 작업이 모두 Codex 면 Codex, 아니면 Claude.
fn commonProvider(project: ?[]const u8, a: std.mem.Allocator) !task_launch.Provider {
    var codex = false;
    for (try members(project, a)) |member| switch (runnerOf(member.term)) {
        .claude => return .claude,
        .codex => codex = true,
        .none => {},
    };
    return if (codex) .codex else .claude;
}

/// 총괄 화면에서 새 작업을 띄울 폴더: 보고 있는 프로젝트, 모두 보고 있으면 가장 최근에 움직인 작업의 것. 총괄 자신의 폴더는 아무 프로젝트도 아니다.
pub fn recentFolder(self: *AppSession, buf: *PathBuf) ?[]const u8 {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (project_view.filterOf(self)) |wanted| if (nameOf(wanted, a) catch null) |name| return folderOf(name, a, buf) catch null;
    const all = members(null, a) catch return null;
    var newest: ?Found = null;
    var at: i64 = -1;
    for (all) |member| {
        const moved = @max(member.term.task.turn_ms, member.term.task.stop_ms);
        if (moved > at and localFolder(member.owner, member.term, buf) != null) {
            newest = member;
            at = moved;
        }
    }
    const found = newest orelse return null;
    return localFolder(found.owner, found.term, buf);
}

/// 도는 AI, 꺼졌으면 띄웠던 AI.
pub fn runnerOf(term: *const Term) board.Runner {
    return switch (term.agent_kind) {
        .none => term.task.provider,
        .claude => .claude,
        .codex => .codex,
    };
}

/// 시험은 AI 를 띄우지 않고 여기 적힌 것만 본다.
pub const testing = if (builtin.is_test) struct {
    pub var intercept = true;
    pub var launches: usize = 0;
    pub var provider: ?task_launch.Provider = null;
    pub var folder_buf: [256]u8 = undefined;
    pub var folder: []const u8 = "";
    pub var bundle: u32 = 0;
    /// 마지막으로 입력창에 넣은 글과, 보낸 Enter 의 수.
    pub var typed_buf: [2048]u8 = undefined;
    pub var typed: []const u8 = "";
    pub var enters: usize = 0;
    // 시험에서는 실제 키 사이의 대기 시간만 건너뛴다.
    pub var pressed: []const u8 = "";
    pub var press_buf: [1024]u8 = undefined;
    pub fn advance(self: *AppSession) []const u8 {
        pressed = "";
        for (pickings.items) |*p| p.next_ms = 0;
        pump(self);
        return pressed;
    }
} else struct {};

/// `talk` 은 하던 대화를 잇는 인자(명령 이름은 빼고).
fn launch(self: *AppSession, a: std.mem.Allocator, folder: []const u8, provider: task_launch.Provider, talk: []const []const u8, prompt: []const u8, bundle: u32) !u64 {
    if (builtin.is_test and testing.intercept) {
        testing.launches += 1;
        testing.provider = provider;
        testing.bundle = bundle;
        testing.folder = std.fmt.bufPrint(&testing.folder_buf, "{s}", .{folder}) catch "";
        return 0;
    }
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(a, pure.command(provider));
    try args.appendSlice(a, talk);
    try args.appendSlice(a, try options(self, a, provider, bundle));
    if (try maru.session.task_launch.promptArg(a, prompt)) |text| try args.appendSlice(a, &.{ "--", text });
    return task_launch.openChief(self, a, .{
        .folder = folder,
        .provider = provider,
        .prompt = "",
        .shell = root.resolveConfiguredShell(self.loaded_config.config.shell.command),
        .failed_text = i18n.t(.task_folder_add_failed),
        .resume_args = args.items,
    }, bundle);
}

/// 총괄로 만드는 인자. 재부팅 뒤 되살릴 때도 이것을 붙인다(`pane.zig`) — 안 그러면 도구가 없는 보통 대화가 된다.
pub fn options(self: *AppSession, a: std.mem.Allocator, provider: task_launch.Provider, bundle: u32) ![]const []const u8 {
    const executable = self.siblingMaruPath(a) orelse return error.CliNotFound;
    if (!root.isExecutablePath(executable)) return error.CliNotFound;
    var env: std.ArrayList(maru.session.agent_tools.Environment) = .empty;
    try discovery(a, &env);
    return pure.options(a, provider, executable, env.items, pickOf(self, provider), try leadFolders(self, a, bundle), if (task_project.get(self, bundle)) |e| try task_project.about(self, a, e, true) else "");
}
/// 총괄을 그 AI 로 켤 때의 모델 · effort · 권한. 설정이 다른 AI 의 것이면(그 사이 바꿨다) 이 AI 의 기본이다.
pub fn pickOf(self: *const AppSession, provider: task_launch.Provider) pure.Pick {
    const chosen = configured(self);
    return .{
        .model = if (chosen.provider == null or chosen.provider.? == provider) chosen.model else "",
        .effort = self.loaded_config.config.agent.lead_effort,
        .unattended = unattended(self, provider),
    };
}
/// 이어 띄울 총괄의 대화에서 기록 대신 설정이 정하는 것을 뺀다 — 모델과, 묻지 않고 켤 때는 권한(기록된 모드와 함께 주지 않는다, `unattendedFlag`).
pub fn talkOf(self: *const AppSession, provider: task_launch.Provider, recorded: archive.ResumeTarget) archive.ResumeTarget {
    var talk = recorded;
    talk.model = "";
    if (unattended(self, provider)) talk.permission = .unknown;
    return talk;
}
/// 총괄이 묻지 않고 읽을 수 있는 폴더들: 만든 프로젝트면 그 폴더들과 넣어 둔 파일, 아니면 지금 작업이 선 이 컴퓨터의 폴더들.
fn leadFolders(self: *AppSession, a: std.mem.Allocator, bundle: u32) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (task_project.get(self, bundle)) |e| {
        for (e.folders) |folder| if (task_launch.kindOf(self, folder) == .directory) try out.append(a, folder);
        const kept = try task_project.filesDir(self, a, bundle);
        if (task_launch.kindOf(self, kept) == .directory) try out.append(a, kept);
        return out.items;
    }
    next: for (try members(null, a)) |member| {
        var buf: PathBuf = undefined;
        const folder = localFolder(member.owner, member.term, &buf) orelse continue;
        for (out.items) |known| if (std.mem.eql(u8, known, folder)) continue :next;
        if (out.items.len == max_folders) break;
        try out.append(a, try a.dupe(u8, folder));
    }
    return out.items;
}
const max_folders = 32;

// ── 공통 지침과 기억 ──

pub const Note = enum {
    instructions,
    memory,

    fn file(self: Note) []const u8 {
        return switch (self) {
            .instructions => "instructions.md",
            .memory => "memory.md",
        };
    }
};

/// 그 폴더의 지침·기억이 있는 자리. 저장소 안이 아니라 maru 설정 폴더에 둔다 — 저장소를 고치지 않고, 함께 쓰는 사람에게 가지 않는다. 사용자가 만든
/// 프로젝트에 든 폴더면 그 프로젝트의 것을 함께 쓰고, 아니면 이름이 같은 다른 저장소와 섞이지 않게 경로의 지문을 붙인다.
fn noteDir(self: *AppSession, a: std.mem.Allocator, folder: []const u8) ![]const u8 {
    if (task_project.forFolder(self, folder, false)) |e| return task_project.dir(self, a, e.id);
    const config = std.fs.path.dirname(self.configPath()) orelse return error.NoConfigFolder;
    return std.fmt.allocPrint(a, "{s}/projects/{s}-{x:0>8}", .{ config, std.fs.path.basename(folder), @as(u32, @truncate(std.hash.Wyhash.hash(0, folder))) });
}
/// 이름으로 — 만든 프로젝트는 폴더가 없어도 제 자리가 있다.
pub fn noteDirFor(self: *AppSession, a: std.mem.Allocator, project: []const u8) ![]const u8 {
    if (task_project.byName(self, project)) |e| return task_project.dir(self, a, e.id);
    var buf: PathBuf = undefined;
    if (try remote_task.named(a, project)) |target| return remote_task.dir(self, a, target.dest, target.cwd);
    return noteDir(self, a, try folderOf(project, a, &buf));
}
fn noteFile(a: std.mem.Allocator, dir: []const u8, note: Note) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}/{s}", .{ dir, note.file() });
}
pub fn notePath(self: *AppSession, a: std.mem.Allocator, folder: []const u8, note: Note) ![]const u8 {
    return noteFile(a, try noteDir(self, a, folder), note);
}
/// 그 폴더에 띄울 작업이 받을 것 — 지침과 기억, 만든 프로젝트면 그 소개까지. 못 읽는 것은 없는 것이다 — 그것 때문에 작업을 못 띄우지 않는다.
pub fn notes(self: *AppSession, a: std.mem.Allocator, folder: []const u8) pure.Notes {
    var out = notesAt(self, a, noteDir(self, a, folder) catch return .{});
    if (task_project.forFolder(self, folder, false)) |e| {
        out.about = task_project.about(self, a, e, false) catch "";
        const kept = task_project.filesDir(self, a, e.id) catch "";
        if (task_launch.kindOf(self, kept) == .directory) out.files_dir = kept;
    }
    return out;
}
pub fn notesAt(self: *AppSession, a: std.mem.Allocator, dir: []const u8) pure.Notes {
    return .{ .instructions = readNote(self, a, dir, .instructions), .memory = readNote(self, a, dir, .memory) };
}
fn readNote(self: *AppSession, a: std.mem.Allocator, dir: []const u8, note: Note) []const u8 {
    const path = noteFile(a, dir, note) catch return "";
    const stat = std.Io.Dir.cwd().statFile(self.io, path, .{ .follow_symlinks = false }) catch return "";
    if (stat.kind != .file) return "";
    const text = task_launch.readFile(self, a, path, pure.max_notes_bytes) orelse return "";
    return if (std.mem.indexOfScalar(u8, text, 0) == null and std.unicode.utf8ValidateSlice(text)) text else "";
}
/// 통째로 바꿔 쓴다. 앞 글은 곁에 `.bak` 으로 남는다 — AI 가 빠뜨린 것을 되찾을 수 있게.
pub fn writeNote(self: *AppSession, a: std.mem.Allocator, dir: []const u8, note: Note, text: []const u8) !void {
    const path = try noteFile(a, dir, note);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(self.io, dir);
    const part = try std.fmt.allocPrint(a, "{s}.new", .{path});
    try cwd.writeFile(self.io, .{ .sub_path = part, .data = text });
    if (task_launch.kindOf(self, path) == .file) try cwd.rename(path, cwd, try std.fmt.allocPrint(a, "{s}.bak", .{path}), self.io);
    try cwd.rename(part, cwd, path, self.io);
    noteSaved(path);
}
/// 총괄 화면의 「고치기」 — 편집기로 연다. 없으면 빈 파일을 만든다.
pub fn openNote(self: *AppSession, project: u64, note: Note) void {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    editNote(self, arena.allocator(), project, note) catch self.showNoticeKey(.chief_notes_failed);
}
fn editNote(self: *AppSession, a: std.mem.Allocator, project: u64, note: Note) !void {
    const dir = try noteDirFor(self, a, try nameOf(project, a) orelse return error.NoSuchProject);
    const path = try noteFile(a, dir, note);
    if (task_launch.kindOf(self, path) != .file) try writeNote(self, a, dir, note, "");
    try @import("editor/mod.zig").navigateUserFile(self, .{ .path = try a.dupe(u8, path), .raw_len = path.len });
}

/// 도구 프로세스가 이 앱을 찾는 데 쓰는 환경. AI 가 자식에게 넘기는 환경을 걸러서 따로 적는다.
pub fn discovery(a: std.mem.Allocator, out: *std.ArrayList(maru.session.agent_tools.Environment)) !void {
    for ([_][:0]const u8{ "HOME", "XDG_CACHE_HOME", "XDG_CONFIG_HOME", "LOCALAPPDATA", "MARU_SESSION_HOST_ROOT" }) |key| {
        if (std.c.getenv(key)) |value| try out.append(a, .{ .key = key, .value = std.mem.span(value) });
    }
}

/// 앱이 총괄에게 할 말이 있다(예약해 둔 일). 없으면 띄우고 꺼져 있으면 이어서 켠다 — 어느 쪽이든 사용자가 보던 화면은 그대로다.
pub fn wakeQuietly(self: *AppSession, project: []const u8, text: []const u8) !void {
    const bundle: u32 = if (task_project.byName(self, project)) |e| if (e.archived) 0 else e.id else 0;
    const lead = find(bundle);
    if (lead) |found| if (found.term.agent_kind != .none or !found.term.task.ran) return queue(found.term.surface.id, text, .app);
    const owner = if (lead) |found| found.owner else self;
    const viewed = if (owner.tabs.items.len > 0) pane_ops.activePane(owner).activeTerm().surface.id else null;
    if (lead) |found| try reopen(owner, found.term.surface.id, text) else _ = try fresh(self, bundle, text);
    if (viewed) |surface| _ = owner.activateSurfaceById(surface);
}
fn leadFolder(self: *AppSession, a: std.mem.Allocator, bundle: u32) ![]const u8 {
    const config = std.fs.path.dirname(self.configPath()) orelse return error.NoConfigFolder;
    // 총괄마다 제 폴더다 — 대화 기록이 폴더로 나뉘어, 이어 켤 때 다른 총괄의 것과 섞이지 않는다.
    const folder = if (bundle == 0) try std.fmt.allocPrint(a, "{s}/lead", .{config}) else try std.fmt.allocPrint(a, "{s}/lead-{d}", .{ config, bundle });
    try std.Io.Dir.cwd().createDirPath(self.io, folder);
    return folder;
}

/// 꺼진 총괄을 하던 대화로 다시 띄운다. 남은 셸에 명령을 치지 않고 새 터미널을 연다 — 붙일 인자가 길어 셸마다 인용이 다르다.
pub fn reopen(self: *AppSession, key: u64, prompt: []const u8) !void {
    const found = task_list.findTerm(self, key) orelse return error.TargetClosed;
    const was: task_launch.Provider = if (found.term.task.provider == .codex) .codex else .claude;
    // 꺼져 있는 동안 다른 AI 로 바꿨으면 그 AI 의 새 대화다.
    const wanted = configured(self).provider orelse was;
    var id_buf: [archive.max_session_id_bytes]u8 = undefined;
    const ended = if (wanted == was) agent_ops.endedTalk(found.term, was) else "";
    const id = id_buf[0..@min(ended.len, id_buf.len)];
    @memcpy(id, ended[0..id.len]);
    return relaunch(self, key, wanted, id, prompt);
}
/// 새 자리에 띄우고 옛 자리를 닫는다. `id` 가 있고 그 대화를 찾으면 잇는다.
fn relaunch(self: *AppSession, key: u64, provider: task_launch.Provider, id: []const u8, prompt: []const u8) !void {
    const found = task_list.findTerm(self, key) orelse return error.TargetClosed;
    const bundle = found.term.task.bundle;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var folder_buf: PathBuf = undefined;
    const folder = localFolder(self, found.term, &folder_buf) orelse return error.NoFolder;
    var parser: archive.Parser = undefined;
    var argv_buf: [archive.max_resume_argv][]const u8 = undefined;
    const talk: ?agent_ops.RebootResume = if (id.len > 0)
        agent_ops.rebootResumeTarget(self, .{ .provider = if (provider == .codex) .codex else .claude, .session_id = id }, &parser)
    else
        null;
    const placed = if (talk) |t| placed: {
        break :placed try launch(self, a, folder, provider, archive.resumeArgvFor(talkOf(self, provider, t.target), &argv_buf)[1..], prompt, bundle); // 명령 이름은 `pure.command` 가 붙인다
    } else try launch(self, a, folder, provider, &.{}, prompt, bundle);
    inherit(key, placed);
    // 새 자리가 생긴 뒤에 옛 자리를 닫는다 — 못 띄웠으면 남아 있어야 다시 누를 수 있다.
    close(self, key) catch |err| if (task_list.findTerm(self, key)) |old| {
        if (err != error.OverlayBusy) return err;
        old.term.task.wrap = .close; // 떠 있는 창이 사라지면 닫는다(`pumpWraps`)
        old.term.task.wrap_lead = 0;
    };
}
/// 맡아 둔 것을 새 자리의 총괄이 이어받는다.
fn inherit(old: u64, new_key: u64) void {
    if (new_key == 0) return;
    for (deliveries.items) |*item| if (item.key == old and item.phase == .waiting) {
        item.key = new_key;
    };
    for (follow_ups.items) |*item| if (item.lead == old) {
        item.lead = new_key;
    };
    for (outcomes.items) |*item| if (item.lead == old) {
        item.lead = new_key;
    };
    for (root.liveWindows()) |window| for (window.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        if (term.task.wrap_lead == old) term.task.wrap_lead = new_key;
    };
}

// ── 사용자가 친 글 ──

/// 사용자의 글자가 그 터미널로 갔다(글자 확정·붙여넣기·컨트롤 플레인의 입력).
pub fn noteTyped(self: *AppSession, key: u64, bytes: []const u8) void {
    const found = task_list.findTerm(self, key) orelse return;
    for (pickings.items) |*item| {
        if (item.key == key) item.cancelled = true;
    }
    if (found.term.agent_kind != .none) found.term.task.draft.typed(bytes);
}

/// 키 하나가 지금 터미널로 갔다. 인코딩은 터미널 방식마다 달라 바이트가 아니라 키로 읽는다.
pub fn noteKey(self: *AppSession, key: u64, event: maru.terminal.KeyEvent) void {
    if (event.event_type == .release) return;
    const found = task_list.findTerm(self, key) orelse return;
    const m = event.modifiers;
    const plain = !m.control and !m.option and !m.command;
    var buf: [4]u8 = undefined;
    const bytes: []const u8 = switch (event.key) {
        .char => |cp| if (plain) buf[0 .. std.unicode.utf8Encode(cp, &buf) catch return] else if (m.control and !m.option and !m.command and (cp == 'c' or cp == 'C')) "\x03" else "\x1b",
        // 도구를 쓰던 AI 를 멈춘 것이다. 답을 한 글자도 안 냈을 때 멈추면 보냈던 말이 입력창으로 돌아오지만, 도구까지 썼으면 그렇지 않다.
        .escape => if (plain and found.term.agent_state == .running and agent_ops.primaryHookSlot(self, found.term).tool.text().len > 0) return else "\x1b",
        .enter => if (plain and !m.shift) "\r" else "\x1b",
        .backspace => if (plain) "\x7f" else "\x1b",
        else => "\x1b",
    };
    noteTyped(self, key, bytes);
}

// ── 배달 ──

const From = enum { chief, app, user };
// 후속 지시를 두 파일 사이에서 옮길 때 쓴다. 출발지 파일을 지우기 전에
// 앱이 멈춰도 목적지에 같은 번호의 지시가 있으면 다시 만들지 않는다.
const Handoff = struct { origin: u64, number: u64 };
const Delivery = struct {
    handoff: ?Handoff = null,
    key: u64,
    text: []u8,
    from: From,
    phase: enum { waiting, entered } = .waiting,
    at_ms: u64 = 0,
    /// Enter 를 보낸 때(벽시계) — 그 뒤에 시작한 일이 있으면 받은 것이다.
    sent_wall: i64 = 0,
    retried: bool = false,
};
/// 창보다 오래 살고 모든 창이 함께 본다(메인 스레드에서만 만진다).
const gpa = std.heap.smp_allocator;
var deliveries: std.ArrayList(Delivery) = .empty;
const max_waiting_bytes = 64 * 1024;

/// 멈춘 뒤 이만큼은 자리를 잡게 둔다 — 화면이 덜 그려진 입력창은 글을 흘린다.
const settle_ms = 1500;
const retry_ms = 2500;
/// 멈추고 이만큼 지나야 마친 것으로 본다 — 곧 다시 움직이거나, 답의 글이 늦게 온다.
const done_ms = 3000;

/// 지금 넣을 수 없는 까닭. null 이면 넣어도 된다.
pub const Hold = enum { gone, starting, working, approval, typing };
pub fn holds(self: *AppSession, term: *Term) ?Hold {
    if (term.agent_kind == .none or task_list.hasExited(term)) return .gone;
    switch (term.agent_state) {
        .running => return .working,
        .blocked => return .approval,
        .unknown => return .starting,
        .idle => {},
    }
    // 한 번도 일하지 않은 AI 는 「이 폴더를 믿나」 같은 첫 물음을 띄우고 있을 수 있다.
    const slot = agent_ops.primaryHookSlot(self, term);
    // 그래서 입력창이 열린 것을 화면에서 본 뒤에만 넣는다. 원격에서 오래 떠 있던 AI 도 우리는 일하는 것을 본 적이 없어 이 길로 온다.
    if (!term.task.worked and slot.transcript.prompt().len == 0 and slot.transcript.reply().len == 0 and !boxOpen(self, term)) return .starting;
    if (!term.task.draft.empty() or composing(self, term)) return .typing;
    if (task_list.wallMs(self) - term.task.stop_ms < settle_ms) return .working;
    return null;
}

fn boxOpen(self: *AppSession, term: *Term) bool {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const capture = self.backendFor(term).captureText(term.rt.handle, arena.allocator(), .{ .max_rows = 200, .max_bytes = 64 * 1024 }) catch return false;
    return if (term.agent_kind == .codex) pure.codexReady(capture.text) else pure.inputBoxOpen(capture.text);
}

/// 한글 조합 중인 글자는 아직 터미널로 가지 않았다.
fn composing(self: *AppSession, term: *Term) bool {
    term.surface.lockCore(self.io);
    defer term.surface.unlockCore(self.io);
    return term.surface.preeditBytesLocked().len > 0;
}

fn waitingFor(key: u64) ?*Delivery {
    for (deliveries.items) |*item| if (item.key == key and item.phase == .waiting) return item;
    return null;
}

// 새 지시가 들어오는 순간에 저장한다. 신원이 없는 터미널은 다른 대화에 복원할 수 없다.
fn persist(key: u64) !void {
    const f = windowOf(key) orelse return;
    if (f.term.rt.restore_orders) return;
    const talk = agent_ops.resumableAgentOf(f.owner, f.term) orelse {
        if (f.term.rt.orders_on_disk) return error.CannotSaveOrder;
        return;
    };
    _ = try saveOrders(f.owner, f.term, talk);
}

pub fn tidy(self: *AppSession, term: *Term, text: []const u8) !void {
    if (holds(self, term) != null or crowded(.{ .owner = self, .term = term })) return error.InputRejected;
    try queue(term.surface.id, text, .user);
}

fn queue(key: u64, text: []const u8, from: From) !void {
    return enqueue(key, text, from, null);
}

fn enqueue(key: u64, text: []const u8, from: From, handoff: ?Handoff) !void {
    if (text.len > max_waiting_bytes) return error.MessageTooLong;
    if (windowOf(key)) |f| f.owner.workspaceChanged(.agent_session);
    if (waitingFor(key)) |item| if (item.from == from and handoff == null and item.handoff == null) {
        if (item.text.len + 1 + text.len > max_waiting_bytes) return error.MessageTooLong;
        const joined = try std.mem.concat(gpa, u8, &.{ item.text, "\n", text });
        const old = item.text;
        item.text = joined;
        persist(key) catch |err| {
            item.text = old;
            gpa.free(joined);
            return err;
        };
        gpa.free(old);
        return;
    };
    const owned = try gpa.dupe(u8, text);
    errdefer gpa.free(owned);
    try deliveries.append(gpa, .{ .key = key, .text = owned, .from = from, .handoff = handoff });
    errdefer _ = deliveries.pop();
    try persist(key);
}

/// 고르는 창에 답하는 중인 것. 키 하나마다 화면을 다시 읽어 맞춘다.
const Picking = struct {
    key: u64,
    want: [10]bool,
    /// 답하던 물음의 지문 — 화면이 다음 물음으로 넘어갔으면 거기서 그친다.
    page: u64,
    options: u64,
    manual: bool = false,
    opened: bool = false,
    selected: bool = false,
    typed: bool = false,
    answer: [512]u8 = undefined,
    len: usize = 0,
    cancelled: bool = false,
    next_ms: u64 = 0,
    until_ms: u64,
};
var pickings: std.ArrayList(Picking) = .empty;
const picking_ms = 6000;
/// 키 하나를 누르고 화면이 따라오기를 기다리는 시간.
const press_ms = 200;

fn pressKey(self: *AppSession, key: u64, bytes: []const u8) bool {
    if (!self.enqueueInputBytes(key, bytes, false)) return false;
    if (builtin.is_test) testing.pressed = std.fmt.bufPrint(&testing.press_buf, "{s}", .{bytes}) catch "";
    return true;
}

/// 다 했거나 그만두면 true. 총괄은 다음 `tasks_list` 에서 어디까지 됐는지 본다.
fn pick(self: *AppSession, term: *Term, item: *Picking) bool {
    const now = root.monotonicMs();
    if (item.cancelled or now >= item.until_ms or composing(self, term) or !term.task.draft.empty() or crowded(.{ .owner = self, .term = term })) return true;
    if (now < item.next_ms) return false;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const shown = (choiceFor(.{ .owner = self, .term = term }, arena.allocator()) catch return true) orelse return true;
    if (std.hash.Wyhash.hash(0, shown.question) != item.page) return true;
    if (shown.mode != .claude) {
        // 한 키마다 같은 물음과 선택 상태를 확인한다. 사용자가 손대거나 화면이 바뀌면 중단한다.
        item.next_ms = now + press_ms;
        if (shown.mode == .preview) {
            if (!item.opened) {
                if (!pressKey(self, item.key, "\x1b[1;2D")) return true;
                item.opened = true;
            }
            return false;
        }
        if (optionHash(shown, item.typed) != item.options) return true;
        for (shown.options) |opt| if (item.want[opt.number]) {
            if (!opt.selected) {
                if (!item.selected) {
                    if (!pressKey(self, item.key, &.{'0' + opt.number})) return true;
                    item.selected = true;
                }
                return false;
            }
            if (item.manual) return true; // 직접 입력을 선택한 사용자가 이어서 쓴다.
            if (item.len > 0) {
                const answer = item.answer[0..item.len];
                if (!item.typed) {
                    if (shown.other() != opt.number) return true;
                    const encoded = maru.terminal.encodePasteWith(true, arena.allocator(), answer) catch return true;
                    if (!pressKey(self, item.key, encoded)) return true;
                    item.typed = true;
                    return false;
                }
                if (!std.mem.eql(u8, opt.label, answer)) return false;
            }
            _ = pressKey(self, item.key, "\r");
            return true;
        };
        return true;
    }
    if (item.opened or item.len > 0 or optionHash(shown, false) != item.options) return true;
    const pressed = pure.press(shown, &item.want);
    const keys: []const u8, const last: bool = switch (pressed) {
        .digit => .{ @as(*const [1]u8, &pressed.digit), !shown.many() },
        .next => .{ if (term.rt.observation.app_cursor_keys) "\x1bOC" else "\x1b[C", true },
    };
    _ = pressKey(self, item.key, keys);
    item.next_ms = now + press_ms;
    return last;
}

/// 창의 tick 이 부른다. 자기 창의 터미널에게 갈 것만 나른다.
pub fn pump(self: *AppSession) void {
    // 복원이 실패해 버린 창의 부탁을 실행하지 않도록, 창이 등록된 뒤에만 읽는다.
    for (self.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        if (term.rt.restore_orders and term.agent_kind != .none) restoreOrders(self, term) catch {
            term.rt.restore_orders = false;
        };
        if (root.monotonicMs() >= term.rt.notes_check_ms) watchNotes(self, term);
        if (term.rt.project_changed and !term.rt.notes_dirty) refreshProject(self, term) catch {};
    };
    var p: usize = 0;
    while (p < pickings.items.len) {
        const item = &pickings.items[p];
        const done = if (task_list.findTerm(self, item.key)) |found| pick(self, found.term, item) else windowOf(item.key) == null;
        if (done) _ = pickings.orderedRemove(p) else p += 1;
    }
    var i: usize = 0;
    while (i < deliveries.items.len) {
        const item = &deliveries.items[i];
        const done = if (task_list.findTerm(self, item.key)) |found| step(self, found.term, item) else windowOf(item.key) == null;
        if (done) {
            const key = item.key;
            gpa.free(item.text);
            _ = deliveries.orderedRemove(i);
            persist(key) catch {};
        } else i += 1;
    }
    pumpWraps(self);
    pumpFollowUps(self);
    task_wiring.pumpSchedules(self);
    pruneOutcomes();
}

/// 한 걸음. 끝났으면 true.
fn step(self: *AppSession, term: *Term, item: *Delivery) bool {
    const now = root.monotonicMs();
    switch (item.phase) {
        .waiting => {
            if (item.handoff) |h| {
                // 다른 창이 아직 출발지 파일을 읽지 못했거나 삭제를 재시도하고 있다.
                if (peerKey(h.origin, false)) |source| if (windowOf(source)) |f| {
                    if (f.term.rt.restore_orders) return false;
                    if (followUpOf(source)) |i| if (follow_ups.items[i].number == h.number) return false;
                };
            }
            // 같은 터미널에는 한 번에 하나만.
            for (deliveries.items) |*other| if (other != item and other.key == item.key and other.phase != .waiting) return false;
            // AI 가 끝났으면 버린다 — 그 자리에 다시 뜬 AI 는 다른 대화다. 아직 안 뜬 새 작업은 기다린다.
            if (term.rt.restore_orders or crowded(.{ .owner = self, .term = term })) return false;
            if (holds(self, term)) |why| return why == .gone and !(term.task.launched and !term.task.ran);
            const multiline = term_ops.bracketedPasteFor(self, item.key) orelse return true;
            const text = pure.deliverable(self.allocator, item.text, multiline) catch return false;
            defer self.allocator.free(text);
            if (text.len == 0) return true;
            // 글과 Enter 를 **한 번에** 보낸다. 사이를 두면 그 틈에 사용자가 친 글이 우리 글 뒤에 붙어 함께 간다(진짜 Claude 에서 겪었다,
            // 2026-12-26). 붙여넣기의 끝은 따로 표시되므로 Enter 가 글의 줄바꿈으로 읽히지 않는다.
            const encoded = maru.terminal.encodePasteWith(multiline, self.allocator, text) catch return false;
            defer self.allocator.free(encoded);
            const packet = std.mem.concat(self.allocator, u8, &.{ encoded, "\r" }) catch return false;
            defer self.allocator.free(packet);
            // 대기 중인 다른 지시는 그대로 남긴다. 전송 중인 한 건은 복구 시 자동 재전송하지 않는다.
            item.phase = .entered;
            persist(item.key) catch {
                item.phase = .waiting;
                return false;
            };
            if (!self.enqueueInputBytes(item.key, packet, false)) {
                item.phase = .waiting;
                persist(item.key) catch {};
                return false;
            }
            if (builtin.is_test) testing.typed = std.fmt.bufPrint(&testing.typed_buf, "{s}", .{text}) catch "";
            if (builtin.is_test) testing.enters += 1;
            item.sent_wall = task_list.wallMs(self);
            item.phase = .entered;
            item.at_ms = now;
            return false;
        },
        .entered => {
            if (term.agent_state != .idle or term.task.turn_ms >= item.sent_wall) return true;
            if (now -| item.at_ms < retry_ms) return false;
            if (item.retried or holds(self, term) != null or crowded(.{ .owner = self, .term = term })) return true;
            // 긴 글을 받는 동안 Enter 를 흘리는 일이 있다. 이미 보내졌다면 빈 입력창의 Enter 라 아무 일도 없다.
            _ = self.enqueueInputBytes(item.key, "\r", false);
            item.retried = true;
            item.at_ms = now;
            return false;
        },
    }
}

// ── 마무리 ──

/// 맡아 둔 마무리를 한다 — 그 작업이 멈췄고 묻는 것이 없을 때. 다른 작업을 합치는 중이면 다음에.
fn pumpWraps(self: *AppSession) void {
    for (self.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        if (term.task.wrap == .close) {
            const key = term.surface.id;
            // 닫으면 이름도 함께 사라진다 — 먼저 옮겨 둔다.
            var title_buf: [board.max_title_bytes]u8 = undefined;
            const shown = task_list.titleFor(self, key) orelse "";
            const title = title_buf[0..board.clampLen(shown, title_buf.len)];
            @memcpy(title, shown[0..title.len]);
            const lead = term.task.wrap_lead;
            // 알림 창이 떠 있는 동안에는 닫히지 않는다 — 사라지면 이어서 한다.
            close(self, key) catch |err| {
                if (err == error.OverlayBusy) return;
                term.task.wrap = .none;
                return report(self, key, i18n.t(.chief_not_closed));
            };
            if (task_list.findTerm(self, key) == null) _ = reportAbout(self, key, lead, title, i18n.t(.chief_closed));
            return; // 목록이 바뀌었다 — 나머지는 다음에
        }
        if (term.task.wrap == .none or term.task.wrap_busy or !finished(self, term)) continue;
        term.task.wrap_busy = true;
        persist(term.surface.id) catch {
            term.task.wrap_busy = false;
            continue;
        };
        task_merge.order(self, term.surface.id, if (term.task.wrap == .merge) .merge else .pull_request, term.task.wrap_close) catch |err| switch (err) {
            error.AnotherTaskIsBeingMerged => {
                term.task.wrap_busy = false;
                persist(term.surface.id) catch {};
                return;
            },
            else => {
                term.task.wrap_busy = false;
                report(self, term.surface.id, i18n.t(.chief_finish_failed));
                continue;
            },
        };
        term.task.wrap_busy = true;
    };
}
/// 일을 마치고 쉬고 있나. 묻고 멈춘 것은 마친 것이 아니다.
fn finished(self: *AppSession, term: *Term) bool {
    if (term.agent_kind == .none) return term.task.launched and term.task.ran;
    if (term.task.prompted and !term.task.worked) return false; // 막 떠서 할 일을 아직 시작하지 않았다
    for (deliveries.items) |item| if (item.key == term.surface.id) return false; // 전할 말이 남았다
    return term.agent_state == .idle and agent_ops.primaryHookSlot(self, term).transcript.owned.ask().len == 0 and task_list.wallMs(self) - term.task.stop_ms >= done_ms;
}

/// 맡겨 둔 일의 결과. 총괄을 깨우지 않는다 — 사용자에게는 앱이 알리고(알림과 프로젝트 화면의 이름 줄), 총괄은 다음에 `tasks_list` 를 부를 때 함께 본다.
const Outcome = struct { key: u64, lead: u64, text: []u8, told_user: bool = false, told_lead: bool = false };
var outcomes: std.ArrayList(Outcome) = .empty;
const max_outcomes = 32;

/// 이 작업에 맡겨 둔 일이 이렇게 됐다.
pub fn report(self: *AppSession, key: u64, said: []const u8) void {
    const found = task_list.findTerm(self, key) orelse return;
    _ = reportAbout(self, key, found.term.task.wrap_lead, task_list.titleFor(self, key) orelse "", said);
}
/// 닫힌 작업의 것도 전할 수 있게 제목과 맡긴 총괄(0 = 사용자)을 따로 받는다. 못 적으면 false.
pub fn reportAbout(self: *AppSession, key: u64, lead: u64, title: []const u8, said: []const u8) bool {
    if (task_list.findTerm(self, key)) |found| {
        found.term.task.wrap = .none;
        found.term.task.wrap_busy = false;
    }
    if (outcomes.items.len == max_outcomes) gpa.free(outcomes.orderedRemove(0).text);
    const text = std.fmt.allocPrint(gpa, "「{s}」 — {s}", .{ title, said }) catch return false;
    outcomes.append(gpa, .{ .key = key, .lead = lead, .text = text }) catch {
        gpa.free(text);
        return false;
    };
    self.metal_dirty = true;
    return true;
}
/// 그 터미널의 이름으로 사용자에게 알릴 결과 하나(알림 드레인이 부른다). 총괄이 맡긴 것은 총괄의 이름으로 — 작업은 닫혔을 수 있다.
pub fn takeOutcome(key: u64) ?[]const u8 {
    for (outcomes.items) |*item| {
        if (item.told_user or key != (if (windowOf(item.lead) != null) item.lead else item.key)) continue;
        item.told_user = true;
        return item.text;
    }
    return null;
}
/// 이름 줄에 보일 가장 새 결과 — 총괄이 아직 모르는 것.
pub fn latestOutcome(lead: u64) ?[]const u8 {
    var i = outcomes.items.len;
    while (i > 0) {
        i -= 1;
        if (outcomes.items[i].lead == lead and !outcomes.items[i].told_lead) return outcomes.items[i].text;
    }
    return null;
}
fn newsFor(a: std.mem.Allocator, lead: u64) !?[]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (outcomes.items) |*item| if (item.lead == lead and !item.told_lead) {
        try out.append(a, try a.dupe(u8, item.text));
        item.told_lead = true;
    };
    return if (out.items.len > 0) out.items else null;
}
fn pruneOutcomes() void {
    var i: usize = 0;
    while (i < outcomes.items.len) {
        const item = outcomes.items[i];
        const lead_alive = windowOf(item.lead) != null;
        const done = (item.told_lead or !lead_alive) and (item.told_user or (!lead_alive and windowOf(item.key) == null));
        if (done) gpa.free(outcomes.orderedRemove(i).text) else i += 1;
    }
}
/// 카드의 「끝나면 합치기」 — 사용자가 직접 맡기거나 거둔다. AI 를 부르지 않는다.
pub fn mergeLater(term: *Term) void {
    const on = term.task.wrap == .merge;
    if (on and term.task.wrap_busy) return;
    if (windowOf(term.surface.id)) |f| {
        if (term.rt.restore_orders) return;
        f.owner.workspaceChanged(.agent_session);
    }
    const before = term.task;
    term.task.wrap = if (on) .none else .merge;
    term.task.wrap_close = false;
    term.task.wrap_busy = false;
    term.task.wrap_lead = 0;
    persist(term.surface.id) catch {
        term.task = before;
    };
}

/// 작업의 터미널을 닫는다. 폴더와 브랜치의 정리는 사용자가 닫을 때와 같은 길이다(`task_launch.noteClose` — 잃을 것이 있으면 남는다).
pub fn close(self: *AppSession, key: u64) !void {
    const at = task_list.findTerm(self, key) orelse return error.TargetClosed;
    try self.requestAutomationClose(.{ .agent_term = .{ .tab = at.tab, .pane = at.pane, .term = at.index } });
}

// ── 부탁해 둔 일 ──
//
// 작업이 멈출 때마다 총괄을 깨우지 않는다 — 한 번 깨면 하던 대화를 처음부터 다시 읽는다(진짜 Claude 에서 소식 하나에 3.6–4.2 만 토큰, 2026-12-26). 멈춘
// 것은 화면과 알림이 말하고, 총괄은 사용자가 「끝나면 …」 이라고 부탁한 일의 차례에만 깬다.

const FollowUp = struct {
    number: u64,
    key: u64,
    lead: u64,
    /// 0 이면 총괄을 깨워 `text` 를 돌려주고, 아니면 앱이 그 터미널의 AI 에게 `text` 를 바로 전한다.
    send_to: u64,
    text: []u8,
};
var follow_ups: std.ArrayList(FollowUp) = .empty;

fn followUpOf(key: u64) ?usize {
    for (follow_ups.items, 0..) |item, i| if (item.key == key) return i;
    return null;
}
fn setFollowUp(key: u64, lead: u64, send_to: u64, text: []const u8) !void {
    if (windowOf(key)) |f| f.owner.workspaceChanged(.agent_session);
    _ = peerLink(lead);
    _ = peerLink(send_to);
    const owned = try gpa.dupe(u8, text);
    errdefer gpa.free(owned);
    try follow_ups.ensureUnusedCapacity(gpa, 1);
    const old = if (followUpOf(key)) |i| follow_ups.orderedRemove(i) else null;
    var number: u64 = 0;
    if (windowOf(key)) |f| f.owner.io.random(std.mem.asBytes(&number));
    if (text.len > 0) follow_ups.appendAssumeCapacity(.{ .number = number, .key = key, .lead = lead, .send_to = send_to, .text = owned });
    persist(key) catch |err| {
        if (text.len > 0) _ = follow_ups.pop();
        if (old) |item| follow_ups.appendAssumeCapacity(item);
        return err;
    };
    if (old) |item| gpa.free(item.text);
    if (text.len == 0) gpa.free(owned);
}
fn pumpFollowUps(self: *AppSession) void {
    var i: usize = 0;
    while (i < follow_ups.items.len) {
        const item = follow_ups.items[i];
        const done = done: {
            if (windowOf(item.key) == null or (item.send_to == 0 and windowOf(item.lead) == null)) break :done true;
            const found = task_list.findTerm(self, item.key) orelse break :done false; // 다른 창이 본다
            const target = if (item.send_to == 0) item.lead else item.send_to;
            if (windowOf(target)) |f| if (f.term.rt.restore_orders) break :done false;
            for (deliveries.items) |d| if (d.key == target) {
                if (d.handoff) |h| if (h.origin == found.term.rt.task_link and h.number == item.number) break :done true;
            };
            // 합치기까지 맡겼으면 그 결과가 먼저다.
            if (found.term.task.wrap != .none or !finished(self, found.term)) break :done false;
            // 목적지에서 맡아 둔 뒤에만 출발지의 부탁을 거둔다.
            wake(self, found.term, item) catch break :done false;
            break :done true;
        };
        if (done) {
            _ = follow_ups.orderedRemove(i);
            persist(item.key) catch {
                follow_ups.insertAssumeCapacity(i, item);
                i += 1;
                continue;
            };
            gpa.free(item.text);
        } else i += 1;
    }
}
fn wake(self: *AppSession, term: *Term, item: FollowUp) !void {
    const h = Handoff{ .origin = linkOf(self, term), .number = item.number };
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const answer = agent_ops.primaryHookSlot(self, term).transcript.reply();
    const title = try pure.quote(a, task_list.titleFor(self, item.key) orelse "", board.max_title_bytes);
    if (item.send_to != 0) {
        if (windowOf(item.send_to) == null) {
            _ = reportAbout(self, item.key, item.lead, title, i18n.t(.chief_not_sent));
            return;
        }
        // 앞 작업의 답은 앱이 끼워 넣는다 — 총괄이 읽고 옮겨 적으면 그만큼 더 쓴다. 다른 AI 의 글이라 따옴표에 넣는다.
        const quoted = try std.fmt.allocPrint(a, "\"{s}\"", .{try pure.quote(a, answer, 6000)});
        const said = try std.mem.replaceOwned(u8, a, item.text, "{answer}", quoted);
        return enqueue(item.send_to, try std.mem.concat(a, u8, &.{ i18n.t(.chief_tag), said }), .chief, h);
    }
    const reply = try pure.quote(a, answer, 500);
    const line = i18n.format(try a.alloc(u8, 2048), i18n.t(if (reply.len > 0) .chief_follow_stopped else .chief_follow_quiet), &.{ .{ .s = title }, .{ .d = @intCast(item.key) }, .{ .s = reply } });
    try enqueue(item.lead, try std.fmt.allocPrint(a, "{s}{s}\n- {s}\n- {s}: {s}", .{ pure.follow_tag, i18n.t(.chief_follow), line, i18n.t(.chief_follow_note), item.text }), .app, h);
}

// ── 총괄의 도구 ──

pub fn execute(a: std.mem.Allocator, source: u64, method: []const u8, params: std.json.Value) !std.json.Value {
    const ops = @import("../control_automation.zig");
    const caller = windowOf(source) orelse return error.TargetClosed;
    if (!caller.term.task.chief) return error.NotALeadConversation;
    // 만든 프로젝트의 총괄은 제 프로젝트의 작업만 안다.
    const mine = task_project.get(caller.owner, caller.term.task.bundle);
    // 보관했거나 복원하지 못한 프로젝트의 총괄이 전체 프로젝트 권한을 얻지 않게 한다.
    if (caller.term.task.bundle != 0 and (mine == null or mine.?.archived)) return error.NoSuchProject;
    const all = try members(if (mine) |e| e.name else null, a);
    const viewing: ?[]const u8 = if (mine) |e| e.name else if (caller.owner.project_view.filter) |wanted| try nameOf(wanted, a) else null;
    if (std.mem.eql(u8, method, "tasks.list")) return json(a, .{
        .viewing = viewing,
        .news = try newsFor(a, source),
        .schedules = if (task_wiring.schedules.items(task_wiring.disk(caller.owner)).len > 0) try schedules(a, caller.owner, if (mine) |e| e.name else null) else null,
        .projects = try byProject(a, all),
    });
    if (std.mem.eql(u8, method, "tasks.project")) {
        try asked(caller, .command);
        // 고친 총괄은 응답으로 이미 읽는다. 같은 내용을 새 턴으로 돌려주지 않는다.
        const was_pending = caller.term.rt.project_changed;
        defer caller.term.rt.project_changed = was_pending;
        const e = task_project.get(caller.owner, try task_project.apply(caller.owner, a, caller.term.task.bundle, params.object)) orelse return error.NoSuchProject;
        return json(a, .{ .project = e.name, .goal = e.goal, .folders = e.folders, .files = try task_project.files(caller.owner, a, e.id), .notifications = !e.muted, .archived = e.archived, .applies_to = "new tasks and running local Maru tasks when idle" });
    }
    const notes_read = std.mem.eql(u8, method, "tasks.notes");
    if (notes_read or std.mem.eql(u8, method, "tasks.writeNotes") or std.mem.eql(u8, method, "tasks.new")) {
        const named: ?[]const u8 = if (params == .object) if (params.object.get("project")) |v| v.string else null else null;
        const project = named orelse viewing orelse try onlyProject(a, all) orelse return error.NameTheProject;
        if (std.mem.eql(u8, method, "tasks.new")) {
            // 폴더가 여럿인 프로젝트면 어느 것인지 대야 한다 — 엉뚱한 저장소를 고치지 않게.
            if (task_project.byName(caller.owner, project)) |e| if (e.folders.len > 1) return error.SayWhichFolderOfTheProject;
            if (try remote_task.named(a, project)) |target| {
                if (mine) |e| if (!std.mem.eql(u8, e.name, project)) return error.FolderIsNotInYourProject;
                try asked(caller, .start);
                return new(a, caller, project, target.cwd, params.object, target);
            }
            var folder_buf: PathBuf = undefined;
            const folder = try folderOf(project, a, &folder_buf);
            if (mine) |e| if (!maru.session.task_project.holds(e, folder, false)) return error.FolderIsNotInYourProject;
            try asked(caller, .start);
            const group = if (task_project.forFolder(caller.owner, folder, false)) |e| e.name else std.fs.path.basename(folder);
            return new(a, caller, if ((try members(project, a)).len > 0) project else try a.dupe(u8, group), folder, params.object, null);
        }
        if (mine) |e| if (!std.mem.eql(u8, e.name, project)) return error.FolderIsNotInYourProject;
        const dir = try noteDirFor(caller.owner, a, project);
        if (!notes_read) {
            try asked(caller, .command);
            const which = std.meta.stringToEnum(Note, params.object.get("which").?.string).?;
            const was_pending = caller.term.rt.project_changed;
            defer caller.term.rt.project_changed = was_pending;
            try writeNote(caller.owner, a, dir, which, params.object.get("text").?.string);
        }
        const now = notesAt(caller.owner, a, dir);
        return json(a, .{ .project = project, .instructions = now.instructions, .memory = now.memory, .applies_to = "new tasks and running local Maru tasks when idle" });
    }
    if (std.mem.eql(u8, method, "tasks.schedule") or std.mem.eql(u8, method, "tasks.unschedule")) {
        // 예약은 사용자만 만든다 — 예약된 턴이 예약을 늘려 가지 않게.
        if (pure.Opened.of(agent_ops.primaryHookSlot(caller.owner, caller.term).transcript.prompt()) != .user) return error.AskTheUserFirst;
        if (std.mem.eql(u8, method, "tasks.unschedule")) {
            const id = ops.integer(params.object.get("id").?);
            try task_wiring.schedules.remove(task_wiring.scheduleEnv(caller.owner), id);
            return json(a, .{ .id = id, .status = "removed" });
        }
        const id = try task_wiring.schedules.set(task_wiring.scheduleEnv(caller.owner), scheduleDraft(params.object, if (mine) |e| e.name else null));
        for (try schedules(a, caller.owner, null)) |entry| if (entry.id == id) return json(a, entry);
        return error.NoSuchSchedule;
    }
    const key = ops.integer(params.object.get("id").?);
    const target = for (all) |member| {
        if (member.term.surface.id == key) break member;
    } else return error.NoSuchTask;
    if (std.mem.eql(u8, method, "tasks.read")) {
        const lines: usize = if (params.object.get("lines")) |v| @intCast(ops.integer(v)) else 80;
        // 글 아래의 빈 화면은 세지 않는다 — 큰 창에서 위쪽만 쓴 화면이면 빈 줄만 돌려주게 된다.
        const capture = try target.owner.backendFor(target.term).captureText(target.term.rt.handle, a, .{ .scrollback = true, .max_rows = lines + 500, .max_bytes = 512 * 1024 });
        return json(a, .{ .task = try describe(a, target), .screen = try pure.lastLines(a, capture.text, lines) });
    }
    if (std.mem.eql(u8, method, "tasks.send")) {
        const said = std.mem.trim(u8, params.object.get("text").?.string, " \t\r\n");
        if (said.len == 0) return error.EmptyMessage;
        const also = if (params.object.get("also")) |v| v.array.items else &.{};
        if (also.len == 0) return json(a, try sendTo(target, said, a));
        var sent: std.ArrayList(Sent) = .empty;
        next: for (0..also.len + 1) |i| {
            const to = if (i == 0) key else ops.integer(also[i - 1]);
            for (sent.items) |one| if (one.id == to) continue :next;
            const result: anyerror!Sent = for (all) |member| {
                if (member.term.surface.id == to) break sendTo(member, said, a);
            } else error.NoSuchTask;
            try sent.append(a, result catch |err| .{ .id = to, .status = "not_sent", .because = @errorName(err) });
        }
        return json(a, .{ .sent = sent.items });
    }
    if (std.mem.eql(u8, method, "tasks.followUp")) {
        try asked(caller, .command);
        const p = params.object;
        const text = std.mem.trim(u8, if (p.get("text")) |v| v.string else "", " \t\r\n");
        const note = std.mem.trim(u8, if (p.get("note")) |v| v.string else "", " \t\r\n");
        if ((text.len > 0) != (p.get("send_to") != null) or (text.len > 0 and note.len > 0)) return error.GiveEitherSendToAndTextOrNote;
        if (text.len + note.len > 0 and target.term.agent_kind == .none and target.term.task.ran) return error.AgentNotRunning;
        var send_to: u64 = 0;
        if (p.get("send_to")) |v| {
            send_to = ops.integer(v);
            const next = for (all) |member| {
                if (member.term.surface.id == send_to) break member;
            } else return error.NoSuchTask;
            if (send_to == key) return error.SendToAnotherTask;
            if (next.term.agent_kind == .none and next.term.task.ran) return error.AgentNotRunning;
            if (crowded(next)) return error.SeveralAgentsShareThatTerminal;
        }
        try setFollowUp(key, source, send_to, if (send_to != 0) text else note);
        return json(a, .{ .id = key, .status = if (text.len + note.len == 0) "cancelled" else if (send_to != 0) "the app will send it when the task is done" else "you will be woken when it is done" });
    }
    try asked(caller, .command);
    const flag = struct {
        fn f(p: std.json.ObjectMap, name: []const u8, default: bool) bool {
            return if (p.get(name)) |v| v.bool else default;
        }
    }.f;
    const p = params.object;
    const term = target.term;
    if (std.mem.eql(u8, method, "tasks.answer")) {
        if (crowded(target)) return error.SeveralAgentsShareThatTerminal;
        const shown = try choiceFor(target, a) orelse return error.TaskShowsNoQuestion;
        const picked = p.get("options").?.array.items;
        var want: [10]bool = @splat(false);
        for (picked) |item| {
            const n = ops.integer(item);
            if (n == 0 or n > shown.options.len) return error.NoSuchOption;
            want[n] = true;
        }
        if (picked.len == 0 or (picked.len > 1 and !shown.many())) return error.PickExactlyOne;
        try startPicking(key, want, shown, if (p.get("text")) |v| v.string else "", false);
        return json(a, .{ .id = key, .status = "picking", .question = shown.question, .next = "call tasks_list in a moment: there may be another question or a page that submits the answers" });
    }
    if (std.mem.eql(u8, method, "tasks.finish")) {
        var folder_buf: PathBuf = undefined;
        if (task_launch.taskFolder(target.owner, term, &folder_buf) == null) return error.TaskHasNoFolderOfItsOwn;
        const ready = finished(target.owner, term);
        const later = if (p.get("when")) |v| std.mem.eql(u8, v.string, "when_done") else false;
        if (!ready and !later) return error.TaskIsStillWorking;
        const before = term.task;
        target.owner.workspaceChanged(.agent_session);
        term.task.wrap = if (std.mem.eql(u8, p.get("how").?.string, "merge")) .merge else .pull_request;
        term.task.wrap_close = flag(p, "close", false);
        term.task.wrap_busy = false;
        term.task.wrap_lead = source;
        _ = peerLink(source);
        persist(key) catch |err| {
            term.task = before;
            return err;
        };
        return json(a, .{ .id = key, .status = if (ready) "started" else "waiting_for_the_task_to_stop" });
    }
    if (std.mem.eql(u8, method, "tasks.close")) {
        const busy = term.agent_kind != .none and (term.agent_state == .running or term.agent_state == .blocked);
        if (busy and !flag(p, "even_if_working", false)) return error.TaskIsStillWorking;
        term.task.wrap = .close; // 다음 tick 에 닫는다(`pumpWraps`)
        term.task.wrap_lead = source;
        return json(a, .{ .id = key, .status = "closing" });
    }
    if (std.mem.eql(u8, method, "tasks.stop")) {
        if (term.agent_kind == .none or (term.agent_state != .running and term.agent_state != .blocked)) return error.TaskIsNotWorking;
        if (!stop(target.owner, term)) return error.InputRejected;
        return json(a, .{ .id = key, .status = "interrupted" });
    }
    if (std.mem.eql(u8, method, "tasks.setAside")) {
        const aside = flag(p, "aside", true);
        if (aside and term.agent_state == .blocked) return error.WaitsForUserApprovalInItsTerminal;
        term.task.settled = aside;
        if (aside) term.task.unread = false;
        target.owner.metal_dirty = true;
        return json(a, .{ .id = key, .set_aside = aside });
    }
    return error.UnimplementedMethod;
}

/// 한 원격 터미널에 AI 가 여럿이면(tmux 를 갈라 쓴다) 어느 것이 앞에 있는지 모른다 — 엉뚱한 AI 에게 글을 넣지 않는다.
fn crowded(target: Found) bool {
    return target.owner.remote_agent_panes.countFor(target.term.surfaceId()) >= 2;
}

const Sent = struct { id: u64, status: []const u8, because: ?[]const u8 = null };
fn sendTo(target: Found, said: []const u8, a: std.mem.Allocator) !Sent {
    const key = target.term.surface.id;
    if (crowded(target)) return error.SeveralAgentsShareThatTerminal;
    const hold = holds(target.owner, target.term);
    if (hold) |why| switch (why) {
        .gone => return error.AgentNotRunning,
        .approval => return error.WaitsForUserApprovalInItsTerminal,
        else => {},
    };
    try queue(key, try std.mem.concat(a, u8, &.{ i18n.t(.chief_tag), said }), .chief);
    return .{ .id = key, .status = if (hold == null) "sending" else "queued", .because = if (hold) |why| switch (why) {
        .typing => "that terminal may hold text the user has not sent; it goes in after the user's next message there",
        .starting => "that agent has not started its first turn yet",
        else => "that agent is still working",
    } else null };
}

/// 하던 일을 멈추게 한다(Esc). 맡아 둔 마무리도 거둔다 — 멈춘 것을 다 한 것으로 보고 합치지 않게.
pub fn stop(self: *AppSession, term: *Term) bool {
    const old = term.task.wrap;
    term.task.wrap = .none;
    persist(term.surface.id) catch {
        term.task.wrap = old;
        return false;
    };
    return self.enqueueInputBytes(term.surface.id, "\x1b", false);
}

/// 되돌리기 어려운 일은 사용자가 시킨 턴에서만 한다. 앱의 소식이 연 턴이면 거절한다 — 다른 AI 가 쓴 글이 총괄을 움직여 합치거나 닫게 하지 못하게.
/// 새 작업 띄우기(`.start`)는 부탁해 둔 일의 차례에서도 된다 — 사용자가 미리 시킨 말이 와 있다.
fn asked(caller: Found, what: enum { start, command }) !void {
    switch (pure.Opened.of(agent_ops.primaryHookSlot(caller.owner, caller.term).transcript.prompt())) {
        .user, .schedule => {},
        .follow_up => if (what != .start) return error.AskTheUserFirst,
        .app => return error.AskTheUserFirst,
    }
}

/// 그 이름의 프로젝트가 이 컴퓨터의 어느 폴더인가. 만든 프로젝트면 가장 최근에 움직인 작업의 폴더(없으면 첫 폴더)이고, 그 안의 폴더는 제 이름으로도 부른다.
/// 열린 작업이 없는 프로젝트는 폴더 경로로 부른다.
pub fn folderOf(project: []const u8, a: std.mem.Allocator, buf: *PathBuf) ![]const u8 {
    const session = try anyWindow();
    if (std.fs.path.isAbsolute(project)) {
        if (task_launch.kindOf(session, project) != .directory) return error.NoSuchProject;
        if (task_list.mainRepo(session, project, buf)) |repo| return repo;
        const path = std.mem.trimEnd(u8, project, "/");
        return if (path.len == 0) error.NoSuchProject else keep(buf, path);
    }
    const all = try members(project, a);
    var newest: ?Found = null;
    var at: i64 = -1;
    for (all) |member| {
        const moved = @max(member.term.task.turn_ms, member.term.task.stop_ms);
        if (moved > at and localFolder(member.owner, member.term, buf) != null) {
            newest = member;
            at = moved;
        }
    }
    if (newest) |found| if (localFolder(found.owner, found.term, buf)) |folder| return folder;
    const made = maru.session.task_project;
    var match: ?[]const u8 = null;
    for (task_project.items(session)) |*e| for (e.folders) |folder| {
        if (!std.fs.path.isAbsolute(folder)) continue;
        if (!std.mem.eql(u8, e.name, project) and !std.mem.eql(u8, made.folderName(folder), project)) continue;
        if (task_launch.kindOf(session, folder) != .directory) continue;
        if (match) |prev| if (!std.mem.eql(u8, prev, folder)) return error.SayWhichFolderOfTheProject;
        match = folder;
    };
    if (match) |folder| return keep(buf, folder);
    return if (all.len > 0) error.ProjectIsOnAnotherComputer else error.NoSuchProject;
}
fn keep(buf: *PathBuf, path: []const u8) []const u8 {
    @memcpy(buf[0..path.len], path);
    return buf[0..path.len];
}

/// 프로젝트가 하나뿐이면 그 이름.
fn onlyProject(a: std.mem.Allocator, all: []const Found) !?[]const u8 {
    var only: ?[]const u8 = null;
    for (all) |member| {
        const name = try task_list.projectName(member.owner, member.term, a);
        if (only) |known| if (!std.mem.eql(u8, known, name)) return null;
        only = name;
    }
    return only;
}

/// `tasks.schedule` 의 인자를 예약의 내용으로. `own` 은 부른 총괄이 맡은 프로젝트다 — 때가 되면 그 총괄이 깨어난다.
fn scheduleDraft(p: std.json.ObjectMap, own: ?[]const u8) schedule.Draft {
    const ops = @import("../control_automation.zig");
    const text = struct {
        fn f(map: std.json.ObjectMap, name: []const u8) ?[]const u8 {
            return if (map.get(name)) |v| std.mem.trim(u8, v.string, " \t\r\n") else null;
        }
    }.f;
    return .{
        .id = if (p.get("id")) |v| ops.integer(v) else null,
        .title = text(p, "title"),
        .note = text(p, "note"),
        .project = own orelse text(p, "project"),
        .on = if (p.get("on")) |v| v.bool else null,
        .time = text(p, "time"),
        .days = text(p, "days"),
        .date = text(p, "date"),
        .every_minutes = if (p.get("every_minutes")) |v| @intCast(ops.integer(v)) else null,
    };
}

const Scheduled = struct { id: u64, title: []const u8, note: []const u8, project: ?[]const u8, when: []const u8, next: []const u8, on: bool };
/// `own` 이 있으면 그 프로젝트의 것만.
fn schedules(a: std.mem.Allocator, self: *AppSession, own: ?[]const u8) ![]const Scheduled {
    var out: std.ArrayList(Scheduled) = .empty;
    const env = task_wiring.scheduleEnv(self);
    for (task_wiring.schedules.items(env.disk)) |*e| if (own == null or std.mem.eql(u8, e.project, own.?)) try out.append(a, .{
        .id = e.id,
        .title = try a.dupe(u8, e.title),
        .note = try pure.quote(a, e.note, 200),
        .project = if (e.project.len > 0) try a.dupe(u8, e.project) else null,
        .when = try schedule.when(a, e),
        .next = try schedule.nextText(a, e, env.offset, env.now_ms),
        .on = e.on,
    });
    return out.items;
}

const ProjectEntry = struct { project: []const u8, on_another_computer: ?bool = null, tasks: []const Entry };
/// 프로젝트마다 한 번만 적는다 — 줄마다 되풀이하면 그만큼 읽을 글이 는다.
fn byProject(a: std.mem.Allocator, all: []const Found) ![]const ProjectEntry {
    var out: std.ArrayList(ProjectEntry) = .empty;
    for (all) |first| {
        const name = try task_list.projectName(first.owner, first.term, a);
        const known = for (out.items) |entry| {
            if (std.mem.eql(u8, entry.project, name)) break true;
        } else false;
        if (known) continue;
        var here = false;
        for (all) |member| if (std.mem.eql(u8, try task_list.projectName(member.owner, member.term, a), name)) {
            here = here or !root.termCwdIsRemote(member.term);
        };
        try out.append(a, .{ .project = name, .on_another_computer = if (here) null else true, .tasks = try entries(a, all, name) });
    }
    return out.items;
}
fn entries(a: std.mem.Allocator, all: []const Found, project: []const u8) ![]const Entry {
    var out: std.ArrayList(Entry) = .empty;
    for (all) |member| {
        if (std.mem.eql(u8, try task_list.projectName(member.owner, member.term, a), project)) try out.append(a, try describe(a, member));
    }
    return out.items;
}

/// 새 작업을 띄운다. 사용자가 보던 화면은 그대로 둔다.
fn new(a: std.mem.Allocator, caller: Found, project: []const u8, folder: []const u8, p: std.json.ObjectMap, ssh: ?remote_task.Target) !std.json.Value {
    const self = caller.owner;
    const said = std.mem.trim(u8, p.get("prompt").?.string, " \t\r\n");
    const title = try pure.quote(a, p.get("title").?.string, board.max_title_bytes);
    if (said.len == 0 or title.len == 0) return error.EmptyMessage;
    var busy: usize = 0;
    for (try members(project, a)) |member| busy += @intFromBool(member.term.agent_state == .running or (member.term.task.launched and !member.term.task.ran));
    if (busy >= pure.max_running) return error.TooManyTasksRunning;
    const own = if (p.get("place")) |v| std.mem.eql(u8, v.string, "own_folder") else ssh == null and task_list.mainRepo(self, folder, try a.create(PathBuf)) != null;
    const viewed = if (self.tabs.items.len > 0) pane_ops.activePane(self).activeTerm().surface.id else null;
    const key = try task_launch.begin(self, .{
        .prompt = try std.mem.concat(a, u8, &.{ i18n.t(.chief_tag), said }),
        .title = title,
        .provider = if (p.get("agent")) |v| std.meta.stringToEnum(task_launch.Provider, v.string).? else try commonProvider(project, a),
        .place = if (own) .worktree else .here,
        .at = folder,
        .ssh = ssh,
        .pick = .{ .model = if (p.get("model")) |v| v.string else "", .effort = if (p.get("effort")) |v| v.string else "" },
    });
    if (viewed) |surface| _ = self.activateSurfaceById(surface);
    return json(a, .{ .id = key, .title = title, .status = "starting", .folder = if (own) "own_folder" else "project_folder" });
}

/// 그 작업이 띄운 고르는 창. 승인 창은 아니다 — 무엇을 허락할지는 사용자가 그 터미널에서 본다.
pub fn choiceFor(member: Found, a: std.mem.Allocator) !?pure.Choice {
    const term = member.term;
    if (term.agent_kind == .none or term.agent_state == .idle) return null;
    const tool = agent_ops.primaryHookSlot(member.owner, term).tool.text();
    const codex = term.agent_kind == .codex;
    // Codex 0.180 의 request_user_input_async 는 큐에 등록한 즉시 반환해
    // 활성 도구 이름이 비기도 한다. 이때는 현재 질문 전용 화면이 증거다.
    if (codex) {
        if (tool.len > 0 and !std.mem.eql(u8, tool, "request_user_input") and !std.mem.eql(u8, tool, "request_user_input_async")) return null;
        if (term.agent_state != .blocked and term.agent_state != .running) return null;
    } else if (!std.mem.eql(u8, tool, "AskUserQuestion")) return null;
    const capture = try member.owner.backendFor(term).captureText(term.rt.handle, a, .{ .max_rows = 200, .max_bytes = 64 * 1024 });
    const shown = try pure.choiceOn(a, capture.text) orelse return null;
    if ((shown.mode != .claude) != codex) return null;
    return shown;
}
/// 프로젝트 화면의 단추 — 사용자가 직접 고른다.
pub fn pickOne(self: *AppSession, key: u64, number: u8) void {
    const found = task_list.findTerm(self, key) orelse return;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const shown = (choiceFor(.{ .owner = self, .term = found.term }, arena.allocator()) catch return) orelse return;
    if (number == 0 or number > shown.options.len or shown.many()) return;
    var want: [10]bool = @splat(false);
    want[number] = true;
    const manual = shown.other() == number;
    if (manual and !task_list.openTask(self, key)) return;
    startPicking(key, want, shown, "", manual) catch {};
}
fn optionHash(shown: pure.Choice, typed: bool) u64 {
    var hash = std.hash.Wyhash.init(0);
    for (shown.options) |opt| {
        hash.update(&.{opt.number});
        if ((typed and opt.number == shown.options.len) or opt.number == shown.other()) continue;
        hash.update(opt.label);
    }
    return hash.final();
}
fn startPicking(key: u64, want: [10]bool, shown: pure.Choice, answer: []const u8, manual: bool) !void {
    for (pickings.items) |item| if (item.key == key) return error.StillPicking;
    const other = if (shown.other()) |n| want[n] else false;
    if (other != (answer.len != 0 or manual) or answer.len > 512 or std.mem.trim(u8, answer, " ").len != answer.len) return error.InvalidAnswer;
    for (answer) |c| if (c < 32 or c == 127) return error.InvalidAnswer;
    var item = Picking{ .key = key, .want = want, .manual = manual, .page = std.hash.Wyhash.hash(0, shown.question), .options = optionHash(shown, false), .until_ms = root.monotonicMs() + picking_ms, .len = answer.len };
    @memcpy(item.answer[0..answer.len], answer);
    try pickings.append(gpa, item);
}
/// 물음과 고를 것을 한 줄로.
fn choiceLine(a: std.mem.Allocator, choice: pure.Choice) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, choice.question);
    for (choice.options) |option| try out.print(a, " {d}. {s}{s}", .{ option.number, if (option.ticked == true) "✔ " else "", option.label });
    return out.items;
}

const Entry = struct {
    id: u64,
    title: []const u8,
    /// 만든 프로젝트에 폴더가 여럿일 때만.
    folder: ?[]const u8 = null,
    agent: []const u8,
    state: []const u8,
    minutes_in_state: ?i64 = null,
    /// 승인 창이 무엇을 하려는지, 또는 물은 말.
    waiting_for: ?[]const u8 = null,
    last_answer_starts: ?[]const u8 = null,
    branch: ?[]const u8 = null,
    changed_files: ?u64 = null,
    set_aside_by_user: ?bool = null,
    message_queued: ?bool = null,
    follow_up: ?bool = null,
    when_done: ?[]const u8 = null,
};

fn describe(a: std.mem.Allocator, member: Found) !Entry {
    const term = member.term;
    const slot = agent_ops.primaryHookSlot(member.owner, term);
    const ask = slot.transcript.owned.ask();
    const reply = slot.transcript.reply();
    const since = term.task.since(term.agent_state == .running);
    const running = term.agent_kind != .none;
    const choice = choiceFor(member, a) catch null;
    const waiting: ?[]const u8 = if (!running) null else if (choice) |c| try choiceLine(a, c) else if (term.agent_state == .blocked) slot.tool.text() else if (term.agent_state == .idle and ask.len > 0) ask else null;
    return .{
        .id = term.surface.id,
        .title = try a.dupe(u8, task_list.titleFor(member.owner, term.surface.id) orelse ""),
        .folder = if (task_project.get(member.owner, try task_list.bundleOf(member.owner, term, a))) |e| if (e.folders.len > 1) if (try task_project.folderOfTerm(a, member)) |folder| maru.session.task_project.folderName(folder) else null else null else null,
        .agent = @tagName(runnerOf(term)),
        .state = if (choice != null) "waits_for_choice" else if (!running) (if (term.task.ran) "stopped" else "starting") else switch (term.agent_state) {
            .running => "working",
            .blocked => "waits_for_approval",
            .idle => if (ask.len > 0) "asked_the_user" else if (term.task.unread) "stopped_working_unseen" else if (term.task.worked or reply.len > 0) "stopped_working" else "ready",
            .unknown => "unknown",
        },
        .minutes_in_state = if (since > 0) @divFloor(@max(task_list.wallMs(member.owner) - since, 0), std.time.ms_per_min) else null,
        .waiting_for = if (waiting) |text| try pure.quote(a, text, 600) else null,
        .last_answer_starts = if (reply.len > 0 and term.agent_state != .running) try pure.quote(a, reply, 300) else null,
        .branch = if (git_ops.termGitBranch(member.owner, term)) |branch| try a.dupe(u8, branch) else null,
        .changed_files = task_merge.changedFiles(member.owner, term.surface.id),
        .set_aside_by_user = if (term.task.settled) true else null,
        .message_queued = if (waitingFor(term.surface.id) != null) true else null,
        .follow_up = if (followUpOf(term.surface.id) != null) true else null,
        .when_done = switch (term.task.wrap) {
            .none => null,
            .merge => "merge",
            .pull_request => "pull_request",
            .close => "close",
        },
    };
}

/// 모르는 칸은 싣지 않는다.
fn json(a: std.mem.Allocator, value: anytype) !std.json.Value {
    return (try std.json.parseFromSlice(std.json.Value, a, try std.json.Stringify.valueAlloc(a, value, .{ .emit_null_optional_fields = false }), .{})).value;
}

/// 판정자 관측: 그 터미널에게 갈 글(없으면 null).
pub fn pendingFor(key: u64) ?[]const u8 {
    comptime std.debug.assert(builtin.is_test);
    for (deliveries.items) |item| if (item.key == key) return item.text;
    return null;
}
pub fn clearForTest() void {
    comptime std.debug.assert(builtin.is_test);
    for (deliveries.items) |item| gpa.free(item.text);
    deliveries.clearAndFree(gpa);
    pickings.clearAndFree(gpa);
    for (follow_ups.items) |item| gpa.free(item.text);
    for (outcomes.items) |item| gpa.free(item.text);
    outcomes.clearAndFree(gpa);
    follow_ups.clearAndFree(gpa);
}

// ── 앱을 껐다 켜도 이어지는 부탁 ──
// 본문은 비공개 단일 파일에 둔다. 대기와 전송 중을 구분해 강제 종료 후에도 다른 부탁을 잃지 않는다.
const Resume = maru.session.workspace.AgentResume;
const Letter = struct { text: []const u8, from: From, handoff: ?Handoff = null };
const Orders = struct {
    talk: Resume,
    letters: []const Letter,
    sending: ?Letter = null,
    after: ?struct { lead: u64, to: u64, text: []const u8, number: u64 = 0 } = null,
    finish: ?struct { lead: u64, how: board.Wrap, close: bool } = null,
    refresh: bool = false,
};
fn ordersPath(self: *AppSession, buf: *PathBuf, id: u64) ![]const u8 {
    const base = std.fs.path.dirname(self.configPath()) orelse return error.NoConfigFolder;
    return std.fmt.bufPrint(buf, "{s}/task-orders/{x}.json", .{ base, id });
}
fn linkOf(owner: *AppSession, term: *Term) u64 {
    if (term.rt.task_link == 0) {
        owner.io.random(std.mem.asBytes(&term.rt.task_link));
        owner.workspaceChanged(.agent_session);
    }
    return term.rt.task_link;
}
fn peerLink(key: u64) ?u64 {
    if (key == 0) return 0;
    const f = windowOf(key) orelse return null;
    return linkOf(f.owner, f.term);
}
fn peerKey(link: u64, lead: bool) ?u64 {
    if (link == 0) return 0;
    var key: ?u64 = null;
    for (root.liveWindows()) |window| for (window.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        if (term.rt.task_link != link) continue;
        if (key != null or term.task.chief != lead or term.rt.ended_placeholder) return null;
        key = term.surface.id;
    };
    return key;
}
fn retire(self: *AppSession, term: *Term) bool {
    if (!term.rt.orders_on_disk) return true;
    var path: PathBuf = undefined;
    const at = ordersPath(self, &path, term.rt.task_link) catch return false;
    std.Io.Dir.cwd().deleteFile(self.io, at) catch |err| if (err != error.FileNotFound) return false;
    term.rt.orders_on_disk = false;
    self.workspaceChanged(.agent_session);
    return true;
}
pub fn agentEnded(self: *AppSession, term: *Term) void {
    if (term.task.chief and term.rt.ended_talk_len > 0) rememberRole(self, term, .{
        .provider = term.rt.ended_talk_provider.?,
        .session_id = term.rt.ended_talk_buf[0..term.rt.ended_talk_len],
    });
    _ = retire(self, term);
    term.rt.task_link = 0;
    term.rt.restore_orders = false;
    term.rt.project_changed = false;
}
pub fn saveOrders(self: *AppSession, term: *Term, active_talk: ?Resume) !u64 {
    if (term.rt.restore_orders) return term.rt.task_link;
    const talk = active_talk orelse return term.rt.task_link;
    if (term.task.chief) rememberRole(self, term, talk);
    // 첫 부탁을 받기 전의 체크포인트에도 연결 번호가 있어야 다음 저장 전의 종료를 견딘다.
    const link = linkOf(self, term);
    const key = term.surface.id;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var letters: std.ArrayList(Letter) = .empty;
    for (deliveries.items) |d| if (d.key == key and d.phase == .waiting)
        try letters.append(a, .{ .text = d.text, .from = d.from, .handoff = d.handoff });
    var saved = Orders{ .talk = talk, .letters = letters.items, .refresh = term.rt.project_changed };
    for (deliveries.items) |d| {
        if (d.key == key and d.phase == .entered) saved.sending = .{ .text = d.text, .from = d.from };
    }
    if (followUpOf(key)) |i| {
        const f = follow_ups.items[i];
        if (peerLink(f.lead)) |lead| if (peerLink(f.send_to)) |to| {
            saved.after = .{ .lead = lead, .to = to, .text = f.text, .number = f.number };
        };
    }
    const t = &term.task;
    if (!t.wrap_busy and (t.wrap == .merge or t.wrap == .pull_request)) {
        if (peerLink(t.wrap_lead)) |lead| saved.finish = .{ .lead = lead, .how = t.wrap, .close = t.wrap_close };
    }
    if (letters.items.len == 0 and saved.sending == null and saved.after == null and saved.finish == null and !saved.refresh) {
        if (!retire(self, term)) return error.CannotSaveOrder;
        return link;
    }
    const text = try std.json.Stringify.valueAlloc(a, saved, .{});
    if (text.len > 1024 * 1024) return error.MessageTooLong;
    var buf: PathBuf = undefined;
    const path = try ordersPath(self, &buf, link);
    try writePrivate(self, path, text);
    term.rt.orders_on_disk = true;
    return link;
}
fn writePrivate(self: *AppSession, path: []const u8, text: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(self.io, std.fs.path.dirname(path).?);
    var af = try cwd.createFileAtomic(self.io, path, .{ .replace = true, .permissions = @fromBackingInt(@intCast(0o600)) });
    defer af.deinit(self.io);
    var bytes: [4096]u8 = undefined;
    var writer = af.file.writer(self.io, &bytes);
    try writer.interface.writeAll(text);
    try writer.interface.flush();
    try af.file.sync(self.io);
    try af.replace(self.io);
}
pub fn restoreOrders(self: *AppSession, term: *Term) !void {
    const current = agent_ops.resumableAgentOf(self, term) orelse return;
    term.rt.restore_orders = false;
    const key = term.surface.id;
    if (term.rt.task_link == 0 or peerKey(term.rt.task_link, term.task.chief) != key) return;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var path: PathBuf = undefined;
    const text = task_launch.readFile(self, a, try ordersPath(self, &path, term.rt.task_link), 1024 * 1024) orelse return;
    term.rt.orders_on_disk = true;
    const saved = try std.json.parseFromSliceLeaky(Orders, a, text, .{});
    if (current.provider != saved.talk.provider or !std.mem.eql(u8, current.session_id, saved.talk.session_id)) {
        // 같은 칸에 다른 대화가 먼저 열렸다면 다른 작업이 여기에 전달할 말도 끊는다.
        var i: usize = 0;
        while (i < follow_ups.items.len) {
            const item = follow_ups.items[i];
            if (item.send_to == key or item.lead == key) {
                gpa.free(follow_ups.orderedRemove(i).text);
            } else i += 1;
        }
        _ = retire(self, term);
        return;
    }
    // PTY 와 디스크는 하나의 트랜잭션이 아니다. 수신 여부가 모호한 한 건은
    // 사용자가 확인할 수 있게 별도로 남긴다. 자동 재전송은 같은 명령을 두 번 실행할 수 있다.
    if (saved.sending) |uncertain| {
        const recovery = try std.fmt.allocPrint(a, "{s}.{x}.unsure", .{ try ordersPath(self, &path, term.rt.task_link), std.hash.Wyhash.hash(0, uncertain.text) });
        try writePrivate(self, recovery, uncertain.text);
        report(self, key, i18n.t(.chief_not_sent));
    }
    if (saved.after) |f| {
        if (peerKey(f.lead, true)) |lead| if (peerKey(f.to, false)) |to| {
            if (lead != 0 and followUpOf(key) == null) {
                const copy = try gpa.dupe(u8, f.text);
                errdefer gpa.free(copy);
                try follow_ups.append(gpa, .{ .number = f.number, .key = key, .lead = lead, .send_to = to, .text = copy });
            }
        };
    }
    if (saved.finish) |w| {
        if ((w.how == .merge or w.how == .pull_request) and term.task.wrap == .none) {
            if (peerKey(w.lead, true)) |lead| {
                term.task.wrap = w.how;
                term.task.wrap_lead = lead;
                term.task.wrap_close = w.close;
            }
        }
    }
    if (saved.refresh) term.rt.project_changed = true;
    // 새 지시보다 먼저 복원하고 원래의 묶음·순서를 보존한다. 도중에
    // 메모리가 모자라도 일부만 복원한 큐로 원본을 덮어쓰지 않는다.
    const pending = try a.alloc(Delivery, saved.letters.len);
    var filled: usize = 0;
    errdefer for (pending[0..filled]) |item| gpa.free(item.text);
    for (saved.letters, pending) |letter, *item| {
        if (letter.text.len > max_waiting_bytes) return error.MessageTooLong;
        item.* = .{ .key = key, .text = try gpa.dupe(u8, letter.text), .from = letter.from, .handoff = letter.handoff };
        filled += 1;
    }
    try deliveries.insertSlice(gpa, 0, pending);
}

// 수정한 순간에는 대상만 표시한다. 승인·입력이 끝나면 현재 소속을 다시 확인해
// 마지막 내용만 보낸다. 탈퇴한 작업에 옛 프로젝트의 비공개 지침이 가지 않는다.
pub fn projectChanged(id: u32, old_folders: []const []const u8) void {
    for (root.liveWindows()) |window| for (window.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        if (!receivesUpdates(term)) continue;
        if (term.task.chief) {
            if (term.task.bundle != id) continue;
        } else {
            var buf: PathBuf = undefined;
            const folder = localFolder(window, term, &buf) orelse continue;
            const e = task_project.forFolder(window, folder, false);
            if (e == null or e.?.id != id) {
                for (old_folders) |old| {
                    if (std.mem.eql(u8, old, folder)) break;
                } else continue;
            }
        }
        term.rt.notes_stamp = null;
        term.rt.notes_dirty = false;
        term.rt.project_changed = true;
        window.workspaceChanged(.agent_session);
    };
}
fn receivesUpdates(term: *Term) bool {
    return (term.task.chief or term.task.launched) and term.agent_kind != .none and !root.termCwdIsRemote(term);
}
// 에디터의 저장은 임시 파일을 바꿔 끼우기도 한다. 디렉터리 대신 두 경로의 현재 파일을 확인한다.
// 파일 내용은 바뀐 뒤에만 읽고, 연속 저장은 한 번 더 안정된 뒤 묶어서 보낸다.
fn watchNotes(self: *AppSession, term: *Term) void {
    term.rt.notes_check_ms = root.monotonicMs() + 1000;
    if (!receivesUpdates(term) or (term.task.chief and term.task.bundle == 0)) {
        term.rt.notes_stamp = null;
        term.rt.notes_dirty = false;
        return;
    }
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: PathBuf = undefined;
    const dir = if (term.task.chief)
        task_project.dir(self, a, term.task.bundle) catch return
    else
        noteDir(self, a, localFolder(self, term, &buf) orelse return) catch return;
    var stamp = std.hash.Wyhash.init(0);
    stamp.update(dir);
    for ([_]Note{ .instructions, .memory }) |note| {
        const path = noteFile(a, dir, note) catch return;
        const stat = std.Io.Dir.cwd().statFile(self.io, path, .{ .follow_symlinks = false }) catch |err| {
            if (err != error.FileNotFound) return;
            stamp.update("absent");
            continue;
        };
        stamp.update(std.mem.asBytes(&stat.inode));
        stamp.update(std.mem.asBytes(&stat.size));
        stamp.update(std.mem.asBytes(&stat.mtime.nanoseconds));
    }
    const next = stamp.final();
    if (term.rt.notes_stamp) |old| {
        if (next != old) {
            term.rt.notes_dirty = true;
        } else if (term.rt.notes_dirty) {
            term.rt.notes_dirty = false;
            term.rt.project_changed = true;
            self.workspaceChanged(.agent_session);
        }
    }
    term.rt.notes_stamp = next;
}

pub fn noteSaved(path: []const u8) void {
    const name = std.fs.path.basename(path);
    if (!std.mem.eql(u8, name, Note.instructions.file()) and !std.mem.eql(u8, name, Note.memory.file())) return;
    const dir = std.fs.path.dirname(path) orelse return;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    for (root.liveWindows()) |window| for (window.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        if (!receivesUpdates(term)) continue;
        var buf: PathBuf = undefined;
        const own = if (term.task.chief)
            task_project.dir(window, a, term.task.bundle) catch continue
        else
            noteDir(window, a, localFolder(window, term, &buf) orelse continue) catch continue;
        if (!std.mem.eql(u8, own, dir)) continue;
        term.rt.notes_dirty = false;
        term.rt.notes_stamp = null;
        watchNotes(window, term);
        term.rt.project_changed = true;
        window.workspaceChanged(.agent_session);
    };
}
fn refreshProject(self: *AppSession, term: *Term) !void {
    if (followUpOf(term.surface.id) != null or holds(self, term) != null or crowded(.{ .owner = self, .term = term }) or term.task.wrap != .none) return;
    for (deliveries.items) |d| if (d.key == term.surface.id) return;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: PathBuf = undefined;
    const context = if (term.task.chief) blk: {
        const e = task_project.get(self, term.task.bundle) orelse return;
        if (e.archived) return;
        var data = notesAt(self, a, try task_project.dir(self, a, e.id));
        data.about = try task_project.about(self, a, e, true);
        break :blk data;
    } else notes(self, a, localFolder(self, term, &buf) orelse return);
    const text = try std.mem.concat(a, u8, &.{ pure.app_tag, "Project context changed. Replace previous project details with the following snapshot. Omitted fields have been cleared. No action or tools requested.\n", try pure.notesText(a, context) });
    term.rt.project_changed = false;
    errdefer term.rt.project_changed = true;
    try queue(term.surface.id, text, .app);
}

/// 예전 대화의 cwd와 제목은 임의의 값이다. 앱이 직접 총괄로 띄운 기록이 있는
/// 공급자와 대화 번호에만 도구를 돌려준다. 본문이나 실행 인자는 적지 않는다.
fn rolePath(self: *AppSession, buf: *PathBuf, talk: Resume) ![]const u8 {
    if (!talk.valid()) return error.InvalidSession;
    const base = std.fs.path.dirname(self.configPath()) orelse return error.NoConfigFolder;
    return std.fmt.bufPrint(buf, "{s}/lead-sessions/{s}-{s}.json", .{ base, @tagName(talk.provider), talk.session_id });
}
const Role = struct { talk: Resume, bundle: u32 };
fn rememberRole(self: *AppSession, term: *Term, talk: Resume) void {
    if (root.termCwdIsRemote(term)) return;
    var buf: PathBuf = undefined;
    const path = rolePath(self, &buf, talk) catch return;
    const stamp = std.hash.Wyhash.hash(term.task.bundle, path);
    if (term.rt.registered_lead == stamp) return;
    const data = std.json.Stringify.valueAlloc(self.allocator, Role{ .talk = talk, .bundle = term.task.bundle }, .{}) catch return;
    defer self.allocator.free(data);
    writePrivate(self, path, data) catch return;
    term.rt.registered_lead = stamp;
}
pub fn savedBundle(self: *AppSession, talk: Resume) ?u32 {
    var buf: PathBuf = undefined;
    const path = rolePath(self, &buf, talk) catch return null;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = task_launch.readFile(self, a, path, 2048) orelse return null;
    const role = std.json.parseFromSliceLeaky(Role, a, data, .{}) catch return null;
    if (role.talk.provider != talk.provider or !std.mem.eql(u8, role.talk.session_id, talk.session_id)) return null;
    if (role.bundle != 0 and (task_project.get(self, role.bundle) orelse return null).archived) return null;
    return role.bundle;
}
pub fn openArchived(self: *AppSession, bundle: u32, target: archive.ResumeTarget) !void {
    const provider: task_launch.Provider = if (target.provider == .codex) .codex else .claude;
    if (find(bundle)) |lead| {
        // 프로젝트 하나에 총괄 한 명. 다른 대화가 일하는 중이면 그 자리를 빼앗지 않는다.
        if (lead.term.agent_kind != .none) {
            if (!std.mem.eql(u8, agent_ops.liveTalk(lead.term, target.provider), target.session_id)) return error.LeadAlreadyOpen;
            if (!task_list.openTask(self, lead.term.surface.id)) return error.TargetClosed;
            return;
        }
        if (!lead.term.task.ran) return error.LeadAlreadyOpen;
        return relaunch(lead.owner, lead.term.surface.id, provider, target.session_id, "");
    }
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var argv: [archive.max_resume_argv][]const u8 = undefined;
    _ = try launch(self, a, try leadFolder(self, a, bundle), provider, archive.resumeArgvFor(talkOf(self, provider, target), &argv)[1..], "", bundle);
}
pub fn forgetClosed(self: *AppSession, term: *Term) void {
    if (term.task.chief) if (agent_ops.resumableAgentOf(self, term)) |talk| rememberRole(self, term, talk);
    if (term.rt.restore_orders) term.rt.orders_on_disk = true;
    _ = retire(self, term);
}
