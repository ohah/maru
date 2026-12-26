//! 예약해 둔 일을 때가 되면 총괄에게 말하고, 파일(`<maru 설정 폴더>/schedules.json`)로 남긴다. 때를 세는 규칙은 `maru.session.task_schedule` 에 있다.
//! 계약: docs/task-chief.md.
const std = @import("std");
const builtin = @import("builtin");
const maru = @import("maru");
const root = @import("../app_session.zig");
const scm_dock = @import("scm_dock.zig");
const task_chief = @import("task_chief.zig");
const task_list = @import("task_list.zig");
const pure = maru.session.task_schedule;
const i18n = maru.i18n;
const AppSession = root.AppSession;

const gpa = std.heap.smp_allocator;
const store = @import("json_store.zig").Store(pure, "schedules.json");
var checked_ms: u64 = 0;
const every_ms = 5000;

pub fn items(self: *AppSession) []const pure.Entry {
    return store.get(self).items;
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
    const file = store.get(self);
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
    try store.put(self, .{ .next_id = file.next_id, .items = kept.items });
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
    try task_chief.wakeQuietly(self, e.project, text.items);
}

fn find(self: *AppSession, id: u64) ?usize {
    for (items(self), 0..) |item, i| if (item.id == id) return i;
    return null;
}
pub const Change = union(enum) { remove, toggle, run };
/// 카드의 단추.
pub fn act(self: *AppSession, id: u64, change: Change) void {
    apply(self, id, change) catch self.showNoticeKey(.schedule_not_saved);
}
fn apply(self: *AppSession, id: u64, change: Change) !void {
    const file = store.get(self);
    const at = find(self, id) orelse return;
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
    try store.put(self, .{ .next_id = file.next_id, .items = next.items });
}

/// 프로젝트의 이름이 바뀌었다 — 그 이름으로 해 둔 예약도 따라간다.
pub fn renameProject(self: *AppSession, old: []const u8, new: []const u8) !void {
    const file = store.get(self);
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const next = try scratch.allocator().dupe(pure.Entry, file.items);
    var changed = false;
    for (next) |*e| if (std.mem.eql(u8, e.project, old)) {
        e.project = new;
        changed = true;
    };
    if (changed) try store.put(self, .{ .next_id = file.next_id, .items = next });
}

// ── 총괄의 도구 ──

/// `tasks.schedule`: `id` 가 있으면 그것을 고치고(적은 것만), 없으면 새로 만든다. `own` 은 부른 총괄이 맡은 프로젝트 — 때가 되면 그 총괄이 깨어난다.
pub fn set(self: *AppSession, a: std.mem.Allocator, p: std.json.ObjectMap, own: ?[]const u8) !u64 {
    const file = store.get(self);
    const text = struct {
        fn f(map: std.json.ObjectMap, name: []const u8) ?[]const u8 {
            return if (map.get(name)) |v| std.mem.trim(u8, v.string, " \t\r\n") else null;
        }
    }.f;
    const at: ?usize = if (p.get("id")) |v| find(self, @import("../control_automation.zig").integer(v)) orelse return error.NoSuchSchedule else null;
    if (at == null and file.items.len >= pure.max_entries) return error.TooManySchedules;
    var e: pure.Entry = if (at) |i| file.items[i] else .{ .id = file.next_id, .title = "", .note = "" };
    if (text(p, "title")) |v| e.title = v;
    if (text(p, "note")) |v| e.note = v;
    if (own orelse text(p, "project")) |v| e.project = v;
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
    try store.put(self, .{ .next_id = if (at == null) file.next_id + 1 else file.next_id, .items = next.items });
    return id;
}
pub fn remove(self: *AppSession, id: u64) !void {
    if (find(self, id) == null) return error.NoSuchSchedule;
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
    store.clearForTest();
    checked_ms = 0;
}
