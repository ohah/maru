//! 총괄 화면의 이름 줄에 있는 목록들 — 무엇을 볼지(모든 프로젝트 · 하나), 총괄을 무슨 모델과 effort 로 돌릴지. 계약: docs/task-chief.md.
//!
//! 고른 것은 설정(`agent.lead-model` · `agent.lead-effort`)에 남고, 떠 있는 총괄은 하던 대화를 이어 다시 띄운다. Claude 의 `/model` · `/effort` 를 대신 쳐 주지
//! 않는다 — 그 명령은 사용자의 평소 기본값까지 바꿔 저장한다.
const std = @import("std");
const maru = @import("maru");
const root = @import("../app_session.zig");
const project_view = @import("project_view.zig");
const settings_ops = @import("settings.zig");
const task_chief = @import("task_chief.zig");
const task_launch = @import("task_launch.zig");
const task_list = @import("task_list.zig");
const task_project = @import("task_project.zig");
const pure = maru.session.task_chief;
const i18n = maru.i18n;
const AppSession = root.AppSession;

/// 목록에 싣는 Codex 모델 수.
const max_codex = 12;

pub const State = struct {
    menu: ?Menu = null,

    pub fn deinit(self: *State) void {
        if (self.menu) |*menu| menu.arena.deinit();
        self.menu = null;
    }
};
const Menu = struct {
    arena: std.heap.ArenaAllocator,
    /// 총괄의 터미널.
    key: u64,
    what: enum { model, effort, project, files, task_model, task_effort },
    /// 모델과 effort 면 줄마다 설정에 적을 값, 프로젝트면 그 이름(빈 글 = 모두).
    values: []const []const u8,
    /// 이 목록이 지금 떠 있는 것인지 — 메뉴들이 한 버퍼를 나눠 써서, 다른 것이 열리면 첫 글이 바뀐다.
    first: [*]const u8,
};
/// 이 값의 줄은 고르는 것이 아니라 새 작업들의 목록으로 넘어간다.
const more = "\x00more";
/// 프로젝트 목록 말고는 고를 수 없는 첫 줄이 있다.
fn headersOf(what: @FieldType(Menu, "what")) usize {
    return if (what == .project) 0 else 1;
}

/// 지금 이 총괄을 돌리는(또는 다음에 켤 때 돌릴) 모델의 짧은 이름.
pub fn label(self: *AppSession, a: std.mem.Allocator, provider: task_launch.Provider) ![]const u8 {
    const now = task_chief.configured(self);
    // 설정이 다른 AI 를 가리키면 그것은 다음 총괄의 것이다. 떠 있는 것은 제 기본으로 돈다.
    return nameOf(a, provider, if (now.provider == null or now.provider.? == provider) now.model else "");
}
fn nameOf(a: std.mem.Allocator, provider: task_launch.Provider, model: []const u8) ![]const u8 {
    return switch (provider) {
        .codex => if (model.len > 0) std.fmt.allocPrint(a, "Codex {s}", .{model}) else i18n.t(.lead_model_codex),
        .claude => claudeName(if (model.len > 0) model else pure.default_claude_model) orelse a.dupe(u8, model),
    };
}
fn claudeName(model: []const u8) ?[]const u8 {
    for (pure.claude_models, [_]i18n.Key{ .lead_model_sonnet, .lead_model_opus, .lead_model_haiku, .lead_model_fable }) |known, key| {
        if (std.mem.eql(u8, model, known)) return i18n.t(key);
    }
    return null;
}

pub fn openModels(self: *AppSession, key: u64) void {
    showModels(self, key) catch self.showNoticeKey(.lead_model_failed);
}
fn showModels(self: *AppSession, key: u64) !void {
    const found = task_list.findTerm(self, key) orelse return error.TargetClosed;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const provider: task_launch.Provider = if (task_chief.runnerOf(found.term) == .codex) .codex else .claude;
    const now = task_chief.configured(self);
    const model = if (now.provider == null or now.provider.? == provider) now.model else "";
    const current = switch (provider) {
        .claude => if (model.len > 0) model else pure.default_claude_model,
        .codex => try pure.LeadModel.text(a, .codex, model),
    };
    var labels: std.ArrayList([]const u8) = .empty;
    var values: std.ArrayList([]const u8) = .empty;
    try labels.append(a, i18n.t(.lead_model_head));
    // 설정 파일에 직접 적은 이름도 지금 것으로 보인다.
    if (provider == .claude and claudeName(current) == null) try add(a, &labels, &values, current, current, try std.fmt.allocPrint(a, "Claude {s}", .{current}));
    for (pure.claude_models, [_]i18n.Key{ .lead_model_sonnet_row, .lead_model_opus_row, .lead_model_haiku_row, .lead_model_fable_row }) |value, row| try add(a, &labels, &values, current, value, i18n.t(row));
    try add(a, &labels, &values, current, "codex", i18n.t(.lead_model_codex_row));
    var listed = false;
    for (try codexModels(self, a)) |slug| {
        const value = try pure.LeadModel.text(a, .codex, slug);
        listed = listed or std.mem.eql(u8, value, current);
        try add(a, &labels, &values, current, value, try std.fmt.allocPrint(a, "Codex {s}", .{slug}));
    }
    if (provider == .codex and model.len > 0 and !listed) try add(a, &labels, &values, current, current, try std.fmt.allocPrint(a, "Codex {s}", .{model}));

    try add(a, &labels, &values, current, more, i18n.t(.task_model_more));
    try popUp(self, arena, .{ .lead_model = key }, key, .model, labels.items, values.items);
}
/// 새 작업들의 모델 — Claude 와 Codex 를 따로 정한다. 값은 `claude:<모델>` · `codex:<모델>` 이다(빈 모델 = 평소대로).
fn showTaskModels(self: *AppSession, key: u64) !void {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const agent = &self.loaded_config.config.agent;
    var labels: std.ArrayList([]const u8) = .empty;
    var values: std.ArrayList([]const u8) = .empty;
    try labels.append(a, i18n.t(.task_model_head));
    for ([_]task_launch.Provider{ .claude, .codex }) |provider| {
        const now = if (provider == .codex) agent.task_codex_model else agent.task_claude_model;
        const known: []const []const u8 = if (provider == .codex) try codexModels(self, a) else &pure.claude_models;
        var models: std.ArrayList([]const u8) = .empty;
        try models.append(a, "");
        // 설정 파일에 직접 적은 이름도 지금 것으로 보인다.
        if (now.len > 0) for (known) |name| {
            if (std.mem.eql(u8, name, now)) break;
        } else try models.append(a, now);
        try models.appendSlice(a, known);
        for (models.items) |model| {
            const shown = if (model.len == 0) i18n.t(.task_model_usual) else if (provider == .claude) claudeName(model) orelse model else model;
            const row = i18n.format(try a.alloc(u8, 256), i18n.t(if (provider == .codex) .task_model_codex else .task_model_claude), &.{.{ .s = shown }});
            try add(a, &labels, &values, try std.fmt.allocPrint(a, "{t}:{s}", .{ provider, now }), try std.fmt.allocPrint(a, "{t}:{s}", .{ provider, model }), row);
        }
    }
    try popUp(self, arena, .{ .lead_model = key }, key, .task_model, labels.items, values.items);
}
fn add(a: std.mem.Allocator, labels: *std.ArrayList([]const u8), values: *std.ArrayList([]const u8), on: []const u8, value: []const u8, shown: []const u8) !void {
    try labels.append(a, try std.fmt.allocPrint(a, "{s}{s}", .{ if (std.mem.eql(u8, on, value)) "✓ " else "  ", shown }));
    try values.append(a, try a.dupe(u8, value));
}

/// 「effort high」. 정하지 않았거나 이 AI 에 없는 단계면 「평소대로」다.
pub fn effortLabel(self: *AppSession, a: std.mem.Allocator, provider: task_launch.Provider) ![]const u8 {
    const now = pure.effortFor(provider, self.loaded_config.config.agent.lead_effort);
    // 두 CLI 가 모두 effort 라고 부른다 — 옮기지 않는다.
    return std.fmt.allocPrint(a, "effort {s}", .{if (now.len > 0) now else i18n.t(.lead_effort_usual)});
}
pub fn openEfforts(self: *AppSession, key: u64) void {
    showEfforts(self, key) catch self.showNoticeKey(.lead_model_failed);
}
fn showEfforts(self: *AppSession, key: u64) !void {
    const found = task_list.findTerm(self, key) orelse return error.TargetClosed;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const provider: task_launch.Provider = if (task_chief.runnerOf(found.term) == .codex) .codex else .claude;
    const now = pure.effortFor(provider, self.loaded_config.config.agent.lead_effort);
    var labels: std.ArrayList([]const u8) = .empty;
    var values: std.ArrayList([]const u8) = .empty;
    try labels.append(a, i18n.t(.lead_effort_head));
    try add(a, &labels, &values, now, "", i18n.t(.lead_effort_usual_row));
    const levels: []const []const u8 = switch (provider) {
        .claude => &pure.claude_efforts,
        .codex => codex: {
            // 단계는 모델마다 다르다. 어느 모델인지 모르면(평소 모델) 다 받는 것만 보인다.
            const chosen = task_chief.configured(self);
            const known = if (codexCatalog(self, a)) |text| maru.session.agent_model_catalog.efforts(a, text, if (chosen.provider == .codex) chosen.model else "") catch &.{} else &.{};
            break :codex if (known.len > 0) known else &pure.codex_efforts;
        },
    };
    for (levels) |level| try add(a, &labels, &values, now, level, level);
    try add(a, &labels, &values, now, more, i18n.t(.task_effort_more));
    try popUp(self, arena, .{ .lead_effort = key }, key, .effort, labels.items, values.items);
}
/// 새 작업들의 effort — Claude 와 Codex 가 함께 쓴다. 그 AI 에 없는 단계면 그 작업은 평소대로다.
fn showTaskEfforts(self: *AppSession, key: u64) !void {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const now = self.loaded_config.config.agent.task_effort;
    var labels: std.ArrayList([]const u8) = .empty;
    var values: std.ArrayList([]const u8) = .empty;
    try labels.append(a, i18n.t(.task_model_head));
    try add(a, &labels, &values, now, "", i18n.t(.lead_effort_usual_row));
    for (pure.claude_efforts) |level| try add(a, &labels, &values, now, level, level);
    try popUp(self, arena, .{ .lead_effort = key }, key, .task_effort, labels.items, values.items);
}

/// 무엇을 볼지 — 모든 프로젝트나 하나. 왼쪽 목록의 프로젝트 이름과 같은 일이고, 작업이 모두 「답 필요」·「새 결과」로 올라가 이름이 안 보이는 프로젝트도 여기 있다.
pub fn openProjects(self: *AppSession, key: u64) void {
    showProjects(self, key) catch self.showNoticeKey(.lead_model_failed);
}
fn showProjects(self: *AppSession, key: u64) !void {
    const found = task_list.findTerm(self, key) orelse return error.TargetClosed;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const now = if (project_view.filterOf(self)) |wanted| try std.fmt.allocPrint(a, "={s}", .{try task_chief.nameOf(wanted, a) orelse ""}) else "";
    var labels: std.ArrayList([]const u8) = .empty;
    var values: std.ArrayList([]const u8) = .empty;
    try add(a, &labels, &values, now, "", i18n.t(.chief_all));
    for (task_project.items(self)) |*e| if (!e.archived) try add(a, &labels, &values, now, try std.fmt.allocPrint(a, "={s}", .{e.name}), try a.dupe(u8, e.name));
    next: for (try task_chief.members(null, a)) |member| {
        const name = try std.fmt.allocPrint(a, "={s}", .{try task_list.projectName(member.owner, member.term, a)});
        for (values.items) |known| if (std.mem.eql(u8, known, name)) continue :next;
        try add(a, &labels, &values, now, name, name[1..]);
    }
    // 만든 프로젝트를 보고 있으면 그것을 고치는 일들도 여기 있다.
    if (task_project.get(self, found.term.task.bundle)) |e| {
        try add(a, &labels, &values, now, "!edit", i18n.t(.made_edit));
        try add(a, &labels, &values, now, "!mute", i18n.t(if (e.muted) .made_unmute else .made_mute));
        try add(a, &labels, &values, now, "!archive", i18n.t(.made_archive));
    }
    try add(a, &labels, &values, now, "!new", i18n.t(.made_new));
    for (task_project.items(self)) |*e| if (e.archived) try add(a, &labels, &values, now, try std.fmt.allocPrint(a, "?{d}", .{e.id}), i18n.format(try a.alloc(u8, 160), i18n.t(.made_restore), &.{.{ .s = e.name }}));
    try popUp(self, arena, .{ .lead_projects = key }, key, .project, labels.items, values.items);
}
fn acceptProject(self: *AppSession, key: u64, value: []const u8) !void {
    if (value.len == 0) return task_chief.open(self, null);
    const found = task_list.findTerm(self, key) orelse return error.TargetClosed;
    const id = found.term.task.bundle;
    switch (value[0]) {
        '=' => task_chief.open(self, task_list.foldKey(value[1..])),
        '?' => {
            const back = try std.fmt.parseInt(u32, value[1..], 10);
            try task_project.edit(self, back, .{ .archived = false });
            task_chief.open(self, task_list.foldKey((task_project.get(self, back) orelse return).name));
        },
        else => if (std.mem.eql(u8, value, "!new")) {
            @import("task_composer.zig").openProject(self, 0);
        } else if (std.mem.eql(u8, value, "!edit")) {
            @import("task_composer.zig").openProject(self, id);
        } else if (std.mem.eql(u8, value, "!mute")) {
            try task_project.edit(self, id, .{ .muted = !(task_project.get(self, id) orelse return).muted });
        } else if (std.mem.eql(u8, value, "!archive")) try task_project.edit(self, id, .{ .archived = true }),
    }
}

/// 만든 프로젝트의 폴더와 파일. 폴더는 지금 작업이 선 것들에서 넣고 빼고, 파일은 뺄 수만 있다 — 넣는 것은 총괄에게 말한다(경로를 알아야 한다).
pub fn openFiles(self: *AppSession, project: u64) void {
    showFiles(self, project) catch self.showNoticeKey(.lead_model_failed);
}
fn showFiles(self: *AppSession, project: u64) !void {
    const e = task_project.byKey(self, project) orelse return error.NoSuchProject;
    const lead = project_view.chief(self) orelse return error.NotShown;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const rules = maru.session.task_project;
    var labels: std.ArrayList([]const u8) = .empty;
    var values: std.ArrayList([]const u8) = .empty;
    try labels.append(a, i18n.t(.project_files_head));
    var folders: std.ArrayList([]const u8) = .empty;
    try folders.appendSlice(a, e.folders);
    next: for (try task_project.openFolders(a)) |folder| {
        for (folders.items) |known| if (std.mem.eql(u8, known, folder)) continue :next;
        // 다른 프로젝트에 든 폴더는 옮겨 오지 못한다.
        const remote = std.mem.startsWith(u8, folder, rules.remote_prefix);
        if (task_project.forFolder(self, if (remote) folder[rules.remote_prefix.len..] else folder, remote) == null) try folders.append(a, folder);
    }
    for (folders.items, 0..) |folder, i| {
        try labels.append(a, try std.fmt.allocPrint(a, "{s}{s}", .{ if (i < e.folders.len) "✓ " else "  ", rules.folderName(folder) }));
        try values.append(a, try std.fmt.allocPrint(a, "+{s}", .{folder}));
    }
    for (try task_project.files(self, a, e.id)) |name| {
        try labels.append(a, try std.fmt.allocPrint(a, "✓ {s}", .{name}));
        try values.append(a, try std.fmt.allocPrint(a, "-{s}", .{name}));
    }
    try popUp(self, arena, .{ .made_files = project }, lead.surface.id, .files, labels.items, values.items);
}
fn acceptFile(self: *AppSession, key: u64, value: []const u8) !void {
    const found = task_list.findTerm(self, key) orelse return error.TargetClosed;
    const id = found.term.task.bundle;
    if (value[0] == '+') return task_project.toggleFolder(self, id, value[1..]);
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    try task_project.removeFile(self, arena.allocator(), id, value[1..]);
}

/// 단추 바로 아래에 띄운다. 성공하면 `arena` 를 맡는다.
fn popUp(self: *AppSession, arena: std.heap.ArenaAllocator, button: maru.chrome.components.task_list.Intent, key: u64, what: @FieldType(Menu, "what"), labels: []const []const u8, values: []const []const u8) !void {
    const at = project_view.rectOf(self, button) orelse return error.NotShown;
    settings_ops.closeContextMenu(self);
    const count = @min(labels.len, self.context_menu_items_buf.len);
    @memcpy(self.context_menu_items_buf[0..count], labels[0..count]);
    self.context_menu_items_len = count;
    if (self.lead_menu.menu) |*old| old.arena.deinit();
    self.lead_menu.menu = .{ .arena = arena, .key = key, .what = what, .values = values, .first = labels[0].ptr };
    self.chrome_host.context_menu.showWithHeaders(@intFromFloat(at.x), @intFromFloat(at.y + at.height), count, headersOf(what));
    self.metal_dirty = true;
}

/// Codex 가 제 목록으로 받아 둔 것 가운데 고르는 자리에 보이는 것들. 읽기만 하고, 없으면 빈 목록이다(「평소 모델」은 늘 있다).
fn codexModels(self: *AppSession, a: std.mem.Allocator) ![]const []const u8 {
    const text = codexCatalog(self, a) orelse return &.{};
    var found: std.ArrayList(maru.session.agent_hub.ModelId) = .empty;
    maru.session.agent_model_catalog.append(a, &found, text) catch return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (found.items[0..@min(found.items.len, max_codex)]) |id| try out.append(a, try a.dupe(u8, id.slice()));
    return out.items;
}

/// Codex 가 받아 둔 모델 목록 파일(없으면 null).
fn codexCatalog(self: *AppSession, a: std.mem.Allocator) ?[]const u8 {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const env = struct {
        fn f(name: [:0]const u8) ?[]const u8 {
            return if (std.c.getenv(name)) |value| std.mem.span(value) else null;
        }
    }.f;
    const dir = maru.session.agent_hook_install.configDir(.codex, &dir_buf, env("CODEX_HOME"), env("HOME")) orelse return null;
    return task_launch.readFile(self, a, std.fmt.allocPrint(a, "{s}/models_cache.json", .{dir}) catch return null, 8 * 1024 * 1024);
}

/// 컨텍스트 메뉴에서 고른 것이 이 목록의 것이면 하고 true.
pub fn acceptMenu(self: *AppSession) bool {
    const state = &self.lead_menu;
    if (state.menu == null or state.menu.?.first != self.context_menu_items_buf[0].ptr) return false;
    var menu = state.menu.?;
    state.menu = null;
    defer menu.arena.deinit();
    const selected = self.chrome_host.context_menu.selected;
    settings_ops.closeContextMenu(self);
    self.context_menu_items_len = 0; // 빌린 글이 곧 사라진다
    const headers = headersOf(menu.what);
    if (selected < headers or selected - headers >= menu.values.len) return true;
    const value = menu.values[selected - headers];
    if (std.mem.eql(u8, value, more)) {
        (if (menu.what == .model) showTaskModels(self, menu.key) else showTaskEfforts(self, menu.key)) catch self.showNoticeKey(.lead_model_failed);
        return true;
    }
    switch (menu.what) {
        .task_model => {
            const colon = std.mem.indexOfScalar(u8, value, ':').?;
            setTask(self, if (value[0..colon].len == "codex".len) .codex_model else .claude_model, value[colon + 1 ..]);
        },
        .task_effort => setTask(self, .effort, value),
        .project => acceptProject(self, menu.key, value) catch self.showNoticeKey(.made_not_saved),
        .files => acceptFile(self, menu.key, value) catch self.showNoticeKey(.made_not_saved),
        inline .model, .effort => |what| task_chief.change(self, menu.key, if (what == .model) .model else .effort, value) catch |err| self.showNoticeKey(if (err == error.LeadIsBusy) .lead_model_busy else .lead_model_failed),
    }
    return true;
}

/// 새 작업들에 쓸 것을 모든 창의 설정에 적는다. 도는 작업에는 닿지 않는다.
fn setTask(self: *AppSession, what: enum { claude_model, codex_model, effort }, value: []const u8) void {
    for (root.liveWindows()) |window| {
        const owned = window.loaded_config.arena.allocator().dupe(u8, value) catch return;
        const agent = &window.loaded_config.config.agent;
        (switch (what) {
            .claude_model => &agent.task_claude_model,
            .codex_model => &agent.task_codex_model,
            .effort => &agent.task_effort,
        }).* = owned;
    }
    settings_ops.markConfigKeyDirty(self, switch (what) {
        .claude_model => "agent.task-claude-model",
        .codex_model => "agent.task-codex-model",
        .effort => "agent.task-effort",
    });
    self.metal_dirty = true;
}
