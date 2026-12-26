//! 예약해 둔 일을 때가 되면 총괄에게 말하고, 파일(`<maru 설정 폴더>/schedules.json`)로 남긴다. 때를 세는 규칙은 `maru.session.task_schedule` 에 있다.
//! 계약: docs/task-chief.md.
const std = @import("std");
const builtin = @import("builtin");
const maru = @import("maru");
const root = @import("../app_session.zig");
const scm_dock = @import("scm_dock.zig");
const task_chief = @import("task_chief.zig");
const task_launch = @import("task_launch.zig");
const task_list = @import("task_list.zig");
const pure = maru.session.task_schedule;
const i18n = maru.i18n;
const AppSession = root.AppSession;

/// 창보다 오래 살고 모든 창이 함께 본다(메인 스레드에서만 만진다).
const gpa = std.heap.smp_allocator;
var arena: ?std.heap.ArenaAllocator = null;
var file: pure.File = .{};
var checked_ms: u64 = 0;
const every_ms = 5000;

fn path(self: *AppSession, a: std.mem.Allocator) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}/schedules.json", .{std.fs.path.dirname(self.configPath()) orelse return error.NoConfigFolder});
}
/// 처음 한 번 읽는다. 못 읽는 파일은 없는 것으로 보고, 덮어쓰기 전에 옆에 남긴다.
fn load(self: *AppSession) void {
    if (arena != null) return;
    arena = .init(gpa);
    const a = arena.?.allocator();
    const at = path(self, a) catch return;
    const text = task_launch.readFile(self, a, at, 1024 * 1024) orelse return;
    file = pure.read(a, text) catch {
        std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = std.fmt.allocPrint(a, "{s}.broken", .{at}) catch return, .data = text }) catch {};
        return;
    };
}
pub fn items(self: *AppSession) []const pure.Entry {
    load(self);
    return file.items;
}
/// 목록을 통째로 바꾸고 파일에 적는다. 새 글은 새 아레나에 옮겨 담는다.
fn replace(self: *AppSession, next_id: u64, wanted: []const pure.Entry) !void {
    var fresh: std.heap.ArenaAllocator = .init(gpa);
    errdefer fresh.deinit();
    const a = fresh.allocator();
    const text = try pure.write(a, .{ .next_id = next_id, .items = wanted });
    const copy = try pure.read(a, text);
    const at = try path(self, a);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(self.io, std.fs.path.dirname(at).?);
    const part = try std.fmt.allocPrint(a, "{s}.new", .{at});
    try cwd.writeFile(self.io, .{ .sub_path = part, .data = text });
    try cwd.rename(part, cwd, at, self.io);
    if (arena) |*old| old.deinit();
    arena = fresh;
    file = copy;
    for (root.liveWindows()) |window| window.metal_dirty = true;
}

pub fn offset(unix_s: i64) i64 {
    return scm_dock.utcOffsetAt(unix_s);
}

/// 창의 tick 이 부른다. 앱에서 한 창만 본다.
pub fn pump(self: *AppSession) void {
    const windows = root.liveWindows();
    if (windows.len == 0 or windows[0] != self) return;
    const now = root.monotonicMs();
    if (checked_ms != 0 and now -| checked_ms < every_ms) return;
    checked_ms = now;
    check(self, task_list.wallMs(self)) catch {};
}
/// 차례가 된 것을 한다. 먼저 했다고 적는다 — 깨우다 실패해도 5 초마다 되풀이하지 않게.
pub fn check(self: *AppSession, now: i64) !void {
    load(self);
    if (file.items.len == 0) return;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var kept: std.ArrayList(pure.Entry) = .empty;
    var due: std.ArrayList(pure.Entry) = .empty;
    var changed = false;
    for (file.items) |item| {
        var entry = item;
        const turn = pure.turn(&entry, offset, now);
        if (turn != .wait) {
            changed = true;
            entry.last_ms = now;
            if (turn == .run) try due.append(a, try dupe(a, entry));
            if (entry.date.len > 0) continue; // 한 번만 할 것은 했으면 없앤다
        }
        try kept.append(a, entry);
    }
    if (!changed) return;
    try replace(self, file.next_id, kept.items);
    for (due.items) |*entry| tell(self, a, entry) catch self.showNoticeFmt(.schedule_failed, &.{.{ .s = entry.title }});
}
fn dupe(a: std.mem.Allocator, e: pure.Entry) !pure.Entry {
    var out = e;
    out.title = try a.dupe(u8, e.title);
    out.note = try a.dupe(u8, e.note);
    out.project = try a.dupe(u8, e.project);
    out.time = try a.dupe(u8, e.time);
    out.date = try a.dupe(u8, e.date);
    return out;
}
/// 총괄을 깨워 할 일을 말한다. 없거나 꺼져 있으면 보던 화면은 그대로 두고 띄운다.
fn tell(self: *AppSession, a: std.mem.Allocator, e: *const pure.Entry) !void {
    var text: std.ArrayList(u8) = .empty;
    try text.print(a, "{s}{s}\n- 「{s}」", .{ maru.session.task_chief.schedule_tag, i18n.t(.schedule_due), e.title });
    if (e.project.len > 0) try text.print(a, " · {s}", .{e.project});
    try text.print(a, "\n- {s}: {s}", .{ i18n.t(.chief_follow_note), e.note });
    try task_chief.wakeQuietly(self, text.items);
}

fn find(id: u64) ?usize {
    for (file.items, 0..) |item, i| if (item.id == id) return i;
    return null;
}
pub const Change = union(enum) { remove, toggle, run };
/// 카드의 단추.
pub fn act(self: *AppSession, id: u64, change: Change) void {
    apply(self, id, change) catch self.showNoticeKey(.schedule_not_saved);
}
fn apply(self: *AppSession, id: u64, change: Change) !void {
    load(self);
    const at = find(id) orelse return;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    if (change == .run) {
        const entry = try dupe(a, file.items[at]);
        return tell(self, a, &entry);
    }
    var next: std.ArrayList(pure.Entry) = .empty;
    try next.appendSlice(a, file.items);
    switch (change) {
        .remove => _ = next.orderedRemove(at),
        .toggle => {
            next.items[at].on = !next.items[at].on;
            next.items[at].last_ms = task_list.wallMs(self); // 꺼 둔 사이의 것을 켜자마자 하지 않는다
        },
        .run => unreachable,
    }
    try replace(self, file.next_id, next.items);
}

// ── 총괄의 도구 ──

/// `tasks.schedule`: `id` 가 있으면 그것을 고치고(적은 것만), 없으면 새로 만든다.
pub fn set(self: *AppSession, a: std.mem.Allocator, p: std.json.ObjectMap) !u64 {
    load(self);
    const text = struct {
        fn f(map: std.json.ObjectMap, name: []const u8) ?[]const u8 {
            return if (map.get(name)) |v| std.mem.trim(u8, v.string, " \t\r\n") else null;
        }
    }.f;
    const at: ?usize = if (p.get("id")) |v| find(@import("../control_automation.zig").integer(v)) orelse return error.NoSuchSchedule else null;
    if (at == null and file.items.len >= pure.max_entries) return error.TooManySchedules;
    var e: pure.Entry = if (at) |i| file.items[i] else .{ .id = file.next_id, .title = "", .note = "" };
    if (text(p, "title")) |v| e.title = v;
    if (text(p, "note")) |v| e.note = v;
    if (text(p, "project")) |v| e.project = v;
    if (p.get("on")) |v| e.on = v.bool;
    const timing = p.get("time") != null or p.get("days") != null or p.get("date") != null or p.get("every_minutes") != null;
    if (p.get("every_minutes")) |v| {
        if (p.get("time") != null or p.get("date") != null or p.get("days") != null) return error.GiveEitherATimeOrEveryMinutes;
        e.every_minutes = @intCast(@import("../control_automation.zig").integer(v));
        e.time, e.date, e.days = .{ "", "", 0 };
    } else if (timing) {
        e.every_minutes = 0;
        if (text(p, "time")) |v| e.time = v;
        if (text(p, "days")) |v| {
            e.days = pure.parseDays(v) orelse return error.UnknownDays;
            e.date = "";
        }
        if (text(p, "date")) |v| {
            e.date = v;
            e.days = 0;
        }
    }
    if (e.title.len == 0 or e.note.len == 0) return error.TitleAndNoteAreRequired;
    if (!e.valid()) return error.TimeMustBeHHMMAndDateYYYYMMDD;
    const now = task_list.wallMs(self);
    if (at == null or timing or p.get("on") != null) e.last_ms = now;
    if (e.on and pure.next(&e, offset, now) == null) return error.ThatTimeHasPassed;
    var next: std.ArrayList(pure.Entry) = .empty;
    try next.appendSlice(a, file.items);
    if (at) |i| next.items[i] = e else try next.append(a, e);
    const id = e.id;
    try replace(self, if (at == null) file.next_id + 1 else file.next_id, next.items);
    return id;
}
pub fn remove(self: *AppSession, id: u64) !void {
    load(self);
    if (find(id) == null) return error.NoSuchSchedule;
    return apply(self, id, .remove);
}

// ── 글 ──

/// 「매주 월·금 17:00」 · 「날마다 09:00」 · 「12월 31일 09:00 한 번」 · 「30분마다」.
pub fn when(a: std.mem.Allocator, e: *const pure.Entry) ![]const u8 {
    if (e.every_minutes > 0) return i18n.format(try a.alloc(u8, 64), i18n.t(.schedule_every), &.{.{ .d = e.every_minutes }});
    if (e.date.len > 0) return i18n.format(try a.alloc(u8, 96), i18n.t(.schedule_once), &.{ .{ .s = e.date }, .{ .s = e.time } });
    if (e.days == 0) return i18n.format(try a.alloc(u8, 64), i18n.t(.schedule_daily), &.{.{ .s = e.time }});
    var days: std.ArrayList(u8) = .empty;
    for (weekdays, 0..) |name, i| if (e.days & (@as(u8, 1) << @intCast(i)) != 0) {
        if (days.items.len > 0) try days.appendSlice(a, " · ");
        try days.appendSlice(a, i18n.t(name));
    };
    return i18n.format(try a.alloc(u8, 160), i18n.t(.schedule_weekly), &.{ .{ .s = days.items }, .{ .s = e.time } });
}
const weekdays = [_]i18n.Key{ .weekday_sun, .weekday_mon, .weekday_tue, .weekday_wed, .weekday_thu, .weekday_fri, .weekday_sat };
/// 「다음 1/2 17:00」(꺼져 있으면 「꺼 둠」).
pub fn nextText(self: *AppSession, a: std.mem.Allocator, e: *const pure.Entry) ![]const u8 {
    const at = pure.next(e, offset, task_list.wallMs(self)) orelse return i18n.t(.schedule_off);
    const l = pure.localOf(at, offset);
    const text = try std.fmt.allocPrint(a, "{d}/{d} {d:0>2}:{d:0>2}", .{ @as(u64, @intCast(l.month)), @as(u64, @intCast(l.day)), @as(u64, @intCast(l.hour)), @as(u64, @intCast(l.minute)) });
    return i18n.format(try a.alloc(u8, 64), i18n.t(.schedule_next), &.{.{ .s = text }});
}

pub fn clearForTest() void {
    comptime std.debug.assert(builtin.is_test);
    if (arena) |*old| old.deinit();
    arena = null;
    file = .{};
    checked_ms = 0;
}
