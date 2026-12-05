//! Window-owned durable hub directory. A lifetime flock prevents two app instances
//! from scheduling from the same saved queue. Publication uses the same directory
//! descriptor throughout and never follows a state-file symlink.
const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const posix = std.posix;
pub var test_root: ?[]const u8 = null;

pub const Store = struct {
    dir: c_int,
    path: [:0]u8,
    allocator: std.mem.Allocator,
    lock: c_int,
    pub fn close(self: *Store) void {
        _ = c.close(self.lock);
        _ = c.close(self.dir);
        self.allocator.free(self.path);
        self.* = undefined;
    }
    pub fn read(self: *const Store, a: std.mem.Allocator, io: std.Io, name: [:0]const u8, limit: usize) !?[]u8 {
        try leaf(name);
        const fd = c.openat(self.dir, name.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true }, @as(c.mode_t, 0));
        if (fd < 0) return if (posix.errno(-1) == .NOENT) null else error.StateUnreadable;
        const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
        defer file.close(io);
        var stat: posix.Stat = undefined;
        if (c.fstat(fd, &stat) != 0 or !posix.S.ISREG(stat.mode) or stat.uid != c.getuid() or
            stat.size < 0 or stat.size > limit) return error.StateUnreadable;
        const bytes = try a.alloc(u8, @intCast(stat.size));
        errdefer a.free(bytes);
        var reader = file.reader(io, &.{});
        try reader.interface.readSliceAll(bytes);
        return bytes;
    }
    /// Success means bytes and directory entry have been synced before acknowledging
    /// the mutation. Keep the previous complete inode as a recovery backup.
    pub fn write(self: *const Store, io: std.Io, name: [:0]const u8, bytes: []const u8, backup: bool) !void {
        try leaf(name);
        const tmp = ".hub-write.tmp";
        if (c.unlinkat(self.dir, tmp, 0) != 0 and posix.errno(-1) != .NOENT) return error.StateWriteFailed;
        const fd = c.openat(self.dir, tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true, .NOFOLLOW = true }, @as(c.mode_t, 0o600));
        if (fd < 0) return error.StateWriteFailed;
        const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
        defer file.close(io);
        errdefer _ = c.unlinkat(self.dir, tmp, 0);
        if (c.fchmod(fd, 0o600) != 0) return error.StateWriteFailed;
        try file.writePositionalAll(io, bytes, 0);
        try file.sync(io);
        if (backup) {
            // Read admission has already checked the old canonical file. Replace the
            // backup atomically, without opening or truncating either saved inode.
            _ = c.unlinkat(self.dir, ".hub-backup.tmp", 0);
            if (c.linkat(self.dir, name.ptr, self.dir, ".hub-backup.tmp", 0) == 0) {
                if (c.renameat(self.dir, ".hub-backup.tmp", self.dir, "state.backup") != 0) return error.StateWriteFailed;
            } else if (posix.errno(-1) != .NOENT) return error.StateWriteFailed;
        }
        if (c.renameat(self.dir, tmp, self.dir, name.ptr) != 0) return error.StateWriteFailed;
        if (c.fsync(self.dir) != 0) return error.StateWriteFailed;
    }
};
fn leaf(name: []const u8) !void {
    if (name.len == 0 or name[0] == '.' or std.mem.indexOfAny(u8, name, "/\\\x00") != null) return error.InvalidName;
}
pub fn validId(id: []const u8) bool {
    if (id.len != 36) return false;
    for (id, 0..) |ch, index| {
        if (index == 8 or index == 13 or index == 18 or index == 23) {
            if (ch != '-') return false;
        } else if (!std.ascii.isHex(ch)) return false;
    }
    return true;
}
pub fn open(io: std.Io, a: std.mem.Allocator, id: []const u8) !?Store {
    if (!validId(id)) return error.InvalidIdentity;
    // Tests cannot touch the developer's state unless explicitly isolated.
    if (builtin.is_test and test_root == null) return null;
    const base = if (test_root) |root| try a.dupe(u8, root) else blk: {
        const home = if (c.getenv("HOME")) |value| std.mem.span(value) else return error.NoStateDirectory;
        if (!std.fs.path.isAbsolute(home)) return error.NoStateDirectory;
        break :blk try std.fmt.allocPrint(a, "{s}/Library/Application Support/maru", .{home});
    };
    defer a.free(base);
    try std.Io.Dir.cwd().createDirPath(io, base);
    const base_z = try a.dupeSentinel(u8, base, 0);
    defer a.free(base_z);
    const parent = c.open(base_z.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .DIRECTORY = true, .NOFOLLOW = true }, @as(c.mode_t, 0));
    if (parent < 0) return error.StateUnreadable;
    defer _ = c.close(parent);
    const hubs = try openDirectory(parent, "agent-hubs");
    defer _ = c.close(hubs);
    const id_z = try a.dupeSentinel(u8, id, 0);
    defer a.free(id_z);
    const dir = try openDirectory(hubs, id_z);
    errdefer _ = c.close(dir);
    const lock = c.openat(dir, "owner.lock", .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true, .NOFOLLOW = true }, @as(c.mode_t, 0o600));
    if (lock < 0) return error.StateLocked;
    errdefer _ = c.close(lock);
    var stat: posix.Stat = undefined;
    if (c.fstat(lock, &stat) != 0 or !posix.S.ISREG(stat.mode) or stat.uid != c.getuid() or stat.nlink != 1 or
        c.fchmod(lock, 0o600) != 0 or c.flock(lock, posix.LOCK.EX | posix.LOCK.NB) != 0) return error.StateLocked;
    return .{ .dir = dir, .lock = lock, .allocator = a, .path = try std.fmt.allocPrintSentinel(a, "{s}/agent-hubs/{s}", .{ base, id }, 0) };
}
fn openDirectory(parent: c_int, name: [:0]const u8) !c_int {
    if (c.mkdirat(parent, name.ptr, 0o700) != 0 and posix.errno(-1) != .EXIST) return error.StateUnreadable;
    const fd = c.openat(parent, name.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .DIRECTORY = true, .NOFOLLOW = true }, @as(c.mode_t, 0));
    if (fd < 0) return error.StateUnreadable;
    errdefer _ = c.close(fd);
    var stat: posix.Stat = undefined;
    if (c.fstat(fd, &stat) != 0 or !posix.S.ISDIR(stat.mode) or stat.uid != c.getuid() or c.fchmod(fd, 0o700) != 0) return error.StateUnreadable;
    return fd;
}

test "agent hub native store locks one owner and preserves bytes backup permissions and symlink targets" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    const previous = test_root;
    test_root = root;
    defer test_root = previous;
    const id = "12345678-1234-1234-1234-123456789abc";
    var store = (try open(io, a, id)).?;
    defer store.close();
    try std.testing.expectError(error.StateLocked, open(io, a, id));
    try std.testing.expect((try store.read(a, io, "state.json", 1024)) == null);
    try store.write(io, "state.json", "first", true);
    try store.write(io, "state.json", "second", true);
    const current = (try store.read(a, io, "state.json", 1024)).?;
    defer a.free(current);
    const backup = (try store.read(a, io, "state.backup", 1024)).?;
    defer a.free(backup);
    try std.testing.expectEqualStrings("second", current);
    try std.testing.expectEqualStrings("first", backup);
    try std.testing.expectError(error.InvalidName, store.write(io, "../source", "bad", false));
    try std.testing.expectError(error.StateUnreadable, store.read(a, io, "state.json", 1));
    var stat: posix.Stat = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.fstatat(store.dir, "state.json", &stat, 0));
    try std.testing.expectEqual(@as(u16, 0o600), @as(u16, @intCast(stat.mode & 0o777)));
    try std.testing.expectEqual(@as(c_int, 0), c.symlinkat("state.json", store.dir, "linked.json"));
    try std.testing.expectError(error.StateUnreadable, store.read(a, io, "linked.json", 1024));
    const unchanged = (try store.read(a, io, "state.json", 1024)).?;
    defer a.free(unchanged);
    try std.testing.expectEqualStrings("second", unchanged);
}
