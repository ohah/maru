//! 사용자가 만든 프로젝트(순수) — 이름과 목표, 폴더 여럿. 만들지 않은 폴더는 저마다 제 이름의 묶음이고, 여기 든 폴더의 작업들은 이 이름으로 묶인다.
//! 저장하고 화면과 잇는 일은 `platform/macos/app_session/task_project.zig` 가 한다. 계약: docs/task-chief.md.
const std = @import("std");
const testing = std.testing;

pub const Entry = struct {
    /// 총괄의 표식과 파일 자리가 이 번호를 쓴다 — 이름을 바꿔도 그대로다. 0 은 쓰지 않는다(모든 작업을 보는 총괄이다).
    id: u32,
    name: []const u8,
    goal: []const u8 = "",
    /// 이 컴퓨터의 폴더는 절대 경로(저장소면 주 저장소), SSH 는 `ssh:<접속 지문>:<절대 경로>`다. 이전의 `ssh:<폴더 이름>`도 읽는다.
    folders: []const []const u8 = &.{},
    muted: bool = false,
    archived: bool = false,
};
pub const remote_prefix = "ssh:";
pub const max_entries = 64;
pub const max_name_bytes = 60;
pub const max_goal_bytes = 4000;

/// 그 폴더가 이 프로젝트의 것인가. `remote` 면 이전 형식만 폴더 이름으로 찾는다. 새 형식은 접속을 아는 호출자가 먼저 판정한다.
pub fn holds(e: *const Entry, base: []const u8, remote: bool) bool {
    for (e.folders) |folder| {
        if (remote != std.mem.startsWith(u8, folder, remote_prefix)) continue;
        if (std.mem.eql(u8, if (remote) folder[remote_prefix.len..] else folder, if (remote) std.fs.path.basename(base) else base)) return true;
    }
    return false;
}
pub fn of(items: []const Entry, base: []const u8, remote: bool) ?*const Entry {
    for (items) |*e| if (!e.archived and holds(e, base, remote)) return e;
    return null;
}
pub fn byName(items: []const Entry, name: []const u8) ?*const Entry {
    for (items) |*e| if (std.mem.eql(u8, e.name, name)) return e;
    return null;
}
pub fn byId(items: []const Entry, id: u32) ?*const Entry {
    for (items) |*e| if (e.id == id) return e;
    return null;
}
/// 폴더를 보이는 이름으로.
pub fn folderName(folder: []const u8) []const u8 {
    return std.fs.path.basename(if (std.mem.startsWith(u8, folder, remote_prefix)) folder[remote_prefix.len..] else folder);
}

/// 만들기 창의 글: 첫 줄이 이름, 나머지가 목표다. 이름이 없으면 null.
pub fn split(text: []const u8) ?struct { name: []const u8, goal: []const u8 } {
    const all = std.mem.trim(u8, text, " \t\r\n");
    const end = std.mem.indexOfScalar(u8, all, '\n') orelse all.len;
    const name = std.mem.trim(u8, all[0..end], " \t\r");
    if (!validName(name)) return null;
    return .{ .name = name, .goal = std.mem.trim(u8, all[end..], " \t\r\n") };
}
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_bytes or !std.unicode.utf8ValidateSlice(name)) return false;
    for (name) |c| if (c < ' ' or c == 0x7f) return false;
    return true;
}

pub const File = struct { next_id: u32 = 1, items: []const Entry = &.{} };
pub fn read(a: std.mem.Allocator, text: []const u8) !File {
    var file = try std.json.parseFromSliceLeaky(File, a, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    var kept: std.ArrayList(Entry) = .empty;
    for (file.items) |item| {
        file.next_id = @max(file.next_id, item.id +| 1);
        // 손으로 고치다 틀린 것은 버린다. 같은 번호나 이름이 둘이면 앞의 것이다.
        if (item.id == 0 or !validName(item.name) or byId(kept.items, item.id) != null or byName(kept.items, item.name) != null or kept.items.len == max_entries) continue;
        try kept.append(a, item);
    }
    file.items = kept.items;
    return file;
}
pub fn write(a: std.mem.Allocator, file: File) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, file, .{ .whitespace = .indent_2 });
}

/// 총괄과 작업에게 주는 이 프로젝트의 소개(없으면 빈 글). `files_dir` 은 사용자가 넣어 둔 파일이 있는 폴더다.
pub fn about(a: std.mem.Allocator, e: *const Entry, files_dir: []const u8, files: []const []const u8, lead: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "## The user's project: {s}\n", .{e.name});
    if (e.goal.len > 0) try out.print(a, "Goal: {s}\n", .{e.goal});
    if (lead) {
        try out.appendSlice(a, "You lead only this project. Its folders (tasks_new takes one of them as project):\n");
        for (e.folders) |folder| try out.print(a, "- {s}{s}\n", .{ if (std.mem.startsWith(u8, folder, remote_prefix)) folder[remote_prefix.len..] else folder, if (std.mem.startsWith(u8, folder, remote_prefix)) " (on another computer)" else "" });
        if (e.folders.len == 0) try out.appendSlice(a, "- none yet; add some with tasks_project\n");
    }
    if (files.len > 0) {
        try out.print(a, "Files the user added to the project, in {s} (read them when they matter):\n", .{files_dir});
        for (files) |name| try out.print(a, "- {s}\n", .{name});
    }
    return out.items;
}

test "task project: 폴더로 제 프로젝트를 찾고, 글에서 이름과 목표를 가르고, 파일로 남는다" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const items = [_]Entry{
        .{ .id = 1, .name = "회사 일", .goal = "출시", .folders = &.{ "/w/api", "/w/web", "ssh:infra" } },
        .{ .id = 2, .name = "지난 일", .folders = &.{"/w/old"}, .archived = true },
    };
    try testing.expectEqual(@as(u32, 1), of(&items, "/w/web", false).?.id);
    try testing.expectEqual(@as(u32, 1), of(&items, "/srv/infra", true).?.id);
    for ([_][]const u8{ "/w/old", "/w/webs", "/x/api", "ssh:infra", "/srv/infra" }) |other| try testing.expect(of(&items, other, false) == null);
    try testing.expect(of(&items, "/w/api", true) == null); // 이 컴퓨터의 것이 다른 컴퓨터의 같은 이름과 섞이지 않는다

    const text = split("  회사 일 \n\n출시까지\n챙기기\n").?;
    try testing.expectEqualStrings("회사 일", text.name);
    try testing.expectEqualStrings("출시까지\n챙기기", text.goal);
    for ([_][]const u8{ " \n", "가가가가가가가가가가가가가가가가가가가가가", "a\x07b" }) |bad| try testing.expect(split(bad) == null);

    const back = try read(a, try write(a, .{ .next_id = 3, .items = &items }));
    try testing.expectEqualDeep(@as([]const Entry, &items), back.items);
    const edited = try read(a, "{\"items\":[{\"id\":0,\"name\":\"x\"},{\"id\":4,\"name\":\"a\"},{\"id\":4,\"name\":\"b\"},{\"id\":5,\"name\":\"a\"},{\"id\":6,\"name\":\"\"}]}");
    try testing.expect(edited.items.len == 1 and edited.next_id == 7);

    const lead = try about(a, &items[0], "/c/files", &.{"plan.md"}, true);
    for ([_][]const u8{ "회사 일", "Goal: 출시", "- /w/api\n", "- infra (on another computer)", "in /c/files", "- plan.md" }) |part| try testing.expect(std.mem.indexOf(u8, lead, part) != null);
    try testing.expect(std.mem.indexOf(u8, try about(a, &items[0], "/c/files", &.{}, false), "/w/api") == null);
}
