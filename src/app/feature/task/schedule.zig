//! 예약해 둔 일을 때가 되면 총괄에게 말하고, 파일(`<maru 설정 폴더>/schedules.json`)로 남긴다. 때를 세는 규칙은 `session/task_schedule.zig` 에 있다.
//! 계약: docs/task-chief.md.
const std = @import("std");
const i18n = @import("../../../i18n.zig");
const pure = @import("../../../session/task_schedule.zig");
const schedule_tag = @import("../../../session/task_chief.zig").schedule_tag;
const json_store = @import("json_store.zig");
const Notices = @import("../../port/notices.zig").Notices;
const Windows = @import("../../port/windows.zig").Windows;

const Store = json_store.Store(pure, "schedules.json");
const every_ms = 5000;

/// 부르는 순간의 바깥. 조립 코드가 부를 때마다 만들고, 기능은 갖고 있지 않는다.
pub const Env = struct {
    disk: json_store.Disk,
    /// 지금(1970 부터의 ms)과 이 컴퓨터의 시간대.
    now_ms: i64,
    offset: pure.Offset,
    windows: Windows,
    notices: Notices,
    lead: Lead,
};

/// 총괄을 깨워 할 일을 말한다. 총괄이 이 폴더로 오면 직접 부르고 이 자리는 없앤다.
pub const Lead = struct {
    ctx: *anyopaque,
    wake: *const fn (ctx: *anyopaque, project: []const u8, text: []const u8) anyerror!void,
};

pub const Change = enum { remove, toggle, run };

/// 새로 만들거나 고칠 내용. null 은 「적지 않음」이다.
pub const Draft = struct {
    /// 있으면 그것을 고친다.
    id: ?u64 = null,
    title: ?[]const u8 = null,
    note: ?[]const u8 = null,
    project: ?[]const u8 = null,
    on: ?bool = null,
    time: ?[]const u8 = null,
    days: ?[]const u8 = null,
    date: ?[]const u8 = null,
    every_minutes: ?u32 = null,
};

/// 앱에 하나다. 메인 스레드에서만 만진다.
pub const Schedules = struct {
    store: Store,
    /// 마지막으로 때를 본 순간(단조 시계 ms).
    checked_ms: u64 = 0,

    pub fn init(gpa: std.mem.Allocator) Schedules {
        return .{ .store = .init(gpa) };
    }
    pub fn deinit(self: *Schedules) void {
        self.store.deinit();
        self.checked_ms = 0;
    }

    /// 빌린 값이다 — 다음에 바꿀 때까지만 쓴다.
    pub fn items(self: *Schedules, disk: json_store.Disk) []const pure.Entry {
        return self.store.get(disk).items;
    }

    /// 앱의 tick 이 부른다. `tick_ms` 는 단조 시계다.
    pub fn pump(self: *Schedules, env: Env, tick_ms: u64) void {
        if (self.checked_ms != 0 and tick_ms -| self.checked_ms < every_ms) return;
        self.checked_ms = tick_ms;
        self.check(env) catch {};
    }
    /// 차례가 된 것을 한다. 먼저 했다고 적는다 — 깨우다 실패해도 5 초마다 되풀이하지 않게.
    pub fn check(self: *Schedules, env: Env) !void {
        const file = self.store.get(env.disk);
        if (file.items.len == 0) return;
        var scratch: std.heap.ArenaAllocator = .init(self.store.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        var kept: std.ArrayList(pure.Entry) = .empty;
        var due: std.ArrayList(pure.Entry) = .empty;
        var changed = false;
        for (file.items) |item| {
            var entry = item;
            const turn = pure.turn(&entry, env.offset, env.now_ms);
            if (turn != .wait) {
                changed = true;
                entry.last_ms = env.now_ms;
                if (turn == .run) try due.append(a, try dupe(a, entry));
                if (entry.date.len > 0) continue; // 한 번만 할 것은 했으면 없앤다
            }
            try kept.append(a, entry);
        }
        if (!changed) return;
        try self.put(env, .{ .next_id = file.next_id, .items = kept.items });
        for (due.items) |*entry| tell(env, a, entry) catch env.notices.show(.schedule_failed, &.{.{ .s = entry.title }});
    }

    /// 카드의 단추.
    pub fn act(self: *Schedules, env: Env, id: u64, change: Change) void {
        self.apply(env, id, change) catch env.notices.show(.schedule_not_saved, &.{});
    }
    pub fn remove(self: *Schedules, env: Env, id: u64) !void {
        if (self.find(env.disk, id) == null) return error.NoSuchSchedule;
        return self.apply(env, id, .remove);
    }
    fn apply(self: *Schedules, env: Env, id: u64, change: Change) !void {
        const file = self.store.get(env.disk);
        const at = self.find(env.disk, id) orelse return;
        var scratch: std.heap.ArenaAllocator = .init(self.store.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        var next: std.ArrayList(pure.Entry) = .empty;
        try next.appendSlice(a, file.items);
        switch (change) {
            .run => {
                const entry = try dupe(a, file.items[at]);
                return tell(env, a, &entry);
            },
            .remove => _ = next.orderedRemove(at),
            .toggle => {
                next.items[at].on = !next.items[at].on;
                next.items[at].last_ms = env.now_ms; // 꺼 둔 사이의 것을 켜자마자 하지 않는다
            },
        }
        try self.put(env, .{ .next_id = file.next_id, .items = next.items });
    }

    /// 프로젝트의 이름이 바뀌었다 — 그 이름으로 해 둔 예약도 따라간다.
    pub fn renameProject(self: *Schedules, env: Env, old: []const u8, new: []const u8) !void {
        const file = self.store.get(env.disk);
        var scratch: std.heap.ArenaAllocator = .init(self.store.gpa);
        defer scratch.deinit();
        const next = try scratch.allocator().dupe(pure.Entry, file.items);
        var changed = false;
        for (next) |*e| if (std.mem.eql(u8, e.project, old)) {
            e.project = new;
            changed = true;
        };
        if (changed) try self.put(env, .{ .next_id = file.next_id, .items = next });
    }

    /// `draft.id` 가 있으면 그것을 고치고(적은 것만), 없으면 새로 만든다. 그 번호를 돌려준다.
    pub fn set(self: *Schedules, env: Env, draft: Draft) !u64 {
        const file = self.store.get(env.disk);
        const at: ?usize = if (draft.id) |id| self.find(env.disk, id) orelse return error.NoSuchSchedule else null;
        if (at == null and file.items.len >= pure.max_entries) return error.TooManySchedules;
        var e: pure.Entry = if (at) |i| file.items[i] else .{ .id = file.next_id, .title = "", .note = "" };
        if (draft.title) |v| e.title = v;
        if (draft.note) |v| e.note = v;
        if (draft.project) |v| e.project = v;
        if (draft.on) |v| e.on = v;
        const clock = draft.time != null or draft.days != null or draft.date != null;
        if (draft.every_minutes) |v| {
            if (clock) return error.GiveEitherATimeOrEveryMinutes;
            e.every_minutes = v;
            e.time, e.date, e.days = .{ "", "", 0 };
        } else if (clock) {
            e.every_minutes = 0;
            if (draft.time) |v| e.time = v;
            if (draft.days) |v| {
                e.days = pure.parseDays(v) orelse return error.UnknownDays;
                e.date = "";
            }
            if (draft.date) |v| {
                e.date = v;
                e.days = 0;
            }
        }
        if (e.title.len == 0 or e.note.len == 0) return error.TitleAndNoteAreRequired;
        if (!e.valid()) return error.TimeMustBeHHMMAndDateYYYYMMDD;
        if (at == null or clock or draft.every_minutes != null or draft.on != null) e.last_ms = env.now_ms;
        if (e.on and pure.next(&e, env.offset, env.now_ms) == null) return error.ThatTimeHasPassed;
        var scratch: std.heap.ArenaAllocator = .init(self.store.gpa);
        defer scratch.deinit();
        var next: std.ArrayList(pure.Entry) = .empty;
        try next.appendSlice(scratch.allocator(), file.items);
        if (at) |i| next.items[i] = e else try next.append(scratch.allocator(), e);
        const id = e.id;
        try self.put(env, .{ .next_id = if (at == null) file.next_id + 1 else file.next_id, .items = next.items });
        return id;
    }

    fn find(self: *Schedules, disk: json_store.Disk, id: u64) ?usize {
        for (self.items(disk), 0..) |item, i| if (item.id == id) return i;
        return null;
    }
    fn put(self: *Schedules, env: Env, wanted: pure.File) !void {
        try self.store.put(env.disk, wanted);
        env.windows.redraw();
    }
};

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
fn tell(env: Env, a: std.mem.Allocator, e: *const pure.Entry) !void {
    var text: std.ArrayList(u8) = .empty;
    try text.print(a, "{s}{s}\n- 「{s}」", .{ schedule_tag, i18n.t(.schedule_due), e.title });
    if (e.project.len > 0) try text.print(a, " · {s}", .{e.project});
    try text.print(a, "\n- {s}: {s}", .{ i18n.t(.chief_follow_note), e.note });
    try env.lead.wake(env.lead.ctx, e.project, text.items);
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
pub fn nextText(a: std.mem.Allocator, e: *const pure.Entry, offset: pure.Offset, now_ms: i64) ![]const u8 {
    const at = pure.next(e, offset, now_ms) orelse return i18n.t(.schedule_off);
    const l = pure.localOf(at, offset);
    const text = try std.fmt.allocPrint(a, "{d}/{d} {d:0>2}:{d:0>2}", .{ @as(u64, @intCast(l.month)), @as(u64, @intCast(l.day)), @as(u64, @intCast(l.hour)), @as(u64, @intCast(l.minute)) });
    return i18n.format(try a.alloc(u8, 64), i18n.t(.schedule_next), &.{.{ .s = text }});
}

// ── 시험 ──

const testing = std.testing;

fn seoul(_: i64) i64 {
    return 9 * 3600;
}

/// 앱 대신 서는 바깥. 시킨 일을 적어 둔다.
const Fake = struct {
    arena: std.heap.ArenaAllocator = .init(testing.allocator),
    folder: ?[]const u8,
    now_ms: i64 = start_ms,
    lead_fails: bool = false,
    woken: std.ArrayList(struct { project: []const u8, text: []const u8 }) = .empty,
    shown: std.ArrayList(i18n.Key) = .empty,
    redraws: usize = 0,

    fn deinit(self: *Fake) void {
        self.arena.deinit();
    }
    fn env(self: *Fake) Env {
        return .{
            .disk = .{ .io = testing.io, .settings = .{ .ctx = self, .vtable = &.{ .folder = folderOf } } },
            .now_ms = self.now_ms,
            .offset = seoul,
            .windows = .{ .ctx = self, .vtable = &.{ .redraw = redraw } },
            .notices = .{ .ctx = self, .vtable = &.{ .show = show } },
            .lead = .{ .ctx = self, .wake = wake },
        };
    }
    fn folderOf(ctx: *anyopaque) ?[]const u8 {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        return self.folder;
    }
    fn redraw(ctx: *anyopaque) void {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.redraws += 1;
    }
    fn show(ctx: *anyopaque, key: i18n.Key, _: []const i18n.Arg) void {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.shown.append(self.arena.allocator(), key) catch @panic("OOM");
    }
    fn wake(ctx: *anyopaque, project: []const u8, text: []const u8) anyerror!void {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        if (self.lead_fails) return error.NoLead;
        const a = self.arena.allocator();
        try self.woken.append(a, .{ .project = try a.dupe(u8, project), .text = try a.dupe(u8, text) });
    }
};
/// 2026-12-27(일요일) 00:30, 서울.
const start_ms: i64 = 1798299000_000;

/// 시험이 쓰는 설정 폴더.
const Folder = struct {
    tmp: std.testing.TmpDir,
    buf: [std.fs.max_path_bytes]u8 = undefined,
    len: usize = 0,

    fn open(self: *Folder) ![]const u8 {
        self.tmp = testing.tmpDir(.{});
        self.len = try self.tmp.dir.realPath(testing.io, &self.buf);
        return self.buf[0..self.len];
    }
};

test "task schedule: 만들고 고치고, 때가 되면 한 번 총괄에게 말한다" {
    var folder: Folder = .{ .tmp = undefined };
    var fake: Fake = .{ .folder = try folder.open() };
    defer folder.tmp.cleanup();
    defer fake.deinit();
    var app: Schedules = .init(testing.allocator);
    defer app.deinit();

    const id = try app.set(fake.env(), .{ .title = "주간 정리", .note = "끝난 것을 정리해 줘", .project = "회사 일", .time = "17:00", .days = "fri" });
    try testing.expectEqual(1, fake.redraws);
    const first = pure.next(&app.items(fake.env().disk)[0], seoul, fake.now_ms).?;

    fake.now_ms = first - 1;
    try app.check(fake.env());
    try testing.expectEqual(0, fake.woken.items.len);
    fake.now_ms = first;
    try app.check(fake.env());
    fake.now_ms = first + 60_000;
    try app.check(fake.env());
    try testing.expectEqual(1, fake.woken.items.len);
    try testing.expectEqualStrings("회사 일", fake.woken.items[0].project);
    const said = fake.woken.items[0].text;
    try testing.expect(std.mem.startsWith(u8, said, schedule_tag) and std.mem.endsWith(u8, said, ": 끝난 것을 정리해 줘"));
    try testing.expect(std.mem.indexOf(u8, said, "「주간 정리」 · 회사 일") != null);

    // 적은 것만 바뀐다.
    try testing.expectEqual(id, try app.set(fake.env(), .{ .id = id, .time = "18:00" }));
    const edited = app.items(fake.env().disk)[0];
    try testing.expectEqualStrings("18:00", edited.time);
    try testing.expectEqualStrings("주간 정리", edited.title);
    try testing.expectEqual(@as(u8, 1 << 5), edited.days);

    // 꺼 둔 사이에 지난 것은 켜자마자 하지 않는다.
    app.act(fake.env(), id, .toggle);
    fake.now_ms = first + 7 * std.time.ms_per_day + 2 * std.time.ms_per_hour;
    try app.check(fake.env());
    app.act(fake.env(), id, .toggle);
    try app.check(fake.env());
    try testing.expectEqual(1, fake.woken.items.len);

    // 「지금 하기」는 때를 바꾸지 않는다.
    const before = app.items(fake.env().disk)[0].last_ms;
    fake.now_ms += 1;
    app.act(fake.env(), id, .run);
    try testing.expectEqual(2, fake.woken.items.len);
    try testing.expectEqual(before, app.items(fake.env().disk)[0].last_ms);

    try app.remove(fake.env(), id);
    try testing.expectEqual(0, app.items(fake.env().disk).len);
    try testing.expectError(error.NoSuchSchedule, app.remove(fake.env(), id));
    // 지운 번호는 다시 쓰지 않는다.
    try testing.expectEqual(id + 1, try app.set(fake.env(), .{ .title = "x", .note = "y", .every_minutes = 30 }));
    try testing.expectEqual(0, fake.shown.items.len);
}

test "task schedule: 앱이 꺼진 사이에 지난 것은 하루까지만 늦게라도 한다" {
    for ([_]struct { i64, usize }{ .{ pure.late_ms, 1 }, .{ pure.late_ms + 1, 0 } }) |case| {
        var folder: Folder = .{ .tmp = undefined };
        var fake: Fake = .{ .folder = try folder.open() };
        defer folder.tmp.cleanup();
        defer fake.deinit();
        const due = blk: {
            var closed: Schedules = .init(testing.allocator);
            defer closed.deinit();
            _ = try closed.set(fake.env(), .{ .title = "연말", .note = "합쳐 줘", .time = "09:00", .date = "2026-12-31" });
            break :blk pure.next(&closed.items(fake.env().disk)[0], seoul, fake.now_ms).?;
        };
        // 다시 켠 앱은 파일에서 안다.
        var app: Schedules = .init(testing.allocator);
        defer app.deinit();
        try testing.expectEqual(1, app.items(fake.env().disk).len);
        fake.now_ms = due + case[0];
        try app.check(fake.env());
        try testing.expectEqual(case[1], fake.woken.items.len);
        // 한 번만 할 것은 했든 지나쳤든 없앤다.
        try testing.expectEqual(0, app.items(fake.env().disk).len);
    }
}

test "task schedule: 총괄을 못 깨우면 알리고, 같은 때를 되풀이하지 않는다" {
    var folder: Folder = .{ .tmp = undefined };
    var fake: Fake = .{ .folder = try folder.open(), .lead_fails = true };
    defer folder.tmp.cleanup();
    defer fake.deinit();
    var app: Schedules = .init(testing.allocator);
    defer app.deinit();
    _ = try app.set(fake.env(), .{ .title = "자주", .note = "n", .every_minutes = 30 });
    fake.now_ms += 30 * std.time.ms_per_min;
    try app.check(fake.env());
    try app.check(fake.env());
    try testing.expectEqualSlices(i18n.Key, &.{.schedule_failed}, fake.shown.items);
}

test "task schedule: 저장하지 못하면 알리고, 앞의 것을 지키고, 총괄도 깨우지 않는다" {
    var folder: Folder = .{ .tmp = undefined };
    const good = try folder.open();
    var fake: Fake = .{ .folder = good };
    defer folder.tmp.cleanup();
    defer fake.deinit();
    var app: Schedules = .init(testing.allocator);
    defer app.deinit();
    const id = try app.set(fake.env(), .{ .title = "t", .note = "n", .every_minutes = 30 });
    const redraws = fake.redraws;

    // 폴더 자리에 파일이 있다.
    try folder.tmp.dir.writeFile(testing.io, .{ .sub_path = "blocked", .data = "" });
    const blocked = try std.fs.path.join(fake.arena.allocator(), &.{ good, "blocked" });
    for ([_]?[]const u8{ blocked, null }) |bad| {
        fake.folder = bad;
        app.act(fake.env(), id, .toggle);
        try testing.expect(app.items(fake.env().disk)[0].on);
        fake.now_ms = start_ms + 30 * std.time.ms_per_min;
        try testing.expect(std.meta.isError(app.check(fake.env())));
    }
    try testing.expectEqualSlices(i18n.Key, &.{ .schedule_not_saved, .schedule_not_saved }, fake.shown.items);
    try testing.expectEqual(0, fake.woken.items.len);
    try testing.expectEqual(redraws, fake.redraws);

    fake.folder = good;
    try app.check(fake.env());
    try testing.expectEqual(1, fake.woken.items.len);
}

test "task schedule: 받지 않는 것은 까닭을 말하고 아무것도 바꾸지 않는다" {
    var folder: Folder = .{ .tmp = undefined };
    var fake: Fake = .{ .folder = try folder.open() };
    defer folder.tmp.cleanup();
    defer fake.deinit();
    var app: Schedules = .init(testing.allocator);
    defer app.deinit();
    for ([_]struct { anyerror, Draft }{
        .{ error.TitleAndNoteAreRequired, .{ .time = "17:00" } },
        .{ error.TimeMustBeHHMMAndDateYYYYMMDD, .{ .title = "t", .note = "n" } },
        .{ error.TimeMustBeHHMMAndDateYYYYMMDD, .{ .title = "t", .note = "n", .time = "25:00" } },
        .{ error.UnknownDays, .{ .title = "t", .note = "n", .time = "17:00", .days = "someday" } },
        .{ error.ThatTimeHasPassed, .{ .title = "t", .note = "n", .time = "17:00", .date = "2020-01-01" } },
        .{ error.GiveEitherATimeOrEveryMinutes, .{ .title = "t", .note = "n", .time = "17:00", .every_minutes = 30 } },
        .{ error.NoSuchSchedule, .{ .id = 9, .title = "t" } },
    }) |case| try testing.expectError(case[0], app.set(fake.env(), case[1]));
    try testing.expectEqual(0, fake.redraws);

    for (0..pure.max_entries) |_| _ = try app.set(fake.env(), .{ .title = "t", .note = "n", .every_minutes = 30 });
    try testing.expectError(error.TooManySchedules, app.set(fake.env(), .{ .title = "t", .note = "n", .every_minutes = 30 }));
    // 가득 차도 있는 것은 고친다.
    _ = try app.set(fake.env(), .{ .id = 1, .title = "고침" });
    try testing.expectEqualStrings("고침", app.items(fake.env().disk)[0].title);
}

test "task schedule: 때를 다른 꼴로 바꾸면 앞의 꼴은 남지 않고, 오늘 이미 지난 시각을 곧바로 하지 않는다" {
    var folder: Folder = .{ .tmp = undefined };
    var fake: Fake = .{ .folder = try folder.open() };
    defer folder.tmp.cleanup();
    defer fake.deinit();
    var app: Schedules = .init(testing.allocator);
    defer app.deinit();
    const id = try app.set(fake.env(), .{ .title = "t", .note = "n", .time = "17:00", .days = "fri" });
    for ([_]struct { Draft, pure.Entry }{
        .{ .{ .id = id, .date = "2026-12-31" }, .{ .id = id, .title = "t", .note = "n", .time = "17:00", .date = "2026-12-31" } },
        .{ .{ .id = id, .days = "mon" }, .{ .id = id, .title = "t", .note = "n", .time = "17:00", .days = 1 << 1 } },
        .{ .{ .id = id, .every_minutes = 600 }, .{ .id = id, .title = "t", .note = "n", .every_minutes = 600 } },
        .{ .{ .id = id, .time = "09:00" }, .{ .id = id, .title = "t", .note = "n", .time = "09:00" } },
    }) |case| {
        fake.now_ms += 1;
        _ = try app.set(fake.env(), case[0]);
        var want = case[1];
        want.last_ms = fake.now_ms;
        try testing.expectEqualDeep(want, app.items(fake.env().disk)[0]);
    }
    // 10:30 에 「날마다 10:00」으로 바꾼다 — 오늘 것은 이미 지났다.
    fake.now_ms = start_ms + 10 * std.time.ms_per_hour;
    _ = try app.set(fake.env(), .{ .id = id, .time = "10:00" });
    try app.check(fake.env());
    try testing.expectEqual(0, fake.woken.items.len);
    // 제목만 고치면 때는 그대로 흐른다.
    const before = app.items(fake.env().disk)[0].last_ms;
    fake.now_ms += 1;
    _ = try app.set(fake.env(), .{ .id = id, .title = "새 제목" });
    try testing.expectEqual(before, app.items(fake.env().disk)[0].last_ms);
}

test "task schedule: 프로젝트 이름을 바꾸면 그 프로젝트의 예약만 따라간다" {
    var folder: Folder = .{ .tmp = undefined };
    var fake: Fake = .{ .folder = try folder.open() };
    defer folder.tmp.cleanup();
    defer fake.deinit();
    var app: Schedules = .init(testing.allocator);
    defer app.deinit();
    for ([_][]const u8{ "앞", "옆" }) |project| _ = try app.set(fake.env(), .{ .title = "t", .note = "n", .project = project, .every_minutes = 30 });
    try app.renameProject(fake.env(), "앞", "새 이름");
    try testing.expectEqualStrings("새 이름", app.items(fake.env().disk)[0].project);
    try testing.expectEqualStrings("옆", app.items(fake.env().disk)[1].project);
    const redraws = fake.redraws;
    try app.renameProject(fake.env(), "없는 것", "x");
    try testing.expectEqual(redraws, fake.redraws);
}

test "task schedule: tick 마다 불려도 5 초에 한 번만 본다" {
    var folder: Folder = .{ .tmp = undefined };
    var fake: Fake = .{ .folder = try folder.open() };
    defer folder.tmp.cleanup();
    defer fake.deinit();
    var app: Schedules = .init(testing.allocator);
    defer app.deinit();
    _ = try app.set(fake.env(), .{ .title = "t", .note = "n", .every_minutes = 30 });
    app.pump(fake.env(), 1000);
    fake.now_ms += 30 * std.time.ms_per_min;
    app.pump(fake.env(), 1000 + every_ms - 1);
    try testing.expectEqual(0, fake.woken.items.len);
    app.pump(fake.env(), 1000 + every_ms);
    try testing.expectEqual(1, fake.woken.items.len);
}

test "task schedule: 언제인지를 사람의 말로 적는다" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const was = i18n.lang();
    defer i18n.setLang(was);
    i18n.setLang(.ko);
    const weekly: pure.Entry = .{ .id = 1, .title = "t", .note = "n", .time = "17:00", .days = 0b0100010, .last_ms = start_ms };
    try testing.expectEqualStrings("매주 월 · 금 17:00", try when(a, &weekly));
    try testing.expectEqualStrings("다음 12/28 17:00", try nextText(a, &weekly, seoul, start_ms));
    try testing.expectEqualStrings("날마다 09:00", try when(a, &.{ .id = 1, .title = "t", .note = "n", .time = "09:00" }));
    try testing.expectEqualStrings("2026-12-31 09:00 한 번", try when(a, &.{ .id = 1, .title = "t", .note = "n", .time = "09:00", .date = "2026-12-31" }));
    try testing.expectEqualStrings("30분마다", try when(a, &.{ .id = 1, .title = "t", .note = "n", .every_minutes = 30 }));
    try testing.expectEqualStrings("꺼 둠", try nextText(a, &.{ .id = 1, .title = "t", .note = "n", .every_minutes = 30, .on = false }, seoul, start_ms));
}
