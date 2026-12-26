//! maru 설정 폴더의 작은 JSON 파일 하나 — 처음 볼 때 읽고, 바꿀 때 통째로 새로 쓴다. 모든 창이 함께 보고 메인 스레드에서만 만진다.
const std = @import("std");
const builtin = @import("builtin");
const root = @import("../app_session.zig");
const task_launch = @import("task_launch.zig");
const AppSession = root.AppSession;

/// `rules` 는 `File`(기본값이 빈 것)과 `read` · `write` 를 가진 순수 모듈이다.
pub fn Store(comptime rules: type, comptime name: []const u8) type {
    return struct {
        var arena: ?std.heap.ArenaAllocator = null;
        var file: rules.File = .{};

        fn path(self: *AppSession, a: std.mem.Allocator) ![]const u8 {
            return std.fmt.allocPrint(a, "{s}/" ++ name, .{std.fs.path.dirname(self.configPath()) orelse return error.NoConfigFolder});
        }
        pub fn get(self: *AppSession) *const rules.File {
            if (arena == null) {
                arena = .init(std.heap.smp_allocator);
                const a = arena.?.allocator();
                read(self, a) catch {};
            }
            return &file;
        }
        /// 못 읽는 파일은 없는 것으로 보고, 덮어쓰기 전에 옆에 남긴다.
        fn read(self: *AppSession, a: std.mem.Allocator) !void {
            const at = try path(self, a);
            const text = task_launch.readFile(self, a, at, 4 * 1024 * 1024) orelse return;
            file = rules.read(a, text) catch return std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}.broken", .{at}), .data = text });
        }
        /// 글은 새 아레나에 옮겨 담으므로 `wanted` 가 앞의 것을 빌려도 된다.
        pub fn put(self: *AppSession, wanted: rules.File) !void {
            var fresh: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
            errdefer fresh.deinit();
            const a = fresh.allocator();
            const text = try rules.write(a, wanted);
            const copy = try rules.read(a, text);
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
        pub fn clearForTest() void {
            comptime std.debug.assert(builtin.is_test);
            if (arena) |*old| old.deinit();
            arena = null;
            file = .{};
        }
    };
}
