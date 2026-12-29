//! 「새 작업」 입력창(⌘⇧N) — 할 일을 여러 줄로 적고, 어느 AI 로 어디서 돌릴지 아래 줄에서 고른다. 그림과 편집은
//! `chrome/components/task_composer.zig`, AI 를 띄우는 일은 `task_launch.zig`(새 작업)와 `task_chief.zig`(총괄 대화)가 하고,
//! 여기는 그 둘과 앱(클립보드·끌어 놓기·알림)을 잇는다.
const std = @import("std");
const builtin = @import("builtin");
const maru = @import("maru");
const root = @import("../app_session.zig");
const task_launch = @import("task_launch.zig");
const ime = @import("task_composer_ime.zig");
const task_chief = @import("task_chief.zig");
const task_list = @import("task_list.zig");
const task_project = @import("task_project.zig");
const AppSession = root.AppSession;
const chrome = maru.chrome;
const i18n = maru.i18n;
const view = chrome.components.task_composer;

pub const Method = enum {
    claude_worktree,
    codex_worktree,
    claude_here,
    codex_here,
    /// 이 프로젝트의 총괄 대화에 맡긴다 — 없으면 띄운다.
    chief,
    /// 프로젝트 만들기(또는 고치기)의 줄 — 무엇으로 만드는지는 `State.making` 에 있다.
    make,

    /// 총괄은 프로젝트에 하나라 새 작업의 provider·place 가 없다.
    fn target(self: Method) ?struct { provider: task_launch.Provider, place: task_launch.Place } {
        return switch (self) {
            .claude_worktree => .{ .provider = .claude, .place = .worktree },
            .codex_worktree => .{ .provider = .codex, .place = .worktree },
            .claude_here => .{ .provider = .claude, .place = .here },
            .codex_here => .{ .provider = .codex, .place = .here },
            .chief, .make => null,
        };
    }
};

const Name = struct {
    bytes: [256]u8 = undefined,
    len: usize = 0,

    fn set(self: *Name, value: []const u8) void {
        self.len = maru.terminal.width.truncateToBoundary(value, self.bytes.len);
        @memcpy(self.bytes[0..self.len], value[0..self.len]);
    }
    fn slice(self: *const Name) []const u8 {
        return self.bytes[0..self.len];
    }
};

// 조합 중인 자모는 기록하지 않는다. 확정된 글과 선택의 양 끝만 창마다 보관한다.
const Field = chrome.components.text_field.TextField;
const History = struct {
    const Snapshot = struct {
        text: []u8,
        caret: usize,
        selection: ?Field.Selection,
    };
    const allocator = std.heap.smp_allocator;
    states: std.ArrayList(Snapshot) = .empty,
    index: usize = 0,

    fn clear(h: *History) void {
        while (h.states.pop()) |old| allocator.free(old.text);
        h.states.clearAndFree(allocator);
        h.index = 0;
    }
    fn remember(h: *History, field: *const Field) void {
        if (field.preedit.items.len != 0) return;
        const text = field.text.items;
        if (text.len > 65536) return h.clear();
        if (h.states.items.len > 0) {
            const current = &h.states.items[h.index];
            if (std.mem.eql(u8, current.text, text)) {
                current.caret = field.caret;
                current.selection = field.selection;
                return;
            }
        }
        while (h.states.items.len > h.index + 1) allocator.free(h.states.pop().?.text);
        if (h.states.items.len == 33) allocator.free(h.states.orderedRemove(0).text);
        h.states.ensureUnusedCapacity(allocator, 1) catch return h.clear();
        h.states.appendAssumeCapacity(.{ .text = allocator.dupe(u8, text) catch return h.clear(), .caret = field.caret, .selection = field.selection });
        h.index = h.states.items.len - 1;
    }
    fn travel(h: *History, self: *AppSession, redo: bool) void {
        if (!ime.commitAll(self)) return;
        const field = &self.chrome_host.task_composer.field;
        h.remember(field);
        if (if (redo) h.index + 1 >= h.states.items.len else h.index == 0) return;
        const dest = if (redo) h.index + 1 else h.index - 1;
        const state = h.states.items[dest];
        field.text.ensureTotalCapacity(self.allocator, state.text.len) catch return;
        field.setText(self.allocator, state.text) catch return;
        field.caret = state.caret;
        field.selection = state.selection;
        h.index = dest;
        textChanged(self);
    }
};

pub fn remember(self: *AppSession) void {
    self.task_composer_state.history.remember(&self.chrome_host.task_composer.field);
}

pub const State = struct {
    history: History = .{},
    /// 연 순간에 정한 줄 — 떠 있는 동안 뒤 터미널의 폴더가 바뀌어도 줄이 밑에서 움직이지 않는다.
    methods: [@max(std.enums.values(Method).len, max_rows)]Method = undefined,
    count: usize = 0,
    project: Name = .{},
    folder: Name = .{},
    // 작성 중 연결이 끊기거나 다른 경로로 바뀌었으면 원래 글을 다른 작업에 보내지 않는다.
    ssh_identity: ?u64 = null,
    unresolved: bool = false,
    /// 마지막으로 실행한 줄 — 다음에 열 때 먼저 골라 둔다(이 창이 사는 동안만).
    last: ?Method = null,
    /// 프로젝트를 만드는 중이다. null 이면 새 작업이다.
    making: ?Making = null,
    /// 만들지 못한 까닭 — 글을 고치면 사라진다.
    complaint: ?i18n.Key = null,

    pub const Making = struct {
        arena: std.heap.ArenaAllocator,
        /// 고치는 프로젝트의 번호(0 이면 새로 만든다).
        id: u32,
        rows: []const Row,
        /// 쓰다 만 할 일 글 — 창을 닫으면 돌려놓는다.
        stash: []const u8,
    };
    pub const Row = struct { title: []const u8, folders: []const []const u8 = &.{} };
    const max_rows = 9;

    pub fn deinit(self: *State) void {
        self.history.clear();
        if (self.making) |*making| making.arena.deinit();
        self.making = null;
    }

    /// 새 폴더는 git 저장소에서만 만들 수 있다 — 아니면 그 줄 둘은 내지 않는다.
    pub fn fill(self: *State, project: ?task_launch.Project, cwd: []const u8) void {
        self.count = 0;
        self.project.set("");
        self.folder.set(std.fs.path.basename(cwd));
        if (project) |p| if (p.is_repo) {
            self.project.set(p.name);
            self.add(.claude_worktree);
            self.add(.codex_worktree);
        };
        self.add(.claude_here);
        self.add(.codex_here);
        self.add(.chief);
    }

    fn add(self: *State, method: Method) void {
        self.methods[self.count] = method;
        self.count += 1;
    }

    fn rowOf(self: *const State, method: Method) ?usize {
        return std.mem.indexOfScalar(Method, self.methods[0..self.count], method);
    }
};

/// 시험은 AI 를 띄우지 않고 여기 적힌 것만 본다.
pub const testing = if (builtin.is_test) struct {
    pub var intercept = true;
    pub var fail = false;
    pub var launches: usize = 0;
    pub var method: ?Method = null;
    pub var request: task_launch.Request = undefined;
    var prompt: [256]u8 = undefined;

    fn record(chosen: Method, text: []const u8) !void {
        launches += 1;
        method = chosen;
        if (chosen.target()) |t| {
            const n = @min(text.len, prompt.len);
            @memcpy(prompt[0..n], text[0..n]);
            request = .{ .prompt = prompt[0..n], .provider = t.provider, .place = t.place };
        }
        if (fail) return error.TestLaunchFailed;
    }
} else struct {};

/// 프로젝트 만들기 — 첫 줄이 이름, 나머지가 목표다. 아래 줄에서 어느 폴더로 시작할지 고른다. `id` 가 있으면 그 프로젝트의 이름과 목표를 고친다.
pub fn openProject(self: *AppSession, id: u32) void {
    showProject(self, id) catch self.showNoticeKey(.made_not_saved);
}
fn showProject(self: *AppSession, id: u32) !void {
    const picker = &self.chrome_host.task_composer;
    if (picker.open) closed(self);
    self.dismissMessageOverlays();
    const state = &self.task_composer_state;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var rows: std.ArrayList(State.Row) = .empty;
    const e = task_project.get(self, id);
    if (e != null) try rows.append(a, .{ .title = i18n.t(.made_save) }) else {
        const rules = maru.session.task_project;
        var free: std.ArrayList([]const u8) = .empty;
        for (try task_project.openFolders(a)) |folder| {
            const remote = std.mem.startsWith(u8, folder, rules.remote_prefix);
            if (task_project.forFolder(self, if (remote) folder[rules.remote_prefix.len..] else folder, remote) == null) try free.append(a, folder);
        }
        for (free.items[0..@min(free.items.len, State.max_rows - 2)]) |folder| try rows.append(a, .{
            .title = i18n.format(try a.alloc(u8, 256), i18n.t(.made_with), &.{.{ .s = rules.folderName(folder) }}),
            .folders = try a.dupe([]const u8, &.{folder}),
        });
        if (free.items.len > 1) try rows.append(a, .{ .title = i18n.t(.made_with_all), .folders = free.items });
        try rows.append(a, .{ .title = i18n.t(.made_with_none) });
    }
    const stash = try a.dupe(u8, picker.field.text.items);
    picker.clear();
    if (e) |known| try picker.field.insertText(self.allocator, if (known.goal.len > 0) try std.fmt.allocPrint(a, "{s}\n{s}", .{ known.name, known.goal }) else known.name);
    state.deinit();
    state.making = .{ .arena = arena, .id = id, .rows = rows.items, .stash = stash };
    state.count = rows.items.len;
    @memset(state.methods[0..state.count], .make);
    remember(self);
    picker.show();
    picker.selected = 0;
    moved(self);
}

pub fn open(self: *AppSession) void {
    const picker = &self.chrome_host.task_composer;
    if (picker.open) return closed(self);
    self.dismissMessageOverlays();
    const state = &self.task_composer_state;
    var project_buf: [std.fs.max_path_bytes]u8 = undefined;
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    // 총괄을 보고 있으면 거기서 보던 프로젝트(없으면 최근에 쓰던 것)에서 띄운다 — 총괄의 폴더 이름을 「지금 폴더」라고 보이지 않게.
    const lead = self.tabs.items.len > 0 and @import("pane.zig").activePane(self).activeTerm().task.chief;
    const cwd = if (lead) task_chief.recentFolder(self, &cwd_buf) else @import("git.zig").activeTerminalCwd(self, &cwd_buf);
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    state.unresolved = false;
    state.ssh_identity = null;
    const remote = task_launch.currentRemote(self, a) catch blk: {
        state.unresolved = true;
        break :blk null;
    };
    if (remote) |target| {
        state.fill(null, target.cwd);
        state.ssh_identity = @import("task_remote.zig").identity(target.dest, target.cwd);
        state.folder.set(std.fmt.allocPrint(a, "{s} · {s}", .{ target.dest, std.fs.path.basename(target.cwd) }) catch target.dest);
    } else state.fill(if (state.unresolved) null else task_launch.project(self, &project_buf), cwd orelse "");

    remember(self);
    picker.show(); // 보내지 못한 글(다른 알림이 창을 닫았거나 시작에 실패했을 때)은 그대로 있다 — 할 일은 다시 치기 아깝다
    picker.field.clearSelection();
    if (state.last) |last| picker.selected = state.rowOf(last) orelse 0;
    moved(self);
}

/// 창만 내린다 — 적은 글은 다음에 열 때 남아 있다(버리는 것은 Esc 와 실행 성공뿐).
pub fn closed(self: *AppSession) void {
    const picker = &self.chrome_host.task_composer;
    // 조합 중이던 글자도 글이다. 입력기가 이미 놓은 조합이면(확정 거절) 지울 수 없는 글자로 남기지 않는다.
    if (!ime.commitAll(self)) picker.field.preedit.clearRetainingCapacity();
    picker.hide();
    if (self.task_composer_state.making) |*making| {
        // 쓰다 만 할 일은 그대로 돌려놓는다.
        picker.clear();
        picker.field.insertText(self.allocator, making.stash) catch {};
        self.task_composer_state.deinit();
    }
    self.metal_dirty = true;
}

/// Esc 가 글을 버리지 않는 길이 — 다시 치기 아까운 글은 남겨 두고 닫는다.
const keep_chars = 60;

fn worthKeeping(self: *const AppSession) bool {
    if (self.task_composer_state.making != null) return false;
    const text = std.mem.trim(u8, self.chrome_host.task_composer.field.text.items, " \t\r\n");
    if (std.mem.indexOfScalar(u8, text, '\n') != null) return true;
    return (std.unicode.utf8CountCodepoints(text) catch text.len) > keep_chars;
}

/// 지금 글의 배치. 그림·키·누른 자리가 모두 이것을 본다.
fn layout(self: *AppSession, arena: std.mem.Allocator) ?view.Shown {
    return (view.shown(&self.chrome_host.task_composer, self.buildChromeProps(), self.task_composer_state.count, arena) catch null) orelse null;
}

/// 커서가 옮겨진 뒤 — 보이는 자리로 굴리고 다시 그린다.
fn moved(self: *AppSession) void {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    if (layout(self, arena.allocator())) |now| view.follow(&self.chrome_host.task_composer, now);
    self.resetCursorBlink();
    self.metal_dirty = true;
}

/// 글이 바뀐 뒤(입력기도 부른다).
pub fn textChanged(self: *AppSession) void {
    if (!self.task_composer_ime.model.in_key) remember(self);
    self.chrome_host.task_composer.focus = .text;
    self.task_composer_state.complaint = null;
    self.chrome_host.task_composer.cursor = .{};
    moved(self);
}

/// 창이 열려 있으면 모든 키가 여기로 온다 — 뒤 터미널로 새지 않는다.
pub fn key(self: *AppSession, event: maru.terminal.KeyEvent) bool {
    if (self.inputFocus() != .task_composer) return false;
    const picker = &self.chrome_host.task_composer;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const now = layout(self, arena.allocator()) orelse {
        if (event.key == .escape) closed(self); // 그릴 자리가 없는 창도 닫을 수는 있어야 한다
        return true;
    };
    remember(self);
    var k = @import("input.zig").chromeInputFromKeyEvent(event).key;
    switch (event.key) {
        .delete => {
            picker.field.deleteForward();
            textChanged(self);
            return true;
        },
        // Home·End 는 ⌘←·⌘→ 와 같다(보이는 줄의 처음·끝).
        .home, .end => {
            k.key = if (event.key == .home) .left else .right;
            k.mods.command = true;
        },
        // 한글 입력 중에도 물리 글자로 본다(Swift 의 ⌘V 와 같은 정책).
        .char => |c| if (k.mods.command or k.mods.control) {
            k.codepoint = event.layout_codepoint orelse event.base_codepoint orelse c;
        },
        else => {},
    }
    if (k.key == .char and k.mods.command and !k.mods.control and !k.mods.option and (k.codepoint == 'z' or k.codepoint == 'Z')) {
        self.task_composer_state.history.travel(self, k.mods.shift);
        return true;
    }
    switch (view.handle(self.allocator, picker, k, now)) {
        .ignored => shortcut(self, k),
        .handled => self.metal_dirty = true,
        .moved => moved(self),
        .edited => textChanged(self),
        .cut => if (copy(self)) {
            _ = picker.field.deleteSelection();
            textChanged(self);
        },
        .start => accept(self),
        .cancel => {
            if (!worthKeeping(self)) {
                picker.clear();
                self.task_composer_state.history.clear();
            }
            closed(self);
        },
    }
    return true;
}

/// 편집이 쓰지 않는 ⌘ 조합. 클립보드는 OS 것이라 읽어 오라고 부탁만 하고, 글은 `paste` 로 온다. 나머지는 삼킨다 — 쓰던 창이
/// 잘못 누른 단축키 하나로 닫히지 않게.
fn shortcut(self: *AppSession, k: chrome.input.InputEvent.KeyEvent) void {
    if (k.key != .char or !k.mods.command or k.mods.control or k.mods.option or k.codepoint >= 0x80) return;
    switch (std.ascii.toLower(@intCast(k.codepoint))) {
        'v' => self.pending_clipboard_action = .paste,
        'c' => _ = copy(self),
        'n' => if (k.mods.shift) closed(self), // 연 키로 닫는다
        'w', 'q' => closed(self),
        else => {},
    }
}

/// 고른 글을 클립보드로 보낸다. 고른 것이 없으면 false.
fn copy(self: *AppSession) bool {
    const text = selectedText(self);
    if (text.len == 0) return false;
    const owned = self.allocator.dupe(u8, text) catch return false;
    if (self.chrome_clipboard_write.len > 0) self.allocator.free(self.chrome_clipboard_write);
    self.chrome_clipboard_write = owned;
    return true;
}

pub fn selectedText(self: *const AppSession) []const u8 {
    const field = &self.chrome_host.task_composer.field;
    const sel = field.selection orelse return "";
    return field.text.items[sel.lo()..sel.hi()];
}

/// 글 칸에서 ⌥Enter 는 줄바꿈이다. 입력기는 같은 키로 한자를 찾으므로, 글을 골라 둔 동안에는 입력기에 양보한다.
pub fn ownsChord(self: *const AppSession, event: maru.terminal.KeyEvent) bool {
    const mods = event.modifiers;
    if (mods.command and !mods.option and !mods.control and event.key == .char) {
        const cp = event.layout_codepoint orelse event.base_codepoint orelse event.key.char;
        if (cp == 'z' or cp == 'Z') return true;
    }
    return event.key == .enter and mods.option and !mods.command and !mods.control and self.chrome_host.task_composer.field.selection == null;
}

/// 붙여넣기·끌어 놓기. `paths` 면 NUL 로 나뉜 파일 경로다 — 터미널에 놓을 때처럼 이스케이프하고, 앞뒤 글과 붙지 않게 띄운다.
pub fn paste(self: *AppSession, bytes: []const u8, paths: bool) void {
    const a = self.allocator;
    if (!ime.commitAll(self)) return;
    const text = (if (paths) pathText(self, bytes) else lineEnds(a, bytes)) catch return;
    defer a.free(text);
    if (text.len == 0) return;
    _ = ime.insert(self, text, null);
}

/// CRLF·CR 을 LF 로 맞춘다. 나머지 위생은 `ime.insert` 가 커밋 상자와 같은 규칙으로 한다.
fn lineEnds(a: std.mem.Allocator, bytes: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.ensureTotalCapacity(a, bytes.len);
    for (bytes, 0..) |c, i| {
        if (c == '\r' and i + 1 < bytes.len and bytes[i + 1] == '\n') continue;
        out.appendAssumeCapacity(if (c == '\r') '\n' else c);
    }
    return out.toOwnedSlice(a);
}

fn pathText(self: *AppSession, tokens: []const u8) ![]u8 {
    const a = self.allocator;
    const field = &self.chrome_host.task_composer.field;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const at = if (field.selection) |sel| sel.lo() else field.caret;
    if (at > 0 and std.mem.indexOfScalar(u8, " \t\n", field.text.items[at - 1]) == null) try out.append(a, ' ');
    var it = std.mem.tokenizeScalar(u8, tokens, 0);
    while (it.next()) |token| {
        if (std.mem.indexOf(u8, token, "://") != null) {
            try out.appendSlice(a, token); // 주소는 이스케이프하면 다른 주소가 된다
        } else {
            const escaped = try AppSession.shellEscapeJoin(a, token);
            defer a.free(escaped);
            try out.appendSlice(a, escaped);
        }
        try out.append(a, ' ');
    }
    return out.toOwnedSlice(a);
}

pub fn accept(self: *AppSession) void {
    const state = &self.task_composer_state;
    const picker = &self.chrome_host.task_composer;
    if (picker.selected >= state.count) return;
    if (!ime.commitAll(self)) return; // 줄을 마우스로 고르면 조합 중이던 글자가 아직 글에 없다
    const method = state.methods[picker.selected];
    if (method == .make) return makeProject(self, picker.selected);
    state.last = method;
    closed(self); // 먼저 닫는다 — 총괄은 떠 있는 오버레이가 있으면 시작을 거절한다
    const text = std.mem.trim(u8, picker.field.text.items, " \t\r\n");
    launch(self, method, text) catch {
        self.showNoticeKey(if (method == .chief) .chief_failed else .task_new_failed);
        return;
    };
    picker.clear();
    state.history.clear();
}

/// 이름이 잘못됐으면 창을 닫지 않고 그 자리에서 말한다 — 적은 글이 사라지지 않게.
fn makeProject(self: *AppSession, row: usize) void {
    const making = self.task_composer_state.making orelse return;
    const picker = &self.chrome_host.task_composer;
    const text = maru.session.task_project.split(picker.field.text.items) orelse return refuse(self, .made_needs_name);
    const id = if (making.id > 0) id: {
        task_project.edit(self, making.id, .{ .name = text.name, .goal = text.goal }) catch |err| return refuse(self, reasonOf(err));
        break :id making.id;
    } else task_project.create(self, text.name, text.goal, making.rows[row].folders) catch |err| return refuse(self, reasonOf(err));
    closed(self);
    if (making.id == 0) task_chief.open(self, task_list.foldKey((task_project.get(self, id) orelse return).name));
}
fn reasonOf(err: anyerror) i18n.Key {
    return switch (err) {
        error.ProjectNameIsTaken => .made_name_taken,
        error.BadProjectName, error.GoalTooLong => .made_needs_name,
        else => .made_not_saved,
    };
}
fn refuse(self: *AppSession, key_: i18n.Key) void {
    self.task_composer_state.complaint = key_;
    self.metal_dirty = true;
}

fn launch(self: *AppSession, method: Method, text: []const u8) !void {
    if (builtin.is_test and testing.intercept) return testing.record(method, text);
    const state = &self.task_composer_state;
    if (state.unresolved) return error.NoFolder;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const remote = try task_launch.currentRemote(self, a);
    const now: ?u64 = if (remote) |target| @import("task_remote.zig").identity(target.dest, target.cwd) else null;
    if (now != state.ssh_identity) return error.NoFolder;
    if (method.target()) |t| return task_launch.start(self, .{ .prompt = text, .provider = t.provider, .place = t.place, .ssh = remote });
    if (self.tabs.items.len > 0) {
        const term = @import("pane.zig").activePane(self).activeTerm();
        if (term.task.chief) {
            if (@import("project_view.zig").filterOf(self)) |filter| return task_chief.start(self, filter, text);
        } else if (task_list.isTask(term)) {
            return task_chief.start(self, task_list.foldKey(try task_list.projectName(self, term, a)), text);
        }
    }
    if (remote != null) return error.NoFolder;
    var folder_buf: [std.fs.max_path_bytes]u8 = undefined;
    const target = task_launch.project(self, &folder_buf) orelse return error.NoFolder;
    try task_chief.start(self, task_list.foldKey(target.name), text);
}

/// 글 칸은 누르면 커서, 끌면 선택, 두 번 누르면 낱말, 세 번이면 줄이다. 고르는 줄은 누르면 바로 시작하고, 보이는 창 밖이면
/// 닫는다(다른 피커와 같다).
pub fn mouse(self: *AppSession, kind: i32, x: f64, y: f64, button: i32, mods: i32) void {
    const picker = &self.chrome_host.task_composer;
    if (button != 0) return;
    if (kind == 3) picker.dragging = false;
    if (kind == 3 or kind == 2 and !picker.dragging) return;
    // 조합 중이면 먼저 확정한다 — 조합 글자가 낀 화면과 글의 자리가 달라 누른 곳과 커서가 어긋난다.
    if (!ime.commitAll(self)) return;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const now = layout(self, arena.allocator()) orelse return closed(self);
    if (kind == 2) {
        view.placeAt(picker, now, x, y, true);
        return moved(self);
    }
    switch (view.hit(now, self.buildChromeProps(), x, y)) {
        .outside => closed(self),
        .panel => {},
        .text => {
            const shift = mods & 4 != 0; // xterm 비트
            view.placeAt(picker, now, x, y, shift);
            if (kind == 4) picker.field.selectWordAt(picker.field.caret, chrome.components.text_area.word_separators);
            if (kind == 5) selectLine(&picker.field);
            picker.dragging = kind == 1;
            moved(self);
        },
        .choice => |row| if (kind == 1) {
            picker.selected = row;
            accept(self);
            self.swallow_multi_click = true; // 같은 겹클릭의 둘째 누름이 새 터미널로 새지 않게
        },
    }
}

/// 커서가 선 논리 줄(줄바꿈까지).
fn selectLine(field: *chrome.components.text_field.TextField) void {
    const text = field.text.items;
    const from = if (std.mem.lastIndexOfScalar(u8, text[0..field.caret], '\n')) |at| at + 1 else 0;
    const to = if (std.mem.indexOfScalarPos(u8, text, field.caret, '\n')) |at| at + 1 else text.len;
    if (from == to) return;
    field.selection = .{ .anchor = from, .focus = to };
    field.caret = to;
}

/// 휠 — 넘치는 글만 구른다. 창이 떠 있는 동안 뒤 터미널은 구르지 않는다.
pub fn scroll(self: *AppSession, lines: i64) void {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const now = layout(self, arena.allocator()) orelse return;
    if (view.scroll(&self.chrome_host.task_composer, now, -lines)) self.metal_dirty = true;
}

/// 입력기 후보창이 설 자리.
pub fn caretRect(self: *AppSession) ?chrome.draw.Rect {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    return view.caretRect(layout(self, arena.allocator()) orelse return null);
}

pub fn frame(self: *AppSession, arena: std.mem.Allocator) !?view.Frame {
    return .{ .now = layout(self, arena) orelse return null, .content = try content(self, arena) };
}

/// 새 작업에 정해 둔 모델과 effort 가 있으면 줄 끝에 함께 말한다.
fn helpFor(self: *const AppSession, arena: std.mem.Allocator, provider: task_launch.Provider, hint: []const u8) ![]const u8 {
    const agent = &self.loaded_config.config.agent;
    const model = if (provider == .codex) agent.task_codex_model else agent.task_claude_model;
    const effort = maru.session.task_chief.effortFor(provider, agent.task_effort);
    if (model.len == 0 and effort.len == 0) return hint;
    return std.fmt.allocPrint(arena, "{s}{s}{s} · {s}", .{ model, if (model.len > 0 and effort.len > 0) " " else "", effort, hint });
}

fn content(self: *const AppSession, arena: std.mem.Allocator) !view.Content {
    const state = &self.task_composer_state;
    if (state.making) |*making| {
        const rows = try arena.alloc(view.Choice, making.rows.len);
        for (rows, making.rows) |*choice, row| choice.* = .{ .title = row.title, .help = "" };
        return .{
            .heading = i18n.t(if (making.id > 0) .made_heading_edit else .made_heading),
            .project = if (state.complaint) |why| i18n.t(why) else "",
            .placeholder = i18n.t(.made_ask),
            .keys = i18n.t(if (making.id > 0) .made_save_keys else .task_new_keys),
            .choices = rows,
        };
    }
    const choices = try arena.alloc(view.Choice, state.count);
    for (choices, state.methods[0..state.count]) |*choice, method| {
        choice.* = if (method.target()) |t| .{
            .title = i18n.format(try arena.alloc(u8, 128), i18n.t(if (t.place == .worktree) .task_new_folder else .task_new_here), &.{.{ .s = t.provider.label() }}),
            .help = try helpFor(self, arena, t.provider, i18n.t(if (t.place == .worktree) .task_new_folder_hint else .task_new_here_hint)),
        } else .{ .title = i18n.t(.task_new_chief), .help = i18n.t(.task_new_chief_hint) };
    }
    return .{
        .heading = i18n.t(.task_new_heading),
        .project = if (state.project.len > 0) state.project.slice() else state.folder.slice(),
        .placeholder = i18n.t(.task_new_ask),
        .keys = i18n.t(if (worthKeeping(self)) .task_new_keys_keep else .task_new_keys),
        .choices = choices,
    };
}
