//! 「새 작업」 입력창(⌘⇧N) — 할 일을 적고, 어느 AI 로 어디서 돌릴지 아래 줄에서 고른다.
//! 팔레트 컴포넌트를 그대로 쓰지만 입력 글은 **필터가 아니라 할 일**이다: 글자를 쳐도 줄은 그대로다. AI 를 띄우는 일은
//! `task_launch.zig`(새 작업)와 `control_agent_hub.zig`(총괄)가 하고, 여기는 고르는 화면만 든다.
const std = @import("std");
const builtin = @import("builtin");
const maru = @import("maru");
const root = @import("../app_session.zig");
const task_launch = @import("task_launch.zig");
const ime = @import("task_composer_ime.zig");
const broker = @import("../control_agent_hub.zig");
const AppSession = root.AppSession;
const chrome = maru.chrome;
const i18n = maru.i18n;
const palette = chrome.components.palette;
const overlay_input = chrome.components.overlay_input;

pub const Method = enum {
    claude_worktree,
    codex_worktree,
    claude_here,
    codex_here,
    controller,

    /// 총괄은 따로 뜨므로(`broker.start`) 새 작업의 provider·place 가 없다.
    fn target(self: Method) ?struct { provider: task_launch.Provider, place: task_launch.Place } {
        return switch (self) {
            .claude_worktree => .{ .provider = .claude, .place = .worktree },
            .codex_worktree => .{ .provider = .codex, .place = .worktree },
            .claude_here => .{ .provider = .claude, .place = .here },
            .codex_here => .{ .provider = .codex, .place = .here },
            .controller => null,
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

pub const State = struct {
    /// 연 순간에 정한 줄 — 떠 있는 동안 뒤 터미널의 폴더가 바뀌어도 줄이 밑에서 움직이지 않는다.
    methods: [std.enums.values(Method).len]Method = undefined,
    count: usize = 0,
    project: Name = .{},
    folder: Name = .{},
    prompt_buf: [160]u8 = undefined,
    /// 마지막으로 실행한 줄 — 다음에 열 때 먼저 골라 둔다(이 창이 사는 동안만).
    last: ?Method = null,
    scroll: chrome.ui.scroll_area.State = .{},

    /// 새 폴더는 git 저장소에서만 만들 수 있다 — 아니면 그 줄 둘은 내지 않는다.
    pub fn fill(self: *State, project: ?task_launch.Project, cwd: []const u8) void {
        self.count = 0;
        self.scroll = .{};
        self.project.set("");
        self.folder.set(std.fs.path.basename(cwd));
        if (project) |p| if (p.is_repo) {
            self.project.set(p.name);
            self.add(.claude_worktree);
            self.add(.codex_worktree);
        };
        self.add(.claude_here);
        self.add(.codex_here);
        self.add(.controller);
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

pub fn open(self: *AppSession) void {
    const picker = &self.chrome_host.task_composer;
    if (picker.open) return closed(self);
    self.dismissMessageOverlays();
    const state = &self.task_composer_state;
    var project_buf: [std.fs.max_path_bytes]u8 = undefined;
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    state.fill(task_launch.project(self, &project_buf), @import("git.zig").activeTerminalCwd(self, &cwd_buf) orelse "");

    // `show` 는 입력을 비운다. 보내지 못한 글(다른 알림이 창을 닫았거나 시작에 실패했을 때)은 되살린다 — 할 일은 다시 치기 아깝다.
    var kept: std.ArrayList(u8) = .empty;
    std.mem.swap(std.ArrayList(u8), &kept, &picker.input.query);
    picker.show();
    std.mem.swap(std.ArrayList(u8), &kept, &picker.input.query);
    kept.deinit(self.allocator);

    refreshPrompt(self);
    picker.setResultCount(state.count);
    if (state.last) |last| picker.selected = state.rowOf(last) orelse 0;
    self.resetCursorBlink();
    self.metal_dirty = true;
}

/// 입력 앞의 글 — 어느 프로젝트에 시키는지 늘 보이고, 비었을 때는 무엇을 적을지 묻는다(적기 시작하면 자리를 글에 내준다).
fn refreshPrompt(self: *AppSession) void {
    const state = &self.task_composer_state;
    const picker = &self.chrome_host.task_composer;
    const name = if (state.project.len > 0) state.project.slice() else state.folder.slice();
    const empty = picker.input.query.items.len == 0 and picker.input.preedit.items.len == 0;
    picker.prompt = if (name.len == 0) i18n.t(.task_new_prompt) else i18n.format(&state.prompt_buf, if (empty) i18n.t(.task_new_ask) else "{0} › ", &.{.{ .s = name[0..maru.terminal.width.truncateToBoundary(name, 60)] }});
}

/// 창만 내린다 — 적은 글은 다음에 열 때 남아 있다(버리는 것은 Esc 와 실행 성공뿐).
pub fn closed(self: *AppSession) void {
    self.chrome_host.task_composer.hide();
    self.metal_dirty = true;
}

/// 팔레트 컴포넌트가 「닫기」로 받는 키 중 글을 쓰다 흔히 누르는 것을 먼저 가져온다.
pub fn keyIntercept(self: *AppSession, event: maru.terminal.KeyEvent) bool {
    if (self.inputFocus() != .task_composer) return false;
    const picker = &self.chrome_host.task_composer;
    const mods = event.modifiers;
    switch (event.key) {
        .escape => {
            picker.input.clear();
            closed(self);
            return true;
        },
        // 한 줄 입력이라 좌우 이동은 없다. 그래도 창이 닫히면 안 된다.
        .arrow_left, .arrow_right, .tab => return true,
        .char => |c| {
            if (!mods.command or mods.control or mods.option or mods.shift) return false;
            // 한글 입력 중에도 물리 V 로 본다(Swift 의 ⌘V 와 같은 정책). 클립보드는 OS 것이라 읽어 오라고 부탁만 하고, 글은 `paste` 로 온다.
            const key = event.layout_codepoint orelse event.base_codepoint orelse c;
            if (key != 'v' and key != 'V') return false;
            self.pending_clipboard_action = .paste;
            return true;
        },
        else => return false,
    }
}

/// 붙여넣기 — 한 줄 입력이라 줄바꿈·탭·경로 구분(NUL)은 빈칸 하나로 바꾸고 나머지 제어문자는 버린다.
pub fn paste(self: *AppSession, bytes: []const u8) void {
    if (!std.unicode.utf8ValidateSlice(bytes)) return;
    const clean = self.allocator.alloc(u8, bytes.len) catch return;
    defer self.allocator.free(clean);
    var n: usize = 0;
    for (bytes) |c| {
        const gap = c == '\n' or c == '\r' or c == '\t' or c == 0;
        if (gap and (n == 0 or clean[n - 1] == ' ')) continue;
        if (!gap and (c < ' ' or c == 0x7f)) continue;
        clean[n] = if (gap) ' ' else c;
        n += 1;
    }
    if (n == 0) return;
    _ = ime.commitAll(self);
    _ = ime.insert(self, clean[0..n], null);
    self.resetCursorBlink();
    self.metal_dirty = true;
}

pub fn accept(self: *AppSession) void {
    const state = &self.task_composer_state;
    const picker = &self.chrome_host.task_composer;
    if (picker.selected >= state.count) return;
    _ = ime.commitAll(self); // 줄을 마우스로 고르면 조합 중이던 글자가 아직 글에 없다
    const method = state.methods[picker.selected];
    state.last = method;
    closed(self); // 먼저 닫는다 — 총괄은 떠 있는 오버레이가 있으면 시작을 거절한다
    const text = std.mem.trim(u8, picker.input.query.items, " \t\r\n");
    launch(self, method, text) catch {
        self.showNoticeKey(if (method == .controller) .hub_start_failed else .task_new_failed);
        return;
    };
    if (method != .controller) picker.input.clear();
}

fn launch(self: *AppSession, method: Method, text: []const u8) !void {
    if (builtin.is_test and testing.intercept) return testing.record(method, text);
    if (method.target()) |t| return task_launch.start(self, .{ .prompt = text, .provider = t.provider, .place = t.place });
    if (broker.canSelectProvider(self, .controller)) {
        return broker.start(self, .controller, broker.selectedProvider(self, .controller));
    }
    if (!broker.focus(self, .controller)) return error.ControllerUnavailable;
}

/// 줄을 누르면 고르고 바로 실행한다. 보이는 패널 밖이면 닫는다(다른 피커와 같다).
pub fn click(self: *AppSession, x: f64, y: f64) void {
    switch (palette.panelHit(self.buildChromeProps(), self.task_composer_state.count, x, y) orelse return) {
        .outside => closed(self),
        .panel => {},
        .row => |row| {
            self.chrome_host.task_composer.selected = row;
            accept(self);
            self.swallow_multi_click = true; // 같은 겹클릭의 둘째 누름이 새 터미널로 새지 않게
        },
    }
}

pub fn rows(self: *AppSession, arena: std.mem.Allocator) ![]palette.Row {
    const state = &self.task_composer_state;
    refreshPrompt(self);
    const layout = overlay_input.panelLayout(self.buildChromeProps()) orelse return &.{};
    const result = try arena.alloc(palette.Row, state.count);
    for (result, state.methods[0..state.count], 0..) |*row, method, i| {
        const title = if (method.target()) |t| i18n.format(
            try arena.alloc(u8, 128),
            i18n.t(if (t.place == .worktree) .task_new_folder else .task_new_here),
            &.{.{ .s = t.provider.label() }},
        ) else i18n.t(.task_new_controller);
        const help = if (method.target()) |t|
            i18n.t(if (t.place == .worktree) .task_new_folder_hint else .task_new_here_hint)
        else if (self.chrome_host.task_composer.input.query.items.len > 0) i18n.t(.task_new_controller_hint) else "";
        // 컴포넌트는 두 칸이 겹치는지 안 본다 — 좁아서 다 못 넣으면 도움말을 뺀다(잘린 도움말은 뜻이 달라진다).
        const fits = overlay_input.displayCols(title) + 8 + overlay_input.displayCols(help) < layout.panel_cols;
        row.* = .{
            .title = title,
            .binding = if (fits) help else "",
            .selected = i == self.chrome_host.task_composer.selected,
        };
    }
    return result;
}
