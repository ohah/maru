//! Declared task targets. Native scheduling additionally resolves sibling Terms
//! to the same actual pane, and verifies persistent identities after restore.
const std = @import("std");
pub const max_targets = 16;
/// Correlation data for native rebinding, never a role or input credential.
pub const RuntimeKey = struct {
    host: [32]u8,
    id: [32]u8,
    pub fn eql(a: RuntimeKey, b: RuntimeKey) bool {
        return std.mem.eql(u8, &a.host, &b.host) and std.mem.eql(u8, &a.id, &b.id);
    }
    pub fn valid(self: RuntimeKey) bool {
        for (self.host ++ self.id) |ch| if (!std.ascii.isHex(ch)) return false;
        return true;
    }
};
pub const Scope = struct {
    ids: [max_targets]u64 = @splat(0),
    len: u8 = 0,
    // A new GUI cannot reuse raw surface numbers. Native recovery must either
    // match these runtime keys or leave this task waiting for target selection.
    epoch: [32]u8 = @splat(0),
    // Immutable selector provenance is separate from the rebinding epoch. A
    // sibling's persistent anchor may survive a nonpersistent original selector.
    selector_epoch: [32]u8 = @splat(0),
    runtimes: [max_targets]?RuntimeKey = @splat(null),
    // Resolved pane identities belong only to this GUI epoch. Selectors remain
    // immutable for deduplication; sibling terminal tabs share one resource.
    resources: [max_targets]u64 = @splat(0),
    resource_len: u8 = 0,
    /// Any surviving persistent Term in each resource can anchor GUI recovery.
    /// These may change at checkpoint without changing request deduplication.
    anchors: [max_targets]?RuntimeKey = @splat(null),
    /// No explicit target means exclusive app-wide work, preserving serial callers.
    pub fn exclusive(self: Scope) bool {
        return self.len == 0;
    }
    pub fn list(self: *const Scope) []const u64 {
        return self.ids[0..self.len];
    }
    pub fn init(ids: []const u64) !Scope {
        if (ids.len > max_targets) return error.TooManyTargets;
        var result: Scope = .{ .len = @intCast(ids.len) };
        @memcpy(result.ids[0..ids.len], ids);
        std.mem.sort(u64, result.ids[0..ids.len], {}, std.sort.asc(u64));
        if (!result.valid()) return error.InvalidTargets;
        return result;
    }
    pub fn valid(self: Scope) bool {
        if (self.len > max_targets or self.resource_len > self.len) return false;
        for (self.resources, 0..) |id, i| {
            if (i >= self.resource_len) {
                if (id != 0) return false;
            } else if (id == 0 or (i != 0 and id <= self.resources[i - 1])) return false;
        }
        const unset = std.mem.allEqual(u8, &self.epoch, 0);
        if (!unset) for (self.epoch) |ch| {
            if (!std.ascii.isHex(ch)) return false;
        };
        const selector_unset = std.mem.allEqual(u8, &self.selector_epoch, 0);
        if (!selector_unset) for (self.selector_epoch) |ch| {
            if (!std.ascii.isHex(ch)) return false;
        };
        if (self.len == 0 and (!unset or !selector_unset)) return false;
        if (self.resource_len != 0 and unset) return false;
        for (self.anchors, 0..) |anchor, i| if (anchor) |key| {
            if (i >= self.resource_len or !key.valid()) return false;
            for (self.anchors[0..i]) |previous| if (previous) |other| {
                if (key.eql(other)) return false;
            };
        };
        for (self.runtimes, 0..) |runtime, i| if (runtime) |key| {
            if (i >= self.len or !key.valid()) return false;
            for (self.runtimes[0..i]) |previous| if (previous) |other| {
                if (key.eql(other)) return false;
            };
        };
        for (self.ids, 0..) |id, i| {
            if (i >= self.len) {
                if (id != 0) return false;
                continue;
            }
            if (id == 0 or id > 9_007_199_254_740_991 or (i != 0 and id <= self.ids[i - 1])) return false;
        }
        return true;
    }
    fn selectorEpoch(self: Scope) [32]u8 {
        return if (std.mem.allEqual(u8, &self.selector_epoch, 0)) self.epoch else self.selector_epoch;
    }
    pub fn eql(a: Scope, b: Scope) bool {
        if (!a.valid() or !b.valid() or a.len != b.len) return false;
        for (0..a.len) |i| {
            const found = for (0..b.len) |j| {
                if (a.runtimes[i] != null and b.runtimes[j] != null) {
                    if (a.runtimes[i].?.eql(b.runtimes[j].?)) break true;
                } else if (a.ids[i] == b.ids[j] and std.mem.eql(u8, &a.selectorEpoch(), &b.selectorEpoch())) break true;
            } else false;
            if (!found) return false;
        }
        return true;
    }
    pub fn conflicts(a: Scope, b: Scope) bool {
        if (!a.valid() or !b.valid() or a.exclusive() or b.exclusive() or !std.mem.eql(u8, &a.epoch, &b.epoch)) return true;
        // Never compare unresolved surface IDs against verified pane IDs.
        if ((a.resource_len == 0) != (b.resource_len == 0)) return true;
        const left = if (a.resource_len != 0) a.resources[0..a.resource_len] else a.ids[0..a.len];
        const right = if (b.resource_len != 0) b.resources[0..b.resource_len] else b.ids[0..b.len];
        var i: usize = 0;
        var j: usize = 0;
        while (i < left.len and j < right.len) {
            if (left[i] == right[j]) return true;
            if (left[i] < right[j]) i += 1 else j += 1;
        }
        return false;
    }
};
test "agent hub target scopes canonicalize and retain an exclusive fallback" {
    const a = try Scope.init(&.{ 9, 1 });
    const b = try Scope.init(&.{ 1, 9 });
    try std.testing.expect(a.eql(b));
    try std.testing.expect(a.conflicts(try Scope.init(&.{9})));
    try std.testing.expect(!a.conflicts(try Scope.init(&.{2})));
    try std.testing.expect(a.conflicts(.{}));
    try std.testing.expectError(error.InvalidTargets, Scope.init(&.{ 1, 1 }));
    try std.testing.expectError(error.InvalidTargets, Scope.init(&.{0}));
}

test "agent hub pane locks conflict across sibling surfaces and fail closed when unresolved" {
    var a = try Scope.init(&.{1});
    a.epoch = @splat('a');
    a.resources[0] = 7;
    a.resource_len = 1;
    var b = try Scope.init(&.{2});
    b.epoch = a.epoch;
    b.resources[0] = 7;
    b.resource_len = 1;
    try std.testing.expect(a.conflicts(b));
    b.resources[0] = 8;
    try std.testing.expect(!a.conflicts(b));
    b.resource_len = 0;
    b.resources[0] = 0;
    try std.testing.expect(a.conflicts(b));
    // Resolving a selector does not change the identity of a submitted request.
    var same = try Scope.init(&.{1});
    same.epoch = a.epoch;
    try std.testing.expect(a.eql(same));
    var rebound = a;
    rebound.selector_epoch = a.epoch;
    rebound.epoch = @splat('b');
    try std.testing.expect(a.eql(rebound));
    try std.testing.expect(a.conflicts(rebound));
    a.epoch = @splat(0);
    try std.testing.expect(!a.valid());
}
