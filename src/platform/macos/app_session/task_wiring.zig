//! 작업 기능(`src/app/feature/task`)을 이 앱에 잇는다 — 포트를 창의 함수로 구현하고, 앱에 하나인 상태가 사는 자리를 갖는다.
//! 기능의 정책은 여기 두지 않는다. 규칙은 docs/layering-and-portability.md §2.1.
const std = @import("std");
const maru = @import("maru");
const root = @import("../app_session.zig");
const scm_dock = @import("scm_dock.zig");
const settings_ops = @import("settings.zig");
const task_chief = @import("task_chief.zig");
const task_list = @import("task_list.zig");
const feature = maru.app.feature.task;
const AppSession = root.AppSession;

/// 앱에 하나다. 메인 스레드에서만 만진다.
pub var schedules: feature.schedule.Schedules = .init(std.heap.smp_allocator);

/// 창의 tick 이 부른다. 앱에서 한 창만 본다.
pub fn pumpSchedules(self: *AppSession) void {
    const windows = root.liveWindows();
    if (windows.len == 0 or windows[0] != self) return;
    schedules.pump(scheduleEnv(self), root.monotonicMs());
}

pub fn disk(self: *AppSession) feature.json_store.Disk {
    return .{ .io = self.io, .settings = .{ .ctx = self, .vtable = &.{ .folder = folder } } };
}
/// 알림은 `self` 창에 뜬다.
pub fn scheduleEnv(self: *AppSession) feature.schedule.Env {
    return .{
        .disk = disk(self),
        .now_ms = task_list.wallMs(self),
        .offset = scm_dock.utcOffsetAt,
        .windows = .{ .ctx = self, .vtable = &.{ .redraw = redraw } },
        .notices = .{ .ctx = self, .vtable = &.{ .show = show } },
        .lead = .{ .ctx = self, .wake = wake },
    };
}

/// 쓰는 자리라 `configWritePath` 를 거친다 — 시험이 사용자의 진짜 설정 폴더를 만지지 않게.
fn folder(ctx: *anyopaque) ?[]const u8 {
    const self: *AppSession = @ptrCast(@alignCast(ctx));
    return std.fs.path.dirname(settings_ops.configWritePath(self));
}
fn redraw(_: *anyopaque) void {
    for (root.liveWindows()) |window| window.metal_dirty = true;
}
fn show(ctx: *anyopaque, key: maru.i18n.Key, args: []const maru.i18n.Arg) void {
    const self: *AppSession = @ptrCast(@alignCast(ctx));
    self.showNoticeFmt(key, args);
}
fn wake(ctx: *anyopaque, project: []const u8, text: []const u8) anyerror!void {
    const self: *AppSession = @ptrCast(@alignCast(ctx));
    return task_chief.wakeQuietly(self, project, text);
}
