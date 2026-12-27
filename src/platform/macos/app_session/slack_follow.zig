//! Slack 화면 따라가기 — 에이전트가 MCP 로 읽은 Slack 자리를 maru 의 Slack 탭에 보인다. 판단은 L2 `slack_follow` 가 한다.
//! 계약: docs/slack-follow.md.
//!
//! **Slack 화면은 앱에 하나다**(사용자 결정 2026-12-27: 제 워크스페이스에 따로 둔다). 사람이 터미널 옆이나 다른 창으로 옮겨 두면 거기 것을 쓴다.

const maru = @import("maru");
const root = @import("../app_session.zig");
const pane_ops = @import("pane.zig");
const tab_ops = @import("tab.zig");
const web_ops = @import("web.zig");
const web_osr = @import("../web_osr.zig");
const AppSession = root.AppSession;
const Term = root.Term;
const HookSlot = maru.session.session_model.HookSlot;
const follow = maru.session.slack_follow;

/// 읽은 자리 하나. 창 어디든 Slack 탭을 든 쪽이 가져간다. 여럿이면 마지막 것만 남는다.
const Request = struct {
    target: follow.Target,
    /// 읽은 에이전트가 있는 창 — 아무도 Slack 탭이 없으면 이 창이 연다. 견주기만 하고 따라가지 않는다(그사이 닫혔을 수 있다).
    origin: *const AppSession,
    /// 없으면 열어도 되는가.
    may_open: bool,
    asked_ms: i64,
};

var request: ?Request = null;

/// 다른 창이 제 Slack 탭으로 가져갈 틈. 모든 창의 tick 은 한 스레드에서 차례로 돈다.
const grace_ms: i64 = 300;
/// 이만큼 열지 못했으면(대화상자가 떠 있다) 잊는다 — 한참 뒤에 불쑥 나타나지 않게.
const stale_ms: i64 = 30_000;

/// 훅 이벤트 하나를 본다. 여기서는 적기만 한다 — 부른 쪽이 탭 목록을 돌고 있어 탭을 열 수 없다.
pub fn note(self: *AppSession, slot: *HookSlot, ev: maru.session.agent_hook_event.Event, now_ms: i64) void {
    // 따라잡는 기록은 지난 일이다 — 앱을 켤 때마다 어제 읽은 스레드가 뜨면 안 된다.
    if (!self.loaded_config.config.agent.slack_follow or slot.backlog_catchup or ev.kind != .pre_tool_use) return;
    if (!web_osr.enabled()) return;
    const target = follow.Target.fromTool(ev.tool_name, ev.tool_channel, ev.tool_message_ts) orelse return;
    // 이 턴에 이미 보였는데 탭이 없으면 사람이 닫은 것이다. 스레드를 읽을 때마다 되살아나지 않게 다음 턴까지 쉰다.
    const first = slot.slack_turn == null or slot.slack_turn.? != slot.turn_seq;
    slot.slack_turn = slot.turn_seq;
    request = .{
        .target = target,
        .origin = self,
        .may_open = first or (request != null and request.?.may_open),
        .asked_ms = now_ms,
    };
}

/// 창 tick — 읽은 자리를 Slack 탭에 넘기고(없으면 연다), **보이는** Slack 탭을 옮긴다. 가려진 탭은 보일 때 옮긴다: 보는 사람이 없는데
/// 옮기면 Slack 은 그 채널을 읽은 것으로 친다.
pub fn tick(self: *AppSession, now_ms: i64) void {
    if (request) |asked| take(self, asked, now_ms);
    if (self.tabs.items.len == 0) return;
    for (tab_ops.activeTab(self).panes.items) |pane| {
        if (pane.active_term >= pane.terms.items.len) continue;
        const page = pane.activeTerm();
        if (page.slack.pending == null and (!page.slack.mine or page.slack.reached)) continue;
        if (!web_ops.isOsrTerm(page)) continue;
        if (!self.loaded_config.config.agent.slack_follow) {
            page.slack.pending = null;
            continue;
        }
        // 되살린 탭은 처음 보일 때 불러오기 시작한다. 그 전에 옮기면 옛 주소가 뒤따라 덮는다.
        if (page.pending_url != null) continue;
        const sid = page.surfaceId();
        var buf: [follow.max_url]u8 = undefined;
        const url = page.slack.step(addressOf(self, page), now_ms, self.osr_key_target == sid, &buf) orelse continue;
        web_osr.navigate(self.allocator, sid, url);
    }
}

fn take(self: *AppSession, asked: Request, now_ms: i64) void {
    if (pageIn(self)) |page| {
        page.slack.pending = asked.target;
        request = null;
        return;
    }
    const waited = now_ms -| asked.asked_ms;
    if (asked.origin != self or waited < grace_ms) return;
    if (!asked.may_open or waited > stale_ms or self.tabsBlocked()) {
        request = null;
        return;
    }
    // 워크스페이스가 늘면 사람이 고르거나 끌던 자리가 밀린다 — 끝날 때까지 기다린다.
    if (self.anyModalOverlayOpen() or self.osr_dialog != null or self.pointer_gesture_owner != .none or pane_ops.dividerCaptureActive(self)) return;
    request = null;
    const page = tab_ops.insertBrowserWorkspace(self, "Slack", follow.home) catch return;
    page.slack = .{ .mine = true, .pending = asked.target };
}

/// 이 창의 Slack 탭 — 사람이 연 것이어도 쓴다. 둘 이상이면 지금 보이는 것이 먼저다.
fn pageIn(self: *AppSession) ?*Term {
    var hidden: ?*Term = null;
    for (self.tabs.items, 0..) |tab, index| for (tab.panes.items) |pane| for (pane.terms.items, 0..) |term, at| {
        if (!web_ops.isOsrTerm(term) or !term.slack.holds(addressOf(self, term))) continue;
        if (index == self.app_window.active_tab and at == pane.active_term) return term;
        if (hidden == null) hidden = term;
    };
    return hidden;
}

/// 지금 주소. 아직 불러오지 않은 탭(되살린 탭·막 연 탭)은 갈 주소다.
fn addressOf(self: *AppSession, term: *Term) []const u8 {
    if (web_ops.webNavState(self, term.surfaceId())) |nav| if (nav.url.len != 0) return nav.url;
    return term.pending_url orelse "";
}

/// 시험 전용: 앞 시험이 남긴 것을 잊는다.
pub fn testForget() void {
    if (!@import("builtin").is_test) @compileError("test only");
    request = null;
}
