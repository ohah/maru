//! Opaque, owned read-only output lease. No application, PTY, platform or socket dependency.
//! A lease outlives its terminal owner; closed readers can drain their retained tail safely.
const std = @import("std");

pub const Read = struct {
    data: []u8,
    offset: u64,
    next_offset: u64,
    end_offset: u64,
    gap: bool,
    closed: bool,
    pub fn deinit(self: Read, allocator: std.mem.Allocator) void {
        allocator.free(self.data);
    }
};

pub const Lease = struct {
    ctx: *anyopaque,
    cursor_fn: *const fn (*anyopaque) u64,
    read_fn: *const fn (*anyopaque, std.mem.Allocator, u64, usize) anyerror!Read,
    release_fn: *const fn (*anyopaque) void,
    epoch_fn: ?*const fn (*anyopaque) u128 = null,
    pub fn epoch(self: Lease) !u128 {
        return (self.epoch_fn orelse return error.UnsupportedOutputHistory)(self.ctx);
    }
    pub fn cursor(self: Lease) u64 {
        return self.cursor_fn(self.ctx);
    }
    pub fn read(self: Lease, allocator: std.mem.Allocator, offset: u64, max_bytes: usize) !Read {
        return self.read_fn(self.ctx, allocator, offset, max_bytes);
    }
    pub fn release(self: Lease) void {
        self.release_fn(self.ctx);
    }
};
