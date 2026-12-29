//! 「새 작업」 글 칸의 IME 소유 — 커밋 상자(`scm_commit_ime.zig`)와 같은 틀이다: 조합·범위 교체·되돌리기는 중립
//! `text_field_ime` 가 하고, 여기는 어느 창의 키인지와 글자 위생만 든다.
const std = @import("std");
const maru = @import("maru");
const app = @import("../app_session.zig");
const composer = @import("task_composer.zig");
const model = maru.chrome.components.text_field_ime;
/// 한 비트짜리 자리(50~63)는 다른 입력칸이 다 쓴다 — 두 비트로 겹치지 않게 한다.
const tag: u64 = (@as(u64, 1) << 63) | (@as(u64, 1) << 50);
const sequence_limit: u64 = @as(u64, 1) << 50;
const Owner = struct { lifecycle: u64, surface: u64 };
pub const State = struct {
    /// 창의 셀 격자는 자모를 모으지 못하므로 한글은 완성형으로 든다.
    model: model.State = .{ .normalization = .hangul_nfc },
    observed: ?Owner = null,
    sequence: u64 = 1,
    owner: ?u64 = null,
    lifecycle: u64 = 0,
    touched: bool = false,
    applied: bool = false,
    before_row: usize = 0,
    pub fn deinit(self: *State, a: std.mem.Allocator) void {
        self.model.deinit(a);
    }
};
fn current(self: *app.AppSession) ?Owner {
    const lifecycle = self.chrome_host.task_composer.ime_generation;
    if (!self.surface_initialized or self.tabs.items.len == 0 or self.ime_terminal_target_id != null or
        self.inputFocus() != .task_composer or lifecycle == std.math.maxInt(u64)) return null;
    return .{ .lifecycle = lifecycle, .surface = @import("pane.zig").activePane(self).activeTerm().surfaceId() };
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
    return self.task_composer_ime.model.projection(self.allocator, &self.chrome_host.task_composer.field);
}
pub fn insert(self: *app.AppSession, bytes: []const u8, replacement: ?model.Range) bool {
    if (stale(self)) return true;
    if (self.ime_terminal_target_id != null or self.inputFocus() != .task_composer) return false;
    _ = generation(self) orelse return true;
    const s = &self.task_composer_ime;
    if (self.ime_active) s.touched = true;
    const clean = maru.session.scm_commit_text.sanitizeOwned(self.allocator, bytes) catch {
        _ = s.model.reject();
        return true;
    };
    defer self.allocator.free(clean);
    // 걸러져 빈 글이 됐을 때 고른 글을 지우는 일이 되면 안 된다.
    if (clean.len == 0 and (bytes.len != 0 or replacement == null)) return true;
    if (!s.model.in_key) composer.remember(self);
    if (s.model.insert(self.allocator, &self.chrome_host.task_composer.field, clean, replacement)) {
        if (self.ime_active) s.applied = true;
        composer.textChanged(self);
    }
    return true;
}
pub fn marked(self: *app.AppSession, bytes: []const u8, selected: model.Range, replacement: ?model.Range) bool {
    if (stale(self)) return true;
    if (self.ime_terminal_target_id != null or self.inputFocus() != .task_composer) return false;
    _ = generation(self) orelse return true;
    const s = &self.task_composer_ime;
    if (self.ime_active) s.touched = true;
    if (s.model.marked(self.allocator, &self.chrome_host.task_composer.field, bytes, selected, replacement)) {
        if (self.ime_active) {
            s.applied = true;
            if (bytes.len > 0) self.ime_had_marked = true;
        }
        composer.textChanged(self);
    }
    return true;
}
pub fn begin(self: *app.AppSession) void {
    finish(self);
    const s = &self.task_composer_ime;
    s.owner = generation(self);
    if (s.owner == null) return;
    s.lifecycle = self.chrome_host.task_composer.ime_generation;
    composer.remember(self);
    s.before_row = self.chrome_host.task_composer.first_row;
    s.model.begin(self.allocator, &self.chrome_host.task_composer.field);
}
pub fn finish(self: *app.AppSession) void {
    const s = &self.task_composer_ime;
    if (s.model.in_key and s.model.context.value.pending) s.model.context.value.valid = false;
    s.model.finish(self.allocator);
    s.owner = null;
    s.touched = false;
    s.applied = false;
}
pub fn end(self: *app.AppSession, event: ?maru.terminal.KeyEvent) bool {
    const s = &self.task_composer_ime;
    const picker = &self.chrome_host.task_composer;
    if (s.owner == null) return self.ime_terminal_target_id == null and self.inputFocus() == .task_composer and generation(self) == null;
    if (generation(self) == null) {
        // 창이 닫혔어도 글은 같은 글이다 — 거절된 조합만 되돌린다.
        if (s.model.rejected and s.lifecycle == picker.ime_generation) _ = s.model.finishKey(self.allocator, &picker.field, null, true, false);
        s.model.context.value.valid = false;
        return true;
    }
    const rejected = s.model.rejected;
    const had_commit = s.model.context.value.pending and !rejected;
    const key: ?model.Key = if (event) |e| switch (e.key) {
        .enter => .enter,
        .backspace => .backspace,
        else => .other,
    } else null;
    const consumed = s.model.finishKey(self.allocator, &picker.field, key, s.touched, self.ime_did_delete);
    if (rejected) {
        picker.first_row = s.before_row;
        self.metal_dirty = true;
    } else if (s.applied or consumed and self.ime_did_delete) composer.textChanged(self);
    if (!rejected) composer.remember(self);
    // 글자를 확정시킨 화살표는 이어서 그 동작도 한다. Enter 는 확정만 한다 — 시작은 한 번 더 눌러야 한다.
    if (had_commit) if (event) |e| if (app.AppSession.shouldReplayAfterCommit(e, false)) {
        _ = self.handleKeyEvent(e) catch {};
    };
    return consumed;
}
pub fn commitAll(self: *app.AppSession) bool {
    const s = &self.task_composer_ime;
    const field = &self.chrome_host.task_composer.field;
    if (s.model.rejected or stale(self)) return false;
    // 확정할 것이 없으면 건드리지 않는다 — 다시 쓰면 거꾸로 고른 선택의 방향이 뒤집힌다.
    if (field.preedit.items.len == 0 and !s.model.context.value.pending) return true;
    if (!s.model.commitAll(self.allocator, field)) return false;
    composer.textChanged(self);
    return true;
}
