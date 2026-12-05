//! Bounded raw PTY output history. Producer never waits for a subscriber or does socket I/O.
//! Owner-thread publication precedes reader use; the owner releases only after joining the reader.
const std = @import("std");
const output = @import("../session/control_output.zig");
const capacity = 256 * 1024;

pub const Tap = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    references: std.atomic.Value(u32) = .init(1),
    dropped: std.atomic.Value(u64) = .init(0),
    bytes: []u8,
    epoch_id: u128,
    end: u64 = 0,
    retained: usize = 0,
    closed: std.atomic.Value(bool) = .init(false),

    pub fn create(allocator: std.mem.Allocator, io: std.Io) !*Tap {
        const tap = try allocator.create(Tap);
        errdefer allocator.destroy(tap);
        var identity: [16]u8 = undefined;
        io.random(&identity);
        tap.* = .{ .epoch_id = std.mem.readInt(u128, &identity, .big), .allocator = allocator, .io = io, .bytes = try allocator.alloc(u8, capacity) };
        return tap;
    }

    pub fn lease(self: *Tap) !output.Lease {
        const previous = self.references.fetchAdd(1, .acq_rel);
        if (previous >= 9) {
            _ = self.references.fetchSub(1, .acq_rel);
            return error.TooManyOutputSubscribers;
        }
        return .{ .ctx = self, .cursor_fn = cursor, .read_fn = read, .release_fn = release, .epoch_fn = epoch };
    }

    pub fn append(self: *Tap, bytes: []const u8) void {
        if (bytes.len == 0) return;
        if (!self.mutex.tryLock()) {
            _ = self.dropped.fetchAdd(bytes.len, .release);
            return;
        }
        defer self.mutex.unlock(self.io);
        self.applyDrops();
        if (self.closed.load(.acquire)) return;
        const end = std.math.add(u64, self.end, bytes.len) catch {
            self.close();
            return;
        };
        // Keep only the bounded suffix; offset identifies every retained byte, including NUL/ANSI.
        const skip = bytes.len - @min(bytes.len, self.bytes.len);
        const start = self.end + skip;
        const source = bytes[skip..];
        const at: usize = @intCast(start % self.bytes.len);
        const first = @min(source.len, self.bytes.len - at);
        @memcpy(self.bytes[at..][0..first], source[0..first]);
        @memcpy(self.bytes[0 .. source.len - first], source[first..]);
        self.retained = @min(self.bytes.len, self.retained +| bytes.len);
        self.end = end;
    }

    pub fn close(self: *Tap) void {
        self.closed.store(true, .release);
    }

    pub fn release(ctx: *anyopaque) void {
        const self: *Tap = @ptrCast(@alignCast(ctx));
        if (self.references.fetchSub(1, .acq_rel) == 1) {
            const allocator = self.allocator;
            allocator.free(self.bytes);
            allocator.destroy(self);
        }
    }

    fn epoch(ctx: *anyopaque) u128 {
        const self: *Tap = @ptrCast(@alignCast(ctx));
        return self.epoch_id;
    }

    fn cursor(ctx: *anyopaque) u64 {
        const self: *Tap = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.applyDrops();
        return self.end;
    }

    fn applyDrops(self: *Tap) void {
        const lost = self.dropped.swap(0, .acq_rel);
        if (lost == 0) return;
        self.end = std.math.add(u64, self.end, lost) catch {
            self.close();
            return;
        };
        self.retained = 0; // Bytes on opposite sides of a gap are never represented as contiguous.
    }

    fn read(ctx: *anyopaque, allocator: std.mem.Allocator, requested: u64, max_bytes: usize) !output.Read {
        const self: *Tap = @ptrCast(@alignCast(ctx));
        var scratch: [64 * 1024]u8 = undefined;
        var result: output.Read = undefined;
        var len: usize = 0;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.applyDrops();
            if (requested > self.end) return error.InvalidOutputCursor;
            const oldest = self.end - self.retained;
            const offset = @max(oldest, requested);
            len = @intCast(@min(self.end - offset, @min(max_bytes, scratch.len)));
            const at: usize = @intCast(offset % self.bytes.len);
            const first = @min(len, self.bytes.len - at);
            @memcpy(scratch[0..first], self.bytes[at..][0..first]);
            @memcpy(scratch[first..len], self.bytes[0 .. len - first]);
            result = .{ .data = &.{}, .offset = offset, .next_offset = offset + len, .end_offset = self.end, .gap = requested < oldest, .closed = self.closed.load(.acquire) };
        }
        // Allocation/page faults cannot hold the lock observed by the nonblocking producer.
        result.data = try allocator.dupe(u8, scratch[0..len]);
        return result;
    }
};

test "automation output tap preserves raw bytes wrap gaps and lease lifetime after owner close" {
    const a = std.testing.allocator;
    const tap = try Tap.create(a, std.testing.io);
    const reader = try tap.lease();
    defer reader.release();
    tap.append("\x1b[31m한글\x00\xff");
    const first = try reader.read(a, 0, 64 * 1024);
    defer first.deinit(a);
    try std.testing.expectEqualStrings("\x1b[31m한글\x00\xff", first.data);
    const large = try a.alloc(u8, capacity + 17);
    defer a.free(large);
    @memset(large, 'x');
    tap.append(large);
    const wrapped = try reader.read(a, 0, 64 * 1024);
    defer wrapped.deinit(a);
    try std.testing.expect(wrapped.gap and wrapped.data.len == 64 * 1024);
    tap.close();
    Tap.release(tap); // The owner is gone; the independent read lease still owns its bounded tail.
    const tail = try reader.read(a, wrapped.next_offset, 64 * 1024);
    defer tail.deinit(a);
    try std.testing.expect(tail.closed and !tail.gap);
    try std.testing.expectError(error.InvalidOutputCursor, reader.read(a, tail.end_offset + 1, 1));
}

test "automation output tap never parks the producer behind a reader and reports the missing interval" {
    const a = std.testing.allocator;
    const tap = try Tap.create(a, std.testing.io);
    defer Tap.release(tap);
    const reader = try tap.lease();
    defer reader.release();
    tap.append("before");
    tap.mutex.lockUncancelable(std.testing.io);
    tap.append("missing"); // Same-thread contention would hang if the producer took a blocking lock.
    tap.mutex.unlock(std.testing.io);
    const lost = try reader.read(a, 6, 64);
    defer lost.deinit(a);
    try std.testing.expect(lost.gap and lost.data.len == 0 and lost.offset == 13);
    tap.append("after");
    const next = try reader.read(a, lost.next_offset, 64);
    defer next.deinit(a);
    try std.testing.expect(!next.gap);
    try std.testing.expectEqualStrings("after", next.data);
}

// Historical reads must include bytes produced before the first observer and
// must distinguish a replacement reader whose byte offsets start over.
test "automation output history predates observers and replacement epochs differ" {
    const a = std.testing.allocator;
    const first = try Tap.create(a, std.testing.io);
    defer Tap.release(first);
    first.append("before\x00\xff");
    const lease = try first.lease();
    defer lease.release();
    const read = try lease.read(a, 0, 64);
    defer read.deinit(a);
    try std.testing.expectEqualStrings("before\x00\xff", read.data);
    const second = try Tap.create(a, std.testing.io);
    defer Tap.release(second);
    const other = try second.lease();
    defer other.release();
    try std.testing.expect(try lease.epoch() != try other.epoch());
}
