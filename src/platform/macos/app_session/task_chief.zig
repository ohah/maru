//! 프로젝트의 총괄 대화를 띄우고, 총괄과 작업 사이에 글을 나른다. 지침·인자·글의 모양은 `maru.session.task_chief` 에 있다.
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
const task_launch = @import("task_launch.zig");
const task_list = @import("task_list.zig");
const task_merge = @import("task_merge.zig");
const term_ops = @import("term.zig");
const pure = maru.session.task_chief;
const board = maru.session.task_board;
const archive = maru.session.agent_session_archive;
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

/// 그 프로젝트의 총괄 대화(없으면 null). AI 가 꺼졌어도 자리는 남아 있다.
pub fn of(project: []const u8, a: std.mem.Allocator) ?Found {
    for (root.liveWindows()) |window| for (window.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        if (!term.task.chief or !task_list.isTask(term)) continue;
        const name = task_list.projectName(window, term, a) catch continue;
        if (std.mem.eql(u8, name, project)) return .{ .owner = window, .term = term };
    };
    return null;
}

/// 그 프로젝트의 작업들(총괄은 뺀다).
fn members(project: []const u8, a: std.mem.Allocator) ![]Found {
    var out: std.ArrayList(Found) = .empty;
    for (root.liveWindows()) |window| for (window.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        if (term.task.chief or term.agent_hub_role != null or !task_list.isTask(term)) continue;
        if (std.mem.eql(u8, try task_list.projectName(window, term, a), project)) try out.append(a, .{ .owner = window, .term = term });
    };
    return out.items;
}

// ── 띄우기 ──

/// 프로젝트의 총괄로 간다. 없으면 띄운다. `prompt` 가 있으면 그 말로 시작하고(이미 있으면 그 대화에 보내고), 없으면 지금 작업들을 정리해
/// 보이는 것으로 시작한다.
pub fn start(self: *AppSession, folder: []const u8, project: []const u8, prompt: []const u8) !void {
    if (self.tabsBlocked()) return error.TabsBlocked;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (of(project, a)) |chief| {
        const key = chief.term.surface.id;
        if (!task_list.openTask(self, key)) return error.TargetClosed;
        if (chief.term.agent_kind == .none and chief.term.task.ran) return reopen(chief.owner, key, prompt);
        if (prompt.len > 0) try queue(key, prompt, .user);
        return;
    }
    const provider = try commonProvider(project, a);
    const first = if (prompt.len > 0) prompt else i18n.t(.chief_first);
    try launch(self, a, folder, provider, &.{@tagName(provider)}, first);
    // 지금까지의 일은 첫 정리에 다 들어간다 — 따로 알리면 같은 말을 두 번 한다.
    for (try members(project, a)) |member| member.term.task.tell = false;
}

/// 「작업」 목록의 묶음 머리에서.
pub fn startFor(self: *AppSession, group: u64) void {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var folder_buf: PathBuf = undefined;
    for (root.liveWindows()) |window| for (window.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        if (!task_list.isTask(term)) continue;
        const project = task_list.projectName(window, term, a) catch continue;
        if (task_list.foldKey(project) != group) continue;
        const folder = localFolder(window, term, &folder_buf) orelse continue;
        start(self, folder, project, "") catch self.showNoticeKey(.chief_failed);
        return;
    };
    self.showNoticeKey(.chief_failed);
}

/// 총괄이 설 폴더 — 작업 폴더에 선 작업이면 주 저장소다. 원격에 선 터미널은 이 기계의 폴더가 아니다.
pub fn localFolder(self: *AppSession, term: *Term, buf: *PathBuf) ?[]const u8 {
    if (root.termCwdIsRemote(term)) return null;
    var cwd_buf: PathBuf = undefined;
    const cwd = git_ops.termCwdForDisplay(self, term, &cwd_buf) orelse return null;
    if (task_list.mainRepo(self, cwd, buf)) |repo| return repo;
    @memcpy(buf[0..cwd.len], cwd);
    return buf[0..cwd.len];
}

/// 이 프로젝트의 작업이 모두 Codex 면 Codex, 아니면 Claude.
fn commonProvider(project: []const u8, a: std.mem.Allocator) !task_launch.Provider {
    var codex = false;
    for (try members(project, a)) |member| switch (runnerOf(member.term)) {
        .claude => return .claude,
        .codex => codex = true,
        .none => {},
    };
    return if (codex) .codex else .claude;
}

/// 도는 AI, 꺼졌으면 띄웠던 AI.
fn runnerOf(term: *const Term) board.Runner {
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
    /// 마지막으로 입력창에 넣은 글과, 보낸 Enter 의 수.
    pub var typed_buf: [2048]u8 = undefined;
    pub var typed: []const u8 = "";
    pub var enters: usize = 0;
} else struct {};

fn launch(self: *AppSession, a: std.mem.Allocator, folder: []const u8, provider: task_launch.Provider, command: []const []const u8, prompt: []const u8) !void {
    if (builtin.is_test and testing.intercept) {
        testing.launches += 1;
        testing.provider = provider;
        testing.folder = std.fmt.bufPrint(&testing.folder_buf, "{s}", .{folder}) catch "";
        return;
    }
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(a, command);
    try args.appendSlice(a, try options(self, a, provider));
    if (try maru.session.task_launch.promptArg(a, prompt)) |text| try args.appendSlice(a, &.{ "--", text });
    try task_launch.openChief(self, a, .{
        .folder = folder,
        .provider = provider,
        .prompt = "",
        .shell = root.resolveConfiguredShell(self.loaded_config.config.shell.command),
        .failed_text = i18n.t(.task_folder_add_failed),
        .resume_args = args.items,
    });
}

/// 총괄로 만드는 인자. 재부팅 뒤 되살릴 때도 이것을 붙인다(`pane.zig`) — 안 그러면 도구가 없는 보통 대화가 된다.
pub fn options(self: *AppSession, a: std.mem.Allocator, provider: task_launch.Provider) ![]const []const u8 {
    const executable = self.siblingMaruPath(a) orelse return error.CliNotFound;
    if (!root.isExecutablePath(executable)) return error.CliNotFound;
    var env: std.ArrayList(maru.session.agent_tools.Environment) = .empty;
    try discovery(a, &env);
    return pure.options(a, provider, executable, env.items);
}

/// 도구 프로세스가 이 앱을 찾는 데 쓰는 환경. AI 가 자식에게 넘기는 환경을 걸러서 따로 적는다.
pub fn discovery(a: std.mem.Allocator, out: *std.ArrayList(maru.session.agent_tools.Environment)) !void {
    for ([_][:0]const u8{ "HOME", "XDG_CACHE_HOME", "XDG_CONFIG_HOME", "LOCALAPPDATA", "MARU_SESSION_HOST_ROOT" }) |key| {
        if (std.c.getenv(key)) |value| try out.append(a, .{ .key = key, .value = std.mem.span(value) });
    }
}

/// 꺼진 총괄을 하던 대화로 다시 띄운다. 남은 셸에 명령을 치지 않고 새 터미널을 연다 — 붙일 인자가 길어 셸마다 인용이 다르다.
pub fn reopen(self: *AppSession, key: u64, prompt: []const u8) !void {
    const found = task_list.findTerm(self, key) orelse return error.TargetClosed;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var folder_buf: PathBuf = undefined;
    const folder = localFolder(self, found.term, &folder_buf) orelse return error.NoFolder;
    const provider: task_launch.Provider = if (found.term.task.provider == .codex) .codex else .claude;
    const id = agent_ops.endedTalk(found.term, provider);
    var parser: archive.Parser = undefined;
    var argv_buf: [archive.max_resume_argv][]const u8 = undefined;
    const talk: ?agent_ops.RebootResume = if (id.len > 0)
        agent_ops.rebootResumeTarget(self, .{ .provider = if (provider == .codex) .codex else .claude, .session_id = id }, &parser)
    else
        null;
    if (talk) |t| {
        try launch(self, a, folder, provider, archive.resumeArgvFor(t.target, &argv_buf), prompt);
    } else try launch(self, a, folder, provider, &.{@tagName(provider)}, if (prompt.len > 0) prompt else i18n.t(.chief_first));
    // 새 자리가 생긴 뒤에 옛 자리를 닫는다 — 못 띄웠으면 남아 있어야 다시 누를 수 있다.
    if (task_list.findTerm(self, key)) |old| agent_ops.closeAgentRow(self, old.tab, old.pane, old.index);
}

// ── 사용자가 친 글 ──

/// 사용자의 글자가 그 터미널로 갔다(글자 확정·붙여넣기·컨트롤 플레인의 입력).
pub fn noteTyped(self: *AppSession, key: u64, bytes: []const u8) void {
    const found = task_list.findTerm(self, key) orelse return;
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
const Delivery = struct {
    key: u64,
    text: []u8,
    from: From,
    phase: enum { waiting, pasted, entered } = .waiting,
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
/// 붙여넣기와 Enter 사이. 바로 이으면 Enter 가 붙여넣은 글의 줄바꿈으로 읽힌다.
pub var enter_ms: u64 = 300; // 판정자만 줄인다
const retry_ms = 2500;
/// 멈춘 작업은 이만큼 지난 뒤에 알린다 — 곧 다시 움직이거나, 답의 글이 늦게 온다.
const news_ms = 3000;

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
    if (!term.task.worked and slot.transcript.prompt().len == 0 and slot.transcript.reply().len == 0) return .starting;
    if (!term.task.draft.empty() or composing(self, term)) return .typing;
    if (task_list.wallMs(self) - term.task.stop_ms < settle_ms) return .working;
    return null;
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

fn queue(key: u64, text: []const u8, from: From) !void {
    if (waitingFor(key)) |item| if (item.from == from) {
        if (item.text.len + text.len > max_waiting_bytes) return error.MessageTooLong;
        const joined = try std.mem.concat(gpa, u8, &.{ item.text, "\n", text });
        gpa.free(item.text);
        item.text = joined;
        return;
    };
    const owned = try gpa.dupe(u8, text);
    errdefer gpa.free(owned);
    try deliveries.append(gpa, .{ .key = key, .text = owned, .from = from });
}

/// 창의 tick 이 부른다. 자기 창의 터미널에게 갈 것만 나른다.
pub fn pump(self: *AppSession) void {
    var i: usize = 0;
    while (i < deliveries.items.len) {
        const item = &deliveries.items[i];
        const done = if (task_list.findTerm(self, item.key)) |found| step(self, found.term, item) else windowOf(item.key) == null;
        if (done) {
            gpa.free(item.text);
            _ = deliveries.orderedRemove(i);
        } else i += 1;
    }
    pumpNews(self);
}

/// 한 걸음. 끝났으면 true.
fn step(self: *AppSession, term: *Term, item: *Delivery) bool {
    const now = root.monotonicMs();
    switch (item.phase) {
        .waiting => {
            // 같은 터미널에는 한 번에 하나만.
            for (deliveries.items) |*other| if (other != item and other.key == item.key and other.phase != .waiting) return false;
            // AI 가 끝났으면 버린다 — 그 자리에 다시 뜬 AI 는 다른 대화다. 아직 안 뜬 새 작업은 기다린다.
            if (holds(self, term)) |why| return why == .gone and !(term.task.launched and !term.task.ran);
            const multiline = term_ops.bracketedPasteFor(self, item.key) orelse return true;
            const text = pure.deliverable(self.allocator, item.text, multiline) catch return false;
            defer self.allocator.free(text);
            if (text.len == 0) return true;
            term_ops.submitPasteShaped(self, text, true, item.key, multiline);
            term.task.draft = .{}; // 우리가 넣은 글이다
            if (builtin.is_test) testing.typed = std.fmt.bufPrint(&testing.typed_buf, "{s}", .{text}) catch "";
            item.phase = .pasted;
            item.at_ms = now;
            return false;
        },
        .pasted => {
            if (now -| item.at_ms < enter_ms) return false;
            // 그 사이 사용자가 손댔거나 AI 가 움직였으면 보내지 않는다 — 글은 입력창에 남아 사용자가 본다.
            if (term.agent_kind == .none or term.agent_state != .idle or !term.task.draft.empty()) return true;
            item.sent_wall = task_list.wallMs(self);
            _ = self.enqueueInputBytes(item.key, "\r", false);
            if (builtin.is_test) testing.enters += 1;
            if (item.from == .chief) term.task.errand = true;
            item.phase = .entered;
            item.at_ms = now;
            return false;
        },
        .entered => {
            if (term.agent_state != .idle or term.task.turn_ms >= item.sent_wall) return true;
            if (now -| item.at_ms < retry_ms) return false;
            if (item.retried or !term.task.draft.empty()) return true;
            // 긴 글을 받는 동안 Enter 를 흘리는 일이 있다. 이미 보내졌다면 빈 입력창의 Enter 라 아무 일도 없다.
            _ = self.enqueueInputBytes(item.key, "\r", false);
            item.retried = true;
            item.at_ms = now;
            return false;
        },
    }
}

// ── 총괄에게 알리기 ──

/// 총괄이 아직 못 들은 소식인가. 그 사이 사용자가 열어 봤으면 알릴 것이 없다.
fn isNews(term: *Term) bool {
    if (!term.task.tell or term.agent_kind == .none) return false;
    return switch (term.agent_state) {
        .blocked => true,
        .idle => term.task.unread or term.task.errand,
        else => false,
    };
}

fn pumpNews(self: *AppSession) void {
    var any = false;
    for (root.liveWindows()) |window| for (window.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        if (term.agent_state == .idle and term.task.tell and !isNews(term)) term.task.tell = false;
        any = any or isNews(term);
    };
    if (!any) return;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    for (self.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        if (!term.task.chief or holds(self, term) != null) continue;
        for (deliveries.items) |item| {
            if (item.key == term.surface.id) break;
        } else tellNews(self, arena.allocator(), term) catch {};
    };
}

fn tellNews(self: *AppSession, a: std.mem.Allocator, chief: *Term) !void {
    const all = try members(try task_list.projectName(self, chief, a), a);
    const now = task_list.wallMs(self);
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, pure.app_tag);
    try text.appendSlice(a, i18n.t(.chief_news));
    var told: std.ArrayList(*Term) = .empty;
    for (all) |member| {
        const term = member.term;
        if (!isNews(term)) continue;
        if (now - term.task.stop_ms < news_ms) return; // 곧 함께 알린다
        const slot = agent_ops.primaryHookSlot(member.owner, term);
        const ask = slot.transcript.owned.ask();
        const key: i18n.Key, const said: []const u8 = if (term.agent_state == .blocked)
            .{ .chief_news_approval, slot.tool.text() }
        else if (ask.len > 0) .{ .chief_news_asked, ask } else .{ .chief_news_stopped, slot.transcript.reply() };
        const title = try pure.quote(a, task_list.titleFor(member.owner, term.surface.id) orelse continue, board.max_title_bytes);
        const quoted = try pure.quote(a, said, 300);
        try text.appendSlice(a, "\n- ");
        try text.appendSlice(a, i18n.format(try a.alloc(u8, 1024), i18n.t(key), &.{ .{ .s = title }, .{ .d = @intCast(term.surface.id) }, .{ .s = if (quoted.len > 0) quoted else "…" } }));
        try told.append(a, term);
    }
    if (told.items.len == 0) return;
    try queue(chief.surface.id, text.items, .app);
    for (told.items) |term| {
        term.task.tell = false;
        if (term.agent_state == .idle) term.task.errand = false;
    }
}

/// 쓰던 글이 있어 총괄에게 못 전한 소식의 수(그 줄에 적는다). 다른 까닭으로 기다리는 것은 곧 풀린다.
pub fn heldNews(self: *AppSession, chief: *Term, a: std.mem.Allocator) u32 {
    if (chief.agent_state != .idle or chief.task.draft.empty()) return 0;
    const all = members(task_list.projectName(self, chief, a) catch return 0, a) catch return 0;
    var n: u32 = 0;
    for (all) |member| n += @intFromBool(isNews(member.term));
    return n;
}

// ── 총괄의 도구 ──

pub fn execute(a: std.mem.Allocator, source: u64, method: []const u8, params: std.json.Value) !std.json.Value {
    const ops = @import("../control_automation.zig");
    const caller = windowOf(source) orelse return error.TargetClosed;
    if (!caller.term.task.chief) return error.NotALeadConversation;
    const project = try task_list.projectName(caller.owner, caller.term, a);
    const all = try members(project, a);
    if (std.mem.eql(u8, method, "tasks.list")) {
        var tasks: std.ArrayList(Entry) = .empty;
        for (all) |member| try tasks.append(a, try describe(a, member));
        return json(a, .{ .project = project, .tasks = tasks.items });
    }
    if (std.mem.eql(u8, method, "tasks.new")) return new(a, caller, project, all, params.object);
    const key = ops.integer(params.object.get("id").?);
    const target = for (all) |member| {
        if (member.term.surface.id == key) break member;
    } else return error.NoSuchTaskInThisProject;
    if (std.mem.eql(u8, method, "tasks.read")) {
        const lines: usize = if (params.object.get("lines")) |v| @intCast(ops.integer(v)) else 80;
        // 글 아래의 빈 화면은 세지 않는다 — 큰 창에서 위쪽만 쓴 화면이면 빈 줄만 돌려주게 된다.
        const capture = try target.owner.backendFor(target.term).captureText(target.term.rt.handle, a, .{ .scrollback = true, .max_rows = lines + 500, .max_bytes = 512 * 1024 });
        return json(a, .{ .task = try describe(a, target), .screen = pure.lastLines(capture.text, lines) });
    }
    if (std.mem.eql(u8, method, "tasks.send")) {
        const said = std.mem.trim(u8, params.object.get("text").?.string, " \t\r\n");
        if (said.len == 0) return error.EmptyMessage;
        const hold = holds(target.owner, target.term);
        if (hold) |why| switch (why) {
            .gone => return error.AgentNotRunning,
            .approval => return error.WaitsForUserApprovalInItsTerminal,
            else => {},
        };
        try queue(key, try std.mem.concat(a, u8, &.{ i18n.t(.chief_tag), said }), .chief);
        return json(a, .{ .id = key, .status = if (hold == null) "sending" else "queued", .because = if (hold) |why| @as(?[]const u8, switch (why) {
            .typing => "that terminal may hold text the user has not sent; it goes in after the user's next message there",
            .starting => "that agent has not started its first turn yet",
            else => "that agent is still working",
        }) else null });
    }
    return error.UnimplementedMethod;
}

/// 새 작업을 띄운다. 사용자가 보던 화면은 그대로 둔다.
fn new(a: std.mem.Allocator, caller: Found, project: []const u8, all: []const Found, p: std.json.ObjectMap) !std.json.Value {
    const self = caller.owner;
    const said = std.mem.trim(u8, p.get("prompt").?.string, " \t\r\n");
    const title = try pure.quote(a, p.get("title").?.string, board.max_title_bytes);
    if (said.len == 0 or title.len == 0) return error.EmptyMessage;
    var busy: usize = 0;
    for (all) |member| busy += @intFromBool(member.term.agent_state == .running or (member.term.task.launched and !member.term.task.ran));
    if (busy >= pure.max_running) return error.TooManyTasksRunning;
    var folder_buf: PathBuf = undefined;
    const folder = localFolder(self, caller.term, &folder_buf) orelse return error.NoFolder;
    const own = if (p.get("place")) |v| std.mem.eql(u8, v.string, "own_folder") else task_list.mainRepo(self, folder, try a.create(PathBuf)) != null;
    const viewed = if (self.tabs.items.len > 0) pane_ops.activePane(self).activeTerm().surface.id else null;
    const key = try task_launch.begin(self, .{
        .prompt = try std.mem.concat(a, u8, &.{ i18n.t(.chief_tag), said }),
        .title = title,
        .provider = if (p.get("agent")) |v| std.meta.stringToEnum(task_launch.Provider, v.string).? else try commonProvider(project, a),
        .place = if (own) .worktree else .here,
        .at = folder,
    });
    if (task_list.findTerm(self, key)) |found| found.term.task.errand = true; // 끝나면 총괄에게 알린다
    if (viewed) |surface| _ = self.activateSurfaceById(surface);
    return json(a, .{ .id = key, .title = title, .status = "starting", .folder = if (own) "own_folder" else "project_folder" });
}

const Entry = struct {
    id: u64,
    title: []const u8,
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
};

fn describe(a: std.mem.Allocator, member: Found) !Entry {
    const term = member.term;
    const slot = agent_ops.primaryHookSlot(member.owner, term);
    const ask = slot.transcript.owned.ask();
    const reply = slot.transcript.reply();
    const since = term.task.since(term.agent_state == .running);
    const running = term.agent_kind != .none;
    const waiting: ?[]const u8 = if (!running) null else if (term.agent_state == .blocked) slot.tool.text() else if (term.agent_state == .idle and ask.len > 0) ask else null;
    return .{
        .id = term.surface.id,
        .title = try a.dupe(u8, task_list.titleFor(member.owner, term.surface.id) orelse ""),
        .agent = @tagName(runnerOf(term)),
        .state = if (!running) (if (term.task.ran) "stopped" else "starting") else switch (term.agent_state) {
            .running => "working",
            .blocked => "waits_for_approval",
            .idle => if (ask.len > 0) "asked_the_user" else if (term.task.unread) "stopped_working_unseen" else if (term.task.worked or reply.len > 0) "stopped_working" else "ready",
            .unknown => "unknown",
        },
        .minutes_in_state = if (since > 0) @divFloor(@max(task_list.wallMs(member.owner) - since, 0), std.time.ms_per_min) else null,
        .waiting_for = if (waiting) |text| try pure.quote(a, text, 300) else null,
        .last_answer_starts = if (reply.len > 0 and term.agent_state != .running) try pure.quote(a, reply, 400) else null,
        .branch = if (git_ops.termGitBranch(member.owner, term)) |branch| try a.dupe(u8, branch) else null,
        .changed_files = task_merge.changedFiles(member.owner, term.surface.id),
        .set_aside_by_user = if (term.task.settled) true else null,
        .message_queued = if (waitingFor(term.surface.id) != null) true else null,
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
}
