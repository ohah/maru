//! 사용자가 부르지 않았는데 뜨는 알림 — **치던 글을 삼키지 않는다**(docs/key-input-and-shortcuts.md 「조용한 알림」).
//!
//! 보통 알림은 아무 키로나 닫히고 그 키를 먹는다. 사용자가 방금 한 일의 답이면 괜찮지만, 접속이 끝나며 뜨는 알림은 치던 글의 한 글자를 먹었다.
//! 여기 것은 손이 멈춘 뒤에 뜨고, 글자를 치면 닫히면서 그 글자를 원래 갈 곳으로 보낸다. Esc·Enter 는 보통 알림처럼 닫기만 한다 — 닫으려고 누른 키가
//! 에이전트를 멈추거나 쓰다 만 글을 보내면 안 된다.

const maru = @import("maru");
const AppSession = @import("../app_session.zig").AppSession;
const input_ops = @import("input.zig");

/// 마지막으로 친 뒤 이만큼 지나야 띄운다 — 치는 중에 뜨면 읽기도 전에 다음 글자가 닫는다.
pub const settle_ms = 2_000;

pub const State = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,
    typed_ms: u64 = 0,
};

/// 띄울 것을 맡긴다. 하나만 들고 새것이 이긴다.
pub fn show(self: *AppSession, key: maru.i18n.Key, args: []const maru.i18n.Arg) void {
    self.quiet_notice.len = maru.i18n.format(&self.quiet_notice.buf, maru.i18n.t(key), args).len;
}

/// 손이 멈췄고 밀어낼 창이 없으면 띄운다(tick 마다).
pub fn tick(self: *AppSession) void {
    const state = &self.quiet_notice;
    if (state.len == 0 or self.chrome_host.notice.open or self.responseWouldDisplaceOverlay()) return;
    if (self.awakeMs() -| state.typed_ms < settle_ms or input_ops.imeComposingActive(self)) return;
    self.showNotice(state.buf[0..state.len]);
    self.chrome_host.notice.quiet = true;
    state.len = 0;
}

/// 입력기가 글자를 냈다 — 떠 있으면 비켜 준다. 이 키의 입력 대상은 알림이 떠 있는 동안 정하지 못했으므로 다시 정한다.
pub fn yield(self: *AppSession, text: []const u8) void {
    const notice = &self.chrome_host.notice;
    if (text.len == 0 or !notice.open or !notice.quiet) return;
    notice.dismiss();
    self.metal_dirty = true;
    if (self.ime_active and self.ime_terminal_target_id == null) input_ops.imeBegin(self);
}
