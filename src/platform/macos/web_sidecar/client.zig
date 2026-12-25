//! 모든 브라우저가 함께 쓰는 `cef_client_t` 와 처리기들(W1c). CEF 는 콜백에서 browser identifier 로만 브라우저를
//! 알려 주므로 `browsers.state.registry` 에서 maru 의 `BrowserId` 를 찾아 알림을 보낸다.
//!
//! **팝업은 막는다**: 창 없는 브라우저라도 `window.open` 의 기본 동작은 네이티브 Chrome 창이다 — maru 가 통제하지
//! 못하는 창을 sidecar 가 열면 안 된다. 새 탭 요청이면 주소만 maru 에 보내 maru 가 탭으로 연다(W6e — `new_tab.zig`).
//!
//! **JS 대화상자도 막는다**: `alert`·`confirm`·`prompt` 의 기본 동작도 네이티브 창이고 사용자 제스처 없이 뜬다(적대 검증).
//! 임시 안전 기본값으로 억제한다 — `alert` 는 바로 돌아오고 `confirm`·`prompt` 는 취소로 끝난다. maru 가 대화상자를
//! 그리는 것은 W5(C6)다. 떠나기 확인(beforeunload)은 떠나기로 답한다.
//!
//! **우클릭 메뉴는 띄우지 않는다**(W4): 메뉴 항목을 비운다. 비우지 않아도 창 없는 모드에서 부모 view 가 없으면 CEF 의 Mac
//! 메뉴는 뜨지 않는다(`menu_runner_mac.mm` — W6 착수 전 조사; 처음 적은 「UI 스레드가 메뉴 루프에 묶인다」는 이 설정에서는
//! 틀렸다). 페이지의 `contextmenu` 이벤트는 그대로 간다. maru 의 메뉴는 W6c(D5 — NSMenu)다.
//!
//! **제목은 조절한다**: 같은 제목은 다시 안 보내고, 간격 안의 변경은 마지막 것만 보낸다(`title_gate.zig`).

const std = @import("std");
const protocol = @import("web_sidecar_protocol");
const c = @import("cef.zig").c;
const object = @import("object.zig");
const library = @import("library.zig");
const browsers = @import("browsers.zig");
const dialogs = @import("dialogs.zig");
const permissions = @import("permissions.zig");
const title_gate = @import("title_gate.zig");
const input = @import("input.zig");
const tooltip = @import("tooltip.zig");
const context_menus = @import("context_menu.zig");
const drag = @import("drag.zig");
const notifications = @import("notifications.zig");
const new_tab = @import("new_tab.zig");
const console = @import("console.zig");
const network = @import("network.zig");
const blocking = @import("blocking.zig"); // W9d③: 요청 막기의 진행 중 이동·주소·엄격 모드

var client_obj: c.cef_client_t = undefined;
var life_span: c.cef_life_span_handler_t = undefined;
var render: c.cef_render_handler_t = undefined;
var display: c.cef_display_handler_t = undefined;
var load: c.cef_load_handler_t = undefined;
var request: c.cef_request_handler_t = undefined;
var jsdialog: c.cef_jsdialog_handler_t = undefined;
var file_dialog: c.cef_dialog_handler_t = undefined;
var context_menu: c.cef_context_menu_handler_t = undefined;
var permission: c.cef_permission_handler_t = undefined;
var frame_handler: c.cef_frame_handler_t = undefined;
var find_handler: c.cef_find_handler_t = undefined; // P0-2: 페이지 찾기의 답
var keyboard: *c.cef_keyboard_handler_t = undefined; // 안 쓴 키(⌘←·⌘→)
var title_task: c.cef_task_t = undefined;
var title_flush_posted = false;
var ready = false;

/// 프로세스 수명 동안 사는 client. 첫 호출에서 채운다(CEF UI 스레드).
pub fn get() *c.cef_client_t {
    if (!ready) {
        ready = true;
        client_obj = object.zeroed(c.cef_client_t);
        object.staticRefCounted(&client_obj.base);
        life_span = object.zeroed(c.cef_life_span_handler_t);
        object.staticRefCounted(&life_span.base);
        render = object.zeroed(c.cef_render_handler_t);
        object.staticRefCounted(&render.base);
        display = object.zeroed(c.cef_display_handler_t);
        object.staticRefCounted(&display.base);
        load = object.zeroed(c.cef_load_handler_t);
        object.staticRefCounted(&load.base);
        request = object.zeroed(c.cef_request_handler_t);
        object.staticRefCounted(&request.base);
        jsdialog = object.zeroed(c.cef_jsdialog_handler_t);
        object.staticRefCounted(&jsdialog.base);
        file_dialog = object.zeroed(c.cef_dialog_handler_t);
        object.staticRefCounted(&file_dialog.base);
        context_menu = object.zeroed(c.cef_context_menu_handler_t);
        object.staticRefCounted(&context_menu.base);
        permission = object.zeroed(c.cef_permission_handler_t);
        object.staticRefCounted(&permission.base);
        frame_handler = object.zeroed(c.cef_frame_handler_t);
        object.staticRefCounted(&frame_handler.base);
        find_handler = object.zeroed(c.cef_find_handler_t);
        object.staticRefCounted(&find_handler.base);
        find_handler.on_find_result = &@import("find.zig").onFindResult;
        title_task = object.zeroed(c.cef_task_t);
        object.staticRefCounted(&title_task.base);
        title_task.execute = &flushTitles;

        client_obj.get_life_span_handler = &getLifeSpan;
        client_obj.get_render_handler = &getRender;
        client_obj.get_display_handler = &getDisplay;
        client_obj.get_load_handler = &getLoad;
        client_obj.get_request_handler = &getRequest;
        client_obj.get_jsdialog_handler = &getJsDialog;
        client_obj.get_dialog_handler = &getFileDialog;
        client_obj.get_context_menu_handler = &getContextMenu;
        client_obj.get_permission_handler = &getPermission;
        client_obj.get_download_handler = &getDownload;
        client_obj.get_frame_handler = &getFrameHandler;
        client_obj.get_find_handler = &getFindHandler; // P0-2
        keyboard = input.keyboardHandler();
        client_obj.get_keyboard_handler = &getKeyboard;
        // W5c: helper 의 알림 대리 스크립트가 보내는 프로세스 메시지.
        client_obj.on_process_message_received = &notifications.onProcessMessageReceived;
        life_span.on_before_popup = &onBeforePopup;
        life_span.on_before_popup_aborted = &new_tab.onBeforePopupAborted;
        life_span.on_after_created = &new_tab.onAfterCreated;
        life_span.on_before_close = &onBeforeClose;
        life_span.do_close = &doClose;
        render.get_view_rect = &getViewRect;
        render.get_screen_info = &getScreenInfo;
        render.on_paint = &onPaint;
        render.on_accelerated_paint = &onAcceleratedPaint;
        render.on_popup_show = &onPopupShow;
        render.on_popup_size = &onPopupSize;
        render.on_ime_composition_range_changed = &input.onImeCompositionRangeChanged;
        render.update_drag_cursor = &drag.onUpdateDragCursor;
        render.start_dragging = &drag.onStartDragging;
        render.on_scroll_offset_changed = &onScrollOffsetChanged;
        frame_handler.on_frame_detached = &onFrameDetached;
        display.on_title_change = &onTitleChange;
        display.on_address_change = &onAddressChange;
        display.on_cursor_change = &input.onCursorChange;
        display.on_tooltip = &tooltip.onTooltip;
        display.on_console_message = &console.onConsoleMessage; // W9c①
        load.on_loading_state_change = &onLoadingStateChange;
        load.on_load_end = &onLoadEnd;
        load.on_load_start = &onLoadStart;
        load.on_load_error = &dialogs.onLoadError;
        request.on_render_process_terminated = &onRenderProcessTerminated;
        request.on_open_urlfrom_tab = &new_tab.onOpenUrlFromTab;
        request.on_before_browse = &onBeforeBrowse; // W9a 적대 리뷰 5 회차
        // W9d①: 지켜보는 탭(maru 의 `net_watch`)의 요청 — IO 스레드에서 불린다. 지켜보는 탭이 없으면 곧 null.
        network.init();
        request.get_resource_request_handler = &network.resourceRequestHandler;
        jsdialog.on_jsdialog = &dialogs.onJsDialog;
        jsdialog.on_before_unload_dialog = &dialogs.onBeforeUnloadDialog;
        jsdialog.on_reset_dialog_state = &dialogs.onResetDialogState;
        jsdialog.on_dialog_closed = &dialogs.onDialogClosed;
        file_dialog.on_file_dialog = &dialogs.onFileDialog;
        context_menu.run_context_menu = &context_menus.onRun;
        context_menu.on_context_menu_dismissed = &context_menus.onDismissed;
        permission.on_show_permission_prompt = &permissions.onShowPermissionPrompt;
        permission.on_dismiss_permission_prompt = &permissions.onDismissPermissionPrompt;
        permission.on_request_media_access_permission = &permissions.onRequestMediaAccessPermission;
    }
    return &client_obj;
}

fn getFindHandler(_: [*c]c.cef_client_t) callconv(.c) [*c]c.cef_find_handler_t {
    return &find_handler;
}

fn getFrameHandler(_: [*c]c.cef_client_t) callconv(.c) [*c]c.cef_frame_handler_t {
    return &frame_handler;
}

/// 최상위 문서가 스크롤했다 — iframe 의 제안 목록을 닫는다(W6m③).
fn onScrollOffsetChanged(_: [*c]c.cef_render_handler_t, browser: [*c]c.cef_browser_t, _: f64, _: f64) callconv(.c) void {
    defer object.releaseArg(browser);
    if (entryOf(browser)) |entry| @import("datalist.zig").onScrolled(entry.id);
}

/// 프레임이 렌더러와 끊겼다(떨어져 나감·뒤로 가기 캐시) — 그 iframe 의 제안 목록을 닫는다(W6m③).
fn onFrameDetached(_: [*c]c.cef_frame_handler_t, browser: [*c]c.cef_browser_t, frame: [*c]c.cef_frame_t) callconv(.c) void {
    defer object.releaseArg(browser);
    defer object.releaseArg(frame);
    blocking.frameDetached(browser, frame); // W9d③: 서비스 워커 길의 나열이 바뀐다(그 iframe 의 진행 중 이동도 끝났다 — 3 차 검증 MED-A3-1)
    if (frame == null) return;
    if (entryOf(browser)) |entry| @import("datalist.zig").closeFrame(entry.id, frame);
}

/// W10d: 페이지가 스스로(`window.close`) 또는 연 페이지가(`w.close()`) 닫으려 한다 — maru 가 닫는 것(`destroy_browser`·shutdown)은
/// `closing` 이다. 받는 중인 다운로드가 있으면 닫지 않고(닫으면 Chromium 이 서버 연결을 끊고 받던 파일을 지운다 — 판정 `dl-closed`)
/// maru 에 알린다(`page_close_kept`) — maru 가 그 탭을 닫고 브라우저는 주차해 끝까지 받는다(W10c). 실측(판정 `dl-selfclose`): 1 을
/// 돌려주면 브라우저가 남아 받기를 잇고, 그 뒤 about:blank 이동·`destroy_browser` 가 그대로 된다.
fn doClose(_: [*c]c.cef_life_span_handler_t, browser: [*c]c.cef_browser_t) callconv(.c) c_int {
    defer object.releaseArg(browser);
    const entry = entryOf(browser) orelse return 0;
    if (entry.closing or !@import("downloads.zig").hasSlotsFor(entry.id)) return 0;
    browsers.state.writer.send(.{ .page_close_kept = entry.id }) catch {};
    return 1;
}

fn getLifeSpan(_: [*c]c.cef_client_t) callconv(.c) [*c]c.cef_life_span_handler_t {
    return &life_span;
}
fn getKeyboard(_: [*c]c.cef_client_t) callconv(.c) [*c]c.cef_keyboard_handler_t {
    return keyboard;
}

fn getRender(_: [*c]c.cef_client_t) callconv(.c) [*c]c.cef_render_handler_t {
    return &render;
}
fn getDisplay(_: [*c]c.cef_client_t) callconv(.c) [*c]c.cef_display_handler_t {
    return &display;
}
fn getLoad(_: [*c]c.cef_client_t) callconv(.c) [*c]c.cef_load_handler_t {
    return &load;
}
fn getRequest(_: [*c]c.cef_client_t) callconv(.c) [*c]c.cef_request_handler_t {
    return &request;
}
fn getJsDialog(_: [*c]c.cef_client_t) callconv(.c) [*c]c.cef_jsdialog_handler_t {
    return &jsdialog;
}
fn getFileDialog(_: [*c]c.cef_client_t) callconv(.c) [*c]c.cef_dialog_handler_t {
    return &file_dialog;
}
fn getContextMenu(_: [*c]c.cef_client_t) callconv(.c) [*c]c.cef_context_menu_handler_t {
    return &context_menu;
}
fn getDownload(_: [*c]c.cef_client_t) callconv(.c) [*c]c.cef_download_handler_t {
    return @import("downloads.zig").get(); // W10a
}
fn getPermission(_: [*c]c.cef_client_t) callconv(.c) [*c]c.cef_permission_handler_t {
    return &permission;
}

fn entryOf(browser: [*c]c.cef_browser_t) ?*@import("registry.zig").Entry {
    if (browser == null) return null;
    return browsers.state.registry.byCefId(browser.*.get_identifier.?(browser));
}

/// 목록에 넣기 전(`create_browser_sync` 안)에 CEF 가 물으면 만드는 중인 크기로 답한다.
fn sizeOf(browser: [*c]c.cef_browser_t) protocol.message.ViewSize {
    if (entryOf(browser)) |entry| return entry.capture_size orelse entry.size; // 스크린샷을 찍는 동안은 키운 면
    // 만들어지는 팝업(W6f) — 그것을 연 브라우저의 기다리는 팝업 크기.
    if (new_tab.pendingSize(browser)) |size| return size;
    return browsers.state.creating_size orelse .{ .width = 1, .height = 1, .scale = 1 };
}

fn getViewRect(_: [*c]c.cef_render_handler_t, browser: [*c]c.cef_browser_t, rect: [*c]c.cef_rect_t) callconv(.c) void {
    defer object.releaseArg(browser);
    const size = sizeOf(browser);
    rect.* = .{ .x = 0, .y = 0, .width = @intCast(size.width), .height = @intCast(size.height) };
}

fn getScreenInfo(_: [*c]c.cef_render_handler_t, browser: [*c]c.cef_browser_t, info: [*c]c.cef_screen_info_t) callconv(.c) c_int {
    defer object.releaseArg(browser);
    info.*.device_scale_factor = sizeOf(browser).scale;
    return 1;
}

fn countPaint(browser: [*c]c.cef_browser_t) void {
    if (entryOf(browser)) |entry| entry.paints += 1;
}

fn onPaint(_: [*c]c.cef_render_handler_t, browser: [*c]c.cef_browser_t, kind: c.cef_paint_element_type_t, _: usize, _: [*c]const c.cef_rect_t, _: ?*const anyopaque, width: c_int, height: c_int) callconv(.c) void {
    defer object.releaseArg(browser);
    countPaint(browser);
    // D9 — GPU 경로가 아니라 CPU 버퍼로 그렸다. 이 브라우저는 그리지 않고 한 번 알린다(maru 가 그 pane 에 안내한다).
    if (kind != c.PET_VIEW) return;
    const entry = entryOf(browser) orelse return;
    if (width > 0 and height > 0) entry.notePaint(@intCast(width), @intCast(height));
    if (entry.gpu_unavailable_sent) return;
    entry.gpu_unavailable_sent = true;
    browsers.state.writer.send(.{ .failure = .{ .browser = entry.id, .code = .gpu_unavailable, .detail = "CEF painted through the CPU path" } }) catch {};
}

fn onAcceleratedPaint(_: [*c]c.cef_render_handler_t, browser: [*c]c.cef_browser_t, kind: c.cef_paint_element_type_t, _: usize, _: [*c]const c.cef_rect_t, info: [*c]const c.cef_accelerated_paint_info_t) callconv(.c) void {
    defer object.releaseArg(browser);
    countPaint(browser);
    // 본 화면(PET_VIEW)과 팝업 위젯(PET_POPUP — W6a)은 따로 그려져 링도 따로다. CEF surface 는 이 콜백 안에서만 유효하다(C3).
    if (info == null) return;
    const surface = info.*.shared_texture_io_surface orelse return;
    const entry = entryOf(browser) orelse return;
    switch (kind) {
        c.PET_VIEW => {
            const iosurface = @import("iosurface.zig");
            entry.notePaint(iosurface.width(@ptrCast(surface)), iosurface.height(@ptrCast(surface)));
            if (entry.capturing) return; // 스크린샷 때문에 키운 면 — 끝나면 다시 그린다(`capture.zig`)
            browsers.deliverFrame(entry, @ptrCast(surface));
        },
        c.PET_POPUP => browsers.deliverPopupFrame(entry, @ptrCast(surface)),
        else => {},
    }
}

/// 팝업 위젯(`<select>` 목록 등)이 열리거나 닫혔다(W6a). 열림은 바로 뒤의 `on_popup_size` 가 사각형과 함께 알린다(CEF 는 같은
/// 자리에서 둘을 잇달아 부른다 — 착수 전 실측). 닫힘은 여기서 알리고 팝업 링을 버린다.
/// CEF 는 한 번도 보이지 않은 팝업이 사라질 때도 `show = 0` 을 부른다(`CancelWidget` 은 보였는지 보지 않는다 — 적대 검증 2 차).
/// 열린 팝업이 없으면 알리지 않는다. 다른 팝업이 그 순간 보이고 있을 일은 드물어 그때는 그대로 「닫힘」으로 알린다 — 그러면
/// 그 팝업은 다시 열 때까지 보이지 않는다(`popup_open` 이 꺼져 그림도 버린다). CEF 154 는 렌더러가 죽거나 화면 배율이 바뀌어도 이것으로 팝업을 닫는다(W6a① 적대
/// 검증 4 차 실측 — 판정 `popup-renderer-gone`·`popup-rescale`, 렌더러 쪽은 순서를 보지 않는다).
fn onPopupShow(_: [*c]c.cef_render_handler_t, browser: [*c]c.cef_browser_t, show: c_int) callconv(.c) void {
    defer object.releaseArg(browser);
    const entry = entryOf(browser) orelse return;
    const was_open = entry.popup_open;
    entry.popup_open = show != 0;
    if (show != 0) return;
    browsers.dropPopup(entry);
    // 이미 닫혔으면(렌더러 사망 쪽이 먼저 닫았거나, 한 번도 보이지 않은 팝업의 `CancelWidget`) 다시 알리지 않는다(W6a① 적대 검증 6 차 —
    // CEF 154 는 렌더러가 죽을 때 이것을 먼저 불러 그쪽 순서는 실측되지 않았다).
    if (was_open) browsers.state.writer.send(.{ .popup_changed = .{ .browser = entry.id, .visible = false } }) catch {};
}

/// 팝업 위젯의 사각형(view DIP). CEF 154 구현에서는 열릴 때 한 번 온다(`InitAsPopup` 에서만 부름 — 헤더는 옮기거나 크기를 바꿀
/// 때도 부른다고 적는다, W6a① 적대 검증). 다시 와도 같은 첫 세대를 보낸다. 0 크기 팝업은 알리지 않는다.
fn onPopupSize(_: [*c]c.cef_render_handler_t, browser: [*c]c.cef_browser_t, rect: [*c]const c.cef_rect_t) callconv(.c) void {
    defer object.releaseArg(browser);
    const entry = entryOf(browser) orelse return;
    // 열림(`show(1)`) 없이 온 사각형은 알리지 않는다 — 알리면 닫힘은 `popup_open` 이 거짓이라 가지 않아 앱에 옛 사각형이 남는다
    // (W6a① 적대 검증 7 차 — CEF 154 는 `show(1)` 직후에 부르므로 닿지 않는 방어).
    if (!entry.popup_open) return;
    if (rect == null or rect.*.width <= 0 or rect.*.height <= 0) return;
    const bounds: protocol.message.Rect = .{ .x = rect.*.x, .y = rect.*.y, .width = @intCast(rect.*.width), .height = @intCast(rect.*.height) };
    // 앞 팝업은 이미 닫혀 링을 버렸다(CEF `InitAsPopup` 이 새 팝업의 알림보다 먼저 앞 것을 닫는다) — 이 팝업의 링은 이 세대부터다.
    browsers.state.writer.send(.{ .popup_changed = .{ .browser = entry.id, .visible = true, .bounds = bounds, .first_generation = entry.popup_generation } }) catch {};
}

fn onTitleChange(_: [*c]c.cef_display_handler_t, browser: [*c]c.cef_browser_t, title: [*c]const c.cef_string_t) callconv(.c) void {
    defer object.releaseArg(browser);
    const entry = entryOf(browser) orelse return;
    var buf: [protocol.wire.max_text_bytes]u8 = undefined;
    const text = library.readString(browsers.state.api, title, &buf);
    const now = nowMs();
    switch (entry.title.offer(text, now)) {
        .send => sendTitle(entry.id, text),
        .held => postTitleFlush(entry.title.flushAt().? -| now),
        .duplicate => {},
    }
}

fn sendTitle(id: protocol.message.BrowserId, text: []const u8) void {
    browsers.state.writer.send(.{ .title_changed = .{ .browser = id, .text = text } }) catch {};
}

/// 쥔 제목을 내보낼 task 를 하나만 올린다 — 브라우저가 몇이든 task 는 하나다.
fn postTitleFlush(delay_ms: u64) void {
    if (title_flush_posted) return;
    title_flush_posted = true;
    _ = browsers.state.api.post_delayed_task(c.TID_UI, &title_task, @intCast(@max(delay_ms, 1)));
}

fn flushTitles(_: [*c]c.cef_task_t) callconv(.c) void {
    title_flush_posted = false;
    const now = nowMs();
    var next: ?u64 = null;
    for (&browsers.state.registry.slots) |*slot| {
        if (slot.*) |*entry| {
            if (entry.title.flush(now)) |text| sendTitle(entry.id, text);
            if (entry.title.flushAt()) |at| next = @min(next orelse at, at);
        }
    }
    if (next) |at| postTitleFlush(at -| now);
}

pub fn nowMs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

/// 주 프레임 주소만 알린다(주소창). 상한을 넘거나 비었으면 보내지 않는다 — codec 이 거절한다.
fn onAddressChange(_: [*c]c.cef_display_handler_t, browser: [*c]c.cef_browser_t, frame: [*c]c.cef_frame_t, url: [*c]const c.cef_string_t) callconv(.c) void {
    defer object.releaseArg(browser);
    defer object.releaseArg(frame);
    if (frame == null or frame.*.is_main.?(frame) == 0) return;
    const entry = entryOf(browser) orelse return;
    // W9d①: 서비스 워커 요청을 붙일 출처 — 온 주소(UTF-16)에서, 길이와 무관하게(적대 리뷰 4 회차 C3: 32 KiB 를 넘는 주소는 아래에서 알리지 않아
    // 옛 출처가 남았다 — 그 출처의 서비스 워커 요청이 다른 사이트를 보이는 이 탭에 붙었다).
    network.mainFrameAddress(entry.id, url);
    blocking.addressChanged(browser, url); // W9d③: 맨 위 호스트(규칙의 사이트 묶기)·진행 중 주 프레임 이동의 끝
    @import("mocking.zig").addressChanged(browser, url); // W9d④: 가짜 규칙의 사이트 묶기
    var buf: [protocol.wire.max_url_bytes]u8 = undefined;
    const text = library.readString(browsers.state.api, url, &buf);
    if (text.len == 0 or text.len == buf.len) return; // 비었거나 잘렸다(잘린 주소는 다른 주소다 — maru 는 page_started 로 옛 주소임을 안다)
    browsers.state.writer.send(.{ .url_changed = .{ .browser = entry.id, .url = text } }) catch {};
}

/// `on_before_browse` — 주 프레임의 이동이 시작된다(리다이렉트마다도): maru 에 알리고(W9a 적대 리뷰 5 회차 — 확정 전 DevTools 호출을
/// 가른다) 그대로 둔다(0 — 막지 않는다).
/// W9d③: 주·하위 프레임 모두 — 진행 중 이동을 적고(서비스 워커 길·귀속), 사람의 누름(Q2 — 가짜만)을 묶고, 엄격 모드를 사이트에 묶는다(IO 의 처리기
/// 고르기보다 늘 먼저 — 실측 J-B15·D3(i)).
fn onBeforeBrowse(_: [*c]c.cef_request_handler_t, browser: [*c]c.cef_browser_t, frame: [*c]c.cef_frame_t, req: [*c]c.cef_request_t, user_gesture: c_int, is_redirect: c_int) callconv(.c) c_int {
    defer object.releaseArg(browser);
    defer object.releaseArg(frame);
    defer object.releaseArg(req);
    if (devtoolsLeaves(browser, frame, req)) return 1;
    blocking.beforeBrowse(browser, frame, req, is_redirect, user_gesture); // W9d④: 몸짓 — 사람의 링크·폼 이동(Q2)
    @import("emulation.zig").beforeBrowse(browser, frame, req); // W9e①: 사용자 탭의 흉내는 grant 사이트에서만(Q1 — 홉마다)
    if (frame == null or frame.*.is_main.?(frame) == 0) return 0;
    const id = (entryOf(browser) orelse return 0).id;
    browsers.state.writer.send(.{ .main_frame_navigating = id }) catch {};
    return 0;
}

/// DevTools 화면이 제 문서 밖으로 가려 한다 — 막는다(다리를 쥔 탭에 다른 문서를 두지 않는다).
fn devtoolsLeaves(browser: [*c]c.cef_browser_t, frame: [*c]c.cef_frame_t, req: [*c]c.cef_request_t) bool {
    const entry = entryOf(browser) orelse return false;
    if (!entry.devtools or frame == null or req == null or frame.*.is_main.?(frame) == 0) return false;
    const url = req.*.get_url.?(req);
    defer if (url != null) browsers.state.api.string_userfree_utf16_free(url);
    var buf: [256]u8 = undefined;
    return !@import("devtools_ui.zig").mayNavigate(library.readString(browsers.state.api, url, &buf));
}

/// `on_load_start` — 새 문서면 툴팁 기억을 비우고(W6b — 옛 페이지 툴팁이 남지 않게, 새 문서의 같은 글이 다시 오게) 대화상자
/// 쪽 처리로 넘긴다(그쪽이 인자 참조를 놓는다).
fn onLoadStart(handler: [*c]c.cef_load_handler_t, browser: [*c]c.cef_browser_t, frame: [*c]c.cef_frame_t, transition: c.cef_transition_type_t) callconv(.c) void {
    blocking.loadStart(browser, frame); // W9d③: 그 프레임의 진행 중 이동이 끝났다(인자는 아래 `dialogs` 가 푼다)
    @import("emulation.zig").loadStart(browser, frame, transition); // W9e①: 새 렌더러 — 죽은 동안 쌓은 흉내 바뀜을 낸다(E11)
    @import("tracing.zig").loadStart(browser, frame); // W9e②: 죽은 동안 쌓은 focus 흉내 끔
    @import("emulation.zig").framesChanged(); // W9e②: CPU 를 건 탭의 프로세스 나눔을 다시 본다(어느 탭의 어느 프레임이든)
    @import("tracing.zig").framesChanged(); // W9e② 결정 12: 기록 중인 탭의 프로세스 나눔을 모은다
    if (frame != null and frame.*.is_main.?(frame) != 0) {
        if (entryOf(browser)) |entry| {
            @import("capture.zig").committed(entry); // 그 전에 보낸 스크린샷의 답은 오지 않을 수 있다
            tooltip.reset(entry.id);
            @import("datalist.zig").reset(entry.id); // W6m①: 옛 문서의 제안 목록
            // W9c①: 앞 문서의 버린 수를 먼저 보내고 떠나는 출처를 기억한다(콘솔의 문서 경계 — maru 는 `page_started` 로 가른다).
            console.mainFrameStarted(entry, frame);
            // W9d① 적대 리뷰 5 회차 B1: 새 문서의 세대 — 이 뒤에 보내는 앞 문서 iframe 의 요청에 표시가 선다(`page_started` 보다 먼저).
            network.documentStarted(entry.id);
            // W10a: 새 문서 — 그 전의 누름은 이 문서의 사용자 동작이 아니다(maru 가 다운로드의 「사용자가 시작함」을 가른다).
            browsers.state.writer.send(.{ .page_started = entry.id }) catch {};
        }
    } else if (frame != null) {
        if (entryOf(browser)) |entry| {
            @import("datalist.zig").closeFrame(entry.id, frame); // W6m③: iframe 의 옛 문서의 목록
            console.subframeStarted(entry, frame); // W9c①: 이 문서가 떠날 때 그 iframe 출처도 기억한다
            network.subframeDocument(entry.id, frame); // W9d① 5 회차 B1: 이 iframe 은 지금 문서의 것
        }
    }
    dialogs.onLoadStart(handler, browser, frame, transition);
}

fn onLoadingStateChange(_: [*c]c.cef_load_handler_t, browser: [*c]c.cef_browser_t, loading: c_int, can_go_back: c_int, can_go_forward: c_int) callconv(.c) void {
    defer object.releaseArg(browser);
    const entry = entryOf(browser) orelse return;
    if (loading == 0) @import("network.zig").flushNow(); // W9d④: 주 프레임 문서의 끝(가짜 표시)이 불러오기 멈춤보다 먼저 maru 에
    browsers.state.writer.send(.{ .nav_state = .{
        .browser = entry.id,
        .can_go_back = can_go_back != 0,
        .can_go_forward = can_go_forward != 0,
        .loading = loading != 0,
    } }) catch {};
}

fn onLoadEnd(_: [*c]c.cef_load_handler_t, browser: [*c]c.cef_browser_t, frame: [*c]c.cef_frame_t, status: c_int) callconv(.c) void {
    defer object.releaseArg(browser);
    defer object.releaseArg(frame);
    if (frame == null or frame.*.is_main.?(frame) == 0) return;
    const entry = entryOf(browser) orelse return;
    @import("network.zig").flushNow(); // W9d④: 주 프레임 문서의 끝(가짜 표시 — navigate 결과의 `mocked`)이 `load_finished` 보다 먼저 maru 에
    browsers.state.writer.send(.{ .load_finished = .{ .browser = entry.id, .http_status = status } }) catch {};
}

fn onRenderProcessTerminated(_: [*c]c.cef_request_handler_t, browser: [*c]c.cef_browser_t, status: c.cef_termination_status_t, _: c_int, _: [*c]const c.cef_string_t) callconv(.c) void {
    defer object.releaseArg(browser);
    const entry = entryOf(browser) orelse return;
    @import("media_menu.zig").rendererGone(entry.cef_id); // W6h②: 미디어 메뉴의 진행(4 회차)
    @import("print.zig").forget(entry.id);
    @import("devtools.zig").rendererGone(entry.id); // W9-0b: 기다리던 호출은 `detached` 로(detach 가 오지 않을 수 있다)
    @import("net_body.zig").rendererGone(entry.id); // W9d②: 보낸 본문 호출은 답이 없다(J5) — `detached`
    @import("blocking.zig").rendererGone(entry.id, entry.cef_id); // W9d③ 9 차: 죽은 동안 보낸 Network 도메인 바꾸기를 새 렌더러에 다시
    @import("emulation.zig").rendererGone(entry.cef_id); // W9e①: 새 렌더러까지 흉내 명령을 쌓는다(죽은 탭의 metrics 는 sidecar 를 죽였다 — E11)
    @import("tracing.zig").rendererGone(entry.cef_id); // W9e②: focus 흉내 끔을 쌓는다(죽은 동안 35 s 무응답 — PHASE0_v3 F2)
    const reason: protocol.message.RendererGoneReason = switch (status) {
        c.TS_PROCESS_WAS_KILLED => .killed,
        c.TS_PROCESS_CRASHED => .crashed,
        c.TS_PROCESS_OOM => .out_of_memory,
        c.TS_LAUNCH_FAILED => .launch_failed,
        c.TS_INTEGRITY_FAILURE => .integrity_failure,
        else => .abnormal,
    };
    // CEF 154 는 렌더러가 죽으면 열린 팝업을 스스로 닫는다(판정 `popup-renderer-gone`). 그렇지 않은 버전이어도 죽은 페이지 위에
    // 옛 목록이 남지 않게 여기서도 닫는다 — 방어다. 판정에서는 CEF 의 `show(0)` 이 먼저 와 이 줄이 쓰이지 않는 것으로 보인다
    // (추론 — 이것이 없던 4 차에도 닫힘이 왔고, `show(0)` 쪽 가드를 뺀 변이도 닫힘 1 번이었다). 둘 다 `popup_open` 을 보고
    // 끄므로 코드상 닫힘 알림은 한 번이다(W6a① 적대 검증 5~7 차).
    if (entry.popup_open) {
        entry.popup_open = false;
        browsers.dropPopup(entry);
        browsers.state.writer.send(.{ .popup_changed = .{ .browser = entry.id, .visible = false } }) catch {};
    }
    // 쥔 우클릭 메뉴를 끝낸다 — 방어다. CEF 154 는 렌더러가 죽으면 스스로 메뉴를 거둔다(판정 `cm-renderer-gone` — 이 줄을 뺀 변이도
    // 통과했다). 거두지 않는 버전이어도 콜백이 쥔 채 남지 않게(거두기가 먼저 왔으면 쥔 것이 없어 아무 일도 없다).
    context_menus.finish(entry, .cancel);
    drag.reset(entry, false);
    @import("datalist.zig").reset(entry.id); // W6m①: 죽은 페이지의 제안 목록
    browsers.state.writer.send(.{ .renderer_gone = .{ .browser = entry.id, .reason = reason } }) catch {};
    dialogs.rendererGone(entry.id);
    permissions.rendererGone(entry.id);
}

fn onBeforePopup(
    _: [*c]c.cef_life_span_handler_t,
    browser: [*c]c.cef_browser_t,
    frame: [*c]c.cef_frame_t,
    popup_id: c_int,
    target_url: [*c]const c.cef_string_t,
    _: [*c]const c.cef_string_t,
    disposition: c.cef_window_open_disposition_t,
    user_gesture: c_int,
    _: [*c]const c.cef_popup_features_t,
    window_info: [*c]c.cef_window_info_t,
    _: [*c][*c]c.cef_client_t,
    _: [*c]c.cef_browser_settings_t,
    _: [*c][*c]c.cef_dictionary_value_t,
    _: [*c]c_int,
) callconv(.c) c_int {
    defer object.releaseArg(browser);
    defer object.releaseArg(frame);
    // maru 가 번호를 맡겼으면 창 없는 팝업 브라우저로 만들게 두고 그 번호로 이어 받는다(W6f — 0). 아니면 주소만 maru 에 보내고(W6e)
    // 취소한다(1) — 네이티브 창은 어느 쪽이든 만들지 않는다.
    return new_tab.beforePopup(browser, popup_id, target_url, disposition, user_gesture, window_info);
}

fn onBeforeClose(_: [*c]c.cef_life_span_handler_t, browser: [*c]c.cef_browser_t) callconv(.c) void {
    defer object.releaseArg(browser);
    if (browser == null) return;
    @import("mocking.zig").browserClosed(browser.*.get_identifier.?(browser)); // W9d④: 가짜 규칙·붙잡은 처리기
    @import("emulation.zig").browserClosed(browser.*.get_identifier.?(browser)); // W9e①: 흉내 표·관찰자(대신 허용한 위치는 `permissions` 가 되돌린다)
    @import("tracing.zig").browserClosed(browser.*.get_identifier.?(browser)); // W9e②: 그 탭의 trace 는 Chromium 이 함께 끝낸다(t4 K2)
    blocking.browserClosed(browser.*.get_identifier.?(browser)); // W9d③: 서비스 워커 길의 브라우저 목록·규칙·엄격
    browsers.onClosed(browser.*.get_identifier.?(browser));
}
