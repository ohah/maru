//! 「새 작업」 입력칸의 IME 소유 — `trust_picker_ime.zig` 와 같은 틀이다. 글이 필터가 아니라 할 일이라
//! 확정해도 방법 줄과 고른 줄을 건드리지 않는 것만 다르다.
const std = @import("std");
const maru = @import("maru");
const app = @import("../app_session.zig");
const model = maru.chrome.components.overlay_input_ime;
/// 한 비트짜리 자리(50~63)는 다른 입력칸이 다 쓴다 — 두 비트로 겹치지 않게 한다.
const tag: u64 = (@as(u64, 1) << 63) | (@as(u64, 1) << 50);
const sequence_limit: u64 = @as(u64, 1) << 50;
const Owner = struct { lifecycle: u64, surface: u64 };
pub const State = struct {
    transaction: model.Transaction = .{},
    observed: ?Owner = null,
    sequence: u64 = 1,
    owner: ?u64 = null,
    lifecycle: u64 = 0,
    pub fn deinit(self: *State, a: std.mem.Allocator) void {
        self.transaction.finish(a);
    }
};
fn current(self: *app.AppSession) ?Owner {
    if (!self.surface_initialized or self.tabs.items.len == 0 or self.ime_terminal_target_id != null or
        self.inputFocus() != .task_composer or self.chrome_host.task_composer.ime_generation == std.math.maxInt(u64)) return null;
    return .{ .lifecycle = self.chrome_host.task_composer.ime_generation, .surface = @import("pane.zig").activePane(self).activeTerm().surfaceId() };
}
pub fn generation(self: *app.AppSession) ?u64 {
    const s = &self.task_composer_ime;
    const value = current(self);
    if (!std.meta.eql(value, s.observed)) {
        s.sequence +|= 1;
        s.observed = value;
    }
    if (value == null or s.sequence >= sequence_limit) return null;
    const token = tag | s.sequence;
    if (s.owner) |pin| if (pin != token) return null;
    return token;
}
pub fn stale(self: *app.AppSession) bool {
    return self.task_composer_ime.owner != null and generation(self) == null;
}
pub fn projection(self: *app.AppSession) ?*maru.inline_text_input.DynamicContext {
    _ = generation(self) orelse return null;
    return self.chrome_host.task_composer.range_ime.sync(self.allocator, &self.chrome_host.task_composer.input);
}
fn rollback(self: *app.AppSession) void {
    const p = &self.chrome_host.task_composer;
    self.task_composer_ime.transaction.rejected = true;
    p.range_ime.rollback(self.allocator, &p.input, &self.task_composer_ime.transaction);
}
fn settle(self: *app.AppSession, event: ?maru.terminal.KeyEvent) bool {
    const s = &self.task_composer_ime;
    const p = &self.chrome_host.task_composer;
    const key: ?model.Key = if (event) |e| switch (e.key) {
        .enter => .enter,
        .backspace => .backspace,
        else => .other,
    } else null;
    const result = p.range_ime.finishKey(self.allocator, &p.input, &s.transaction, key, self.ime_did_delete);
    if (result.changed) self.resetCursorBlink();
    self.metal_dirty = true;
    return result.consumed or s.transaction.rejected;
}
pub fn insert(self: *app.AppSession, bytes: []const u8, replacement: ?model.Range) bool {
    if (stale(self)) return true;
    if (self.ime_terminal_target_id != null or self.inputFocus() != .task_composer) return false;
    _ = generation(self) orelse return true;
    const p = &self.chrome_host.task_composer;
    if (!self.ime_active) self.task_composer_ime.transaction.begin(self.allocator, &p.range_ime, &p.input);
    _ = p.range_ime.insert(self.allocator, &p.input, bytes, replacement, &self.task_composer_ime.transaction);
    if (!self.ime_active) {
        defer finish(self);
        _ = settle(self, null);
    }
    self.metal_dirty = true;
    return true;
}
pub fn marked(self: *app.AppSession, bytes: []const u8, selected: model.Range, replacement: ?model.Range) bool {
    if (stale(self)) return true;
    if (self.ime_terminal_target_id != null or self.inputFocus() != .task_composer) return false;
    _ = generation(self) orelse return true;
    const p = &self.chrome_host.task_composer;
    if (!self.ime_active) self.task_composer_ime.transaction.begin(self.allocator, &p.range_ime, &p.input);
    _ = p.range_ime.marked(self.allocator, &p.input, bytes, selected, replacement, &self.task_composer_ime.transaction);
    if (!self.ime_active) {
        defer finish(self);
        _ = settle(self, null);
    }
    if (self.ime_active) {
        self.ime_marked_changed = true;
        if (bytes.len > 0) self.ime_had_marked = true;
    }
    self.metal_dirty = true;
    return true;
}
pub fn begin(self: *app.AppSession) void {
    finish(self);
    self.task_composer_ime.owner = generation(self);
    if (self.task_composer_ime.owner == null) return;
    self.task_composer_ime.lifecycle = self.chrome_host.task_composer.ime_generation;
    self.task_composer_ime.transaction.begin(self.allocator, &self.chrome_host.task_composer.range_ime, &self.chrome_host.task_composer.input);
}
pub fn finish(self: *app.AppSession) void {
    const s = &self.task_composer_ime;
    if (s.transaction.active and self.chrome_host.task_composer.range_ime.context.value.pending) self.chrome_host.task_composer.range_ime.invalidate();
    s.transaction.finish(self.allocator);
    s.owner = null;
}
pub fn end(self: *app.AppSession, event: ?maru.terminal.KeyEvent) bool {
    if (self.task_composer_ime.owner == null) return self.ime_terminal_target_id == null and self.inputFocus() == .task_composer and generation(self) == null;
    if (generation(self) == null) {
        if (self.task_composer_ime.lifecycle == self.chrome_host.task_composer.ime_generation) rollback(self);
        self.chrome_host.task_composer.range_ime.invalidate();
        return true;
    }
    return settle(self, event);
}
pub fn commitAll(self: *app.AppSession) bool {
    const s = &self.task_composer_ime;
    const p = &self.chrome_host.task_composer;
    if (s.transaction.rejected or stale(self)) return false;
    if (p.input.preedit.items.len == 0 and !p.range_ime.context.value.pending) return true;
    const outside = !s.transaction.active;
    if (outside) s.transaction.begin(self.allocator, &p.range_ime, &p.input);
    defer if (outside) finish(self);
    if (s.transaction.rejected) return false;
    _ = p.range_ime.commitAll(self.allocator, &p.input) orelse {
        rollback(self);
        return false;
    };
    self.metal_dirty = true;
    return true;
}
