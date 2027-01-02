//! 사용자가 만든 프로젝트를 파일(`<maru 설정 폴더>/projects.json`)로 남기고 화면과 잇는다. 이름과 폴더의 규칙은 `maru.session.task_project` 에 있다.
//! 계약: docs/task-chief.md.
//!
//! 작업이 어느 묶음에 서는가는 `task_list.projectName` 하나가 정하고, 그가 여기에 묻는다 — 목록 · 카드 · 도구가 저절로 함께 따른다.
const std = @import("std");
const maru = @import("maru");
const root = @import("../app_session.zig");
const task_chief = @import("task_chief.zig");
const task_launch = @import("task_launch.zig");
const task_list = @import("task_list.zig");
const task_wiring = @import("task_wiring.zig");
const pure = maru.session.task_project;
const AppSession = root.AppSession;
var store: maru.app.feature.task.json_store.Store(pure, "projects.json") = .init(std.heap.smp_allocator);

pub fn items(self: *AppSession) []const pure.Entry {
    return store.get(task_wiring.disk(self)).items;
}
pub fn get(self: *AppSession, id: u32) ?*const pure.Entry {
    return pure.byId(items(self), id);
}
/// 목록의 묶음 열쇠(`task_list.foldKey`)로.
pub fn byKey(self: *AppSession, key: u64) ?*const pure.Entry {
    for (items(self)) |*e| if (!e.archived and task_list.foldKey(e.name) == key) return e;
    return null;
}
pub fn byName(self: *AppSession, name: []const u8) ?*const pure.Entry {
    return pure.byName(items(self), name);
}
/// 그 폴더(저장소면 주 저장소)가 든 프로젝트.
pub fn forFolder(self: *AppSession, base: []const u8, remote: bool) ?*const pure.Entry {
    return pure.of(items(self), base, remote);
}
pub fn remoteFolder(a: std.mem.Allocator, dest: []const u8, cwd: []const u8) ![]const u8 {
    if (dest.len == 0) return std.fmt.allocPrint(a, "ssh:{s}", .{std.fs.path.basename(cwd)});
    return std.fmt.allocPrint(a, "ssh:{x:0>16}:{s}", .{ std.hash.Wyhash.hash(1, dest), cwd });
}
pub fn forRemote(self: *AppSession, dest: []const u8, cwd: []const u8) ?*const pure.Entry {
    var buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    const folder = std.fmt.bufPrint(&buf, "ssh:{x:0>16}:{s}", .{ std.hash.Wyhash.hash(1, dest), cwd }) catch return null;
    for (items(self)) |*e| if (!e.archived) {
        for (e.folders) |stored| if (std.mem.eql(u8, folder, stored)) return e;
    };
    return forFolder(self, cwd, true);
}
pub fn muted(self: *AppSession, term: *root.Term) bool {
    const id = if (term.task.chief) term.task.bundle else if (self.task_list.projects.getPtr(term.surface.id)) |known| known.bundle else 0;
    return if (get(self, id)) |e| e.muted else false;
}

// ── 파일 자리 ──

/// 지침 · 기억 · 파일이 있는 폴더.
pub fn dir(self: *AppSession, a: std.mem.Allocator, id: u32) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}/projects/project-{d}", .{ std.fs.path.dirname(self.configPath()) orelse return error.NoConfigFolder, id });
}
pub fn filesDir(self: *AppSession, a: std.mem.Allocator, id: u32) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}/files", .{try dir(self, a, id)});
}
/// 사용자가 넣어 둔 파일들의 이름(가나다순).
pub fn files(self: *AppSession, a: std.mem.Allocator, id: u32) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var at = std.Io.Dir.cwd().openDir(self.io, try filesDir(self, a, id), .{ .iterate = true }) catch return &.{};
    defer at.close(self.io);
    var it = at.iterate();
    while (it.next(self.io) catch null) |entry| if (entry.kind == .file and entry.name[0] != '.' and out.items.len < max_files) try out.append(a, try a.dupe(u8, entry.name));
    std.mem.sort([]const u8, out.items, {}, struct {
        fn before(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.before);
    return out.items;
}
const max_files = 64;
const max_file_bytes = 50 * 1024 * 1024;

/// 총괄과 작업에게 주는 소개.
pub fn about(self: *AppSession, a: std.mem.Allocator, e: *const pure.Entry, lead: bool) ![]const u8 {
    return pure.about(a, e, try filesDir(self, a, e.id), try files(self, a, e.id), lead);
}

// ── 바꾸기 ──

fn put(self: *AppSession, next_id: u32, wanted: []const pure.Entry) !void {
    try store.put(task_wiring.disk(self), .{ .next_id = next_id, .items = wanted });
    // 묶음의 이름을 다시 정하게 한다. 이름은 남겨 둔다 — 폴더를 아직 모르는 터미널이 잠깐 「그 밖」으로 갔다 오지 않게.
    for (root.liveWindows()) |window| {
        var it = window.task_list.projects.valueIterator();
        while (it.next()) |known| known.cwd_hash = 0;
        window.metal_dirty = true;
    }
}
/// 새로 만든다. 그 폴더들에 정해 둔 지침과 기억은 이 프로젝트의 것으로 옮겨 온다(앞의 것은 그대로 있다).
pub fn create(self: *AppSession, name: []const u8, goal: []const u8, folders: []const []const u8) !u32 {
    if (!pure.validName(name)) return error.BadProjectName;
    if (goal.len > pure.max_goal_bytes) return error.GoalTooLong;
    if (byName(self, name) != null) return error.ProjectNameIsTaken;
    const now = store.get(task_wiring.disk(self));
    if (now.items.len >= pure.max_entries) return error.TooManyProjects;
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (folders) |folder| if (now.items.len > 0) for (now.items) |*other| if (!other.archived) for (other.folders) |held| if (std.mem.eql(u8, held, folder)) return error.FolderIsInAnotherProject;
    var old: std.ArrayList(struct { task_chief.Note, []const u8 }) = .empty;
    for (folders) |folder| if (std.fs.path.isAbsolute(folder)) {
        const kept = task_chief.notes(self, a, folder);
        if (kept.instructions.len > 0) try old.append(a, .{ .instructions, kept.instructions });
        if (kept.memory.len > 0) try old.append(a, .{ .memory, kept.memory });
    };
    const id = now.next_id;
    var next: std.ArrayList(pure.Entry) = .empty;
    try next.appendSlice(a, now.items);
    try next.append(a, .{ .id = id, .name = name, .goal = goal, .folders = folders });
    try put(self, id + 1, next.items);
    task_chief.projectChanged(id, &.{});
    for ([_]task_chief.Note{ .instructions, .memory }) |note| {
        var text: std.ArrayList(u8) = .empty;
        for (old.items) |one| if (one[0] == note) try text.print(a, "{s}{s}", .{ if (text.items.len > 0) "\n\n" else "", std.mem.trim(u8, one[1], "\n") });
        if (text.items.len > 0) try task_chief.writeNote(self, a, try dir(self, a, id), note, text.items);
    }
    return id;
}
pub const Edit = struct { name: ?[]const u8 = null, goal: ?[]const u8 = null, folders: ?[]const []const u8 = null, muted: ?bool = null, archived: ?bool = null };
pub fn edit(self: *AppSession, id: u32, to: Edit) !void {
    const now = store.get(task_wiring.disk(self));
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const next = try a.dupe(pure.Entry, now.items);
    const e = for (next) |*one| {
        if (one.id == id) break one;
    } else return error.NoSuchProject;
    var was: []const u8 = "";
    if (to.name) |name| {
        if (!pure.validName(name)) return error.BadProjectName;
        if (byName(self, name)) |other| if (other.id != id) return error.ProjectNameIsTaken;
        was = try a.dupe(u8, e.name);
        e.name = name;
    }
    if (to.goal) |goal| {
        if (goal.len > pure.max_goal_bytes) return error.GoalTooLong;
        e.goal = goal;
    }
    if (to.folders) |folders| {
        for (folders) |folder| for (next) |*other| if (other.id != id and !other.archived) for (other.folders) |held| if (std.mem.eql(u8, held, folder)) return error.FolderIsInAnotherProject;
        e.folders = folders;
    }
    if (to.muted) |on| e.muted = on;
    if (to.archived) |on| {
        e.archived = on;
        // 되살리는 사이 다른 프로젝트에 넣은 폴더는 거기 둔다 — 폴더 하나는 한 프로젝트에만 든다.
        if (!on) {
            var kept: std.ArrayList([]const u8) = .empty;
            folder: for (e.folders) |folder| {
                for (next) |*other| if (other.id != id and !other.archived) for (other.folders) |held| if (std.mem.eql(u8, held, folder)) continue :folder;
                try kept.append(a, folder);
            }
            e.folders = kept.items;
        }
        // 총괄도 함께 닫는다(다음 tick 에). 대화는 「이전 대화」에 있다.
        if (on) if (task_chief.find(id)) |lead| {
            lead.term.task.wrap = .close;
            lead.term.task.wrap_lead = 0;
        };
    }
    // `put` 이 앞의 글을 놓으므로 새 이름도 여기 옮겨 둔다.
    const name = try a.dupe(u8, e.name);
    // 저장하면 앞의 캐시가 사라진다. 빠진 폴더에도 이전 지침을 지우라고 알려야 한다.
    const before = get(self, id).?;
    const changed = !std.mem.eql(u8, before.name, e.name) or !std.mem.eql(u8, before.goal, e.goal) or
        before.archived != e.archived or !sameFolders(before.folders, e.folders);
    var old: std.ArrayList([]const u8) = .empty;
    if (changed) for (before.folders) |folder| try old.append(a, try a.dupe(u8, folder));
    try put(self, now.next_id, next);
    if (changed) task_chief.projectChanged(id, old.items);
    if (was.len > 0 and !std.mem.eql(u8, was, name)) try task_wiring.schedules.renameProject(task_wiring.scheduleEnv(self), was, name);
}
fn sameFolders(x: []const []const u8, y: []const []const u8) bool {
    if (x.len != y.len) return false;
    for (x, y) |left, right| if (!std.mem.eql(u8, left, right)) return false;
    return true;
}
/// 폴더를 넣거나(없으면) 뺀다(있으면).
pub fn toggleFolder(self: *AppSession, id: u32, folder: []const u8) !void {
    const e = get(self, id) orelse return error.NoSuchProject;
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var next: std.ArrayList([]const u8) = .empty;
    var had = false;
    for (e.folders) |held| if (std.mem.eql(u8, held, folder)) {
        had = true;
    } else try next.append(a, held);
    if (!had) try next.append(a, folder);
    try edit(self, id, .{ .folders = next.items });
}
/// 파일을 이 프로젝트에 복사해 둔다. 같은 이름이 있으면 새 것으로 바꾼다 — 원본은 사용자의 자리에 있다.
pub fn addFile(self: *AppSession, a: std.mem.Allocator, id: u32, path: []const u8) !void {
    if (get(self, id) == null) return error.NoSuchProject;
    if (!std.fs.path.isAbsolute(path)) return error.GiveTheFullPath;
    if (task_launch.kindOf(self, path) != .file) return error.NoSuchFile;
    const name = std.fs.path.basename(path);
    if (name[0] == '.') return error.HiddenFilesAreNotAdded;
    const text = task_launch.readFile(self, a, path, max_file_bytes) orelse return error.FileTooLargeOrUnreadable;
    const at = try filesDir(self, a, id);
    try std.Io.Dir.cwd().createDirPath(self.io, at);
    try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ at, name }), .data = text });
    task_chief.projectChanged(id, &.{});
    self.metal_dirty = true;
}
pub fn removeFile(self: *AppSession, a: std.mem.Allocator, id: u32, name: []const u8) !void {
    if (name.len == 0 or name[0] == '.' or std.mem.indexOfScalar(u8, name, '/') != null) return error.NoSuchFile;
    std.Io.Dir.cwd().deleteFile(self.io, try std.fmt.allocPrint(a, "{s}/{s}", .{ try filesDir(self, a, id), name })) catch return error.NoSuchFile;
    task_chief.projectChanged(id, &.{});
    self.metal_dirty = true;
}

/// 지금 작업이 선 폴더들(만든 프로젝트에 든 것도) — 넣고 뺄 것을 고르는 목록이 쓴다. 이 컴퓨터의 것은 경로, SSH 의 것은 `ssh:<접속 지문>:<절대 경로>`다.
pub fn openFolders(a: std.mem.Allocator) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    next: for (try task_chief.members(null, a)) |member| {
        const folder = try folderOfTerm(a, member) orelse continue;
        for (out.items) |known| if (std.mem.eql(u8, known, folder)) continue :next;
        try out.append(a, folder);
    }
    return out.items;
}
pub fn folderOfTerm(a: std.mem.Allocator, member: task_chief.Found) !?[]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (task_chief.localFolder(member.owner, member.term, &buf)) |folder| return try a.dupe(u8, folder);
    const cwd = @import("git.zig").termCwdForDisplay(member.owner, member.term, &buf) orelse return null;
    return try remoteFolder(a, @import("git.zig").termRemoteDest(member.term), cwd);
}

/// 총괄의 도구(`tasks.project`) — 이름이 없으면 새로 만들고, 있으면 적은 것만 고친다. 고친 프로젝트의 번호를 돌려준다.
pub fn apply(self: *AppSession, a: std.mem.Allocator, own: u32, p: std.json.ObjectMap) !u32 {
    const text = struct {
        fn f(map: std.json.ObjectMap, name: []const u8) ?[]const u8 {
            return if (map.get(name)) |v| std.mem.trim(u8, v.string, " \t\r\n") else null;
        }
    }.f;
    const folders: ?[]const []const u8 = if (text(p, "folders")) |list| try readFolders(self, a, list) else null;
    const id = if (text(p, "project")) |name| (byName(self, name) orelse return error.NoSuchProject).id else if (own > 0 and text(p, "name") == null) own else {
        return create(self, text(p, "name") orelse return error.GiveAName, text(p, "goal") orelse "", folders orelse &.{});
    };
    try edit(self, id, .{
        .name = text(p, "name"),
        .goal = text(p, "goal"),
        .folders = folders,
        .muted = if (p.get("notifications")) |v| !v.bool else null,
        .archived = if (p.get("archived")) |v| v.bool else null,
    });
    if (text(p, "add_file")) |path| try addFile(self, a, id, path);
    if (text(p, "remove_file")) |name| try removeFile(self, a, id, name);
    return id;
}
/// 줄이나 쉼표로 나눈 폴더들: 절대 경로이거나, 지금 작업이 선 폴더의 이름.
fn readFolders(self: *AppSession, a: std.mem.Allocator, list: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, list, ",\n");
    next: while (it.next()) |raw| {
        const word = std.mem.trimEnd(u8, std.mem.trim(u8, raw, " \t\r"), "/");
        if (word.len == 0) continue;
        const folder = try findFolder(self, a, word) orelse return error.NoSuchFolder;
        for (out.items) |had| if (std.mem.eql(u8, had, folder)) continue :next;
        try out.append(a, folder);
    }
    return out.items;
}
/// 절대 경로이거나, 지금 작업이 서 있거나 어느 프로젝트에 든 폴더의 이름.
fn findFolder(self: *AppSession, a: std.mem.Allocator, word: []const u8) !?[]const u8 {
    if (std.fs.path.isAbsolute(word)) {
        if (task_launch.kindOf(self, word) != .directory) return null;
        return task_list.mainRepo(self, word, try a.create([std.fs.max_path_bytes]u8)) orelse word;
    }
    var match: ?[]const u8 = null;
    for (try openFolders(a)) |one| try matchFolder(&match, one, word);
    for (items(self)) |*e| for (e.folders) |one| try matchFolder(&match, one, word);
    return match;
}

fn matchFolder(match: *?[]const u8, one: []const u8, word: []const u8) !void {
    if (!std.mem.eql(u8, pure.folderName(one), word) and !std.mem.eql(u8, one, word)) return;
    if (match.*) |prev| if (!std.mem.eql(u8, prev, one)) return error.SayWhichFolderOfTheProject;
    match.* = one;
}

pub fn clearForTest() void {
    store.deinit();
}
