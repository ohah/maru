//! 서비스 화면 — Slack · Notion · Jira · GitHub 를 사이드바 위 아이콘으로 여는 전용 브라우저 화면. 계약: docs/service-views.md.
//!
//! 워크스페이스 목록과 작업 목록에는 서지 않는다(사용자 결정 2026-12-28). 에이전트 전용 화면과 같은 자리(탭 배열의 맨 뒤)에 살고, 돌아갈
//! 워크스페이스도 같은 규칙으로 고른다(`agent_view.zig`). 무엇을 읽었고 어디로 갈지는 L2 `session/service_view.zig` 가 정한다.

const std = @import("std");
const maru = @import("maru");
const root = @import("../app_session.zig");
const agent_view = @import("agent_view.zig");
const header = @import("inspector_sidebar_header.zig");
const layout_math = root.layout_math;
const pane_ops = @import("pane.zig");
const sidebar_ops = @import("sidebar.zig");
const tab_ops = @import("tab.zig");
const term_ops = @import("term.zig");
const web_ops = @import("web.zig");
const web_osr = @import("../web_osr.zig");
const AppSession = root.AppSession;
const Pane = root.Pane;
const Tab = root.Tab;
const Term = root.Term;
const view_rules = maru.session.service_view;
const Place = view_rules.Place;
const Service = view_rules.Service;
const Region = maru.chrome.components.sidebar.HeaderRegion;

/// 에이전트가 읽었고 아직 보이지 않은 자리. 앱에 서비스마다 하나다 — 여럿이 읽으면 마지막 것만 남고, 그 화면을 먼저 보이는 창이 가져간다.
var inbox: std.EnumArray(Service, ?Place) = .initFill(null);

/// 헤더 아이콘 사이의 칸 수(종 · ◧ · ⚙ · + 와 같은 리듬).
const icon_pitch: u32 = 3;

fn jiraSetting(self: *const AppSession) []const u8 {
    return self.loaded_config.config.sidebar.jira;
}

/// 그 아이콘을 켰는가.
pub fn enabled(self: *const AppSession, service: Service) bool {
    const sidebar = &self.loaded_config.config.sidebar;
    return switch (service) {
        .slack => sidebar.slack,
        .notion => sidebar.notion,
        .jira => view_rules.jiraSite(sidebar.jira) != null,
        .github => sidebar.github,
    };
}

/// 이 탭이 서비스 화면으로 남는가. 아이콘을 껐거나, 터미널·편집기가 섞였거나, 같은 화면이 이 창에 또 있으면(창을 합쳤다) 닿을 길이 없어지므로 보통
/// 워크스페이스로 목록에 나온다(`agent_view.enforceSuffix` 가 옮긴다).
pub fn stays(self: *const AppSession, tab: *Tab) bool {
    const view = tab.service orelse return false;
    if (!enabled(self, view.service)) return false;
    if (find(self, view.service) != tab) return false;
    for (tab.panes.items) |pane| for (pane.terms.items) |term| if (!web_ops.isBrowserTerm(term)) return false;
    return true;
}

/// 이 워크스페이스를 닫으면 서비스 화면만 남는가(하나뿐이어도 참이다). 그것은 목록에 서지 않아 사람에게는 빈 창이다 — 창을 닫는다.
pub fn lastWorkspace(self: *const AppSession, index: usize) bool {
    for (self.tabs.items, 0..) |tab, at| if (at != index and tab.service == null) return false;
    return true;
}

/// 워크스페이스가 하나도 없는가(서비스 화면만 남았다).
pub fn empty(self: *const AppSession) bool {
    return lastWorkspace(self, self.tabs.items.len);
}

/// 두 창을 합치기 전에, 받는 창에 이미 있는 서비스 화면을 닫는다 — 둘이면 하나는 목록에 나온다. 그 화면에서 연 다른 탭이 있으면 닫지 않는다.
pub fn dropDuplicates(src: *AppSession, dst: *const AppSession) void {
    var at = src.tabs.items.len;
    while (at > 0) {
        at -= 1;
        const tab = src.tabs.items[at];
        const view = tab.service orelse continue;
        if (find(dst, view.service) == null or lastWorkspace(src, at)) continue;
        if (tab.panes.items.len == 1 and tab.panes.items[0].terms.items.len == 1) tab_ops.closeTab(src, at);
    }
}

fn find(self: *const AppSession, service: Service) ?*Tab {
    for (self.tabs.items) |tab| if (tab.service) |view| if (view.service == service) return tab;
    return null;
}

/// 지금 보이는 서비스 화면.
fn shown(self: *const AppSession) ?*Tab {
    if (self.app_window.active_tab >= self.tabs.items.len) return null;
    const tab = self.tabs.items[self.app_window.active_tab];
    return if (tab.service != null) tab else null;
}

/// 서비스 화면에 들어서면 사이드바를 접고, 나오면 다시 편다(`sidebar.fold-for-services`). 보이는 탭이 바뀐 뒤 그 탭의 크기를 맞추기 전에 부른다. 폭이 바뀌었으면 참.
///
/// 가려진 터미널은 건드리지 않는다 — 접힌 폭으로 맞췄다가 되돌리면 뒤에서 도는 프로그램이 누를 때마다 두 번 다시 그린다. 보통 탭은 보일 때 제 크기를
/// 맞추고(`switchTab`), 그 전에 사이드바가 돌아온다. 이미 접혀 있던 사이드바와 보는 동안 사람이 편 사이드바는 그대로 둔다 — 편 것은
/// 아이콘을 누르면 다시 접는다(`press`).
pub fn settle(self: *AppSession) bool {
    const inside = shown(self) != null;
    const entered = inside and !self.service_shown;
    self.service_shown = inside;
    const wanted = self.loaded_config.config.sidebar.fold_for_services;
    if (entered) {
        self.service_folded = wanted and !self.sidebar_collapsed and sidebar_ops.setCollapsed(self, true);
        return self.service_folded;
    }
    if (!self.service_folded or (inside and wanted)) return false;
    self.service_folded = false;
    return self.sidebar_collapsed and sidebar_ops.setCollapsed(self, false);
}

/// 탭은 그대로인데 사이드바의 폭만 바뀌었다 — 보이는 탭의 크기를 맞추고 다시 그린다.
fn refit(self: *AppSession) void {
    pane_ops.resizeTabPanes(self, tab_ops.activeTab(self));
    pane_ops.recomputeActivePaneRect(self);
    sidebar_ops.rebuildSidebar(self) catch {};
    self.metal_dirty = true;
}

/// 아이콘을 눌렀다 — 그 화면으로 가고(없으면 만든다) 사이드바를 접는다. 이미 접힌 채 보고 있으면 보던 워크스페이스로 돌아가되, 그사이 에이전트가 읽은 자리가
/// 있으면 먼저 그리로 간다.
pub fn press(self: *AppSession, service: Service) void {
    if (self.tabsBlocked() or !enabled(self, service)) return;
    const waiting = inbox.get(service) != null;
    // 누름은 늘 새로 들어서는 것으로 센다 — 보는 동안 사람이 편 사이드바도 접는다(사용자 결정 2026-12-28).
    if (!self.sidebar_collapsed) self.service_shown = false;
    if (shown(self)) |tab| if (tab.service.?.service == service) {
        // 이미 가려던 중이면(로그인을 기다린다) 두 번째 누름은 돌아가는 것이다 — 아니면 로그인 화면에서 나갈 수 없다.
        const going = waiting and !tab.service.?.entering;
        if (going) enter(self, tab);
        // 펴 둔 사이드바를 접는 것도 누름 한 번이다 — 돌아가는 것은 그다음 누름이다.
        if (settle(self)) refit(self) else if (!going) _ = agent_view.hide(self) catch false;
        return;
    };
    const tab = find(self, service) orelse (create(self, service) catch return) orelse return;
    if (!reveal(self, tab)) return;
    if (inbox.get(service) != null) enter(self, tab);
}

fn reveal(self: *AppSession, tab: *Tab) bool {
    return tab_ops.switchTab(self, std.mem.indexOfScalar(*Tab, self.tabs.items, tab) orelse return false);
}

/// 사람이 누른 링크가 다른 서비스의 자리면 그 서비스의 화면에서 연다(없으면 만든다). 거짓이면 아무것도 하지 않았다 — 부른 쪽이 하던 대로 연다.
/// `from` 은 링크가 있던 서비스 화면이다: 제 링크는 거기서 하던 대로 연다. 터미널과 문서의 링크는 null 이다.
pub fn openLink(self: *AppSession, from: ?Service, url: []const u8) bool {
    const service = view_rules.linkTo(url, jiraSetting(self)) orelse return false;
    if (service == from or !enabled(self, service) or self.tabsBlocked()) return false;
    if (!web_osr.enabled() or !web_ops.osrTakesLinks()) return false;
    if (find(self, service)) |tab| {
        if (shown(self) != tab and !reveal(self, tab)) return false;
        // 누른 링크가 먼저다 — 에이전트가 읽은 자리로 가려던 중이었어도 점만 남긴다.
        tab.service.?.entering = false;
        return web_ops.routeLinkToOsrTab(self, front(self, tab), url) == .opened;
    }
    const tab = tab_ops.createServiceTab(self, .{ .service = service }, url) catch return false;
    return reveal(self, tab);
}

/// 서비스 화면의 페이지가, 사람이 누른 링크를 새 탭이 아니라 **제자리에서** 열어 다른 서비스로 갔는가(Jira 본문의 Notion 링크가 그렇다, 실측
/// 2026-12-28). 새 주소 `to` 를 적기 전에 부른다. 저절로 간 것 · 에이전트가 누른 것 · 그 화면에 연 다른 탭의 일은 아니다.
pub fn strays(self: *AppSession, tab: *Tab, term: *Term, to: []const u8) bool {
    const view = tab.service orelse return false;
    if (shown(self) != tab) return false;
    const service = view_rules.linkTo(to, jiraSetting(self)) orelse return false;
    return service != view.service and view_rules.owns(view.service, addressOf(self, term), jiraSetting(self)) and
        web_osr.pressedLately(term.surfaceId(), @intCast(root.monotonicMs()));
}

/// 그 페이지(`strays`)를 갈 화면에서 열고, 떠난 화면은 보던 자리로 되돌린다.
pub fn sendOver(self: *AppSession, surface_id: u64) void {
    const tab = shown(self) orelse return;
    const nav = web_ops.webNavState(self, surface_id) orelse return;
    if (openLink(self, tab.service.?.service, nav.url)) web_osr.navAction(self.allocator, surface_id, .back);
}

/// 단축키 · 메뉴 · 명령 목록에서 불렀다 — 아이콘을 누른 것과 같다. 아이콘을 켜지 않았으면 조용히 있지 않고 켜는 곳을 알린다.
pub fn call(self: *AppSession, service: Service) void {
    if (enabled(self, service)) return press(self, service);
    if (!self.tabsBlocked()) self.showNoticeFmt(.service_view_off, &.{.{ .s = service.label() }});
}

/// 그 화면을 부르는 동작(단축키를 찾는 데 쓴다).
pub fn actionOf(service: Service) maru.config.Action {
    return switch (service) {
        .slack => .show_slack,
        .notion => .show_notion,
        .jira => .show_jira,
        .github => .show_github,
    };
}

fn enter(self: *AppSession, tab: *Tab) void {
    tab.service.?.entering = true;
    _ = front(self, tab);
}

/// 보이는 서비스 화면에서 그 서비스의 탭을 앞에 놓는다 — 링크로 연 다른 탭을 보고 있었을 수 있다.
fn front(self: *AppSession, tab: *Tab) *Term {
    const page = mainPage(self, tab);
    _ = pane_ops.focusPaneByPtr(self, page.pane);
    term_ops.focusTerm(self, page.index);
    return page.pane.terms.items[page.index];
}

fn create(self: *AppSession, service: Service) !?*Tab {
    var buf: [view_rules.max_url]u8 = undefined;
    var view: view_rules.View = .{ .service = service, .entering = true };
    // 기다리는 자리의 주소를 벌써 알면 거기서 시작한다 — 첫 화면을 불러왔다가 다시 옮기지 않는다.
    const url = view.step(inbox.getPtr(service), "", jiraSetting(self), @intCast(root.monotonicMs()), false, &buf) orelse
        view_rules.home(service, jiraSetting(self), &buf) orelse return null;
    return try tab_ops.createServiceTab(self, view, url);
}

/// 그 화면에서 서비스가 떠 있는 탭. 링크를 누르면 옆에 다른 탭이 생기므로 주소로 고르고, 없으면(로그인 화면) 첫 탭이다.
fn mainPage(self: *AppSession, tab: *Tab) struct { pane: *Pane, index: usize } {
    for (tab.panes.items) |pane| for (pane.terms.items, 0..) |term, index| {
        if (view_rules.owns(tab.service.?.service, addressOf(self, term), jiraSetting(self))) return .{ .pane = pane, .index = index };
    };
    return .{ .pane = tab.panes.items[0], .index = 0 };
}

/// 지금 주소. 아직 불러오지 않은 탭(되살린 탭·막 연 탭)은 갈 주소다.
fn addressOf(self: *AppSession, term: *Term) []const u8 {
    if (web_ops.webNavState(self, term.surfaceId())) |nav| if (nav.url.len != 0) return nav.url;
    return term.pending_url orelse "";
}

/// 훅 이벤트 하나를 본다 — 에이전트가 읽은 자리를 적어 두기만 한다. 화면을 열거나 옮기는 것은 사람의 누름과 창 tick 이다.
pub fn note(self: *AppSession, slot: *const maru.session.session_model.HookSlot, ev: maru.session.agent_hook_event.Event) void {
    // 따라잡는 기록은 지난 일이다 — 앱을 켤 때마다 어제 읽은 자리에 점이 켜지면 안 된다.
    if (slot.backlog_catchup or ev.kind != .pre_tool_use) return;
    if (!self.loaded_config.config.agent.follow_services or !web_osr.enabled()) return;
    const place = Place.of(.{
        .tool = ev.tool_name,
        .channel = ev.tool_channel,
        .message_ts = ev.tool_message_ts,
        .page = ev.tool_page,
        .issue = ev.tool_issue,
        .site = ev.tool_site,
        .owner = ev.tool_owner,
        .repo = ev.tool_repo,
        .pull = ev.tool_pull,
        .issue_number = ev.tool_issue_number,
        .command = ev.tool_command,
    }, jiraSetting(self)) orelse return;
    if (!enabled(self, place.service)) return;
    // 이미 그 자리가 떠 있다(긴 글을 나눠 읽는다) — 새로 볼 것이 없다.
    if (find(self, place.service)) |tab| {
        const page = mainPage(self, tab);
        if (tab.service.?.at(&place, addressOf(self, page.pane.terms.items[page.index]))) return inbox.set(place.service, null);
    }
    inbox.set(place.service, place);
}

/// 창 tick — **보이는** 서비스 화면을 에이전트가 읽은 자리로 옮긴다. 가려진 화면은 사람이 열 때 간다: 보는 사람이 없는데 옮기면 Slack 은 그 채널을
/// 읽은 것으로 친다.
pub fn tick(self: *AppSession, now_ms: i64) void {
    if (!self.loaded_config.config.agent.follow_services) inbox = .initFill(null);
    for (self.tabs.items) |tab| if (tab.service != null and !stays(self, tab)) {
        self.workspaceChanged(.topology); // 설정에서 아이콘을 껐다
        break;
    };
    // 누르지 않고 들고 난 경우(복원 · 새 워크스페이스 · 설정에서 끔)를 여기서 맞춘다.
    if (settle(self)) refit(self);
    if (shown(self)) |tab| follow(self, tab, now_ms);
    const look = appearance(self);
    if (look != self.service_icons_drawn) {
        self.service_icons_drawn = look;
        sidebar_ops.rebuildSidebar(self) catch {};
        self.metal_dirty = true;
    }
}

fn follow(self: *AppSession, tab: *Tab, now_ms: i64) void {
    if (!web_osr.enabled()) return;
    const page = mainPage(self, tab);
    const term = page.pane.terms.items[page.index];
    // 되살린 탭은 처음 보일 때 불러오기 시작한다. 그 전에 옮기면 옛 주소가 뒤따라 덮는다.
    if (page.pane.activeTerm() != term or term.pending_url != null) return;
    const view = &tab.service.?;
    const sid = term.surfaceId();
    var buf: [view_rules.max_url]u8 = undefined;
    const url = view.step(inbox.getPtr(view.service), addressOf(self, term), jiraSetting(self), now_ms, self.osr_key_target == sid, &buf) orelse return;
    web_osr.navigate(self.allocator, sid, url);
}

/// 아이콘의 모습(켜짐 · 점) — 바뀐 때만 다시 그린다.
fn appearance(self: *const AppSession) u8 {
    var out: u8 = 0;
    for (Service.all) |service| out = out << 2 | @as(u8, @intFromBool(enabled(self, service))) << 1 | @intFromBool(lit(self, service));
    return out;
}

/// 점 — 에이전트가 읽은 자리가 있고 아직 보지 않았다.
fn lit(self: *const AppSession, service: Service) bool {
    return enabled(self, service) and inbox.get(service) != null;
}

// ── 헤더의 아이콘 ────────────────────────────────────────────────────────────────────────────────────────────────────

pub fn regionOf(service: Service) Region {
    return switch (service) {
        .slack => .slack,
        .notion => .notion,
        .jira => .jira,
        .github => .github,
    };
}

pub fn serviceOf(region: Region) ?Service {
    return switch (region) {
        .slack => .slack,
        .notion => .notion,
        .jira => .jira,
        .github => .github,
        else => null,
    };
}

/// 켠 아이콘들이 헤더에서 차지하는 칸 수. 사이드바의 최소 폭이 그만큼 는다(`sidebarMinPt`) — 켰는데 안 보이는 아이콘을 만들지 않는다.
pub fn roomCols(self: *const AppSession) u32 {
    var cols: u32 = 0;
    for (Service.all) |service| if (enabled(self, service)) {
        cols += if (cols == 0) icon_pitch + 1 else icon_pitch; // 첫 칸 하나는 신호등과의 사이
    };
    return cols;
}

/// 아이콘 글리프의 열(없으면 null) — 그리기와 눌림 판정이 함께 쓴다. 펼친 사이드바는 종 왼쪽, 접으면 ◧ 오른쪽이다. 그래도 폭이 모자라면(글자가 아주
/// 커서 사이드바의 최대 폭으로도 안 된다) 뒤의 서비스부터 빠진다 — 신호등을 덮지 않는다.
pub fn iconCol(self: *const AppSession, service: Service) ?u16 {
    if (self.cell_width_px == 0 or !enabled(self, service)) return null;
    var total: u32 = 0;
    var before: u32 = 0;
    for (Service.all) |one| {
        if (one == service) before = total;
        if (enabled(self, one)) total += 1;
    }
    if (self.sidebar_collapsed) return self.collapsedToggleCol() + @as(u16, @intCast(icon_pitch * (before + 1)));
    const cw = self.cell_width_px;
    const cols = self.sidebar_width_px / cw;
    if (cols < maru.cell_text.sidebar_header_min_cols) return null;
    const last: u32 = maru.cell_text.sidebarBellCol(@intCast(@min(cols, std.math.maxInt(u16)))) -| 2;
    const clearance = layout_math.ptToPx(root.traffic_light_clearance_pt, self.scale_milli);
    const first = std.math.divCeil(u32, clearance + sidebar_ops.headerIconHoverPlateWidthPx(cw) / 2 -| cw / 2, cw) catch return null; // 판의 왼쪽 끝이 신호등 밖
    if (last < first) return null;
    const room = @min(total, (last - first) / icon_pitch + 1);
    return if (before < room) @intCast(last - icon_pitch * (room - 1 - before)) else null;
}

/// 로고의 한 겹. 등록 아이콘은 한 가지 색으로만 칠해지므로, 여러 색인 로고는 색마다 나눈 그림을 같은 칸에 아래부터 겹친다.
const Layer = struct { icon: maru.icons.Icon, color: maru.color.Rgb };

fn logo(self: *const AppSession, service: Service) []const Layer {
    return switch (service) {
        .slack => &.{
            .{ .icon = .service_slack_blue, .color = .{ .r = 0x36, .g = 0xC5, .b = 0xF0 } },
            .{ .icon = .service_slack_green, .color = .{ .r = 0x2E, .g = 0xB6, .b = 0x7D } },
            .{ .icon = .service_slack_yellow, .color = .{ .r = 0xEC, .g = 0xB2, .b = 0x2E } },
            .{ .icon = .service_slack_red, .color = .{ .r = 0xE0, .g = 0x1E, .b = 0x5A } },
        },
        .notion => &.{
            .{ .icon = .service_notion, .color = .{ .r = 0xFF, .g = 0xFF, .b = 0xFF } },
            .{ .icon = .service_notion_ink, .color = .{ .r = 0, .g = 0, .b = 0 } },
        },
        .jira => &.{
            .{ .icon = .service_jira, .color = .{ .r = 0x18, .g = 0x68, .b = 0xDB } },
            .{ .icon = .service_jira_mark, .color = .{ .r = 0xFF, .g = 0xFF, .b = 0xFF } },
        },
        // GitHub 의 마크는 검정이나 흰색 하나로 쓴다 — 옆의 종과 ◧ 가 밝으면 흰색이다.
        .github => if (maru.color.relativeLuminance(self.appearance.theme.sidebar_foreground) > 0.18)
            &.{.{ .icon = .mark_github, .color = .{ .r = 0xFF, .g = 0xFF, .b = 0xFF } }}
        else
            &.{.{ .icon = .mark_github, .color = .{ .r = 0, .g = 0, .b = 0 } }},
    };
}

/// 헤더의 글자 셀에 로고를 더한다. 색은 테마가 아니라 로고의 것이다. 마지막 로고의 열을 돌려준다(하나도 없으면 null).
pub fn appendIcons(self: *const AppSession, cells: *std.ArrayList(maru.renderer.DrawCell)) !?u16 {
    var last: ?u16 = null;
    for (Service.all) |service| {
        const col = iconCol(self, service) orelse continue;
        for (logo(self, service)) |layer| {
            try cells.append(self.allocator, .{ .row = 0, .col = col, .codepoint = maru.icons.codepoint(layer.icon), .style = .{ .foreground = .{ .rgb = layer.color } } });
        }
        last = col;
    }
    return last;
}

/// 접힌 띠에서 그 점 아래의 아이콘.
pub fn collapsedRegionAt(self: *const AppSession, x_px: f64, y_px: f64) ?Region {
    if (!self.sidebar_collapsed) return null;
    for (Service.all) |service| {
        const rect = header.collapsed(self, regionOf(service)) orelse continue;
        const x: f64 = @floatFromInt(rect.x);
        if (x_px >= x and x_px < x + @as(f64, @floatFromInt(rect.w)) and y_px >= 0 and y_px < @as(f64, @floatFromInt(rect.h))) return regionOf(service);
    }
    return null;
}

/// 아이콘의 판. 접힌 띠의 눌림 자리는 띠 전체 높이지만 판은 펼쳤을 때와 같은 높이로 그린다.
pub fn plateOf(self: *const AppSession, service: Service) ?sidebar_ops.HeaderPlateRect {
    if (!self.sidebar_collapsed) return sidebar_ops.headerIconHoverPlateRect(self, regionOf(service));
    const rect = header.collapsed(self, regionOf(service)) orelse return null;
    const vertical = sidebar_ops.headerIconHoverPlateVertical(self);
    return .{ .x = @floatFromInt(rect.x), .y = vertical.y, .w = @floatFromInt(rect.w), .h = vertical.h };
}

/// 아이콘 뒤의 판(보고 있는 화면 · 접힌 띠의 hover)과 점. 펼친 헤더의 hover 판은 다른 아이콘과 함께 `rebuildSidebar` 가 그린다.
pub fn appendQuads(self: *AppSession) void {
    const on = if (shown(self)) |tab| tab.service.?.service else null;
    for (Service.all) |service| {
        const plate = plateOf(self, service) orelse continue;
        const hovered = self.sidebar_collapsed and self.hovered_header_region == regionOf(service);
        if (on == service or hovered) {
            const radius = @min(plate.w, plate.h) * 0.28;
            quad(self, plate.x, plate.y, plate.w, plate.h, radius, root.packRgbAlpha(self.appearance.theme.sidebar_foreground, if (hovered) 0x40 else 0x2C));
        }
        if (!lit(self, service)) continue;
        const ink: f32 = @floatFromInt(maru.chrome.ui.icon.cellRasterIconInkPx(self.cell_width_px, self.cell_height_px));
        const size = @max(4.0, ink * 0.36);
        // 그림의 오른쪽 위 모서리. 판 밖으로 나가지 않는다.
        const x = @min(plate.x + plate.w / 2.0 + ink * 0.5, plate.x + plate.w - size / 2.0);
        const y = @max(plate.y + plate.h / 2.0 - ink * 0.5, plate.y + size / 2.0);
        const rim = size + 2.0 * @max(1.0, @round(size * 0.18)); // 로고의 색에 묻히지 않게 사이드바 색으로 두른다
        quad(self, x - rim / 2.0, y - rim / 2.0, rim, rim, rim / 2.0, sidebar_ops.sidebarBg(self));
        quad(self, x - size / 2.0, y - size / 2.0, size, size, size / 2.0, root.packOpaqueRgb(self.buildChromeTokens().palette.get(.accent_bar)));
    }
}

/// layer 0 — 사이드바가 소유하고(`rebuildSidebar` 가 비우고 다시 채운다) 헤더 글리프 위에 그려진다.
fn quad(self: *AppSession, x: f32, y: f32, w: f32, h: f32, radius: f32, color: u32) void {
    self.gpu_quads.append(self.allocator, .{
        .x = x,
        .y = y,
        .w = w,
        .h = h,
        .corner_radii = .{ radius, radius, radius, radius },
        .border_widths = .{ 0, 0, 0, 0 },
        .fill_color0 = color,
        .fill_color1 = color,
        .border_color = 0,
        .gradient_kind = 0,
        .layer = 0,
    }) catch {};
}

/// 시험 전용: 앞 시험이 남긴 것을 잊는다.
pub fn testForget() void {
    if (!@import("builtin").is_test) @compileError("test only");
    inbox = .initFill(null);
}

/// 시험 전용: 기다리는 자리.
pub fn testWaiting(service: Service) ?Place {
    if (!@import("builtin").is_test) @compileError("test only");
    return inbox.get(service);
}
