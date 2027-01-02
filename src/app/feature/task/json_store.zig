//! maru 설정 폴더의 작은 JSON 파일 하나 — 처음 볼 때 읽고, 바꿀 때 통째로 새로 쓴다. 앱에 하나이고 메인 스레드에서만 만진다.
const std = @import("std");
const Settings = @import("../../port/settings.zig").Settings;

/// 파일이 놓인 자리. 부를 때마다 받는다. 폴더를 모르면 읽은 것은 비어 있고, 쓰기는 `error.NoConfigFolder` 다.
pub const Disk = struct {
    io: std.Io,
    settings: Settings,
};

/// `rules` 는 `File`(기본값이 빈 것)과 `read` · `write` 를 가진 순수 모듈이다.
pub fn Store(comptime rules: type, comptime name: []const u8) type {
    return struct {
        const Self = @This();

        gpa: std.mem.Allocator,
        /// `file` 의 글이 사는 곳. 한 번도 안 읽었으면 null.
        arena: ?std.heap.ArenaAllocator = null,
        file: rules.File = .{},

        pub fn init(gpa: std.mem.Allocator) Self {
            return .{ .gpa = gpa };
        }
        pub fn deinit(self: *Self) void {
            if (self.arena) |*old| old.deinit();
            self.* = .init(self.gpa);
        }

        /// 빌린 값이다 — 다음 `put` 까지만 쓴다. 한 번 읽은 뒤에는 디스크도 설정 폴더도 보지 않는다.
        pub fn get(self: *Self, disk: Disk) *const rules.File {
            if (self.arena == null) {
                self.arena = .init(self.gpa);
                self.read(disk, self.arena.?.allocator()) catch {};
            }
            return &self.file;
        }
        /// 못 읽는 파일은 없는 것으로 보고, 덮어쓰기 전에 옆에 남긴다.
        fn read(self: *Self, disk: Disk, a: std.mem.Allocator) !void {
            const cwd = std.Io.Dir.cwd();
            const at = try path(disk, a);
            const text = cwd.readFileAlloc(disk.io, at, a, .limited(4 * 1024 * 1024)) catch return;
            self.file = rules.read(a, text) catch
                return cwd.writeFile(disk.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}.broken", .{at}), .data = text });
        }
        /// 글은 새 아레나에 옮겨 담으므로 `wanted` 가 앞의 것을 빌려도 된다. 실패하면 앞의 것이 그대로다.
        pub fn put(self: *Self, disk: Disk, wanted: rules.File) !void {
            var fresh: std.heap.ArenaAllocator = .init(self.gpa);
            errdefer fresh.deinit();
            const a = fresh.allocator();
            const text = try rules.write(a, wanted);
            const copy = try rules.read(a, text);
            const at = try path(disk, a);
            const cwd = std.Io.Dir.cwd();
            try cwd.createDirPath(disk.io, std.fs.path.dirname(at).?);
            const part = try std.fmt.allocPrint(a, "{s}.new", .{at});
            try cwd.writeFile(disk.io, .{ .sub_path = part, .data = text });
            try cwd.rename(part, cwd, at, disk.io);
            if (self.arena) |*old| old.deinit();
            self.arena = fresh;
            self.file = copy;
        }
        fn path(disk: Disk, a: std.mem.Allocator) ![]const u8 {
            return std.fmt.allocPrint(a, "{s}/" ++ name, .{disk.settings.folder() orelse return error.NoConfigFolder});
        }
    };
}

const testing = std.testing;
/// 줄 하나짜리 규칙. `!` 로 시작하는 파일은 못 읽는다.
const Line = struct {
    pub const File = struct { text: []const u8 = "" };
    pub fn read(a: std.mem.Allocator, text: []const u8) !File {
        if (std.mem.startsWith(u8, text, "!")) return error.Broken;
        return .{ .text = try a.dupe(u8, text) };
    }
    pub fn write(a: std.mem.Allocator, file: File) ![]const u8 {
        return a.dupe(u8, file.text);
    }
};

/// 폴더를 몇 번 물었는지 센다.
const Folder = struct {
    path: ?[]const u8,
    asked: usize = 0,

    fn disk(self: *Folder) Disk {
        return .{ .io = testing.io, .settings = .{ .ctx = self, .vtable = &.{ .folder = ask } } };
    }
    fn ask(ctx: *anyopaque) ?[]const u8 {
        const self: *Folder = @ptrCast(@alignCast(ctx));
        self.asked += 1;
        return self.path;
    }
};

test "task schedule store: 껐다 켜도 남고, 앞의 것을 빌려 써도 되고, 못 읽는 파일은 옆에 남긴다" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    const path = try std.fs.path.join(testing.allocator, &.{ root, "new", "maru" });
    defer testing.allocator.free(path);
    var folder: Folder = .{ .path = path };
    const disk = folder.disk();
    {
        var store: Store(Line, "line.json") = .init(testing.allocator);
        defer store.deinit();
        try testing.expectEqualStrings("", store.get(disk).text);
        try store.put(disk, .{ .text = "하나 둘" }); // 폴더가 없으면 만든다
        try store.put(disk, .{ .text = store.get(disk).text[0.."하나".len] });
        try testing.expectEqualStrings("하나", store.get(disk).text);
    }
    var store: Store(Line, "line.json") = .init(testing.allocator);
    defer store.deinit();
    try testing.expectEqualStrings("하나", store.get(disk).text);

    store.deinit();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "new/maru/line.json", .data = "!망가짐" });
    try testing.expectEqualStrings("", store.get(disk).text);
    var kept: [32]u8 = undefined;
    try testing.expectEqualStrings("!망가짐", try tmp.dir.readFile(testing.io, "new/maru/line.json.broken", &kept));
    // 설정 폴더를 모르면 쓰지 않고, 읽은 것은 그대로다.
    try store.put(disk, .{ .text = "새로" });
    folder.path = null;
    try testing.expectError(error.NoConfigFolder, store.put(disk, .{ .text = "x" }));
    try testing.expectEqualStrings("새로", store.get(disk).text);
}

test "task schedule store: 한 번 읽은 뒤에는 설정 폴더를 다시 묻지 않는다 — 폴더를 몰라 비어 있어도 그렇다" {
    for ([_]?[]const u8{ "/maru-test-no-such-folder", null }) |path| {
        var folder: Folder = .{ .path = path };
        var store: Store(Line, "line.json") = .init(testing.allocator);
        defer store.deinit();
        for (0..3) |_| try testing.expectEqualStrings("", store.get(folder.disk()).text);
        try testing.expectEqual(1, folder.asked);
    }
}
