//! 예약해 둔 일(순수) — 정해 둔 때마다 총괄에게 할 말. 때를 읽고, 다음 때를 세고, 파일로 남긴다. 시간대는 부르는 쪽이 준 `Offset` 하나로만 안다.
//! 총괄을 깨우는 일은 `platform/macos/app_session/task_schedule.zig` 가 한다. 계약: docs/task-chief.md.
const std = @import("std");
const testing = std.testing;

/// 그 시점(1970 부터의 초)의 UTC 와의 차이(초). 서머타임 때문에 시점마다 다르다.
pub const Offset = *const fn (unix_s: i64) i64;

pub const Entry = struct {
    id: u64,
    title: []const u8,
    /// 그때 총괄에게 할 말.
    note: []const u8,
    /// 비면 어느 프로젝트의 것도 아니다.
    project: []const u8 = "",
    /// `HH:MM`. 비면 `every_minutes` 마다.
    time: []const u8 = "",
    /// 요일의 비트(일요일이 0 번). 0 이면 날마다.
    days: u8 = 0,
    /// `YYYY-MM-DD` — 그날 한 번만.
    date: []const u8 = "",
    every_minutes: u32 = 0,
    on: bool = true,
    /// 마지막으로 했거나 지나친 때(ms). 만들 때는 그 순간이다 — 오늘 이미 지난 시각을 곧바로 하지 않게.
    last_ms: i64 = 0,

    pub fn valid(self: *const Entry) bool {
        if (self.every_minutes > 0) return self.time.len == 0 and self.date.len == 0;
        if (parseTime(self.time) == null) return false;
        return self.date.len == 0 or parseDate(self.date) != null;
    }
};
/// 이보다 잦으면 받지 않는다 — 한 번 깰 때마다 사용량이 든다.
pub const min_minutes = 10;
pub const max_entries = 32;
/// 앱이 꺼져 있던 사이에 지난 것은 이만큼까지만 늦게라도 한다.
pub const late_ms = 24 * std.time.ms_per_hour;

const Time = struct { hour: i64, minute: i64 };
pub fn parseTime(text: []const u8) ?Time {
    if (text.len != 5 or text[2] != ':') return null;
    const hour = std.fmt.parseInt(u8, text[0..2], 10) catch return null;
    const minute = std.fmt.parseInt(u8, text[3..], 10) catch return null;
    return if (hour < 24 and minute < 60) .{ .hour = hour, .minute = minute } else null;
}
const Date = struct { year: i64, month: i64, day: i64 };
pub fn parseDate(text: []const u8) ?Date {
    if (text.len != 10 or text[4] != '-' or text[7] != '-') return null;
    const year = std.fmt.parseInt(u16, text[0..4], 10) catch return null;
    const month = std.fmt.parseInt(u8, text[5..7], 10) catch return null;
    const day = std.fmt.parseInt(u8, text[8..], 10) catch return null;
    if (year < 1970 or month < 1 or month > 12 or day < 1) return null;
    const date: Date = .{ .year = year, .month = month, .day = day };
    return if (std.meta.eql(civil(daysFrom(date)), date)) date else null; // 2 월 30 일 같은 날은 없다
}
const names = [_][]const u8{ "sun", "mon", "tue", "wed", "thu", "fri", "sat" };
/// `mon,wed,fri` · `weekdays` · `weekends` · `every day`(빈 글도). 모르는 낱말이면 null.
pub fn parseDays(text: []const u8) ?u8 {
    var set: u8 = 0;
    var words = std.mem.tokenizeAny(u8, text, ", ");
    while (words.next()) |word| {
        if (std.ascii.eqlIgnoreCase(word, "every") or std.ascii.eqlIgnoreCase(word, "day") or std.ascii.eqlIgnoreCase(word, "daily")) continue;
        if (std.ascii.eqlIgnoreCase(word, "weekdays")) {
            set |= 0b0111110;
        } else if (std.ascii.eqlIgnoreCase(word, "weekends")) {
            set |= 0b1000001;
        } else for (names, 0..) |name, i| {
            if (word.len >= 3 and std.ascii.eqlIgnoreCase(word[0..3], name)) {
                set |= @as(u8, 1) << @intCast(i);
                break;
            }
        } else return null;
    }
    return if (set == 0b1111111) 0 else set;
}

// 날짜 ↔ 1970-01-01 부터의 날수(그레고리력, 모든 해).
fn daysFrom(d: Date) i64 {
    const y = d.year - @intFromBool(d.month <= 2);
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const doy = @divFloor(153 * (d.month + @as(i64, if (d.month > 2) -3 else 9)) + 2, 5) + d.day - 1;
    return era * 146097 + yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy - 719468;
}
fn civil(days: i64) Date {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const month = mp + @as(i64, if (mp < 10) 3 else -9);
    return .{ .year = yoe + era * 400 + @intFromBool(month <= 2), .month = month, .day = doy - @divFloor(153 * mp + 2, 5) + 1 };
}
fn weekday(days: i64) u3 {
    return @intCast(@mod(days + 4, 7)); // 1970-01-01 은 목요일
}
/// 이 컴퓨터의 날과 시각이 1970 부터 몇 ms 인가. 서머타임으로 없는 시각이면 그 뒤로 밀린다.
fn instant(days: i64, at: Time, offset: Offset) i64 {
    const local = days * std.time.s_per_day + at.hour * 3600 + at.minute * 60;
    var utc = local - offset(local);
    utc = local - offset(utc);
    return utc * std.time.ms_per_s;
}
/// 이 컴퓨터의 날과 시각으로.
pub const Local = struct { year: i64, month: i64, day: i64, weekday: u3, hour: i64, minute: i64 };
pub fn localOf(ms: i64, offset: Offset) Local {
    const s = @divFloor(ms, std.time.ms_per_s);
    const local = s + offset(s);
    const days = @divFloor(local, std.time.s_per_day);
    const rest = @mod(local, std.time.s_per_day);
    const d = civil(days);
    return .{ .year = d.year, .month = d.month, .day = d.day, .weekday = weekday(days), .hour = @divFloor(rest, 3600), .minute = @divFloor(@mod(rest, 3600), 60) };
}

/// `now` 까지의 가장 가까운 때(없으면 null).
fn slot(e: *const Entry, offset: Offset, now: i64) ?i64 {
    if (e.every_minutes > 0) return if (now - e.last_ms >= @as(i64, e.every_minutes) * std.time.ms_per_min) now else null;
    const at = parseTime(e.time) orelse return null;
    if (e.date.len > 0) {
        const when = instant(daysFrom(parseDate(e.date) orelse return null), at, offset);
        return if (when <= now) when else null;
    }
    const today = todayOf(now, offset);
    for (0..8) |back| {
        const day = today - @as(i64, @intCast(back));
        if (!onDay(e, day)) continue;
        const when = instant(day, at, offset);
        if (when <= now) return when;
    }
    return null;
}
/// 다음 때(끝났거나 꺼져 있으면 null).
pub fn next(e: *const Entry, offset: Offset, now: i64) ?i64 {
    if (!e.on) return null;
    if (e.every_minutes > 0) return @max(e.last_ms + @as(i64, e.every_minutes) * std.time.ms_per_min, now);
    const at = parseTime(e.time) orelse return null;
    if (e.date.len > 0) {
        const when = instant(daysFrom(parseDate(e.date) orelse return null), at, offset);
        return if (when > now) when else null;
    }
    const today = todayOf(now, offset);
    for (0..9) |ahead| {
        const day = today + @as(i64, @intCast(ahead));
        if (!onDay(e, day)) continue;
        const when = instant(day, at, offset);
        if (when > now) return when;
    }
    return null;
}
fn todayOf(now: i64, offset: Offset) i64 {
    const s = @divFloor(now, std.time.ms_per_s);
    return @divFloor(s + offset(s), std.time.s_per_day);
}
fn onDay(e: *const Entry, day: i64) bool {
    return e.days == 0 or e.days & (@as(u8, 1) << weekday(day)) != 0;
}

/// 지금 할 차례인가. 너무 늦었으면 하지 않고 지나친다.
pub const Turn = enum { wait, run, skip };
pub fn turn(e: *const Entry, offset: Offset, now: i64) Turn {
    if (!e.on) return .wait;
    const when = slot(e, offset, now) orelse return .wait;
    if (when <= e.last_ms) return .wait;
    return if (now - when > late_ms) .skip else .run;
}

pub const File = struct { next_id: u64 = 1, items: []const Entry = &.{} };
pub fn read(a: std.mem.Allocator, text: []const u8) !File {
    var file = try std.json.parseFromSliceLeaky(File, a, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    var kept: std.ArrayList(Entry) = .empty;
    for (file.items) |item| {
        if (item.valid() and kept.items.len < max_entries) try kept.append(a, item); // 손으로 고치다 틀린 줄은 버린다
        file.next_id = @max(file.next_id, item.id +| 1);
    }
    file.items = kept.items;
    return file;
}
pub fn write(a: std.mem.Allocator, file: File) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, file, .{ .whitespace = .indent_2 });
}

fn seoul(_: i64) i64 {
    return 9 * 3600;
}
/// 2026-03-29 01:00 UTC 에 한 시간 앞당기는 곳.
fn summer(unix_s: i64) i64 {
    return if (unix_s >= 1774746000) 7200 else 3600;
}
test "task schedule: 요일과 시각을 읽고, 이 컴퓨터의 시각으로 다음 때를 센다" {
    try testing.expectEqual(@as(?u8, 0b0101010), parseDays("mon, wed,Friday"));
    try testing.expectEqual(@as(?u8, 0b0111110), parseDays("weekdays"));
    try testing.expectEqual(@as(?u8, 0), parseDays("every day"));
    try testing.expectEqual(@as(?u8, null), parseDays("someday"));
    for ([_][]const u8{ "24:00", "9:00", "09-00", "" }) |bad| try testing.expect(parseTime(bad) == null);
    for ([_][]const u8{ "2026-02-30", "2026-13-01", "26-01-01" }) |bad| try testing.expect(parseDate(bad) == null);

    // 2026-12-27 00:30(일요일, 서울).
    const now = instant(daysFrom(.{ .year = 2026, .month = 12, .day = 27 }), .{ .hour = 0, .minute = 30 }, seoul);
    try testing.expectEqualDeep(Local{ .year = 2026, .month = 12, .day = 27, .weekday = 0, .hour = 0, .minute = 30 }, localOf(now, seoul));
    var friday: Entry = .{ .id = 1, .title = "정리", .note = "정리해 줘", .time = "17:00", .days = 1 << 5, .last_ms = now };
    try testing.expectEqualDeep(Local{ .year = 2027, .month = 1, .day = 1, .weekday = 5, .hour = 17, .minute = 0 }, localOf(next(&friday, seoul, now).?, seoul));
    try testing.expectEqual(Turn.wait, turn(&friday, seoul, now)); // 지난 금요일 것을 만들자마자 하지 않는다
    const due = next(&friday, seoul, now).?;
    try testing.expectEqual(Turn.wait, turn(&friday, seoul, due - 1));
    try testing.expectEqual(Turn.run, turn(&friday, seoul, due));
    try testing.expectEqual(Turn.run, turn(&friday, seoul, due + late_ms)); // 앱이 꺼져 있었으면 하루까지는 늦게라도
    try testing.expectEqual(Turn.skip, turn(&friday, seoul, due + late_ms + 1));
    friday.last_ms = due;
    try testing.expectEqual(Turn.wait, turn(&friday, seoul, due + 60_000));
    friday.on = false;
    try testing.expect(next(&friday, seoul, now) == null and turn(&friday, seoul, due + 7 * std.time.ms_per_day) == .wait);
    // 서머타임이 시작되는 날에도 그 시각이다.
    const daily: Entry = .{ .id = 2, .title = "t", .note = "n", .time = "09:00" };
    const spring = next(&daily, summer, 1774738800_000).?; // 그날 0 시(UTC+1)
    try testing.expectEqual(@as(i64, 9), localOf(spring, summer).hour);
}

test "task schedule: 한 번만 할 것과 몇 분마다 할 것, 그리고 파일" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const once: Entry = .{ .id = 7, .title = "연말", .note = "n", .time = "09:00", .date = "2026-12-31", .last_ms = 5 };
    const at = next(&once, seoul, 10).?;
    try testing.expectEqual(@as(i64, 31), localOf(at, seoul).day);
    try testing.expect(turn(&once, seoul, at) == .run and next(&once, seoul, at) == null);
    const often: Entry = .{ .id = 8, .title = "자주", .note = "n", .every_minutes = 30, .last_ms = 1000 };
    try testing.expect(turn(&often, seoul, 1000 + 29 * std.time.ms_per_min) == .wait and turn(&often, seoul, 1000 + 30 * std.time.ms_per_min) == .run);

    const text = try write(a, .{ .next_id = 9, .items = &.{ once, often } });
    const back = try read(a, text);
    try testing.expectEqualDeep(@as([]const Entry, &.{ once, often }), back.items);
    const edited = try read(a, "{\"items\":[{\"id\":4,\"title\":\"x\",\"note\":\"y\",\"time\":\"25:00\"},{\"id\":3,\"title\":\"x\",\"note\":\"y\",\"time\":\"08:00\",\"extra\":1}]}");
    try testing.expect(edited.items.len == 1 and edited.items[0].on and edited.next_id == 5);
}
