//! Display membership and task summaries are independent of execution authority.
//! A persisted view label never grants a role or a task lease.
const std = @import("std");
const model = @import("model.zig");

pub const Identity = struct {
    hub: [36]u8,
    role: model.Role,

    pub fn eql(self: Identity, other: Identity) bool {
        return self.role == other.role and std.mem.eql(u8, &self.hub, &other.hub);
    }
};

pub const Counts = struct {
    running: usize = 0,
    queued: usize = 0,
    succeeded: usize = 0,
    failed: usize = 0,
    cancelled: usize = 0,

    pub fn observe(self: *Counts, status: model.Status, active: bool) void {
        // A completion report does not prove native exit. Keep such work in the
        // running count until its lease settles, matching hub_task.settled.
        if (active) {
            self.running += 1;
            return;
        }
        switch (status) {
            .queued => self.queued += 1,
            .running, .cancelling => self.running += 1,
            .succeeded => self.succeeded += 1,
            .failed => self.failed += 1,
            .cancelled => self.cancelled += 1,
        }
    }
};

test "agent hub agent view presentation counts separate queued retained outcomes and native settlement" {
    var before: Counts = .{};
    const statuses = [_]model.Status{ .queued, .running, .cancelling, .succeeded, .succeeded, .failed, .cancelled };
    for (statuses, 0..) |status, i| before.observe(status, i == 1 or i == 2 or i == 3);
    try std.testing.expectEqual(Counts{ .queued = 1, .running = 3, .succeeded = 1, .failed = 1, .cancelled = 1 }, before);
    var after: Counts = .{};
    for (statuses, 0..) |status, i| after.observe(status, i == 1 or i == 2);
    try std.testing.expectEqual(Counts{ .queued = 1, .running = 2, .succeeded = 2, .failed = 1, .cancelled = 1 }, after);
}
