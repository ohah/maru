//! 입력 명령 수행(W4 — C5) — maru 가 라우팅을 마친 마우스·휠·키·IME·편집 명령을 CEF 호출로 옮긴다. CEF UI 스레드에서
//! 돈다(`dispatch.zig` 가 부른다).
//!
//! 닫히는 중이거나 없는 브라우저의 입력은 **조용히 버린다** — maru 는 파괴를 보낸 뒤에도 그 tick 의 입력을 보낼 수 있다
//! (정상 경합). 실패로 알리면 마우스 이동마다 실패가 쏟아진다.
//!
//! 페이지가 원하는 커서(`on_cursor_change`)와 IME 조합 사각형(`on_ime_composition_range_changed`)을 maru 로 보내는
//! 것도 여기다. 둘 다 브라우저마다 마지막 값을 기억해 같으면 다시 안 보낸다 — maru 도 브라우저마다 마지막 커서를 기억해야
//! 한다(포인터가 나갔다 다시 들어와도 같은 커서는 안 온다). 조합이 끝났다는 알림은 없다 — maru 는 자기가 조합을 보내는
//! 동안에만 사각형을 쓴다.

const std = @import("std");
const protocol = @import("web_sidecar_protocol");
const c = @import("cef.zig").c;
const object = @import("object.zig");
const library = @import("library.zig");
const browsers = @import("browsers.zig");
const registry_mod = @import("registry.zig");
const input_map = @import("input_map.zig");
const tooltip = @import("tooltip.zig");
const new_tab = @import("new_tab.zig");
const event_time = @import("event_time.zig");

const message = protocol.message;
const Message = message.Message;
const Modifiers = message.Modifiers;
const WebCursor = message.WebCursor;
const flags = input_map.flags;

// `input_map` 이 옮겨 적은 비트가 이 CEF 헤더의 값과 같다 — CEF 를 올려 바뀌면 빌드가 멈춘다.
comptime {
    const f = input_map.event_flag;
    std.debug.assert(f.caps_lock_on == c.EVENTFLAG_CAPS_LOCK_ON);
    std.debug.assert(f.shift_down == c.EVENTFLAG_SHIFT_DOWN);
    std.debug.assert(f.control_down == c.EVENTFLAG_CONTROL_DOWN);
    std.debug.assert(f.alt_down == c.EVENTFLAG_ALT_DOWN);
    std.debug.assert(f.left_mouse_button == c.EVENTFLAG_LEFT_MOUSE_BUTTON);
    std.debug.assert(f.middle_mouse_button == c.EVENTFLAG_MIDDLE_MOUSE_BUTTON);
    std.debug.assert(f.right_mouse_button == c.EVENTFLAG_RIGHT_MOUSE_BUTTON);
    std.debug.assert(f.command_down == c.EVENTFLAG_COMMAND_DOWN);
    std.debug.assert(f.is_repeat == c.EVENTFLAG_IS_REPEAT);
    std.debug.assert(f.precision_scrolling_delta == c.EVENTFLAG_PRECISION_SCROLLING_DELTA);
    std.debug.assert(f.is_key_pad == c.EVENTFLAG_IS_KEY_PAD);
    std.debug.assert(f.is_left == c.EVENTFLAG_IS_LEFT);
    std.debug.assert(f.is_right == c.EVENTFLAG_IS_RIGHT);
}

/// 입력 tag 면 수행하고 true.
pub fn handle(msg: Message) bool {
    switch (msg) {
        .mouse => |value| if (hostOf(value.browser)) |host| {
            defer object.release(host);
            // 누름은 사용자 활성화다(Chrome 과 같다) — 새 탭 한 장(W6e). 보내기 전에 준다(팝업은 그 뒤 렌더러에서 온다).
            if (value.kind == .down) new_tab.grant(value.browser);
            mouse(host, value);
            // 포인터가 떠났다 — CEF 도 빈 글을 부르지만, 바쁜 렌더러가 늦거나 빠뜨려도 maru 의 툴팁이 남지 않게(W6b).
            if (value.kind == .leave) tooltip.reset(value.browser);
        },
        .wheel => |value| if (hostOf(value.browser)) |host| {
            defer object.release(host);
            @import("datalist.zig").onScrolled(value.browser); // W6m③: 바깥 스크롤 상자도 iframe 목록의 원점을 낡게 한다
            var event = mouseEvent(value.point, value.modifiers);
            const at = event_time.Scope.begin();
            defer at.end();
            host.*.send_mouse_wheel_event.?(host, &event, value.delta_x, value.delta_y);
        },
        .key => |value| if (hostOf(value.browser)) |host| {
            defer object.release(host);
            var event = object.zeroed(c.cef_key_event_t);
            event.type = switch (value.kind) {
                .raw_down => c.KEYEVENT_RAWKEYDOWN,
                .down => c.KEYEVENT_KEYDOWN,
                .up => c.KEYEVENT_KEYUP,
                .char => c.KEYEVENT_CHAR,
            };
            // 키 누름도 활성화다 — Esc 는 아니다(Chrome 과 같다). W6e 새 탭 한 장.
            if (protocol.new_tab.grantsActivation(value.kind, value.windows_key_code, value.native_key_code)) new_tab.grant(value.browser);
            if (sendEditKey(host, value)) return true;
            event.modifiers = flags(value.modifiers);
            event.windows_key_code = value.windows_key_code;
            event.native_key_code = value.native_key_code;
            event.character = value.character;
            event.unmodified_character = value.unmodified_character;
            const at = event_time.Scope.begin();
            defer at.end();
            host.*.send_key_event.?(host, &event);
        },
        .ime_set_composition => |value| if (hostOf(value.browser)) |host| {
            defer object.release(host);
            var text = std.mem.zeroes(c.cef_string_t);
            library.setString(browsers.state.api, &text, value.text);
            defer browsers.state.api.string_utf16_clear(&text);
            // 조합 글 전체에 얇은 밑줄 하나 — 없으면 조합 중인 글이 확정된 글과 구별되지 않는다.
            var underline = object.zeroed(c.cef_composition_underline_t);
            underline.range = .{ .from = 0, .to = @intCast(text.length) };
            underline.color = 0xFF000000;
            underline.background_color = 0;
            const replacement = range(value.replacement);
            const selection = range(value.selection);
            host.*.ime_set_composition.?(host, &text, if (text.length > 0) 1 else 0, &underline, &replacement, &selection);
        },
        .ime_commit_text => |value| if (hostOf(value.browser)) |host| {
            defer object.release(host);
            var text = std.mem.zeroes(c.cef_string_t);
            library.setString(browsers.state.api, &text, value.text);
            defer browsers.state.api.string_utf16_clear(&text);
            const replacement = range(value.replacement);
            host.*.ime_commit_text.?(host, &text, &replacement, 0);
        },
        .ime_finish_composing => |value| if (hostOf(value.browser)) |host| {
            defer object.release(host);
            host.*.ime_finish_composing_text.?(host, @intFromBool(value.value));
        },
        .ime_cancel_composition => |browser| if (hostOf(browser)) |host| {
            defer object.release(host);
            host.*.ime_cancel_composition.?(host);
        },
        .capture_lost => |browser| if (hostOf(browser)) |host| {
            defer object.release(host);
            host.*.send_capture_lost_event.?(host);
        },
        .edit_command => |value| if (liveEntry(value.browser)) |entry| {
            const browser: [*c]c.cef_browser_t = @ptrCast(@alignCast(entry.handle));
            const frame = browser.*.get_focused_frame.?(browser) orelse browser.*.get_main_frame.?(browser);
            if (frame == null) return true;
            defer object.release(frame);
            switch (value.command) {
                .undo => frame.*.undo.?(frame),
                .redo => frame.*.redo.?(frame),
                .cut => frame.*.cut.?(frame),
                .copy => frame.*.copy.?(frame),
                .paste => frame.*.paste.?(frame),
                .paste_and_match_style => frame.*.paste_and_match_style.?(frame),
                .delete => frame.*.del.?(frame),
                .select_all => frame.*.select_all.?(frame),
            }
        },
        else => return false,
    }
    return true;
}

/// macOS 편집 키(⌃A·⌘←·⌘⌫ …)면 그 누름을 편집 명령과 함께 DevTools 로 넣고 true(`protocol.edit_keys`). 열린 `<select>` 목록의 키는 목록의
/// 것이라 그대로 둔다. 넣지 못했으면 false — CEF 키로 넣는다(페이지는 keydown 만 받는다). 같은 스레드의 같은 길이라 앞뒤 키와 차례가 바뀌지 않는다.
fn sendEditKey(host: [*c]c.cef_browser_host_t, value: message.Key) bool {
    var buf: [protocol.edit_keys.max_message_bytes]u8 = undefined;
    const json = protocol.edit_keys.dispatchMessage(&buf, edit_key_id, value) orelse return false;
    if (liveEntry(value.browser)) |entry| if (entry.popup_open) return false;
    return host.*.send_dev_tools_message.?(host, json.ptr, json.len) != 0;
}

/// 편집 키의 DevTools 메시지 번호 — 답은 아무도 기다리지 않는다. 다른 사용처의 번호 대역(아래로는 `shot_plan` 의 1 << 22 부터 1 << 20 개, 위로는 `devtools_frames.id_base` = 1 << 24 부터) 밖이라
/// 그들의 답으로 읽히지 않는다.
const edit_key_id: i32 = 1 << 23;

var keyboard: c.cef_keyboard_handler_t = undefined;

/// 안 쓴 키를 받는 처리기(client 가 처음 한 번 채운다).
pub fn keyboardHandler() *c.cef_keyboard_handler_t {
    keyboard = object.zeroed(c.cef_keyboard_handler_t);
    object.staticRefCounted(&keyboard.base);
    keyboard.on_key_event = &onKeyEvent;
    return &keyboard;
}

/// 렌더러와 페이지가 쓰지 않은 키 — ⌘P 는 그 탭을 인쇄하고(`print.zig`), ⌘←·⌘→ 는 maru 에 알린다(`history_key`). 늘 0: CEF 의 나머지 처리는 그대로 둔다(창 없는 브라우저라 없다).
fn onKeyEvent(_: [*c]c.cef_keyboard_handler_t, browser: [*c]c.cef_browser_t, event: [*c]const c.cef_key_event_t, _: c.cef_event_handle_t) callconv(.c) c_int {
    defer object.releaseArg(browser);
    if (browser == null or event == null or event.*.type != c.KEYEVENT_RAWKEYDOWN) return 0;
    const modifiers = input_map.modifiersOf(event.*.modifiers);
    if (protocol.print_rules.isPrintKey(modifiers, event.*.native_key_code, event.*.unmodified_character)) {
        const entry = browsers.state.registry.byCefId(browser.*.get_identifier.?(browser)) orelse return 0;
        if (entry.devtools) return 0;
        @import("print.zig").request(entry.id);
        return 0;
    }
    const direction = protocol.edit_keys.historyKey(modifiers, event.*.native_key_code, event.*.focus_on_editable_field != 0) orelse return 0;
    const entry = browsers.state.registry.byCefId(browser.*.get_identifier.?(browser)) orelse return 0;
    if (entry.devtools) return 0;
    browsers.state.writer.send(.{ .history_key = .{ .browser = entry.id, .value = direction == .forward } }) catch {};
    return 0;
}

fn mouse(host: [*c]c.cef_browser_host_t, value: message.Mouse) void {
    var event = mouseEvent(value.point, value.modifiers);
    const at = event_time.Scope.begin();
    defer at.end();
    switch (value.kind) {
        .move => host.*.send_mouse_move_event.?(host, &event, 0),
        .leave => host.*.send_mouse_move_event.?(host, &event, 1),
        .down, .up => {
            const button: c.cef_mouse_button_type_t = switch (value.button) {
                .left => c.MBT_LEFT,
                .middle => c.MBT_MIDDLE,
                .right => c.MBT_RIGHT,
            };
            host.*.send_mouse_click_event.?(host, &event, button, @intFromBool(value.kind == .up), value.click_count);
        },
    }
}

fn mouseEvent(point: message.Point, modifiers: Modifiers) c.cef_mouse_event_t {
    return .{ .x = point.x, .y = point.y, .modifiers = flags(modifiers) };
}

fn range(value: message.TextRange) c.cef_range_t {
    return .{ .from = value.start, .to = value.end };
}

fn liveEntry(browser: message.BrowserId) ?*registry_mod.Entry {
    const entry = browsers.state.registry.byId(browser) orelse return null;
    if (entry.closing or browsers.state.shutting_down) return null;
    return entry;
}

fn hostOf(browser: message.BrowserId) ?[*c]c.cef_browser_host_t {
    const entry = liveEntry(browser) orelse return null;
    const cef_browser: [*c]c.cef_browser_t = @ptrCast(@alignCast(entry.handle));
    const host = cef_browser.*.get_host.?(cef_browser);
    return if (host == null) null else host;
}

/// CEF 커서 종류 → maru 가 보일 수 있는 것. 나머지(대각선 크기 조절·패닝·확대 등)는 화살표.
pub fn cursorOf(kind: c.cef_cursor_type_t) WebCursor {
    return switch (kind) {
        c.CT_HAND => .hand,
        c.CT_IBEAM => .ibeam,
        c.CT_VERTICALTEXT => .vertical_ibeam,
        c.CT_CROSS, c.CT_CELL => .crosshair,
        c.CT_EASTRESIZE, c.CT_WESTRESIZE, c.CT_EASTWESTRESIZE, c.CT_COLUMNRESIZE => .resize_ew,
        c.CT_NORTHRESIZE, c.CT_SOUTHRESIZE, c.CT_NORTHSOUTHRESIZE, c.CT_ROWRESIZE => .resize_ns,
        c.CT_GRAB, c.CT_MOVE => .grab,
        c.CT_GRABBING => .grabbing,
        c.CT_NOTALLOWED, c.CT_NODROP, c.CT_DND_NONE => .not_allowed,
        c.CT_COPY, c.CT_DND_COPY => .copy,
        c.CT_ALIAS, c.CT_DND_LINK => .alias,
        c.CT_CONTEXTMENU => .context_menu,
        c.CT_WAIT => .wait,
        c.CT_PROGRESS => .progress,
        c.CT_HELP => .help,
        c.CT_NONE => .none,
        else => .arrow,
    };
}

pub fn onCursorChange(_: [*c]c.cef_display_handler_t, browser: [*c]c.cef_browser_t, _: c.cef_cursor_handle_t, kind: c.cef_cursor_type_t, _: [*c]const c.cef_cursor_info_t) callconv(.c) c_int {
    defer object.releaseArg(browser);
    if (browser == null) return 1;
    const entry = browsers.state.registry.byCefId(browser.*.get_identifier.?(browser)) orelse return 1;
    const cursor = cursorOf(kind);
    // 같은 커서는 다시 안 보낸다 — 마우스가 움직일 때마다 온다.
    if (entry.cursor == cursor) return 1;
    entry.cursor = cursor;
    browsers.state.writer.send(.{ .cursor_changed = .{ .browser = entry.id, .cursor = cursor } }) catch {};
    // 처리했다 — sidecar 는 창이 없으니 CEF 가 NSCursor 를 건드릴 이유가 없다.
    return 1;
}

pub fn onImeCompositionRangeChanged(_: [*c]c.cef_render_handler_t, browser: [*c]c.cef_browser_t, _: [*c]const c.cef_range_t, count: usize, bounds: [*c]const c.cef_rect_t) callconv(.c) void {
    defer object.releaseArg(browser);
    if (browser == null or count == 0 or bounds == null) return;
    const entry = browsers.state.registry.byCefId(browser.*.get_identifier.?(browser)) orelse return;
    const union_rect = input_map.unionOf(c.cef_rect_t, bounds[0..@min(count, input_map.max_bounds)]) orelse return;
    // 같은 사각형은 다시 안 보낸다 — 조합 중 페이지가 입력칸을 매 프레임 움직여도 바뀐 것만 간다(적대 검증).
    if (entry.ime_bounds) |last| if (std.meta.eql(last, union_rect)) return;
    entry.ime_bounds = union_rect;
    browsers.state.writer.send(.{ .ime_range = .{ .browser = entry.id, .bounds = union_rect } }) catch {};
}
