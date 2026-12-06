//! GUI-local pane resources are resolved from live topology. Saved numeric IDs
//! never become authority in a new GUI; only host/runtime identities may rebind.
const std = @import("std");
const maru = @import("maru");
const root = @import("app_session.zig");
const term_ops = @import("app_session/term.zig");
const Scope = maru.session.agent_hub.Scope;
const RuntimeKey = @import("maru").session.agent_hub_persist.Runtime;
var next_pane: u64 = 1;
var cached_epoch: ?[32]u8 = null;

pub fn epoch() ![32]u8 {
    if (cached_epoch) |value| return value;
    // GUI image generation, not process birth: exec can retain both PID and
    // kernel start time while resetting surface/resource counters. This nonce
    // is correlation data only; live role and runtime proofs remain separate.
    var random: [16]u8 = undefined;
    std.c.arc4random_buf(&random, random.len);
    const value = std.fmt.bytesToHex(random, .lower);
    cached_epoch = value;
    return value;
}
fn paneId(pane: *root.Pane) !u64 {
    if (pane.control_id == 0) {
        if (next_pane == std.math.maxInt(u64)) return error.ResourceIdsExhausted;
        pane.control_id = next_pane;
        next_pane += 1;
    }
    return pane.control_id;
}
fn match(id: u64, term: *root.Term) bool {
    return term.surface.id == id;
}
fn paneFor(id: u64) ?*root.Pane {
    for (root.liveWindows()) |window| {
        if (term_ops.findTermWhere(window, id, match)) |location| return location.pane;
    }
    return null;
}
fn findRuntime(key: anytype, comptime runtimeFor: anytype) ?*root.Pane {
    var found: ?*root.Pane = null;
    for (root.liveWindows()) |window| for (window.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        const actual: RuntimeKey = runtimeFor(window, term);
        if (actual.present and std.mem.eql(u8, &actual.host, &key.host) and std.mem.eql(u8, &actual.id, &key.id)) {
            if (found != null) return null; // Ambiguous metadata is not a rebinding proof.
            found = pane;
        }
    };
    return found;
}
fn addResource(scope: *Scope, pane: *root.Pane) !void {
    const id = try paneId(pane);
    for (scope.resources[0..scope.resource_len]) |existing| if (existing == id) return;
    if (scope.resource_len >= scope.len) return error.InvalidTargets;
    scope.resources[scope.resource_len] = id;
    scope.resource_len += 1;
}
pub fn capture(ids: []const u64, comptime runtimeFor: anytype) !Scope {
    var result = try Scope.init(ids);
    if (result.exclusive()) return result;
    result.epoch = try epoch();
    result.selector_epoch = result.epoch;
    for (result.list(), 0..) |id, index| {
        const pane = paneFor(id) orelse return error.TargetClosed;
        try addResource(&result, pane);
        for (root.liveWindows()) |window| {
            if (term_ops.findTermWhere(window, id, match)) |location| {
                const actual = runtimeFor(window, location.pane.terms.items[location.term_index]);
                if (actual.present) result.runtimes[index] = .{ .host = actual.host, .id = actual.id };
            }
        }
    }
    std.mem.sort(u64, result.resources[0..result.resource_len], {}, std.sort.asc(u64));
    checkpoint(&result, runtimeFor);
    if (!result.valid()) return error.InvalidTargets;
    return result;
}
pub fn checkpoint(scope: *Scope, comptime runtimeFor: anytype) void {
    if (scope.exclusive() or !std.mem.eql(u8, &scope.epoch, &(epoch() catch return))) return;
    for (scope.resources[0..scope.resource_len], 0..) |resource, index| {
        for (root.liveWindows()) |window| for (window.tabs.items) |tab| for (tab.panes.items) |pane| {
            if (pane.control_id != resource) continue;
            // Retain the last known anchor if a pane disappears, so absence
            // cannot erase an active writer's recovery/collision proof.
            for (pane.terms.items) |term| {
                const actual = runtimeFor(window, term);
                if (actual.present) {
                    scope.anchors[index] = .{ .host = actual.host, .id = actual.id };
                    break;
                }
            }
        };
    }
}
pub fn refresh(scope: *Scope, comptime runtimeFor: anytype) bool {
    if (!scope.valid()) return false;
    if (scope.exclusive()) return true;
    const current = epoch() catch return false;
    var result = scope.*;
    result.resources = @splat(0);
    result.resource_len = 0;
    result.anchors = @splat(null);
    // Rebinding updates the resource epoch, not the provenance of original
    // selectors. On every later refresh those old numbers must still resolve
    // through runtime anchors, even if another pane now reuses the same ID.
    const selectors_current = std.mem.allEqual(u8, &scope.selector_epoch, 0) or std.mem.eql(u8, &scope.selector_epoch, &current);
    if (std.mem.eql(u8, &scope.epoch, &current) and selectors_current) {
        for (scope.list()) |id| {
            const pane = paneFor(id) orelse return restoreAnchors(scope, runtimeFor, current);
            addResource(&result, pane) catch return false;
        }
    } else return restoreAnchors(scope, runtimeFor, current);
    std.mem.sort(u64, result.resources[0..result.resource_len], {}, std.sort.asc(u64));
    checkpoint(&result, runtimeFor);
    scope.* = result;
    return true;
}
fn restoreAnchors(scope: *Scope, comptime runtimeFor: anytype, current: [32]u8) bool {
    if (scope.resource_len == 0) return false;
    var result = scope.*;
    if (std.mem.allEqual(u8, &result.selector_epoch, 0)) result.selector_epoch = scope.epoch;
    result.epoch = current;
    result.resources = @splat(0);
    result.resource_len = 0;
    result.anchors = @splat(null);
    for (scope.anchors[0..scope.resource_len]) |anchor| {
        const pane = findRuntime(anchor orelse return false, runtimeFor) orelse return false;
        addResource(&result, pane) catch return false;
    }
    std.mem.sort(u64, result.resources[0..result.resource_len], {}, std.sort.asc(u64));
    checkpoint(&result, runtimeFor);
    if (!result.valid()) return false;
    scope.* = result;
    return true;
}
pub fn allows(scope: Scope, surface: u64) bool {
    if (scope.exclusive()) return true;
    if (!scope.valid() or !std.mem.eql(u8, &scope.epoch, &(epoch() catch return false))) return false;
    const pane = paneFor(surface) orelse return false;
    if (pane.control_id == 0) return false;
    for (scope.resources[0..scope.resource_len]) |resource| if (resource == pane.control_id) return true;
    return false;
}

/// Return live selectors for the locked panes rather than stale saved numbers.
/// Original selectors remain inside Scope solely for request deduplication.
pub fn currentTargets(scope: Scope, allocator: std.mem.Allocator) ![]const u64 {
    if (scope.exclusive()) return &.{};
    if (!scope.valid() or !std.mem.eql(u8, &scope.epoch, &(try epoch()))) return &.{};
    var result: std.ArrayList(u64) = .empty;
    errdefer result.deinit(allocator);
    for (scope.resources[0..scope.resource_len]) |resource| {
        const pane = paneForResource(resource) orelse {
            result.deinit(allocator);
            return &.{};
        };
        const selector = choose: {
            for (scope.list()) |id| for (pane.terms.items) |term| {
                if (term.surface.id == id) break :choose id;
            };
            break :choose pane.activeTerm().surface.id;
        };
        try result.append(allocator, selector);
    }
    return result.toOwnedSlice(allocator);
}

fn paneForResource(resource: u64) ?*root.Pane {
    for (root.liveWindows()) |window| for (window.tabs.items) |tab| for (tab.panes.items) |pane| {
        if (pane.control_id == resource) return pane;
    };
    return null;
}
