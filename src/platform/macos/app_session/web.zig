//! web panel · 인앱 브라우저 — WKWebView surface 수명, 주소창 편집과 캐럿, 내비게이션 상태,
//! web term 생성/입양, 링크 열기, web find.
//!
//! `app_session.zig`에서 목적별로 떼어낸 그룹이다(docs/app-session-decomposition.md §4.1 F11).
//! F 시리즈(F1~F10)는 이름 기준으로 그룹이 잡히는 도메인을 전부 소진했고, 여기서부터는 **그룹이 없던
//! 나머지 도메인**을 같은 방식으로 정리한다.
//!
//! 53개 중 **21개를 Swift 호스트가 직접 부른다** — WKWebView는 호스트가 소유하고 Zig는 그 surface의
//! 수명과 입력 라우팅을 관리하는 쪽이라 그렇다. 그 21개는 `app_session.zig`에 얇은 facade로 남는다.
//!
//! 대신 **pub화가 2개뿐**이다(F 시리즈 최저). web 상태가 자기 필드 안에서 닫혀 있고 그룹 밖 헬퍼를
//! 거의 부르지 않기 때문이다 — F9 settings(+60)와 정반대다.
//!
//! 주소창(`addr*`)을 여기 둔 이유: 주소창은 web surface의 URL을 편집하는 UI이고 `web_panel_prev`·
//! `addr_nav_*` 상태를 공유한다. IME preedit(`addrEditPreedit`)도 주소창 입력이라 여기 속한다 —
//! 터미널 IME(`preedit.zig`)와는 다른 경로다.
//!
//! `takeWebNavAction`은 여기 없다 — **익명 struct를 반환**하므로 허브에 facade를 두면 `AppSession`이
//! 만든 타입과 이 파일이 만든 타입이 서로 다른 타입이 되어 컴파일이 깨진다. 이름 있는 타입으로 바꾸면
//! 옮길 수 있지만 그건 이 PR의 범위(순수 이동) 밖이라 허브에 남긴다.

const std = @import("std");
const builtin = @import("builtin");
const maru = @import("maru");
const notification_ops = @import("notification.zig");

const chrome = maru.chrome;
const ws = maru.session.web_sidecar;
const app_session_mod = @import("../app_session.zig");
const AppSession = app_session_mod.AppSession;
const WebNavAction = app_session_mod.WebNavAction;
const term_ops = @import("term.zig");
const input_ops = @import("input.zig");
const dock_layout = app_session_mod.dock_layout;
const nav_button_w = app_session_mod.nav_button_w;
const addr_nav_url_cap = app_session_mod.addr_nav_url_cap;
const config_mod = app_session_mod.config_mod;
const dock_ops = @import("dock.zig");
const service_view_ops = @import("service_view.zig");
const web_osr = @import("../web_osr.zig");
const layout_math = app_session_mod.layout_math;
const nav_button_count = app_session_mod.nav_button_count;
const CloseScope = app_session_mod.CloseScope;
const NavButton = app_session_mod.NavButton;
const PaneBar = AppSession.PaneBar;
const Term = app_session_mod.Term;
const WebAppActionSource = AppSession.WebAppActionSource;
const WebFindRequest = AppSession.WebFindRequest;
const WebNavState = app_session_mod.WebNavState;
const WebNavigateRequest = AppSession.WebNavigateRequest;
const WebSurfaceTransition = app_session_mod.WebSurfaceTransition;
const addr_word_separators = AppSession.addr_word_separators;
const file_panel_bridge = app_session_mod.file_panel_bridge;
const file_panel_ops = @import("file_panel.zig");
const pane_ops = @import("pane.zig");
const tab_ops = @import("tab.zig");
const hint_ops = @import("hint.zig");
const terminal = app_session_mod.terminal;
const web_panel_layout = app_session_mod.web_panel_layout;
const workspace_ops = @import("workspace.zig");
const sidebar_ops = @import("sidebar.zig");
const settings_ops = @import("settings.zig");
const find_ops = @import("find.zig");
const Model = app_session_mod.Model;
const Pane = app_session_mod.Pane;
const PaneTree = app_session_mod.PaneTree;

/// 주소창 편집 밴드(탭 바 바로 아래)가 포인트를 포함하는가 — mouse-down 클릭-어웨이(cancelAddrEdit)가 "자기 밴드
/// 재클릭(caret 재배치·nav 버튼)"만 살리게 판정한다(그 외 클릭이면 false → 편집 취소). 편집 아님/밴드 없음이면 false.
pub fn addrEditBandContainsPoint(self: *AppSession, x_px: f64, y_px: f64) bool {
    const pb = pane_ops.addrEditPaneBar(self) orelse return false;
    const bar_h = pb.full.h; // 밴드 높이 = 탭 바 높이(렌더 "1c"·클릭 ①b와 동일 소스)
    const band: maru.session.SplitRect = .{ .x = pb.full.x, .y = pb.full.y + bar_h, .w = pb.full.w, .h = bar_h };
    return layout_math.pointInRect(x_px, y_px, band);
}

/// 주소창 편집 caret의 셀 rect(backing px, 좌상단 원점) — IME 후보창 위치(imeCursorRect .addr_edit)에 쓴다. 렌더 "1c"
/// 와 같은 셈법: 밴드 y(full.y+bar_h) + text pad_y, caret_col은 fieldLayout(렌더 emitEditBand 단일 소스, mid-string
/// caret·가로 스크롤·ellipsis 반영). 극단적으로 좁은 밴드(cols≤nav_end로 text_area==0=스크롤 없음)면 fieldLayout이
/// caret_col을 하한만 클램프해 cols를 넘을 수 있으므로 **cols-1로 상한 클램프**(후보창이 밴드 밖에 뜨는 것 방지). 편집
/// surface가 활성 탭인 leaf를 못 찾거나 cell 미상이면 null(imeCursorRect가 본문 origin으로 폴백).
pub fn addrEditCaretRect(self: *AppSession) ?chrome.draw.Rect {
    const cw = self.cell_width_px;
    const ch = self.cell_height_px;
    if (cw == 0 or ch == 0) return null;
    const pb = pane_ops.addrEditPaneBar(self) orelse return null;
    const cols: u32 = pb.full.w / cw;
    if (cols == 0) return null;
    const nav_end: u32 = @as(u32, nav_button_count) * nav_button_w; // 버튼 존 [0, nav_end)(navButtonAt·렌더 단일 소스)
    // caret 열 = fieldLayout(렌더 emitEditBand와 **같은 단일 소스**) — mid-string caret·가로 스크롤·ellipsis 반영.
    const lay = chrome.components.text_field.fieldLayout(self.addr_field.view(), .{ .cols = @intCast(cols), .nav_end = @intCast(nav_end) });
    const caret_col: u32 = @min(lay.caret_block_col, cols -| 1); // 밴드 밖(cols 초과)이면 우경계로 상한 클램프
    const bar_h = pb.full.h;
    const text_origin_y = pb.full.y + bar_h + self.chromeBarTextOffsetY(bar_h); // 렌더 band_text_origin_y와 동일(밴드 높이 = bar_h)
    return .{
        .x = @intCast(pb.full.x + caret_col * cw),
        .y = @intCast(text_origin_y),
        .w = @intCast(cw),
        .h = @intCast(ch),
    };
}

/// 이 세션 트리(모든 탭·pane)에 그 web surface_id를 가진 web Term이 존재하는지. 창 간 이동 재부모화(4e-4·web-panel §10)
/// 판정용 — Swift가 원본 창 web surface destroy 전이 시 "이 surface가 **다른 창** 세션에 아직 live인가"로 이동↔닫기를
/// 구분한다(live=이동→WKWebView 재부모화·`browser.closed` 억제, 부재=진짜 닫힘→파괴). 순수 트리 조회(할당 없음).
pub fn hasWebSurface(self: *AppSession, surface_id: u64) bool {
    if (term_ops.findTermWhere(self, surface_id, struct {
        fn pred(id: u64, term: *Term) bool {
            return term.kind == .web and term.surfaceId() == id;
        }
    }.pred) != null) return true;
    if (!self.dock_initialized) return false;
    var entry_it = file_panel_ops.fileEntries(self);
    while (entry_it.next()) |entry| if (entry.surface_id == surface_id) return true;
    return false;
}

/// Phase 7f-0: 팝업(`WKUIDelegate.createWebViewWith`) adopt용 — Swift가 WebKit이 넘긴 config로 **이미 만든**
/// WKWebView를 붙일 browser web Term을 활성 pane에 새 탭으로 만들고 그 surface_id를 돌려준다(Swift-first 동기 생성).
/// `newWebTermInActivePane` 미러이되 (1) 팝업은 임의 외부 콘텐츠라 **항상 browser(비신뢰)** 이고 (2) surface_id를
/// 반환해 Swift가 pre-created webview를 `webPanels[surface_id]`에 키잉하게 한다(소유·시점 역전: 평소 Zig-first lazy
/// 생성과 반대). create 전이는 평소대로 emit되며, Swift drain이 `webPanels[surface_id]` 존재 시 중복 WKWebView 생성을
/// 스킵한다(7f-1) — 이 함수는 term/트리만 만든다. 실패는 호출처(ABI)가 0(sentinel)으로 접는다.
pub fn createAdoptedWebTermInActivePane(self: *AppSession) !u64 {
    const pane = pane_ops.activePane(self);
    const term = try createWebTerm(self, .browser); // 팝업 = untrusted browser 고정(§7 격리)
    errdefer term_ops.destroyTerm(self, term); // append 실패 시 방금 만든 term 롤백(newWebTermInActivePane과 동형)
    try pane.terms.append(self.allocator, term);
    self.focusTerm(pane.terms.items.len - 1); // 새 탭으로 포커스(사용자가 연 새 창 = 활성)
    self.metal_dirty = true;
    return term.surfaceId();
}

/// 4e-1: 한 **web Term**(WKWebView 패널의 first-class surface)을 heap-pin(`create`)으로 만든다 — registry가
/// LiveSurface **union web arm** 슬롯을 소유하고, 그 arm의 sentinel `Surface`(빈 core — 4e-1은 렌더/PTY 없음)를
/// 제자리 init한다. terminal `createTerm`과 대칭이되 **PTY spawn·attachSurface·pump가 없다**(web-panel.md §6). surface_id는
/// 앱 전역 `SurfaceIdAllocator` 발급(비재사용) — sentinel surface의 `id`에 실려 `Term.surface.id`가 web에서도 유효하다
/// (surface_ptrs·activeSurface 계약 불변). `kind`·`web_panel_kind`는 모델 Term에 저장(라벨·후속 trust 단일 출처).
/// Pane에 거는 건 호출자(maybeDebugOpenWebPanel·후속 command)가 한다. teardown은 `destroyTerm`이 kind로 분기.
pub fn createWebTerm(self: *AppSession, panel_kind: web_panel_layout.PanelKind) !*Term {
    return createWebTermWithId(self, panel_kind, self.surface_ids.next()); // 앱 전역 발급(비재사용) — terminal과 같은 네임스페이스, 유일
}

/// 이미 발급한 번호로 web Term 을 만든다(W6f② — sidecar 에 맡겨 둔 번호로 이미 도는 팝업 브라우저를 붙인다). 번호는 `surface_ids` 가
/// 발급한 것이어야 한다(비재사용).
pub fn createWebTermWithId(self: *AppSession, panel_kind: web_panel_layout.PanelKind, id: u64) !*Term {
    const term = try self.allocator.create(Term);
    errdefer self.allocator.destroy(term);
    term.* = .{ .kind = .web, .web_panel_kind = panel_kind };

    const slot = try self.live_registry.create(id, 0);
    // union web arm 확정 후 sentinel surface를 제자리 init. init 실패 시 슬롯은 아직 uninit이라(surface undefined)
    // removeUninitialized로 deinit 없이 슬롯만 해제한다(remove=web arm deinit은 surface inited 가정이라 못 씀).
    slot.* = .{ .web = .{ .internal_allocator = self.allocator } };
    term.surface = &slot.web.surface;
    errdefer self.live_registry.removeUninitialized(id) catch {};
    // sentinel: 최소 1×1 grid(빈 core, clampGridSize가 최소 보장). 렌더/PTY 없이 id·title만 실어 Term.surface를 유효화.
    term.surface.* = try maru.session.Surface.init(self.allocator, id, .{ .cols = 1, .rows = 1 });
    // web Term은 PTY/pump/attach 없음 — rt는 기본값(live_pty=undefined, live_initialized=false). destroyTerm이 kind로 가드.
    return term;
}

// 닫힐 scope에 browser web term이 있나 — 브라우저 탭 닫기는 실행 중 셸 명령이 없어도(web term=live_initialized=false라
// termHasRunningJob=false) "닫을까요?" 확인을 띄운다(제보). running job과 병렬 게이트. markdown web term은 제외(browser만).
pub fn termIsWebBrowser(term: *Term) bool {
    return isBrowserTerm(term); // 판정은 isBrowserTerm 단일 출처(중복 정의 제거)
}

pub fn sessionHasWebBrowser(self: *AppSession) bool {
    // 서비스 화면은 세지 않는다 — 다시 열면 그 자리라 잃을 것이 없고, 목록에 없어 왜 묻는지 알 수 없다.
    for (self.tabs.items) |t| if (t.service == null and tab_ops.tabHasWebBrowser(t)) return true;
    return false;
}

pub fn scopeHasWebBrowser(self: *AppSession, scope: CloseScope) bool {
    return switch (scope) {
        .none => false,
        .term => termIsWebBrowser(pane_ops.activePane(self).activeTerm()),
        .pane => pane_ops.paneHasWebBrowser(pane_ops.activePane(self)),
        .tab => |idx| tab_ops.tabHasWebBrowser(self.tabs.items[idx]),
        .session => sessionHasWebBrowser(self),
    };
}

/// 4e-1 시각/모델 확인 디버그 훅 — MARU_WEB_PANEL=1 env가 설정됐고 surface가 준비됐으면 활성 pane에 web **Term**
/// 하나를 만들어 append한다(한 번만). 4c는 이 훅이 활성 pane 본문에 오버레이 WKWebView(app_session.web_panel)를
/// 붙였으나, 4e-1은 §6대로 web surface를 **트리의 Term**으로 만든다(4e-2/3 fixture용 — 4e-5서 command 승격). env
/// 미설정이면 무동작(표준 macos-app-smoke는 env 미설정이라 이 훅 무동작 = 터미널 빌드 byte-identical). MARU_WEB_PANEL_MARKDOWN=1이면
/// markdown, 아니면 browser로 kind를 정한다(라벨·후속 trust 파생).
///
/// **[4e-2] 활성 탭으로 전환**: append 후 `focusTerm`으로 web Term을 활성화한다 — 4e-2가 활성 render 경로를
/// activeTermIsTerminal/activeTerminalSurface로 gate했으므로 활성 web은 sentinel core를 만지지 않고 본문 blank·
/// 크래시 0이다(§6). **[4e-3] WKWebView 부착**: computeWebSurfaceTransitions가 이 web Term을 walk해 create 전이를
/// 내면 Swift가 자기 pane 본문 rect에 인라인 흰 HTML WKWebView를 붙인다(about:blank는 다크 모드서 다크로 렌더돼 명시 흰 배경 사용; 그전엔 theme 배경으로 비어 보였다).
pub fn maybeDebugOpenWebPanel(self: *AppSession) void {
    if (self.debug_web_term_opened) return;
    if (!self.surface_initialized) return;
    if (std.c.getenv("MARU_WEB_PANEL") == null) return;
    const kind: web_panel_layout.PanelKind = if (std.c.getenv("MARU_WEB_PANEL_MARKDOWN") != null) .markdown else .browser;
    // web Term 생성의 create→append→focus 시퀀스(+append 실패 errdefer 롤백)는 newWebTermInActivePane 단일
    // 출처에 위임한다. 실패면 debug 플래그를 안 세워 다음 tick 재시도한다(pane은 errdefer로 불변).
    pane_ops.newWebTermInActivePane(self, kind) catch return;
    self.debug_web_term_opened = true;
}

/// backing px·좌상단 rect를 pt·좌하단(WKWebView frame·컨테이너 좌표)으로 변환한다(4a 순수 함수 소비). 컨테이너
/// content view의 backing 높이(backing_height_px)를 y-flip 기준으로 쓴다(§3 — OS 타이틀바 포함 전체 창이 아니라
/// pane rect가 사는 그 좌표 공간의 높이).
pub fn webFramePt(self: *const AppSession, rect_px: maru.session.SplitRect) web_panel_layout.RectPt {
    return web_panel_layout.pxTopLeftToPtBottomLeft(rect_px, self.backing_height_px, self.scale_milli);
}

/// 사이드바 폭 조절 판정(`chrome.components.sidebar.onResizeEdge`)이 잡는 띠 — backing px, 사이드바 경계에서 터미널
/// 쪽으로 `resizeEdgeMarginPx` 폭, 창 전체 높이. mouse down 이 그 판정을 거는 조건(펼침·폭>0)과 같을 때만 있다 —
/// 접힘이면 판정 자체가 꺼지므로 양보할 것도 없다. 폭은 down 경로와 같은 placeholder 규칙으로 고른다(두 벌 금지).
fn sidebarResizeTarget(self: *const AppSession) ?web_panel_layout.RectF64 {
    if (self.sidebar_collapsed or self.sidebar_width_px == 0) return null;
    const cw = if (self.cell_width_px > 0) self.cell_width_px else app_session_mod.placeholder_cell_width_px;
    return .{
        .x = @floatFromInt(self.sidebar_width_px),
        .y = 0,
        .w = chrome.components.sidebar.resizeEdgeMarginPx(cw),
        .h = @floatFromInt(self.backing_height_px),
    };
}

pub fn webSurfacesPresent(self: *AppSession) bool {
    return workspace_ops.windowHasWebTerm(self) or file_panel_ops.dockHasLiveSurface(self);
}

/// tick 이 frame summary 의 `web_surfaces_present`(Swift 전이 drain 게이트)를 실을 때 부른다. 웹 Term 이 하나도 없으면 Chromium
/// 본문 rect(`osr_layouts`)도 비운다 — 그 rect 는 drain 이 부르는 `routeOsrLayouts` 만 다시 계산하는데, Swift 는 이 값이 0 이고
/// WKWebView 패널이 없으면 drain 을 건너뛰고, Chromium 탭은 WKWebView 를 만들지 않는다. 그래서 창의 **마지막** 웹 탭이 보이는 채
/// 닫히면(또는 다른 창으로 옮겨지면) 그 탭의 rect 가 남아 `osrMouseDown`·휠·hover 가 같은 자리의 터미널 입력을 죽은 탭 것으로
/// 삼켰다(사용자 제보 2026-11-16 — 「브라우저를 열었던 pane 의 다른 탭에서 클릭이 안 된다」). 웹 Term 이 0 이면 그릴 본문도 0 이라
/// 비우는 것이 정의상 맞고, drain 을 건너뛰는 조건과 **같은 술어**라 둘이 갈릴 틈이 없다.
pub fn webSurfacesPresentPruningOsr(self: *AppSession) bool {
    const present = webSurfacesPresent(self);
    if (!present) self.osr_layouts.clearRetainingCapacity();
    return present;
}

/// Phase 4e-3: 활성 워크스페이스 탭의 pane 트리를 walk해 이번 tick의 web Term 집합(cur)을 만든다(§6). 각 web Term은
/// **자기 pane leaf rect**에서 탭 바(top inset)를 뺀 본문 rect(4a `contentRect`, §5 탭 바 노출)에 고정되고, visible은
/// **자기 pane의 활성 Term인가**다(4c의 활성 pane 추종을 완전 제거 — 각 웹뷰가 제 pane에 붙박인다). **비활성 워크스페이스 탭의 web Term도
/// 집합에 남는다** — zero rect + `visible=false`로(FP16c, 아래 두 번째 루프). 집합에서 빠지면 surfaceDiff가
/// destroyed를 내고 Swift가 WKWebView를 파괴해 미저장 CM6 버퍼가 사라지기 때문이다(docs/file-panel.md §4).
/// OOM/미초기화면 error(호출자가 prev 불변 유지).
pub fn collectWebSurfaces(self: *AppSession, out: *std.ArrayList(web_panel_layout.SurfaceLayout)) !void {
    if (self.surface_initialized and self.tabs.items.len > 0) {
        self.web_leaf_rects_scratch.clearRetainingCapacity(); // 영속 scratch 재사용(hot path 재할당 회피, layout이 append만 함)
        try tab_ops.activeTabLeafRects(self, self.allocator, self.termRect(), &self.web_leaf_rects_scratch);
        const bar_h = pane_ops.paneBarHeightPx(self);
        const dt = pane_ops.dividerThicknessPx(self);
        // seam inset: WKWebView는 native NSView라 자기 frame 안 클릭을 **삼킨다**(터미널처럼 mouse handler가
        // dividerAtPoint를 먼저 가로챌 수 없다) → 형제 pane과 맞닿는 seam 가장자리서 divider를 **물리적으로 노출**해야
        // 마우스가 seam에 닿아 드래그 리사이즈된다(web-panel.md §5). 이전 `dt/2`는 기본 dt=1px에서 **0**이라 아무 효과
        // 없었다(세로·가로 divider가 안 잡히던 회귀 — [4e review 0] 재수정). `divider.hitTest` 허용폭
        // (chrome/components/divider.zig: cell/2+2)이 넉넉해 divider 선 밖 아주 작은 밴드만 있으면 보이는 선을 겨냥해
        // 잡히므로, gap을 **최소화**한다 — divider 선(dt) + 1pt 클릭 여유(scale 인지)만 들인다(사용자 요청: 공백 최대 축소).
        // dt==0(divider 숨김)이면 seam=0(무-inset, 웹뷰가 seam까지 채움).
        const seam: u32 = if (dt == 0) 0 else dt + @max(@as(u32, 1), self.scale_milli / 1000);
        const tr = self.termRect();
        const dg = dock_ops.dockGeometry(self);
        const sidebar_target = sidebarResizeTarget(self);
        for (self.web_leaf_rects_scratch.items) |lr| {
            for (lr.leaf.terms.items, 0..) |term, i| {
                if (term.kind != .web) continue; // terminal Term은 WKWebView 없음(Metal 렌더).
                // 각 leaf 가장자리가 바깥 경계(termRect)가 아니면 형제 pane과 맞닿는 **seam** → seam만큼 본문 rect를 들여
                // WKWebView가 분할선을 덮지 않게 한다(작은 시각 gap). top seam은 탭 바(bar_h ≫ seam)가 이미 덮으므로 불요.
                // seam_edges 비트마스크(L=1·R=2·B=4)를 함께 실어 Swift가 그 가장자리 근처 클릭/hover를 통과시키게 한다
                // (넓은 grab 폭 — 시각 gap과 분리). left/right는 x축, bottom은 top-left px 기준 아래(y 큰 쪽).
                // **브라우저 pane 의 형제 seam 비트는 `seam` 과 무관하다**: divider 숨김(split.divider-thickness=0 → seam=0)
                // 이어도 `dividerAtPoint` 는 두께와 무관하게 ±(cell/2+2) 를 잡는 **살아 있는 target** 이다. 파일 뷰는 터미널
                // padding 을 받아 그 띠가 padding 틈에 드러나므로 main 그대로 `seam > 0` 게이트를 둔다. 브라우저는 seam 까지
                // 차므로 시각 inset(=0) 없이 비트와 교집합 band 만 내 양보한다(안 그러면 웹|웹 divider 를 양쪽 페이지가 덮어
                // 못 끈다). band 는 실제 target 과의 교집합이라 헛통과가 없다. 도크 경계는 두께 0 이면 `dg.divider` 자체가
                // 0 폭이라 종류와 무관하게 기존 게이트 그대로다.
                // 7e-1b: browser(비신뢰) 웹 패널은 탭 바 바로 아래에 읽기전용 주소창 밴드(현재 URL)를 두므로 top inset을
                // bar_h + addr_h로 늘려 WKWebView 본문을 그만큼 더 내린다 → 밴드 영역이 웹뷰에서 비워지고, 탭 바 collect
                // 루프가 그 밴드에 배경 quad + URL 셀을 그린다(밴드 y = [bar_h, bar_h+addr_h]가 웹뷰 top과 정확히 abut).
                // addr_h는 탭 바 높이(paneBarHeightPx) 재사용 — 단일 소스, 별도 상수 없음. markdown web Term은 주소창이
                // 없어 top=bar_h 유지(byte-identical). bar_h==0(chrome_minimal)이면 addr_h도 0이라 밴드 없음(탭 바와 동조).
                // FP16d: 파일 Term도 탭 바 아래 헤더 밴드(breadcrumb + 모드 선택기)를 갖는다 — browser의
                // 주소창 밴드와 **같은 경로**로 top inset을 한 줄 더 내린다(§3.1).
                // 브라우저 pane 만 터미널 `window.padding-*` 없이 가장자리까지 찬다(2026-11-15 사용자 결정). 파일 뷰
                // (markdown·html·pdf — html/pdf 는 `web_panel_kind == .browser` 지만 파일 Term)와 그 밖의 web Term 은 main
                // 그대로 padding 을 받는다. 판정은 `isBrowserTerm` 하나 — 파일 Term 제외가 거기 있다.
                const browser = isBrowserTerm(term);
                const sibling_seam = seam > 0 or browser;
                const addr_h: u32 = if (browser or term.file_entry != null) bar_h else 0;
                var inset: web_panel_layout.ChromeInset = .{ .top = bar_h + addr_h };
                var seam_edges: u8 = 0;
                if (sibling_seam and lr.rect.x > tr.x) {
                    inset.left = seam; // 왼쪽에 형제 pane(세로 divider) — 브라우저·두께 0 이면 seam=0(시각 inset 없음)
                    seam_edges |= 1;
                }
                const at_right_dock = dock_ops.dockVisible(self) and
                    lr.rect.x + lr.rect.w == tr.x + tr.w and dg.divider.w > 0;
                if ((sibling_seam and lr.rect.x + lr.rect.w < tr.x + tr.w) or (seam > 0 and at_right_dock)) {
                    inset.right = seam; // 오른쪽 세로 divider
                    seam_edges |= 2;
                }
                if (sibling_seam and lr.rect.y + lr.rect.h < tr.y + tr.h) {
                    inset.bottom = seam; // 아래 가로 divider
                    seam_edges |= 4;
                }
                // 브라우저 본문에는 터미널 `window.padding-*`(셀 그리드 여백)을 적용하지 않는다 — 탭 바·주소창 밴드·seam 만
                // 뺀 rect 를 가장자리까지 채운다(2026-11-15 사용자 결정: 브라우저 여백과 터미널 기본 여백은 별개, 파일 뷰는
                // padding 유지). 예전에는 브라우저에도 `insetRect(window_padding_px)` 를 걸어 페이지 둘레에 테마 배경
                // 틈(기본 좌우 8·상하 4pt)이 보였다. 터미널 grid 는 `paneGeometry` 가 따로 padding 을 받으므로 영향이 없다.
                const chrome_rect = web_panel_layout.contentRect(lr.rect, inset);
                const content_rect = if (browser) chrome_rect else layout_math.insetRect(chrome_rect, self.window_padding_px);
                var grab_bands: web_panel_layout.DividerGrabBandsPt = .{};
                if ((seam_edges & 1) != 0) {
                    grab_bands.left = pane_ops.dividerBandPt(self, content_rect, pane_ops.paneDividerTarget(self, lr.rect, .left), .left);
                } else if (browser and sidebar_target != null) {
                    const target = sidebar_target.?;
                    // 사이드바 폭 조절 띠(`onResizeEdge` — 경계에서 터미널 쪽으로 cell/2+2 px)는 padding 안에 있어 웹 본문과
                    // 안 겹쳤다(파일 뷰는 지금도 그렇다). 이제 맨 왼쪽 브라우저 본문이 그 띠를 덮고, OSR 누름(`osrMouseDown`)은 사이드바 판정보다
                    // 먼저 돌며 WKWebView 는 frame 안 클릭을 삼킨다 — 그대로 두면 폭 조절이 죽는다. 그래서 pane divider 와 같은
                    // 장치로 **띠와 본문의 교집합만** 양보한다(시각 inset 없음 — 드러낼 선이 없다). 경계에 안 닿는 leaf 는
                    // 교집합이 0 이라 비트를 세우지 않는다(헛통과 방지 — `dividerPassThroughBandPx` 의 fail-close).
                    const band = pane_ops.dividerBandPt(self, content_rect, target, .left);
                    if (band > 0) {
                        grab_bands.left = band;
                        seam_edges |= 1;
                    }
                }
                if ((seam_edges & 2) != 0) {
                    const target = if (at_right_dock)
                        pane_ops.dividerTargetRect(dock_layout.outerDividerHitRect(dg, pane_ops.dockDividerGrabBandPx(self)))
                    else
                        pane_ops.paneDividerTarget(self, lr.rect, .right);
                    grab_bands.right = pane_ops.dividerBandPt(self, content_rect, target, .right);
                }
                if ((seam_edges & 4) != 0) {
                    const target = pane_ops.paneDividerTarget(self, lr.rect, .bottom);
                    grab_bands.bottom = pane_ops.dividerBandPt(self, content_rect, target, .bottom);
                }
                try out.append(self.allocator, .{
                    .surface_id = term.surfaceId(),
                    .panel_kind = term.web_panel_kind,
                    .seam_edges = seam_edges,
                    .divider_grab_bands_pt = grab_bands,
                    .content_rect = content_rect,
                    // AppKit은 mouse-down을 받은 Metal view에 drag/up을 계속 전달한다. 따라서 도크 resize 중에도
                    // WKWebView를 숨길 필요 없이 surfaceDiff의 reframe으로 라이브 추종할 수 있다.
                    .visible = i == lr.leaf.active_term,
                });
            }
        }
    }

    // FP16c: 비활성 워크스페이스(탭)의 web Term도 집합에 남긴다 — zero rect + hidden. 집합에서 빠지면
    // surfaceDiff가 destroyed를 내고 Swift가 WKWebView를 파괴해 **미저장 CM6 버퍼가 사라진다**. 도크 분기가
    // 이미 쓰던 "존재는 유지, 가시성만 끔" 패턴을 워크스페이스 경로로 옮긴 것이다(§4). 적용 범위는 파일뿐
    // 아니라 web Term 전체라, 브라우저가 전환 뒤 흰 페이지가 되던 결함도 함께 사라진다.
    if (self.surface_initialized) {
        for (self.tabs.items, 0..) |tab, ti| {
            if (ti == self.app_window.active_tab) continue;
            for (tab.panes.items) |pane| {
                for (pane.terms.items) |term| {
                    if (term.kind != .web) continue;
                    try out.append(self.allocator, .{
                        .surface_id = term.surfaceId(),
                        .panel_kind = term.web_panel_kind,
                        .seam_edges = 0,
                        .divider_grab_bands_pt = .{},
                        .content_rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
                        .visible = false,
                    });
                }
            }
        }
    }

    // FP16: 도크는 **탐색기 전용**이라 WKWebView를 하나도 소유하지 않는다(트리는 전부 GPU 셀 chrome).
    // 파일 surface는 위 pane walk가 낸다 — 옛 도크 분기와 그에 딸린 도크-aware destroy/presence 예외는 삭제했다.

    // Phase 7e-1a: 이번 tick 활성 탭 web surface 집합(out)에 없는 nav 상태 키를 제거한다 — surface 닫힘/이동/비활성
    // 탭 이동 시 소유 url 메모리가 세션 끝까지 새지 않게(id는 앱 전역 비재사용이라 stale 오인은 없으나 소유 자원은
    // 즉시 회수). 흔한 경우 stale 0이라 바깥 while은 1회(스캔서 못 찾으면 break). fetchRemove로 iterator 무효화 없이
    // 한 건씩 지운다(스캔→break→제거→재스캔). web surface·nav 상태 수는 소수라 O(n·m) 비용 무해.
    while (self.web_nav_states.count() > 0) {
        var stale: ?u64 = null;
        var it = self.web_nav_states.keyIterator();
        scan: while (it.next()) |key_ptr| {
            const sid = key_ptr.*;
            for (out.items) |s| {
                if (s.surface_id == sid) continue :scan; // 이번 tick 존재 → 유지
            }
            stale = sid; // out에 없음 → 제거 대상
            break :scan;
        }
        const sid = stale orelse break;
        if (self.web_nav_states.fetchRemove(sid)) |kv| self.allocator.free(kv.value.url);
    }
}

/// Phase 7e-1a: browser 웹 패널의 WKWebView nav 상태를 per-surface로 upsert한다(Swift KVO → set_web_nav_state ABI).
/// 기존 엔트리가 있으면 옛 url을 free하고 새 url을 dup해 교체한다. url dup 또는 맵 성장이 OOM이면 조용히 무시한다
/// (nav 상태는 best-effort 표시용 — 실패해도 옛 상태 유지, 크래시 없음). 저장·정책은 Zig 단일 출처.
pub fn setWebNavState(self: *AppSession, surface_id: u64, can_go_back: bool, can_go_forward: bool, url: []const u8) void {
    setWebNavStateWithError(self, surface_id, can_go_back, can_go_forward, url, 0, 0);
}

/// Chromium 탭의 nav 상태 — 주소와 오류 페이지 표시(net 오류 번호·막기 규칙)를 한 번에 바꾼다(2026-11-20 — `browser.list` 가 「옛 주소 + 오류
/// 페이지」를 tick 하나라도 답하지 않게, 계획 공격 5). 실패하면(OOM) 둘 다 옛 값 그대로다.
pub fn setWebNavStateWithError(self: *AppSession, surface_id: u64, can_go_back: bool, can_go_forward: bool, url: []const u8, net_error: i32, blocked_rule: u32) void {
    const dup = self.allocator.dupe(u8, url) catch return; // OOM: 상태 미갱신(조용히 무시)
    const gop = self.web_nav_states.getOrPut(self.allocator, surface_id) catch {
        self.allocator.free(dup); // 맵 성장 OOM: dup 회수 후 미갱신
        return;
    };
    var persisted_url_changed = false;
    if (gop.found_existing) {
        // 값이 실제로 바뀐 tick에만 재렌더 요청 — 주소창 밴드(url)·nav 버튼 활성색(can_go_*)이 이 상태를 소비하므로,
        // 링크 이동으로 URL/히스토리가 바뀌면 metal_dirty를 세워야 주소창이 갱신된다("이동해도 주소 안 바뀜" 수정).
        // KVO push는 navStateDirty로 throttle돼 핫루프는 아니지만, 무변화 push(같은 값 재관측)는 재렌더 안 한다.
        const changed = gop.value_ptr.can_go_back != can_go_back or
            gop.value_ptr.can_go_forward != can_go_forward or
            gop.value_ptr.net_error != net_error or
            gop.value_ptr.blocked_rule != blocked_rule or
            !std.mem.eql(u8, gop.value_ptr.url, url);
        persisted_url_changed = !std.mem.eql(u8, gop.value_ptr.url, url);
        self.allocator.free(gop.value_ptr.url); // 옛 url 해제 후 교체
        if (changed) self.metal_dirty = true;
    } else {
        self.metal_dirty = true; // 새 상태 = 첫 주소 표시 → 재렌더
        persisted_url_changed = url.len > 0;
    }
    gop.value_ptr.* = .{ .can_go_back = can_go_back, .can_go_forward = can_go_forward, .url = dup, .net_error = net_error, .blocked_rule = blocked_rule };
    if (persisted_url_changed and app_session_mod.app_runtime.workspace_checkpoint.armed and term_ops.findTermWhere(self, surface_id, struct {
        fn pred(id: u64, term: *Term) bool {
            return term.surfaceId() == id and isBrowserTerm(term);
        }
    }.pred) != null) self.workspaceChanged(.persisted_surface);
}

/// 워크스페이스에 저장할 이 브라우저 Term 의 주소(없으면 저장하지 않는다). 사실을 모으기만 하고 고르는 규칙은 L2
/// `workspace.browserTermUrl` 하나다 — 본 주소(nav 상태)만 보던 예전 판은 엔진이 뜨기 전에 저장되거나 복원 주소가 열리지 않은(접속 거부)
/// 탭을 다음 저장에서 빠뜨려 다음 실행에 그 탭이 사라졌다(2026-11-17 실측). 상한은 주소창 이동 상한(`addr_nav_url_cap`)이다.
pub fn persistedBrowserUrl(self: *AppSession, term: *const Term) ?[]const u8 {
    const sid = term.surfaceId();
    const observed = if (webNavState(self, sid)) |nav| nav.url else "";
    return maru.session.workspace.browserTermUrl(.{
        .observed = observed,
        .pending = term.pending_url,
        .engine = if (isOsrTerm(term)) web_osr.requestFacts(sid) else null,
    }, app_session_mod.addr_nav_url_cap);
}

/// Phase 7e-1a: surface_id의 저장된 nav 상태(없으면 null). 반환 url 슬라이스는 맵 소유로 다음 mutation까지 유효
/// (ABI getter가 즉시 out 버퍼로 복사). 7e-1b 주소창 소비.
pub fn webNavState(self: *AppSession, surface_id: u64) ?WebNavState {
    return self.web_nav_states.get(surface_id);
}

/// Phase 7e-4 후속: 활성 pane의 활성 term이 browser web이면 그 surface_id, 아니면 0. browser nav 단축키
/// (⌘←/→/R)를 **키보드 포커스(WKWebView firstResponder) 유무와 무관하게** "지금 활성 탭이 browser면" 동작하게
/// 게이트하는 데 쓴다(탭만 열어 보기만 해도 되게 — 브라우저 탭 활성화 시 webView에 자동 포커스를 안 주므로
/// isWebPanelFocused만으론 놓친다). split의 비활성 pane 브라우저는 활성 pane이 아니라 0을 반환해 걸러진다.
/// 0은 유효 surface_id가 아니므로(1부터 발급) sentinel로 안전.
pub fn activeWebSurfaceId(self: *AppSession) u64 {
    const term = pane_ops.activePane(self).activeTerm();
    return if (isBrowserTerm(term)) term.surfaceId() else 0;
}

/// OSR(Chromium sidecar)이 그리는 browser 탭인가(W3b — 개발용 환경변수로만 켠다, `web_osr.zig`). 신뢰 패널(markdown)과
/// 파일 HTML 은 늘 WKWebView 다(분업 — docs/plans/web-osr-backend.md).
pub fn isOsrTerm(term: *const Term) bool {
    return isBrowserTerm(term) and web_osr.enabled();
}

/// OSR 이 들고 있는 surface 인가(처음 배치되어 레코드가 생긴 뒤에만 참 — 탭의 엔진은 `isOsrTerm` 으로 가른다, W9-0).
pub fn isOsrSurface(surface_id: u64) bool {
    return web_osr.enabled() and web_osr.owns(surface_id);
}

/// W10b: 「매번 묻기」를 다운로드 목록(앱 전역 하나)에 알린다 — 설정을 읽을 때·다시 읽을 때·설정 화면에서 바꿀 때만(마지막으로 읽은
/// 창이 이긴다). tick 마다 덮으면 창마다 설정이 다를 때(한 창만 다시 읽었다) 다운로드마다 묻기가 켜졌다 꺼졌다 했다(4 회차).
pub fn applyDownloadAsk(self: *AppSession, force: bool) void {
    // W9d①: 설정 `browser.agent-network-full` 도 같은 자리에서(읽을 때·다시 읽을 때·설정 화면·초기화) — 앱 전역 하나라 마지막으로 읽은 창이
    // 이긴다(같은 값이면 아무것도 하지 않는다).
    web_osr.setNetworkFull(self.loaded_config.config.browser.agent_network_full);
    const value = self.loaded_config.config.browser.download_ask;
    // `force` — 이 창에서 직접 바꿨다(다시 읽기·초기화·설정 화면의 이 키): 다른 창이 바꾼 전역을 이 창의 값으로 되돌린다(6 회차 —
    // 이 창의 적용값이 같다는 이유로 건너뛰어 설정 화면은 「꺼짐」인데 계속 물었다). 외관 전환 같은 관계없는 재적용은 건너뛴다.
    if (!force and self.download_ask_applied == value) return;
    self.download_ask_applied = value;
    web_osr.downloads.setAsk(value);
}

/// W10b: 이 창의 활성 pane 이 Chromium 탭이면 그 탭에서 저장할 곳을 물을 다운로드를 맡는다(초점과 상관없이 — Swift 는 창이 키일
/// 때만 부른다: 터미널에 치던 키가 저장 창 이름 칸으로 가지 않게).
pub fn takeDownloadAsk(self: *AppSession) ?*const web_osr.downloads.Entry {
    if (!web_osr.enabled() or !self.surface_initialized) return null;
    const term = pane_ops.activePane(self).activeTerm();
    if (!isOsrTerm(term)) return null;
    // 에이전트가 보이며 키를 막아 둔 탭 — 저장 창은 이름 칸이 사람이 치던 키를 받는다. 사람이 그 페이지를 누를 때까지 맡지 않는다(1 초 뒤 목록 창).
    if (term.surfaceId() == self.osr_key_hold) return null;
    if (web_osr.downloads.claimAskFor(term.surfaceId())) |entry| return entry;
    const devtools = web_osr.layerOf(term.surfaceId()); // 붙은 DevTools 가 저장하는 것(HAR 등)도 이 탭에서 묻는다(별도 창이면 그 창이)
    return if (devtools != 0) web_osr.downloads.claimAskFor(devtools) else null;
}

/// 창 tick 마다(W3b): sidecar 파이프를 비우고, 이 창 OSR 탭의 새 주소·탐색 상태를 주소창에 넣고, 안내를 띄운다.
pub fn tickWebOsr(self: *AppSession) void {
    // W4d: 설정은 chromium 을 청했는데 설치가 없다·이 macOS 에서는 돌지 않는다 — 한 번 안내(엔진은 WebKit).
    // 「자동」의 안내는 브라우저 탭을 처음 볼 때다. 주소를 치는 중이거나 다른 것이 떠 있으면 기다린다 — 토스트는 다음 키 하나를 먹는다.
    const calm = self.window_focused and self.addr_edit == null and !self.anyOverlayOpen();
    const on_tab = calm and self.surface_initialized and self.tabs.items.len != 0 and isBrowserTerm(pane_ops.activePane(self).activeTerm());
    switch (web_osr.takeInstallNotice(on_tab)) {
        .none => {},
        .not_installed => self.showNoticeKey(.web_osr_not_installed),
        .os_too_old => self.showNoticeKey(.web_osr_needs_macos13),
        .mismatch => self.showNoticeKey(.web_engine_mismatch),
        .hint => {
            std.log.scoped(.web_osr).info("browser engine: suggested installing maru-chromium", .{});
            self.showNoticeKey(.web_engine_hint);
        },
    }
    if (calm and web_osr.takeAssistiveNotice()) self.showNoticeKey(.web_engine_assistive);
    if (!web_osr.enabled()) return;
    web_osr.pump(self.allocator, @intCast(app_session_mod.monotonicMs()));
    // W6f②: sidecar 에 팝업 번호를 맡겨 둔다(앱 전역 발급기 — 쓰이지 않으면 버려진다).
    var wanted = web_osr.popupIdsWanted();
    while (wanted > 0) : (wanted -= 1) web_osr.reservePopupId(self.allocator, self.surface_ids.next());
    // W6e: 새 탭을 기다리는 탭들(tick 마다 하나를 연다 — 한 탭이 막혀도 다른 탭의 것은 연다).
    var new_tab_openers: [8]u64 = undefined;
    var new_tab_count: usize = 0;
    // W6f②: 페이지가 닫은 탭(`window.close` — 이어 받은 팝업 또는 스크립트가 닫을 수 있는 탭, tick 마다 하나).
    var page_closed: u64 = 0;
    // W10c: 문서 없이 다운로드만 한 페이지가 연 탭(tick 마다 하나).
    var download_blank: u64 = 0;
    // W6j: 페이지에 물은 닫기가 끝난 탭(tick 마다 하나).
    var asked_closed: u64 = 0;
    var asked_outcome: web_osr.CloseAskOutcome = .none;
    // 제자리에서 다른 서비스로 간 서비스 화면(tick 마다 하나 — 보이는 것만이다).
    var strayed: u64 = 0;
    const now_ms: i64 = @intCast(app_session_mod.monotonicMs());
    for (self.tabs.items) |tab| {
        for (tab.panes.items) |pane| {
            for (pane.terms.items) |term| {
                if (!isOsrTerm(term)) continue;
                const sid = term.surfaceId();
                if (page_closed == 0 and web_osr.takePageClosed(sid)) page_closed = sid;
                if (download_blank == 0 and web_osr.takeDownloadBlank(sid)) download_blank = sid;
                if (asked_closed == 0) switch (web_osr.takeCloseAsk(sid, now_ms)) {
                    .none, .waiting => {},
                    .stayed => if (std.c.getenv("MARU_WEB_OSR_TEST_INPUT") != null) std.debug.print("osr-test pageclose stayed\n", .{}),
                    .closed, .timed_out => |outcome| {
                        asked_closed = sid;
                        asked_outcome = outcome;
                    },
                };
                if (new_tab_count < new_tab_openers.len and web_osr.newTabPending(sid)) {
                    new_tab_openers[new_tab_count] = sid;
                    new_tab_count += 1;
                }
                if (web_osr.takeHistoryKey(sid)) |forward| setBrowserNavAction(self, sid, if (forward) .forward else .back);
                if (web_osr.takeNavUpdate(sid)) |nav| {
                    if (service_view_ops.strays(self, tab, term, nav.url)) strayed = sid;
                    setWebNavStateWithError(self, sid, nav.can_go_back, nav.can_go_forward, nav.url, nav.net_error, nav.blocked_rule);
                }
                if (web_osr.takeGpuNotice(sid)) self.showNoticeKey(.web_osr_gpu_unavailable);
                if (web_osr.takePrintFailed(sid)) self.showNoticeKey(.web_osr_print_failed);
                switch (web_osr.recoverDeadPage(self.allocator, sid, now_ms)) {
                    .none => {},
                    .reloaded => self.showNoticeKey(.web_osr_page_reloaded),
                    .stopped => self.showNoticeKey(.web_osr_page_stopped),
                }
                // W9d③: 에이전트 규칙이 이 탭의 요청을 막는다(사용자가 몬 탭의 이동이 막혔다·규칙이 있는 탭을 처음 몰았다 — 세대마다 한 번).
                if (web_osr.takeBlockNotice(sid)) self.showNoticeKey(.web_osr_block_notice);
                // W9d④: 에이전트의 가짜 응답(▣)이 이 탭의 내용을 바꾼다(사용자가 몬 탭의 주 프레임 문서가 가짜였다·규칙이 있는 탭을 처음 몰았다).
                if (web_osr.takeMockNotice(sid)) self.showNoticeKey(.web_osr_mock_notice);
                // W9e①: 에이전트의 기기 흉내(◫)가 이 탭이 서버·페이지에 보이는 정체를 바꾼다(사용자가 흉내 중인 에이전트 탭을 처음 몰았다).
                if (web_osr.takeEmulationNotice(sid)) self.showNoticeKey(.web_osr_emulation_notice);
                // W9e②: 사람이 몰아 에이전트의 CPU·네트워크 조건이 풀렸다(PLAN v2 §3 — 한 번).
                if (web_osr.takeConditionsNotice(sid)) self.showNoticeKey(.web_osr_conditions_released);
                // W9e②: trace 가 시작·끝났다 — 다시 짓는다(제목의 ◔).
                if (web_osr.takeTraceRedraw(sid)) self.metal_dirty = true;
                // W9e①: 흉내가 바뀌었다 — 다시 짓는다(제목의 ◫·맞춤 바깥의 어둡게 — 웹 프레임만으로는 세대만 오른다).
                if (web_osr.takeEmulationRedraw(sid)) self.metal_dirty = true;
                // 엔진이 멈췄다 — 이 탭이 있는 창이 한 번 보인다(멈춘 뒤 새로 연 탭도).
                if (web_osr.takeStoppedNotice(sid)) |notice| self.showNoticeKey(osrNoticeKey(notice));
                // W3c: 새 웹 프레임이면 이 창을 다시 그린다 — 재투영 없이 세대만 올린다(커서 페이드와 같은 길).
                // 숨은 탭도 front 는 갱신한다(다시 보일 때 옛 장이 한 프레임 비치지 않게) — CEF 가 숨은 탭은 거의
                // 안 그린다.
                if (web_osr.pollFrame(sid, self.osr_completed_generation, @intFromPtr(self))) self.metal_buffer.generation += 1;
                const layer = web_osr.layerOf(sid);
                if (layer != 0 and web_osr.pollFrame(layer, self.osr_completed_generation, @intFromPtr(self))) self.metal_buffer.generation += 1;
            }
        }
    }
    // W6e: 페이지가 연 새 탭 — tick 마다 하나(탭 목록을 도는 동안 바꾸지 않게 돈 뒤에).
    for (new_tab_openers[0..new_tab_count]) |opener| if (osrOpenNewTab(self, opener)) break;
    if (strayed != 0) service_view_ops.sendOver(self, strayed);
    if (page_closed != 0) osrClosePageClosedTab(self, page_closed);
    if (download_blank != 0) osrCloseDownloadBlankTab(self, download_blank);
    if (asked_closed != 0) osrCloseAskedTab(self, asked_closed, asked_outcome);
    // W4c: 키 대상이 바뀌었으면(탭·pane 전환·오버레이·창 키) 포커스를 옮기고 조합을 확정한다. 트랜잭션 밖 unmark 뒤 확정
    // 글이 안 왔으면 조합을 그대로 확정한다.
    syncOsrKeyTarget(self);
    if (self.osr_key_target != 0 and self.osr_ime_surface == 0) flushUnmark(self, self.osr_key_target);
    // W4b: hover 중인 탭의 커서가 바뀌었으면(페이지는 이동을 처리한 **뒤** 커서를 알린다) Swift 가 포인터를 다시 움직이지
    // 않아도 바꾸게 세운다 — 안 그러면 멈춘 자리의 커서가 한 박자 전 것으로 남는다.
    if (self.osr_hover_surface != 0) {
        // 포인터를 움직이지 않은 채 hover 가 끝났다 — 키보드로 오버레이를 열었거나 탭을 바꿨거나 탭이 닫혔다. leave 를 보내
        // 페이지의 `:hover` 를 풀고, 커서는 화살표로 돌린다(페이지가 커서를 숨겼으면 포인터가 안 보인 채 남는다 — 적대 검증).
        // 모달만 — 안내 토스트는 hover 를 풀지 않는다(`osrHover` 와 같은 판정, W6n).
        if (self.anyModalOverlayOpen() or osr_input.find(self.osr_layouts.items, self.osr_hover_surface) == null) {
            if (self.pointer_gesture_owner != .web_osr) {
                osrLeave(self, -1, -1, 0);
                self.osr_cursor_pending = .default;
            }
        } else if (web_osr.cursor(self.osr_hover_surface)) |c| if (c.generation != self.osr_hover_cursor_generation) {
            self.osr_hover_cursor_generation = c.generation;
            self.osr_cursor_pending = cursorKindOf(c.cursor);
        };
    }
    tickOsrDialog(self);
    service_view_ops.tick(self, now_ms); // 에이전트가 읽은 자리로(docs/service-views.md)
    // P0-3: 사람과 복원이 세운 이동을 보낸다 — 예전에는 Swift 가 tick 뒤에 부르는 take 안에서 나갔다(WebKit 을 걷어내면 그 take 가 사라진다).
    // 맨 끝인 이유: 이 tick 에 닫힌 탭(`osrClosePageClosedTab` 등 → `dropAddrEditIfSurface`)의 대기는 이미 비워져 보내지 않는다.
    sendOsrNavigations(self);
}

/// P0-3: Chromium 탭의 주소창 Enter·주소 띠에 놓은 링크(`addr_navigate_pending`), 새 탭·복원·에이전트 탭의 첫 주소(`pending_url`),
/// 주소창 ←→⟳ 단추(`web_nav_action_pending`)를 sidecar 로 보낸다 — 예전 drain(`take_web_addr_navigate` → `take_web_nav_action`)과 같은 차례.
/// WebKit 탭의 몫은 건드리지 않는다(Swift take 가 가져간다). 첫 주소는 sidecar 표에 있을 때만(배치 전이면 다음 tick) — 브라우저가 아직
/// 만들어지기 전이면 `navigate` 가 적어 두었다가 만들어지면 보낸다.
fn sendOsrNavigations(self: *AppSession) void {
    if (self.addr_navigate_pending) |sid| if (isOsrSurface(sid)) {
        self.addr_navigate_pending = null;
        // 사용자의 몰기를 먼저 적고 이동을 보낸다(`userNavigate` — W10a: 주소창에 친 파일 주소는 사용자가 시작한 다운로드, W9d① 적대 리뷰
        // 3 회차 W2: 설정이 꺼졌으면 좁힌 네트워크 지켜보기가 이동보다 먼저 sidecar 에 간다).
        web_osr.userNavigate(self.allocator, sid, self.addr_navigate_url_buf[0..self.addr_navigate_url_len]);
    };
    for (self.tabs.items) |tab| {
        for (tab.panes.items) |pane| {
            for (pane.terms.items) |term| {
                const url = term.pending_url orelse continue;
                if (!isOsrTerm(term)) continue;
                // OSR 탭은 wire 주소 상한까지(W6e — 페이지가 연 새 탭의 긴 링크가 4 KiB 에서 버려져 빈 탭이 됐다, 적대 검증 1 차).
                if (url.len == 0 or url.len > ws.wire.max_url_bytes) { // 방어: 저장 경로가 이미 걸렀지만 소비는 여기 단일 지점
                    self.allocator.free(url);
                    term.pending_url = null;
                    continue;
                }
                if (!web_osr.owns(term.surfaceId())) continue; // 아직 배치 전 — 다음 tick
                web_osr.navigate(self.allocator, term.surfaceId(), url);
                self.allocator.free(url);
                term.pending_url = null;
            }
        }
    }
    if (self.web_nav_action_pending) |sid| if (isOsrSurface(sid)) {
        self.web_nav_action_pending = null;
        // 0=back·1=forward·2=reload(주소창 단추 — WebNavAction 과 같은 번호).
        web_osr.navAction(self.allocator, sid, switch (self.web_nav_action_code) {
            0 => .back,
            1 => .forward,
            else => .reload,
        });
    };
}

fn osrNoticeKey(notice: web_osr.Notice) maru.i18n.Key {
    return switch (notice) {
        .gpu_unavailable => .web_osr_gpu_unavailable,
        .profile_in_use => .web_osr_profile_in_use,
        .start_failed => .web_osr_start_failed,
        .crashed_repeatedly => .web_osr_crashed,
        .version_mismatch => .web_osr_version_mismatch,
        .unverified => .web_osr_unverified,
    };
}

// ── W5a: 대화상자·파일 선택 · W5b: 권한 ──────────────────────────────────────────────────────────────────────────────
//
// sidecar 가 보낸 요청은 `web_osr` 가 탭마다 쥔다. 창은 **키보드 초점을 가진**(`osr_key_target` — 창 키·활성 pane) Chromium
// 탭의 요청만 고른다 — 뒤쪽 탭·초점 없는 옆 pane 의 대화상자는 초점이 올 때까지 기다린다(페이지는 그동안 멈춘다). 보이는데
// 초점이 없는 pane 이 기다리면 한 번 안내한다. Swift 는 maru 창에 붙는 네이티브 sheet 로 묻고 답을 돌려준다(사용자 결정
// 2026-09-25 — docs/plans/web-osr-backend.md C6).

pub const OsrDialogShown = struct { surface_id: u64, token: u64 };

fn tickOsrDialog(self: *AppSession) void {
    if (self.osr_dialog) |shown| {
        // 에이전트가 허용한 요청(`browser.permission`)도 사라진 것처럼 거둔다 — 답은 창이 사람의 허용과 같은 길로 낸다(`takeOsrAgentAllow`).
        // sheet 의 단추가 두 번째 답을 내지 않게(계획 공격 A1).
        if (web_osr.dialogPending(shown.surface_id, shown.token)) |d| if (d.agent == .none) return;
        // 떠 있던(또는 띄우려던) 요청이 사라졌다 — Swift 가 가져가기 전이면 그냥 거두고, 띄웠으면 닫게 한다.
        self.osr_dialog = null;
        if (self.osr_dialog_ready) {
            self.osr_dialog_ready = false; // Swift 가 아직 띄우지 않았다 — 키는 옮겨 가지 않았다
        } else {
            self.osr_dialog_dismiss = true;
            markFocusByApp(self, 0, web_osr.keySurface(web_osr.termOf(shown.surface_id))); // sheet 가 거두어지면 창이 키를 되찾는다 — maru 가 옮긴 것
        }
        return;
    }
    // 키보드 초점을 가진 Chromium 탭만 띄운다 — 보이기만 하는 옆 pane 이 띄우면 sheet 가 곧바로 키를 가져가, 터미널에 치던
    // 글자(비밀번호)와 Return 이 대화상자로 들어갔다(적대 검증). 초점이 그 탭으로 오면(클릭·pane 이동) 그때 뜬다.
    for (self.osr_layouts.items) |layout| {
        const d = web_osr.nextDialog(layout.surface_id) orelse continue;
        // DevTools 가 붙은 탭은 두 겹이 한 탭이다 — 콘솔에 친 `alert(1)` 은 키가 DevTools 에 있어도 곧바로 뜬다.
        // 별도 창의 콘솔에 친 것도 같다 — 대화상자는 그 탭의 창에 뜬다.
        const mine = self.osr_key_target != 0 and web_osr.tabOf(layout.surface_id) == web_osr.tabOf(self.osr_key_target);
        if (!mine and !web_osr.windowFocused(layout.surface_id)) {
            // 보이는데 초점이 없는 pane 이 답을 기다린다 — 표시 없이 얼어 있지 않게 알림 목록에 한 번 남긴다(안 읽음 배지 —
            // 적대 검증). 토스트는 쓰지 않는다: 「다음 입력이 닫는다」라 그 pane 으로 옮기는 첫 키·클릭을 먹었다(시험기 실측).
            // 그 pane 을 누르면 읽음이 된다(웹 클릭이 `markNotificationsReadBySurface`).
            if (self.osr_dialog_hinted != d.token) {
                self.osr_dialog_hinted = d.token;
                _ = notification_ops.pushNotificationHistory(self, maru.i18n.t(.web_dialog_waiting), d.origin, web_osr.termOf(layout.surface_id));
            }
            continue;
        }
        web_osr.markDialogShown(layout.surface_id, d.token, @intFromPtr(self));
        self.markNotificationsReadBySurface(web_osr.termOf(layout.surface_id)); // 기다린다는 알림은 이제 읽었다
        self.osr_dialog = .{ .surface_id = layout.surface_id, .token = d.token };
        self.osr_dialog_ready = true;
        markFocusByApp(self, self.osr_key_target, 0); // sheet 가 키를 가져간다 — maru 가 옮긴 것
        return;
    }
}

pub const OsrDialogView = struct {
    surface_id: u64,
    token: u64,
    offer_suppress: bool,
    kind: web_osr.DialogKind,
    title: []const u8,
    message: []const u8,
    default_text: []const u8,
    accept: []const u8,
    ok_label: []const u8,
    cancel_label: []const u8,
    /// 권한 요청(W5b)이 청한 종류 — Swift 가 macOS 권한(카메라·마이크·화면 녹화)을 먼저 받을지 가린다.
    permission_kinds: u32 = 0,
    permission_media: u8 = 0,
};

/// 띄울 요청(한 번). 글은 `web_osr` 가 쥔 요청(답할 때까지)과 이 창의 버퍼(다음 가져가기까지)를 빌린다. 문구는 여기서
/// 번역·조립한다(Swift 는 문장을 만들지 않는다 — docs/i18n.md §7.2).
pub fn takeOsrDialog(self: *AppSession) ?OsrDialogView {
    if (!self.osr_dialog_ready) return null;
    const shown = self.osr_dialog orelse return null;
    const d = web_osr.dialogPending(shown.surface_id, shown.token) orelse return null;
    self.osr_dialog_ready = false;
    const t = maru.i18n.t;
    var view: OsrDialogView = .{
        .surface_id = shown.surface_id,
        .token = shown.token,
        .offer_suppress = d.offer_suppress,
        .kind = d.kind,
        .title = "",
        .message = d.message,
        .default_text = d.default_text,
        .accept = d.accept,
        .ok_label = t(.web_dialog_ok),
        .cancel_label = t(.web_dialog_cancel),
    };
    switch (d.kind) {
        .alert, .confirm, .prompt => {
            view.title = if (d.origin.len == 0) t(.web_dialog_title_page) else maru.i18n.format(&self.osr_dialog_title_buf, t(.web_dialog_title), &.{.{ .s = d.origin }});
            if (d.kind == .alert) view.cancel_label = "";
        },
        .before_unload => {
            // 페이지 글이 아니라 maru 문구(CEF 도 영어 한 줄을 준다 — 페이지가 문구를 정하지 못하는 것이 떠나기 확인의 규칙).
            view.title = t(.web_dialog_leave_title);
            view.message = t(.web_dialog_leave_message);
            view.ok_label = t(.web_dialog_leave);
        },
        .file_open, .file_open_multiple, .file_open_folder, .file_save => {
            // 파일 선택은 `message` 에 페이지가 준 제목(대개 빈 글)이 있다 — 창의 안내는 maru 문구. 저장은 페이지에 **쓰기**를
            // 맡기는 선택이라 올리기 문구를 쓰지 않는다(적대 검증).
            view.title = d.message;
            view.message = t(if (d.kind == .file_save) .web_file_save_message else .web_file_pick_message);
        },
        .permission => {
            view.title = if (d.origin.len == 0) t(.web_permission_title_page) else maru.i18n.format(&self.osr_dialog_title_buf, t(.web_permission_title), &.{.{ .s = d.origin }});
            view.message = permissionMessage(&self.osr_dialog_message_buf, d.permission_kinds, d.permission_media);
            view.ok_label = t(.web_permission_allow);
            view.cancel_label = t(.web_permission_block);
            view.permission_kinds = d.permission_kinds;
            view.permission_media = d.permission_media;
        },
    }
    return view;
}

/// 권한 요청 sheet 의 본문 — 청한 권한을 한 줄씩(「• 카메라」), 프롬프트면 기억 안내를 붙인다(허용·차단은 Chromium 이 그
/// 사이트에 기억한다 — 사용자 결정 2026-09-25). 미디어 요청은 기억하지 않고(W5b 실측), 위치는 저장된 허용이 있어도 매번 다시
/// 묻고(실측), 파일 편집은 방문 동안만이라 그 둘만 청하면 안내를 붙이지 않는다(적대 검증). 버퍼가 모자라면 앞쪽 줄까지만.
fn permissionMessage(buf: []u8, kinds: u32, media: u8) []const u8 {
    const t = maru.i18n.t;
    var len: usize = 0;
    // 두 비트가 한 이름으로 이어진다(저장소 접근 둘·로컬 네트워크 둘) — 같은 줄을 두 번 쓰지 않는다.
    var written: std.EnumSet(maru.i18n.Key) = .empty;
    const Line = struct {
        fn add(out: []u8, at: *usize, name: []const u8) void {
            const bullet = "• ";
            const need = @as(usize, @intFromBool(at.* > 0)) + bullet.len + name.len;
            if (at.* + need > out.len) return;
            if (at.* > 0) {
                out[at.*] = '\n';
                at.* += 1;
            }
            @memcpy(out[at.*..][0..bullet.len], bullet);
            at.* += bullet.len;
            @memcpy(out[at.*..][0..name.len], name);
            at.* += name.len;
        }
    };
    inline for (@import("type_info_fields").fields(ws.message.MediaPermission)) |field| {
        const which: ws.message.MediaPermission = @fromBackingInt(@intCast(field.value));
        if (media & which.bit() != 0 and !written.contains(mediaName(which))) {
            written.insert(mediaName(which));
            Line.add(buf, &len, t(mediaName(which)));
        }
    }
    inline for (@import("type_info_fields").fields(ws.message.PermissionKind)) |field| {
        const which: ws.message.PermissionKind = @fromBackingInt(@intCast(field.value));
        if (kinds & which.bit() != 0 and !written.contains(permissionName(which))) {
            written.insert(permissionName(which));
            Line.add(buf, &len, t(permissionName(which)));
        }
    }
    const not_remembered = ws.message.PermissionKind.geolocation.bit() | ws.message.PermissionKind.file_system_access.bit();
    // 위치는 허용을 maru 가 그 탭에서 다시 시작할 때까지 기억한다(W5b2) — 그 범위를 적는다(2 차 적대 검증 — 적지 않으면 동의
    // 문구와 실제가 달랐다).
    const location_only = kinds == ws.message.PermissionKind.geolocation.bit();
    if (kinds & ~not_remembered != 0 or location_only) {
        const note = t(if (location_only) .web_permission_location_note else .web_permission_remembered);
        if (len + 2 + note.len <= buf.len) {
            @memcpy(buf[len..][0..2], "\n\n");
            len += 2;
            @memcpy(buf[len..][0..note.len], note);
            len += note.len;
        }
    }
    return buf[0..len];
}

fn mediaName(which: ws.message.MediaPermission) maru.i18n.Key {
    return switch (which) {
        .microphone => .perm_microphone,
        .camera => .perm_camera,
        .screen_audio => .perm_screen_audio,
        .screen => .perm_screen,
    };
}

fn permissionName(which: ws.message.PermissionKind) maru.i18n.Key {
    return switch (which) {
        .ar_session => .perm_ar_session,
        .camera_pan_tilt_zoom => .perm_camera_pan_tilt_zoom,
        .camera => .perm_camera,
        .captured_surface_control => .perm_captured_surface_control,
        .clipboard => .perm_clipboard,
        .top_level_storage_access, .storage_access => .perm_storage_access,
        .disk_quota => .perm_disk_quota,
        .local_fonts => .perm_local_fonts,
        .geolocation => .perm_geolocation,
        .hand_tracking => .perm_hand_tracking,
        .identity_provider => .perm_identity_provider,
        .idle_detection => .perm_idle_detection,
        .microphone => .perm_microphone,
        .midi_sysex => .perm_midi_sysex,
        .multiple_downloads => .perm_multiple_downloads,
        .notifications => .perm_notifications,
        .keyboard_lock => .perm_keyboard_lock,
        .pointer_lock => .perm_pointer_lock,
        .protected_media_identifier => .perm_protected_media_identifier,
        .register_protocol_handler => .perm_register_protocol_handler,
        .vr_session => .perm_vr_session,
        .web_app_installation => .perm_web_app_installation,
        .window_management => .perm_window_management,
        .file_system_access => .perm_file_system_access,
        .local_network_access, .local_network => .perm_local_network,
        .loopback_network => .perm_loopback_network,
        .sensors => .perm_sensors,
    };
}

pub fn takeOsrDialogDismiss(self: *AppSession) bool {
    const v = self.osr_dialog_dismiss;
    self.osr_dialog_dismiss = false;
    return v;
}

fn clearShown(self: *AppSession, surface_id: u64, token: u64) void {
    const shown = self.osr_dialog orelse return;
    if (shown.surface_id != surface_id or shown.token != token) return;
    self.osr_dialog = null;
    self.osr_dialog_ready = false;
}

pub fn osrDialogReply(self: *AppSession, surface_id: u64, token: u64, accept: bool, text: []const u8, suppress: bool) void {
    // W9c②: 사용자가 sheet 로 답했다 — 그 답이 부른 다음 대화상자는 사용자 것이다(이미 사라진 요청이면 답이 아니다).
    if (web_osr.dialogPending(surface_id, token) != null) web_osr.noteUserAction(surface_id);
    web_osr.replyDialog(self.allocator, surface_id, token, accept, text, suppress, .human);
    clearShown(self, surface_id, token);
}

pub fn osrFileDialogPath(self: *AppSession, surface_id: u64, token: u64, path: []const u8) void {
    web_osr.fileDialogPath(self.allocator, surface_id, token, path);
}

pub fn osrFileDialogReply(self: *AppSession, surface_id: u64, token: u64, accept: bool) void {
    if (web_osr.dialogPending(surface_id, token) != null) web_osr.noteUserAction(surface_id); // W9c②: 위와 같다
    web_osr.replyFileDialog(self.allocator, surface_id, token, accept, .human);
    clearShown(self, surface_id, token);
}

/// W5b2: 아직 맡지 않은 기억된 위치 요청 하나(sheet 없이 좌표만 구한다 — 이 창이 맡는다).
pub fn takeOsrLocation(self: *AppSession) ?OsrDialogShown {
    const next = web_osr.nextLocation(@intFromPtr(self)) orelse return null;
    return .{ .surface_id = next.surface_id, .token = next.token };
}

pub const LocationStatus = enum(u32) { position = 0, unavailable = 1, blocked = 2 };

pub const OsrAgentAllow = struct { surface_id: u64, token: u64, kinds: u32, media: u8 };

/// 에이전트가 허용한 권한 요청 하나(모든 탭에서 — 이 창이 맡는다). Swift 가 사람의 허용 단추와 같은 함수로 답한다(macOS 권한 → 위치면 좌표 →
/// `osrPermissionReply`·`osrLocationReply`).
pub fn takeOsrAgentAllow(self: *AppSession) ?OsrAgentAllow {
    const next = web_osr.nextAgentAllow(@intFromPtr(self)) orelse return null;
    return .{ .surface_id = next.surface_id, .token = next.token, .kinds = next.kinds, .media = next.media };
}

/// W5b2: sheet 가 닫혔지만 답은 나중에 온다(위치 — macOS 위치 창·좌표를 기다린다). 이 창의 표시만 풀어 다른 탭의 대화상자가
/// 기다리지 않게 한다(요청은 이 창이 맡은 채 남아 같은 탭의 다음 요청은 답을 기다린다 — 적대 검증).
pub fn osrDialogRelease(self: *AppSession, surface_id: u64, token: u64) void {
    clearShown(self, surface_id, token);
}

/// W5b2: 위치 요청의 좌표. 처음 요청(sheet 에서 허용)이면 macOS 가 막았을 때 못 물음(사용자는 사이트를 허용했다 — 기억·embargo
/// 가 쌓이지 않게 — 카메라와 같다), 기억된 요청이면 허용과 「없음」(되풀이된 못 물음이 embargo 가 되지 않게). 답했으면 true.
pub fn osrLocationReply(self: *AppSession, surface_id: u64, token: u64, status: LocationStatus, position: web_osr.Position) bool {
    const d = web_osr.dialogPending(surface_id, token) orelse {
        clearShown(self, surface_id, token);
        return false;
    };
    const remembered = d.remembered;
    // W9e② v20c N3: sheet 의 답은 사람이 그 탭을 쓴 것이다(trace 를 버리고 조건을 푼다). 기억된 요청은 sheet 없이 maru 가 답한다. 에이전트가
    // 허용한 요청은 에이전트의 답이다(`browser.permission`).
    const by: web_osr.ReplyBy = if (d.agent != .none) .agent else if (remembered) .program else .human;
    const answered = switch (status) {
        .position => web_osr.replyLocation(self.allocator, surface_id, token, position, .accept, by),
        .unavailable => web_osr.replyLocation(self.allocator, surface_id, token, null, .accept, by),
        .blocked => web_osr.replyLocation(self.allocator, surface_id, token, null, if (remembered) .accept else .ignore, by),
    };
    clearShown(self, surface_id, token);
    return answered;
}

/// 답했으면 true — 요청이 이미 사라졌으면(이동·닫힘) false(Swift 는 그때 macOS 안내를 띄우지 않는다).
pub fn osrPermissionReply(self: *AppSession, surface_id: u64, token: u64, result: ws.message.PermissionResult) bool {
    // 에이전트가 허용한 요청이면 에이전트의 답이다(sheet 가 아니라 창이 대신 낸 답 — `takeOsrAgentAllow`).
    const by: web_osr.ReplyBy = if (web_osr.dialogPending(surface_id, token)) |d| (if (d.agent != .none) .agent else .human) else .human;
    const answered = web_osr.replyPermission(self.allocator, surface_id, token, result, by);
    clearShown(self, surface_id, token);
    return answered;
}

/// Swift 가 sheet 에 쓰는 나머지 문구(번역·조립은 Zig — docs/i18n.md §7.2). 0 = 억제 선택, 1 = 폴더 올리기 확인 제목(`number`
/// 는 파일 수), 2 = 올리기 단추, 3 = 취소 단추, 4 = 폴더가 너무 크다(`number` 는 상한), 5 = 권한 닫기 단추(W5b), 6 = macOS 가
/// Maru 의 장치 사용을 막았다(`number` 는 장치 — 0 카메라·1 마이크·2 화면 기록·3 위치 서비스(W5b2) — 화면 기록은 다시 시작해야
/// 반영된다는 안내를 붙인다), 7 = 시스템 설정 열기 단추, 8 = 확인 단추.
pub fn osrDialogString(which: u32, number: i64, buf: []u8) []const u8 {
    const t = maru.i18n.t;
    return switch (which) {
        0 => maru.i18n.format(buf, t(.web_dialog_suppress), &.{}),
        1 => maru.i18n.format(buf, t(.web_folder_upload_title), &.{.{ .d = number }}),
        2 => maru.i18n.format(buf, t(.web_folder_upload), &.{}),
        3 => maru.i18n.format(buf, t(.web_dialog_cancel), &.{}),
        4 => maru.i18n.format(buf, t(.web_folder_too_many), &.{.{ .d = number }}),
        5 => maru.i18n.format(buf, t(.web_permission_close), &.{}),
        6 => maru.i18n.format(buf, t(if (number == 2) .web_permission_macos_blocked_restart else .web_permission_macos_blocked), &.{.{ .s = t(switch (number) {
            0 => .web_device_camera,
            1 => .web_device_microphone,
            3 => .web_device_location,
            else => .web_permission_screen_recording,
        }) }}),
        7 => maru.i18n.format(buf, t(.web_permission_open_settings), &.{}),
        8 => maru.i18n.format(buf, t(.web_dialog_ok), &.{}),
        else => buf[0..0],
    };
}

/// 이번 tick 배치 중 OSR 탭을 sidecar 에 맞추고 WKWebView 전이 집합에서 뺀다 — Swift 가 그 탭에 WKWebView 를 만들지
/// 않게. 창의 scale 로 DIP 크기를 정한다. 파괴는 여기서 하지 않는다(배치에서 빠진 탭은 다른 창으로 옮겨졌을 수 있다 —
/// Term 이 실제로 사라질 때 `destroyTerm` 이 한다).
fn routeOsrLayouts(self: *AppSession) void {
    const now: i64 = @intCast(app_session_mod.monotonicMs());
    self.osr_layouts.clearRetainingCapacity();
    var i: usize = 0;
    while (i < self.web_cur_scratch.items.len) {
        const layout = self.web_cur_scratch.items[i];
        const term = term_ops.termBySurfaceId(self, layout.surface_id) orelse {
            i += 1;
            continue;
        };
        if (!isOsrTerm(term)) {
            i += 1;
            continue;
        }
        // DevTools 의 별도 창 — 이 tick 에 그 화면이 끝났거나 다시 붙었으면 배치하지 않는다(창은 곧 거둔다). 배치하면 없어진 번호로 빈 브라우저를 새로
        // 만들거나, 탭 안의 화면을 이 창의 크기로 되돌린다.
        if (self.devtools_window and !web_osr.inOwnWindow(layout.surface_id)) {
            _ = self.web_cur_scratch.orderedRemove(i);
            continue;
        }
        // W4b: divider 잡는 띠(pt → backing px) — 그 안의 클릭·hover 는 divider 것이다(WKWebView 의 hitTest 통과와 같은 자리).
        const scale: f64 = @as(f64, @floatFromInt(@max(self.scale_milli, 1))) / 1000.0;
        const body: app_session_mod.OsrLayout = .{
            .surface_id = layout.surface_id,
            .rect = layout.content_rect,
            .seam_edges = layout.seam_edges,
            .left_band_px = layout.divider_grab_bands_pt.left * scale,
            .right_band_px = layout.divider_grab_bands_pt.right * scale,
            .bottom_band_px = layout.divider_grab_bands_pt.bottom * scale,
        };
        const shown = layout.visible and layout.content_rect.w > 0 and layout.content_rect.h > 0;
        // DevTools 가 붙은 탭 — 밑에 깔리는 겹(화면, 분리했으면 틀)은 본문 전체, 페이지는 화면이 정한 자리다. 화면이 자리를 알리기 전에는 페이지가 본문을
        // 다 쓴다.
        const devtools = web_osr.layerOf(layout.surface_id);
        const placed = if (devtools != 0) web_osr.devtoolsPage(layout.surface_id) else null;
        const page: ?app_session_mod.OsrLayout = if (placed) |p| osr_input.pageLayer(body, p, self.scale_milli) else body;
        web_osr.ensure(self.allocator, .{
            .surface_id = layout.surface_id,
            .width_px = if (page) |p| p.rect.w else 0, // 0 이면 크기를 그대로 둔다
            .height_px = if (page) |p| p.rect.h else 0,
            .visible = layout.visible,
        }, self.scale_milli, now);
        // W3c: 이 창이 그릴 rect(보이는 것만). 매 tick 새로 모은다. 페이지가 화면보다 앞이다 — 누름은 먼저 맞는 것이 받고, 그리기는 `osrQuads` 가
        // 화면을 먼저 깐다.
        if (shown) if (page) |p| self.osr_layouts.append(self.allocator, p) catch {};
        if (devtools != 0) {
            web_osr.ensure(self.allocator, .{ .surface_id = devtools, .width_px = body.rect.w, .height_px = body.rect.h, .visible = layout.visible }, self.scale_milli, now);
            if (shown and placed != null) {
                var under = body;
                under.surface_id = devtools;
                self.osr_layouts.append(self.allocator, under) catch {};
            }
        }
        const resting = web_osr.restingFrame(layout.surface_id);
        if (resting != 0) web_osr.ensure(self.allocator, .{ .surface_id = resting, .width_px = 0, .height_px = 0, .visible = false }, self.scale_milli, now);
        _ = self.web_cur_scratch.orderedRemove(i);
    }
}

/// W3c: 이번 프레임(세대 `frame_generation`)에 그릴 OSR 본문 — 보이는 탭마다 front IOSurface 를 본문 rect(창 backing px,
/// 좌상단)에 1:1 로 붙인다. 장은 DIP 올림이라 rect 보다 크거나 같다 — UV 로 rect 만큼만 자른다(늘리지 않아 흐려지지
/// 않는다). 장이 rect 보다 작으면(크기 변경 중 옛 링) 장 크기만 그리고 나머지는 그리지 않는다. 그린 탭에는 이 세대를
/// 적어 GPU 소비자 규칙(`web_osr_view`)이 쓴다.
pub fn osrQuads(self: *AppSession, frame_generation: u64, out: []OsrQuad) usize {
    if (!web_osr.enabled()) return 0;
    var n: usize = 0;
    // DevTools 화면을 먼저 깔고 그 위에 페이지를 그린다.
    for ([_]bool{ true, false }) |under| for (self.osr_layouts.items) |layout| {
        if (n == out.len) break;
        if ((web_osr.termOf(layout.surface_id) != layout.surface_id) != under) continue;
        const f = web_osr.front(layout.surface_id) orelse continue;
        if (f.width == 0 or f.height == 0) continue;
        const w = @min(layout.rect.w, f.width);
        const h = @min(layout.rect.h, f.height);
        out[n] = .{
            .iosurface = f.surface,
            .dest_x = @floatFromInt(layout.rect.x),
            .dest_y = @floatFromInt(layout.rect.y),
            .dest_w = @floatFromInt(w),
            .dest_h = @floatFromInt(h),
            .u1 = @as(f32, @floatFromInt(w)) / @as(f32, @floatFromInt(f.width)),
            .v1 = @as(f32, @floatFromInt(h)) / @as(f32, @floatFromInt(f.height)),
        };
        web_osr.drew(layout.surface_id, frame_generation, @intFromPtr(self));
        n += 1;
        // W6a②: 열린 팝업 위젯(`<select>` 목록 등)을 그 본문 바로 위에 — 같은 pass 라 모달 오버레이 아래다.
        if (n < out.len) if (web_osr.popupFront(layout.surface_id)) |p| {
            const scale: f64 = if (self.scale_milli == 0) 1.0 else @as(f64, @floatFromInt(self.scale_milli)) / 1000.0;
            if (osr_input.popupQuad(layout.rect, p.bounds, scale, p.front.width, p.front.height)) |q| {
                out[n] = .{ .iosurface = p.front.surface, .dest_x = q.x, .dest_y = q.y, .dest_w = q.w, .dest_h = q.h, .u0 = q.u0, .v0 = q.v0, .u1 = q.u1, .v1 = q.v1 };
                web_osr.drewPopup(layout.surface_id, frame_generation, @intFromPtr(self));
                n += 1;
            }
        };
    };
    return n;
}

// ── W9e①: 줄여 보이는 흉내 화면의 테두리(계획 §11 — 사용자 결정 Q3) ──────────────────────────────────────────
// 흉내 화면을 pane 에 맞춰 줄이면(Chromium 의 `scale`) 그 사각형(pane 왼쪽 위, 흉내 폭·높이 × fit)만 페이지다 — 그 밖은 Chromium 이 뿌리 배경으로
// 칠해 페이지처럼 보였다(실측 E1). maru 가 그 밖을 어둡게 하고 1 pt 테두리를 그어 「여기까지가 흉내 화면」 을 보인다. 흉내 화면이 pane 보다 작아도
// 같다(맞춤 1 — 남는 자리). 사이트 밖(사용자 탭 — 걸려 있지 않다)이나 흉내 화면이 없으면 그리지 않는다(`web_osr.emulationShown`).

const metal_frame = maru.renderer.metal_frame;
/// 바깥의 어둡게(검정 60 %)·테두리 청록(◫ 와 같은 색).
pub const emulation_dim_color: u32 = 0x99000000;
pub const emulation_outline_color: u32 = 0xFF20A39E;

/// 본문 rect(backing px)와 사용자가 보는 흉내 화면 크기(backing px)로 그릴 사각형들 — 오른쪽 띠·아래 띠(어둡게)와 테두리. 흉내 화면이 pane 을
/// 다 덮으면 띠는 없고 테두리만(가장자리에 겹친다 — 보이지 않을 만큼 얇다)도 그리지 않는다.
pub fn emulationFrameQuads(rect: osr_input.Rect, shown_w: f32, shown_h: f32, line: f32, out: *[3]metal_frame.GpuQuad) []metal_frame.GpuQuad {
    const x: f32 = @floatFromInt(rect.x);
    const y: f32 = @floatFromInt(rect.y);
    const w: f32 = @floatFromInt(rect.w);
    const h: f32 = @floatFromInt(rect.h);
    if (!(shown_w > 0) or !(shown_h > 0) or w <= 0 or h <= 0) return out[0..0];
    const ew = @min(@round(shown_w), w);
    const eh = @min(@round(shown_h), h);
    if (ew >= w and eh >= h) return out[0..0];
    var n: usize = 0;
    const base: metal_frame.GpuQuad = .{ .x = 0, .y = 0, .w = 0, .h = 0, .corner_radii = .{ 0, 0, 0, 0 }, .border_widths = .{ 0, 0, 0, 0 }, .fill_color0 = emulation_dim_color, .fill_color1 = emulation_dim_color, .border_color = 0, .gradient_kind = 0, .layer = metal_frame.quad_layer.image_backdrop, .clip_x = x, .clip_y = y, .clip_w = w, .clip_h = h };
    if (ew < w) {
        out[n] = base;
        out[n].x = x + ew;
        out[n].y = y;
        out[n].w = w - ew;
        out[n].h = h;
        n += 1;
    }
    if (eh < h) {
        out[n] = base;
        out[n].x = x;
        out[n].y = y + eh;
        out[n].w = ew;
        out[n].h = h - eh;
        n += 1;
    }
    out[n] = base;
    out[n].x = x;
    out[n].y = y;
    out[n].w = ew;
    out[n].h = eh;
    out[n].fill_color0 = 0;
    out[n].fill_color1 = 0;
    out[n].border_widths = .{ line, line, line, line };
    out[n].border_color = emulation_outline_color;
    n += 1;
    return out[0..n];
}

/// 이 창이 그리는 OSR 본문마다 흉내 화면의 테두리를 뒤판 자리에 붙인다(per-frame — 부른 쪽이 그 자리를 먼저 비웠다).
pub fn appendEmulationFrames(self: *AppSession) void {
    if (!web_osr.enabled()) return;
    const scale: f32 = if (self.scale_milli == 0) 1.0 else @as(f32, @floatFromInt(self.scale_milli)) / 1000.0;
    for (self.osr_layouts.items) |layout| {
        const shown = web_osr.emulationShown(layout.surface_id) orelse continue;
        var quads: [3]metal_frame.GpuQuad = undefined;
        for (emulationFrameQuads(layout.rect, shown.w * scale, shown.h * scale, @max(1, @round(scale)), &quads)) |q| self.gpu_quads.append(self.allocator, q) catch {};
    }
}

// 이 테스트가 증명하는 것(W9e①): 줄여 보이는 흉내 화면은 오른쪽·아래 띠를 어둡게 하고 테두리를 긋는다(본문 rect 로 잘린다), 흉내 화면이 pane 을
// 다 덮으면 아무것도 그리지 않는다, 크기를 모르면 그리지 않는다. 사용자가 「그 밖도 페이지」 로 오해하지 않게 하는 신호다(실측 E1).
test "W9e①: 흉내 화면 테두리 — 오른쪽·아래 띠는 어둡게, 테두리는 흉내 화면을 두르고 본문 rect 로 잘린다, pane 을 다 덮으면 없다" {
    var quads: [3]metal_frame.GpuQuad = undefined;
    const rect: osr_input.Rect = .{ .x = 100, .y = 50, .w = 1280, .h = 800 };
    // 390×844 @fit 0.4739 (DIP 184.8×400) × 창 배율 2 = 369.6×800 px — 오른쪽 띠만.
    const q = emulationFrameQuads(rect, 369.6, 800, 2, &quads);
    try std.testing.expectEqual(@as(usize, 2), q.len);
    try std.testing.expectEqual(@as(f32, 470), q[0].x);
    try std.testing.expectEqual(@as(f32, 910), q[0].w);
    try std.testing.expectEqual(emulation_dim_color, q[0].fill_color0);
    try std.testing.expectEqual(@as(f32, 370), q[1].w); // 테두리 — 흉내 화면
    try std.testing.expectEqual(emulation_outline_color, q[1].border_color);
    try std.testing.expectEqual(@as(u32, 0), q[1].fill_color0);
    try std.testing.expectEqual(@as(f32, 1280), q[1].clip_w);
    try std.testing.expectEqual(metal_frame.quad_layer.image_backdrop, q[0].layer);
    // pane 보다 작은 흉내 화면 — 오른쪽·아래 띠 둘.
    const small = emulationFrameQuads(rect, 640, 400, 2, &quads);
    try std.testing.expectEqual(@as(usize, 3), small.len);
    try std.testing.expectEqual(@as(f32, 450), small[1].y);
    try std.testing.expectEqual(@as(f32, 640), small[1].w);
    try std.testing.expectEqual(@as(usize, 0), emulationFrameQuads(rect, 1280, 800, 2, &quads).len); // 다 덮는다
    try std.testing.expectEqual(@as(usize, 0), emulationFrameQuads(rect, 0, 0, 2, &quads).len);
}

// W9e① 변이 시험: 테두리는 선 굵기를 싣는다(굵기 0 이면 보이지 않는다), 흉내 화면이 본문보다 넓으면 본문 폭으로 자른다(아래 띠·테두리가
// 본문 밖으로 넘지 않는다 — 오른쪽 띠는 없다).
test "W9e① 변이: 흉내 화면 테두리의 굵기와 넓은 흉내 화면의 자르기" {
    var quads: [3]metal_frame.GpuQuad = undefined;
    const rect: osr_input.Rect = .{ .x = 100, .y = 50, .w = 1280, .h = 800 };
    const q = emulationFrameQuads(rect, 369.6, 800, 2, &quads);
    try std.testing.expectEqual(@as(f32, 2), q[q.len - 1].border_widths[0]);
    try std.testing.expectEqual(@as(f32, 2), q[q.len - 1].border_widths[3]);
    const wide = emulationFrameQuads(rect, 1500, 400, 2, &quads);
    try std.testing.expectEqual(@as(usize, 2), wide.len); // 아래 띠·테두리
    try std.testing.expectEqual(@as(f32, 1280), wide[0].w);
    try std.testing.expectEqual(@as(f32, 1280), wide[1].w);
}

// ── W4b: 포인터(C5 — 마우스 게이트·제스처 주인·포커스 주인·창) ─────────────────────────────────────────────
// 판정은 이 창이 마지막 tick 에 그린 본문(`osr_layouts`)으로만 한다 — 다른 창의 같은 좌표는 이 창 것이 아니다. 오버레이
// 게이트는 호출자(`mouse`·`scrollWheel`)가 앞에서 끝냈고, hover 만 여기서 본다(hover 경로는 게이트가 흩어져 있다).

const osr_input = maru.session.web_osr_input;

fn osrDip(self: *AppSession, layout: app_session_mod.OsrLayout, x_px: f64, y_px: f64) osr_input.Point {
    return osr_input.toDip(layout.rect, x_px, y_px, self.scale_milli);
}

/// 본문 위의 누름(kind 1·4·5). 왼쪽 누름이면 그 탭을 활성으로 올린다(WKWebView `webPanelPrimaryDown` 과 같은 길 — 알림 읽음·
/// 작업 공간 입력 포커스). 누름은 제스처 주인이 되어 끌기·뗌을 받는다. 같은 탭의 제스처가 살아 있으면(왼쪽으로 끄는 중
/// 오른쪽) 주인을 바꾸지 않고 그 버튼의 down 만 보탠다. 본문이 아니면 false(아래 일반 라우팅으로).
pub fn osrMouseDown(self: *AppSession, kind: i32, x_px: f64, y_px: f64, xterm_button: i32, mods: i32) bool {
    if (self.osr_layouts.items.len == 0) return false;
    const count = osr_input.clickCount(kind) orelse return false;
    // 제스처가 살아 있으면(왼쪽으로 끄는 중 다른 버튼) 누른 자리가 본문 밖이어도 그 탭이 받는다 — 페이지가 capture 를 쥐고 있다.
    const owned: ?app_session_mod.OsrLayout = if (self.pointer_gesture_owner == .web_osr) osr_input.find(self.osr_layouts.items, self.pointer_gesture_owner.web_osr.surface_id) else null;
    const layout = owned orelse osr_input.hit(self.osr_layouts.items, x_px, y_px) orelse return false;
    // 사람이 그 페이지를 눌렀다(어느 단추든) — 에이전트가 보이며 막아 둔 키를 이제 그 페이지에 준다(`browser.show`).
    if (owned == null) releaseKeyHold(self, web_osr.termOf(layout.surface_id));
    const button = osr_input.button(xterm_button) orelse return true; // 모르는 버튼 — 본문 것이니 삼킨다
    var held = osr_input.Held.one(button);
    if (owned != null) {
        held = self.pointer_gesture_owner.web_osr.held.with(button, true);
        self.pointer_gesture_owner.web_osr.held = held;
    } else {
        const tab = web_osr.termOf(layout.surface_id);
        if (button == .left) web_osr.focusLayer(layout.surface_id); // DevTools 가 붙은 탭 — 키는 누른 겹으로 간다
        if (button == .left and self.activateSurfaceById(tab)) {
            self.markNotificationsReadBySurface(tab);
            self.focusWorkspaceInput();
        }
        // 활성으로 올린 탭에 키 포커스를 **누름보다 먼저** 준다 — 입력칸을 누르면 caret 이 서게(W4c).
        syncOsrKeyTarget(self);
        // 주인을 먼저 세운다 — 옛 제스처의 capture_lost 가 새 down 보다 먼저 가게(적대 검증 — 순서가 거꾸로였다).
        self.beginPointerGesture(.{ .web_osr = .{ .surface_id = layout.surface_id, .first = button, .held = held, .click_count = count } });
    }
    _ = web_osr.sendInput(self.allocator, .{ .mouse = .{
        .browser = layout.surface_id,
        .kind = .down,
        .button = button,
        .point = osrDip(self, layout, x_px, y_px),
        .modifiers = osr_input.modifiers(mods, held),
        .click_count = count,
    } });
    self.metal_dirty = true;
    return true;
}

/// 제스처 주인이 Chromium 탭이면 끌기(2)·뗌(3)을 그 탭에 보낸다 — 본문 밖이어도(C5 — rect 밖 클램프 없음). 뗌은 그
/// 버튼만 떼고, 눌린 버튼이 모두 떼어지면 끝난다. 탭이 이 창의 배치에서 사라졌으면(닫힘·숨김·다른 창으로) 제스처를 끝내고
/// capture 를 놓게 한다.
pub fn osrGesture(self: *AppSession, kind: i32, x_px: f64, y_px: f64, mods: i32, xterm_button: i32) bool {
    if (self.pointer_gesture_owner != .web_osr) return false;
    const g = self.pointer_gesture_owner.web_osr;
    const layout = osr_input.find(self.osr_layouts.items, g.surface_id) orelse {
        self.finishPointerGesture();
        _ = web_osr.sendInput(self.allocator, .{ .capture_lost = g.surface_id });
        return true;
    };
    const point = osrDip(self, layout, x_px, y_px);
    if (kind == 2) {
        _ = web_osr.sendInput(self.allocator, .{ .mouse = .{ .browser = g.surface_id, .kind = .move, .point = point, .modifiers = osr_input.modifiers(mods, g.held) } });
        return true;
    }
    // 이 제스처가 누르지 않은 버튼의 뗌(본문 밖에서 누른 버튼)은 삼킨다.
    const button = osr_input.button(xterm_button) orelse return true;
    if (!g.held.has(button)) return true;
    const held = g.held.with(button, false);
    if (held.empty()) self.finishPointerGesture() else self.pointer_gesture_owner.web_osr.held = held;
    _ = web_osr.sendInput(self.allocator, .{ .mouse = .{
        .browser = g.surface_id,
        .kind = .up,
        .button = button,
        .point = point,
        .modifiers = osr_input.modifiers(mods, held),
        .click_count = if (button == g.first) g.click_count else 1,
    } });
    return true;
}

/// 끊긴 제스처(`cancelPointerGesture`) — 페이지가 잡은 capture 를 놓게 한다.
pub fn osrCaptureLost(self: *AppSession, surface_id: u64) void {
    _ = web_osr.sendInput(self.allocator, .{ .capture_lost = surface_id });
}

/// 버튼 없는 이동(hover). 본문 위면 그 탭에 이동을 보내고 페이지 커서를 돌려준다. 모달 오버레이가 열렸거나(안내 토스트는 아니다 —
/// W6n) 본문 밖이면 hover
/// 하던 탭에 leave 를 보내고 null. 본문으로 들어오면 창의 일반 hover 를 창 밖 좌표로 한 번 돌려 다른 강조(사이드바·탭·
/// 상태바·도크)를 모두 내린다 — 본문 위에서는 일반 hover 가 돌지 않아 곧장 들어오면 강조가 남는다(적대 검증).
/// Chromium 탭 제스처 중(끄는 중 수식키를 눌러 hover 가 불린 경우)에는 아무것도 보내지 않는다 — 버튼 비트가 빠진 move 나
/// leave 가 가면 페이지는 끌기가 끝난 것으로 본다(적대 검증).
pub fn osrHover(self: *AppSession, x_px: f64, y_px: f64, mods: i32) ?app_session_mod.CursorKind {
    if (self.pointer_gesture_owner == .web_osr) {
        const c = web_osr.cursor(self.pointer_gesture_owner.web_osr.surface_id) orelse return .default;
        return cursorKindOf(c.cursor);
    }
    // 입력을 막는 모달(확인·설정·팔레트·메뉴 등)이 열려 있으면 hover 를 보내지 않는다. 안내 토스트는 막지 않는다(W6n — 토스트가 떠
    // 있는 동안 링크 강조·툴팁이 사라졌다. WebKit 탭은 원래 토스트와 상관없이 hover 를 받는다). 누름은 여전히 토스트를 먼저 닫는다.
    const layout: ?app_session_mod.OsrLayout = if (self.anyModalOverlayOpen()) null else osr_input.hit(self.osr_layouts.items, x_px, y_px);
    const now: u64 = if (layout) |l| l.surface_id else 0;
    if (self.osr_hover_surface != 0 and self.osr_hover_surface != now) osrLeave(self, x_px, y_px, mods);
    const l = layout orelse return null;
    if (self.osr_hover_surface != l.surface_id) {
        // 창 밖 좌표로 일반 hover 를 한 번 — 여기(osrHover)는 hover 중인 탭이 없어 null 로 흘러 모든 강조를 내린다.
        _ = self.hoverCursor(-1, -1, 0);
        self.osr_hover_surface = l.surface_id;
    }
    _ = web_osr.sendInput(self.allocator, .{ .mouse = .{ .browser = l.surface_id, .kind = .move, .point = osrDip(self, l, x_px, y_px), .modifiers = osr_input.modifiers(mods, .{}) } });
    const c = web_osr.cursor(l.surface_id) orelse return .default;
    self.osr_hover_cursor_generation = c.generation;
    return cursorKindOf(c.cursor);
}

/// hover 하던 탭에 leave 를 보내고 hover 를 푼다.
fn osrLeave(self: *AppSession, x_px: f64, y_px: f64, mods: i32) void {
    const sid = self.osr_hover_surface;
    self.osr_hover_surface = 0;
    const prev = osr_input.find(self.osr_layouts.items, sid);
    const point: osr_input.Point = if (prev) |p| osrDip(self, p, x_px, y_px) else .{ .x = -1, .y = -1 };
    _ = web_osr.sendInput(self.allocator, .{ .mouse = .{ .browser = sid, .kind = .leave, .point = point, .modifiers = osr_input.modifiers(mods, .{}) } });
}

/// 본문 위의 휠(오버레이 게이트 뒤). 본문이 아니면 false.
pub fn osrWheel(self: *AppSession, delta_y: f64, delta_x: f64, precise: bool, x_px: f64, y_px: f64) bool {
    if (self.osr_layouts.items.len == 0) return false;
    const layout = osr_input.hit(self.osr_layouts.items, x_px, y_px) orelse return false;
    _ = web_osr.sendInput(self.allocator, .{ .wheel = .{
        .browser = layout.surface_id,
        .point = osrDip(self, layout, x_px, y_px),
        .delta_x = osr_input.wheelDelta(delta_x, precise),
        .delta_y = osr_input.wheelDelta(delta_y, precise),
        .modifiers = .{ .precise_scroll = precise },
    } });
    return true;
}

/// 뒤로·앞으로 마우스 버튼(macOS buttonNumber 3·4). CEF 마우스 API 에는 이 버튼이 없어 주소창의 뒤로·앞으로로 보낸다
/// (브라우저 관례). 본문이 아니면 false — 호출자가 옛 경로로 흘린다.
pub fn osrAuxButton(self: *AppSession, button_number: i32, x_px: f64, y_px: f64) bool {
    if (self.anyOverlayOpen() or self.osr_layouts.items.len == 0) return false;
    const layout = osr_input.hit(self.osr_layouts.items, x_px, y_px) orelse return false;
    const action: maru.session.web_sidecar.message.NavActionKind = switch (button_number) {
        3 => .back,
        4 => .forward,
        else => return true, // 본문 위의 다른 추가 버튼은 삼킨다
    };
    if (web_osr.isDevtools(layout.surface_id)) return true; // DevTools 화면에는 뒤로·앞으로가 없다
    // 그 pane 을 활성으로 올린다(왼쪽 누름과 같은 길) — 이동이 떠나기 확인을 부르면 초점 있는 pane 이라야 sheet 가 뜬다(적대 검증:
    // 초점 없는 pane 에서 확인이 보이지 않은 채 걸렸다).
    if (self.activateSurfaceById(layout.surface_id)) self.focusWorkspaceInput();
    syncOsrKeyTarget(self);
    web_osr.navAction(self.allocator, layout.surface_id, action);
    return true;
}

/// Swift 가 tick 뒤에 가져간다 — hover 중인 탭의 커서가 바뀌었거나 hover 가 포인터 이동 없이 끝났으면 한 번.
pub fn takeOsrCursor(self: *AppSession) ?app_session_mod.CursorKind {
    const c = self.osr_cursor_pending orelse return null;
    self.osr_cursor_pending = null;
    return c;
}

// ── W4c: 키보드(C5 — 키 라우트·모달 에지·IME·편집 명령) ─────────────────────────────────────────────────
// 키 대상은 **Zig 활성 pane 이 답한다**(Swift 는 따로 들지 않는다): 창이 키 창이고, 입력 초점이 터미널 자리(모달·notice·
// 주소창·rename·검색 등이 아님)이고, 활성 Term 이 OSR browser 면 그 탭이다. 키 이벤트는 W4a 실측 규칙대로 보낸다 —
// 모든 키는 raw_down, 글자를 만드는 키(평문·Enter)만 char 를 더한다(Backspace·Tab·화살표·Home·Esc·⌥⌫ 는 raw_down 만으로
// 동작하고, char 를 더하면 쓸데없는 keypress 가 생긴다 — W4c 착수 전 실측). 입력기가 가져간 키(조합)는 키 이벤트 대신
// 조합 메시지로 간다. macOS 텍스트 편집 단축키(⌃A·⌃E·⌃K 등)는 키 이벤트로는 동작하지 않는다 — CDP 편집 명령이 필요해 W9
// 에서 붙인다(사용자 결정 2026-09-24).

const ws_message = maru.session.web_sidecar.message;

/// Swift 가 넘긴 키 하나(macOS keyCode·글자·수식자).
pub const OsrKey = struct {
    key_code: u8,
    character: u16,
    unmodified: u16,
    modifiers: ws_message.Modifiers,
};

/// Swift 의 수식자 비트(xterm 과 같은 shift=4·alt=8·ctrl=16·cmd=32 에 caps=64·숫자패드=128·반복=256) → codec 수식자.
pub fn osrKeyModifiers(bits: i32) ws_message.Modifiers {
    return .{
        .shift = bits & 4 != 0,
        .alt = bits & 8 != 0,
        .control = bits & 16 != 0,
        .command = bits & 32 != 0,
        .caps_lock = bits & 64 != 0,
        .key_pad = bits & 128 != 0,
        .is_repeat = bits & 256 != 0,
    };
}

/// 입력기 트랜잭션에서 일어난 일(글 버퍼는 AppSession 이 든다).
pub const OsrTxnFlags = struct {
    had_composition: bool = false,
    commit_present: bool = false,
    commit_sent: bool = false,
    marked: bool = false,
    command: bool = false,
    delete_backward: bool = false,
    cleared: bool = false,
};

/// 키 대상 Chromium 탭(없으면 null). 텍스트 입력을 maru 가 가지는 동안(모달·주소창·rename·검색·파일 트리 —
/// `terminalOwnsInput`)은 아니다. **notice 토스트는 빼앗지 않는다** — WKWebView 탭과 같은 규칙(적대 검증 — 처음엔
/// `inputFocus` 로 판정해 토스트가 뜨면 페이지가 blur 되고 조합이 끊겼다).
pub fn osrKeyTarget(self: *AppSession) ?u64 {
    if (!web_osr.enabled() or !self.surface_initialized or !self.window_focused) return null;
    if (self.terminalOwnsInput()) return null;
    const term = pane_ops.activePane(self).activeTerm();
    if (!isOsrTerm(term)) return null;
    // 에이전트가 보인 탭 — 사람이 그 페이지를 누를 때까지 키·조합·포커스를 주지 않는다(`browser.show` 의 「키는 막기」).
    if (term.surfaceId() == self.osr_key_hold) return null;
    return web_osr.keySurface(term.surfaceId());
}

/// 사람의 키를 받는 자리(이 창의 화면 워크스페이스의 활성 pane 의 앞 탭) — 창이 키인지·모달은 보지 않는다. 없으면 0.
fn keyboardSlot(self: *AppSession) u64 {
    if (!self.surface_initialized or self.tabs.items.len == 0) return 0;
    return pane_ops.activePane(self).activeTerm().surfaceId();
}

/// 사람이 그 탭을 스스로 골랐다(페이지·탭 머리를 눌렀다) — 에이전트가 막아 둔 키를 푼다. 다음 동기화가 포커스를 준다.
pub fn releaseKeyHold(self: *AppSession, surface_id: u64) void {
    if (self.osr_key_hold != 0 and self.osr_key_hold == surface_id) self.osr_key_hold = 0;
}

/// 키 대상이 바뀌었으면 포커스를 옮긴다(C5 모달 에지): 옛 탭은 조합을 그대로 확정하고(`ime_finish_composing`) 포커스를
/// 놓는다, 새 탭은 포커스를 받는다. tick·키·편집 명령 **직전**과 탭을 활성으로 올리는 누름 **직전**에 부른다 — 키로 탭을
/// 바꾼 직후의 키가 포커스 없는 브라우저로 가지 않게(적대 검증).
/// W9c② 적대 리뷰 4 회차: 키 대상이 바뀌면 **사용자가 바꾼 것으로 본다** — maru 가 스스로 옮기는 자리(대화상자 sheet 를 띄우고 거둘 때·
/// 권한 확인 모달을 띄우고 거둘 때·앞 팝업을 놓을 때·키를 쥔 탭을 에이전트가 닫거나 페이지가 스스로 닫았을 때)만 `markFocusByApp` 으로
/// 표시한다. 3 회차의 「사용자 누름·키 뒤 250 ms」 는 메뉴 단축키·웹 탭이 키를 쥔 동안의 ⌘숫자·⌘Tab·알림 누름을 놓쳤다.
/// 5 회차: 표시는 **그 이동**(옛 대상 → 새 대상, `to` 가 null 이면 어디로든)에만, 이만큼 안에서만 쓴다 — 이동이 일어나지 않은 표시(뒤 탭 닫기·
/// 앱이 비활성인 채 거둔 sheet)가 남아 사용자의 다음 전환을 maru 것으로 봤다. maru 의 이동은 같은 tick·한두 프레임 안이다.
pub const app_focus_mark_ms: u64 = 200;

pub const AppFocusMark = struct { from: u64, to: ?u64, ms: u64 };

pub fn appMadeFocusChange(mark: ?AppFocusMark, old: u64, now: u64, now_ms: u64) bool {
    const m = mark orelse return false;
    if (m.from != old) return false;
    if (m.to) |t| if (t != now) return false;
    return now_ms -| m.ms <= app_focus_mark_ms;
}

/// maru 가 곧 키 대상을 `from` 에서 `to`(null — 어디로든)로 옮긴다 — 그 바뀜은 사용자 시각을 찍지 않는다.
pub fn markFocusByApp(self: *AppSession, from: u64, to: ?u64) void {
    self.osr_focus_by_app = .{ .from = from, .to = to, .ms = app_session_mod.monotonicMs() };
}

pub fn syncOsrKeyTarget(self: *AppSession) void {
    // 키 받는 자리가 막아 둔 탭을 떠났다(사람이 다른 탭·pane·워크스페이스로 옮겼다, 탭이 닫혔다) — 막음은 끝난다. 다시 그 탭으로 돌아오는 것은
    // 사람이 옮긴 것이라 키를 받는다. 창이 키를 잃는 것은 풀지 않는다(자리는 그대로다).
    if (self.osr_key_hold != 0 and keyboardSlot(self) != self.osr_key_hold) self.osr_key_hold = 0;
    const now = osrKeyTarget(self) orelse 0;
    if (now == self.osr_key_target) return;
    // 새 탭이 아직 sidecar 기록에 없으면(배치가 이 tick 뒤에 브라우저를 만든다) 미룬다 — 먼저 대상을 바꿔 두면 포커스를
    // 영영 못 준다(W4c 실측 — 첫 동기화가 기록 전에 돌아 페이지가 포커스 없이 남았다).
    if (now != 0 and !web_osr.owns(now)) return;
    const window = @intFromPtr(self);
    // W9c② 적대 리뷰 3·4 회차: 사용자가 바꾼 키 대상(탭 막대·단축키·메뉴·⌘Tab·다른 pane)이면 옛 탭·새 탭 모두 사용자 시각을 찍는다 — 그 탭의
    // blur·focus·visibilitychange 처리기가 띄운 대화상자는 사용자 것이다. maru 가 옮긴 것(`markFocusByApp`)만 찍지 않는다.
    const user_made = !appMadeFocusChange(self.osr_focus_by_app, self.osr_key_target, now, app_session_mod.monotonicMs());
    if (!user_made) self.osr_focus_by_app = null; // 맞은 이동에만 쓴다 — 맞지 않으면 시간이 지나 버려진다
    if (self.osr_key_target != 0) {
        const old = self.osr_key_target;
        if (web_osr.composing(old)) {
            _ = web_osr.sendAppInput(self.allocator, .{ .ime_finish_composing = .{ .browser = old, .value = false } });
            self.osr_discard_marked = true;
        }
        web_osr.setFocus(self.allocator, old, false, window);
        if (user_made) web_osr.noteUserAction(old);
    }
    self.osr_down_sent = 0;
    self.osr_unmark_pending = false;
    if (now != 0) {
        web_osr.setFocus(self.allocator, now, true, window);
        if (user_made) web_osr.noteUserAction(now);
    }
    self.osr_key_target = now;
}

fn sendKey(self: *AppSession, sid: u64, kind: ws_message.KeyKind, key: OsrKey, character: u16) void {
    const bit = @as(u128, 1) << @intCast(key.key_code & 0x7F);
    switch (kind) {
        // ⌘ chord 는 macOS 가 keyUp 을 주지 않는다 — 기록하지 않아 다음 같은 키의 짝 없는 keyup 이 안 나가게.
        .raw_down, .down => if (!key.modifiers.command) {
            self.osr_down_sent |= bit;
        },
        .up => {
            // keydown 을 안 보낸 키(입력기가 가져간 키)의 keyup 은 보내지 않는다.
            if (self.osr_down_sent & bit == 0) return;
            self.osr_down_sent &= ~bit;
        },
        .char => {},
    }
    _ = web_osr.sendInput(self.allocator, .{ .key = .{
        .browser = sid,
        .kind = kind,
        .modifiers = key.modifiers,
        .native_key_code = key.key_code,
        .character = character,
        .unmodified_character = key.unmodified,
    } });
}

/// Swift 키 한 번. phase 0 = 지금 raw_down(⌘·⌃ chord·기능키 — 입력기를 거치지 않는다), 1 = 입력기 트랜잭션 키로 쥐어 둠
/// (`osrImeEnd` 가 판정한다), 2 = 뗌, 3 = 열린 팝업 위젯의 키(누름 + 글자 — W6a②), 4 = ⌘←·⌘→ — 페이지에 먼저 묻는다(칸 안이면 줄 처음·끝, 아무도
/// 안 쓰면 `tickWebOsr` 이 뒤로·앞으로 — Chrome 과 같다). 물을 수 없으면 false — Swift 가 곧바로 이동한다. 다른 값은 거절한다. 키 대상이 Chromium
/// 탭이면 true(Swift 는 터미널 경로를 안 탄다).
pub fn osrKey(self: *AppSession, phase: i32, key: OsrKey) bool {
    if (phase < 0 or phase > 4) return false;
    syncOsrKeyTarget(self);
    const sid = osrKeyTarget(self) orelse return false;
    switch (phase) {
        0 => sendKey(self, sid, .raw_down, key, key.character),
        1 => self.osr_armed_key = key,
        2 => sendKey(self, sid, .up, key, key.character),
        4 => {
            if (!web_osr.pageTakesKeys(sid)) return false;
            sendKey(self, sid, .raw_down, key, key.character);
        },
        else => {
            // 3: 열린 팝업 위젯의 키(W6a②) — 입력기 없이 누름과 글자(목록의 글자 찾기). 기능키(사설 영역)·제어 문자·짝 없는
            // 대리 문자와 ⌘·⌃ 조합은 글자를 보내지 않는다(Chrome 은 ⌘ 조합에 keypress 를 보내지 않는다 — ⌘B 가 「banana」로
            // 옮기지 않게, W6a② 적대 검증 3 차).
            sendKey(self, sid, .raw_down, key, key.character);
            if (popupKeyHasChar(key)) sendKey(self, sid, .char, key, key.character);
        },
    }
    return true;
}

fn popupKeyHasChar(key: OsrKey) bool {
    const ch = key.character;
    if (key.modifiers.command or key.modifiers.control) return false;
    if (ch < 0x20 or ch == 0x7F) return false;
    if (ch >= 0xD800 and ch <= 0xDFFF) return false;
    return !(ch >= 0xF700 and ch <= 0xF8FF);
}

/// hover 중인 Chromium 탭의 툴팁(W6b) — 글과, (hover 탭, 그 탭의 툴팁 세대)가 바뀔 때마다 오르는 일련번호. Swift 는 일련번호가
/// 바뀌면 macOS 툴팁을 다시 단다(글이 비었으면 뗀다). 포인터가 탭을 떠나거나(오버레이가 열리며 leave 를 보낸 경우도) 다른 탭으로
/// 가면 hover 탭이 바뀌어 일련번호가 오른다 — 옛 탭의 글이 새 자리에 남지 않는다.
/// `rect` 는 그 탭 본문(backing px, view 왼쪽 위 원점) — Swift 는 툴팁 영역을 view 전체가 아니라 여기에 단다. 포인터를 멈춘 채
/// 배치가 바뀌면(분할·크기) hover 탭이 그대로여도 포인터가 본문 밖일 수 있다 — 그때 옛 글이 터미널 위에 뜨지 않게(W6b 적대 검증 3 차).
pub fn osrTooltip(self: *AppSession) struct { serial: u64, text: []const u8, rect: ?osr_input.Rect } {
    const sid = self.osr_hover_surface;
    // 웹 탭 위가 아니면 maru 의 단추 설명이다. 번호는 탭 번호와 겹치지 않게 맨 위 비트를 세운다.
    if (sid == 0) if (hint_ops.at(self)) |hint| {
        const serial = self.osr_tooltip_seen.observe(1 << 63 | @as(u64, hint.rect.x) << 32 | hint.rect.y, if (hint.key) |key| @backingInt(key) else @truncate(std.hash.Wyhash.hash(0, hint.title)));
        return .{ .serial = serial, .text = hint_ops.text(self, hint, &self.hint_buf), .rect = hint.rect };
    };
    const t = if (sid != 0) web_osr.tooltip(sid) else null;
    const serial = self.osr_tooltip_seen.observe(sid, if (t) |x| x.generation else 0);
    const layout = if (sid != 0) osr_input.find(self.osr_layouts.items, sid) else null;
    return .{ .serial = serial, .text = if (t) |x| x.text else "", .rect = if (layout) |l| l.rect else null };
}

// ── W6e: 페이지가 연 새 탭 ─────────────────────────────────────────────────────────────────────────────

/// 한 탭이 이어 연 마지막 새 탭(`osr_new_tab_run`). `active` 는 그때 그 pane 의 활성 탭 — 사용자가 다른 탭으로 옮기면 끝난다.
pub const OsrNewTabRun = struct { opener: u64, child: u64, active: u64 };

/// 그 탭(`opener`)이 연 새 탭 하나를 그 탭 오른쪽에 만든다(Chrome 처럼 — 이어 연 탭들이 있으면 그 뒤). 주소는 복원 경로와 같은
/// `pending_url` 로 싣는다(브라우저가 만들어지면 그 주소로 간다). 앞 탭이면 그 탭으로 옮긴다 — 연 탭이 사용자가 보고 있는 탭일 때만
/// (`new_tab.place`). 그 pane 에서 탭을 끄는 중이면 열지 않고 false(다음 tick — 다른 탭의 요청은 그사이에도 연다).
fn osrOpenNewTab(self: *AppSession, opener: u64) bool {
    for (self.tabs.items, 0..) |tab, tab_index| {
        for (tab.panes.items) |pane| {
            for (pane.terms.items, 0..) |term, index| {
                if (term.surfaceId() != opener) continue;
                if (tab_ops.tabDragTransaction(self, pane) != null) return false;
                // 자리로 잡아 둔 닫기 확인(사이드바 ✕ 등)이 떠 있다 — 끼우면 그 자리가 다른 탭을 가리킨다(W6e 적대 검증 2 차). 닫힌 뒤에.
                switch (self.pending_confirm) {
                    .close => |target| if (target != .window) return false,
                    else => {},
                }
                const request = web_osr.takeNewTab(opener) orelse return false;
                // 메뉴 「새 창에서 링크 열기」(W6h①) — 이 창에 끼우지 않고 Swift 가 새 창을 만든다(`osrTakeNewWindow`).
                if (request.placement == .new_window) {
                    // 이어 받은 팝업은 새 창이 아니다(코덱이 막는다 — 막지 못했으면 닫는다, W6h① 적대 검증).
                    if (request.adopt != 0 and web_osr.owns(request.adopt)) web_osr.abandonPopup(self.allocator, request.adopt);
                    if (request.adopt != 0 or self.osr_new_windows.items.len >= max_new_windows) {
                        self.allocator.free(request.url);
                    } else self.osr_new_windows.append(self.allocator, request.url) catch self.allocator.free(request.url);
                    return true;
                }
                const visible = tab_index == self.app_window.active_tab and pane == pane_ops.activePane(self) and pane.active_term == index;
                // 서비스 화면에서 누른 다른 서비스의 링크는 그 서비스의 화면에서 연다(docs/service-views.md). 뒤쪽 탭으로 연 것(⌘누름 · 메뉴)은 여기 남는다.
                if (tab.service) |view| if (visible and !request.by_agent and request.placement == .foreground and service_view_ops.openLink(self, view.service, request.url)) {
                    if (request.adopt != 0) web_osr.abandonPopup(self.allocator, request.adopt); // 이미 도는 팝업 — 같은 페이지가 둘이 된다
                    self.allocator.free(request.url);
                    return true;
                };
                insertNewTab(self, pane, index, request, visible) catch {
                    // 붙이지 못한 팝업은 닫는다(W6f②) — Term 을 만들었다 지웠으면 `destroyTerm` 이 이미 닫았다(두 번 보내지 않게).
                    if (request.adopt != 0 and web_osr.owns(request.adopt)) web_osr.abandonPopup(self.allocator, request.adopt);
                    self.allocator.free(request.url);
                };
                return true;
            }
        }
    }
    return false;
}

/// 사용자가 닫는다(확인을 지났다 — W6j). **탭 닫기**(⌘W·탭 ✕)로 닫는 것이 Chromium 탭 하나뿐이면 먼저 페이지에 묻는다 — 떠나기 확인을 건
/// 페이지면 「나가시겠습니까?」를 한 번 더(W5a 대화상자), 머무르기면 탭이 남는다. 묻지 않는 페이지는 곧바로 닫힌다(sidecar 의
/// `browser_closed` 뒤 창의 tick 이 `osrCloseAskedTab`). pane·워크스페이스·창 닫기(⇧⌘W·사이드바 ✕·빨간 단추)는 묻지 않는다(사용자
/// 결정 2026-10-05 — 「둘 다, 탭 하나만」; 사이드바 ✕ 는 뒤쪽 워크스페이스도 닫아 질문이 보이지 않은 채 기다렸다 — 적대 검증). 물을 수
/// 없으면(sidecar 가 돌지 않는다 등) 곧바로 닫는다.
pub fn closeAskingPage(self: *AppSession, target: app_session_mod.PendingClose) void {
    switch (target) {
        .agent_term, .window, .pane_or_tab, .tab_index => {},
        .term_or_pane, .active_term => if (singleOsrTermInScope(self, self.resolveCloseScope(target))) |sid| {
            if (web_osr.askClose(self.allocator, sid, @intCast(app_session_mod.monotonicMs()))) {
                if (std.c.getenv("MARU_WEB_OSR_TEST_INPUT") != null) std.debug.print("osr-test pageclose asked\n", .{});
                return;
            }
        },
    }
    self.executeClose(target);
}

/// 그 범위가 Term 하나뿐이고 그것이 Chromium 탭이면 그 surface(W6j — 물을 닫기). 아니면 null.
pub fn singleOsrTermInScope(self: *AppSession, scope: CloseScope) ?u64 {
    const pane = switch (scope) {
        .none => return null,
        .term => pane_ops.activePane(self),
        .pane => blk: {
            const p = pane_ops.activePane(self);
            if (p.terms.items.len != 1) return null;
            break :blk p;
        },
        .tab => |idx| blk: {
            const tab = self.tabs.items[idx];
            if (tab.panes.items.len != 1 or tab.panes.items[0].terms.items.len != 1) return null;
            break :blk tab.panes.items[0];
        },
        .session => blk: {
            if (self.tabs.items.len != 1) return null;
            const tab = self.tabs.items[0];
            if (tab.panes.items.len != 1 or tab.panes.items[0].terms.items.len != 1) return null;
            break :blk tab.panes.items[0];
        },
    };
    if (pane.terms.items.len == 0) return null;
    const term = pane.activeTerm();
    return if (isOsrTerm(term)) term.surfaceId() else null;
}

/// 페이지에 물은 닫기가 끝났다(닫혔다·시한이 지났다 — W6j) — 그 탭을 닫는다(사용자가 고른 닫기다: pane 의 유일한 탭이면 pane·워크스페이스
/// 로 번진다 — `closeTermAt`). 창의 마지막 탭이면 탭을 부수지 않고 창을 닫는다(`executeClose` 의 `.session` 과 같다 — 먼저 부수면 창
/// 닫기 latch 가 해제된 surface 에 쓰고 빈 pane 을 읽어 죽었다, 적대 검증). 그사이 마지막 창이 됐으면 앱 종료 확인으로 보낸다(종료 확인을
/// 건너뛰지 않는다). 물은 뒤 다른 탭으로 옮겼어도 그 탭만 닫는다(활성 기준으로 다시 풀지 않는다). 닫기 확인이 떠 있거나 탭을 끄는 중이면
/// 다음 tick 에.
pub fn osrCloseAskedTab(self: *AppSession, surface_id: u64, outcome: web_osr.CloseAskOutcome) void {
    switch (self.pending_confirm) {
        .close => return web_osr.markCloseAskClosed(surface_id),
        else => {},
    }
    // 키를 쥔 탭을 에이전트가 닫았다 — 이웃으로 옮기는 것은 maru 다(사용자의 ⌘W 는 사용자 것, 뒤 탭은 키가 옮겨 가지 않는다 — 5 회차).
    if (web_osr.closeAskedByAgent(surface_id) and surface_id == self.osr_key_target) markFocusByApp(self, surface_id, null);
    for (self.tabs.items, 0..) |tab, tab_index| {
        for (tab.panes.items) |pane| {
            for (pane.terms.items, 0..) |term, index| {
                if (term.surfaceId() != surface_id) continue;
                if (tab_ops.tabDragTransaction(self, pane) != null) return web_osr.markCloseAskClosed(surface_id);
                if (self.osr_key_target == surface_id and web_osr.composing(surface_id)) self.osr_discard_marked = true;
                if (std.c.getenv("MARU_WEB_OSR_TEST_INPUT") != null) std.debug.print("osr-test pageclose {s}\n", .{@tagName(outcome)});
                if (service_view_ops.lastWorkspace(self, tab_index) and tab.panes.items.len == 1 and pane.terms.items.len == 1) {
                    // W9b③: 에이전트가 물은 닫기는 창·앱 닫기로 번지지 않는다(묻는 사이 창의 유일한 탭이 됐다) — 빈 탭으로 둔다.
                    if (web_osr.closeAskedByAgent(surface_id)) {
                        if (outcome == .closed and !web_osr.browserLive(surface_id)) {
                            web_osr.revivePageClosed(self.allocator, surface_id, false); // 에이전트의 닫기 — 콘솔 묶음을 풀지 않는다(W9c① 5 회차 n2)
                        } else if (outcome == .closed) web_osr.settleClosedPark(self.allocator, surface_id);
                        setWebNavState(self, surface_id, false, false, "");
                        return;
                    }
                    if (self.is_last_window) {
                        // 브라우저가 닫혔으면 빈 탭으로 둔다(종료를 그만두면 남는 탭 — 죽은 번호로 입력을 보내지 않게). 받는 중이라
                        // about:blank 로 보낸 브라우저(W10c)는 살아 있다 — 되살리면 같은 번호를 sidecar 가 거절해 먹통 탭이 됐다(적대 리뷰
                        // 1 회차). 그 탭은 이미 빈 페이지다 — 보이는 주소·뒤로 상태를 지운다(뒤따르는 `url_changed`·`nav_state` 가 다시
                        // 채울 수 있다 — Chromium 기록에는 앞 페이지가 남는다).
                        if (outcome == .closed and !web_osr.browserLive(surface_id)) {
                            web_osr.revivePageClosed(self.allocator, surface_id, true); // 사용자가 고른 닫기
                            setWebNavState(self, surface_id, false, false, "");
                        } else if (outcome == .closed) {
                            web_osr.settleClosedPark(self.allocator, surface_id);
                            setWebNavState(self, surface_id, false, false, "");
                        }
                        self.requestAppQuit();
                    } else if (!file_panel_ops.blockSessionExitForFilePanels(self)) self.latchSessionClose();
                    return;
                }
                term_ops.closeTermAt(self, tab_index, pane, index);
                self.workspaceChanged(.topology);
                self.metal_dirty = true;
                return;
            }
        }
    }
}

/// 페이지가 그 탭의 브라우저를 닫았다(`window.close` — maru 가 닫지 않았다, W6f②) — 그 탭을 닫는다(Chrome 처럼 확인 없이). 활성
/// 탭이었으면 연 탭으로 돌아가고, 그 pane 의 유일한 탭이면 닫지 않고 빈 보통 탭으로 새로 만든다. 자리로 잡아 둔 닫기 확인이 떠 있거나
/// 탭을 끄는 중이면(빼면 그 자리가 다른 탭을 가리킨다) 다음 tick 에 — 다시 표시한다.
pub fn osrClosePageClosedTab(self: *AppSession, surface_id: u64) void {
    switch (self.pending_confirm) {
        .close => |target| if (target != .window) return web_osr.markPageClosed(surface_id),
        else => {},
    }
    if (surface_id == self.osr_key_target) markFocusByApp(self, surface_id, null); // 키를 쥔 탭의 페이지가 스스로 닫혔다 — 이웃으로 옮기는 것은 maru 다
    for (self.tabs.items, 0..) |tab, tab_index| {
        for (tab.panes.items) |pane| {
            for (pane.terms.items, 0..) |term, index| {
                if (term.surfaceId() != surface_id) continue;
                if (tab_ops.tabDragTransaction(self, pane) != null) return web_osr.markPageClosed(surface_id);
                // 그 탭에서 입력기가 조합 중이었다 — 버린다(사용자가 닫을 때는 Swift 가 먼저 확정하지만 이 길에는 없다. 안 버리면 남은 조합이
                // 다음 키 대상에 들어갔다 — W6f② 적대 검증 3 차).
                if (self.osr_key_target == surface_id and web_osr.composing(surface_id)) self.osr_discard_marked = true;
                // 그 pane 의 유일한 탭이면 닫지 않는다 — 빈 pane·워크스페이스 닫기·창 닫기로 번진다(마지막 창이면 앱 종료, W6f② 적대
                // 검증: 해제된 surface 에 써서 죽었다). 페이지의 `window.close` 가 사용자 확인 없이 창을 닫게 두지 않는다. 탭은 빈 보통 탭으로
                // 남는다(사용자가 닫는다).
                if (pane.terms.items.len == 1) {
                    // W10d: 받는 중이라 sidecar 가 브라우저를 남겼다(`page_close_kept`) — 같은 번호로 되살리지 않는다(sidecar 가
                    // 거절한다). 닫히는 중이던 그 페이지를 계속 쓰지도 않는다(Blink 는 닫기를 시작한 페이지를 되돌리지 않는다 — 리뷰 1
                    // 회차). 새 빈 웹 탭을 옆에 두고 그 탭을 닫는다(브라우저는 `destroy` 가 주차한다).
                    if (web_osr.browserLive(surface_id)) {
                        replaceKeptTab(self, tab_index, pane, index);
                        return;
                    }
                    web_osr.revivePageClosed(self.allocator, surface_id, false); // 페이지 스스로의 닫기 — 콘솔 묶음을 풀지 않는다(W9c① 5 회차 n2)
                    setWebNavState(self, surface_id, false, false, ""); // 팝업의 주소·뒤로 상태를 지운다(새 빈 탭)
                    if (std.c.getenv("MARU_WEB_OSR_TEST_INPUT") != null) std.debug.print("osr-test newtab page-closed revived\n", .{});
                    return;
                }
                // 활성 탭이 닫히면 연 탭으로 돌아간다(Chrome 처럼 — 그대로면 오른쪽 이웃으로 갔다, W6f② 적대 검증 3 차). 연 탭이 같은 pane 에
                // 남아 있을 때만.
                const opener = web_osr.popupOpener(surface_id);
                const was_active = pane.active_term == index;
                term_ops.closeTermAt(self, tab_index, pane, index);
                if (was_active and opener != 0 and pane.terms.items.len > 0) {
                    for (pane.terms.items, 0..) |t, i| if (t.surfaceId() == opener) {
                        if (pane == pane_ops.activePane(self) and tab_index == self.app_window.active_tab) self.focusTerm(i) else pane.active_term = i;
                        break;
                    };
                }
                self.workspaceChanged(.topology);
                self.metal_dirty = true;
                if (std.c.getenv("MARU_WEB_OSR_TEST_INPUT") != null) {
                    const active_opener = opener != 0 and pane.terms.items.len > 0 and pane.activeTerm().surfaceId() == opener;
                    std.debug.print("osr-test newtab page-closed active-opener={}\n", .{active_opener});
                }
                return;
            }
        }
    }
}

/// 그 pane 의 유일한 탭을 새 빈 웹 탭으로 바꾼다(W10d — 받는 중이라 브라우저가 남은 탭). 만들지 못하면 다음 tick 에 다시.
fn replaceKeptTab(self: *AppSession, tab_index: usize, pane: *app_session_mod.Pane, index: usize) void {
    const old_id = pane.terms.items[index].surfaceId();
    const fresh = createWebTerm(self, .browser) catch return web_osr.markPageClosed(old_id);
    pane.terms.insert(self.allocator, index + 1, fresh) catch {
        term_ops.destroyTerm(self, fresh);
        return web_osr.markPageClosed(old_id);
    };
    const was_active = pane.active_term == index;
    term_ops.closeTermAt(self, tab_index, pane, index);
    if (was_active) {
        if (pane == pane_ops.activePane(self) and tab_index == self.app_window.active_tab) self.focusTerm(index) else pane.active_term = index;
    }
    self.workspaceChanged(.topology);
    self.metal_dirty = true;
    if (std.c.getenv("MARU_WEB_OSR_TEST_INPUT") != null) std.debug.print("osr-test newtab page-closed replaced\n", .{});
}

/// 페이지가 연 탭이 문서 없이 다운로드만 했다(W10c) — 빈 탭으로 남기지 않고 닫는다(받던 것은 `web_osr.destroy` 가 브라우저를 숨겨
/// 이어 받는다). 그 pane 의 유일한 탭이면 둔다 — 빈 pane·창 닫기로 번지지 않게(페이지가 닫은 탭과 같은 규칙, 되살리지는 않는다: 그
/// 브라우저가 받는 중이다). 확인 모달·탭 끌기 중이면 다음 tick 에 다시.
fn osrCloseDownloadBlankTab(self: *AppSession, surface_id: u64) void {
    switch (self.pending_confirm) {
        .close => |target| if (target != .window) return web_osr.markDownloadBlank(surface_id),
        else => {},
    }
    for (self.tabs.items, 0..) |tab, tab_index| {
        for (tab.panes.items) |pane| {
            for (pane.terms.items, 0..) |term, index| {
                if (term.surfaceId() != surface_id) continue;
                if (tab_ops.tabDragTransaction(self, pane) != null) return web_osr.markDownloadBlank(surface_id);
                if (pane.terms.items.len == 1) return;
                if (self.osr_key_target == surface_id and web_osr.composing(surface_id)) self.osr_discard_marked = true;
                // 활성 탭이면 연 탭으로 돌아간다(페이지가 닫은 탭과 같다 — Chrome 처럼).
                const opener = web_osr.popupOpener(surface_id);
                const was_active = pane.active_term == index;
                term_ops.closeTermAt(self, tab_index, pane, index);
                if (was_active and opener != 0 and pane.terms.items.len > 0) {
                    for (pane.terms.items, 0..) |t, i| if (t.surfaceId() == opener) {
                        if (pane == pane_ops.activePane(self) and tab_index == self.app_window.active_tab) self.focusTerm(i) else pane.active_term = i;
                        break;
                    };
                }
                self.workspaceChanged(.topology);
                self.metal_dirty = true;
                if (std.c.getenv("MARU_WEB_OSR_TEST_INPUT") != null) std.debug.print("osr-test newtab download-blank closed tabs={d}\n", .{pane.terms.items.len});
                return;
            }
        }
    }
}

fn insertNewTab(self: *AppSession, pane: *app_session_mod.Pane, opener_index: usize, request: web_osr.NewTab, visible: bool) !void {
    const opener = pane.terms.items[opener_index].surfaceId();
    const last_child: ?usize = blk: {
        const run = self.osr_new_tab_run orelse break :blk null;
        if (run.opener != opener or pane.activeTerm().surfaceId() != run.active) break :blk null;
        for (pane.terms.items, 0..) |t, i| if (t.surfaceId() == run.child) break :blk i;
        break :blk null;
    };
    // W9b③: 에이전트 탭의 페이지가 연 새 탭은 뒤쪽 탭으로(사용자 화면을 가로채지 않는다 — 사용자 결정 2026-10-12).
    // 에이전트의 장으로 열린 새 탭만(W9b③ 적대 리뷰 2 회차 — 사람이 에이전트 탭에서 연 새 탭은 사람의 탭이다).
    // 그 셸이 이미 끝났으면 등록하지 않는다 — 셸이 닫힐 때 치우는 표에 끝난 셸의 항목이 남았다(3 회차). 입력은 에이전트의 것이라 뒤쪽으로는 둔다.
    // 2026-11-17 A3(「에이전트는 사용자와 같은 힘」): 사용자 탭에서 에이전트가 누른 새 탭도 연다 — 연 탭이 에이전트 탭이면 그 주인, 아니면 장을 준
    // pane(`request.agent_pane`)의 에이전트 탭이 된다(◈·뒤쪽·그 pane 의 상한 — 에이전트 탭에서 연 팝업과 같다).
    const opener_agent = pane.terms.items[opener_index].agent_opener;
    // 장을 준 쪽(`grantAgentNewTabCredit`)이 이미 「표의 주인, 아니면 누른 pane」 을 정했다 — 그것을 먼저 쓴다(옛 장·주인이 닫힌 탭의 `agent_opener`
    // 보다 — 적대 검증 R-A2).
    const recorded = if (!request.by_agent) 0 else if (request.agent_pane != 0) request.agent_pane else opener_agent;
    const alive = recorded != 0 and if (self.agent_pane_known_callback) |known| known(recorded) else term_ops.termBySurfaceId(self, recorded) != null;
    const agent_pane = if (alive) recorded else 0;
    // 그 pane 이 에이전트 탭을 더 가질 자리가 없으면 열지 않는다 — 보통 탭으로 열면 상한이 팝업으로 뚫렸다(적대 리뷰 1 회차). 부른 쪽이
    // 주소를 놓고 이어 받은 팝업은 닫는다.
    if (agent_pane != 0) if (self.agent_tab_room_callback) |room| if (!room(agent_pane)) return error.AgentTabLimit;
    const placement: ws.new_tab.Placement = if (request.by_agent) .background else request.placement;
    const plan = ws.new_tab.place(opener_index, pane.active_term, last_child, placement, visible);
    // 페이지가 연 탭 = 비신뢰 browser(WebKit 의 팝업 adopt 와 같다). 이어 받은 팝업(W6f②)은 sidecar 에 맡긴 그 번호로 — 브라우저는 이미
    // 돈다(주소를 싣지 않는다).
    const term = if (request.adopt != 0) try createWebTermWithId(self, .browser, request.adopt) else try createWebTerm(self, .browser);
    pane.terms.insert(self.allocator, plan.at, term) catch |err| {
        term_ops.destroyTerm(self, term);
        return err;
    };
    if (request.adopt != 0) self.allocator.free(request.url) else term.pending_url = request.url; // 주소는 이제 탭이 놓는다(`destroyTerm`·소비)
    if (request.adopt == 0) web_osr.notePageOpened(term.surfaceId()); // W10c: 문서 없이 다운로드만 하면 닫을 탭(이어 받은 팝업은 web_osr 가 안다)
    // W9b③: 그 pane 의 에이전트 탭으로 친다(자리는 위에서 걸렀다). 곧 조작·닫기 가능.
    if (agent_pane != 0) if (self.agent_page_tab_callback) |cb| if (cb(agent_pane, term.surfaceId())) {
        term.agent_opener = agent_pane;
    };
    if (plan.focus) {
        pane.active_term += @intFromBool(plan.at <= pane.active_term); // 끼운 자리만큼 민 뒤 옮긴다(focusTerm 은 같은 자리면 일찍 끝난다)
        markFocusByApp(self, self.osr_key_target, term.surfaceId()); // 페이지가 연 앞 팝업으로 키가 옮겨 간다 — maru 가 옮긴 것(W9c② 4 회차)
        self.focusTerm(plan.at);
        self.osr_new_tab_run = null;
    } else {
        pane.active_term = plan.active;
        self.osr_new_tab_run = .{ .opener = opener, .child = term.surfaceId(), .active = pane.activeTerm().surfaceId() };
    }
    self.workspaceChanged(.topology);
    self.metal_dirty = true;
    // 판정 모드 전용(`MARU_WEB_OSR_TEST_INPUT` — 스모크 W6e): 새 탭의 자리를 적는다. 주소는 적지 않는다.
    if (std.c.getenv("MARU_WEB_OSR_TEST_INPUT") != null) {
        var opener_now: usize = 0;
        for (pane.terms.items, 0..) |t, i| if (t.surfaceId() == opener) {
            opener_now = i;
        };
        std.debug.print("osr-test newtab at={d} tabs={d} opener={d} active={d} placement={s} adopted={}\n", .{ plan.at, pane.terms.items.len, opener_now, pane.active_term, @tagName(placement), request.adopt != 0 });
    }
}

/// 창 하나가 쥐는 새 창 요청 상한(W6h①) — 메뉴 한 번에 하나라 넉넉하다. 넘는 것은 버린다.
const max_new_windows = 4;

comptime {
    // 설정의 기본 검색 틀과 `web_search` 의 기본 틀은 같다(설정 기본값이 쓸 수 없으면 `web_search` 가 그것으로 돌아간다).
    std.debug.assert(std.mem.eql(u8, (maru.config.theme.BrowserConfig{}).search_url, maru.session.web_search.default_template));
}

/// 가져가지 않은 「새 창에서 링크 열기」 요청 수(W6h① — Swift 는 있을 때만 버퍼를 만든다).
pub fn osrNewWindowsPending(self: *const AppSession) usize {
    return self.osr_new_windows.items.len;
}

/// 메뉴 「새 창에서 링크 열기」 주소 하나를 가져간다(W6h① — Swift 가 tick 뒤에 새 창을 만든다). 꺼내 간 쪽이 놓는다.
pub fn osrTakeNewWindow(self: *AppSession) ?[]u8 {
    if (self.osr_new_windows.items.len == 0) return null;
    return self.osr_new_windows.orderedRemove(0);
}

/// 링크를 놓은 자리(W6l① — 사용자 결정 2026-10-06 「Chrome 처럼」): 웹(브라우저) 탭 머리면 그 탭, 활성 Term 이 브라우저인 pane 의 빈 탭
/// 막대(‹ › + 와 마지막 탭 뒤 — 왼쪽 손잡이·이름 칸은 아니다: 클릭으로는 pane 끌기·이름 바꾸기 자리)면 새 웹 탭, 브라우저 탭의 주소 띠면
/// 그 탭. 터미널 탭 머리·터미널 pane·본문은 해당 없음(지금처럼 셸에 넣는다 — 본문은 페이지가 먼저 받는다). 마크다운·HTML 파일 탭은
/// 브라우저가 아니다(주소 띠도 없다 — 클릭 경로와 같다).
const UrlDrop = union(enum) {
    navigate: struct { pane: *Pane, index: usize },
    new_tab: *Pane,
};

fn urlDropTargetAt(self: *AppSession, x_px: f64, y_px: f64) ?UrlDrop {
    var leaf_rects: std.ArrayList(PaneTree.LeafRect) = .empty;
    defer leaf_rects.deinit(self.allocator);
    tab_ops.activeTabLeafRects(self, self.allocator, self.termRect(), &leaf_rects) catch return null;
    const pane = Model.paneAtPoint(leaf_rects.items, x_px, y_px) orelse return null;
    if (pane.terms.items.len == 0) return null;
    const rect = for (leaf_rects.items) |lr| {
        if (lr.leaf == pane) break lr.rect;
    } else return null;
    const pb = pane_ops.paneBar(self, rect, pane) orelse return null;
    const active = pane.active_term;
    const active_is_web = active < pane.terms.items.len and isBrowserTerm(pane.terms.items[active]);
    if (layout_math.pointInRect(x_px, y_px, pb.full)) {
        if (term_ops.dropTermIndexAt(self, pane, leaf_rects.items, x_px, y_px)) |index| {
            return if (isBrowserTerm(pane.terms.items[index])) .{ .navigate = .{ .pane = pane, .index = index } } else null;
        }
        if (x_px < @as(f64, @floatFromInt(pb.tabs.x))) return null; // 손잡이·이름 칸
        return if (active_is_web) .{ .new_tab = pane } else null;
    }
    // 주소 띠 — 탭 바 바로 아래, 같은 높이(클릭 경로와 같은 자리).
    const band: maru.session.SplitRect = .{ .x = pb.full.x, .y = pb.full.y + pb.full.h, .w = pb.full.w, .h = pb.full.h };
    if (active_is_web and layout_math.pointInRect(x_px, y_px, band)) return .{ .navigate = .{ .pane = pane, .index = active } };
    return null;
}

/// 시험 전용(W6l① 스모크 — 대본 `droplink`): 활성 pane 의 웹 탭 머리 한 점·빈 탭 막대 한 점·주소 띠 가운데(backing px, 왼쪽 위 원점).
/// 각각 없으면 -1. 클릭·놓기와 같은 hit-test 로 찾는다(기하를 따로 계산하지 않는다).
pub fn urlDropTestPoints(self: *AppSession) [6]f64 {
    var out: [6]f64 = @splat(-1);
    var leaf_rects: std.ArrayList(PaneTree.LeafRect) = .empty;
    defer leaf_rects.deinit(self.allocator);
    tab_ops.activeTabLeafRects(self, self.allocator, self.termRect(), &leaf_rects) catch return out;
    const pane = pane_ops.activePane(self);
    const rect = for (leaf_rects.items) |lr| {
        if (lr.leaf == pane) break lr.rect;
    } else return out;
    const pb = pane_ops.paneBar(self, rect, pane) orelse return out;
    const bar_y: f64 = @floatFromInt(pb.tabs.y + pb.tabs.h / 2);
    var seen_tab = false;
    var px: u32 = pb.tabs.x;
    while (px < pb.tabs.x + pb.tabs.w) : (px += 2) {
        const fx: f64 = @floatFromInt(px);
        if (term_ops.dropTermIndexAt(self, pane, leaf_rects.items, fx, bar_y)) |hit| {
            seen_tab = true;
            if (out[0] < 0 and isBrowserTerm(pane.terms.items[hit])) {
                out[0] = fx;
                out[1] = bar_y;
            }
        } else if (seen_tab and out[2] < 0) {
            out[2] = fx;
            out[3] = bar_y;
        }
    }
    out[4] = @floatFromInt(pb.full.x + pb.full.w / 2);
    out[5] = @floatFromInt(pb.full.y + pb.full.h + pb.full.h / 2);
    return out;
}

/// 링크를 놓았다(W6l①) — 그 자리가 웹 탭 머리·웹 pane 의 빈 탭 막대·주소 띠면 그 탭에서 열거나 새 웹 탭으로 연다(주소는 새 탭 규칙 —
/// http·https). 모달이 열려 있거나 허용하지 않는 주소면 거부(셸로 새지 않게), 그 밖의 자리는 해당 없음(호스트가 기존 경로로).
pub fn dropUrlAt(self: *AppSession, x_px: f64, y_px: f64, url: []const u8) AppSession.DropRoute {
    if (!self.surface_initialized or self.tabs.items.len == 0) return .not_applicable;
    if (self.inputFocus() == .task_composer) return .not_applicable; // 「새 작업」 글로 간다
    if (self.anyModalOverlayOpen()) return .refused;
    if (sidebar_ops.inSidebar(self, x_px)) return .not_applicable;
    const target = urlDropTargetAt(self, x_px, y_px) orelse return .not_applicable;
    // 안내 토스트는 닫고 진행한다 — 놓기 라우팅(`routeDropAtPoint`)과 같다.
    if (self.chrome_host.notice.open) self.chrome_host.notice.dismiss();
    if (!ws.new_tab.urlAllowed(url) or url.len > self.addr_navigate_url_buf.len) return .refused;
    if (self.rename != null) settings_ops.commitRename(self);
    if (self.addr_edit != null) cancelAddrEdit(self, false);
    switch (target) {
        .navigate => |t| {
            if (!pane_ops.focusPaneByPtr(self, t.pane)) return .not_applicable;
            term_ops.focusTerm(self, t.index);
            // 주소창의 이동과 같은 길 — Chromium 탭은 tick 이 sidecar 로(`sendOsrNavigations`), WebKit 탭은 Swift 로(`takeWebAddrNavigate`). 아직 부르지 못한 복원
            // 주소가 있으면 버린다 — 같은 tick 에 그것이 뒤따라 가 놓은 주소를 덮었다(적대 검증).
            const term = t.pane.terms.items[t.index];
            if (term.pending_url) |u| {
                self.allocator.free(u);
                term.pending_url = null;
            }
            @memcpy(self.addr_navigate_url_buf[0..url.len], url);
            self.addr_navigate_url_len = url.len;
            self.addr_navigate_pending = term.surfaceId();
        },
        .new_tab => |p| {
            if (!pane_ops.focusPaneByPtr(self, p)) return .not_applicable;
            if (!osrOpenUrlTab(self, url)) return .refused;
        },
    }
    self.metal_dirty = true;
    return .routed;
}

/// 이 창의 활성 pane 에 그 주소의 웹 탭을 열고 그 탭으로 옮긴다(W6h① — 「새 창에서 링크 열기」로 만든 새 창, W6l① — 빈 탭 막대에 놓은 링크).
/// 엔진이 꺼져 있으면 WebKit 탭이다. 주소는 새 탭 규칙(http·https)을 지나야 한다 — 복원 경로와 같은 `pending_url` 로 싣는다.
pub fn osrOpenUrlTab(self: *AppSession, url: []const u8) bool {
    if (!ws.new_tab.urlAllowed(url)) return false;
    const owned = self.allocator.dupe(u8, url) catch return false;
    const pane = pane_ops.activePane(self);
    const term = createWebTerm(self, .browser) catch {
        self.allocator.free(owned);
        return false;
    };
    pane.terms.append(self.allocator, term) catch {
        term_ops.destroyTerm(self, term);
        self.allocator.free(owned);
        return false;
    };
    term.pending_url = owned;
    self.focusTerm(pane.terms.items.len - 1);
    self.workspaceChanged(.topology);
    self.metal_dirty = true;
    return true;
}

pub const AgentOpenError = error{ CallerNotFound, TabsHidden, OutOfMemory };

/// W9b③: 에이전트(그 pane 의 surface `opener`)가 연 탭 — 그 pane 의 탭 줄 끝에 **뒤쪽 탭**으로(포커스·화면 그대로 — 사용자 결정
/// 2026-10-12). 주소는 새 탭 규칙(http·https — L2 가 이미 걸렀다). 레이아웃과 상관없이 숨긴 채 곧 만든다 — 레이아웃은 창의 활성
/// 최상위 탭의 pane 만 모아, 에이전트 pane 이 다른 최상위 탭에 있으면 브라우저가 만들어지지 않았다(첫 주소도 안 간다 — 계획 공격
/// 1 회차). 크기는 창의 본문 — 배치되면 그 크기로 맞춘다. 탭 줄을 숨긴 창에서는 사용자가 볼 수 없어 열지 않는다. 엔진이 켜졌는지는
/// 부른 쪽(app_host_abi)이 본다.
pub fn openAgentTab(self: *AppSession, opener: u64, url: ?[]const u8) AgentOpenError!u64 {
    if (self.tabsBlocked()) return error.TabsHidden;
    const pane = paneHolding(self, opener) orelse return error.CallerNotFound;
    const owned: ?[]u8 = if (url) |u| try self.allocator.dupe(u8, u) else null;
    errdefer if (owned) |o| self.allocator.free(o);
    const term = createWebTerm(self, .browser) catch return error.OutOfMemory;
    pane.terms.append(self.allocator, term) catch {
        term_ops.destroyTerm(self, term);
        return error.OutOfMemory;
    };
    term.agent_opener = opener;
    term.pending_url = owned;
    if (web_osr.enabled()) {
        const r = self.termRect();
        web_osr.ensure(self.allocator, .{ .surface_id = term.surfaceId(), .width_px = r.w, .height_px = r.h, .visible = false }, self.scale_milli, @intCast(app_session_mod.monotonicMs()));
    }
    self.workspaceChanged(.topology);
    self.metal_dirty = true;
    return term.surfaceId();
}

// ── 탭 보이기(`browser.show` — 사용자 결정 2026-11-17·18) ─────────────────────────────────────────────────────────────
// 사람이 탭 머리를 누르듯 그 탭을 **그 pane 의 앞 탭**으로 한다. 사람의 누름과 다른 점 셋: ① pane 포커스·워크스페이스·창 순서는 건드리지 않는다
// (「그 pane 안에서만 바꾸기」 — 다른 워크스페이스·다른 창이어도 그 pane 의 앞 탭만), ② 그 pane 이 사람의 키를 받는 pane 이면 페이지는 보이되
// 사람이 그 페이지·그 탭 머리를 누를 때까지 키·조합·포커스를 주지 않는다(「바꾸되 키는 막기」 — `osr_key_hold`), ③ 사람이 그 순간 할 수 없는
// 일은 하지 않는다(모달·sheet·탭 끌기·그 pane 에서 편집 중이면 거절).

pub const ShowRefusal = enum {
    /// 그 탭이 이 창에 없다(닫혔다·옮겨 갔다).
    not_found,
    /// 탭 줄을 숨긴 창(`chrome_minimal`) — 사람도 탭을 눌러 고를 수 없다.
    tabs_hidden,
    /// 이 창에 모달(오버레이)이 떠 있다 — 사람은 그동안 탭을 누를 수 없다(닫기 확인은 탭을 **자리**로 든다).
    modal,
    /// 이 창에 sheet(JS 대화상자·권한·파일 선택·다운로드 저장 창)가 떠 있다 — 창-모달이다.
    sheet,
    /// 사람이 그 pane 에서 끌고 있다 — 탭(미리 보기 순서 중 앞 탭이 바뀌면 놓는 자리가 어긋난다)·pane·그 pane 의 페이지 위(capture 를 잃는다).
    dragging,
    /// 사람이 그 pane(키 받는 pane)의 주소창·탭 이름을 편집하고 있다 — 치던 글이 숨은 탭으로 간다.
    editing,
    /// 터미널의 조합을 확정하지 못했다(`tryCommitComposition` 이 받지 않았다).
    composing,
};

pub const AgentShow = union(enum) {
    shown: struct {
        /// maru 가 그 탭을 숨기지 않는가 — 그 창의 화면 워크스페이스에 있다(창이 가려졌는지·최소화됐는지는 모른다).
        visible: bool,
        /// 앞 탭이 바뀌었나(이미 앞 탭이면 거짓).
        changed: bool,
        /// 사람의 키를 그 페이지에 주지 않고 있다(사람이 누를 때까지).
        key_held: bool,
    },
    refused: ShowRefusal,
};

/// 그 탭을 그 pane 의 앞 탭으로(위 절). 이 창 안에서 찾는다 — 부른 쪽이 그 탭을 든 창을 고른다(`appSessionOwningSurface`).
pub fn agentShowTab(self: *AppSession, surface_id: u64) AgentShow {
    const loc = term_ops.findTermWhere(self, surface_id, struct {
        fn pred(want: u64, term: *Term) bool {
            return term.surfaceId() == want;
        }
    }.pred) orelse return .{ .refused = .not_found };
    // Chromium 브라우저 탭만(L2 가 이미 거른다 — 터미널·파일 뷰를 앞으로 내는 길이 되지 않게 한 번 더).
    if (!isOsrTerm(loc.pane.terms.items[loc.term_index])) return .{ .refused = .not_found };
    if (self.tabsBlocked()) return .{ .refused = .tabs_hidden };
    if (self.anyModalOverlayOpen()) return .{ .refused = .modal };
    if (self.osr_dialog != null or downloadSheetIn(self)) return .{ .refused = .sheet };
    // 사람이 그 pane 에서 누른 채 끌고 있다 — 탭 끌기·pane 끌기·그 pane 의 페이지 위 끌기(선택·드래그). 앞 탭이 바뀌면 놓는 자리가 어긋나거나
    // 페이지가 쥔 capture 를 잃는다(적대 리뷰 1 회차 — 처음엔 탭 끌기만 봤다).
    switch (self.pointer_gesture_owner) {
        .terminal_tab => |drag| if (drag.pane == loc.pane) return .{ .refused = .dragging },
        .pane => |drag| if (drag.pane == loc.pane) return .{ .refused = .dragging },
        .web_osr => |g| for (loc.pane.terms.items) |t| {
            if (t.surfaceId() == g.surface_id) return .{ .refused = .dragging };
        },
        else => {},
    }
    const tab = self.tabs.items[loc.tab_index];
    const visible = loc.tab_index == self.app_window.active_tab;
    // 사람의 키를 받는 pane — 화면 워크스페이스의 활성 pane(창이 키인지와 상관없이: 사람이 돌아오면 곧 키를 받는 자리다).
    const keyboard_pane = visible and tab.panes.items[tab.active_pane] == loc.pane;
    if (loc.pane.active_term == loc.term_index) {
        return .{ .shown = .{ .visible = visible, .changed = false, .key_held = keyboard_pane and self.osr_key_hold == surface_id } };
    }
    if (!keyboard_pane) {
        selectTermInPane(self, loc.tab_index, loc.pane, loc.term_index);
        return .{ .shown = .{ .visible = visible, .changed = true, .key_held = false } };
    }
    if (self.addr_edit != null or self.rename != null) return .{ .refused = .editing };
    const old_target = self.osr_key_target;
    // 사람의 탭 전환과 같은 길(조합 확정·닫기 보류 무효·탭 대표·스크롤·찾기·저장) — 조합을 확정하지 못하면 바꾸지 않는다.
    if (!term_ops.tryFocusTerm(self, loc.term_index)) return .{ .refused = .composing };
    self.osr_key_hold = surface_id;
    // 옛 키 대상(다른 페이지)의 포커스를 거두는 것은 maru 가 옮긴 것이다 — 사람의 몰기로 치지 않는다.
    if (old_target != 0) markFocusByApp(self, old_target, null);
    syncOsrKeyTarget(self);
    return .{ .shown = .{ .visible = visible, .changed = true, .key_held = true } };
}

/// 활성 pane 이 아닌 pane 의 앞 탭만 바꾼다(포커스는 그대로). 사람의 탭 전환(`term.tryFocusTerm`)에서 포커스·조합에 매인 것을 뺀 뒷정리 —
/// 그 pane 이 그 워크스페이스의 활성 pane 이면 워크스페이스 대표(`surface_ptrs`)도 맞춘다(화면 밖 워크스페이스의 활성 pane 일 수 있다).
fn selectTermInPane(self: *AppSession, tab_index: usize, pane: *Pane, term_index: usize) void {
    pane.active_term = term_index;
    const tab = self.tabs.items[tab_index];
    if (tab.panes.items[tab.active_pane] == pane) {
        self.surface_ptrs.items[tab_index] = tab.activeTerm().surface;
        self.app_window.tabs = self.surface_ptrs.items;
    }
    term_ops.ensureActiveTermVisible(self, pane); // 화면 워크스페이스의 pane 만 — 다른 워크스페이스는 배치가 없어 그대로
    dock_ops.dropPendingDockFocusIfHidden(self);
    self.file_tree_rows_dirty = true;
    self.metal_dirty = true;
    self.workspaceChanged(.selection);
}

/// 이 창의 탭에 다운로드 저장 창이 떠 있다(맡은 묻기 — W10b, 창-모달 sheet).
fn downloadSheetIn(self: *AppSession) bool {
    var i: usize = 0;
    while (web_osr.downloads.at(i)) |e| : (i += 1) {
        if (e.state == .asking and e.ask_claimed and term_ops.termBySurfaceId(self, e.browser) != null) return true;
    }
    return false;
}

/// 그 surface 를 든 pane(이 창 안).
fn paneHolding(self: *AppSession, surface_id: u64) ?*app_session_mod.Pane {
    for (self.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        if (term.surfaceId() == surface_id) return pane;
    };
    return null;
}

pub const AgentCloseStart = enum {
    /// 곧 닫았다(브라우저가 아직 없거나 엔진이 멈췄다 — 물을 페이지가 없다).
    closed,
    /// 페이지에 물었다 — 창의 tick 이 닫거나(`osrCloseAskedTab`), 페이지가 떠나기 확인으로 묻는다.
    asking,
    /// 이미 떠나기 확인이 떠 있다 — `browser.handleDialog` 로 답한다(사람도 그 탭에서 답할 수 있다).
    page_asks,
    /// 브라우저 탭이 아니다(터미널·파일 HTML 뷰 — 디스패치가 먼저 거르지만 여기서도 닫지 않는다).
    not_browser,
    /// 닫기 확인 모달이 떠 있거나 그 pane 에서 탭을 끄는 중이다 — 곧 닫으면 사람이 고른 닫기의 자리가 밀린다(다시 하면 된다).
    busy,
    /// 그 창의 유일한 탭이다 — 닫으면 창이 닫힌다.
    only_tab,
    not_found,
};

/// W9b③: 에이전트가 탭을 닫는다 — 페이지에 묻는 닫기(사용자 결정 2026-10-10). 어느 브라우저 탭이든(사용자 결정 2026-11-17 「에이전트는 사용자와
/// 같은 힘」 — 사람의 탭·다른 pane 이 연 탭도, 사람의 ⌘W 처럼). 활성 탭 기준이 아니라 그 탭에(`closeAskingPage` 는 활성 pane·Term 을 본다).
/// 창으로 번지지 않는다 — 창의 유일한 탭이면 닫지 않는다(완료 때 다시 본다 — `osrCloseAskedTab`).
pub fn agentCloseTab(self: *AppSession, surface_id: u64) AgentCloseStart {
    for (self.tabs.items, 0..) |tab, tab_index| for (tab.panes.items) |pane| for (pane.terms.items, 0..) |term, index| {
        if (term.surfaceId() != surface_id) continue;
        if (!isBrowserTerm(term)) return .not_browser;
        if (service_view_ops.lastWorkspace(self, tab_index) and tab.panes.items.len == 1 and pane.terms.items.len == 1) return .only_tab;
        if (web_osr.closeAskPhase(surface_id) == .asked) return .page_asks;
        if (web_osr.askCloseByAgent(self.allocator, surface_id, @intCast(app_session_mod.monotonicMs()))) return .asking;
        // 물을 페이지가 없어 곧 닫는다 — 물은 닫기의 끝(`osrCloseAskedTab`)과 같은 문지기(2026-11-17 A1 적대 검증 R-A1: 이제 보이지 않은 사람 탭도 이
        // 길로 와, 사람이 고른 닫기 확인 모달이 쥔 자리를 밀었다).
        switch (self.pending_confirm) {
            .close => |target| if (target != .window) return .busy,
            else => {},
        }
        if (tab_ops.tabDragTransaction(self, pane) != null) return .busy;
        term_ops.closeTermAt(self, tab_index, pane, index);
        self.workspaceChanged(.topology);
        self.metal_dirty = true;
        return .closed;
    };
    return .not_found;
}

/// 에이전트 탭을 묻지 않고 곧 닫는다(W9b③ — 연 직후 grant 를 넣지 못해 거둘 때. 페이지는 아직 아무것도 받지 않았다). 창으로 번지지 않는다.
pub fn agentCloseTabNow(self: *AppSession, surface_id: u64) bool {
    for (self.tabs.items, 0..) |tab, tab_index| for (tab.panes.items) |pane| for (pane.terms.items, 0..) |term, index| {
        if (term.surfaceId() != surface_id) continue;
        if (service_view_ops.lastWorkspace(self, tab_index) and tab.panes.items.len == 1 and pane.terms.items.len == 1) return false;
        term_ops.closeTermAt(self, tab_index, pane, index);
        self.workspaceChanged(.topology);
        self.metal_dirty = true;
        return true;
    };
    return false;
}

/// 띄운 메뉴에서 「…에서 '…' 검색」을 골랐다(W6h①) — 설정의 검색 틀로 주소를 만들어 그 탭 오른쪽에 앞 탭으로 연다(새 탭 경로).
/// Swift 는 이것을 부른 뒤 평소처럼 취소로 답한다. 그 메뉴가 아니거나 열 수 없으면 false.
pub fn osrContextMenuSearch(self: *AppSession, menu: u32) bool {
    const m = osrContextMenuShown(self, menu) orelse return false;
    var buf: [ws.wire.max_url_bytes]u8 = undefined;
    const url = maru.session.web_search.buildUrl(self.loaded_config.config.browser.search_url, web_osr.contextMenuSelection(m.surface, m.menu), &buf) orelse return false;
    return web_osr.queueSearchTab(self.allocator, web_osr.tabOf(m.surface), url);
}

/// 띄운 메뉴에서 「페이지 소스 보기」를 골랐다 — 그 탭의 문서 소스를 그 탭 오른쪽 앞 탭으로 연다(`web_osr.queueViewSourceTab`). Swift 는 이것을
/// 부른 뒤 평소처럼 취소로 답한다. 그 메뉴가 아니거나 열 수 없으면(문서가 http·https 가 아니다) false.
pub fn osrContextMenuViewSource(self: *AppSession, menu: u32) bool {
    const m = osrContextMenuShown(self, menu) orelse return false;
    return web_osr.queueViewSourceTab(self.allocator, m.surface);
}

/// `view_page_source` 동작(⌥⌘U·메뉴 「보기 > 페이지 소스 보기」·커맨드 팝업) — 활성 탭이 Chromium 탭이면 그 문서 소스를 앞 탭으로 연다.
/// WebKit 탭·터미널이면 아무 일도 하지 않는다(WKWebView 는 `view-source:` 를 모른다). 열었으면 true.
pub fn osrViewActiveSource(self: *AppSession) bool {
    const term = pane_ops.activePane(self).activeTerm();
    if (!isOsrTerm(term)) return false;
    const opened = web_osr.queueViewSourceTab(self.allocator, term.surfaceId());
    if (opened) self.metal_dirty = true;
    return opened;
}

/// `toggle_devtools` 동작(메뉴 「보기 > 개발자 도구」·커맨드 팝업, 그리고 Chromium 탭의 ⌥⌘I) — 활성 탭에 붙이거나 거둔다. 별도 창에 있으면
/// 페이지에서는 그 창을 앞으로 부르고, 그 창에서는 끝낸다(Chrome 과 같다). WebKit 탭·터미널이면
/// 아무 일도 하지 않는다. 바뀌었으면 true.
pub fn osrToggleDevtools(self: *AppSession) bool {
    const term = pane_ops.activePane(self).activeTerm();
    if (!isOsrTerm(term)) return false;
    const sid = web_osr.tabOf(term.surfaceId());
    if (sid == term.surfaceId() and web_osr.raiseDetached(sid)) return true;
    if (web_osr.devtoolsOf(sid) != 0) {
        web_osr.closeDevtools(self.allocator, sid);
    } else if (!web_osr.openDevtools(self.allocator, sid, self.surface_ids.next())) return false;
    releaseKeyHold(self, sid);
    self.metal_dirty = true;
    return true;
}

/// DevTools 의 별도 창(첫 탭을 미룬 채 만든 줄인 세션)에 그 화면 하나를 담는다 — 셸도 다른 탭도 없다. 담지 못하면 그 DevTools 는 끝난다(그릴 곳이 없다).
pub fn attachDevtools(self: *AppSession, id: u64) !void {
    if (self.tabs.items.len != 0 or !web_osr.inOwnWindow(id)) return error.NotDetached;
    const term = try createWebTermWithId(self, .browser, id);
    errdefer term_ops.destroyTerm(self, term);
    const pane = try self.allocator.create(Pane);
    errdefer self.allocator.destroy(pane);
    pane.* = .{};
    errdefer pane.terms.deinit(self.allocator);
    try pane.terms.append(self.allocator, term);
    const tab = try self.allocator.create(app_session_mod.Tab);
    errdefer self.allocator.destroy(tab);
    tab.* = .{ .tree = .{ .leaf = pane } };
    errdefer tab.panes.deinit(self.allocator);
    try tab.panes.append(self.allocator, pane);
    self.debug_web_term_opened = true; // 시험용 웹 탭 훅(`maybeDebugOpenWebPanel`)이 이 창에 탭을 더하지 않게
    try tab_ops.adoptTab(self, tab, false);
    self.devtools_window = true;
    term_ops.finishInitialSurface(self);
}

/// DevTools 의 별도 창에서 통하는 maru 동작 — 닫기와 편집뿐이다. 탭·분할·설정 같은 것은 이 창에 자리가 없다(앱 전체의 단축키는 이 길로 오지 않는다).
pub fn allowedInDevtoolsWindow(action: config_mod.Action) bool {
    return switch (action) {
        .close_tab, .close_focused, .close_term, .toggle_devtools => true,
        .select_all, .editor_undo, .editor_redo => true,
        else => false,
    };
}

var devtools_title: [256]u8 = undefined;

/// DevTools 별도 창의 제목 — 「DevTools - 호스트/경로」(Chrome 과 같다).
pub fn devtoolsWindowTitle(self: *AppSession) []const u8 {
    const url = web_osr.docUrl(web_osr.tabOf(pane_ops.activePane(self).activeTerm().surfaceId())) orelse "";
    const from = if (std.mem.indexOf(u8, url, "://")) |i| i + 3 else 0;
    const shown = maru.session.web_sidecar.text.clampUtf8(url[from..], 200);
    return std.fmt.bufPrint(&devtools_title, "DevTools{s}{s}", .{ if (shown.len == 0) "" else " - ", shown }) catch "DevTools";
}

/// 띄운 메뉴에서 「검사」를 골랐다 — 그 탭에 DevTools 를 붙이고(붙어 있으면 그대로) 누른 요소를 고른다. 그 pane 을 활성으로 올린다(우클릭은 초점을
/// 옮기지 않는다).
pub fn osrContextMenuInspect(self: *AppSession, menu: u32) bool {
    const m = osrContextMenuShown(self, menu) orelse return false;
    if (web_osr.devtoolsOf(m.surface) == 0 and !web_osr.openDevtools(self.allocator, m.surface, self.surface_ids.next())) return false;
    web_osr.inspectDevtools(self.allocator, m.surface, m.point);
    web_osr.focusLayer(web_osr.devtoolsOf(m.surface));
    releaseKeyHold(self, m.surface);
    if (self.activateSurfaceById(m.surface)) self.focusWorkspaceInput();
    self.metal_dirty = true;
    return true;
}

/// 띄운 메뉴에서 「인쇄…」를 골랐다. 인쇄 창은 키보드 초점을 가진 탭에만 뜨므로(`takeOsrPrint`) 그 탭의 pane 을 활성으로 올린다 — 우클릭은 초점을
/// 옮기지 않는다.
pub fn osrContextMenuPrint(self: *AppSession, menu: u32) bool {
    const m = osrContextMenuShown(self, menu) orelse return false;
    if (!web_osr.print(self.allocator, m.surface)) return false;
    releaseKeyHold(self, m.surface);
    if (self.activateSurfaceById(m.surface)) self.focusWorkspaceInput();
    return true;
}

/// `print_page` 동작(⌘P·메뉴 「파일 > 인쇄…」·커맨드 팝업) — 활성 탭이 Chromium 탭이면 인쇄한다.
pub fn osrPrintActive(self: *AppSession) bool {
    const term = pane_ops.activePane(self).activeTerm();
    if (!isOsrTerm(term)) return false;
    if (!web_osr.print(self.allocator, term.surfaceId())) return false;
    releaseKeyHold(self, term.surfaceId());
    return true;
}

/// 이 창에 인쇄 창으로 띄울 PDF 의 경로. 키보드 초점을 가진 Chromium 탭의 것만 — 보이기만 하는 옆 pane 의 페이지가 스스로 인쇄를 부르면 sheet 가
/// 키를 가져가, 터미널에 치던 Return 이 「프린트」를 눌렀을 것이다(JS 대화상자와 같은 규칙 — `tickOsrDialog`). 초점이 오면 그때 뜬다.
pub fn takeOsrPrint(self: *AppSession, buf: []u8) ?[]const u8 {
    if (self.osr_key_target == 0 or osrKeyTarget(self) != self.osr_key_target) return null;
    return web_osr.takePrint(web_osr.tabOf(self.osr_key_target), buf);
}

/// 띄운 메뉴의 「검색」 문구에 넣을 엔진 이름(설정 틀의 호스트).
pub fn osrSearchEngineName(self: *AppSession) []const u8 {
    return maru.session.web_search.engineName(self.loaded_config.config.browser.search_url);
}

/// 이 창이 띄운 우클릭 메뉴(W6c②). 항목은 순수 모듈이 정하고(`web_osr_context_menu`), 자리는 창 backing px 다.
pub const OsrContextMenu = struct {
    surface: u64,
    menu: u32,
    x_px: f64,
    y_px: f64,
    /// 우클릭한 자리(그 view 의 DIP) — 「검사」가 쓴다.
    point: ws_message.Point,
    items: maru.session.web_osr_context_menu.Menu,
};

/// 이 창에 보이는 탭에 온 우클릭 메뉴가 있으면 가져간다(한 번에 하나 — 띄운 것이 있으면 기다린다). 오버레이가 열렸으면 띄우지
/// 않고 취소한다(메뉴가 오는 사이 키로 팔레트를 열었다).
pub fn osrContextMenuTake(self: *AppSession) ?*const OsrContextMenu {
    if (self.osr_context_menu != null) return null;
    for (self.osr_layouts.items) |layout| {
        const taken = web_osr.takeContextMenu(layout.surface_id) orelse continue;
        if (self.anyOverlayOpen()) {
            web_osr.answerContextMenu(self.allocator, layout.surface_id, taken.menu, .cancel);
            continue;
        }
        const at = osr_input.toWindowPx(layout.rect, taken.point, self.scale_milli);
        self.osr_context_menu = .{
            .surface = layout.surface_id,
            .menu = taken.menu,
            .x_px = at.x,
            .y_px = at.y,
            .point = taken.point,
            .items = maru.session.web_osr_context_menu.build(taken.flags, maru.session.web_osr_context_menu.hasVisibleText(web_osr.contextMenuSelection(layout.surface_id, taken.menu)), web_osr.isDevtools(layout.surface_id)),
        };
        return &self.osr_context_menu.?;
    }
    return null;
}

/// 띄운 그 메뉴(`menu` 가 맞을 때만).
pub fn osrContextMenuShown(self: *AppSession, menu: u32) ?*const OsrContextMenu {
    if (self.osr_context_menu == null or self.osr_context_menu.?.menu != menu) return null;
    return &self.osr_context_menu.?;
}

/// 띄운 메뉴가 아직 열려 있어야 하는가 — sidecar 가 닫았거나(이동·탭 닫힘) 탭이 사라졌으면 false(Swift 가 메뉴를 거둔다).
pub fn osrContextMenuOpen(self: *AppSession, menu: u32) bool {
    const m = osrContextMenuShown(self, menu) orelse return false;
    return web_osr.contextMenuOpen(m.surface, m.menu);
}

/// 띄운 메뉴의 선택한 글.
pub fn osrContextMenuSelection(self: *AppSession, menu: u32) []const u8 {
    const m = osrContextMenuShown(self, menu) orelse return "";
    return web_osr.contextMenuSelection(m.surface, m.menu);
}

/// 띄운 메뉴의 답(고른 명령, 고르지 않았거나 macOS 항목이면 취소). 메뉴가 떼기를 먹었으면(누른 채 뜬 메뉴 — 시험 앱 실측: 메뉴
/// 위에서 떼면 view 에 떼기가 오지 않는다) 그 탭의 제스처가 버튼을 쥔 채 남아 hover 가 막힌다 — 제스처가 쥐었지만 지금 실제로
/// 눌려 있지 않은 버튼(`pressed` — `NSEvent.pressedMouseButtons` 비트: 1 왼·2 오른·4 가운데)을 지금 포인터 자리에서 뗀다. 아직
/// 눌려 있으면 진짜 떼기가 온다. `activate` 면 그 탭을 활성으로 올린다(이모티콘 — 고른 글자가 입력기 경로로 그 칸에 가게. 우클릭은
/// 탭을 활성으로 올리지 않는다 — W6c② 적대 검증).
pub fn osrContextMenuAnswer(self: *AppSession, menu: u32, command: ws.message.ContextMenuCommandKind, x_px: f64, y_px: f64, pressed: u32, activate: bool) bool {
    const m = (osrContextMenuShown(self, menu) orelse return false).*;
    self.osr_context_menu = null;
    // 떼기를 먼저 보낸다 — 명령(모두 선택 등) 뒤에 온 왼쪽 떼기가 페이지의 선택을 바꾸지 않게(W6c② 적대 검증 2 차).
    for ([_]struct { bit: u32, xterm: i32, button: osr_input.MouseButton }{
        .{ .bit = 2, .xterm = 2, .button = .right },
        .{ .bit = 1, .xterm = 0, .button = .left },
        .{ .bit = 4, .xterm = 1, .button = .middle },
    }) |b| {
        if (self.pointer_gesture_owner != .web_osr) break;
        const g = self.pointer_gesture_owner.web_osr;
        if (g.surface_id == m.surface and g.held.has(b.button) and pressed & b.bit == 0) _ = osrGesture(self, 3, x_px, y_px, 0, b.xterm);
    }
    web_osr.answerContextMenu(self.allocator, m.surface, m.menu, command);
    if (activate and self.activateSurfaceById(web_osr.termOf(m.surface))) {
        self.focusWorkspaceInput();
        syncOsrKeyTarget(self);
    }
    return true;
}

/// 창이 사라진다 — 띄운 메뉴를 취소로 끝낸다(Swift 가 답할 곳을 잃었다. 안 그러면 sidecar 의 CEF 가 그 탭의 우클릭을 버린다).
pub fn osrContextMenuDropShown(self: *AppSession) void {
    const m = self.osr_context_menu orelse return;
    self.osr_context_menu = null;
    web_osr.answerContextMenu(self.allocator, m.surface, m.menu, .cancel);
}

// ── W6d①: 밖에서 끌어 놓기 ─────────────────────────────────────────────────────────────────────────
// macOS 끌기 세션은 view 가 받는다(Swift `draggingEntered`·`Updated`·`Exited`·`performDragOperation`). Swift 는 들어올 때 끌어 온
// 것(파일 경로·글·HTML·주소·제목)을 싣고, 움직일 때마다 자리를 묻는다. 그 자리가 Chromium 탭 본문이면 이 창이 그 탭에
// enter·over 를 보내고 페이지가 받아들이는 동작을 돌려준다. 본문이 아니면 -1 — Swift 는 지금의 터미널 드롭 경로로 간다.
// 모달 오버레이가 열려 있으면 본문이 아니다(터미널 드롭 `routeDropAtPoint` 와 같은 게이트 — 놓으면 그 경로가 거절한다).

/// 끌어 온 것 — Swift 가 끌기가 view 에 들어올 때 싣는다. `target` 은 지금 enter 를 받은 탭(0 = 없음).
pub const OsrDrag = struct {
    paths: std.ArrayList([]const u8) = .empty,
    text: std.ArrayList(u8) = .empty,
    html: std.ArrayList(u8) = .empty,
    url: std.ArrayList(u8) = .empty,
    url_title: std.ArrayList(u8) = .empty,
    target: u64 = 0,
    /// 0 이 아니면 maru 의 Chromium 탭에서 시작한 끌기(`drag_out` 번호) — 조각 대신 그 데이터로 enter 한다(W6d②).
    source: u32 = 0,
    /// Swift 가 이 끌기의 것을 실었다(들어올 때 이 창에 Chromium 탭 본문이 있었다). 싣지 않은 끌기는 끄는 중에 본문이 생겨도
    /// 넘기지 않는다 — 빈 끌기가 들어가 놓으면 받았다고 답했다(W6d① 적대 검증 2 차).
    loaded: bool = false,

    pub fn clear(self: *OsrDrag, gpa: std.mem.Allocator) void {
        for (self.paths.items) |p| gpa.free(p);
        self.paths.clearRetainingCapacity();
        self.text.clearRetainingCapacity();
        self.html.clearRetainingCapacity();
        self.url.clearRetainingCapacity();
        self.url_title.clearRetainingCapacity();
    }

    pub fn deinit(self: *OsrDrag, gpa: std.mem.Allocator) void {
        self.clear(gpa);
        self.paths.deinit(gpa);
        self.text.deinit(gpa);
        self.html.deinit(gpa);
        self.url.deinit(gpa);
        self.url_title.deinit(gpa);
    }

    fn payload(self: *const OsrDrag) web_osr.DragPayload {
        return .{ .paths = self.paths.items, .text = self.text.items, .html = self.html.items, .url = self.url.items, .url_title = self.url_title.items, .source = self.source };
    }
};

pub const OsrDragKind = enum(u32) { path = 0, text = 1, html = 2, url = 3, url_title = 4 };

/// 끌기를 끝내거나 새로 시작한다 — enter 를 보낸 탭이 있으면 나가기를 보내고 실은 것을 비운다. 이 창에 보이는 Chromium 탭
/// 본문이 있는가를 돌려준다 — 없으면 Swift 는 실을 것을 읽지 않는다(터미널 끌기마다 큰 글·HTML 을 메인 스레드에서 만들게
/// 하지 않게 — W6d① 적대 검증 1 차).
pub fn osrDragReset(self: *AppSession) bool {
    if (self.osr_drag.target != 0) web_osr.dragLeave(self.allocator, self.osr_drag.target);
    self.osr_drag.target = 0;
    self.osr_drag.clear(self.allocator);
    self.osr_drag.source = 0;
    self.osr_drag.loaded = self.osr_layouts.items.len != 0;
    return self.osr_drag.loaded;
}

/// 이 끌기는 maru 의 Chromium 탭에서 시작한 그 끌기다(W6d② — Swift 는 끌기 소스가 이 앱의 maru view 일 때 부른다). 그 번호의
/// 페이지 끌기가 아직 살아 있을 때만 받아들이고 true — 아니면(원래 탭이 닫혔다·sidecar 가 다시 떴다·창이 닫혔다) false 라 Swift 가
/// pasteboard 로 간다. 표지만 믿으면 그때 sidecar 가 데이터를 놓아 enter 가 빠지고 pasteboard 의 글까지 버렸다(적대 검증 1·2 차).
/// Chromium 본문에 들어가면 조각 대신 그 데이터로 enter 한다 — 페이지가 정한 형식이 pasteboard 를 거치며 사라지지 않게.
pub fn osrDragSetSource(self: *AppSession, drag: u32) bool {
    if (!web_osr.dragOutAlive(drag)) return false;
    self.osr_drag.source = drag;
    self.osr_drag.loaded = true;
    return true;
}

// ── W6d②: 페이지에서 시작한 끌기(끌어내기) ───────────────────────────────────────────────────────────────
// sidecar 가 보낸 끌기를 이 창이 가져간다 — 이 창에서 그 탭을 왼쪽으로 누른 채(제스처 주인)일 때만, 이미 뗐으면 곧바로 취소로
// 답한다. 세션이 실제로 열리면(`osrDragOutStarted`) 제스처를 조용히 끝낸다(macOS 끌기 세션이 떼기를 먹는다 — 떼기를 보내지 않는다:
// Chrome 도 끌기 뒤 mouseup 을 페이지에 주지 않는다, 착수 전 실측). 가져갈 때 끝내면 Swift 가 세션을 못 열고 취소할 때(이미 뗐다)
// 큐에 남은 떼기가 주인 없는 제스처로 일반 라우팅에 흘렀다(W6d② 적대 검증 1 차).

pub const OsrDragOutShown = struct { surface: u64, drag: u32 };

pub const OsrDragOutInfo = struct {
    drag: u32,
    allowed: u32,
    hotspot_x: i32,
    hotspot_y: i32,
    image_width: u32,
    image_height: u32,
};

pub fn osrDragOutTake(self: *AppSession) ?OsrDragOutInfo {
    for (self.osr_layouts.items) |l| {
        const d = web_osr.takeDragOut(l.surface_id) orelse continue;
        const held = self.pointer_gesture_owner == .web_osr and self.pointer_gesture_owner.web_osr.surface_id == l.surface_id and
            self.pointer_gesture_owner.web_osr.held.has(.left);
        if (!held) {
            _ = web_osr.cancelDragOutByApp(self.allocator, l.surface_id, d.drag, d.point);
            continue;
        }
        const info: OsrDragOutInfo = .{ .drag = d.drag, .allowed = d.allowed, .hotspot_x = d.hotspot.x, .hotspot_y = d.hotspot.y, .image_width = d.image_width, .image_height = d.image_height };
        // 앞 끌기가 남아 있으면(세션이 끝을 알리지 않았다) 취소로 끝낸다 — 방금 가져간 그 끌기면 건드리지 않는다(sidecar 가 다시 떠
        // 번호가 같아졌다 — W6d② 적대 검증 1 차).
        if (self.osr_drag_out) |old| if (!(old.surface == l.surface_id and old.drag == info.drag)) {
            const at = if (web_osr.dragOut(old.surface, old.drag)) |o| o.point else ws_point_zero;
            _ = web_osr.cancelDragOutByApp(self.allocator, old.surface, old.drag, at);
        };
        self.osr_drag_out = .{ .surface = l.surface_id, .drag = info.drag };
        return info;
    }
    return null;
}

pub const OsrDragOutPart = enum(u32) { text = 0, html = 1, url = 2, url_title = 3, image_png = 4, file_name = 5 };

/// Finder 가 파일을 청했다(W6d③) — sidecar 에 그 번호의 내용을 청한다.
pub fn osrDragFileRequest(self: *AppSession, drag: u32) bool {
    return web_osr.requestDragFile(self.allocator, drag);
}

pub const OsrDragFile = struct { state: web_osr.FileFetchState, bytes: []const u8 };

pub fn osrDragFile(drag: u32) OsrDragFile {
    const got = web_osr.dragFile(drag);
    return .{ .state = got.state, .bytes = got.bytes };
}

pub fn osrDragFileRelease(self: *AppSession, drag: u32) void {
    web_osr.releaseDragFile(self.allocator, drag);
}

/// 가져간 끌기가 받아 둔 파일 내용의 크기(W6d③ — 안전한 이름이 없으면 0).
pub fn osrDragOutFileSize(self: *AppSession, drag: u32) u32 {
    const shown = self.osr_drag_out orelse return 0;
    if (shown.drag != drag) return 0;
    const d = web_osr.dragOut(shown.surface, drag) orelse return 0;
    if (d.file_size == 0 or maru.session.web_osr_drag_file.safeFileName(d.file_name.items, &safe_name_buf) == null) return 0;
    return d.file_size;
}

/// 끌어낸 이미지로 만들 파일의 안전한 이름(W6d③ — `web_osr_drag_file`). 이미지 확장자가 아니면 빈 것 — 그러면 파일 내용도 주지 않는다.
var safe_name_buf: [maru.session.web_osr_drag_file.max_name_bytes]u8 = undefined;

/// 가져간 끌기의 조각 하나(바이트 그대로). 그 끌기가 아니면 빈 것.
pub fn osrDragOutPart(self: *AppSession, drag: u32, part: OsrDragOutPart) []const u8 {
    const shown = self.osr_drag_out orelse return "";
    if (shown.drag != drag) return "";
    const d = web_osr.dragOut(shown.surface, drag) orelse return "";
    return switch (part) {
        .text => d.text.items,
        .html => d.html.items,
        .url => d.url.items,
        .url_title => d.url_title.items,
        .image_png => d.png.items,
        .file_name => if (d.file_size == 0) "" else maru.session.web_osr_drag_file.safeFileName(d.file_name.items, &safe_name_buf) orelse "",
    };
}

/// 세션이 열렸다 — 그 탭의 제스처를 조용히 끝낸다(떼기를 보내지 않는다).
pub fn osrDragOutStarted(self: *AppSession, drag: u32) void {
    const shown = self.osr_drag_out orelse return;
    if (shown.drag != drag) return;
    if (self.pointer_gesture_owner == .web_osr and self.pointer_gesture_owner.web_osr.surface_id == shown.surface) self.finishPointerGesture();
}

/// 끌기 세션이 끝났다 — 놓인 자리(창 backing px — NaN 이거나 그 탭이 이 창에 없으면 시작 자리)와 받은 동작을 sidecar 에 답한다.
/// 음수는 정상 좌표다(창 왼쪽·위 밖에 놓았다 — 페이지 dragend 가 그 자리로 「밖에 놓았다」를 판단한다).
pub fn osrDragOutEnd(self: *AppSession, drag: u32, x_px: f64, y_px: f64, operation: u32) bool {
    const shown = self.osr_drag_out orelse return false;
    if (shown.drag != drag) return false;
    self.osr_drag_out = null;
    const d = web_osr.dragOut(shown.surface, drag) orelse return false;
    const layout = if (std.math.isNan(x_px) or std.math.isNan(y_px)) null else osr_input.find(self.osr_layouts.items, shown.surface);
    const point = if (layout) |l| osrDip(self, l, x_px, y_px) else d.point;
    return web_osr.endDragOut(self.allocator, shown.surface, drag, point, operation);
}

const ws_point_zero: maru.session.web_sidecar.message.Point = .{ .x = 0, .y = 0 };

/// 끌어 온 것 하나를 싣는다. 경로는 `web_osr.max_drag_paths` 개, 글·HTML 은 `max_drag_text` 바이트까지(넘는 것은 버린다 —
/// 보낼 때 글자 경계에서 다시 자른다). 주소·제목은 마지막 것.
pub fn osrDragAdd(self: *AppSession, kind: OsrDragKind, bytes: []const u8) bool {
    const gpa = self.allocator;
    const d = &self.osr_drag;
    switch (kind) {
        .path => {
            if (d.paths.items.len >= web_osr.max_drag_paths) return false;
            const copy = gpa.dupe(u8, bytes) catch return false;
            d.paths.append(gpa, copy) catch {
                gpa.free(copy);
                return false;
            };
        },
        .text, .html => {
            const list = if (kind == .text) &d.text else &d.html;
            const room = web_osr.max_drag_text -| list.items.len;
            // 글자 경계에서 자른다 — 바이트로 자르면 보낼 때의 UTF-8 검증에 걸려 글 전체가 사라졌다(1 MiB 넘는 한글 — W6d① 적대
            // 검증 2 차). UTF-8 이 아니면 싣지 않는다.
            list.appendSlice(gpa, maru.session.web_sidecar.text.clampUtf8(bytes, room)) catch return false;
        },
        .url, .url_title => {
            const list = if (kind == .url) &d.url else &d.url_title;
            list.clearRetainingCapacity();
            list.appendSlice(gpa, bytes) catch return false;
        },
    }
    return true;
}

/// 창이 뒤에 있을 때의 첫 누름을 그 자리에도 넘기는가 — Chromium 탭 본문이면 그렇다(Chrome 과 같다: 뒤 창의 링크가 한 번에 눌리고
/// 이미지가 바로 끌린다. 사용자 결정 2026-10-05 — W6d 실측에서 다른 앱 뒤의 maru 창 이미지 끌기가 창 올리기에 먹혔다). 터미널·탭
/// 막대·사이드바·divider 띠·오버레이(모달·토스트)가 열린 때는 아니다(macOS 기본 — 창만 올린다). 첫 누름은 앞 창의 누름과 같은 뜻이다 —
/// 이름 바꾸기·주소창 편집 중이었다면 그것을 끝낸다.
pub fn osrAcceptsFirstMouse(self: *AppSession, x_px: f64, y_px: f64) bool {
    // 알림 토스트를 포함한 오버레이가 떠 있으면 아니다 — 누름 경로는 토스트를 닫으며 누름을 삼킨다(그 첫 누름에 토스트만 사라지고
    // 페이지는 못 받았다 — W6g 적대 검증). 추가 버튼과 같은 기준(hover 는 토스트를 세지 않는다 — W6n: 이동은 토스트를 닫지 않는다).
    if (self.osr_layouts.items.len == 0 or self.anyOverlayOpen()) return false;
    return osr_input.hit(self.osr_layouts.items, x_px, y_px) != null;
}

/// 그 자리가 Chromium 탭 본문인가(모달 오버레이가 열려 있으면 아니다).
fn osrDragHit(self: *AppSession, x_px: f64, y_px: f64) ?app_session_mod.OsrLayout {
    if (self.osr_layouts.items.len == 0 or self.anyModalOverlayOpen()) return null;
    return osr_input.hit(self.osr_layouts.items, x_px, y_px);
}

/// 이 끌기를 실었고(`loaded`) 그 자리가 Chromium 탭 본문인가(W6l② — 끌어 온 그림 데이터를 본문에 들어올 때만 파일로 만든다).
pub fn osrDragOverBody(self: *AppSession, x_px: f64, y_px: f64) bool {
    return self.osr_drag.loaded and osrDragHit(self, x_px, y_px) != null;
}

/// 끌기가 그 자리에 왔다(들어옴·움직임). 본문이면 그 탭에 enter(처음이거나 다른 탭에서 옮겨 왔으면 — 옛 탭에는 나가기)나
/// over 를 보내고 페이지가 받아들이는 동작(0 = 받지 않음)을, 본문이 아니면 -1 을 돌려준다.
pub fn osrDragUpdate(self: *AppSession, x_px: f64, y_px: f64, mods: i32, allowed: u32) i32 {
    const layout = if (self.osr_drag.loaded) osrDragHit(self, x_px, y_px) else null;
    const now: u64 = if (layout) |l| l.surface_id else 0;
    if (self.osr_drag.target != 0 and self.osr_drag.target != now) {
        web_osr.dragLeave(self.allocator, self.osr_drag.target);
        self.osr_drag.target = 0;
    }
    const l = layout orelse return -1;
    const point = osrDip(self, l, x_px, y_px);
    const modifiers = osr_input.modifiers(mods, .{});
    // 처음이거나, enter 한 탭이라도 sidecar 가 다시 떴거나 렌더러가 죽어 그 끌기를 잊었으면 다시 enter 한다(W6d① 적대 검증 1 차).
    if (self.osr_drag.target == 0 or !web_osr.dragEntered(l.surface_id)) {
        self.osr_drag.target = 0;
        if (web_osr.dragEnter(self.allocator, l.surface_id, self.osr_drag.payload(), point, modifiers, allowed)) self.osr_drag.target = l.surface_id;
    } else {
        web_osr.dragOver(self.allocator, l.surface_id, point, modifiers, allowed);
    }
    // 끌어 온 쪽이 허용하지 않은 동작은 돌려주지 않는다 — 앞 끌기의 늦은 알림이 새 끌기에 섞일 수 있다(W6d① 적대 검증 1 차).
    return @intCast(web_osr.dragOperation(l.surface_id) & allowed);
}

/// 끌기가 view 를 떠났다 — 실은 것도 비운다. 다른 창·다른 앱에서 끝나면 이 view 에는 끝남(`draggingEnded`)이 오지 않아
/// 경로·글이 다음 끌기까지 남았다(W6d① 적대 검증 1 차). 다시 들어오면 `draggingEntered` 가 다시 싣는다.
pub fn osrDragExit(self: *AppSession) void {
    _ = osrDragReset(self);
}

/// 놓았다. enter 를 받은 탭 본문이면 drop 을 보내고 그 탭을 활성으로 올린 뒤(터미널 드롭이 그 pane 에 포커스를 주는 것과
/// 같다) 1, 본문인데 그 탭이 끌기를 모르면(만들어지기 전 등) 0(거절), 본문이 아니면 -1(터미널 드롭 경로로).
pub fn osrDragDrop(self: *AppSession, x_px: f64, y_px: f64, mods: i32) i32 {
    const hit = if (self.osr_drag.loaded) osrDragHit(self, x_px, y_px) else null;
    const layout = hit orelse {
        if (self.osr_drag.target != 0) web_osr.dragLeave(self.allocator, self.osr_drag.target);
        self.osr_drag.target = 0;
        return -1;
    };
    const target = self.osr_drag.target;
    self.osr_drag.target = 0;
    if (target != layout.surface_id) {
        if (target != 0) web_osr.dragLeave(self.allocator, target);
        return 0;
    }
    // 놓을 때 페이지가 마지막으로 알린 동작 — AppKit 이 본 값(직전 `draggingUpdated`)보다 새롭다. 0 이면(페이지가 거절으로
    // 바꿨다) CEF 도 놓기를 나가기로 바꾸므로 받지 않았다고 답한다 — 받았다고 하면 이동 끌기의 원본이 지워졌다(W6d① 적대
    // 검증 2 차). 놓기는 그대로 보낸다(페이지가 정한다 — Chrome 과 같다).
    const accepted = web_osr.dragOperation(target) != 0;
    if (!web_osr.dragDrop(self.allocator, target, osrDip(self, layout, x_px, y_px), osr_input.modifiers(mods, .{}))) return 0;
    if (!accepted) return 0;
    if (self.activateSurfaceById(target)) {
        self.markNotificationsReadBySurface(target);
        self.focusWorkspaceInput();
    }
    syncOsrKeyTarget(self);
    self.metal_dirty = true;
    return 1;
}

// ── W6m②: 제안 목록(datalist) ─────────────────────────────────────────────────────────────────────────
// sidecar 가 보낸 목록(`web_osr.datalist`)을 Swift 가 칸 바로 아래에 macOS 네이티브 창(키 초점을 갖지 않는 테두리 없는 자식 창 안의 표 —
// WebKit·Safari 의 datalist 와 같은 방식)으로 띄운다(사용자 결정 2026-10-07). maru 오버레이로 그리던 첫 구현은 편집기 자동완성 상자를
// 빌려 고정폭 글꼴·떠 있는 간격·들여쓰기가 남았다. Zig 는 키 대상 탭의 목록과 강조를 쥐고, Swift 는 tick 마다 읽어 창에 반영하며
// (`datalistState`·`datalistItem`) 띄운 목록의 세대를 알린다(`datalistShown`). Chrome 154 실측(§7)대로 처음에는 아무것도 강조하지
// 않고, ↓ 는 첫 항목·↑ 는 끝 항목부터, 강조한 채 Enter 나 행 누르기로 고르고(sidecar 가 그 문서에 넣는다), Esc 는 목록만 닫는다 —
// 이 키들은 띄워져 있을 때만 먹고 페이지에 보내지 않는다. 강조가 없으면 Enter 는 페이지로 간다(폼 제출). 조합 중이면 입력기 몫이다.
// 마우스는 그 창이 받는다(창 밖의 누름은 페이지로 가 대리 스크립트가 닫는다).

pub const OsrDatalist = struct {
    surface: u64 = 0,
    generation: u32 = 0,
    /// 강조한 항목 — null 이면 없음(처음).
    selected: ?usize = null,
    /// 강조가 hover 로 생겼다 — 포인터가 창을 떠나면 지운다(키로 옮긴 강조는 둔다).
    hover: bool = false,
    /// Swift 가 띄운 목록의 세대(0 = 띄우지 않음) — 키는 띄운 그 목록에서만 먹는다.
    shown_generation: u32 = 0,
    /// 항목 읽기 자리(다음 번호와 그 바이트 자리) — Swift 가 0 번부터 차례로 읽으므로 처음부터 다시 훑지 않는다(적대 검증 4 차 —
    /// 항목마다 처음부터 훑어 256 개면 다시 실을 때마다 3 만 번 넘게 검사했다).
    item_index: usize = 0,
    item_pos: usize = 0,
};

const DatalistTarget = struct { sid: u64, d: *const web_osr.Datalist, generation: u32, layout: app_session_mod.OsrLayout };

/// 키 대상 탭에 열린 목록이 있고 그 탭 본문이 이 창에 보이면 그것. 목록이 바뀌었으면(세대) 강조를 처음으로 되돌린다.
fn syncDatalist(self: *AppSession) ?DatalistTarget {
    const sid = osrKeyTarget(self) orelse {
        self.osr_datalist = .{};
        return null;
    };
    const got = web_osr.datalist(sid) orelse {
        self.osr_datalist = .{};
        return null;
    };
    const layout = osr_input.find(self.osr_layouts.items, sid) orelse {
        self.osr_datalist = .{};
        return null;
    };
    if (sid != self.osr_datalist.surface or got.generation != self.osr_datalist.generation) {
        self.osr_datalist = .{ .surface = sid, .generation = got.generation };
    }
    return .{ .sid = sid, .d = got.d, .generation = got.generation, .layout = layout };
}

/// 띄운 그 목록인가(Swift 가 이 세대를 띄웠다고 알렸다).
fn datalistLive(self: *AppSession) ?DatalistTarget {
    const t = syncDatalist(self) orelse return null;
    return if (self.osr_datalist.shown_generation == t.generation) t else null;
}

pub const DatalistState = struct {
    open: bool = false,
    generation: u32 = 0,
    count: u32 = 0,
    /// -1 = 없음.
    selected: i32 = -1,
    /// 칸 사각형(창 view 의 backing px, 왼쪽 위 원점) — 그 탭 본문 안으로 자른다.
    field: [4]f64 = .{ 0, 0, 0, 0 },
};

/// Swift 가 tick 마다 읽는다 — 띄울 목록(키 대상 탭의 것)과 칸 자리.
pub fn datalistState(self: *AppSession) DatalistState {
    const t = syncDatalist(self) orelse return .{};
    const scale: f64 = if (self.scale_milli == 0) 1.0 else @as(f64, @floatFromInt(self.scale_milli)) / 1000.0;
    const f = t.d.field;
    const body = t.layout.rect;
    const bx: f64 = @floatFromInt(body.x);
    const by: f64 = @floatFromInt(body.y);
    const bw: f64 = @floatFromInt(body.w);
    const bh: f64 = @floatFromInt(body.h);
    const fx: f64 = @floatFromInt(f.x);
    const fy: f64 = @floatFromInt(f.y);
    const left = std.math.clamp(bx + fx * scale, bx, bx + bw);
    const right = std.math.clamp(bx + (fx + @as(f64, @floatFromInt(f.width))) * scale, bx, bx + bw);
    const top = std.math.clamp(by + fy * scale, by, by + bh);
    const bottom = std.math.clamp(by + (fy + @as(f64, @floatFromInt(f.height))) * scale, by, by + bh);
    return .{
        .open = true,
        .generation = t.generation,
        .count = t.d.count,
        .selected = if (self.osr_datalist.selected) |s| @intCast(@min(s, std.math.maxInt(i32))) else -1,
        .field = .{ left, top, right - left, bottom - top },
    };
}

/// 그 목록의 `index` 번째 항목(값과 레이블 — 레이블은 값과 다를 때만, 아니면 빈 글).
pub fn datalistItem(self: *AppSession, generation: u32, index: usize) ?ws.fields.DatalistItem {
    const t = syncDatalist(self) orelse return null;
    if (t.generation != generation) return null;
    const dl = &self.osr_datalist;
    const from_cursor = index >= dl.item_index;
    var it: ws.fields.DatalistItems = .{ .bytes = t.d.items, .pos = if (from_cursor) dl.item_pos else 0 };
    var n: usize = if (from_cursor) dl.item_index else 0;
    while (it.next() catch null) |item| : (n += 1) {
        if (n == index) {
            dl.item_index = n + 1;
            dl.item_pos = it.pos;
            return item;
        }
    }
    return null;
}

/// Swift 가 띄운(또는 거둔 — 0) 목록의 세대. 거두면 hover 로 생긴 강조를 지운다 — 창이 숨을 때(자리 없음·quick 숨김)는 창을 떠나는
/// 움직임이 오지 않아, 다시 뜬 목록에 포인터가 없는 행이 강조된 채 Enter 가 그 행을 골랐다(적대 검증 2 차).
pub fn datalistShown(self: *AppSession, generation: u32) void {
    self.osr_datalist.shown_generation = generation;
    if (generation == 0 and self.osr_datalist.hover) {
        self.osr_datalist.selected = null;
        self.osr_datalist.hover = false;
    }
}

fn datalistSelect(self: *AppSession, index: usize, count: usize, by_hover: bool) void {
    if (count == 0) return;
    self.osr_datalist.hover = by_hover;
    self.osr_datalist.selected = @min(index, count - 1);
}

/// 창 위의 hover(행 번호, -1 = 창을 떠남) — 그 행을 강조한다(Chrome 처럼). 떠나면 hover 로 생긴 강조만 지운다.
pub fn datalistHover(self: *AppSession, generation: u32, index: i64) void {
    const t = datalistLive(self) orelse return;
    if (t.generation != generation) return;
    if (index < 0) {
        if (self.osr_datalist.hover) {
            self.osr_datalist.selected = null;
            self.osr_datalist.hover = false;
        }
        return;
    }
    if (index < t.d.count) datalistSelect(self, @intCast(index), t.d.count, true);
}

/// 창의 행을 눌렀다 — 그 목록(세대)이 아직 띄운 그것이면 고른다.
pub fn datalistPickIndex(self: *AppSession, generation: u32, index: usize) bool {
    const t = datalistLive(self) orelse return false;
    if (t.generation != generation or index >= t.d.count) return false;
    const picked = web_osr.datalistPick(self.allocator, t.sid, t.d.list, index);
    self.osr_datalist = .{};
    return picked;
}

/// 키 대상 탭에 띄운 목록이 있을 때의 키(Swift 가 입력기에 넘기기 전에 묻는다). 먹었으면 true — 페이지로 보내지 않는다.
/// 수식키가 있거나 조합 중이면 먹지 않는다. 띄우지 않은 목록(창이 아직 안 섰다 — 다른 창이 키 창이다 등)은 키를 먹지 않는다.
pub fn osrDatalistKey(self: *AppSession, key_code: u16, mods: i32) bool {
    if (mods & (4 | 8 | 16 | 32) != 0) return false;
    const t = datalistLive(self) orelse return false;
    if (web_osr.composing(t.sid)) return false;
    const dl = &self.osr_datalist;
    const n: usize = t.d.count;
    if (n == 0) return false;
    switch (key_code) {
        125 => datalistSelect(self, if (dl.selected) |s| (s + 1) % n else 0, n, false), // ↓
        126 => datalistSelect(self, if (dl.selected) |s| (s + n - 1) % n else n - 1, n, false), // ↑
        36, 76 => { // Return·keypad Enter — 강조가 없으면 페이지로(폼 제출)
            const s = dl.selected orelse return false;
            // 보내지 못했으면(브라우저가 아직 서지 않음) Enter 는 페이지로 — 먹고 아무것도 넣지 않으면 키가 사라진다(적대 검증 3 차).
            if (!web_osr.datalistPick(self.allocator, t.sid, t.d.list, s)) return false;
            self.osr_datalist = .{};
        },
        53 => { // Esc — 목록만 닫는다
            web_osr.datalistDismiss(self.allocator, t.sid);
            self.osr_datalist = .{};
        },
        else => return false,
    }
    return true;
}

/// 키 대상 탭에 팝업 위젯이 열려 있는가(W6a②). 열린 목록은 편집할 수 없어 입력기 조합이 갈 곳이 없다 — 조합이 서면 그 뒤의
/// Esc 가 「조합 취소」로 먹혀 목록이 한 번에 안 닫혔다(실측). Chrome 의 목록은 네이티브 메뉴라 입력기가 끼지 않는다.
pub fn osrPopupOpen(self: *AppSession) bool {
    const sid = osrKeyTarget(self) orelse return false;
    return web_osr.popupOpen(sid);
}

/// 터미널이 조합을 쥐고 있으면(`ime_terminal_target_id` — 조합 중 대상이 바뀜) 확정될 때까지 그쪽 것이다.
fn terminalHoldsComposition(self: *AppSession) bool {
    return self.ime_terminal_target_id != null;
}

/// 입력기 트랜잭션 시작 — 키 대상이 Chromium 탭이면 그 탭 몫으로 연다(터미널 core 를 건드리지 않는다).
pub fn osrImeBegin(self: *AppSession) bool {
    if (terminalHoldsComposition(self)) return false;
    syncOsrKeyTarget(self);
    const sid = osrKeyTarget(self) orelse return false;
    flushUnmark(self, sid);
    self.osr_ime_surface = sid;
    self.osr_ime_typed.clearRetainingCapacity();
    self.osr_ime_commit.clearRetainingCapacity();
    self.osr_txn = .{ .had_composition = web_osr.composing(sid) };
    return true;
}

/// 트랜잭션 안에서 조합이 아직 열려 있는가(시작 때 조합이 있었고 확정이 쥐어지지 않았다, 또는 이번에 새로 섰다).
fn txnComposing(self: *AppSession) bool {
    const t = self.osr_txn;
    return t.marked or (t.had_composition and !t.commit_present and !t.commit_sent);
}

/// 조합 글 갱신. 트랜잭션 안에서 비지 않은 조합이 서면 그 키는 입력기 것이다. 빈 글은 Swift `insertText` 가 확정 **전에**
/// 늘 보내는 조합 지우기이거나(조합이 없으면 아무 일도 아니다 — 처음엔 이것을 「입력기가 가져감」으로 세어 평문 타이핑이
/// 통째로 사라졌다), 조합 취소(Esc 등)다. 트랜잭션 밖의 빈 글(unmarkText)은 Apple 의미대로 확정인데, 곧 확정 글이 오면
/// 그 글이 조합을 대신하므로 미뤘다가 판정한다(`flushUnmark`).
pub fn osrImeMarked(self: *AppSession, bytes: []const u8) bool {
    if (terminalHoldsComposition(self)) return false;
    const in_txn = self.osr_ime_surface != 0;
    const sid = if (in_txn) self.osr_ime_surface else osrKeyTarget(self) orelse return false;
    if (bytes.len == 0) {
        if (in_txn) {
            if (txnComposing(self)) self.osr_txn.cleared = true;
        } else if (web_osr.composing(sid)) {
            self.osr_unmark_pending = true;
        }
        return true;
    }
    if (!in_txn) flushUnmark(self, sid);
    // 쥐어 둔 확정(「한」)·쌓인 글이 있으면 새 조합(「ㄱ」)보다 먼저 보낸다 — 안 그러면 조합이 그 글을 덮는다(적대 검증).
    if (in_txn and self.osr_txn.commit_present) {
        commitText(self, sid, self.osr_ime_commit.items);
        self.osr_ime_commit.clearRetainingCapacity();
        self.osr_txn.commit_present = false;
        self.osr_txn.commit_sent = true;
    }
    if (in_txn and self.osr_ime_typed.items.len > 0) {
        commitText(self, sid, self.osr_ime_typed.items);
        self.osr_ime_typed.clearRetainingCapacity();
    }
    if (in_txn) self.osr_txn.marked = true;
    self.osr_txn.cleared = false;
    _ = sendCompositionText(self, sid, bytes);
    return true;
}

/// 확정 글. 트랜잭션 안에서 시작 때 조합을 확정하는 첫 글은 끝까지 쥐어 둔다(뒤에 deleteBackward 만 오면 취소다), 그 뒤
/// 글은 이번 키가 만든 글이다. 트랜잭션 밖(문자 팔레트·받아쓰기·후보창 마우스 선택)이면 곧바로 확정한다 — 조합이 있으면
/// 그 글이 조합을 대신한다(ime_commit_text 가 조합을 바꾼다).
pub fn osrImeInsert(self: *AppSession, bytes: []const u8) bool {
    if (terminalHoldsComposition(self)) return false;
    const in_txn = self.osr_ime_surface != 0;
    const sid = if (in_txn) self.osr_ime_surface else osrKeyTarget(self) orelse return false;
    if (!in_txn) {
        self.osr_unmark_pending = false;
        if (bytes.len == 0) {
            _ = web_osr.sendInput(self.allocator, .{ .ime_cancel_composition = sid }); // 조합이 없으면 web_osr 가 막는다
        } else commitText(self, sid, bytes);
        return true;
    }
    if (txnComposing(self) and !self.osr_txn.marked and !self.osr_txn.commit_present) {
        self.osr_ime_commit.appendSlice(self.allocator, bytes) catch {};
        self.osr_txn.commit_present = true;
        self.osr_txn.cleared = false;
        return true;
    }
    if (self.osr_txn.marked) {
        // 이번 트랜잭션에 선 조합을 확정한다(드묾 — 조합 뒤 바로 확정).
        commitText(self, sid, bytes);
        self.osr_txn.marked = false;
        self.osr_txn.commit_sent = true;
        return true;
    }
    self.osr_ime_typed.appendSlice(self.allocator, bytes) catch {};
    return true;
}

/// 트랜잭션 밖에서 조합이 비워진 채(unmarkText) 확정 글이 안 왔으면 조합을 그대로 확정한다(Apple 의미).
fn flushUnmark(self: *AppSession, sid: u64) void {
    if (!self.osr_unmark_pending) return;
    self.osr_unmark_pending = false;
    if (web_osr.composing(sid)) _ = web_osr.sendInput(self.allocator, .{ .ime_finish_composing = .{ .browser = sid, .value = false } });
}

/// 입력기의 키 동작 명령(doCommand — insertNewline·moveLeft·deleteBackward…). 트랜잭션 안이면 기록한다.
pub fn osrImeCommand(self: *AppSession, delete_backward: bool) bool {
    if (self.osr_ime_surface == 0) return false;
    self.osr_txn.command = true;
    if (delete_backward) self.osr_txn.delete_backward = true;
    return true;
}

/// 트랜잭션 끝 — `web_osr_input.imeOutcome` 이 정한 대로 확정·취소·키 이벤트를 보낸다.
pub fn osrImeEnd(self: *AppSession) bool {
    const sid = self.osr_ime_surface;
    if (sid == 0) return false;
    defer {
        self.osr_ime_surface = 0;
        self.osr_armed_key = null;
        self.osr_ime_typed.clearRetainingCapacity();
        self.osr_ime_commit.clearRetainingCapacity();
        self.osr_txn = .{};
    }
    const t = self.osr_txn;
    const outcome = osr_input.imeOutcome(.{
        .key_code = if (self.osr_armed_key) |k| k.key_code else 0,
        .had_composition = t.had_composition,
        .commit = if (t.commit_present) self.osr_ime_commit.items else null,
        .commit_sent = t.commit_sent,
        .marked = t.marked,
        .typed = self.osr_ime_typed.items,
        .command = t.command,
        .delete_backward = t.delete_backward,
        .cleared = t.cleared,
    });
    switch (outcome.commit) {
        .none => {},
        .send => commitText(self, sid, self.osr_ime_commit.items),
        .cancel => _ = web_osr.sendInput(self.allocator, .{ .ime_cancel_composition = sid }),
    }
    const key = self.osr_armed_key orelse return true;
    if (outcome.raw_down) sendKey(self, sid, .raw_down, key, key.character);
    if (outcome.char) |c| sendKey(self, sid, .char, key, c);
    if (outcome.commit_typed) commitText(self, sid, self.osr_ime_typed.items);
    return true;
}

/// 조합을 지금 확정한다(마우스 누름·키 창 잃음·조합 중 앱 단축키·메뉴 편집 명령 — Swift `commitComposition`). 키 대상이
/// Chromium 탭이 아니면 false(다른 입력 대상이 확정한다).
pub fn osrCommitComposition(self: *AppSession) bool {
    syncOsrKeyTarget(self);
    const sid = osrKeyTarget(self) orelse return false;
    self.osr_unmark_pending = false;
    if (web_osr.composing(sid)) _ = web_osr.sendInput(self.allocator, .{ .ime_finish_composing = .{ .browser = sid, .value = false } });
    return true;
}

/// Swift 가 tick 뒤에 가져간다 — Zig 가 조합을 끝냈으니 입력기 세션의 조합도 버리라는 뜻(한 번).
pub fn takeOsrDiscardMarked(self: *AppSession) bool {
    const v = self.osr_discard_marked;
    self.osr_discard_marked = false;
    return v;
}

/// 후보창 자리(창 backing px) — 조합 글자 사각형(view DIP)을 본문 자리로. 없으면 본문 왼쪽 위.
pub fn osrImeCursorRect(self: *AppSession) ?struct { x: f64, y: f64, w: f64, h: f64 } {
    const sid = osrKeyTarget(self) orelse return null;
    const layout = osr_input.find(self.osr_layouts.items, sid) orelse return null;
    const scale: f64 = if (self.scale_milli == 0) 1.0 else @as(f64, @floatFromInt(self.scale_milli)) / 1000.0;
    const x0: f64 = @floatFromInt(layout.rect.x);
    const y0: f64 = @floatFromInt(layout.rect.y);
    // 사각형은 조합 중에만 쓴다 — 조합이 끝난 뒤의 옛 자리를 새 조합의 후보창에 쓰지 않는다(적대 검증).
    const b = (if (web_osr.composing(sid)) web_osr.imeBounds(sid) else null) orelse return .{ .x = x0, .y = y0, .w = 1, .h = 16 * scale };
    return .{
        .x = x0 + @as(f64, @floatFromInt(b.x)) * scale,
        .y = y0 + @as(f64, @floatFromInt(b.y)) * scale,
        .w = @max(@as(f64, @floatFromInt(b.width)) * scale, 1),
        .h = @max(@as(f64, @floatFromInt(b.height)) * scale, 1),
    };
}

fn osrEditFor(action: anytype) ?ws_message.EditCommandKind {
    return switch (action) {
        .select_all => .select_all,
        .editor_undo => .undo,
        .editor_redo => .redo,
        else => null,
    };
}

/// 편집 명령(메뉴 ⌘A·⌘C·⌘V·⌘X·⌘Z·⌘⇧Z). 키 대상이 Chromium 탭이면 보내고 true.
pub fn osrEdit(self: *AppSession, command: ws_message.EditCommandKind) bool {
    syncOsrKeyTarget(self);
    const sid = osrKeyTarget(self) orelse return false;
    _ = web_osr.sendInput(self.allocator, .{ .edit_command = .{ .browser = sid, .command = command } });
    return true;
}

fn sendCompositionText(self: *AppSession, sid: u64, bytes: []const u8) bool {
    var buf: [maru.session.web_sidecar.wire.max_ime_text_bytes]u8 = undefined;
    const clean = imeSafe(maru.session.web_sidecar.text.clampUtf8(bytes, buf.len), &buf);
    return web_osr.sendInput(self.allocator, .{ .ime_set_composition = .{ .browser = sid, .text = clean } });
}

/// codec 이 거절할 제어 문자(탭·줄바꿈 밖)를 뺀다 — 안 빼면 그 조각이 통째로 조용히 사라진다(적대 검증).
fn imeSafe(bytes: []const u8, out: []u8) []const u8 {
    var n: usize = 0;
    for (bytes) |byte| {
        if ((byte < 0x20 and byte != '\t' and byte != '\n' and byte != '\r') or byte == 0x7f) continue;
        out[n] = byte;
        n += 1;
    }
    return out[0..n];
}

/// 확정 글을 IME 글 상한씩 글자 경계에서 나눠 보낸다(받아쓰기·서비스가 긴 글을 넣는다 — W4a 인계).
fn commitText(self: *AppSession, sid: u64, bytes: []const u8) void {
    var rest = bytes;
    var buf: [maru.session.web_sidecar.wire.max_ime_text_bytes]u8 = undefined;
    while (rest.len > 0) {
        const chunk = maru.session.web_sidecar.text.clampUtf8(rest, buf.len);
        if (chunk.len == 0) break; // 한 글자도 못 싣는 잘못된 UTF-8 — 버린다
        _ = web_osr.sendInput(self.allocator, .{ .ime_commit_text = .{ .browser = sid, .text = imeSafe(chunk, &buf) } });
        rest = rest[chunk.len..];
    }
}

/// 페이지 커서 → maru 커서. 시스템에 없는 것(기다림·진행·도움말)은 화살표.
fn cursorKindOf(c: maru.session.web_sidecar.message.WebCursor) app_session_mod.CursorKind {
    return switch (c) {
        .arrow, .wait, .progress, .help => .default,
        .hand => .link,
        .ibeam => .text,
        .vertical_ibeam => .vertical_text,
        .crosshair => .crosshair,
        .resize_ew => .resize_h,
        .resize_ns => .resize_v,
        .grab => .grab,
        .grabbing => .grabbing,
        .not_allowed => .not_allowed,
        .copy => .copy,
        .alias => .alias,
        .context_menu => .context_menu,
        .none => .hidden,
    };
}

/// ABI 로 넘기는 OSR 사각형 하나(`MaruAppHostOsrQuad` 와 같은 배치).
pub const OsrQuad = extern struct {
    iosurface: ?*anyopaque = null,
    dest_x: f32 = 0,
    dest_y: f32 = 0,
    dest_w: f32 = 0,
    dest_h: f32 = 0,
    u0: f32 = 0,
    v0: f32 = 0,
    u1: f32 = 1,
    v1: f32 = 1,
};

/// Term 이 사라졌다 — OSR 브라우저면 sidecar 에서 파괴한다(`destroyTerm`).
pub fn dropOsrSurface(self: *AppSession, surface_id: u64) void {
    if (!web_osr.enabled()) return;
    if (web_osr.isDevtools(surface_id)) {
        // DevTools 별도 창의 Term 이다. 창을 닫았으면 DevTools 도 끝난다 — 다시 탭 안에 붙어 창만 사라지는 것이면 화면은 산다.
        if (web_osr.inOwnWindow(surface_id)) web_osr.closeDevtools(self.allocator, web_osr.tabOf(surface_id));
        return;
    }
    web_osr.destroy(self.allocator, surface_id);
}

pub fn isBrowserTerm(term: *const Term) bool {
    // **파일 entry 제외가 여기 있다**(FP16 §8). `.html`/`.pdf` 파일 Term은 격리 config를 쓰려고
    // `web_panel_kind == .browser`를 갖게 되는데, 그렇다고 browser 기능(주소창 밴드·nav 단축키·URL 편집·
    // 터미널 링크 착지)이 걸리면 로컬 HTML 파일 뷰가 브라우저처럼 동작한다. PR #1638이 판정 8곳을 이 함수
    // 하나로 모아 둔 목적이 정확히 이 한 줄을 한 곳에만 넣기 위해서였다.
    return term.kind == .web and term.file_entry == null and term.web_panel_kind == .browser;
}

/// 지금 **화면에 보이는** browser 패널(없으면 null). 각 pane의 **활성 Term만** 본다 — 숨은 Term 탭의
/// 브라우저에 링크를 띄우면 화면이 그대로라 "아무 일도 안 일어난 것"처럼 보인다. 활성 pane의 browser를 먼저
/// 고른다(브라우저를 보다가 옆 터미널 링크를 누르는 흐름이 가장 흔하다). 여럿이면 이 순서의 첫 번째.
/// 에이전트 탭(◈)도 다른 보이는 탭과 같이 고른다(사용자 결정 2026-11-17 — 보이는 탭이면 누가 열었든 링크를 띄운다).
fn visibleBrowserTerm(self: *AppSession) ?*Term {
    const active = pane_ops.activePane(self).activeTerm();
    if (isBrowserTerm(active)) return active;
    for (tab_ops.activeTab(self).panes.items) |pane| {
        const term = pane.activeTerm();
        if (isBrowserTerm(term)) return term;
    }
    return null;
}

/// 링크(P0-1)를 Chromium 길로 보낸 결과 — `webkit` 이면 호출자가 예전 WebKit 길(pending action)로, `system` 이면 시스템 브라우저로.
pub const OsrLinkRoute = enum { webkit, opened, system };

/// Chromium 엔진이 지금 링크를 받을 수 있는가. 멈춘 엔진(래치 — 시작 실패·거듭 크래시·프로필 사용 중·버전 불일치)은 다시 뜨지 않으므로
/// 링크를 그 탭에 실으면 사용자가 누른 링크를 삼킨다. WebKit 길의 「대상이 사라졌거나 load 가 거부되면 시스템」 과 같은 규칙.
pub fn osrTakesLinks() bool {
    return web_osr.currentState() != .failed;
}

/// 사용자가 누른 링크를 보이는 browser Term 에 띄운다 — 그 Term 이 Chromium 탭이면 **누른 자리에서** sidecar 로 보낸다(P0-1). 링크의 공유
/// 실행 경로(`queueExternalLinkAction` → Swift drain)는 WKWebView(`webPanels`)로 navigate 하는데 Chromium 탭에는 WKWebView 가 없어 링크가
/// 시스템으로 빠졌다. 주소창과 같은 `userNavigate`(사용자의 이동 — 다운로드 몸짓·네트워크 묶음 풀기)이고, 아직 배치 전이라 sidecar 가 그 탭을
/// 모르면 복원·새 탭과 같은 첫 주소(`pending_url`)로 싣는다. 그 탭에 남은 복원 주소·주소창 이동 대기는 버린다 — 다음 tick 에 뒤따라 가 링크를
/// 덮지 않게(끌어 놓기 `dropUrlAt` 과 같은 규율). 포커스는 옮기지 않는다(WebKit 길과 같다).
pub fn routeLinkToOsrTab(self: *AppSession, term: *Term, url: []const u8) OsrLinkRoute {
    if (!isOsrTerm(term)) return .webkit;
    if (!osrTakesLinks()) return .system;
    const sid = term.surfaceId();
    if (web_osr.owns(sid)) {
        if (term.pending_url) |u| {
            self.allocator.free(u);
            term.pending_url = null;
        }
        web_osr.userNavigate(self.allocator, sid, url);
    } else {
        const owned = self.allocator.dupe(u8, url) catch return .system;
        if (term.pending_url) |u| self.allocator.free(u);
        term.pending_url = owned;
    }
    if (self.addr_navigate_pending == sid) self.addr_navigate_pending = null;
    self.metal_dirty = true;
    return .opened;
}

/// 사용자가 누른 링크를 **새** browser Term 에 띄울 때(터미널 `in-app`·파일 패널 `in-app`) 엔진이 Chromium 이면 새 Chromium 탭에 첫 주소
/// (`pending_url`)로 싣는다(P0-1 — 예전에는 빈 Chromium 탭이 남고 링크는 시스템으로 갔다). 탭 만들기·포커스는 WebKit 길과 같은
/// `appendWebTermInActivePane`, 사람의 탭이다(`agent_opener` 0). 엔진이 멈췄으면 **탭을 만들지 않고** 시스템으로 — 빈 탭을 남기지 않는다.
pub fn openLinkInNewOsrTab(self: *AppSession, url: []const u8) OsrLinkRoute {
    if (!web_osr.enabled()) return .webkit;
    if (!osrTakesLinks()) return .system;
    const owned = self.allocator.dupe(u8, url) catch return .system;
    _ = pane_ops.appendWebTermInActivePane(self, .browser) catch {
        self.allocator.free(owned);
        return .system;
    };
    pane_ops.activePane(self).activeTerm().pending_url = owned;
    return .opened;
}

/// 터미널 화면에서 (수식키)+클릭한 **웹 링크(http/https)** 를 `input.link-open-target` 정책대로 연다.
/// 인앱(browser 패널)으로 열기로 정했으면 pending action을 세우고 `true`, 시스템 브라우저로 보내야 하면
/// `false`를 돌려준다(호출처인 Swift `handleUrlClick`이 `NSWorkspace.open`으로 그 자리에서 연다).
///
/// 규칙(docs/link-detection.md §링크를 어디에 여는가):
///  1. `system`이면 false(이전 동작 그대로).
///  2. http/https 리터럴이 아니면 false — 파일 경로·`mailto:`·`ssh://`는 브라우저 패널에 실을 대상이 아니다.
///     검증기는 파일 패널 외부 링크와 **같은** `isExplicitHttpLink`를 공유한다(허용 스킴 판정 단일 출처).
///  3. 보이는 browser 패널이 있으면 그 패널에 띄운다(auto·in-app 공통).
///  4. 없을 때: `auto`(기본)는 false(시스템) — 링크 하나로 탭이 늘어나는 놀람을 피한다. `in-app`은 **새 browser
///     Term을 열어** 그곳에 띄운다(파일 패널 `in-app`과 같은 `appendWebTermInActivePane`).
///
/// **왜 즉시 반환이 아니라 pending인가**: 새로 만든 browser Term의 WKWebView는 **다음 tick의 surface 전이
/// batch**에서 생성된다. 클릭 시점에 surface_id를 돌려줘도 Swift `webPanels`에는 아직 없어 load가 유실된다.
/// 그래서 파일 패널 외부 링크와 **같은 pending 경로**(`takeExternalLinkAction`)를 쓴다 — Swift가 매 tick 전이
/// batch를 적용한 **뒤** drain하므로 "생성 → navigate" 순서가 구조적으로 보장된다. 기존 패널 재사용도 같은
/// 경로로 보내 분기를 하나로 유지한다(한 tick 지연은 최대 ~16ms).
pub fn openTerminalWebLink(self: *AppSession, url: []const u8) bool {
    const target = self.loaded_config.config.input.link_open_target;
    if (target == .system) return false;
    if (!file_panel_bridge.isExplicitHttpLink(url)) return false;
    if (service_view_ops.openLink(self, null, url)) return true; // 켠 서비스의 자리면 그 화면에서(docs/service-views.md)
    // **호출 계약**: `urlAt`이 비어 있지 않은 URL을 돌려준 뒤에만 불린다(Swift handleUrlClick). 그 경로가 이미
    // surface_initialized와 활성 탭 존재를 통과했으므로 여기서 다시 방어하지 않는다(프로젝트 규칙 "헛방어 금지").
    // P0-1: 대상이 Chromium 탭이면 Swift 실행(WKWebView)을 세우지 않고 여기서 sidecar 로 보낸다 — 엔진이 WebKit 이면 아래 예전 길 그대로.
    const visible: u64 = if (visibleBrowserTerm(self)) |term| switch (routeLinkToOsrTab(self, term, url)) {
        .opened => return true,
        .system => return false,
        .webkit => term.surfaceId(),
    } else 0;
    const surface_id = if (visible != 0) visible else switch (target) {
        .auto => return false, // 보이는 패널이 없으면 시스템 — auto는 탭을 새로 만들지 않는다
        // in-app: 없으면 새로 연다. 실패(OOM 등)는 링크를 삼키는 대신 시스템 브라우저로 폴백한다.
        .in_app => switch (openLinkInNewOsrTab(self, url)) {
            .opened => return true,
            .system => return false,
            .webkit => pane_ops.appendWebTermInActivePane(self, .browser) catch return false,
        },
        .system => unreachable, // 위에서 이미 걸렀다
    };
    // 직전 요청이 아직 drain되지 않았으면(같은 tick 안 연타) 이번 클릭은 시스템으로 보낸다 — URL을 덮어써
    // 앞 요청을 잃거나 목적지 없는 빈 탭을 남기지 않는다(파일 패널 LinkBusy와 같은 규율이되, 터미널 클릭은
    // 조용히 무시하는 것보다 시스템에서라도 열어 주는 편이 낫다).
    self.queueExternalLinkAction(url, surface_id) catch return false;
    return true;
}

/// Phase 4g-0: 활성 pane의 활성 term이 **web term(browser·markdown 무관)** 이면 그 surface_id, 아니면 0. focus-sync
/// 불변식(§4.1)의 Direction 1이 "활성 pane이 web이면 그 webview를 firstResponder로" 하려고 쓴다 —
/// `activeWebSurfaceId`(browser 전용)와 달리 **markdown web term도 포함**한다(둘 다 WKWebView라 포커스 대상).
/// Swift가 surface_id→webPanels로 webview를 조회한다. terminal 활성이면 0(→터미널 뷰 포커스). 0=유효 id 아님(1부터).
pub fn activeWebSurfaceIdAnyKind(self: *AppSession) u64 {
    const term = pane_ops.activePane(self).activeTerm();
    if (term.kind == .web) return term.surfaceId();
    return 0;
}

/// Phase 7e-3/7e-4: browser 주소창 nav 버튼(back/forward/reload)을 눌러(밴드 클릭 ①b 또는 키보드 단축키 ABI) 이
/// surface의 nav action을 세운다 — **활성 버튼일 때만**(back=can_go_back·forward=can_go_forward·reload=항상). 활성이면
/// 1회성 pending(surface_id + code 0=back·1=forward·2=reload)을 세우고 metal_dirty. Swift가 매 tick takeWebNavAction으로
/// drain해 BrowserControl.goBack/goForward/reload를 실행한다. 클릭(①b)과 키보드(ABI browser_nav)가 이 단일 정책을
/// 공유해 "보이는 활성 == 실행되는 액션"이 두 경로에서 동일하다(활성 판정 중복 제거).
pub fn setBrowserNavAction(self: *AppSession, surface_id: u64, btn: NavButton) void {
    const nav_state = webNavState(self, surface_id);
    const active = switch (btn) {
        .back => if (nav_state) |st| st.can_go_back else false,
        .forward => if (nav_state) |st| st.can_go_forward else false,
        .reload => true, // reload = 항상 활성
    };
    if (!active) return; // 비활성 버튼은 no-op(클릭은 소비하되 pending 안 세움 — 호출처가 소비)
    self.web_nav_action_pending = surface_id;
    self.web_nav_action_code = switch (btn) {
        .back => 0,
        .forward => 1,
        .reload => 2,
    };
    self.metal_dirty = true;
}

/// 편집 진입(밴드 클릭). 현재 URL을 초기 버퍼로 시드(UTF-8 경계 절단) + focus-pull pending 세움(키 포커스를 WKWebView
/// 에서 뺏어 타이핑이 주소창으로 오게 — 7e-2b Swift가 실행). 이미 편집 중이면 대상을 교체한다(한 번에 하나).
pub fn enterAddrEdit(self: *AppSession, surface_id: u64, current_url: []const u8) void {
    self.address_ime.invalidate(self.allocator);
    self.address_ime_generation +|= 1;
    self.addr_field.setText(self.allocator, current_url) catch self.addr_field.clear(); // 현재 URL 시드(caret=끝)·OOM이면 빈 편집
    self.addr_edit = surface_id;
    self.addr_focus_pull_pending = surface_id;
    // 사람이 그 탭의 주소창을 눌렀다 — 그 탭을 스스로 쓰기 시작했다. 에이전트가 보이며 막아 둔 키를 푼다(주소를 치고 Enter 한 뒤 페이지에 치는 글이
    // 사라지지 않게 — 적대 리뷰 1 회차).
    releaseKeyHold(self, surface_id);
}

/// 편집 대상 surface_id(없으면 null) — 렌더/라우팅이 편집 활성 판정에 쓴다(파일 내부 전용, ABI export는
/// terminal_owns_input으로 대체돼 더는 pub 아님).
pub fn addrEditSurfaceId(self: *const AppSession) ?u64 {
    return self.addr_edit;
}

/// 현재 편집 확정 텍스트(TextField text, 없으면 빈). 렌더가 URL 대신 이걸(+preedit) 그린다.
pub fn addrEditText(self: *const AppSession) []const u8 {
    return self.addr_field.text.items;
}

/// IME 조합 중(preedit) 텍스트 — 렌더가 caret 위치에 겹쳐 조합 중 글자를 보인다(fieldLayout run).
pub fn addrEditPreedit(self: *const AppSession) []const u8 {
    return self.addr_field.preedit.items;
}

pub fn addrEditAppend(self: *AppSession, cp: u21) void {
    if (self.addr_edit == null) return;
    self.addr_field.insertCp(self.allocator, cp) catch {}; // caret에 삽입(선택 있으면 대체) — 동적 버퍼, OOM이면 무시
}

pub fn addrEditBackspace(self: *AppSession) void {
    if (self.addr_edit == null) return;
    self.addr_field.deleteBackward(); // caret 앞 그래핌 하나(선택 있으면 선택 삭제)
}

/// 슬라이스 3: 밴드 클릭 x_px → text 바이트 오프셋(fieldLayout 역함수 caretAtColumn — 렌더 emitEditBand와 같은 단일
/// 소스라 그려진 caret == 클릭 caret). 클릭 열은 셀 경계로 반올림(좌반=글자 앞·우반=글자 뒤). 밴드 밖 x는 caretAtColumn이
/// 창 경계로 clamp(드래그가 밴드를 벗어나면 시작/끝 방향으로 확장). cw==0이면 현재 caret 유지.
pub fn addrBandOffsetAt(self: *const AppSession, pb: PaneBar, x_px: f64) usize {
    const cw = self.cell_width_px;
    if (cw == 0) return self.addr_field.caret;
    const cols: u32 = pb.full.w / cw;
    const nav_end: u32 = @as(u32, nav_button_count) * nav_button_w;
    const rel = (x_px - @as(f64, @floatFromInt(pb.full.x))) / @as(f64, @floatFromInt(cw));
    const click_col: i32 = if (rel < 0) 0 else @intFromFloat(@round(rel));
    return chrome.components.text_field.caretAtColumn(self.addr_field.view(), .{ .cols = @intCast(cols), .nav_end = @intCast(nav_end) }, click_col);
}

/// 슬라이스 3: 편집 중 주소창 밴드 마우스 — 드래그 선택(kind 2/3 캡처)·더블클릭 단어(4)·트리플클릭 전체(5). down(1)의
/// caret 배치·드래그 시작은 클릭 핸들러 ①b가 한다(여기선 false 반환). 소비했으면 true(호출자 return). 드래그는 밴드를
/// 벗어나도 addr_dragging으로 캡처를 유지한다(스크롤바 드래그와 동형·포커스 불변식 §5.1). 편집 아니면 밴드 없음 → false.
pub fn addrBandMouse(self: *AppSession, kind: i32, x_px: f64, y_px: f64) bool {
    const pb = pane_ops.addrEditPaneBar(self) orelse return false;
    const cw = self.cell_width_px;
    if (cw == 0) return false;
    const bar_h = pb.full.h;
    const band: maru.session.SplitRect = .{ .x = pb.full.x, .y = pb.full.y + bar_h, .w = pb.full.w, .h = bar_h };
    const nav_end_x: f64 = @floatFromInt(pb.full.x + @as(u32, nav_button_count) * nav_button_w * cw); // URL 존 시작 px(버튼 존 뒤)
    const in_url_zone = layout_math.pointInRect(x_px, y_px, band) and x_px >= nav_end_x;
    switch (kind) {
        2 => { // drag → 선택 확장(anchor=down 지점, focus=현재). 밴드 밖이면 clamp된 경계로.
            if (!self.pointerGestureIs(.address_selection)) return false;
            self.addr_field.selectTo(addrBandOffsetAt(self, pb, x_px));
            self.metal_dirty = true;
            return true;
        },
        3 => { // up → 드래그 종료.
            if (!self.pointerGestureIs(.address_selection)) return false;
            self.finishPointerGesture();
            return true;
        },
        4 => { // 더블클릭 → 단어 선택(URL 존만).
            if (!in_url_zone) return false;
            self.addr_field.selectWordAt(addrBandOffsetAt(self, pb, x_px), addr_word_separators);
            self.metal_dirty = true;
            return true;
        },
        5 => { // 트리플클릭 → 전체 선택(URL 존만 — 더블클릭과 동일 게이트라 nav 버튼 존 트리플클릭이 전체선택 안 하게).
            if (!in_url_zone) return false;
            self.addr_field.selectAll();
            self.metal_dirty = true;
            return true;
        },
        else => return false, // down(1)은 ①b가 처리(caret 배치·드래그 시작)
    }
}

/// Enter — 편집 텍스트(query)를 resolveNavUrl로 검증. 유효(허용 스킴/프리픽스 가능)하면 navigate pending(surface_id +
/// resolved url)을 세우고 편집을 종료(addr_field.clear)+focus-restore를 세운다. **무효(null)면 로드하지 않고 편집을
/// 그대로 유지**한다(clear·focus-restore 안 함) — 조용히 지워 무시하지 않고 사용자가 고쳐 재-Enter하거나 Esc로 취소하게
/// 한다(제보 "잘못된 주소가 그냥 무시됨"). 상세는 아래 else 분기 주석 참조.
pub fn commitAddrEdit(self: *AppSession) void {
    if (self.addr_edit) |sid| {
        // query(편집)에서 읽어 addr_navigate_url_buf(별도 세션 필드)로 쓴다 — aliasing 없음. resolved는 그 버퍼 슬라이스라
        // 아래 clear/null 후에도 유효(url 바이트는 세션 필드에 남음).
        // Chromium 탭은 「페이지 소스 보기」 머리(`view-source:`)도 연다 — WebKit 탭은 그 스킴을 모른다(`resolveNavUrlChromium`).
        const chromium = if (term_ops.termBySurfaceId(self, sid)) |term| isOsrTerm(term) else false;
        const resolve = if (chromium) &maru.session.app_scheme.resolveNavUrlChromium else &maru.session.app_scheme.resolveNavUrl;
        if (resolve(self.addr_field.text.items, &self.addr_navigate_url_buf)) |resolved| {
            self.addr_navigate_url_len = resolved.len;
            self.addr_navigate_pending = sid;
            self.addr_edit = null;
            self.addr_field.clear();
            if (self.pointerGestureIs(.address_selection)) self.finishPointerGesture();
            self.addr_focus_restore_pending = sid;
        }
        // else: 잘못된 주소(허용 스킴 아님 — file://·javascript:// 등, 또는 빈 입력). **편집을 유지**한다 — 입력을 지우고
        // 조용히 종료하지 않아(제보 "그냥 무시 당함") 사용자가 고쳐 다시 Enter하거나 Esc로 취소하게 한다. (bare 도메인은
        // resolveNavUrl이 https:// 프리픽스로 대부분 통과하므로 여기 걸리는 건 명시적 미허용 스킴·빈 입력뿐.)
    }
}

/// 편집만 종료(로드 안 함). navigate는 안 세운다. `restore_focus`면 focus-restore pending(→webView) —
/// **Esc는 true**(편집 취소 후 브라우저로 복귀), **클릭-어웨이는 false**: 클릭한 target(터미널·다른 pane)이 포커스를
/// 정하므로 webView로 되돌리면 터미널을 클릭했는데 포커스가 브라우저로 튄다(제보). false면 focus-pull로 이미 터미널
/// 뷰에 있는 firstResponder를 그대로 둬 클릭 처리(focusPaneByPtr 등)가 목표 pane을 포커스한다.
pub fn cancelAddrEdit(self: *AppSession, restore_focus: bool) void {
    if (self.addr_edit) |sid| {
        if (restore_focus) self.addr_focus_restore_pending = sid;
        self.addr_edit = null;
        self.addr_field.clear();
        if (self.pointerGestureIs(.address_selection)) self.finishPointerGesture();
    }
}

/// teardown 훅 — surface_id가 편집 대상이면 편집·관련 pending을 정리한다(stale surface_id 방지). web Term이 닫히거나
/// (destroyTerm) 이동할 때 부른다. navigate/restore pending은 이미 종료된 편집의 잔재일 수 있어 대상 일치 시 함께 비운다.
pub fn dropAddrEditIfSurface(self: *AppSession, surface_id: u64) void {
    if (self.addr_edit) |sid| if (sid == surface_id) {
        self.addr_edit = null;
        self.addr_field.clear();
        if (self.pointerGestureIs(.address_selection)) self.finishPointerGesture();
    };
    if (self.addr_focus_pull_pending) |sid| {
        if (sid == surface_id) self.addr_focus_pull_pending = null;
    }
    if (self.addr_navigate_pending) |sid| {
        if (sid == surface_id) self.addr_navigate_pending = null;
    }
    if (self.addr_focus_restore_pending) |sid| {
        if (sid == surface_id) self.addr_focus_restore_pending = null;
    }
    // Phase 7e-3: nav 버튼 클릭 pending도 대상 일치 시 비운다(이미 세워진 채 surface가 닫히면 stale surface_id 방지).
    if (self.web_nav_action_pending) |sid| {
        if (sid == surface_id) self.web_nav_action_pending = null;
    }
}

/// 편집 활성 중 키 처리(handleKeyEvent 래퍼가 호출 — 활성이면 모든 키 소비). handleRenameKey 동형: Enter=확정·
/// Esc=취소·Backspace=삭제·평문 글자=추가, 모디파이어 조합·기타 키(↑↓ 등)는 무시(편집기 유지). 시각(metal_dirty·
/// blink)은 래퍼가 세운다(순수 코어 분리). IME 조합은 inputFocus=.addr_edit 라우팅으로 addr_field.setPreedit가 처리한다.
pub fn handleAddrEditKey(self: *AppSession, ev: chrome.input.InputEvent) void {
    switch (ev) {
        .key => |k| switch (k.key) {
            .escape => cancelAddrEdit(self, true), // Esc = 편집 취소 후 브라우저(webView)로 포커스 복귀
            .enter => commitAddrEdit(self),
            // 슬라이스 4: caret 이동/선택([key-input-and-shortcuts.md] macOS 줄 편집 정합). shift=선택 확장·option=단어·
            // command=줄 시작/끝(⌘←/→ — Key enum에 home/end 없어 command+화살표로). Key enum에 delete(⌦)·home·end가
            // 없어 그 키는 아직 미지원(백스페이스·⌘←/→가 커버).
            .left => {
                if (k.mods.command) self.addr_field.moveHome(k.mods.shift) // ⌘← = 줄 시작(⇧면 선택)
                else if (k.mods.option) self.addr_field.moveWordLeft(addr_word_separators, k.mods.shift) // ⌥← = 단어
                else self.addr_field.moveLeft(k.mods.shift); // ← / ⇧←
            },
            .right => {
                if (k.mods.command) self.addr_field.moveEnd(k.mods.shift) // ⌘→ = 줄 끝
                else if (k.mods.option) self.addr_field.moveWordRight(addr_word_separators, k.mods.shift) else self.addr_field.moveRight(k.mods.shift);
            },
            .backspace => {
                if (k.mods.command) self.addr_field.deleteToLineStart() // ⌘⌫ = 줄 시작까지 삭제(macOS deleteToBeginningOfLine)
                else if (k.mods.option) self.addr_field.deleteWordBackward(addr_word_separators) // ⌥⌫ = 단어 삭제
                else addrEditBackspace(self);
            },
            .char => {
                if (k.mods.command and (k.codepoint == 'a' or k.codepoint == 'A')) return self.addr_field.selectAll(); // ⌘A 전체 선택
                if (k.mods.command and (k.codepoint == 'x' or k.codepoint == 'X')) return addrEditCut(self); // ⌘X 잘라내기(⌘C/⌘V는 Swift가 인터셉트)
                if (k.mods.control and (k.codepoint == 'a' or k.codepoint == 'A')) return self.addr_field.moveHome(k.mods.shift); // ⌃A 줄 시작(emacs)
                if (k.mods.control and (k.codepoint == 'e' or k.codepoint == 'E')) return self.addr_field.moveEnd(k.mods.shift); // ⌃E 줄 끝
                if (k.mods.command or k.mods.control or k.mods.option) return; // 그 외 단축키 조합은 편집기에 안 쌓음
                addrEditAppend(self, k.codepoint);
            },
            .up, .down, .tab, .other => {}, // 무시(편집기 유지)
        },
        .pointer => {}, // 주소창 편집기는 포인터를 안 받는다(밴드 클릭 진입은 mouse-down 핸들러가 처리).
    }
}

/// 편집 진입 시 세운 focus-pull 신호를 drain(1회성). 7e-2b Swift가 매 tick take해 키 포커스를 WKWebView에서 뗀다.
pub fn takeWebAddrFocusPull(self: *AppSession) ?u64 {
    const v = self.addr_focus_pull_pending;
    self.addr_focus_pull_pending = null;
    return v;
}

/// WebKit 탭의 주소창 이동(없으면 WebKit 복원 탭의 첫 주소)을 Swift 에 넘긴다. Chromium 탭의 것은 tick 이 보낸다(`sendOsrNavigations`, P0-3) —
/// 여기서는 **걷지 않는다**: tick 뒤에 세워진 것을 걷어 Swift 에 넘기면 WKWebView 가 없어 잃는다. 그 대기가 남은 동안은 복원도 보지 않는다
/// (복원의 WebKit 가지가 같은 `addr_navigate_url_buf` 에 써 다음 tick 이 보낼 주소를 덮는다 — 엔진이 켜져 있으면 WebKit 복원은 없지만 구조로 막는다).
pub fn takeWebAddrNavigate(self: *AppSession) ?WebNavigateRequest {
    if (self.addr_navigate_pending) |sid| {
        if (isOsrSurface(sid)) return null;
        self.addr_navigate_pending = null;
        return .{ .surface_id = sid, .url = self.addr_navigate_url_buf[0..self.addr_navigate_url_len] };
    }
    return takeRestoredBrowserNavigate(self);
}

/// 복원된 WebKit 브라우저 하나의 `pending_url`을 소비해 navigate 신호로 바꾼다(WP-P — Chromium 탭은 tick 이 보낸다, P0-3). URL을 세션
/// 버퍼로 옮겨 담아 반환 슬라이스 수명을 주소창 경로와 **같게** 맞춘다(호출자가 즉시 복사한다는 계약 공유).
pub fn takeRestoredBrowserNavigate(self: *AppSession) ?WebNavigateRequest {
    for (self.tabs.items) |tab| {
        for (tab.panes.items) |pane| {
            for (pane.terms.items) |term| {
                const url = term.pending_url orelse continue;
                if (isOsrTerm(term)) continue; // Chromium 탭의 첫 주소는 tick 이 보낸다(`sendOsrNavigations`, P0-3)
                if (url.len == 0 or url.len > addr_nav_url_cap) { // 방어: 저장 경로가 이미 걸렀지만 소비는 여기 단일 지점
                    self.allocator.free(url);
                    term.pending_url = null;
                    continue;
                }
                // WKWebView가 아직 없으면(created 전) 다음 tick에 다시 본다 — 지금 보내면 Swift가 버린다.
                // `web_panel_prev`는 **직전 tick에 Swift로 나간 집합**이므로 여기 있으면 created가 이미 나갔다.
                const present = blk: {
                    for (self.web_panel_prev.items) |p| if (p.surface_id == term.surfaceId()) break :blk true;
                    break :blk false;
                };
                if (!present) continue;
                @memcpy(self.addr_navigate_url_buf[0..url.len], url);
                self.addr_navigate_url_len = url.len;
                self.allocator.free(url);
                term.pending_url = null;
                return .{ .surface_id = term.surfaceId(), .url = self.addr_navigate_url_buf[0..self.addr_navigate_url_len] };
            }
        }
    }
    return null;
}

/// commit/cancel이 세운 focus-restore 신호를 drain(1회성). 7e-2b Swift가 키 포커스를 대상 WKWebView로 되돌린다.
pub fn takeWebAddrFocusRestore(self: *AppSession) ?u64 {
    const v = self.addr_focus_restore_pending;
    self.addr_focus_restore_pending = null;
    return v;
}

/// 4a `surfaceDiff` 결과를 self.web_surface_transitions batch로 marshaling한다(§6 전이 열거). created는 visible을
/// 실어 Swift가 hidden 생성 여부를 알게 하고, show/reframe은 함의상 보임(visible=true), destroy/hide는 surface_id만.
pub fn marshalWebTransitions(self: *AppSession, diff: *web_panel_layout.SurfaceDiff) !void {
    for (diff.destroyed.items) |sid| // 먼저 파괴(id 비재사용이라 create와 충돌 없지만 명료성).
        try self.web_surface_transitions.append(self.allocator, .{ .op = .destroy, .surface_id = sid });
    for (diff.created.items) |s|
        try self.web_surface_transitions.append(self.allocator, .{ .op = .create, .surface_id = s.surface_id, .panel_kind = s.panel_kind, .visible = s.visible, .seam_edges = s.seam_edges, .divider_grab_bands_pt = s.divider_grab_bands_pt, .frame_pt = webFramePt(self, s.content_rect) });
    for (diff.hidden.items) |sid|
        try self.web_surface_transitions.append(self.allocator, .{ .op = .hide, .surface_id = sid });
    for (diff.shown.items) |s|
        try self.web_surface_transitions.append(self.allocator, .{ .op = .show, .surface_id = s.surface_id, .panel_kind = s.panel_kind, .visible = true, .seam_edges = s.seam_edges, .divider_grab_bands_pt = s.divider_grab_bands_pt, .frame_pt = webFramePt(self, s.content_rect) });
    for (diff.reframed.items) |s|
        try self.web_surface_transitions.append(self.allocator, .{ .op = .reframe, .surface_id = s.surface_id, .panel_kind = s.panel_kind, .visible = true, .seam_edges = s.seam_edges, .divider_grab_bands_pt = s.divider_grab_bands_pt, .frame_pt = webFramePt(self, s.content_rect) });
}

/// Phase 4e-3: 이번 tick의 web surface 전이 batch를 계산해 self.web_surface_transitions에 채운다(§6·§10 4e-3).
/// **4a 세 순수함수를 전부 소비**한다: ① `contentRect`(per-pane 본문 rect) ② `surfaceDiff`(prev 집합↔cur 집합
/// 전이) ③ `pxTopLeftToPtBottomLeft`(webFramePt, 전이가 실을 본문 rect → WKWebView frame). prev를 cur로 전진시켜
/// (Swift가 batch를 적용한다는 전제) 다음 tick이 무변경이면 batch가 빈다(§10 "diff 있을 때만 sync"). 원자성: cur
/// 수집·marshal 중 OOM이면 transitions를 비우고 prev도 **안 전진**해 다음 tick이 같은 상태로 재시도한다(부분 적용 없음).
pub fn computeWebSurfaceTransitions(self: *AppSession) void {
    self.web_surface_transitions.clearRetainingCapacity(); // FP16에서 LRU를 제거했으므로 상한에 의한 해제는 없다(§1 불변식).

    // 영속 scratch 재사용(매 tick fresh 할당 회피). collect 실패(OOM/미초기화)면 batch 빔·prev 불변(재시도) —
    // scratch에 남은 부분 데이터는 다음 tick clearRetainingCapacity가 리셋하므로 무해.
    self.web_cur_scratch.clearRetainingCapacity();
    collectWebSurfaces(self, &self.web_cur_scratch) catch return;
    if (web_osr.enabled()) routeOsrLayouts(self);

    var diff = web_panel_layout.surfaceDiff(self.allocator, self.web_panel_prev.items, self.web_cur_scratch.items) catch return;
    defer diff.deinit(self.allocator);

    marshalWebTransitions(self, &diff) catch {
        self.web_surface_transitions.clearRetainingCapacity(); // 부분 marshal 롤백, prev 불변(원자성).
        return;
    };

    // prev ↔ cur: 스토리지 swap(할당 0, marshal이 필요 값을 이미 복사). swap 후 web_panel_prev는 이번 tick cur를
    // 들어 다음 tick diff 기준이 되고, web_cur_scratch는 옛 prev 버퍼를 들어 다음 tick clearRetainingCapacity로 재사용된다.
    // 둘 다 세션 deinit이 정확히 한 번씩 해제한다(distinct 스토리지라 double-free/leak 없음).
    std.mem.swap(std.ArrayList(web_panel_layout.SurfaceLayout), &self.web_panel_prev, &self.web_cur_scratch);
}

/// Phase 4e-3: 이번 tick의 web surface 전이 batch를 계산해 개수를 돌려준다(command_catalog식 count+at). Swift가
/// tick당 **정확히 한 번** 호출해(계산·prev 전진이 여기서 일어난다) count를 받고, `webSurfaceTransitionAt`로 각
/// 전이를 읽어 dict의 WKWebView에 적용한다. 계산이 count에 있는 이유: prev 전진이 tick당 1회여야 하기 때문이다.
pub fn webSurfaceTransitionsCount(self: *AppSession) usize {
    computeWebSurfaceTransitions(self);
    return self.web_surface_transitions.items.len;
}

/// index번째 전이(webSurfaceTransitionsCount 이후 같은 tick 유효). 범위 밖이면 op=none(무동작).
pub fn webSurfaceTransitionAt(self: *const AppSession, index: usize) WebSurfaceTransition {
    if (index >= self.web_surface_transitions.items.len) return .{ .op = .none };
    return self.web_surface_transitions.items[index];
}

/// 지난 tick 레이아웃에서 그 web surface의 본문 rect(backing px). 아직 한 번도 배치되지 않았으면 null이다.
pub fn webSurfaceRect(self: *AppSession, surface_id: u64) ?web_panel_layout.Rect {
    for (self.web_panel_prev.items) |layout| {
        if (layout.surface_id == surface_id) return layout.content_rect;
    }
    return null;
}

/// 웹 패널 포커스 중 Swift performKeyEquivalent가 같은 resolver의 typed provenance를 **side-effect 없이** 묻는다.
/// 사용자 app rebind, explicit unbind/terminal macro consume, editable WebKit default, built-in app action 순서를
/// 보존하며 PTY write·상태 변경은 0이다. app_action은 Swift가 범용 handleKeyDown에 재진입시키지 않고 아래
/// dispatchWebAppAction으로 직접 실행해 terminal copy/paste·scroll·macro 전처리를 우회한다.
pub fn webContextIsEditable(self: *AppSession, surface_id: u64) bool {
    return if (self.dock_initialized)
        if (file_panel_ops.fileEntryForSurfaceId(self, surface_id)) |entry|
            entry.usesEditorBridge() and entry.mode.isEditable()
        else
            false
    else
        false;
}

pub fn webKeyRoute(self: *AppSession, surface_id: u64, event: terminal.KeyEvent) config_mod.keybinding.WebKeyRoute {
    const editable = webContextIsEditable(self, surface_id);
    const resolver = self.loaded_config.keyBindingResolver();
    const route = resolver.resolveWeb(event, editable);
    // DevTools 화면이 키를 쥐었으면 찾기·파일 열기처럼 화면이 쓰는 키는 화면의 것이다(Chrome 과 같다 — 별도 창에서도).
    if (route == .app_action and web_osr.isDevtools(web_osr.keySurface(surface_id)) and devtoolsKey(event)) return .to_page;
    // DevTools 의 별도 창에서 통하지 않는 maru 키(⌘K 등)는 화면에 준다. ⌥⌘I(`toggle_inspector` 에 묶인 키)는 웹 탭에서처럼 DevTools 의 것이다 — 끝낸다.
    if (route == .app_action and self.devtools_window) if (resolver.resolveWebAppAction(event, editable)) |action| {
        if (action != .toggle_inspector and !allowedInDevtoolsWindow(action)) return .to_page;
    };
    // Chromium 탭의 ⌘P 는 페이지가 먼저 쓴다 — 안 쓰면 sidecar 가 인쇄한다. sidecar 는 ⌘P 만 알아보므로 다른 키로 바꾼 인쇄는 곧바로 한다.
    if (route != .app_action or !web_osr.owns(surface_id) or !isPlainCommandP(event)) return route;
    const action = resolver.resolveWebAppAction(event, editable) orelse return route;
    return if (action == .print_page) .page_first else route;
}

/// DevTools 화면이 스스로 쓰는 ⌘ 키(찾기·다음 찾기·파일 열기·명령 실행·저장·중단점과 실행 이어 가기·확대와 축소) — 화면에 초점이 있으면 앱 단축키보다 먼저다. 나머지
/// ⌘ 키(탭·pane·닫기 등)는 maru 것이다.
fn devtoolsKey(event: terminal.KeyEvent) bool {
    const m = event.modifiers;
    if (!m.command or m.control) return false;
    const ch = switch (event.key) {
        .char => |c| if (c < 128) std.ascii.toLower(@intCast(c)) else return false,
        else => return false,
    };
    if (m.option) return ch == 'f' and !m.shift; // 모든 소스에서 찾기
    if (m.shift) return ch == 'p' or ch == 'g' or ch == '=' or ch == '+';
    return std.mem.indexOfScalar(u8, "fgpos\\;'/=+-0", ch) != null;
}

fn isPlainCommandP(event: terminal.KeyEvent) bool {
    const m = event.modifiers;
    if (!m.command or m.control or m.option or m.shift) return false;
    return switch (event.key) {
        .char => |ch| ch == 'p' or ch == 'P',
        else => false,
    };
}

/// WebKeyRoute 조회 뒤 실제 dispatch까지 살아 있는 **active WebView capability**를 다시 증명한다. dock entry
/// 존재만으로는 background tab/retired WKWebView를 허용하지 않고, workspace 쪽도 active Term이 browser인 경우만
/// 받는다. 모든 app action이 이 한 gate를 지나므로 사용자 rebind된 destructive action도 provenance를 우회하지 못한다.
pub fn webAppActionSource(self: *AppSession, surface_id: u64) ?WebAppActionSource {
    if (surface_id == 0) return null;
    if (self.dock_initialized) {
        if (file_panel_ops.fileEntryForSurfaceId(self, surface_id)) |entry| {
            if (entry.surface_id != surface_id) return null;
            // 옛 "그 entry가 group의 active여야 한다"는 capability 재증명의 FP16판. 배경 탭·비활성
            // 파일 Term의 늦은 WKWebView 키 이벤트가 보이지 않는 surface 기준으로 app action을
            // 실행하지 못하게 막는다(code-review max).
            if (!file_panel_ops.fileSurfaceIsVisible(self, surface_id)) return null;
            return .file_panel;
        }
    }
    if (!self.surface_initialized) return null;
    const term = pane_ops.activePane(self).activeTerm();
    if (!termIsWebBrowser(term) or term.surfaceId() != surface_id) return null;
    if (term_ops.activeSurface(self).id != surface_id or !self.ownsSurface(surface_id)) return null;
    return .workspace_browser;
}

/// WebKeyRoute.app_action 실행 전용 경로. Swift terminal key 전처리를 다시 타지 않고 같은 resolver가 돌려준
/// Action을 직접 dispatch한다. route 조회 뒤 config가 바뀌었으면 현재 resolver가 app action일 때만 실행한다.
pub fn dispatchWebAppAction(self: *AppSession, surface_id: u64, event: terminal.KeyEvent) bool {
    const source = webAppActionSource(self, surface_id) orelse return false;
    const action = self.loaded_config.keyBindingResolver().resolveWebAppAction(event, webContextIsEditable(self, surface_id)) orelse return false;
    if (action == .close_focused) {
        // 실제 NSEvent를 받은 WebView surface가 이 dispatch의 최신 provenance다. route 조회와 같은 main-actor
        // 이벤트 안에서도 stale/hidden surface를 방어하고, 별도 FocusOwner를 재읽어 terminal을 닫지 않는다.
        if (source == .file_panel) {
            // 실제 NSEvent source를 먼저 공용 native-focus funnel로 logical owner에 반영한다. 이후 dirty
            // sync/save가 늦게 끝나기 전에 사용자가 다른 곳을 focus하면 그 최신 owner가 close successor보다 이긴다.
            if (!self.focusFilePanelSurface(surface_id)) return false;
            file_panel_ops.requestFilePanelClose(self, surface_id);
        } else {
            // 실제 NSEvent source가 workspace browser이므로 stale dock owner/publish barrier를 먼저 버린다.
            // WebView에서 Metal successor로 responder를 넘겨야 하므로 logical owner 정합뿐 아니라 native
            // one-shot도 함께 요청한다. confirm을 취소해 browser가 남아도 다음 키의 SSOT는 workspace다.
            workspace_ops.focusWorkspaceInput(self);
            self.workspace_focus_pending = true;
            self.requestClose(.term_or_pane);
        }
    } else if (action == .close_term) {
        // 명시적 사용자 바인딩 호환 action이지만 terminal 전용이다. 파일 WebView에서는 resolver가 반환해도
        // consume-only no-op이고, active browser capability에서만 workspace cascade를 허용한다.
        if (source != .workspace_browser) return false;
        workspace_ops.focusWorkspaceInput(self);
        self.workspace_focus_pending = true;
        self.requestClose(.term_or_pane);
    } else if (isOsrSurface(surface_id) and action == .toggle_inspector) {
        // ⌥⌘I(그 동작에 묶인 키) — Chromium 탭에서는 DevTools 다(사용자 결정 2026-12-23). Terminal Inspector 는 메뉴로 연다.
        _ = osrToggleDevtools(self);
    } else if (isOsrSurface(surface_id) and osrEditFor(action) != null) {
        // W4c: Chromium 탭의 ⌘A·⌘Z·⌘⇧Z 는 페이지 편집 명령이다(WKWebView 는 WebKit 이 가진다).
        _ = osrEdit(self, osrEditFor(action).?);
    } else {
        self.dispatchAppAction(action);
    }
    self.total_app_key_events += 1;
    input_ops.settleKeyEventSummary(self);
    return true;
}

/// 슬라이스 4: ⌘X 잘라내기 — 선택 바이트를 **먼저 클립보드-쓰기 큐에 캡처**한 뒤 선택을 지운다(cut 표준: 바이트를 넘기지
/// "지금 선택을 복사해"가 아니라 → 비동기 순서 문제 없음). Swift가 pendingClipboard drain에서 그 바이트를 NSPasteboard에
/// 쓴다(OSC52 write와 같은 경로 — 새 ABI 불요). 편집 아님/선택 없음/OOM이면 무동작(선택 보존).
pub fn addrEditCut(self: *AppSession) void {
    if (self.addr_edit == null) return;
    const sel = self.addr_field.selection orelse return;
    const slice = self.addr_field.text.items[sel.lo()..sel.hi()];
    if (slice.len == 0) return;
    const captured = self.allocator.dupe(u8, slice) catch return; // OOM이면 cut 안 함(선택 보존)
    if (self.chrome_clipboard_write.len > 0) self.allocator.free(self.chrome_clipboard_write);
    self.chrome_clipboard_write = captured; // Swift가 다음 tick pendingClipboard drain에서 NSPasteboard에 씀
    _ = self.addr_field.deleteSelection();
}

/// 슬라이스 4: 클립보드 텍스트를 주소창 편집 필드에 삽입(⌘V) — 위생 처리 후 caret에 insertText(선택 있으면 대체).
/// 편집 아님이면 무동작. 큰 붙여넣기도 URL이라 상한 없이 그대로(필드는 동적 버퍼). 위생 처리(리뷰 #3·#7):
///  - **모든 C0 제어문자(<0x20)·DEL(0x7F) 제거** — 단일행 URL 오염 방지(옛 코드는 \r\n\0\t만 걸러 ESC·FF·VT 등이 샜다).
///  - **유효 UTF-8만 삽입**(손상 바이트 skip) — addr_field.text를 항상 유효 UTF-8로 유지해 displayCols(바이트-폴백)와
///    emitEditBand(codepoint 폭)가 어긋나 caret/선택/hit-test가 밀리는 것을 막는다.
pub fn addrEditPaste(self: *AppSession, bytes: []const u8) void {
    if (self.addr_edit == null) return;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(self.allocator);
    buf.ensureTotalCapacity(self.allocator, bytes.len) catch return;
    var i: usize = 0;
    while (i < bytes.len) {
        const n = std.unicode.utf8ByteSequenceLength(bytes[i]) catch {
            i += 1; // 손상 lead 바이트 skip
            continue;
        };
        if (i + n > bytes.len) break; // 잘린 멀티바이트(끝) — 버린다
        const cp = std.unicode.utf8Decode(bytes[i .. i + n]) catch {
            i += 1; // 손상 시퀀스 skip
            continue;
        };
        if (cp >= 0x20 and cp != 0x7F) buf.appendSlice(self.allocator, bytes[i .. i + n]) catch return; // C0·DEL 제외
        i += n;
    }
    if (buf.items.len > 0) self.addr_field.insertText(self.allocator, buf.items) catch {};
}

/// 세팅 window.background-image 행 활성으로 파일 선택창 요청이 대기 중인지 — 1회성 drain(Swift가 매 tick 호출,
/// 1이면 NSOpenPanel을 연다). take_bell과 같은 패턴. (배경 이미지 파일 선택 — 사용자 요청)
/// 웹 탭 페이지 내 찾기 질의를 낸다(§8 슬라이스 ②). 활성 web 탭이 없으면 무동작.
/// 매 호출이 새 `seq`를 달아 **늦게 오는 이전 회신을 무효로** 만든다.
///
/// **엔진으로 갈린다(P0-2).** 활성 Term 이 Chromium 탭이면(`isOsrTerm`) Swift 를 거치지 않고 sidecar 로 보낸다(`submitOsrFind`) — 예전에는
/// 여기서 Swift 질의를 세웠고, Swift 는 그 탭의 WKWebView 가 없어 「전달 못함」을 돌려주고, tick 이 다시 내 **창 전체를 화면 주사율로 계속
/// 다시 그렸다**(실측 776 번·≈ 62 fps — docs/plans/web-osr-backend.md P0-2). WebKit 탭·파일 Term(html·md — `isBrowserTerm` 이 거른다)은 예전 길 그대로다.
pub fn submitWebFind(self: *AppSession, backwards: bool) void {
    const sid = activeWebSurfaceIdAnyKind(self);
    if (sid == 0) return;
    if (self.chrome_host.find.input.query.items.len == 0) {
        // 빈 질의는 보내지 않는다 — WebKit이 뭘 찾을지 정의되지 않고, 하이라이트만 흔든다.
        self.web_find_pending = null;
        self.web_find_last_surface = 0;
        self.chrome_host.find.page_found = null; // 검색한 것이 없으니 찾음/없음도 없다
        self.chrome_host.find.page_count = null;
        stopOsrFind(self); // Chromium 은 칠한 것을 지운다(P0-2 — 검색어를 다 지웠다)
        return;
    }
    const q = self.chrome_host.find.input.query.items;
    if (q.len > self.web_find_query_buf.len) return; // 상한 초과는 제출하지 않는다(잘라 보내지 않는다)
    if (isOsrTerm(pane_ops.activePane(self).activeTerm())) return submitOsrFind(self, sid, q, !backwards);
    stopOsrFind(self); // 다른 대상으로 옮겼다 — 앞 Chromium 탭의 하이라이트를 지운다(P0-2, 없으면 무동작)
    self.chrome_host.find.page_count = null;
    @memcpy(self.web_find_query_buf[0..q.len], q);
    self.web_find_query_len = q.len;
    self.web_find_seq +%= 1;
    self.web_find_last_surface = sid;
    self.web_find_pending = .{ .seq = self.web_find_seq, .surface_id = sid, .backwards = backwards };
    self.metal_dirty = true;
    findTestReport("submit route=webkit sid={d} seq={d}", .{ sid, self.web_find_seq });
}

/// P0-2: Chromium 탭의 페이지 찾기 — sidecar 에 곧바로(`web_osr.find`). 그 탭의 브라우저가 아직 없으면(`not_ready` — 막 연 탭·sidecar 재시작)
/// 아무것도 세우지 않고 돌아간다: 「보냈다」 표지가 없으니 tick 이 다음에 다시 내고, **다시 그리기를 청하지 않는다**(보낸 것이 없다 — 고리가
/// 되지 않는다). 보냈으면 표지(`web_find_last_surface`·질의 사본)를 세워 tick 이 같은 탭·같은 검색어로 다시 내지 않게 한다.
/// `web_find_seq` 도 올린다 — WebKit 탭에 낸 질의의 늦은 답이 이 탭의 오버레이에 붙지 않게(`provideWebFindResult` 는 seq 와 대상만 본다).
fn submitOsrFind(self: *AppSession, sid: u64, q: []const u8, forward: bool) void {
    if (self.web_find_osr_surface != 0 and self.web_find_osr_surface != sid) {
        stopOsrFind(self); // 앞 탭의 찾기(다른 탭으로 옮겼다)
        self.chrome_host.find.page_count = null;
    }
    const sent = web_osr.find(self.allocator, sid, q, forward);
    switch (sent) {
        .not_ready => return,
        .sent => |request| {
            self.web_find_osr_surface = sid;
            self.web_find_osr_request = request;
            self.web_find_osr_seen = 0; // 새 번호 — 그 탭의 답 세대는 이어 오르므로 처음부터 받는다
        },
        .refused => {
            // 보낼 수 없는 글(제어 문자 등) — 다시 해도 같으니 「보냈다」로 치고 수는 비운다. 칠해 둔 앞 찾기도 지운다.
            stopOsrFind(self);
            self.chrome_host.find.page_count = null;
        },
    }
    self.chrome_host.find.page_found = null; // WebKit 의 찾음/없음은 이 탭 것이 아니다
    @memcpy(self.web_find_query_buf[0..q.len], q);
    self.web_find_query_len = q.len;
    self.web_find_seq +%= 1;
    self.web_find_pending = null;
    self.web_find_last_surface = sid;
    findTestReport("submit route=osr sid={d} {s}", .{ sid, @tagName(sent) });
}

/// P0-2: 이 창이 Chromium 탭에 낸 찾기를 멈춘다(하이라이트를 지운다) — 그 탭의 지금 찾기가 이 창의 번호일 때만 sidecar 에 간다(`findStop`).
/// 그 탭의 「보냈다」 표지도 내린다 — 그 탭으로 돌아와 오버레이가 열려 있으면 tick 이 다시 낸다(멈춘 찾기를 보냈다고 남기면 수가 비고 칠한
/// 것도 없는 채 다시 내지 않는다). 없으면 무동작.
pub fn stopOsrFind(self: *AppSession) void {
    stopOsrFindKeeping(self, false);
}

fn stopOsrFindKeeping(self: *AppSession, keep_selection: bool) void {
    if (self.web_find_osr_surface == 0) return;
    web_osr.findStop(self.allocator, self.web_find_osr_surface, self.web_find_osr_request, keep_selection);
    if (self.web_find_last_surface == self.web_find_osr_surface) self.web_find_last_surface = 0;
    self.web_find_osr_surface = 0;
    self.web_find_osr_request = 0;
}

/// P0-2: 오버레이가 열리거나 닫힐 때(가장자리) Chromium 찾기를 멈춘다 — 닫는 길(Esc·⌘F 다시·배타 오버레이·diff 찾기 정리 …)마다 넣으면 하나를
/// 빠뜨리므로 tick 이 값의 바뀜으로 본다. **닫힘은 칠만 지우고 지금 일치를 선택으로 남긴다**(P0-2 후속 — Chrome 의 Esc 와 같다): 그래야 닫힌 채 누른
/// ⌘G 가 상자를 다시 열며 그 **다음** 일치로 이어진다(`reopenOsrFind` — 선택을 지우면 처음부터 찾았다, 실앱 실측). 선택은 그 탭이 키 포커스를 가질 때만
/// 남는다(판정자 `find-keep`) — 못 남기면 다음 ⌘G 가 처음부터일 뿐이다. 열림(⌘F 새 찾기)에서는 남은 선택까지 지운다.
pub fn reconcileOsrFind(self: *AppSession) void {
    const open = self.chrome_host.find.open;
    if (open == self.web_find_open_seen) return;
    self.web_find_open_seen = open;
    stopOsrFindKeeping(self, !open);
}

/// P0-2 후속(사용자 결정 2026-11-17 「Chrome 처럼 상자 다시 열기」): Chromium 탭에서 찾기 상자가 닫힌 채 ⌘G·⇧⌘G 를 누르면 상자를 **마지막 검색어로** 다시 열고
/// 다음·이전 일치로 한 걸음 — 답이 오면 `cur/total` 이 선다. 상자가 닫힐 때 지금 일치를 선택으로 남겼으므로(`reconcileOsrFind`) 그 뒤에서 이어진다.
/// 참이면 처리했다. 거짓(상자가 열렸다·활성 Term 이 Chromium 탭이 아니다 — WebKit 탭·파일 Term·터미널·편집기·검색 이력이 없다)이면 부르는 쪽이 예전 길로 간다
/// — WebKit 탭과 파일 패널은 닫힌 채 찾고 선택만 남긴다(지금 그대로).
pub fn reopenOsrFind(self: *AppSession, backwards: bool) bool {
    if (self.chrome_host.find.open) return false;
    if (!isOsrTerm(pane_ops.activePane(self).activeTerm())) return false;
    if (self.chrome_host.find.input.query.items.len == 0) return false;
    find_ops.reopenFindKeepingQuery(self);
    // 이 열림은 가장자리로 보지 않는다 — 보면 다음 tick 이 방금 낸 찾기를 멈춘다(열림의 멈춤은 ⌘F 의 새 빈 찾기를 위한 것이다).
    self.web_find_open_seen = true;
    self.chrome_host.find.nav_forward = !backwards;
    submitWebFind(self, backwards);
    self.metal_dirty = true; // 상자를 그린다
    return true;
}

/// P0-2: tick 의 「이미 이 탭에 이 검색어를 보냈나」 중 엔진 몫 — WebKit 탭은 늘 참(예전 판정 그대로). Chromium 탭은 이 창의 찾기가 그 탭에
/// 아직 살아 있어야 참이다: sidecar 가 다시 떠 브라우저가 새로 만들어졌으면(`browser_created` 가 찾기를 비운다) 다시 낸다. 보낼 수 없는
/// 글이었으면(`refused` — 번호 없이 표지만 섰다) 다시 내지 않는다.
pub fn osrFindCurrent(self: *AppSession, sid: u64) bool {
    if (!isOsrTerm(pane_ops.activePane(self).activeTerm())) return true;
    if (self.web_find_osr_surface == sid) return web_osr.findLive(sid, self.web_find_osr_request);
    // 그 탭에 이 창의 찾기가 없는데 표지가 섰다 — 보낼 수 없는 글이었다(`refused` — 멈춤은 표지를 내린다). 다시 내지 않는다.
    return self.web_find_last_surface == sid;
}

/// P0-2: 이 창의 Chromium 찾기의 새 답을 오버레이에 싣는다 — 오버레이가 열려 있고, 보이는 탭이 그 탭이고, 답이 이 창의 지금 번호이며 처음
/// 보는 세대일 때만(WebKit 답의 규칙과 같다 — 닫힌 오버레이·옮긴 탭·늦은 답은 반영하지 않는다).
pub fn pollOsrFindResult(self: *AppSession) void {
    const sid = self.web_find_osr_surface;
    if (sid == 0 or !self.chrome_host.find.open) return;
    if (activeWebSurfaceIdAnyKind(self) != sid) return;
    const answer = web_osr.findAnswer(sid) orelse return;
    if (answer.request != self.web_find_osr_request or answer.generation == self.web_find_osr_seen) return;
    self.web_find_osr_seen = answer.generation;
    self.chrome_host.find.page_count = .{ .active = answer.active, .total = answer.count };
    self.metal_dirty = true;
    findTestReport("result route=osr request={d} {d}/{d} final={}", .{ answer.request, answer.active, answer.count, answer.final });
}

comptime {
    // 두 엔진이 같은 길이까지 찾는다 — Chromium 의 wire 상한이 오버레이 질의 사본(WebKit 과 함께 쓴다)보다 작으면 긴 질의를 sidecar 가 거절한다.
    std.debug.assert(@typeInfo(@FieldType(AppSession, "web_find_query_buf")).array.len <= ws_find_cap);
}
const ws_find_cap = maru.session.web_sidecar.wire.max_find_text_bytes;

/// 시험 앱(`MARU_WEB_OSR_TEST_INPUT`)에서만 찾기의 제출·답을 stderr 에 한 줄씩 적는다(P0-2 — 다시 제출하는 고리를 세는 실앱 판정).
fn findTestReport(comptime fmt: []const u8, args: anytype) void {
    if (builtin.is_test or std.c.getenv("MARU_WEB_OSR_TEST_INPUT") == null) return;
    std.debug.print("osr-test find " ++ fmt ++ "\n", args);
}

/// 소비하지 않고 길이만 본다 — ABI가 out 용량을 **소비 전에** 검사하려고 쓴다(못 담을 질의를 삼키면
/// 검색이 조용히 죽는다).
pub fn peekWebFindQueryLen(self: *const AppSession) ?usize {
    if (self.web_find_pending == null) return null;
    return self.web_find_query_len;
}

pub fn takeWebFindQuery(self: *AppSession) ?WebFindRequest {
    const p = self.web_find_pending orelse return null;
    self.web_find_pending = null;
    return .{
        .seq = p.seq,
        .surface_id = p.surface_id,
        .backwards = p.backwards,
        .query = self.web_find_query_buf[0..self.web_find_query_len],
    };
}

/// Swift가 `WKWebView.find` 결과를 돌려준다.
///
/// **늦은 회신은 버린다**: seq가 현재 것과 다르면 그 사이 새 질의가 나갔다는 뜻이고, 오버레이가 닫혔거나
/// 활성 탭이 웹이 아니면 반영할 화면 자체가 없다(docs/web-panel-features.md §8 "비동기 수명").
/// Swift가 **전달하지 못했다**고 신고한다(그 surface의 WKWebView가 아직 없음). 걷어 간 질의를 그냥 버리면
/// `web_find_last_surface`가 "보냈다"로 남아 tick이 영영 재시도하지 않는다 — 검색이 조용히 죽는 경로다.
/// 마커만 지우면 다음 tick이 같은 조건에서 다시 제출한다(패널은 한두 프레임 안에 생긴다 —
/// `takeWebAddrNavigate`가 "아직 WKWebView가 없는 Term은 다음 tick에 다시 본다"로 푸는 것과 같은 문제·같은 답).
pub fn reportWebFindUndeliverable(self: *AppSession, seq: u64) void {
    if (seq == 0 or seq != self.web_find_seq) return; // 늦은 신고는 무시(그 사이 새 질의가 나갔다)
    self.web_find_last_surface = 0;
    findTestReport("undeliverable seq={d}", .{seq});
}

pub fn provideWebFindResult(self: *AppSession, seq: u64, found: bool) void {
    if (seq == 0 or seq != self.web_find_seq) return;
    if (!self.chrome_host.find.open) return;
    // **seq만으로는 부족하다**: A에서 제출한 뒤 결과가 오기 전에 B로 옮기면 seq는 아직 유효하지만 그 답은
    // A의 것이다. 그대로 붙이면 B 화면이 A의 찾음/없음을 말한다(실측). 제출 대상과 지금 보이는 탭이 같을
    // 때만 반영한다 — 다르면 어차피 tick이 B로 재제출한다.
    const active = activeWebSurfaceIdAnyKind(self);
    if (active == 0 or active != self.web_find_last_surface) return;
    // 결과가 사는 곳은 **오버레이 상태 하나**다(`find.page_found`) — 세션에 사본을 또 두면 어느 쪽이
    // 진짜인지 흐려진다. 초안은 `web_find_result`도 들었는데 아무도 읽지 않는 죽은 상태였다.
    self.chrome_host.find.page_found = found;
    self.metal_dirty = true;
    findTestReport("result route=webkit seq={d} found={}", .{ seq, found });
}

// --- 익명 struct 반환에 이름을 준 뒤 옮겨 온 함수 ---
// 반환 타입이 `?struct { ... }`이던 동안은 허브 facade가 만든 타입과 이 파일이 만든 타입이 서로
// 다른 타입이 되어 옮길 수 없었다. `AppSession`에 이름 있는 타입을 두어 해결했다.

/// Phase 7e-3: nav 버튼(back/forward/reload) 클릭 신호를 drain(1회성). null=이번 tick 없음. 7e-3 Swift가 code에 따라
/// BrowserControl.goBack/goForward/reload(webPanels[surface_id].webView)를 실행한다. code: 0=back·1=forward·2=reload.
/// Chromium 탭의 단추는 tick 이 보낸다(`sendOsrNavigations`, P0-3) — 여기서는 걷지 않고 null(Swift 에 넘기면 WKWebView 가 없어 잃는다).
pub fn takeWebNavAction(self: *AppSession) ?WebNavAction {
    if (self.web_nav_action_pending) |sid| {
        if (isOsrSurface(sid)) return null;
        self.web_nav_action_pending = null;
        return .{ .surface_id = sid, .code = self.web_nav_action_code };
    }
    return null;
}

/// W4d: 설정의 브라우저 엔진이 바뀌었으면(파일 reload·설정 화면) 한 번 알린다 — 다시 시작하면 바뀐다, 또는 골라도 쓸 수 없는 까닭. 다시 시작해도
/// 그대로면(webkit → auto 인데 설치가 없다) 알리지 않는다.
pub fn noteBrowserEngineConfig(self: *AppSession) void {
    switch (web_osr.engineChangeNotice(self.loaded_config.config.browser.engine)) {
        .none => {},
        .restart => self.showNoticeKey(.set_browser_engine_restart),
        .not_installed => self.showNoticeKey(.web_osr_not_installed),
        .os_too_old => self.showNoticeKey(.web_osr_needs_macos13),
    }
}

/// 설정 화면의 브라우저 엔진 값 이름.
pub fn engineLabel(engine: config_mod.theme.BrowserEngine) []const u8 {
    return switch (engine) {
        .auto => maru.i18n.t(.set_browser_engine_auto),
        .webkit => "WebKit",
        .chromium => "Chromium",
    };
}

/// 설정 화면의 값 칸 — 「자동」이면 지금 도는 엔진을 괄호로 붙인다(「자동 (WebKit)」).
pub fn engineValueLabel(arena: std.mem.Allocator, engine: config_mod.theme.BrowserEngine) ![]const u8 {
    const status = web_osr.engineStatus();
    if (engine != .auto or status == null) return engineLabel(engine);
    return std.fmt.allocPrint(arena, "{s} ({s})", .{ engineLabel(.auto), engineLabel(if (status.?.chromium) .chromium else .webkit) });
}

/// 설정 화면의 브라우저 엔진 줄을 고르면 보이는 「지금은 …」 — 어느 엔진으로 도는지와 까닭(아직 정하지 않았으면 null).
pub fn engineStatusLabel() ?[]const u8 {
    const status = web_osr.engineStatus() orelse return null;
    if (status.chromium) return maru.i18n.t(.web_engine_now_chromium);
    return maru.i18n.t(switch (status.reason) {
        .not_installed => .web_engine_now_not_installed,
        .os_too_old => .web_engine_now_os,
        .assistive => .web_engine_now_assistive,
        .mismatch => .web_engine_now_mismatch,
        .chosen, .installed, .dev_build => .web_engine_now_webkit,
    });
}

test "W9e② v20c N3: sheet 진입(대화상자·파일·권한·위치)은 답을 사람의 것으로 싣는다 — 기억된 위치 요청은 maru 가 답한다" {
    const gpa = std.testing.allocator;
    const tab: u64 = 900_731;
    try web_osr.testHold(gpa, tab);
    web_osr.testRunning(tab);
    defer {
        web_osr.destroy(gpa, tab);
        web_osr.testForget(gpa);
    }
    // 이 진입들은 세션의 할당자와 띄운 sheet 표시만 쓴다.
    var app: AppSession = undefined;
    app.allocator = gpa;
    app.osr_dialog = null;
    app.osr_dialog_ready = false;
    web_osr.testApply(gpa, .{ .js_dialog = .{ .browser = tab, .request = 1, .kind = .prompt, .origin = "", .message = "" } });
    web_osr.test_last_reply_user = null;
    osrDialogReply(&app, tab, web_osr.testDialogToken(tab).?, true, "typed", false);
    try std.testing.expectEqual(@as(?bool, true), web_osr.test_last_reply_user);
    web_osr.testApply(gpa, .{ .file_dialog = .{ .browser = tab, .request = 2, .mode = .open } });
    web_osr.test_last_reply_user = null;
    osrFileDialogReply(&app, tab, web_osr.testDialogToken(tab).?, false);
    try std.testing.expectEqual(@as(?bool, true), web_osr.test_last_reply_user);
    web_osr.testApply(gpa, .{ .permission_request = .{ .browser = tab, .request = 3, .origin = "https://meet.example", .media = 0b11 } });
    web_osr.test_last_reply_user = null;
    try std.testing.expect(osrPermissionReply(&app, tab, web_osr.testDialogToken(tab).?, .deny));
    try std.testing.expectEqual(@as(?bool, true), web_osr.test_last_reply_user);
    web_osr.testApply(gpa, .{ .permission_request = .{ .browser = tab, .request = 4, .origin = "https://map.example", .kinds = ws.message.PermissionKind.geolocation.bit() } });
    web_osr.test_last_reply_user = null;
    _ = osrLocationReply(&app, tab, web_osr.testDialogToken(tab).?, .unavailable, .{ .latitude = 0, .longitude = 0, .accuracy = 1 });
    try std.testing.expectEqual(@as(?bool, true), web_osr.test_last_reply_user);
    web_osr.testApply(gpa, .{ .permission_request = .{ .browser = tab, .request = 5, .origin = "https://map.example", .kinds = ws.message.PermissionKind.geolocation.bit(), .remembered = true } });
    if (web_osr.testDialogToken(tab)) |remembered| {
        web_osr.test_last_reply_user = null;
        _ = osrLocationReply(&app, tab, remembered, .unavailable, .{ .latitude = 0, .longitude = 0, .accuracy = 1 });
        try std.testing.expectEqual(@as(?bool, false), web_osr.test_last_reply_user);
    }
}

test "에이전트가 허용한 권한 요청(2026-11-18): 떠 있던 sheet 는 사라진 것처럼 거두고(사람의 단추가 두 번째 답을 내지 않게), 창이 낸 답은 에이전트 것 — user 거짓" {
    const gpa = std.testing.allocator;
    const tab: u64 = 900_733;
    try web_osr.testHold(gpa, tab);
    web_osr.testRunning(tab);
    defer {
        web_osr.destroy(gpa, tab);
        web_osr.testForget(gpa);
    }
    const all = struct {
        fn granted(_: ?*const anyopaque, _: u64) bool {
            return true;
        }
    };
    const access: web_osr.DialogAccess = .{ .granted = all.granted };
    var app: AppSession = undefined;
    app.allocator = gpa;
    app.osr_dialog_dismiss = false;
    // 알림 요청 — 이 창이 sheet 를 띄웠다(Swift 가 가져갔다).
    web_osr.testApply(gpa, .{ .permission_request = .{ .browser = tab, .request = 1, .origin = "https://news.example", .kinds = ws.message.PermissionKind.notifications.bit() } });
    const t1 = web_osr.testDialogToken(tab).?;
    web_osr.markDialogShown(tab, t1, @intFromPtr(&app));
    app.osr_dialog = .{ .surface_id = tab, .token = t1 };
    app.osr_dialog_ready = false;
    tickOsrDialog(&app);
    try std.testing.expect(app.osr_dialog != null and !app.osr_dialog_dismiss); // 아직 기다린다 — 그대로
    _ = try web_osr.agentAnswerPermission(gpa, tab, null, .allow, access);
    tickOsrDialog(&app);
    try std.testing.expect(app.osr_dialog == null and takeOsrDialogDismiss(&app)); // sheet 를 거둔다
    try std.testing.expect(web_osr.dialogPending(tab, t1) != null); // 요청은 남는다 — 창이 답한다
    const taken = takeOsrAgentAllow(&app).?;
    try std.testing.expect(taken.surface_id == tab and taken.token == t1 and taken.kinds == ws.message.PermissionKind.notifications.bit());
    try std.testing.expect(takeOsrAgentAllow(&app) == null);
    web_osr.test_last_reply_user = null;
    try std.testing.expect(osrPermissionReply(&app, tab, t1, .accept));
    try std.testing.expectEqual(@as(?bool, false), web_osr.test_last_reply_user);
    // 위치 — 띄우기 전(가져가기 전)이면 그냥 거둔다, 창이 낸 좌표 답도 에이전트 것.
    web_osr.testApply(gpa, .{ .permission_request = .{ .browser = tab, .request = 2, .origin = "https://map.example", .kinds = ws.message.PermissionKind.geolocation.bit() } });
    const t2 = web_osr.testDialogToken(tab).?;
    app.osr_dialog = .{ .surface_id = tab, .token = t2 };
    app.osr_dialog_ready = true;
    _ = try web_osr.agentAnswerPermission(gpa, tab, t2, .allow, access);
    tickOsrDialog(&app);
    try std.testing.expect(app.osr_dialog == null and !app.osr_dialog_ready and !takeOsrDialogDismiss(&app));
    _ = takeOsrAgentAllow(&app).?;
    web_osr.test_last_reply_user = null;
    try std.testing.expect(osrLocationReply(&app, tab, t2, .position, .{ .latitude = 1, .longitude = 2, .accuracy = 3 }));
    try std.testing.expectEqual(@as(?bool, false), web_osr.test_last_reply_user);
}

test "permission sheet text lists each asked permission once and notes remembering only for prompts" {
    const lang_before = maru.i18n.lang();
    defer maru.i18n.setLang(lang_before);
    maru.i18n.setLang(.ko);
    const kinds = ws.message.PermissionKind;
    var buf: [2048]u8 = undefined;
    // 저장소 접근 두 비트는 한 이름 — 한 줄만. 프롬프트라 기억 안내가 붙는다.
    const prompt = permissionMessage(&buf, kinds.storage_access.bit() | kinds.top_level_storage_access.bit() | kinds.notifications.bit(), 0);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, prompt, maru.i18n.tIn(.ko, .perm_storage_access)));
    try std.testing.expect(std.mem.indexOf(u8, prompt, maru.i18n.tIn(.ko, .perm_notifications)) != null);
    try std.testing.expect(std.mem.endsWith(u8, prompt, maru.i18n.tIn(.ko, .web_permission_remembered)));
    // 미디어 답은 Chromium 이 기억하지 않는다 — 안내가 없다. 마이크·카메라 순서로 한 줄씩.
    const media = permissionMessage(&buf, 0, ws.message.MediaPermission.camera.bit() | ws.message.MediaPermission.microphone.bit());
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, media, "\n"));
    try std.testing.expect(std.mem.indexOf(u8, media, maru.i18n.tIn(.ko, .web_permission_remembered)) == null);
    // 위치만 청하면 위치 안내(이 탭에서 다시 시작할 때까지)가 붙는다 — 사이트 기억 안내가 아니다. 위치와 알림을 함께면 사이트 안내.
    const location_only = permissionMessage(&buf, kinds.geolocation.bit(), 0);
    try std.testing.expect(std.mem.indexOf(u8, location_only, maru.i18n.tIn(.ko, .web_permission_remembered)) == null);
    try std.testing.expect(std.mem.endsWith(u8, location_only, maru.i18n.tIn(.ko, .web_permission_location_note)));
    try std.testing.expect(std.mem.indexOf(u8, permissionMessage(&buf, kinds.geolocation.bit() | kinds.notifications.bit(), 0), maru.i18n.tIn(.ko, .web_permission_remembered)) != null);
    // 버퍼가 모자라면 앞쪽 줄까지만(자른 줄은 없다).
    var small: [24]u8 = undefined;
    const cut = permissionMessage(&small, kinds.notifications.bit() | kinds.midi_sysex.bit(), 0);
    try std.testing.expect(cut.len <= small.len and std.unicode.utf8ValidateSlice(cut));
}

test "W9c② 적대 리뷰 4·5 회차: 키 대상의 바뀜은 사용자 것이 기본 — maru 가 표시한 그 이동이 200 ms 안에 일어날 때만 maru 것" {
    const m: AppFocusMark = .{ .from = 7, .to = 0, .ms = 10_000 };
    try std.testing.expect(!appMadeFocusChange(null, 7, 0, 10_000)); // 표시 없음 — 메뉴 단축키·⌘Tab·알림 누름도 사용자 것
    try std.testing.expect(appMadeFocusChange(m, 7, 0, 10_016)); // sheet 가 키를 가져갔다 — 다음 tick
    try std.testing.expect(!appMadeFocusChange(m, 7, 0, 10_201)); // 이동 없이 남은 표시는 버린다
    try std.testing.expect(!appMadeFocusChange(m, 8, 7, 10_016)); // 다른 이동(사용자의 탭 전환)엔 쓰지 않는다
    const any: AppFocusMark = .{ .from = 7, .to = null, .ms = 10_000 };
    try std.testing.expect(appMadeFocusChange(any, 7, 9, 10_016)); // 닫힌 탭의 이웃 — 어디로든
    try std.testing.expect(!appMadeFocusChange(any, 9, 7, 10_016));
    try std.testing.expect(!appMadeFocusChange(m, 7, 9, 10_016)); // 출발은 맞지만 도착이 다르다(sheet 대신 사용자가 다른 탭으로) — 사용자 것
}
