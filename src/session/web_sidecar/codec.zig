//! 웹 OSR sidecar 제어 채널의 frame 조립·해체(W1a). 방향 확인은 받는 쪽 `stream.zig` 가 한다.

const array_repeat = @import("array_repeat");

const std = @import("std");
const wire = @import("wire.zig");
const message_mod = @import("message.zig");
const fields = @import("fields.zig");
const net_fields = @import("net_fields.zig");
const emu_fields = @import("emu_fields.zig"); // W9e①: 기기 흉내
const trace_fields = @import("trace_fields.zig"); // W9e②: 성능 trace

const Cursor = wire.Cursor;
const ReadCursor = wire.ReadCursor;
const Error = wire.Error;
const magic = wire.magic;
const version = wire.version;
const prefix_len = wire.prefix_len;
const common_len = wire.common_len;
const max_frame_bytes = wire.max_frame_bytes;
const max_url_bytes = wire.max_url_bytes;
const max_text_bytes = wire.max_text_bytes;
const max_ime_text_bytes = wire.max_ime_text_bytes;
const Message = message_mod.Message;
const Tag = message_mod.Tag;
const ViewSize = message_mod.ViewSize;
const RendererGoneReason = message_mod.RendererGoneReason;
const NavActionKind = message_mod.NavActionKind;
const FailureCode = message_mod.FailureCode;
const max_view_extent = fields.max_view_extent;
const writeBrowser = fields.writeBrowser;
const readBrowser = fields.readBrowser;
const writeSize = fields.writeSize;
const readSize = fields.readSize;
const readBool = fields.readBool;
const readHello = fields.readHello;
const writeUrl = fields.writeUrl;
const readUrl = fields.readUrl;
const writeText = fields.writeText;
const readText = fields.readText;
const writeService = fields.writeService;
const readService = fields.readService;
const writeModifiers = fields.writeModifiers;
const readModifiers = fields.readModifiers;
const writeExtent = fields.writeExtent;
const readExtent = fields.readExtent;
const writePoint = fields.writePoint;
const readPoint = fields.readPoint;
const writeRange = fields.writeRange;
const readRange = fields.readRange;
const writeImeText = fields.writeImeText;
const readImeText = fields.readImeText;
const writeRect = fields.writeRect;
const readRect = fields.readRect;
const writeDialogText = fields.writeDialogText;
const readDialogText = fields.readDialogText;
const writePath = fields.writePath;
const readPath = fields.readPath;
const writeRequest = fields.writeRequest;
const readRequest = fields.readRequest;
const writeOrigin = fields.writeOrigin;
const readOrigin = fields.readOrigin;
const JsDialogKind = message_mod.JsDialogKind;
const FileDialogMode = message_mod.FileDialogMode;
const MouseKind = message_mod.MouseKind;
const MouseButton = message_mod.MouseButton;
const KeyKind = message_mod.KeyKind;
const EditCommandKind = message_mod.EditCommandKind;
const WebCursor = message_mod.WebCursor;

/// Caller-owned output 에 frame 을 만든다. 성공 반환값만큼만 pipe 에 써야 한다.
pub fn encode(message: Message, out: []u8) Error!usize {
    var cursor = Cursor.init(out);
    try cursor.skip(prefix_len);
    try cursor.writeBytes(&magic);
    try cursor.writeU16(version);
    try cursor.writeByte(@backingInt(message));

    switch (message) {
        .hello, .hello_ack => |value| {
            try cursor.writeU64(value.instance);
            try cursor.writeU64(value.nonce);
        },
        .create_browser => |value| {
            try writeBrowser(&cursor, value.browser);
            try writeSize(&cursor, value.size);
            try cursor.writeByte(@intFromBool(value.hidden));
            try writeUrl(&cursor, value.url);
        },
        .destroy_browser, .close_asking, .new_tab_credit, .print, .browser_created, .browser_closed, .page_started, .page_close_kept, .main_frame_navigating, .devtools_raise => |browser| try writeBrowser(&cursor, browser),
        .find_stop => |value| {
            try writeBrowser(&cursor, value.browser);
            try cursor.writeByte(@intFromBool(value.keep_selection));
        },
        .find => |value| try fields.writeFind(&cursor, value), // P0-2: 페이지 찾기
        .find_result => |value| try fields.writeFindResult(&cursor, value),
        .history_key => |value| {
            try writeBrowser(&cursor, value.browser);
            try cursor.writeByte(@intFromBool(value.value));
        },
        .print_ready => |value| {
            try writeBrowser(&cursor, value.browser);
            try cursor.writeU32(value.job);
        },
        .devtools_open => |value| {
            if (value.browser == value.target) return error.InvalidBrowserId;
            try writeBrowser(&cursor, value.browser);
            try writeBrowser(&cursor, value.target);
            try writeSize(&cursor, value.size);
        },
        .devtools_inspect => |value| {
            try writeBrowser(&cursor, value.browser);
            try writePoint(&cursor, value.point);
        },
        .devtools_dock => |value| {
            try writeBrowser(&cursor, value.browser);
            try cursor.writeByte(@intFromBool(value.docked));
            try writeRect(&cursor, value.page);
        },
        .devtools_frame => |value| {
            if (value.front == value.browser) return error.InvalidBrowserId;
            try writeBrowser(&cursor, value.front);
            try writeBrowser(&cursor, value.browser);
        },
        .site_permissions => |value| try fields.writeSitePermissions(&cursor, value), // 2026-11-18: 사이트 권한 창
        .site_permissions_list => |*value| try fields.writeSitePermissionsList(&cursor, value),
        .error_page => |value| try net_fields.writeErrorPage(&cursor, value), // W9d③: 오류 번호·막은 규칙
        .console_message => |value| try fields.writeConsoleMessage(&cursor, value),
        .net_watch => |value| try net_fields.writeWatch(&cursor, value),
        .net_begin => |value| try net_fields.writeBegin(&cursor, value),
        .net_redirect => |value| try net_fields.writeRedirect(&cursor, value),
        .net_response => |value| try net_fields.writeResponse(&cursor, value),
        .net_end => |value| try net_fields.writeEnd(&cursor, value),
        .net_dropped => |value| try net_fields.writeDropped(&cursor, value),
        .net_record => |value| try net_fields.writeRecord(&cursor, value),
        .net_body_data => |value| try net_fields.writeBodyData(&cursor, value),
        .net_body_end => |value| try net_fields.writeBodyEnd(&cursor, value),
        .net_record_state => |value| try net_fields.writeRecordState(&cursor, value),
        .net_block => |value| try net_fields.writeBlock(&cursor, value),
        .net_block_state => |value| try net_fields.writeBlockState(&cursor, value),
        .net_block_hits => |value| try net_fields.writeBlockHits(&cursor, value),
        .net_mock_rule => |value| try net_fields.writeMockRule(&cursor, value), // W9d④
        .net_mock_body => |value| try net_fields.writeMockBody(&cursor, value),
        .net_mock_commit => |value| try net_fields.writeMockCommit(&cursor, value),
        .net_mock_state => |value| try net_fields.writeMockState(&cursor, value),
        .net_mock_ack => |value| try net_fields.writeMockAck(&cursor, value),
        .net_mock_hits => |value| try net_fields.writeMockHits(&cursor, value),
        .emulation => |value| try emu_fields.writeEmulation(&cursor, value), // W9e①
        .emulation_state => |value| try emu_fields.writeState(&cursor, value),
        .trace => |value| try trace_fields.writeTrace(&cursor, value), // W9e②
        .trace_state => |value| try trace_fields.writeState(&cursor, value),
        .trace_data => |value| try trace_fields.writeData(&cursor, value),
        .trace_frames => |value| try trace_fields.writeFrames(&cursor, value),
        .resize => |value| {
            try writeBrowser(&cursor, value.browser);
            try writeSize(&cursor, value.size);
        },
        .set_hidden, .set_focus => |value| {
            try writeBrowser(&cursor, value.browser);
            try cursor.writeByte(@intFromBool(value.value));
        },
        .navigate => |value| {
            try writeBrowser(&cursor, value.browser);
            try writeUrl(&cursor, value.url);
            try cursor.writeByte(@intFromBool(value.user)); // 사람의 이동(옛 D2 — 지금은 사람의 탭 사용만)
        },
        .shutdown => {},
        .frame_channel => |value| {
            try writeService(&cursor, value.service);
            try cursor.writeBytes(&value.token);
        },
        .nav_action => |value| {
            try writeBrowser(&cursor, value.browser);
            try cursor.writeByte(@backingInt(value.action));
            try cursor.writeByte(@intFromBool(value.user)); // 사람의 이동(옛 D2 — 지금은 사람의 탭 사용만)
        },
        .mouse => |value| {
            if (!fields.validClickCount(value)) return error.InvalidClickCount;
            try writeBrowser(&cursor, value.browser);
            try cursor.writeByte(@backingInt(value.kind));
            try cursor.writeByte(@backingInt(value.button));
            try writePoint(&cursor, value.point);
            try writeModifiers(&cursor, value.modifiers);
            try cursor.writeByte(value.click_count);
        },
        .wheel => |value| {
            try writeBrowser(&cursor, value.browser);
            try writePoint(&cursor, value.point);
            try writeExtent(&cursor, value.delta_x);
            try writeExtent(&cursor, value.delta_y);
            try writeModifiers(&cursor, value.modifiers);
        },
        .key => |value| {
            try writeBrowser(&cursor, value.browser);
            try cursor.writeByte(@backingInt(value.kind));
            try writeModifiers(&cursor, value.modifiers);
            try cursor.writeByte(value.windows_key_code);
            try cursor.writeByte(value.native_key_code);
            try cursor.writeU16(value.character);
            try cursor.writeU16(value.unmodified_character);
        },
        .ime_set_composition => |value| {
            try writeBrowser(&cursor, value.browser);
            try writeRange(&cursor, value.selection, .selection);
            try writeRange(&cursor, value.replacement, .replacement);
            try writeImeText(&cursor, value.text);
        },
        .ime_commit_text => |value| {
            try writeBrowser(&cursor, value.browser);
            try writeRange(&cursor, value.replacement, .replacement);
            try writeImeText(&cursor, value.text);
        },
        .ime_finish_composing => |value| {
            try writeBrowser(&cursor, value.browser);
            try cursor.writeByte(@intFromBool(value.value));
        },
        .ime_cancel_composition, .capture_lost => |browser| try writeBrowser(&cursor, browser),
        .edit_command => |value| {
            try writeBrowser(&cursor, value.browser);
            try cursor.writeByte(@backingInt(value.command));
        },
        .cursor_changed => |value| {
            try writeBrowser(&cursor, value.browser);
            try cursor.writeByte(@backingInt(value.cursor));
        },
        .ime_range => |value| {
            try writeBrowser(&cursor, value.browser);
            try writeRect(&cursor, value.bounds);
        },
        .tooltip_changed => |value| {
            try writeBrowser(&cursor, value.browser);
            try writeDialogText(&cursor, value.text);
        },
        .popup_changed => |value| {
            if (!popupConsistent(value)) return error.InvalidPopup;
            try writeBrowser(&cursor, value.browser);
            try cursor.writeByte(@intFromBool(value.visible));
            try writeRect(&cursor, value.bounds);
            try cursor.writeU32(value.first_generation);
        },
        .dialog_reply => |value| {
            try writeRequest(&cursor, value.browser, value.request);
            try cursor.writeByte(@intFromBool(value.accept));
            try cursor.writeByte(@intFromBool(value.suppress));
            // W9e② v20c N3 — 세 답의 `user` 는 출시 전 wire 26 안에서 넓혔다(`wire.version` 주석: 26 은 W9e② 안에서 확정, 개발 빌드끼리 섞지 않는다).
            try cursor.writeByte(@intFromBool(value.user));
            try writeDialogText(&cursor, value.text);
        },
        .file_dialog_path => |value| {
            try writeRequest(&cursor, value.browser, value.request);
            try writePath(&cursor, value.path);
        },
        .file_dialog_reply => |value| {
            try writeRequest(&cursor, value.browser, value.request);
            try cursor.writeByte(@intFromBool(value.accept));
            try cursor.writeByte(@intFromBool(value.user));
        },
        .js_dialog => |value| {
            try writeRequest(&cursor, value.browser, value.request);
            try cursor.writeByte(@backingInt(value.kind));
            try cursor.writeByte(@intFromBool(value.offer_suppress));
            try writeOrigin(&cursor, value.origin);
            try writeDialogText(&cursor, value.message);
            try writeDialogText(&cursor, value.default_text);
        },
        .file_dialog => |value| {
            try writeRequest(&cursor, value.browser, value.request);
            try cursor.writeByte(@backingInt(value.mode));
            try writeDialogText(&cursor, value.title);
            try writeDialogText(&cursor, value.default_path);
            try writeDialogText(&cursor, value.accept);
        },
        .dialog_closed => |value| try writeRequest(&cursor, value.browser, value.request),
        .permission_request => |value| {
            try writeRequest(&cursor, value.browser, value.request);
            try fields.checkPermissions(value.kinds, value.media, value.remembered);
            try cursor.writeU32(value.kinds);
            try cursor.writeByte(value.media);
            try cursor.writeByte(@intFromBool(value.remembered));
            try writeOrigin(&cursor, value.origin);
        },
        .permission_reply => |value| {
            try writeRequest(&cursor, value.browser, value.request);
            try cursor.writeByte(@backingInt(value.result));
            try cursor.writeByte(@intFromBool(value.user));
        },
        .web_notification => |value| {
            try writeBrowser(&cursor, value.browser);
            try cursor.writeU32(value.notification);
            if (value.origin.len == 0) return error.InvalidNotification;
            try writeOrigin(&cursor, value.origin);
            try writeDialogText(&cursor, value.title);
            try writeDialogText(&cursor, value.body);
        },
        .web_notification_click => |value| {
            try writeBrowser(&cursor, value.browser);
            if (value.notification == 0) return error.InvalidNotification;
            try cursor.writeU32(value.notification);
        },
        .datalist_show => |value| {
            try writeBrowser(&cursor, value.browser);
            if (value.list == 0) return error.InvalidDatalist;
            try cursor.writeU32(value.list);
            try writeRect(&cursor, value.field);
            try fields.checkDatalistItems(value.count, value.items);
            try cursor.writeU16(value.count);
            try cursor.writeU32(@intCast(value.items.len));
            try cursor.writeBytes(value.items);
        },
        .datalist_hide => |value| {
            try writeBrowser(&cursor, value.browser);
            try cursor.writeU32(value.list);
        },
        .datalist_pick => |value| {
            try writeBrowser(&cursor, value.browser);
            if (value.list == 0 or value.index >= message_mod.max_datalist_items) return error.InvalidDatalist;
            try cursor.writeU32(value.list);
            try cursor.writeU16(value.index);
        },
        .download_begin => |value| {
            try fields.checkDownloadBegin(value);
            try writeBrowser(&cursor, value.browser);
            try cursor.writeU32(value.download);
            try writeDownloadText(&cursor, value.url);
            try writeDownloadText(&cursor, value.name);
            try writeDownloadText(&cursor, value.mime);
            try cursor.writeU64(@bitCast(value.total));
        },
        .download_update => |value| {
            try fields.checkDownloadUpdate(value);
            try writeBrowser(&cursor, value.browser);
            try cursor.writeU32(value.download);
            try cursor.writeByte(@backingInt(value.state));
            try cursor.writeU64(@bitCast(value.received));
            try cursor.writeU64(@bitCast(value.total));
            try cursor.writeU16(value.reason);
        },
        .download_decide => |value| {
            try fields.checkDownloadDecide(value);
            try writeBrowser(&cursor, value.browser);
            try cursor.writeU32(value.download);
            try writeDownloadText(&cursor, value.path);
        },
        .download_control => |value| {
            try writeBrowser(&cursor, value.browser);
            if (value.download == 0) return error.InvalidDownload;
            try cursor.writeU32(value.download);
            try cursor.writeByte(@backingInt(value.action));
        },
        .context_menu => |value| {
            try fields.checkContextMenu(value.menu, value.flags, value.selection);
            try writeBrowser(&cursor, value.browser);
            try cursor.writeU32(value.menu);
            try writePoint(&cursor, value.point);
            try cursor.writeU32(@bitCast(value.flags));
            try writeDialogText(&cursor, value.selection);
        },
        .context_menu_closed => |value| {
            if (value.menu == 0) return error.InvalidContextMenu;
            try writeBrowser(&cursor, value.browser);
            try cursor.writeU32(value.menu);
        },
        .context_menu_command => |value| {
            if (value.menu == 0) return error.InvalidContextMenu;
            try writeBrowser(&cursor, value.browser);
            try cursor.writeU32(value.menu);
            try cursor.writeByte(@backingInt(value.command));
        },
        .drag_data => |value| {
            try writeBrowser(&cursor, value.browser);
            try fields.writeDragData(&cursor, value.kind, value.bytes);
        },
        .drag_target => |value| {
            try fields.checkDragTarget(value);
            try writeBrowser(&cursor, value.browser);
            try cursor.writeByte(@backingInt(value.kind));
            try writePoint(&cursor, value.point);
            try writeModifiers(&cursor, value.modifiers);
            try cursor.writeU32(value.allowed);
            try cursor.writeU32(value.source);
        },
        .drag_source_end => |value| {
            try fields.checkDragSourceEnd(value);
            try writeBrowser(&cursor, value.browser);
            try cursor.writeU32(value.drag);
            try writePoint(&cursor, value.point);
            try cursor.writeU32(value.operation);
        },
        .drag_out_data => |value| try fields.writeDragOutData(&cursor, value),
        .drag_out => |value| {
            try fields.checkDragOut(value);
            try writeBrowser(&cursor, value.browser);
            try cursor.writeU32(value.drag);
            try cursor.writeU32(value.allowed);
            try writePoint(&cursor, value.point);
            try writePoint(&cursor, value.hotspot);
            try cursor.writeU32(value.image_width);
            try cursor.writeU32(value.image_height);
            try cursor.writeU32(value.file_size);
        },
        .popup_reserve => |value| try writeBrowser(&cursor, value.browser),
        .popup_created => |value| {
            if (value.opener == value.browser or value.placement == .new_window) return error.InvalidPopupAdopt;
            try writeBrowser(&cursor, value.opener);
            try writeBrowser(&cursor, value.browser);
            try cursor.writeByte(@backingInt(value.placement));
            try writeUrl(&cursor, value.url);
        },
        .devtools_call => |value| {
            try fields.checkDevtoolsCall(value);
            try writeBrowser(&cursor, value.browser);
            try cursor.writeU32(value.call);
            try cursor.writeByte(@intCast(value.method.len));
            try cursor.writeBytes(value.method);
            try cursor.writeU32(value.params_size);
            try cursor.writeByte(@intCast(value.frame.len)); // wire 30
            try cursor.writeBytes(value.frame);
        },
        .devtools_call_data, .devtools_result_data => |value| try fields.writeDevtoolsData(&cursor, value),
        .devtools_result => |value| {
            try fields.checkDevtoolsResult(value);
            try writeBrowser(&cursor, value.browser);
            try cursor.writeU32(value.call);
            try cursor.writeByte(@backingInt(value.status));
            try cursor.writeU32(value.size);
        },
        .drag_file_request => |value| {
            if (value.drag == 0) return error.InvalidDrag;
            try writeBrowser(&cursor, value.browser);
            try cursor.writeU32(value.drag);
        },
        .drag_file_ready => |value| {
            try fields.checkDragFileReady(value);
            try writeBrowser(&cursor, value.browser);
            try cursor.writeU32(value.drag);
            try cursor.writeU32(value.size);
            try cursor.writeByte(@intFromBool(value.ok));
        },
        .drag_operation => |value| {
            try fields.checkDragOperation(value.operation);
            try writeBrowser(&cursor, value.browser);
            try cursor.writeU32(value.operation);
        },
        .geolocation => |value| {
            try writeRequest(&cursor, value.browser, value.request);
            try fields.checkGeolocation(value);
            try cursor.writeByte(@intFromBool(value.available));
            try fields.writeF64(&cursor, value.latitude);
            try fields.writeF64(&cursor, value.longitude);
            try fields.writeF64(&cursor, value.accuracy);
        },
        .url_changed => |value| {
            try writeBrowser(&cursor, value.browser);
            try writeUrl(&cursor, value.url);
        },
        .open_tab => |value| {
            try writeBrowser(&cursor, value.browser);
            try cursor.writeByte(@backingInt(value.placement));
            try writeUrl(&cursor, value.url);
        },
        .nav_state => |value| {
            try writeBrowser(&cursor, value.browser);
            try cursor.writeByte(@intFromBool(value.can_go_back));
            try cursor.writeByte(@intFromBool(value.can_go_forward));
            try cursor.writeByte(@intFromBool(value.loading));
        },
        .title_changed => |value| {
            try writeBrowser(&cursor, value.browser);
            try writeText(&cursor, value.text);
        },
        .load_finished => |value| {
            try writeBrowser(&cursor, value.browser);
            try cursor.writeU32(@bitCast(value.http_status));
        },
        .renderer_gone => |value| {
            try writeBrowser(&cursor, value.browser);
            try cursor.writeByte(@backingInt(value.reason));
        },
        .failure => |value| {
            // 브라우저에 묶이지 않은 실패는 0 을 싣는다 — 여기만 0 을 허용한다.
            try cursor.writeU64(value.browser);
            try cursor.writeByte(@backingInt(value.code));
            try writeText(&cursor, value.detail);
        },
    }

    const frame_len = cursor.pos;
    if (frame_len > max_frame_bytes) return error.FrameTooLarge;
    std.mem.writeInt(u32, out[0..prefix_len], @intCast(frame_len - prefix_len), .big);
    return frame_len;
}

/// 완성된 frame 하나를 decode 한다. 반환 slice 는 입력 frame 을 빌리며 별도 allocation 이 없다.
/// 방향은 보지 않는다 — 받는 쪽은 `StreamingDecoder` 로 방향까지 확인한다.
pub fn decodeExact(frame: []const u8) Error!Message {
    if (frame.len < prefix_len) return error.IncompleteFrame;
    const payload_len = std.mem.readInt(u32, frame[0..prefix_len], .big);
    const total_len = std.math.add(usize, prefix_len, payload_len) catch return error.FrameTooLarge;
    if (total_len > max_frame_bytes) return error.FrameTooLarge;
    if (frame.len < total_len) return error.IncompleteFrame;
    if (frame.len != total_len) return error.TrailingBytes;

    var cursor = ReadCursor.init(frame[prefix_len..]);
    if (!std.mem.eql(u8, try cursor.readBytes(magic.len), &magic)) return error.InvalidMagic;
    if (try cursor.readU16() != version) return error.UnsupportedVersion;
    const tag = std.enums.fromInt(Tag, try cursor.readByte()) orelse return error.UnknownTag;

    const message: Message = switch (tag) {
        .hello => .{ .hello = try readHello(&cursor) },
        .hello_ack => .{ .hello_ack = try readHello(&cursor) },
        .create_browser => .{ .create_browser = .{
            .browser = try readBrowser(&cursor),
            .size = try readSize(&cursor),
            .hidden = try readBool(&cursor),
            .url = try readUrl(&cursor),
        } },
        .destroy_browser => .{ .destroy_browser = try readBrowser(&cursor) },
        .close_asking => .{ .close_asking = try readBrowser(&cursor) },
        .new_tab_credit => .{ .new_tab_credit = try readBrowser(&cursor) },
        .find => .{ .find = try fields.readFind(&cursor) }, // P0-2
        .find_stop => .{ .find_stop = .{ .browser = try readBrowser(&cursor), .keep_selection = try readBool(&cursor) } },
        .find_result => .{ .find_result = try fields.readFindResult(&cursor) },
        .history_key => .{ .history_key = .{ .browser = try readBrowser(&cursor), .value = try readBool(&cursor) } },
        .print => .{ .print = try readBrowser(&cursor) },
        .devtools_open => blk: {
            const value: message_mod.DevtoolsOpen = .{ .browser = try readBrowser(&cursor), .target = try readBrowser(&cursor), .size = try readSize(&cursor) };
            if (value.browser == value.target) return error.InvalidBrowserId;
            break :blk .{ .devtools_open = value };
        },
        .devtools_inspect => .{ .devtools_inspect = .{ .browser = try readBrowser(&cursor), .point = try readPoint(&cursor) } },
        .devtools_dock => .{ .devtools_dock = .{ .browser = try readBrowser(&cursor), .docked = try readBool(&cursor), .page = try readRect(&cursor) } },
        .devtools_frame => blk: {
            const value: message_mod.DevtoolsFrame = .{ .front = try readBrowser(&cursor), .browser = try readBrowser(&cursor) };
            if (value.front == value.browser) return error.InvalidBrowserId;
            break :blk .{ .devtools_frame = value };
        },
        .devtools_raise => .{ .devtools_raise = try readBrowser(&cursor) },
        .print_ready => .{ .print_ready = .{ .browser = try readBrowser(&cursor), .job = try cursor.readU32() } },
        .site_permissions => .{ .site_permissions = try fields.readSitePermissions(&cursor) },
        .site_permissions_list => .{ .site_permissions_list = try fields.readSitePermissionsList(&cursor) },
        .browser_created => .{ .browser_created = try readBrowser(&cursor) },
        .browser_closed => .{ .browser_closed = try readBrowser(&cursor) },
        .page_started => .{ .page_started = try readBrowser(&cursor) },
        .page_close_kept => .{ .page_close_kept = try readBrowser(&cursor) },
        .main_frame_navigating => .{ .main_frame_navigating = try readBrowser(&cursor) },
        .error_page => .{ .error_page = try net_fields.readErrorPage(&cursor) },
        .console_message => .{ .console_message = try fields.readConsoleMessage(&cursor) },
        .net_watch => .{ .net_watch = try net_fields.readWatch(&cursor) },
        .net_begin => .{ .net_begin = try net_fields.readBegin(&cursor) },
        .net_redirect => .{ .net_redirect = try net_fields.readRedirect(&cursor) },
        .net_response => .{ .net_response = try net_fields.readResponse(&cursor) },
        .net_end => .{ .net_end = try net_fields.readEnd(&cursor) },
        .net_dropped => .{ .net_dropped = try net_fields.readDropped(&cursor) },
        .net_record => .{ .net_record = try net_fields.readRecord(&cursor) },
        .net_body_data => .{ .net_body_data = try net_fields.readBodyData(&cursor) },
        .net_body_end => .{ .net_body_end = try net_fields.readBodyEnd(&cursor) },
        .net_record_state => .{ .net_record_state = try net_fields.readRecordState(&cursor) },
        .net_block => .{ .net_block = try net_fields.readBlock(&cursor) },
        .net_block_state => .{ .net_block_state = try net_fields.readBlockState(&cursor) },
        .net_block_hits => .{ .net_block_hits = try net_fields.readBlockHits(&cursor) },
        .net_mock_rule => .{ .net_mock_rule = try net_fields.readMockRule(&cursor) }, // W9d④
        .net_mock_body => .{ .net_mock_body = try net_fields.readMockBody(&cursor) },
        .net_mock_commit => .{ .net_mock_commit = try net_fields.readMockCommit(&cursor) },
        .net_mock_state => .{ .net_mock_state = try net_fields.readMockState(&cursor) },
        .net_mock_ack => .{ .net_mock_ack = try net_fields.readMockAck(&cursor) },
        .net_mock_hits => .{ .net_mock_hits = try net_fields.readMockHits(&cursor) },
        .emulation => .{ .emulation = try emu_fields.readEmulation(&cursor) }, // W9e①
        .emulation_state => .{ .emulation_state = try emu_fields.readState(&cursor) },
        .trace => .{ .trace = try trace_fields.readTrace(&cursor) }, // W9e②
        .trace_state => .{ .trace_state = try trace_fields.readState(&cursor) },
        .trace_data => .{ .trace_data = try trace_fields.readData(&cursor) },
        .trace_frames => .{ .trace_frames = try trace_fields.readFrames(&cursor) },
        .resize => .{ .resize = .{ .browser = try readBrowser(&cursor), .size = try readSize(&cursor) } },
        .set_hidden => .{ .set_hidden = .{ .browser = try readBrowser(&cursor), .value = try readBool(&cursor) } },
        .set_focus => .{ .set_focus = .{ .browser = try readBrowser(&cursor), .value = try readBool(&cursor) } },
        .navigate => .{ .navigate = .{ .browser = try readBrowser(&cursor), .url = try readUrl(&cursor), .user = try readBool(&cursor) } },
        .shutdown => .shutdown,
        .frame_channel => blk: {
            const service = try readService(&cursor);
            var token: [16]u8 = undefined;
            @memcpy(&token, try cursor.readBytes(16));
            break :blk .{ .frame_channel = .{ .service = service, .token = token } };
        },
        .nav_action => .{
            .nav_action = .{
                .browser = try readBrowser(&cursor),
                .action = std.enums.fromInt(NavActionKind, try cursor.readByte()) orelse return error.UnknownNavAction,
                .user = try readBool(&cursor), // 사람의 이동(옛 D2 — 지금은 사람의 탭 사용만)
            },
        },
        .mouse => blk: {
            const mouse: message_mod.Mouse = .{
                .browser = try readBrowser(&cursor),
                .kind = std.enums.fromInt(MouseKind, try cursor.readByte()) orelse return error.UnknownMouseKind,
                .button = std.enums.fromInt(MouseButton, try cursor.readByte()) orelse return error.UnknownMouseButton,
                .point = try readPoint(&cursor),
                .modifiers = try readModifiers(&cursor),
                .click_count = try cursor.readByte(),
            };
            if (!fields.validClickCount(mouse)) return error.InvalidClickCount;
            break :blk .{ .mouse = mouse };
        },
        .wheel => .{ .wheel = .{
            .browser = try readBrowser(&cursor),
            .point = try readPoint(&cursor),
            .delta_x = try readExtent(&cursor),
            .delta_y = try readExtent(&cursor),
            .modifiers = try readModifiers(&cursor),
        } },
        .key => .{ .key = .{
            .browser = try readBrowser(&cursor),
            .kind = std.enums.fromInt(KeyKind, try cursor.readByte()) orelse return error.UnknownKeyKind,
            .modifiers = try readModifiers(&cursor),
            .windows_key_code = try cursor.readByte(),
            .native_key_code = try cursor.readByte(),
            .character = try cursor.readU16(),
            .unmodified_character = try cursor.readU16(),
        } },
        .ime_set_composition => .{ .ime_set_composition = .{
            .browser = try readBrowser(&cursor),
            .selection = try readRange(&cursor, .selection),
            .replacement = try readRange(&cursor, .replacement),
            .text = try readImeText(&cursor),
        } },
        .ime_commit_text => .{ .ime_commit_text = .{
            .browser = try readBrowser(&cursor),
            .replacement = try readRange(&cursor, .replacement),
            .text = try readImeText(&cursor),
        } },
        .ime_finish_composing => .{ .ime_finish_composing = .{ .browser = try readBrowser(&cursor), .value = try readBool(&cursor) } },
        .ime_cancel_composition => .{ .ime_cancel_composition = try readBrowser(&cursor) },
        .capture_lost => .{ .capture_lost = try readBrowser(&cursor) },
        .edit_command => .{ .edit_command = .{
            .browser = try readBrowser(&cursor),
            .command = std.enums.fromInt(EditCommandKind, try cursor.readByte()) orelse return error.UnknownEditCommand,
        } },
        .cursor_changed => .{ .cursor_changed = .{
            .browser = try readBrowser(&cursor),
            .cursor = std.enums.fromInt(WebCursor, try cursor.readByte()) orelse return error.UnknownCursor,
        } },
        .ime_range => .{ .ime_range = .{ .browser = try readBrowser(&cursor), .bounds = try readRect(&cursor) } },
        .tooltip_changed => .{ .tooltip_changed = .{ .browser = try readBrowser(&cursor), .text = try readDialogText(&cursor) } },
        .popup_changed => blk: {
            const value: message_mod.PopupChanged = .{ .browser = try readBrowser(&cursor), .visible = try readBool(&cursor), .bounds = try readRect(&cursor), .first_generation = try cursor.readU32() };
            if (!popupConsistent(value)) return error.InvalidPopup;
            break :blk .{ .popup_changed = value };
        },
        .dialog_reply => blk: {
            const request = try readRequest(&cursor);
            break :blk .{ .dialog_reply = .{
                .browser = request.browser,
                .request = request.request,
                .accept = try readBool(&cursor),
                .suppress = try readBool(&cursor),
                .user = try readBool(&cursor),
                .text = try readDialogText(&cursor),
            } };
        },
        .file_dialog_path => blk: {
            const request = try readRequest(&cursor);
            break :blk .{ .file_dialog_path = .{ .browser = request.browser, .request = request.request, .path = try readPath(&cursor) } };
        },
        .file_dialog_reply => blk: {
            const request = try readRequest(&cursor);
            break :blk .{ .file_dialog_reply = .{ .browser = request.browser, .request = request.request, .accept = try readBool(&cursor), .user = try readBool(&cursor) } };
        },
        .js_dialog => blk: {
            const request = try readRequest(&cursor);
            break :blk .{ .js_dialog = .{
                .browser = request.browser,
                .request = request.request,
                .kind = std.enums.fromInt(JsDialogKind, try cursor.readByte()) orelse return error.UnknownDialogKind,
                .offer_suppress = try readBool(&cursor),
                .origin = try readOrigin(&cursor),
                .message = try readDialogText(&cursor),
                .default_text = try readDialogText(&cursor),
            } };
        },
        .file_dialog => blk: {
            const request = try readRequest(&cursor);
            break :blk .{ .file_dialog = .{
                .browser = request.browser,
                .request = request.request,
                .mode = std.enums.fromInt(FileDialogMode, try cursor.readByte()) orelse return error.UnknownFileDialogMode,
                .title = try readDialogText(&cursor),
                .default_path = try readDialogText(&cursor),
                .accept = try readDialogText(&cursor),
            } };
        },
        .dialog_closed => .{ .dialog_closed = try readRequest(&cursor) },
        .permission_request => blk: {
            const request = try readRequest(&cursor);
            const kinds = try cursor.readU32();
            const media = try cursor.readByte();
            const remembered = try readBool(&cursor);
            try fields.checkPermissions(kinds, media, remembered);
            break :blk .{ .permission_request = .{
                .browser = request.browser,
                .request = request.request,
                .kinds = kinds,
                .media = media,
                .remembered = remembered,
                .origin = try readOrigin(&cursor),
            } };
        },
        .permission_reply => blk: {
            const request = try readRequest(&cursor);
            break :blk .{ .permission_reply = .{
                .browser = request.browser,
                .request = request.request,
                .result = std.enums.fromInt(message_mod.PermissionResult, try cursor.readByte()) orelse return error.UnknownPermissionResult,
                .user = try readBool(&cursor),
            } };
        },
        .web_notification => blk: {
            const browser = try readBrowser(&cursor);
            const notification = try cursor.readU32();
            const origin = try readOrigin(&cursor);
            if (origin.len == 0) return error.InvalidNotification;
            break :blk .{ .web_notification = .{
                .browser = browser,
                .notification = notification,
                .origin = origin,
                .title = try readDialogText(&cursor),
                .body = try readDialogText(&cursor),
            } };
        },
        .datalist_show => blk: {
            const browser = try readBrowser(&cursor);
            const list = try cursor.readU32();
            if (list == 0) return error.InvalidDatalist;
            const field = try readRect(&cursor);
            const count = try cursor.readU16();
            const len = try cursor.readU32();
            if (len > message_mod.max_datalist_bytes) return error.InvalidDatalist;
            const items = try cursor.readBytes(len);
            try fields.checkDatalistItems(count, items);
            break :blk .{ .datalist_show = .{ .browser = browser, .list = list, .field = field, .count = count, .items = items } };
        },
        .datalist_hide => .{ .datalist_hide = .{ .browser = try readBrowser(&cursor), .list = try cursor.readU32() } },
        .datalist_pick => blk: {
            const browser = try readBrowser(&cursor);
            const list = try cursor.readU32();
            const index = try cursor.readU16();
            if (list == 0 or index >= message_mod.max_datalist_items) return error.InvalidDatalist;
            break :blk .{ .datalist_pick = .{ .browser = browser, .list = list, .index = index } };
        },
        .download_begin => blk: {
            const value: message_mod.DownloadBegin = .{
                .browser = try readBrowser(&cursor),
                .download = try cursor.readU32(),
                .url = try readDownloadText(&cursor, message_mod.max_download_url_bytes),
                .name = try readDownloadText(&cursor, message_mod.max_download_name_bytes),
                .mime = try readDownloadText(&cursor, message_mod.max_download_mime_bytes),
                .total = @bitCast(try cursor.readU64()),
            };
            try fields.checkDownloadBegin(value);
            break :blk .{ .download_begin = value };
        },
        .download_update => blk: {
            const value: message_mod.DownloadUpdate = .{
                .browser = try readBrowser(&cursor),
                .download = try cursor.readU32(),
                .state = std.enums.fromInt(message_mod.DownloadState, try cursor.readByte()) orelse return error.InvalidDownload,
                .received = @bitCast(try cursor.readU64()),
                .total = @bitCast(try cursor.readU64()),
                .reason = try cursor.readU16(),
            };
            try fields.checkDownloadUpdate(value);
            break :blk .{ .download_update = value };
        },
        .download_decide => blk: {
            const value: message_mod.DownloadDecide = .{
                .browser = try readBrowser(&cursor),
                .download = try cursor.readU32(),
                .path = try readDownloadText(&cursor, wire.max_text_bytes),
            };
            try fields.checkDownloadDecide(value);
            break :blk .{ .download_decide = value };
        },
        .download_control => blk: {
            const browser = try readBrowser(&cursor);
            const download = try cursor.readU32();
            const action = std.enums.fromInt(message_mod.DownloadAction, try cursor.readByte()) orelse return error.InvalidDownload;
            if (download == 0) return error.InvalidDownload;
            break :blk .{ .download_control = .{ .browser = browser, .download = download, .action = action } };
        },
        .web_notification_click => blk: {
            const browser = try readBrowser(&cursor);
            const notification = try cursor.readU32();
            if (notification == 0) return error.InvalidNotification;
            break :blk .{ .web_notification_click = .{ .browser = browser, .notification = notification } };
        },
        .context_menu => blk: {
            const browser = try readBrowser(&cursor);
            const menu = try cursor.readU32();
            const point = try readPoint(&cursor);
            const flags: message_mod.ContextMenuFlags = @bitCast(try cursor.readU32());
            const selection = try readDialogText(&cursor);
            try fields.checkContextMenu(menu, flags, selection);
            break :blk .{ .context_menu = .{ .browser = browser, .menu = menu, .point = point, .flags = flags, .selection = selection } };
        },
        .context_menu_closed => blk: {
            const browser = try readBrowser(&cursor);
            const menu = try cursor.readU32();
            if (menu == 0) return error.InvalidContextMenu;
            break :blk .{ .context_menu_closed = .{ .browser = browser, .menu = menu } };
        },
        .context_menu_command => blk: {
            const browser = try readBrowser(&cursor);
            const menu = try cursor.readU32();
            if (menu == 0) return error.InvalidContextMenu;
            break :blk .{ .context_menu_command = .{
                .browser = browser,
                .menu = menu,
                .command = std.enums.fromInt(message_mod.ContextMenuCommandKind, try cursor.readByte()) orelse return error.UnknownContextMenuCommand,
            } };
        },
        .drag_data => .{ .drag_data = try fields.readDragData(&cursor, try readBrowser(&cursor)) },
        .drag_target => blk: {
            const value: message_mod.DragTarget = .{
                .browser = try readBrowser(&cursor),
                .kind = std.enums.fromInt(message_mod.DragTargetKind, try cursor.readByte()) orelse return error.UnknownDragKind,
                .point = try readPoint(&cursor),
                .modifiers = try readModifiers(&cursor),
                .allowed = try cursor.readU32(),
                .source = try cursor.readU32(),
            };
            try fields.checkDragTarget(value);
            break :blk .{ .drag_target = value };
        },
        .drag_source_end => blk: {
            const value: message_mod.DragSourceEnd = .{
                .browser = try readBrowser(&cursor),
                .drag = try cursor.readU32(),
                .point = try readPoint(&cursor),
                .operation = try cursor.readU32(),
            };
            try fields.checkDragSourceEnd(value);
            break :blk .{ .drag_source_end = value };
        },
        .drag_out_data => .{ .drag_out_data = try fields.readDragOutData(&cursor) },
        .drag_out => blk: {
            const value: message_mod.DragOut = .{
                .browser = try readBrowser(&cursor),
                .drag = try cursor.readU32(),
                .allowed = try cursor.readU32(),
                .point = try readPoint(&cursor),
                .hotspot = try readPoint(&cursor),
                .image_width = try cursor.readU32(),
                .image_height = try cursor.readU32(),
                .file_size = try cursor.readU32(),
            };
            try fields.checkDragOut(value);
            break :blk .{ .drag_out = value };
        },
        .devtools_call => blk: {
            const browser = try readBrowser(&cursor);
            const call = try cursor.readU32();
            const method_len = try cursor.readByte();
            if (method_len == 0 or method_len > message_mod.max_devtools_method_bytes) return error.InvalidDevtools;
            const method = try cursor.readBytes(method_len);
            const params_size = try cursor.readU32();
            const frame_len = try cursor.readByte(); // wire 30
            if (frame_len > message_mod.max_devtools_frame_bytes) return error.InvalidDevtools;
            const value: message_mod.DevtoolsCall = .{ .browser = browser, .call = call, .method = method, .params_size = params_size, .frame = try cursor.readBytes(frame_len) };
            try fields.checkDevtoolsCall(value);
            break :blk .{ .devtools_call = value };
        },
        .devtools_call_data => .{ .devtools_call_data = try fields.readDevtoolsData(&cursor) },
        .devtools_result_data => .{ .devtools_result_data = try fields.readDevtoolsData(&cursor) },
        .devtools_result => blk: {
            const value: message_mod.DevtoolsResult = .{
                .browser = try readBrowser(&cursor),
                .call = try cursor.readU32(),
                .status = std.enums.fromInt(message_mod.DevtoolsStatus, try cursor.readByte()) orelse return error.InvalidDevtools,
                .size = try cursor.readU32(),
            };
            try fields.checkDevtoolsResult(value);
            break :blk .{ .devtools_result = value };
        },
        .drag_file_request => blk: {
            const browser = try readBrowser(&cursor);
            const drag = try cursor.readU32();
            if (drag == 0) return error.InvalidDrag;
            break :blk .{ .drag_file_request = .{ .browser = browser, .drag = drag } };
        },
        .drag_file_ready => blk: {
            const value: message_mod.DragFileReady = .{ .browser = try readBrowser(&cursor), .drag = try cursor.readU32(), .size = try cursor.readU32(), .ok = try readBool(&cursor) };
            try fields.checkDragFileReady(value);
            break :blk .{ .drag_file_ready = value };
        },
        .drag_operation => blk: {
            const browser = try readBrowser(&cursor);
            const operation = try cursor.readU32();
            try fields.checkDragOperation(operation);
            break :blk .{ .drag_operation = .{ .browser = browser, .operation = operation } };
        },
        .geolocation => blk: {
            const request = try readRequest(&cursor);
            const value: message_mod.Geolocation = .{
                .browser = request.browser,
                .request = request.request,
                .available = try readBool(&cursor),
                .latitude = try fields.readF64(&cursor),
                .longitude = try fields.readF64(&cursor),
                .accuracy = try fields.readF64(&cursor),
            };
            try fields.checkGeolocation(value);
            break :blk .{ .geolocation = value };
        },
        .url_changed => .{ .url_changed = .{ .browser = try readBrowser(&cursor), .url = try readUrl(&cursor) } },
        .popup_reserve => .{ .popup_reserve = .{ .browser = try readBrowser(&cursor) } },
        .popup_created => blk: {
            const value: message_mod.PopupCreated = .{
                .opener = try readBrowser(&cursor),
                .browser = try readBrowser(&cursor),
                .placement = std.enums.fromInt(message_mod.NewTabPlacement, try cursor.readByte()) orelse return error.UnknownNewTabPlacement,
                .url = try readUrl(&cursor),
            };
            // 이어 받은 팝업은 연 탭 곁의 탭이다 — 새 창 자리는 메뉴의 「새 창에서 링크 열기」에만 있다(W6h①).
            if (value.opener == value.browser or value.placement == .new_window) return error.InvalidPopupAdopt;
            break :blk .{ .popup_created = value };
        },
        .open_tab => .{ .open_tab = .{
            .browser = try readBrowser(&cursor),
            .placement = std.enums.fromInt(message_mod.NewTabPlacement, try cursor.readByte()) orelse return error.UnknownNewTabPlacement,
            .url = try readUrl(&cursor),
        } },
        .nav_state => .{ .nav_state = .{
            .browser = try readBrowser(&cursor),
            .can_go_back = try readBool(&cursor),
            .can_go_forward = try readBool(&cursor),
            .loading = try readBool(&cursor),
        } },
        .title_changed => .{ .title_changed = .{ .browser = try readBrowser(&cursor), .text = try readText(&cursor) } },
        .load_finished => .{ .load_finished = .{
            .browser = try readBrowser(&cursor),
            .http_status = @bitCast(try cursor.readU32()),
        } },
        .renderer_gone => .{ .renderer_gone = .{
            .browser = try readBrowser(&cursor),
            .reason = std.enums.fromInt(RendererGoneReason, try cursor.readByte()) orelse return error.UnknownReason,
        } },
        .failure => .{ .failure = .{
            .browser = try cursor.readU64(),
            .code = std.enums.fromInt(FailureCode, try cursor.readByte()) orelse return error.UnknownFailureCode,
            .detail = try readText(&cursor),
        } },
    };
    if (cursor.pos != cursor.bytes.len) return error.TrailingBytes;
    return message;
}

/// 다운로드 글(W10a) — `[u32 길이][바이트]`, 모양 검사는 메시지 검사(`fields.checkDownload*`)가 한다. 길이만으로 거절할 수 있으면
/// 본문을 읽기 전에.
fn writeDownloadText(cursor: *wire.Cursor, text: []const u8) Error!void {
    try cursor.writeU32(@intCast(text.len));
    try cursor.writeBytes(text);
}

fn readDownloadText(cursor: *wire.ReadCursor, max: usize) Error![]const u8 {
    const len = try cursor.readU32();
    if (len > max) return error.InvalidDownload;
    return cursor.readBytes(len);
}

// 가장 큰 frame(create_browser + URL 상한)이 frame 상한 안에 든다 — 상수를 바꿔 이 둘이 어긋나면 컴파일이 멈춘다.
comptime {
    // W9-0b: DevTools 조각·호출 frame.
    std.debug.assert(prefix_len + common_len + 8 + 4 + 4 + message_mod.devtools_chunk_bytes <= max_frame_bytes);
    std.debug.assert(prefix_len + common_len + 8 + 4 + 1 + message_mod.max_devtools_method_bytes + 4 + 1 + message_mod.max_devtools_frame_bytes <= max_frame_bytes);
    std.debug.assert(message_mod.max_devtools_frame_bytes <= std.math.maxInt(u8));
    std.debug.assert(message_mod.max_devtools_method_bytes <= std.math.maxInt(u8));
    // 동시 호출의 인자가 다 차도(frame 머리까지) 640 KiB — sidecar 명령 상자(1 MiB)의 62.5 % — 안이다. 나머지는 입력·이동 같은 다른
    // 명령의 자리.
    const per_call = message_mod.max_devtools_params_bytes + (message_mod.max_devtools_params_bytes / message_mod.devtools_chunk_bytes + 2) * 64;
    std.debug.assert(message_mod.max_devtools_calls * per_call <= 640 * 1024);
    std.debug.assert(message_mod.max_devtools_calls_per_browser <= message_mod.max_devtools_calls);
    const largest = prefix_len + common_len + 8 + 12 + 1 + 4 + max_url_bytes;
    std.debug.assert(largest <= max_frame_bytes);
    // W9e①: 가장 큰 흉내 frame(UA 512·client hints 상한·출처 여덟 — 약 3.3 KiB)도 frame 상한 안이다.
    std.debug.assert(prefix_len + common_len + emu_fields.max_emulation_body_bytes <= max_frame_bytes);
    // W9e②: trace 조각(16 KiB)·프레임 id 64 개도 frame 상한 안이다.
    std.debug.assert(prefix_len + common_len + trace_fields.max_data_body_bytes <= max_frame_bytes);
    std.debug.assert(prefix_len + common_len + trace_fields.max_frames_body_bytes <= max_frame_bytes);
    std.debug.assert(prefix_len + common_len + 8 + 1 + 4 + max_text_bytes <= max_frame_bytes);
    // W9c①: 가장 긴 콘솔 줄(머리·수준·`docs_back`·버린 수 둘·앞 문서의 버린 수와 그 `docs_back`·항목 표시·길이 + 글 상한).
    std.debug.assert(prefix_len + common_len + 8 + 1 + 1 + 4 + 4 + 4 + 1 + 1 + 4 + wire.max_console_text_bytes <= max_frame_bytes);
}

const test_size: ViewSize = .{ .width = 760, .height = 486, .scale = 2.0 };

/// 닫힌 팝업은 0 사각형·0 세대, 열린 팝업은 세대 1 이상·크기 0 아님(닫힌 필드).
fn popupConsistent(value: message_mod.PopupChanged) bool {
    if (value.visible) return value.first_generation != 0 and value.bounds.width != 0 and value.bounds.height != 0;
    return value.first_generation == 0 and std.meta.eql(value.bounds, message_mod.Rect{ .x = 0, .y = 0, .width = 0, .height = 0 });
}

fn roundTrip(message: Message) !Message {
    const State = struct {
        var buf: [max_frame_bytes]u8 = undefined;
    };
    const len = try encode(message, &State.buf);
    return decodeExact(State.buf[0..len]);
}

test "hello byte golden is big endian and round trips" {
    var encoded: [64]u8 = undefined;
    const len = try encode(.{ .hello = .{ .instance = 0x0102030405060708, .nonce = 0x1112131415161718 } }, &encoded);
    try std.testing.expectEqualSlices(u8, &.{
        0,  0,  0,  23, 'M', 'W', 'E', 'B', 0,  35, 0, // v35, tag hello
        1,  2,  3,  4,  5,   6,   7,   8,   17, 18, 19,
        20, 21, 22, 23, 24,
    }, encoded[0..len]);
    const decoded = try decodeExact(encoded[0..len]);
    try std.testing.expectEqual(@as(u64, 0x0102030405060708), decoded.hello.instance);
    try std.testing.expectEqual(@as(u64, 0x1112131415161718), decoded.hello.nonce);
}

test "create_browser byte golden lays out id, size, hidden and url in order" {
    var encoded: [128]u8 = undefined;
    const len = try encode(.{ .create_browser = .{ .browser = 7, .size = test_size, .hidden = true, .url = "about:blank" } }, &encoded);
    const body = encoded[prefix_len + common_len .. len];
    try std.testing.expectEqual(@as(u64, 7), std.mem.readInt(u64, body[0..8], .big));
    try std.testing.expectEqual(@as(u32, 760), std.mem.readInt(u32, body[8..12], .big));
    try std.testing.expectEqual(@as(u32, 486), std.mem.readInt(u32, body[12..16], .big));
    try std.testing.expectEqual(@as(u32, 0x40000000), std.mem.readInt(u32, body[16..20], .big)); // 2.0f
    try std.testing.expectEqual(@as(u8, 1), body[20]);
    try std.testing.expectEqual(@as(u32, 11), std.mem.readInt(u32, body[21..25], .big));
    try std.testing.expectEqualStrings("about:blank", body[25..]);
}

test "another version is recognised from the head alone, whatever its tag and body" {
    var encoded: [64]u8 = undefined;
    const len = try encode(.{ .hello_ack = .{ .instance = 0, .nonce = 0 } }, &encoded);
    // 머리의 버전만 다르다 — tag·본문을 보기 전에 버전으로 거절된다(`wire.version` 의 불변식).
    std.mem.writeInt(u16, encoded[prefix_len + magic.len ..][0..2], version + 1, .big);
    try std.testing.expectError(error.UnsupportedVersion, decodeExact(encoded[0..len]));
    // 다음 버전이 모르는 tag·다른 본문 길이를 써도 같다.
    encoded[prefix_len + magic.len + 2] = 0xff;
    try std.testing.expectError(error.UnsupportedVersion, decodeExact(encoded[0..len]));
    var longer: [80]u8 = undefined;
    @memcpy(longer[0..len], encoded[0..len]);
    @memset(longer[len..], 0);
    std.mem.writeInt(u32, longer[0..4], @intCast(longer.len - prefix_len), .big);
    try std.testing.expectError(error.UnsupportedVersion, decodeExact(&longer));
}

test "every message round trips" {
    const created = try roundTrip(.{ .create_browser = .{ .browser = 9, .size = test_size, .hidden = false, .url = "https://example.com/한글" } });
    try std.testing.expectEqual(@as(u64, 9), created.create_browser.browser);
    try std.testing.expectEqual(test_size, created.create_browser.size);
    try std.testing.expect(!created.create_browser.hidden);
    try std.testing.expectEqualStrings("https://example.com/한글", created.create_browser.url);

    try std.testing.expectEqual(@as(u64, 9), (try roundTrip(.{ .destroy_browser = 9 })).destroy_browser);
    try std.testing.expectEqual(@as(u64, 10), (try roundTrip(.{ .close_asking = 10 })).close_asking); // W6j
    try std.testing.expectEqual(@as(u64, 11), (try roundTrip(.{ .new_tab_credit = 11 })).new_tab_credit); // W9b③
    const resized = try roundTrip(.{ .resize = .{ .browser = 9, .size = .{ .width = 1, .height = max_view_extent, .scale = 1.0 } } });
    try std.testing.expectEqual(max_view_extent, resized.resize.size.height);
    try std.testing.expect((try roundTrip(.{ .set_hidden = .{ .browser = 9, .value = true } })).set_hidden.value);
    try std.testing.expect(!(try roundTrip(.{ .set_focus = .{ .browser = 9, .value = false } })).set_focus.value);
    try std.testing.expectEqualStrings("file:///tmp/a.html", (try roundTrip(.{ .navigate = .{ .browser = 9, .url = "file:///tmp/a.html" } })).navigate.url);
    try std.testing.expectEqual(Tag.shutdown, std.meta.activeTag(try roundTrip(.shutdown)));

    try std.testing.expectEqual(@as(u64, 3), (try roundTrip(.{ .hello_ack = .{ .instance = 3, .nonce = 4 } })).hello_ack.instance);
    try std.testing.expectEqual(@as(u64, 9), (try roundTrip(.{ .browser_created = 9 })).browser_created);
    try std.testing.expectEqual(@as(u64, 9), (try roundTrip(.{ .browser_closed = 9 })).browser_closed);
    try std.testing.expectEqual(@as(u64, 11), (try roundTrip(.{ .page_started = 11 })).page_started);
    try std.testing.expectEqual(@as(u64, 12), (try roundTrip(.{ .page_close_kept = 12 })).page_close_kept);
    try std.testing.expectEqual(@as(u64, 13), (try roundTrip(.{ .main_frame_navigating = 13 })).main_frame_navigating);
    try std.testing.expectEqualStrings("", (try roundTrip(.{ .title_changed = .{ .browser = 9, .text = "" } })).title_changed.text);
    try std.testing.expectEqual(@as(i32, -1), (try roundTrip(.{ .load_finished = .{ .browser = 9, .http_status = -1 } })).load_finished.http_status);
    try std.testing.expectEqual(RendererGoneReason.out_of_memory, (try roundTrip(.{ .renderer_gone = .{ .browser = 9, .reason = .out_of_memory } })).renderer_gone.reason);
    try std.testing.expectEqual(NavActionKind.reload, (try roundTrip(.{ .nav_action = .{ .browser = 9, .action = .reload } })).nav_action.action);
    try std.testing.expectEqualStrings("https://a.example/x", (try roundTrip(.{ .url_changed = .{ .browser = 9, .url = "https://a.example/x" } })).url_changed.url);
    const nav = (try roundTrip(.{ .nav_state = .{ .browser = 9, .can_go_back = true, .can_go_forward = false, .loading = true } })).nav_state;
    try std.testing.expect(nav.can_go_back and !nav.can_go_forward and nav.loading);
    try std.testing.expectEqual(FailureCode.gpu_unavailable, (try roundTrip(.{ .failure = .{ .browser = 9, .code = .gpu_unavailable, .detail = "" } })).failure.code);
    const failure = try roundTrip(.{ .failure = .{ .browser = 0, .code = .profile_in_use, .detail = "프로필 사용 중" } });
    try std.testing.expectEqual(@as(u64, 0), failure.failure.browser);
    try std.testing.expectEqual(FailureCode.profile_in_use, failure.failure.code);
    try std.testing.expectEqualStrings("프로필 사용 중", failure.failure.detail);
}

test "decoder rejects malformed header, trailing bytes and truncation" {
    var encoded: [64]u8 = undefined;
    const len = try encode(.{ .hello = .{ .instance = 1, .nonce = 2 } }, &encoded);

    var bad = encoded;
    bad[4] = 'X';
    try std.testing.expectError(error.InvalidMagic, decodeExact(bad[0..len]));
    bad = encoded;
    std.mem.writeInt(u16, bad[8..10], version + 1, .big);
    try std.testing.expectError(error.UnsupportedVersion, decodeExact(bad[0..len]));
    bad = encoded;
    bad[10] = 93; // 정의되지 않은 tag(sidecar → maru 는 DevTools 의 `devtools_raise` 92 까지)
    try std.testing.expectError(error.UnknownTag, decodeExact(bad[0..len]));
    bad[10] = 148; // 둘째 구간(maru → sidecar)도 DevTools 의 `devtools_inspect` 147 뒤는 비었다
    try std.testing.expectError(error.UnknownTag, decodeExact(bad[0..len]));
    try std.testing.expectError(error.IncompleteFrame, decodeExact(encoded[0 .. len - 1]));
    encoded[len] = 0;
    try std.testing.expectError(error.TrailingBytes, decodeExact(encoded[0 .. len + 1]));
}

test "closed fields fail closed on decode" {
    var buf: [128]u8 = undefined;
    const body = prefix_len + common_len;

    var len = try encode(.{ .set_hidden = .{ .browser = 1, .value = true } }, &buf);
    buf[body + 8] = 2;
    try std.testing.expectError(error.InvalidBool, decodeExact(buf[0..len]));

    len = try encode(.{ .destroy_browser = 1 }, &buf);
    std.mem.writeInt(u64, buf[body..][0..8], 0, .big);
    try std.testing.expectError(error.InvalidBrowserId, decodeExact(buf[0..len]));

    len = try encode(.{ .renderer_gone = .{ .browser = 1, .reason = .crashed } }, &buf);
    buf[body + 8] = 200;
    try std.testing.expectError(error.UnknownReason, decodeExact(buf[0..len]));

    len = try encode(.{ .failure = .{ .browser = 0, .code = .cef_initialize_failed, .detail = "" } }, &buf);
    buf[body + 8] = 200;
    try std.testing.expectError(error.UnknownFailureCode, decodeExact(buf[0..len]));

    len = try encode(.{ .title_changed = .{ .browser = 1, .text = "ab" } }, &buf);
    buf[len - 1] = 0xFF;
    try std.testing.expectError(error.InvalidUtf8, decodeExact(buf[0..len]));

    len = try encode(.{ .nav_action = .{ .browser = 1, .action = .stop } }, &buf);
    buf[body + 8] = 4;
    try std.testing.expectError(error.UnknownNavAction, decodeExact(buf[0..len]));

    len = try encode(.{ .nav_state = .{ .browser = 1, .can_go_back = false, .can_go_forward = false, .loading = false } }, &buf);
    for (0..3) |i| {
        var bad = buf;
        bad[body + 8 + i] = 2;
        try std.testing.expectError(error.InvalidBool, decodeExact(bad[0..len]));
    }

    // 주소 알림도 빈 URL·제어 문자를 거절한다(주소창에 그대로 그린다).
    try std.testing.expectError(error.EmptyUrl, encode(.{ .url_changed = .{ .browser = 1, .url = "" } }, &buf));
    try std.testing.expectError(error.ControlCharacter, encode(.{ .url_changed = .{ .browser = 1, .url = "https://x/\x1b[2J" } }, &buf));
}

test "view size bounds and NaN scale are rejected both ways" {
    var buf: [128]u8 = undefined;
    const bad_sizes = [_]ViewSize{
        .{ .width = 0, .height = 10, .scale = 1 },
        .{ .width = 10, .height = max_view_extent + 1, .scale = 1 },
        .{ .width = 10, .height = 10, .scale = 0.25 },
        .{ .width = 10, .height = 10, .scale = 9 },
        .{ .width = 10, .height = 10, .scale = std.math.nan(f32) },
    };
    for (bad_sizes) |size| {
        try std.testing.expectError(error.InvalidViewSize, encode(.{ .resize = .{ .browser = 1, .size = size } }, &buf));
    }
    const len = try encode(.{ .resize = .{ .browser = 1, .size = test_size } }, &buf);
    std.mem.writeInt(u32, buf[prefix_len + common_len + 16 ..][0..4], @bitCast(std.math.nan(f32)), .big);
    try std.testing.expectError(error.InvalidViewSize, decodeExact(buf[0..len]));
}

test "url and text caps reject cap plus one, empty url and zero browser on encode" {
    var buf: [max_frame_bytes + 64]u8 = undefined;
    const long_url = @as([(max_url_bytes + 1)]u8, @splat('a'));
    const long_text = @as([(max_text_bytes + 1)]u8, @splat('a'));
    try std.testing.expectError(error.UrlTooLarge, encode(.{ .navigate = .{ .browser = 1, .url = &long_url } }, &buf));
    try std.testing.expectError(error.EmptyUrl, encode(.{ .navigate = .{ .browser = 1, .url = "" } }, &buf));
    try std.testing.expectError(error.TextTooLarge, encode(.{ .title_changed = .{ .browser = 1, .text = &long_text } }, &buf));
    try std.testing.expectError(error.InvalidBrowserId, encode(.{ .browser_created = 0 }, &buf));
    // 상한 그대로는 들어간다.
    _ = try encode(.{ .create_browser = .{ .browser = 1, .size = test_size, .hidden = false, .url = long_url[0..max_url_bytes] } }, &buf);
    _ = try encode(.{ .title_changed = .{ .browser = 1, .text = long_text[0..max_text_bytes] } }, &buf);
}

/// encode 가 거절하는 모양(상한 +1·빈 URL·남는 바이트)은 encode 로 못 만든다 — 공격하는 쪽처럼 손으로 짓는다.
fn handFrame(out: []u8, tag: Tag, body: []const u8) []const u8 {
    std.mem.writeInt(u32, out[0..prefix_len], @intCast(common_len + body.len), .big);
    @memcpy(out[prefix_len..][0..magic.len], &magic);
    std.mem.writeInt(u16, out[prefix_len + magic.len ..][0..2], version, .big);
    out[prefix_len + magic.len + 2] = @backingInt(tag);
    @memcpy(out[prefix_len + common_len ..][0..body.len], body);
    return out[0 .. prefix_len + common_len + body.len];
}

test "decode rejects shapes encode refuses to build" {
    var frame: [max_frame_bytes]u8 = undefined;
    var body: [max_frame_bytes]u8 = undefined;
    std.mem.writeInt(u64, body[0..8], 1, .big);

    // 선언 길이 안에 필드보다 한 바이트가 더 있다(frame 바깥이 아니라 payload 안쪽).
    body[8] = 0xAA;
    try std.testing.expectError(error.TrailingBytes, decodeExact(handFrame(&frame, .destroy_browser, body[0..9])));

    // 길이 0 인 URL.
    std.mem.writeInt(u32, body[8..12], 0, .big);
    try std.testing.expectError(error.EmptyUrl, decodeExact(handFrame(&frame, .navigate, body[0..12])));

    // 글 상한 +1 — sidecar 가 `clampUtf8` 을 건너뛰고 보낸 제목.
    std.mem.writeInt(u32, body[8..12], max_text_bytes + 1, .big);
    @memset(body[12..][0 .. max_text_bytes + 1], 'a');
    try std.testing.expectError(error.TextTooLarge, decodeExact(handFrame(&frame, .title_changed, body[0 .. 12 + max_text_bytes + 1])));

    // URL 상한 +1 은 frame 상한 안에 들어가므로 URL 검사에서 걸려야 한다.
    std.mem.writeInt(u32, body[8..12], max_url_bytes + 1, .big);
    @memset(body[12..][0 .. max_url_bytes + 1], 'a');
    try std.testing.expectError(error.UrlTooLarge, decodeExact(handFrame(&frame, .navigate, body[0 .. 12 + max_url_bytes + 1])));
}

test "every single-byte corruption of a valid frame decodes or errors without crashing" {
    var encoded: [256]u8 = undefined;
    const len = try encode(.{ .create_browser = .{ .browser = 42, .size = test_size, .hidden = true, .url = "https://maru.dev/" } }, &encoded);
    var corrupted: [256]u8 = undefined;
    for (0..len) |i| {
        for ([_]u8{ 0x00, 0x01, 0x7F, 0x80, 0xFF }) |value| {
            @memcpy(corrupted[0..len], encoded[0..len]);
            corrupted[i] = value;
            if (decodeExact(corrupted[0..len])) |message| {
                // 풀렸다면 닫힌 필드는 여전히 유효해야 한다.
                if (message == .create_browser) try std.testing.expect(message.create_browser.browser != 0);
            } else |_| {}
        }
    }
}

test "url and text exactly at the cap decode, one byte of invalid UTF-8 or a control character does not" {
    var frame: [max_frame_bytes]u8 = undefined;
    var body: [max_frame_bytes]u8 = undefined;
    std.mem.writeInt(u64, body[0..8], 1, .big);

    std.mem.writeInt(u32, body[8..12], max_url_bytes, .big);
    @memset(body[12..][0..max_url_bytes], 'a');
    body[12 + max_url_bytes] = 0; // W9d③: navigate 의 `user`
    try std.testing.expectEqual(@as(usize, max_url_bytes), (try decodeExact(handFrame(&frame, .navigate, body[0 .. 13 + max_url_bytes]))).navigate.url.len);

    std.mem.writeInt(u32, body[8..12], max_text_bytes, .big);
    @memset(body[12..][0..max_text_bytes], 'a');
    try std.testing.expectEqual(@as(usize, max_text_bytes), (try decodeExact(handFrame(&frame, .title_changed, body[0 .. 12 + max_text_bytes]))).title_changed.text.len);

    std.mem.writeInt(u32, body[8..12], 2, .big);
    body[12] = 'a';
    body[13] = 0xFF;
    try std.testing.expectError(error.InvalidUtf8, decodeExact(handFrame(&frame, .navigate, body[0..14])));
    body[13] = 0x1b;
    try std.testing.expectError(error.ControlCharacter, decodeExact(handFrame(&frame, .navigate, body[0..14])));
    try std.testing.expectError(error.ControlCharacter, decodeExact(handFrame(&frame, .title_changed, body[0..14])));
    body[13] = 0x7f;
    try std.testing.expectError(error.ControlCharacter, decodeExact(handFrame(&frame, .title_changed, body[0..14])));
}

test "encode refuses invalid UTF-8 and control characters in url and text" {
    var buf: [256]u8 = undefined;
    try std.testing.expectError(error.InvalidUtf8, encode(.{ .navigate = .{ .browser = 1, .url = "a\xFF" } }, &buf));
    try std.testing.expectError(error.InvalidUtf8, encode(.{ .title_changed = .{ .browser = 1, .text = "a\xFF" } }, &buf));
    try std.testing.expectError(error.ControlCharacter, encode(.{ .navigate = .{ .browser = 1, .url = "http://x/\n" } }, &buf));
    try std.testing.expectError(error.ControlCharacter, encode(.{ .title_changed = .{ .browser = 1, .text = "\x1b]0;pwn\x07" } }, &buf));
}

test "view size edges: width at the cap and scale exactly 0.5 and 8.0 are accepted, just outside is not" {
    var buf: [128]u8 = undefined;
    for ([_]ViewSize{
        .{ .width = max_view_extent, .height = 1, .scale = 1 },
        .{ .width = 1, .height = 1, .scale = 0.5 },
        .{ .width = 1, .height = 1, .scale = 8.0 },
    }) |size| {
        const len = try encode(.{ .resize = .{ .browser = 1, .size = size } }, &buf);
        try std.testing.expectEqual(size, (try decodeExact(buf[0..len])).resize.size);
    }
    for ([_]ViewSize{
        .{ .width = max_view_extent + 1, .height = 1, .scale = 1 },
        .{ .width = 1, .height = 1, .scale = 0.49 },
        .{ .width = 1, .height = 1, .scale = 8.01 },
    }) |size| try std.testing.expectError(error.InvalidViewSize, encode(.{ .resize = .{ .browser = 1, .size = size } }, &buf));
}

test "a frame shorter than the length prefix is incomplete, not an out-of-bounds read" {
    try std.testing.expectError(error.IncompleteFrame, decodeExact(&[_]u8{ 0, 0, 0 }));
    try std.testing.expectError(error.IncompleteFrame, decodeExact(&[_]u8{}));
}

test "frame_channel carries the service name and the 128-bit token, and refuses odd names" {
    const token = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    const got = try roundTrip(.{ .frame_channel = .{ .service = "dev.maru.web.123.abcdef", .token = token } });
    try std.testing.expectEqualStrings("dev.maru.web.123.abcdef", got.frame_channel.service);
    try std.testing.expectEqualSlices(u8, &token, &got.frame_channel.token);

    var buf: [256]u8 = undefined;
    const long = @as([128]u8, @splat('a'));
    for ([_][]const u8{ "", "has space", "탭\t", &long }) |bad| {
        try std.testing.expectError(error.InvalidServiceName, encode(.{ .frame_channel = .{ .service = bad, .token = token } }, &buf));
    }
    // 손으로 지은 frame 의 이름에 제어 문자가 섞이면 decode 도 거절한다.
    var frame: [256]u8 = undefined;
    const body = [_]u8{ 3, 'a', 0x01, 'b' } ++ @as([16]u8, @splat(0));
    try std.testing.expectError(error.InvalidServiceName, decodeExact(handFrame(&frame, .frame_channel, &body)));
}

// ── 입력(W4) ─────────────────────────────────────────────────────────────────────────────────────────────

comptime {
    // 가장 큰 입력 frame(IME 조합 + IME 글 상한)도 frame 상한 안에 든다.
    std.debug.assert(prefix_len + common_len + 8 + 8 + 8 + 4 + max_ime_text_bytes <= max_frame_bytes);
}

test "input messages round trip" {
    const drag: message_mod.Mouse = .{ .browser = 7, .kind = .move, .point = .{ .x = -40, .y = 900 }, .modifiers = .{ .left_button = true, .shift = true } };
    const moved = (try roundTrip(.{ .mouse = drag })).mouse;
    try std.testing.expectEqual(drag, moved);
    const click: message_mod.Mouse = .{ .browser = 7, .kind = .down, .button = .right, .point = .{ .x = 10, .y = 20 }, .click_count = 2 };
    try std.testing.expectEqual(click, (try roundTrip(.{ .mouse = click })).mouse);

    const wheel: message_mod.Wheel = .{ .browser = 7, .point = .{ .x = 1, .y = 2 }, .delta_x = -3, .delta_y = 120, .modifiers = .{ .precise_scroll = true } };
    try std.testing.expectEqual(wheel, (try roundTrip(.{ .wheel = wheel })).wheel);

    // Ctrl+E: 제어 문자와 원 글자를 함께 싣는다.
    const key: message_mod.Key = .{ .browser = 7, .kind = .raw_down, .modifiers = .{ .control = true }, .windows_key_code = 'E', .native_key_code = 14, .character = 0x05, .unmodified_character = 'e' };
    try std.testing.expectEqual(key, (try roundTrip(.{ .key = key })).key);

    const composing = (try roundTrip(.{ .ime_set_composition = .{ .browser = 7, .text = "안", .selection = .{ .start = 1, .end = 1 } } })).ime_set_composition;
    try std.testing.expectEqualStrings("안", composing.text);
    try std.testing.expectEqual(@as(u32, 1), composing.selection.end);
    try std.testing.expect(composing.replacement.isNone());
    const committed = (try roundTrip(.{ .ime_commit_text = .{ .browser = 7, .text = "", .replacement = .{ .start = 0, .end = 2 } } })).ime_commit_text;
    try std.testing.expectEqualStrings("", committed.text);
    try std.testing.expectEqual(@as(u32, 2), committed.replacement.end);
    try std.testing.expect((try roundTrip(.{ .ime_finish_composing = .{ .browser = 7, .value = true } })).ime_finish_composing.value);
    try std.testing.expectEqual(@as(u64, 7), (try roundTrip(.{ .ime_cancel_composition = 7 })).ime_cancel_composition);
    try std.testing.expectEqual(@as(u64, 7), (try roundTrip(.{ .capture_lost = 7 })).capture_lost);
    try std.testing.expectEqual(EditCommandKind.select_all, (try roundTrip(.{ .edit_command = .{ .browser = 7, .command = .select_all } })).edit_command.command);

    try std.testing.expectEqual(WebCursor.ibeam, (try roundTrip(.{ .cursor_changed = .{ .browser = 7, .cursor = .ibeam } })).cursor_changed.cursor);
    const range: message_mod.ImeRange = .{ .browser = 7, .bounds = .{ .x = -2, .y = 30, .width = 16, .height = 18 } };
    try std.testing.expectEqual(range, (try roundTrip(.{ .ime_range = range })).ime_range);
}

test "tooltip_changed round-trips multi-line and empty text, flows to maru, and refuses control characters" {
    var buf: [256]u8 = undefined;
    const multi = (try roundTrip(.{ .tooltip_changed = .{ .browser = 7, .text = "A tip\nsecond\tline" } })).tooltip_changed;
    try std.testing.expectEqual(@as(message_mod.BrowserId, 7), multi.browser);
    try std.testing.expectEqualStrings("A tip\nsecond\tline", multi.text);
    try std.testing.expectEqualStrings("", (try roundTrip(.{ .tooltip_changed = .{ .browser = 7, .text = "" } })).tooltip_changed.text);
    try std.testing.expectEqual(message_mod.Direction.to_maru, Tag.tooltip_changed.direction());
    // sidecar 는 제어 문자를 공백으로 바꿔 보낸다(`readDialogString`) — 그래도 섞이면 encode 가 거절한다.
    try std.testing.expectError(error.ControlCharacter, encode(.{ .tooltip_changed = .{ .browser = 7, .text = "a\x1bb" } }, &buf));
}

test "P0-2 find: 셋이 왕복하고 방향이 맞다 — 한글·상한 정확히, 바이트 배치 골든(버전 27 — 28 에서 배치는 같다)" {
    const found = (try roundTrip(.{ .find = .{ .browser = 7, .request = 3, .forward = false, .text = "사과 apple" } })).find;
    try std.testing.expectEqual(@as(u64, 7), found.browser);
    try std.testing.expectEqual(@as(u32, 3), found.request);
    try std.testing.expect(!found.forward);
    try std.testing.expectEqualStrings("사과 apple", found.text);
    const at_cap = @as([wire.max_find_text_bytes]u8, @splat('a'));
    try std.testing.expectEqual(wire.max_find_text_bytes, (try roundTrip(.{ .find = .{ .browser = 7, .request = 1, .text = &at_cap } })).find.text.len);
    try std.testing.expectEqual(message_mod.FindStop{ .browser = 7, .keep_selection = true }, (try roundTrip(.{ .find_stop = .{ .browser = 7, .keep_selection = true } })).find_stop);
    try std.testing.expect(!(try roundTrip(.{ .find_stop = .{ .browser = 7 } })).find_stop.keep_selection);
    const result = (try roundTrip(.{ .find_result = .{ .browser = 7, .request = 3, .count = 12, .active = 12, .final = true } })).find_result;
    try std.testing.expectEqual(message_mod.FindResult{ .browser = 7, .request = 3, .count = 12, .active = 12, .final = true }, result);
    const none = (try roundTrip(.{ .find_result = .{ .browser = 7, .request = 3, .count = 0, .active = 0, .final = false } })).find_result;
    try std.testing.expectEqual(@as(u32, 0), none.count);
    try std.testing.expectEqual(message_mod.Direction.to_sidecar, Tag.find.direction());
    try std.testing.expectEqual(message_mod.Direction.to_sidecar, Tag.find_stop.direction());
    try std.testing.expectEqual(message_mod.Direction.to_maru, Tag.find_result.direction());

    var buf: [64]u8 = undefined;
    var len = try encode(.{ .find = .{ .browser = 1, .request = 2, .forward = true, .text = "ab" } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 26, 'M', 'W', 'E', 'B', 0, 35, 142, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 2, 1, 0, 0, 0, 2, 'a', 'b' }, buf[0..len]);
    len = try encode(.{ .find_stop = .{ .browser = 1, .keep_selection = true } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 16, 'M', 'W', 'E', 'B', 0, 35, 143, 0, 0, 0, 0, 0, 0, 0, 1, 1 }, buf[0..len]);
    len = try encode(.{ .find_result = .{ .browser = 1, .request = 2, .count = 3, .active = 1, .final = true } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 28, 'M', 'W', 'E', 'B', 0, 35, 86, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 2, 0, 0, 0, 3, 0, 0, 0, 1, 1 }, buf[0..len]);
}

test "사이트 권한: 둘이 왕복하고 방향이 맞다 — 지우기 있는·없는 묻기, 행 0·상한, 바이트 배치 골든(버전 30)" {
    const q = (try roundTrip(.{ .site_permissions = .{ .request = 3 } })).site_permissions;
    try std.testing.expect(q.request == 3 and q.reset_kind == 0 and q.reset_origin.len == 0);
    const r = (try roundTrip(.{ .site_permissions = .{ .request = 4, .reset_kind = @backingInt(message_mod.SitePermissionKind.geolocation), .reset_origin = "https://maps.example:8443" } })).site_permissions;
    try std.testing.expectEqual(@as(u8, 2), r.reset_kind);
    try std.testing.expectEqualStrings("https://maps.example:8443", r.reset_origin);
    var list: message_mod.SitePermissionsList = .{ .request = 9, .total = 3, .unlisted = 1, .count = 2 };
    list.entries[0] = .{ .kind = .notifications, .setting = .allow, .origin = "https://news.example" };
    list.entries[1] = .{ .kind = .midi_sysex, .setting = .block, .origin = "http://127.0.0.1:8080" };
    const got = (try roundTrip(.{ .site_permissions_list = list })).site_permissions_list;
    try std.testing.expect(got.request == 9 and got.total == 3 and got.unlisted == 1 and got.count == 2);
    try std.testing.expect(got.entries[0].kind == .notifications and got.entries[0].setting == .allow);
    try std.testing.expectEqualStrings("http://127.0.0.1:8080", got.entries[1].origin);
    try std.testing.expectEqual(@as(u8, 0), (try roundTrip(.{ .site_permissions_list = .{ .request = 1, .total = 0, .unlisted = 0 } })).site_permissions_list.count);
    var full: message_mod.SitePermissionsList = .{ .request = 1, .total = 500, .unlisted = 0, .count = message_mod.max_site_permission_entries };
    const long_origin = "https://" ++ @as([240]u8, @splat('a')) ++ ".test";
    for (full.entries[0..full.count]) |*e| e.* = .{ .kind = .pointer_lock, .setting = .block, .origin = long_origin };
    try std.testing.expectEqual(@as(u8, message_mod.max_site_permission_entries), (try roundTrip(.{ .site_permissions_list = full })).site_permissions_list.count);
    try std.testing.expectEqual(message_mod.Direction.to_sidecar, Tag.site_permissions.direction());
    try std.testing.expectEqual(message_mod.Direction.to_maru, Tag.site_permissions_list.direction());

    var buf: [128]u8 = undefined;
    var len = try encode(.{ .site_permissions = .{ .request = 2, .reset_kind = 1, .reset_origin = "a://b" } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 21, 'M', 'W', 'E', 'B', 0, 35, 144, 0, 0, 0, 2, 1, 0, 0, 0, 5, 'a', ':', '/', '/', 'b' }, buf[0..len]);
    var one: message_mod.SitePermissionsList = .{ .request = 2, .total = 1, .unlisted = 3, .count = 1 };
    one.entries[0] = .{ .kind = .camera, .setting = .block, .origin = "a://b" };
    len = try encode(.{ .site_permissions_list = one }, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 31, 'M', 'W', 'E', 'B', 0, 35, 87, 0, 0, 0, 2, 0, 0, 0, 1, 0, 0, 0, 3, 1, 3, 2, 0, 0, 0, 5, 'a', ':', '/', '/', 'b' }, buf[0..len]);
}

test "사이트 권한: 닫힌 칸은 양쪽에서 거절하고, 한 바이트씩 망가뜨려도 풀린 값은 규칙을 지킨다" {
    var buf: [wire.max_frame_bytes]u8 = undefined;
    for ([_]message_mod.SitePermissions{
        .{ .request = 0 },
        .{ .request = 1, .reset_kind = 0, .reset_origin = "https://a.test" },
        .{ .request = 1, .reset_kind = 1 },
        .{ .request = 1, .reset_kind = 99, .reset_origin = "https://a.test" },
        .{ .request = 1, .reset_kind = 1, .reset_origin = "https://a.test/path" },
    }) |bad| try std.testing.expect(if (encode(.{ .site_permissions = bad }, &buf)) |_| false else |_| true);
    var over: message_mod.SitePermissionsList = .{ .request = 1, .total = 1, .unlisted = 0, .count = 2 };
    over.entries[0] = .{ .kind = .camera, .setting = .allow, .origin = "https://a.test" };
    over.entries[1] = over.entries[0];
    try std.testing.expectError(error.InvalidSitePermissions, encode(.{ .site_permissions_list = over }, &buf)); // count > total
    var empty_origin: message_mod.SitePermissionsList = .{ .request = 1, .total = 1, .unlisted = 0, .count = 1 };
    empty_origin.entries[0] = .{ .kind = .camera, .setting = .allow, .origin = "" };
    try std.testing.expectError(error.InvalidSitePermissions, encode(.{ .site_permissions_list = empty_origin }, &buf));
    try std.testing.expectError(error.InvalidSitePermissions, encode(.{ .site_permissions_list = .{ .request = 0, .total = 0, .unlisted = 0 } }, &buf));
    // 받는 쪽.
    var one: message_mod.SitePermissionsList = .{ .request = 2, .total = 1, .unlisted = 0, .count = 1 };
    one.entries[0] = .{ .kind = .camera, .setting = .block, .origin = "https://a.test" };
    const len = try encode(.{ .site_permissions_list = one }, &buf);
    const body = prefix_len + common_len;
    var bad = buf;
    bad[body + 13] = 0; // 모르는 종류
    try std.testing.expectError(error.InvalidSitePermissions, decodeExact(bad[0..len]));
    bad = buf;
    bad[body + 14] = 3; // 모르는 결정
    try std.testing.expectError(error.InvalidSitePermissions, decodeExact(bad[0..len]));
    bad = buf;
    bad[body + 12] = message_mod.max_site_permission_entries + 1; // 행 수 상한 넘음
    try std.testing.expectError(error.InvalidSitePermissions, decodeExact(bad[0..len]));
    bad = buf;
    std.mem.writeInt(u32, bad[body + 4 ..][0..4], 0, .big); // total 0 < count 1
    try std.testing.expectError(error.InvalidSitePermissions, decodeExact(bad[0..len]));
    var i: usize = 0;
    while (i < len) : (i += 1) {
        var bit: u8 = 1;
        while (true) : (bit <<= 1) {
            var copy = buf;
            copy[i] ^= bit;
            if (decodeExact(copy[0..len])) |got| switch (got) {
                .site_permissions_list => |v| try fields.checkSitePermissionsList(&v),
                else => {},
            } else |_| {}
            if (bit == 0x80) break;
        }
    }
}

test "P0-2 find: 닫힌 칸은 양쪽에서 거절한다 — 번호 0, 빈 글·상한 + 1, 제어 문자·탭, 잘못된 UTF-8, 차례가 수를 넘음, 일치 없는데 차례, bool 2" {
    var buf: [wire.max_frame_bytes]u8 = undefined;
    const over = @as([wire.max_find_text_bytes + 1]u8, @splat('a'));
    try std.testing.expectError(error.InvalidFind, encode(.{ .find = .{ .browser = 1, .request = 0, .text = "a" } }, &buf));
    try std.testing.expectError(error.InvalidFind, encode(.{ .find = .{ .browser = 1, .request = 1, .text = "" } }, &buf));
    try std.testing.expectError(error.InvalidFind, encode(.{ .find = .{ .browser = 1, .request = 1, .text = &over } }, &buf));
    try std.testing.expectError(error.ControlCharacter, encode(.{ .find = .{ .browser = 1, .request = 1, .text = "a\tb" } }, &buf));
    try std.testing.expectError(error.InvalidUtf8, encode(.{ .find = .{ .browser = 1, .request = 1, .text = "\xff" } }, &buf));
    try std.testing.expectError(error.InvalidBrowserId, encode(.{ .find = .{ .browser = 0, .request = 1, .text = "a" } }, &buf));
    try std.testing.expectError(error.InvalidBrowserId, encode(.{ .find_stop = .{ .browser = 0 } }, &buf));
    try std.testing.expectError(error.InvalidFind, encode(.{ .find_result = .{ .browser = 1, .request = 0, .count = 1, .active = 1, .final = true } }, &buf));
    try std.testing.expectError(error.InvalidFind, encode(.{ .find_result = .{ .browser = 1, .request = 1, .count = 1, .active = 2, .final = true } }, &buf));
    try std.testing.expectError(error.InvalidFind, encode(.{ .find_result = .{ .browser = 1, .request = 1, .count = 0, .active = 1, .final = true } }, &buf));

    // 받는 쪽: 맞는 frame 을 만든 뒤 한 칸씩 망가뜨린다.
    var len = try encode(.{ .find = .{ .browser = 1, .request = 2, .text = "ab" } }, &buf);
    var bad = buf;
    std.mem.writeInt(u32, bad[prefix_len + common_len + 8 ..][0..4], 0, .big); // request 0
    try std.testing.expectError(error.InvalidFind, decodeExact(bad[0..len]));
    bad = buf;
    bad[prefix_len + common_len + 12] = 2; // forward 2
    try std.testing.expectError(error.InvalidBool, decodeExact(bad[0..len]));
    bad = buf;
    bad[len - 1] = 0x01; // 제어 문자
    try std.testing.expectError(error.ControlCharacter, decodeExact(bad[0..len]));
    bad = buf;
    bad[len - 1] = 0xff; // 잘못된 UTF-8
    try std.testing.expectError(error.InvalidUtf8, decodeExact(bad[0..len]));
    bad = buf;
    std.mem.writeInt(u32, bad[prefix_len + common_len + 13 ..][0..4], 0, .big); // 빈 글(길이 0 — 남는 바이트보다 먼저 길이를 본다)
    try std.testing.expectError(error.InvalidFind, decodeExact(bad[0..len]));
    bad = buf;
    std.mem.writeInt(u32, bad[prefix_len + common_len + 13 ..][0..4], wire.max_find_text_bytes + 1, .big); // 상한 + 1(본문을 읽기 전에)
    try std.testing.expectError(error.InvalidFind, decodeExact(bad[0..len]));

    len = try encode(.{ .find_stop = .{ .browser = 1 } }, &buf);
    bad = buf;
    bad[len - 1] = 2; // keep_selection 2
    try std.testing.expectError(error.InvalidBool, decodeExact(bad[0..len]));

    len = try encode(.{ .find_result = .{ .browser = 1, .request = 2, .count = 3, .active = 1, .final = true } }, &buf);
    bad = buf;
    std.mem.writeInt(u32, bad[prefix_len + common_len + 16 ..][0..4], 4, .big); // 차례 4 > 수 3
    try std.testing.expectError(error.InvalidFind, decodeExact(bad[0..len]));
    bad = buf;
    std.mem.writeInt(u32, bad[prefix_len + common_len + 12 ..][0..4], 0, .big); // 수 0, 차례 1
    try std.testing.expectError(error.InvalidFind, decodeExact(bad[0..len]));
    bad = buf;
    std.mem.writeInt(u32, bad[prefix_len + common_len + 8 ..][0..4], 0, .big); // request 0
    try std.testing.expectError(error.InvalidFind, decodeExact(bad[0..len]));
    bad = buf;
    bad[len - 1] = 2; // final 2
    try std.testing.expectError(error.InvalidBool, decodeExact(bad[0..len]));
}

test "DevTools: open, inspect, dock, frame and raise round trip, in their own directions (wire 34)" {
    const o = (try roundTrip(.{ .devtools_open = .{ .browser = 9, .target = 7, .size = test_size } })).devtools_open;
    try std.testing.expect(o.browser == 9 and o.target == 7 and std.meta.eql(o.size, test_size));
    const i = (try roundTrip(.{ .devtools_inspect = .{ .browser = 7, .point = .{ .x = 12, .y = 34 } } })).devtools_inspect;
    try std.testing.expect(i.browser == 7 and i.point.x == 12 and i.point.y == 34);
    const page: message_mod.Rect = .{ .x = 73, .y = 67, .width = 400, .height = 613 };
    const d = (try roundTrip(.{ .devtools_dock = .{ .browser = 9, .docked = true, .page = page } })).devtools_dock;
    try std.testing.expect(d.browser == 9 and d.docked and std.meta.eql(d.page, page));
    try std.testing.expect(!(try roundTrip(.{ .devtools_dock = .{ .browser = 9, .docked = false, .page = page } })).devtools_dock.docked);
    for ([_]Tag{ .devtools_open, .devtools_inspect }) |tag| try std.testing.expectEqual(message_mod.Direction.to_sidecar, tag.direction());
    const f = (try roundTrip(.{ .devtools_frame = .{ .front = 9, .browser = 11 } })).devtools_frame;
    try std.testing.expect(f.front == 9 and f.browser == 11);
    try std.testing.expectEqual(@as(message_mod.BrowserId, 9), (try roundTrip(.{ .devtools_raise = 9 })).devtools_raise);
    for ([_]Tag{ .devtools_dock, .devtools_frame, .devtools_raise }) |tag| try std.testing.expectEqual(message_mod.Direction.to_maru, tag.direction());
    // DevTools 화면이 제 자신에 붙을 수는 없다 — 양쪽에서 거절한다.
    var buf: [64]u8 = undefined;
    try std.testing.expectError(error.InvalidBrowserId, encode(.{ .devtools_open = .{ .browser = 7, .target = 7, .size = test_size } }, &buf));
    const len = try encode(.{ .devtools_open = .{ .browser = 9, .target = 7, .size = test_size } }, &buf);
    buf[11 + 7] = 7; // browser 의 마지막 바이트
    try std.testing.expectError(error.InvalidBrowserId, decodeExact(buf[0..len]));
}

test "printing: the request and the finished job round trip, in their own directions (wire 32)" {
    try std.testing.expectEqual(@as(u64, 7), (try roundTrip(.{ .print = 7 })).print);
    const r = (try roundTrip(.{ .print_ready = .{ .browser = 7, .job = 0x01020304 } })).print_ready;
    try std.testing.expect(r.browser == 7 and r.job == 0x01020304);
    try std.testing.expectEqual(message_mod.Direction.to_sidecar, Tag.print.direction());
    try std.testing.expectEqual(message_mod.Direction.to_maru, Tag.print_ready.direction());
    var buf: [64]u8 = undefined;
    var len = try encode(.{ .print_ready = .{ .browser = 1, .job = 2 } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 19, 'M', 'W', 'E', 'B', 0, 35, 89, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 2 }, buf[0..len]);
    len = try encode(.{ .print = 1 }, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 15, 'M', 'W', 'E', 'B', 0, 35, 145, 0, 0, 0, 0, 0, 0, 0, 1 }, buf[0..len]);
}

test "an unused Cmd+Left/Right notice round trips, flows to maru, and refuses a non-bool direction (wire 31)" {
    try std.testing.expect((try roundTrip(.{ .history_key = .{ .browser = 7, .value = true } })).history_key.value);
    try std.testing.expectEqual(message_mod.Direction.to_maru, Tag.history_key.direction());
    var buf: [64]u8 = undefined;
    const len = try encode(.{ .history_key = .{ .browser = 1, .value = false } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 16, 'M', 'W', 'E', 'B', 0, 35, 88, 0, 0, 0, 0, 0, 0, 0, 1, 0 }, buf[0..len]);
    buf[len - 1] = 2;
    try std.testing.expectError(error.InvalidBool, decodeExact(buf[0..len]));
}

test "P0-2 find: frame 을 한 바이트씩 망가뜨려도 풀기는 무너지지 않고 풀린 값은 닫힌 칸을 지킨다" {
    var buf: [128]u8 = undefined;
    for ([_]Message{
        .{ .find = .{ .browser = 3, .request = 9, .forward = false, .text = "찾기" } },
        .{ .find_stop = .{ .browser = 3, .keep_selection = true } },
        .{ .find_result = .{ .browser = 3, .request = 9, .count = 5, .active = 2, .final = false } },
    }) |m| {
        const len = try encode(m, &buf);
        var i: usize = 0;
        while (i < len) : (i += 1) {
            var bit: u8 = 1;
            while (true) : (bit <<= 1) {
                var copy = buf;
                copy[i] ^= bit;
                if (decodeExact(copy[0..len])) |got| switch (got) {
                    .find => |v| {
                        try std.testing.expect(v.request != 0 and v.text.len > 0 and v.text.len <= wire.max_find_text_bytes);
                        try fields.checkFindText(v.text);
                    },
                    .find_result => |v| try fields.checkFindResult(v),
                    else => {},
                } else |_| {}
                if (bit == 0x80) break;
            }
        }
    }
}

test "drag messages round trip, flow the right way, and refuse empty pieces, bad paths, unused operation bits, a leave with a point and two accepted operations" {
    var buf: [256]u8 = undefined;
    const path = (try roundTrip(.{ .drag_data = .{ .browser = 7, .kind = .path, .bytes = "/Users/me/사진 1.png" } })).drag_data;
    try std.testing.expectEqual(message_mod.DragDataKind.path, path.kind);
    try std.testing.expectEqualStrings("/Users/me/사진 1.png", path.bytes);
    try std.testing.expectEqualStrings("첫\n둘\t셋", (try roundTrip(.{ .drag_data = .{ .browser = 7, .kind = .html, .bytes = "첫\n둘\t셋" } })).drag_data.bytes);
    try std.testing.expectEqualStrings("제목", (try roundTrip(.{ .drag_data = .{ .browser = 7, .kind = .url_title, .bytes = "제목" } })).drag_data.bytes);
    const enter: message_mod.DragTarget = .{ .browser = 7, .kind = .enter, .point = .{ .x = 40, .y = -2 }, .modifiers = .{ .alt = true }, .allowed = message_mod.drag_operation_mask };
    try std.testing.expectEqual(enter, (try roundTrip(.{ .drag_target = enter })).drag_target);
    try std.testing.expectEqual(@as(u32, 1), (try roundTrip(.{ .drag_operation = .{ .browser = 7, .operation = 1 } })).drag_operation.operation);
    try std.testing.expectEqual(@as(u32, 0), (try roundTrip(.{ .drag_operation = .{ .browser = 7, .operation = 0 } })).drag_operation.operation);
    try std.testing.expectEqual(message_mod.Direction.to_sidecar, Tag.drag_data.direction());
    try std.testing.expectEqual(message_mod.Direction.to_sidecar, Tag.drag_target.direction());
    try std.testing.expectEqual(message_mod.Direction.to_maru, Tag.drag_operation.direction());

    try std.testing.expectError(error.InvalidDrag, encode(.{ .drag_data = .{ .browser = 7, .kind = .text, .bytes = "" } }, &buf));
    try std.testing.expectError(error.InvalidPath, encode(.{ .drag_data = .{ .browser = 7, .kind = .path, .bytes = "relative/a" } }, &buf));
    try std.testing.expectError(error.ControlCharacter, encode(.{ .drag_data = .{ .browser = 7, .kind = .path, .bytes = "/a\nb" } }, &buf));
    try std.testing.expectError(error.ControlCharacter, encode(.{ .drag_data = .{ .browser = 7, .kind = .text, .bytes = "a\x1bb" } }, &buf));
    try std.testing.expectError(error.InvalidDrag, encode(.{ .drag_target = .{ .browser = 7, .kind = .over, .allowed = 64 } }, &buf));
    try std.testing.expectError(error.InvalidDrag, encode(.{ .drag_target = .{ .browser = 7, .kind = .leave, .point = .{ .x = 1, .y = 0 } } }, &buf));
    try std.testing.expectError(error.InvalidDrag, encode(.{ .drag_target = .{ .browser = 7, .kind = .leave, .allowed = 1 } }, &buf));
    try std.testing.expectError(error.InvalidDrag, encode(.{ .drag_target = .{ .browser = 7, .kind = .drop, .allowed = 1 } }, &buf));
    try std.testing.expectError(error.InvalidDrag, encode(.{ .drag_operation = .{ .browser = 7, .operation = 1 | 16 } }, &buf));
    try std.testing.expectError(error.InvalidDrag, encode(.{ .drag_operation = .{ .browser = 7, .operation = 64 } }, &buf));
    // 조각 상한: 글은 IME 글 상한, 주소는 URL 상한.
    var big: [max_frame_bytes]u8 = undefined;
    const long = @as([(max_ime_text_bytes + 1)]u8, @splat('a'));
    _ = try encode(.{ .drag_data = .{ .browser = 7, .kind = .text, .bytes = long[0..max_ime_text_bytes] } }, &big);
    try std.testing.expectError(error.TextTooLarge, encode(.{ .drag_data = .{ .browser = 7, .kind = .text, .bytes = &long } }, &big));
    const long_url = ("https://a.b/" ++ @as([(max_url_bytes - 12)]u8, @splat('x'))).*;
    _ = try encode(.{ .drag_data = .{ .browser = 7, .kind = .url, .bytes = &long_url } }, &big);
    // decode 도 같은 규칙: 알 수 없는 종류 바이트.
    const len = try encode(.{ .drag_target = .{ .browser = 7, .kind = .over, .point = .{ .x = 1, .y = 1 }, .allowed = 1 } }, &buf);
    const body = len - (8 + 1 + 8 + 2 + 4 + 4);
    buf[body + 8] = 9;
    try std.testing.expectError(error.UnknownDragKind, decodeExact(buf[0..len]));
}

test "drag-out messages round trip, flow the right way, and refuse drag 0, unused bits, a source outside enter, an image hotspot without an image and two operations" {
    var buf: [256]u8 = undefined;
    const out: message_mod.DragOut = .{ .browser = 7, .drag = 3, .allowed = 1 | 16, .point = .{ .x = 40, .y = -2 }, .hotspot = .{ .x = 60, .y = 25 }, .image_width = 120, .image_height = 50 };
    try std.testing.expectEqual(out, (try roundTrip(.{ .drag_out = out })).drag_out);
    const piece = (try roundTrip(.{ .drag_out_data = .{ .browser = 7, .drag = 3, .kind = .image_png, .bytes = "\x89PNG\r\n\x1a\n\x00" } })).drag_out_data;
    try std.testing.expectEqualStrings("\x89PNG\r\n\x1a\n\x00", piece.bytes); // 그림은 바이트 그대로(제어·NUL 포함)
    try std.testing.expectEqualStrings("첫\n둘", (try roundTrip(.{ .drag_out_data = .{ .browser = 7, .drag = 3, .kind = .text, .bytes = "첫\n둘" } })).drag_out_data.bytes);
    // W6d③: 파일 이름은 대화상자 글 규칙(제어 문자 거절), 파일 내용은 바이트 그대로.
    try std.testing.expectEqualStrings("고양이.png", (try roundTrip(.{ .drag_out_data = .{ .browser = 7, .drag = 3, .kind = .file_name, .bytes = "고양이.png" } })).drag_out_data.bytes);
    try std.testing.expectEqualStrings("\x00\x01\xff", (try roundTrip(.{ .drag_out_data = .{ .browser = 7, .drag = 3, .kind = .file_contents, .bytes = "\x00\x01\xff" } })).drag_out_data.bytes);
    try std.testing.expectError(error.ControlCharacter, encode(.{ .drag_out_data = .{ .browser = 7, .drag = 3, .kind = .file_name, .bytes = "a\x1b.png" } }, &buf));
    // 파일 내용은 청할 때만 — 청하기와 끝, 크기 상한·실패면 0.
    try std.testing.expectEqual(@as(u32, 9), (try roundTrip(.{ .drag_file_request = .{ .browser = 7, .drag = 9 } })).drag_file_request.drag);
    const ready: message_mod.DragFileReady = .{ .browser = 7, .drag = 9, .size = 122, .ok = true };
    try std.testing.expectEqual(ready, (try roundTrip(.{ .drag_file_ready = ready })).drag_file_ready);
    try std.testing.expectEqual(message_mod.Direction.to_sidecar, Tag.drag_file_request.direction());
    try std.testing.expectEqual(message_mod.Direction.to_maru, Tag.drag_file_ready.direction());
    try std.testing.expectError(error.InvalidDrag, encode(.{ .drag_file_request = .{ .browser = 7, .drag = 0 } }, &buf));
    try std.testing.expectError(error.InvalidDrag, encode(.{ .drag_file_ready = .{ .browser = 7, .drag = 9, .size = 3, .ok = false } }, &buf));
    try std.testing.expectError(error.InvalidDrag, encode(.{ .drag_file_ready = .{ .browser = 7, .drag = 9, .size = message_mod.max_drag_file_bytes + 1, .ok = true } }, &buf));
    try std.testing.expectError(error.InvalidDrag, encode(.{ .drag_out = .{ .browser = 7, .drag = 1, .allowed = 1, .point = .{ .x = 0, .y = 0 }, .file_size = message_mod.max_drag_file_bytes + 1 } }, &buf));
    const end: message_mod.DragSourceEnd = .{ .browser = 7, .drag = 3, .point = .{ .x = -1, .y = 900 }, .operation = 16 };
    try std.testing.expectEqual(end, (try roundTrip(.{ .drag_source_end = end })).drag_source_end);
    const enter: message_mod.DragTarget = .{ .browser = 7, .kind = .enter, .point = .{ .x = 1, .y = 2 }, .allowed = 1, .source = 3 };
    try std.testing.expectEqual(enter, (try roundTrip(.{ .drag_target = enter })).drag_target);
    try std.testing.expectEqual(message_mod.Direction.to_maru, Tag.drag_out.direction());
    try std.testing.expectEqual(message_mod.Direction.to_maru, Tag.drag_out_data.direction());
    try std.testing.expectEqual(message_mod.Direction.to_sidecar, Tag.drag_source_end.direction());

    try std.testing.expectError(error.InvalidDrag, encode(.{ .drag_out = .{ .browser = 7, .drag = 0, .allowed = 1, .point = .{ .x = 0, .y = 0 } } }, &buf));
    try std.testing.expectError(error.InvalidDrag, encode(.{ .drag_out = .{ .browser = 7, .drag = 1, .allowed = 64, .point = .{ .x = 0, .y = 0 } } }, &buf));
    try std.testing.expectError(error.InvalidDrag, encode(.{ .drag_out = .{ .browser = 7, .drag = 1, .allowed = 1, .point = .{ .x = 0, .y = 0 }, .hotspot = .{ .x = 1, .y = 0 } } }, &buf));
    try std.testing.expectError(error.InvalidDrag, encode(.{ .drag_out = .{ .browser = 7, .drag = 1, .allowed = 1, .point = .{ .x = 0, .y = 0 }, .image_width = 4 } }, &buf));
    try std.testing.expectError(error.InvalidDrag, encode(.{ .drag_out_data = .{ .browser = 7, .drag = 0, .kind = .text, .bytes = "a" } }, &buf));
    try std.testing.expectError(error.InvalidDrag, encode(.{ .drag_out_data = .{ .browser = 7, .drag = 1, .kind = .image_png, .bytes = "" } }, &buf));
    try std.testing.expectError(error.ControlCharacter, encode(.{ .drag_out_data = .{ .browser = 7, .drag = 1, .kind = .text, .bytes = "a\x1b" } }, &buf));
    try std.testing.expectError(error.InvalidDrag, encode(.{ .drag_source_end = .{ .browser = 7, .drag = 0, .point = .{ .x = 0, .y = 0 }, .operation = 0 } }, &buf));
    try std.testing.expectError(error.InvalidDrag, encode(.{ .drag_source_end = .{ .browser = 7, .drag = 1, .point = .{ .x = 0, .y = 0 }, .operation = 3 } }, &buf));
    try std.testing.expectError(error.InvalidDrag, encode(.{ .drag_target = .{ .browser = 7, .kind = .over, .source = 3 } }, &buf));
    var big: [max_frame_bytes]u8 = undefined;
    const long = @as([(max_ime_text_bytes + 1)]u8, @splat(0));
    _ = try encode(.{ .drag_out_data = .{ .browser = 7, .drag = 1, .kind = .image_png, .bytes = long[0..max_ime_text_bytes] } }, &big);
    try std.testing.expectError(error.TextTooLarge, encode(.{ .drag_out_data = .{ .browser = 7, .drag = 1, .kind = .image_png, .bytes = &long } }, &big));
}

test "context menu messages round trip, flow both ways, and refuse menu 0, reserved bits, unpaired bits and a selection flag that disagrees with the text" {
    const shown: message_mod.ContextMenu = .{ .browser = 7, .menu = 3, .point = .{ .x = 40, .y = -2 }, .flags = .{ .selection = true, .selection_truncated = true, .editable = true, .can_paste = true, .can_go_back = true }, .selection = "첫\n둘\t셋" };
    const back = (try roundTrip(.{ .context_menu = shown })).context_menu;
    try std.testing.expectEqual(shown.menu, back.menu);
    try std.testing.expectEqual(shown.point, back.point);
    try std.testing.expectEqual(shown.flags, back.flags);
    try std.testing.expectEqualStrings(shown.selection, back.selection);
    try std.testing.expectEqual(message_mod.ContextMenuCommandKind.paste_and_match_style, (try roundTrip(.{ .context_menu_command = .{ .browser = 7, .menu = 3, .command = .paste_and_match_style } })).context_menu_command.command);
    try std.testing.expectEqual(@as(u32, 3), (try roundTrip(.{ .context_menu_closed = .{ .browser = 7, .menu = 3 } })).context_menu_closed.menu);
    try std.testing.expectEqual(message_mod.Direction.to_maru, Tag.context_menu.direction());
    try std.testing.expectEqual(message_mod.Direction.to_maru, Tag.context_menu_closed.direction());
    try std.testing.expectEqual(message_mod.Direction.to_sidecar, Tag.context_menu_command.direction());
    var buf: [256]u8 = undefined;
    var bad = shown;
    bad.menu = 0;
    try std.testing.expectError(error.InvalidContextMenu, encode(.{ .context_menu = bad }, &buf));
    bad = shown;
    bad.flags.link = false;
    bad.flags.link_openable = true;
    try std.testing.expectError(error.InvalidContextMenu, encode(.{ .context_menu = bad }, &buf));
    try std.testing.expectError(error.InvalidContextMenu, encode(.{ .context_menu = .{ .browser = 7, .menu = 1, .point = .{ .x = 0, .y = 0 }, .flags = .{ .image_loaded = true } } }, &buf));
    try std.testing.expectError(error.InvalidContextMenu, encode(.{ .context_menu = .{ .browser = 7, .menu = 1, .point = .{ .x = 0, .y = 0 }, .flags = .{ .selection_truncated = true } } }, &buf));
    try std.testing.expectError(error.InvalidContextMenu, encode(.{ .context_menu = .{ .browser = 7, .menu = 1, .point = .{ .x = 0, .y = 0 }, .flags = .{ .selection = true } } }, &buf));
    try std.testing.expectError(error.InvalidContextMenu, encode(.{ .context_menu = .{ .browser = 7, .menu = 1, .point = .{ .x = 0, .y = 0 }, .flags = .{}, .selection = "x" } }, &buf));
    try std.testing.expectError(error.ControlCharacter, encode(.{ .context_menu = .{ .browser = 7, .menu = 1, .point = .{ .x = 0, .y = 0 }, .flags = .{ .selection = true }, .selection = "a\x1bb" } }, &buf));
    try std.testing.expectError(error.InvalidContextMenu, encode(.{ .context_menu_closed = .{ .browser = 7, .menu = 0 } }, &buf));
    try std.testing.expectError(error.InvalidContextMenu, encode(.{ .context_menu_command = .{ .browser = 7, .menu = 0, .command = .cancel } }, &buf));
    // 손으로 만든 frame — 모르는 명령, 쓰지 않는 비트(디코더도 거절한다).
    const command_len = try encode(.{ .context_menu_command = .{ .browser = 7, .menu = 3, .command = .copy_image } }, &buf);
    buf[command_len - 1] = 22; // 21(`copy_media_frame`)이 마지막이다
    try std.testing.expectError(error.UnknownContextMenuCommand, decodeExact(buf[0..command_len]));
    const menu_len = try encode(.{ .context_menu = .{ .browser = 7, .menu = 3, .point = .{ .x = 0, .y = 0 }, .flags = .{} } }, &buf);
    buf[menu_len - 6] = 0x80; // flags(u32, 빅엔디언) 15 번 `link_openable` 만 — 링크가 아닌데 열 수 있다(뒤는 글 길이 u32)
    try std.testing.expectError(error.InvalidContextMenu, decodeExact(buf[0..menu_len]));
    buf[menu_len - 6] = 0;
    buf[menu_len - 7] = 0x01; // 16 번 `image_openable` 만 — 이미지가 아닌데 열 수 있다(W6h①)
    try std.testing.expectError(error.InvalidContextMenu, decodeExact(buf[0..menu_len]));
    buf[menu_len - 7] = 0;
    for ([_]u8{ 0x02, 0x04 }) |bit| { // 25 번 `media_frame` 만 — 동영상이 아닌데 프레임, 쓰지 않는 26 번
        buf[menu_len - 8] = bit;
        try std.testing.expectError(error.InvalidContextMenu, decodeExact(buf[0..menu_len]));
    }
    buf[menu_len - 8] = 0;
    // W6h②: 미디어 표지 — 미디어가 아닌데 동영상, 동영상이자 오디오, 동영상·오디오 없이 연속 재생은 거절한다.
    try std.testing.expectError(error.InvalidContextMenu, encode(.{ .context_menu = .{ .browser = 7, .menu = 1, .point = .{ .x = 0, .y = 0 }, .flags = .{ .media_video = true } } }, &buf));
    try std.testing.expectError(error.InvalidContextMenu, encode(.{ .context_menu = .{ .browser = 7, .menu = 1, .point = .{ .x = 0, .y = 0 }, .flags = .{ .media = true, .media_video = true, .media_audio = true } } }, &buf));
    try std.testing.expectError(error.InvalidContextMenu, encode(.{ .context_menu = .{ .browser = 7, .menu = 1, .point = .{ .x = 0, .y = 0 }, .flags = .{ .media = true, .media_can_loop = true } } }, &buf));
    try std.testing.expectError(error.InvalidContextMenu, encode(.{ .context_menu = .{ .browser = 7, .menu = 1, .point = .{ .x = 0, .y = 0 }, .flags = .{ .media = true, .media_audio = true, .media_frame = true } } }, &buf)); // 오디오에는 프레임이 없다
    const video_menu = (try roundTrip(.{ .context_menu = .{ .browser = 7, .menu = 5, .point = .{ .x = 0, .y = 0 }, .flags = .{ .media = true, .media_video = true, .media_frame = true } } })).context_menu;
    try std.testing.expect(video_menu.flags.media_frame and message_mod.contextMenuAllows(video_menu.flags, .copy_media_frame));
    try std.testing.expectEqual(message_mod.ContextMenuCommandKind.copy_media_frame, (try roundTrip(.{ .context_menu_command = .{ .browser = 7, .menu = 5, .command = .copy_media_frame } })).context_menu_command.command);
    const media_menu = (try roundTrip(.{ .context_menu = .{ .browser = 7, .menu = 5, .point = .{ .x = 0, .y = 0 }, .flags = .{ .media = true, .media_audio = true, .media_loop = true, .media_can_loop = true, .media_controls = true, .media_openable = true, .media_copyable = true } } })).context_menu;
    try std.testing.expect(media_menu.flags.media_audio and media_menu.flags.media_loop and media_menu.flags.media_copyable and !media_menu.flags.media_video);
    try std.testing.expectEqual(message_mod.ContextMenuCommandKind.copy_media_address, (try roundTrip(.{ .context_menu_command = .{ .browser = 7, .menu = 5, .command = .copy_media_address } })).context_menu_command.command);
    _ = try decodeExact(buf[0..menu_len]);
    const image_menu = (try roundTrip(.{ .context_menu = .{ .browser = 7, .menu = 4, .point = .{ .x = 0, .y = 0 }, .flags = .{ .image = true, .image_openable = true } } })).context_menu;
    try std.testing.expect(image_menu.flags.image_openable);
    try std.testing.expectEqual(message_mod.ContextMenuCommandKind.open_image_new_tab, (try roundTrip(.{ .context_menu_command = .{ .browser = 7, .menu = 4, .command = .open_image_new_tab } })).context_menu_command.command);
}

test "open_tab round-trips with its placement, flows to maru, and refuses an empty url, a control character or an unknown placement" {
    const value: message_mod.OpenTab = .{ .browser = 7, .placement = .background, .url = "https://a.example/새?q=1" };
    const back = (try roundTrip(.{ .open_tab = value })).open_tab;
    try std.testing.expectEqual(value.browser, back.browser);
    try std.testing.expectEqual(value.placement, back.placement);
    try std.testing.expectEqualStrings(value.url, back.url);
    try std.testing.expectEqual(message_mod.NewTabPlacement.foreground, (try roundTrip(.{ .open_tab = .{ .browser = 7, .placement = .foreground, .url = "http://b/" } })).open_tab.placement);
    try std.testing.expectEqual(message_mod.Direction.to_maru, Tag.open_tab.direction());
    var buf: [256]u8 = undefined;
    try std.testing.expectError(error.EmptyUrl, encode(.{ .open_tab = .{ .browser = 7, .placement = .foreground, .url = "" } }, &buf));
    try std.testing.expectError(error.ControlCharacter, encode(.{ .open_tab = .{ .browser = 7, .placement = .foreground, .url = "https://x/\x1b[2J" } }, &buf));
    const len = try encode(.{ .open_tab = .{ .browser = 7, .placement = .foreground, .url = "http://b/" } }, &buf);
    buf[prefix_len + common_len + 8] = 3; // browser 뒤 자리 바이트
    try std.testing.expectError(error.UnknownNewTabPlacement, decodeExact(buf[0..len]));
    try std.testing.expectEqual(message_mod.NewTabPlacement.new_window, (try roundTrip(.{ .open_tab = .{ .browser = 7, .placement = .new_window, .url = "http://b/" } })).open_tab.placement);
}

test "popup_reserve and popup_created round-trip, flow the right way, and refuse a zero id, a popup that is its own opener or an unknown placement" {
    try std.testing.expectEqual(@as(u64, 9), (try roundTrip(.{ .popup_reserve = .{ .browser = 9 } })).popup_reserve.browser);
    const created: message_mod.PopupCreated = .{ .opener = 3, .browser = 9, .placement = .background, .url = "https://a.example/login" };
    const back = (try roundTrip(.{ .popup_created = created })).popup_created;
    try std.testing.expectEqual(created.opener, back.opener);
    try std.testing.expectEqual(created.browser, back.browser);
    try std.testing.expectEqual(created.placement, back.placement);
    try std.testing.expectEqualStrings(created.url, back.url);
    try std.testing.expectEqual(message_mod.Direction.to_sidecar, Tag.popup_reserve.direction());
    try std.testing.expectEqual(message_mod.Direction.to_maru, Tag.popup_created.direction());
    var buf: [256]u8 = undefined;
    try std.testing.expectError(error.InvalidBrowserId, encode(.{ .popup_reserve = .{ .browser = 0 } }, &buf));
    try std.testing.expectError(error.InvalidPopupAdopt, encode(.{ .popup_created = .{ .opener = 9, .browser = 9, .placement = .foreground, .url = "about:blank" } }, &buf));
    try std.testing.expectError(error.EmptyUrl, encode(.{ .popup_created = .{ .opener = 3, .browser = 9, .placement = .foreground, .url = "" } }, &buf));
    try std.testing.expectError(error.InvalidPopupAdopt, encode(.{ .popup_created = .{ .opener = 3, .browser = 9, .placement = .new_window, .url = "about:blank" } }, &buf));
    var len = try encode(.{ .popup_created = .{ .opener = 3, .browser = 9, .placement = .foreground, .url = "about:blank" } }, &buf);
    buf[prefix_len + common_len + 16] = 3; // 두 번호 뒤 자리 바이트
    try std.testing.expectError(error.UnknownNewTabPlacement, decodeExact(buf[0..len]));
    buf[prefix_len + common_len + 16] = 2; // 새 창 자리 — 이어 받은 팝업은 새 창이 아니다(W6h①)
    try std.testing.expectError(error.InvalidPopupAdopt, decodeExact(buf[0..len]));
    // 손으로 만든 frame — 같은 번호.
    len = try encode(.{ .popup_created = .{ .opener = 3, .browser = 9, .placement = .foreground, .url = "about:blank" } }, &buf);
    std.mem.writeInt(u64, buf[prefix_len + common_len + 8 ..][0..8], 3, .big);
    try std.testing.expectError(error.InvalidPopupAdopt, decodeExact(buf[0..len]));
}

test "popup_changed round-trips, flows to maru, a hidden popup carries an all-zero rect and generation, a shown one a generation" {
    const shown: message_mod.PopupChanged = .{ .browser = 7, .visible = true, .bounds = .{ .x = 10, .y = 40, .width = 200, .height = 134 }, .first_generation = 3 };
    try std.testing.expectEqual(shown, (try roundTrip(.{ .popup_changed = shown })).popup_changed);
    const hidden: message_mod.PopupChanged = .{ .browser = 7, .visible = false };
    try std.testing.expectEqual(hidden, (try roundTrip(.{ .popup_changed = hidden })).popup_changed);
    try std.testing.expectEqual(message_mod.Direction.to_maru, Tag.popup_changed.direction());

    // 닫힌 팝업에 사각형이 실리면 보내지도 받지도 않는다(닫힌 필드).
    var buf: [128]u8 = undefined;
    try std.testing.expectError(error.InvalidPopup, encode(.{ .popup_changed = .{ .browser = 7, .visible = false, .bounds = .{ .x = 0, .y = 0, .width = 1, .height = 0 } } }, &buf));
    try std.testing.expectError(error.InvalidPopup, encode(.{ .popup_changed = .{ .browser = 7, .visible = false, .first_generation = 1 } }, &buf));
    try std.testing.expectError(error.InvalidPopup, encode(.{ .popup_changed = .{ .browser = 7, .visible = true, .bounds = shown.bounds } }, &buf));
    try std.testing.expectError(error.InvalidPopup, encode(.{ .popup_changed = .{ .browser = 7, .visible = true, .bounds = .{ .x = 10, .y = 40, .width = 0, .height = 134 }, .first_generation = 1 } }, &buf));
    const len = try encode(.{ .popup_changed = shown }, &buf);
    // 보임 바이트(브라우저 8 바이트 뒤)를 0 으로 — 사각형은 그대로인 닫힌 팝업이 된다.
    buf[prefix_len + common_len + 8] = 0;
    try std.testing.expectError(error.InvalidPopup, decodeExact(buf[0..len]));
}

test "input directions: commands go to the sidecar, cursor and ime range come back" {
    inline for (.{ Tag.mouse, Tag.wheel, Tag.key, Tag.ime_set_composition, Tag.ime_commit_text, Tag.ime_finish_composing, Tag.ime_cancel_composition, Tag.edit_command, Tag.capture_lost }) |tag|
        try std.testing.expectEqual(message_mod.Direction.to_sidecar, tag.direction());
    try std.testing.expectEqual(message_mod.Direction.to_maru, Tag.cursor_changed.direction());
    try std.testing.expectEqual(message_mod.Direction.to_maru, Tag.ime_range.direction());
}

test "input closed fields fail closed both ways" {
    var buf: [256]u8 = undefined;
    const body = prefix_len + common_len;
    const extent = message_mod.max_pointer_extent;

    // 정의되지 않은 수식자 비트.
    var bad_modifiers: message_mod.Modifiers = .{};
    bad_modifiers._reserved = 1;
    try std.testing.expectError(error.InvalidModifiers, encode(.{ .wheel = .{ .browser = 1, .point = .{ .x = 0, .y = 0 }, .delta_x = 0, .delta_y = 0, .modifiers = bad_modifiers } }, &buf));
    var len = try encode(.{ .key = .{ .browser = 1, .kind = .up } }, &buf);
    buf[body + 8 + 1] = 0x80; // 수식자 u16 의 높은 바이트 — 예약 비트
    try std.testing.expectError(error.InvalidModifiers, decodeExact(buf[0..len]));

    // 좌표·스크롤 양 상한(절댓값) — 경계는 받고 하나 넘으면 거절.
    _ = try encode(.{ .mouse = .{ .browser = 1, .kind = .move, .point = .{ .x = -extent, .y = extent } } }, &buf);
    try std.testing.expectError(error.InvalidCoordinate, encode(.{ .mouse = .{ .browser = 1, .kind = .move, .point = .{ .x = extent + 1, .y = 0 } } }, &buf));
    try std.testing.expectError(error.InvalidCoordinate, encode(.{ .wheel = .{ .browser = 1, .point = .{ .x = 0, .y = 0 }, .delta_x = 0, .delta_y = -extent - 1 } }, &buf));
    len = try encode(.{ .mouse = .{ .browser = 1, .kind = .move, .point = .{ .x = 0, .y = 0 } } }, &buf);
    std.mem.writeInt(i32, buf[body + 10 ..][0..4], std.math.minInt(i32), .big); // @abs 넘침 없이 거절
    try std.testing.expectError(error.InvalidCoordinate, decodeExact(buf[0..len]));

    // 클릭 수: down·up 은 1 이상(네 번 이상도 — macOS clickCount 그대로), move·leave 는 0.
    try std.testing.expectError(error.InvalidClickCount, encode(.{ .mouse = .{ .browser = 1, .kind = .down, .point = .{ .x = 0, .y = 0 } } }, &buf));
    try std.testing.expectError(error.InvalidClickCount, encode(.{ .mouse = .{ .browser = 1, .kind = .leave, .point = .{ .x = 0, .y = 0 }, .click_count = 1 } }, &buf));
    _ = try encode(.{ .mouse = .{ .browser = 1, .kind = .down, .point = .{ .x = 0, .y = 0 }, .click_count = 4 } }, &buf);
    len = try encode(.{ .mouse = .{ .browser = 1, .kind = .up, .point = .{ .x = 0, .y = 0 }, .click_count = 3 } }, &buf);
    buf[len - 1] = 0;
    try std.testing.expectError(error.InvalidClickCount, decodeExact(buf[0..len]));
    len = try encode(.{ .mouse = .{ .browser = 1, .kind = .move, .point = .{ .x = 0, .y = 0 } } }, &buf);
    buf[len - 1] = 1;
    try std.testing.expectError(error.InvalidClickCount, decodeExact(buf[0..len]));

    // 닫힌 enum.
    len = try encode(.{ .mouse = .{ .browser = 1, .kind = .move, .point = .{ .x = 0, .y = 0 } } }, &buf);
    var bad = buf;
    bad[body + 8] = 4;
    try std.testing.expectError(error.UnknownMouseKind, decodeExact(bad[0..len]));
    bad = buf;
    bad[body + 9] = 3;
    try std.testing.expectError(error.UnknownMouseButton, decodeExact(bad[0..len]));
    len = try encode(.{ .key = .{ .browser = 1, .kind = .char } }, &buf);
    buf[body + 8] = 4;
    try std.testing.expectError(error.UnknownKeyKind, decodeExact(buf[0..len]));
    len = try encode(.{ .edit_command = .{ .browser = 1, .command = .undo } }, &buf);
    buf[body + 8] = 8;
    try std.testing.expectError(error.UnknownEditCommand, decodeExact(buf[0..len]));
    len = try encode(.{ .cursor_changed = .{ .browser = 1, .cursor = .arrow } }, &buf);
    buf[body + 8] = 17;
    try std.testing.expectError(error.UnknownCursor, decodeExact(buf[0..len]));

    // 범위: 거꾸로·상한 밖은 거절, 「없음」은 받는다.
    try std.testing.expectError(error.InvalidRange, encode(.{ .ime_commit_text = .{ .browser = 1, .text = "a", .replacement = .{ .start = 2, .end = 1 } } }, &buf));
    try std.testing.expectError(error.InvalidRange, encode(.{ .ime_set_composition = .{ .browser = 1, .text = "a", .selection = .{ .start = 0, .end = max_ime_text_bytes + 1 } } }, &buf));
    // 바꿀 범위는 입력칸 전체 글 안의 위치라 글 상한과 무관하다(5000 자 입력칸 끝) — 반쪽 「없음」은 거절.
    _ = try encode(.{ .ime_commit_text = .{ .browser = 1, .text = "a", .replacement = .{ .start = 5000, .end = 5000 } } }, &buf);
    _ = try encode(.{ .ime_set_composition = .{ .browser = 1, .text = "a", .replacement = .{ .start = 70_000, .end = 70_002 } } }, &buf);
    try std.testing.expectError(error.InvalidRange, encode(.{ .ime_commit_text = .{ .browser = 1, .text = "a", .replacement = .{ .start = 3, .end = std.math.maxInt(u32) } } }, &buf));
    len = try encode(.{ .ime_set_composition = .{ .browser = 1, .text = "a" } }, &buf);
    std.mem.writeInt(u32, buf[body + 8 ..][0..4], 5, .big); // 「없음」의 한쪽만 바꿔 start 5 > end maxInt 아님 → 상한 밖
    try std.testing.expectError(error.InvalidRange, decodeExact(buf[0..len]));

    // IME 글: 탭·줄바꿈(받아쓰기)은 받고 다른 제어 문자는 거절한다. 상한은 제목보다 크다.
    try std.testing.expectError(error.ControlCharacter, encode(.{ .ime_commit_text = .{ .browser = 1, .text = "a\x1b" } }, &buf));
    try std.testing.expectEqualStrings("줄\n바꿈\t탭\r", (try roundTrip(.{ .ime_commit_text = .{ .browser = 1, .text = "줄\n바꿈\t탭\r" } })).ime_commit_text.text);
    const long_ime = @as([(max_ime_text_bytes + 1)]u8, @splat('a'));
    _ = try roundTrip(.{ .ime_commit_text = .{ .browser = 1, .text = long_ime[0..max_ime_text_bytes] } });
    var big: [max_frame_bytes]u8 = undefined;
    try std.testing.expectError(error.TextTooLarge, encode(.{ .ime_commit_text = .{ .browser = 1, .text = &long_ime } }, &big));

    // 사각형 크기 상한.
    try std.testing.expectError(error.InvalidCoordinate, encode(.{ .ime_range = .{ .browser = 1, .bounds = .{ .x = 0, .y = 0, .width = @as(u32, @intCast(extent)) + 1, .height = 1 } } }, &buf));
}

test "W9-0b JSON 중첩 깊이 — 문자열 안 괄호는 세지 않는다" {
    try std.testing.expect(fields.jsonDepthWithin("{\"a\":[1,{\"b\":2}]}", 3));
    try std.testing.expect(!fields.jsonDepthWithin("{\"a\":[1,{\"b\":2}]}", 2));
    try std.testing.expect(fields.jsonDepthWithin("{\"a\":\"[[[[\\\"{{{\"}", 1));
    const deep = array_repeat.repeat("[", 65) ++ array_repeat.repeat("]", 65);
    try std.testing.expect(!fields.jsonDepthWithin("{\"a\":" ++ deep ++ "}", message_mod.max_devtools_params_depth));
    try std.testing.expect(fields.jsonDepthWithin("{\"a\":" ++ array_repeat.repeat("[", 63) ++ array_repeat.repeat("]", 63) ++ "}", message_mod.max_devtools_params_depth));
}

test "wire 30: DevTools 호출의 frame — 빈 글(root)·16 진 글자 왕복, 16 진이 아니거나(따옴표로 JSON 모양 바꾸기) 64 자를 넘으면 양쪽에서 거절" {
    var buf: [max_frame_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("", (try roundTrip(.{ .devtools_call = .{ .browser = 7, .call = 3, .method = "DOM.describeNode", .params_size = 2 } })).devtools_call.frame);
    const fid = "6045B1B385E663364197CB13D3B64815";
    const got = (try roundTrip(.{ .devtools_call = .{ .browser = 7, .call = 3, .method = "DOM.describeNode", .params_size = 2, .frame = fid } })).devtools_call;
    try std.testing.expectEqualStrings(fid, got.frame);
    try std.testing.expectEqual(@as(u32, 2), got.params_size);
    const long: [message_mod.max_devtools_frame_bytes + 1]u8 = @splat('A');
    for ([_][]const u8{ "AB\"", "AB CD", "g1", &long }) |bad|
        try std.testing.expectError(error.InvalidDevtools, encode(.{ .devtools_call = .{ .browser = 7, .call = 3, .method = "A.b", .params_size = 0, .frame = bad } }, &buf));
    // 디코더도 — 16 진이 아닌 글자를 심은 frame.
    const len = try encode(.{ .devtools_call = .{ .browser = 7, .call = 3, .method = "A.b", .params_size = 0, .frame = "ABCD" } }, &buf);
    var bad = buf;
    bad[len - 2] = '"';
    try std.testing.expectError(error.InvalidDevtools, decodeExact(bad[0..len]));
    // 바이트 배치 골든 — params_size 뒤에 frame 길이(u8)와 글자(root 면 길이 0 뿐).
    const l1 = try encode(.{ .devtools_call = .{ .browser = 7, .call = 3, .method = "A.b", .params_size = 2, .frame = "AB" } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 30, 'M', 'W', 'E', 'B', 0, 35, 131, 0, 0, 0, 0, 0, 0, 0, 7, 0, 0, 0, 3, 3, 'A', '.', 'b', 0, 0, 0, 2, 2, 'A', 'B' }, buf[0..l1]);
    const l0 = try encode(.{ .devtools_call = .{ .browser = 7, .call = 3, .method = "A.b", .params_size = 2 } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 28, 'M', 'W', 'E', 'B', 0, 35, 131, 0, 0, 0, 0, 0, 0, 0, 7, 0, 0, 0, 3, 3, 'A', '.', 'b', 0, 0, 0, 2, 0 }, buf[0..l0]);
}

test "W9-0b DevTools 호출: 왕복과 닫힌 필드" {
    var buf: [max_frame_bytes]u8 = undefined;
    const call = (try roundTrip(.{ .devtools_call = .{ .browser = 7, .call = 3, .method = "Runtime.evaluate", .params_size = 21 } })).devtools_call;
    try std.testing.expectEqualStrings("Runtime.evaluate", call.method);
    try std.testing.expectEqual(@as(u32, 21), call.params_size);
    try std.testing.expectEqual(message_mod.Direction.to_sidecar, Tag.devtools_call.direction());
    try std.testing.expectEqual(message_mod.Direction.to_sidecar, Tag.devtools_call_data.direction());
    try std.testing.expectEqual(message_mod.Direction.to_maru, Tag.devtools_result_data.direction());
    try std.testing.expectEqual(message_mod.Direction.to_maru, Tag.devtools_result.direction());
    // 조각은 바이트 그대로(제어 문자·NUL 도 — JSON 검사는 다 모은 쪽이 한다), 조각 상한까지.
    const full: [message_mod.devtools_chunk_bytes]u8 = @splat(0x01);
    try std.testing.expectEqual(full.len, (try roundTrip(.{ .devtools_result_data = .{ .browser = 7, .call = 3, .bytes = &full } })).devtools_result_data.bytes.len);
    try std.testing.expectEqualStrings("{\"a\":\"\x00\"}", (try roundTrip(.{ .devtools_call_data = .{ .browser = 7, .call = 3, .bytes = "{\"a\":\"\x00\"}" } })).devtools_call_data.bytes);
    const done: message_mod.DevtoolsResult = .{ .browser = 7, .call = 3, .status = .cdp_error, .size = 99 };
    try std.testing.expectEqual(done, (try roundTrip(.{ .devtools_result = done })).devtools_result);
    // 닫힌 필드.
    const over: [message_mod.devtools_chunk_bytes + 1]u8 = @splat(0x01);
    try std.testing.expectError(error.InvalidDevtools, encode(.{ .devtools_result_data = .{ .browser = 7, .call = 3, .bytes = &over } }, &buf));
    try std.testing.expectError(error.InvalidDevtools, encode(.{ .devtools_call_data = .{ .browser = 7, .call = 3, .bytes = "" } }, &buf));
    try std.testing.expectError(error.InvalidDevtools, encode(.{ .devtools_call_data = .{ .browser = 7, .call = 0, .bytes = "{}" } }, &buf));
    for ([_][]const u8{ "", ".a", "a.", "Runtime.evaluate\"", "a b", "a,\"x\":1" }) |bad| {
        try std.testing.expectError(error.InvalidDevtools, encode(.{ .devtools_call = .{ .browser = 7, .call = 3, .method = bad, .params_size = 0 } }, &buf));
    }
    const long_method: [message_mod.max_devtools_method_bytes + 1]u8 = @splat('a');
    try std.testing.expectError(error.InvalidDevtools, encode(.{ .devtools_call = .{ .browser = 7, .call = 3, .method = &long_method, .params_size = 0 } }, &buf));
    try std.testing.expectError(error.InvalidDevtools, encode(.{ .devtools_call = .{ .browser = 7, .call = 3, .method = "A.b", .params_size = message_mod.max_devtools_params_bytes + 1 } }, &buf));
    try std.testing.expectError(error.InvalidDevtools, encode(.{ .devtools_result = .{ .browser = 7, .call = 3, .status = .detached, .size = 1 } }, &buf));
    try std.testing.expectError(error.InvalidDevtools, encode(.{ .devtools_result = .{ .browser = 7, .call = 3, .status = .ok, .size = message_mod.max_devtools_result_bytes + 1 } }, &buf));
    // 디코더도 같은 규칙 — 조각 길이를 본문보다 먼저 본다.
    const len = try encode(.{ .devtools_result_data = .{ .browser = 7, .call = 3, .bytes = "ab" } }, &buf);
    var bad = buf;
    std.mem.writeInt(u32, bad[len - 6 ..][0..4], message_mod.devtools_chunk_bytes + 1, .big);
    try std.testing.expectError(error.InvalidDevtools, decodeExact(bad[0..len]));
    bad = buf;
    bad[len - 6] = 0xFF; // 길이의 첫 바이트 — 본문을 읽기 전에 거절한다
    try std.testing.expectError(error.InvalidDevtools, decodeExact(bad[0..len]));
}

test "every single-byte corruption of input frames decodes to valid fields or errors" {
    // 입력·대화상자 tag 모두(방향 둘) — 새 tag 를 더하면 여기에도 넣는다.
    const samples = [_]Message{
        .{ .page_started = 3 },
        .{ .page_close_kept = 3 },
        .{ .main_frame_navigating = 3 },
        .{ .history_key = .{ .browser = 3, .value = true } },
        .{ .print = 3 },
        .{ .print_ready = .{ .browser = 3, .job = 9 } },
        .{ .devtools_open = .{ .browser = 4, .target = 3, .size = test_size } },
        .{ .devtools_inspect = .{ .browser = 3, .point = .{ .x = 5, .y = -6 } } },
        .{ .devtools_dock = .{ .browser = 4, .docked = true, .page = .{ .x = 555, .y = 0, .width = 545, .height = 700 } } },
        .{ .devtools_frame = .{ .front = 4, .browser = 5 } },
        .{ .devtools_raise = 4 },
        .{ .console_message = .{ .browser = 3, .level = .warn, .docs_back = 2, .dropped_errors = 2, .dropped_other = 1, .dropped_old = 5, .dropped_old_back = 2, .text = "a\tb\n한" } },
        .{ .console_message = .{ .browser = 3, .dropped_other = 4, .has_entry = false } },
        .{ .console_message = .{ .browser = 3, .dropped_old = 6, .dropped_old_back = 1, .has_entry = false } },
        .{ .error_page = .{ .browser = 3, .error_code = -105 } },
        .{ .mouse = .{ .browser = 3, .kind = .down, .button = .middle, .point = .{ .x = 5, .y = -6 }, .modifiers = .{ .command = true }, .click_count = 1 } },
        .{ .wheel = .{ .browser = 3, .point = .{ .x = 5, .y = 6 }, .delta_x = 7, .delta_y = -8 } },
        .{ .key = .{ .browser = 3, .kind = .char, .character = 'a', .unmodified_character = 'a' } },
        .{ .ime_set_composition = .{ .browser = 3, .text = "아", .selection = .{ .start = 0, .end = 1 } } },
        .{ .ime_commit_text = .{ .browser = 3, .text = "안\n", .replacement = .{ .start = 2, .end = 4 } } },
        .{ .ime_finish_composing = .{ .browser = 3, .value = true } },
        .{ .ime_cancel_composition = 3 },
        .{ .edit_command = .{ .browser = 3, .command = .paste } },
        .{ .capture_lost = 3 },
        .{ .cursor_changed = .{ .browser = 3, .cursor = .none } },
        .{ .ime_range = .{ .browser = 3, .bounds = .{ .x = 1, .y = 2, .width = 3, .height = 4 } } },
        // W5a 대화상자·파일 선택.
        .{ .js_dialog = .{ .browser = 3, .request = 2, .kind = .prompt, .origin = "https://a.b", .message = "줄\n둘", .default_text = "기본" } },
        .{ .file_dialog = .{ .browser = 3, .request = 2, .mode = .open_multiple, .title = "t", .default_path = "/a", .accept = ".png" } },
        .{ .dialog_closed = .{ .browser = 3, .request = 2 } },
        .{ .dialog_reply = .{ .browser = 3, .request = 2, .accept = true, .text = "답\t" } },
        .{ .file_dialog_path = .{ .browser = 3, .request = 2, .path = "/tmp/사진.png" } },
        .{ .file_dialog_reply = .{ .browser = 3, .request = 2, .accept = true } },
        // W5b 권한.
        .{ .permission_request = .{ .browser = 3, .request = 2, .origin = "https://a.b", .kinds = 0x8100 } },
        .{ .permission_request = .{ .browser = 3, .request = 2, .origin = "", .media = 0b11 } },
        .{ .permission_reply = .{ .browser = 3, .request = 2, .result = .dismiss } },
        // W5c 알림.
        .{ .web_notification = .{ .browser = 3, .notification = 2, .origin = "https://a.b", .title = "제목", .body = "본문\n둘" } },
        .{ .web_notification_click = .{ .browser = 3, .notification = 2 } },
        // W5b2 위치.
        .{ .permission_request = .{ .browser = 3, .request = 2, .origin = "", .kinds = 0x100, .remembered = true } },
        .{ .geolocation = .{ .browser = 3, .request = 2, .available = true, .latitude = 37.5, .longitude = 127, .accuracy = 30 } },
        // W6a 팝업.
        .{ .popup_changed = .{ .browser = 3, .visible = true, .bounds = .{ .x = 10, .y = 40, .width = 200, .height = 134 }, .first_generation = 2 } },
        .{ .popup_changed = .{ .browser = 3, .visible = false } },
        .{ .tooltip_changed = .{ .browser = 3, .text = "first line\nsecond line" } },
        .{ .tooltip_changed = .{ .browser = 3, .text = "" } },
        // W6c 우클릭 메뉴.
        .{ .context_menu = .{ .browser = 3, .menu = 2, .point = .{ .x = 5, .y = -6 }, .flags = .{ .link = true, .selection = true, .can_copy = true }, .selection = "글" } },
        .{ .context_menu = .{ .browser = 3, .menu = 2, .point = .{ .x = 5, .y = 6 }, .flags = .{ .image = true, .image_loaded = true } } },
        .{ .context_menu_closed = .{ .browser = 3, .menu = 2 } },
        .{ .context_menu_command = .{ .browser = 3, .menu = 2, .command = .copy_image } },
        // W6d① 끌어 놓기.
        .{ .drag_data = .{ .browser = 3, .kind = .path, .bytes = "/tmp/사진.png" } },
        .{ .drag_data = .{ .browser = 3, .kind = .text, .bytes = "줄\n둘" } },
        .{ .drag_data = .{ .browser = 3, .kind = .url, .bytes = "https://a.b/c" } },
        .{ .drag_target = .{ .browser = 3, .kind = .enter, .point = .{ .x = 5, .y = -6 }, .modifiers = .{ .left_button = true }, .allowed = 0b10111 } },
        .{ .drag_target = .{ .browser = 3, .kind = .leave } },
        .{ .drag_target = .{ .browser = 3, .kind = .drop, .point = .{ .x = 5, .y = 6 } } },
        .{ .drag_operation = .{ .browser = 3, .operation = 16 } },
        // W6d② 끌어내기.
        .{ .drag_target = .{ .browser = 3, .kind = .enter, .point = .{ .x = 5, .y = 6 }, .allowed = 1, .source = 4 } },
        .{ .drag_source_end = .{ .browser = 3, .drag = 4, .point = .{ .x = -5, .y = 6 }, .operation = 16 } },
        .{ .drag_out_data = .{ .browser = 3, .drag = 4, .kind = .text, .bytes = "끌기\n" } },
        .{ .drag_out_data = .{ .browser = 3, .drag = 4, .kind = .image_png, .bytes = "\x89PNG\x00\x01" } },
        .{ .drag_out_data = .{ .browser = 3, .drag = 4, .kind = .file_name, .bytes = "고양이.png" } },
        .{ .drag_out_data = .{ .browser = 3, .drag = 4, .kind = .file_contents, .bytes = "\x00\x89PNG\r\n" } },
        .{ .drag_out = .{ .browser = 3, .drag = 4, .allowed = 17, .point = .{ .x = 5, .y = 6 }, .hotspot = .{ .x = 2, .y = 3 }, .image_width = 10, .image_height = 8, .file_size = 122 } },
        // W6d③ 파일 내용 청하기.
        .{ .drag_file_request = .{ .browser = 3, .drag = 4 } },
        .{ .drag_file_ready = .{ .browser = 3, .drag = 4, .size = 122, .ok = true } },
        // W6e 새 탭.
        .{ .open_tab = .{ .browser = 3, .placement = .background, .url = "https://a.example/x" } },
        // W6f 팝업 이어 받기.
        .{ .popup_reserve = .{ .browser = 9 } },
        .{ .popup_created = .{ .opener = 3, .browser = 9, .placement = .foreground, .url = "about:blank" } },
        // W6m① 제안 목록.
        .{ .datalist_show = .{ .browser = 3, .list = 2, .field = .{ .x = 0, .y = 40, .width = 300, .height = 40 }, .count = 2, .items = "\x00\x05apple\x00\x00\x00\x06banana\x00\x0cyellow fruit" } },
        .{ .datalist_hide = .{ .browser = 3, .list = 2 } },
        .{ .datalist_hide = .{ .browser = 3, .list = 0 } },
        .{ .datalist_pick = .{ .browser = 3, .list = 2, .index = 1 } },
        // W10a 다운로드.
        .{ .download_begin = .{ .browser = 3, .download = 5, .url = "https://a.example/f.zip", .name = "보고서.zip", .mime = "application/zip", .total = 1234 } },
        .{ .download_begin = .{ .browser = 3, .download = 5, .url = "", .name = "x", .mime = "", .total = -1 } },
        .{ .download_update = .{ .browser = 3, .download = 5, .state = .interrupted, .received = 99, .total = -1, .reason = 38 } },
        .{ .download_decide = .{ .browser = 3, .download = 5, .path = "/Users/a/Downloads/f.zip.maru-part" } },
        .{ .download_decide = .{ .browser = 3, .download = 5, .path = "" } },
        .{ .download_control = .{ .browser = 3, .download = 5, .action = .resume_download } },
        // W9-0b DevTools 호출.
        .{ .devtools_call = .{ .browser = 3, .call = 5, .method = "Runtime.evaluate", .params_size = 40 } },
        .{ .devtools_call = .{ .browser = 3, .call = 5, .method = "Page.enable", .params_size = 0 } },
        .{ .devtools_call_data = .{ .browser = 3, .call = 5, .bytes = "{\"expression\":\"1+1\"}" } },
        .{ .devtools_result_data = .{ .browser = 3, .call = 5, .bytes = "{\"result\":{}}" } },
        .{ .devtools_result = .{ .browser = 3, .call = 5, .status = .ok, .size = 13 } },
        .{ .devtools_result = .{ .browser = 3, .call = 5, .status = .detached, .size = 0 } },
        // W9d① 네트워크.
        .{ .net_watch = .{ .browser = 3, .on = true, .full = true, .host_count = 2, .hosts = .{ "a.test", "[::1]", "", "" } } },
        .{ .net_watch = .{ .browser = 3, .on = true, .any_host = true, .host_count = 1, .hosts = .{ "b.test", "", "", "" } } },
        .{ .net_watch = .{ .browser = 3, .on = false } },
        .{ .net_begin = .{ .browser = 3, .request = 5, .flags = .{ .subframe = true, .navigation = true }, .resource_type = 1, .time_ms = 9, .method = "GET", .url = "https://a.test/한", .initiator = "https://b.test", .site = "a.test", .host = "a.test", .headers = .{ .count = 1, .bytes = "\x06Cookie\x00\x03s=1" } } },
        .{ .net_begin = .{ .browser = 3, .request = 6, .flags = .{ .subframe = true, .previous_document = true }, .resource_type = 14, .url = "https://t.test/b", .host = "t.test" } },
        .{ .net_redirect = .{ .browser = 3, .request = 5, .status = 307, .flags = .{ .hsts = true }, .url = "https://a.test/x", .host = "a.test", .headers = .{ .count = 1, .bytes = "\x01a\x00\x00" } } },
        .{ .net_response = .{ .browser = 3, .request = 5, .status = 200, .mime = "text/html", .headers = .{} } },
        .{ .net_end = .{ .browser = 3, .request = 5, .outcome = .failed, .error_code = -3, .received = 12, .time_ms = 1 } },
        .{ .net_dropped = .{ .browser = 3, .count = 7 } },
        // W9d② 본문 기록.
        .{ .net_record = .{ .browser = 3, .on = true, .session = 9 } },
        .{ .net_record = .{ .browser = 3, .on = false } },
        .{ .net_begin = .{ .browser = 3, .request = 8, .flags2 = .{ .body_expected = true }, .url = "https://a.test/j", .host = "a.test" } },
        .{ .net_body_data = .{ .browser = 3, .session = 9, .request = 8, .offset = 16, .bytes = "{\"a\":1}" } },
        .{ .net_body_end = .{ .browser = 3, .session = 9, .request = 8, .state = .captured, .flags = .{ .redecoded = true, .credentialed = true }, .size = 23, .decoded = 23 } },
        .{ .net_body_end = .{ .browser = 3, .session = 9, .request = 8, .state = .over_cap, .decoded = 2 << 20 } },
        .{ .net_record_state = .{ .browser = 3, .session = 9, .status = .paused } },
    };
    var encoded: [256]u8 = undefined;
    var corrupted: [256]u8 = undefined;
    for (samples) |sample| {
        const len = try encode(sample, &encoded);
        for (0..len) |i| for ([_]u8{ 0x00, 0x01, 0x7F, 0x80, 0xFF }) |value| {
            @memcpy(corrupted[0..len], encoded[0..len]);
            corrupted[i] = value;
            const message = decodeExact(corrupted[0..len]) catch continue;
            // 풀렸다면 다시 만들 수 있어야 한다 — encode 와 decode 가 같은 규칙을 지난다.
            var again: [256]u8 = undefined;
            _ = try encode(message, &again);
        };
    }
}

// ── 대화상자·파일 선택(W5a) ───────────────────────────────────────────────────────────────────────────────

test "dialog messages round trip — multi-line text, Korean, empty origin" {
    const asked = (try roundTrip(.{ .js_dialog = .{
        .browser = 7,
        .request = 3,
        .kind = .prompt,
        .origin = "https://example.com",
        .message = "첫 줄\n둘째 줄\t탭",
        .default_text = "기본값",
    } })).js_dialog;
    try std.testing.expectEqual(JsDialogKind.prompt, asked.kind);
    try std.testing.expectEqual(@as(u32, 3), asked.request);
    try std.testing.expectEqualStrings("https://example.com", asked.origin);
    try std.testing.expectEqualStrings("첫 줄\n둘째 줄\t탭", asked.message);
    try std.testing.expectEqualStrings("기본값", asked.default_text);
    const opaque_origin = (try roundTrip(.{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .alert, .origin = "", .message = "" } })).js_dialog;
    try std.testing.expectEqualStrings("", opaque_origin.origin);

    const file = (try roundTrip(.{ .file_dialog = .{ .browser = 7, .request = 4, .mode = .open_multiple, .accept = "image/*,.png" } })).file_dialog;
    try std.testing.expectEqual(FileDialogMode.open_multiple, file.mode);
    try std.testing.expectEqualStrings("image/*,.png", file.accept);
    try std.testing.expectEqual(message_mod.Request{ .browser = 7, .request = 4 }, (try roundTrip(.{ .dialog_closed = .{ .browser = 7, .request = 4 } })).dialog_closed);

    const reply = (try roundTrip(.{ .dialog_reply = .{ .browser = 7, .request = 3, .accept = true, .text = "한글\n입력", .suppress = true } })).dialog_reply;
    try std.testing.expect(reply.accept and reply.suppress and !reply.user);
    try std.testing.expectEqualStrings("한글\n입력", reply.text);
    // W9e② v20c N3: 사람의 sheet 답 표시(다른 칸과 섞이지 않는다).
    const human = (try roundTrip(.{ .dialog_reply = .{ .browser = 7, .request = 3, .accept = false, .text = "x", .user = true } })).dialog_reply;
    try std.testing.expect(human.user and !human.accept and !human.suppress);
    try std.testing.expectEqualStrings("x", human.text);
    const human_file = (try roundTrip(.{ .file_dialog_reply = .{ .browser = 7, .request = 4, .accept = false, .user = true } })).file_dialog_reply;
    try std.testing.expect(human_file.user and !human_file.accept);
    try std.testing.expect(!(try roundTrip(.{ .file_dialog_reply = .{ .browser = 7, .request = 4, .accept = true } })).file_dialog_reply.user);
    // (roundTrip 이 돌려준 글은 공용 버퍼를 빌린다 — 다음 roundTrip 전에 본다.)
    try std.testing.expect((try roundTrip(.{ .js_dialog = .{ .browser = 7, .request = 1, .kind = .alert, .origin = "", .message = "", .offer_suppress = true } })).js_dialog.offer_suppress);
    try std.testing.expectEqualStrings("/Users/me/사진 1.png", (try roundTrip(.{ .file_dialog_path = .{ .browser = 7, .request = 4, .path = "/Users/me/사진 1.png" } })).file_dialog_path.path);
    try std.testing.expect(!(try roundTrip(.{ .file_dialog_reply = .{ .browser = 7, .request = 4, .accept = false } })).file_dialog_reply.accept);
}

test "dialog directions: requests come to maru, answers go to the sidecar" {
    inline for (.{ Tag.dialog_reply, Tag.file_dialog_path, Tag.file_dialog_reply }) |tag|
        try std.testing.expectEqual(message_mod.Direction.to_sidecar, tag.direction());
    inline for (.{ Tag.js_dialog, Tag.file_dialog, Tag.dialog_closed }) |tag|
        try std.testing.expectEqual(message_mod.Direction.to_maru, tag.direction());
}

test "dialog closed fields fail closed both ways" {
    var buf: [256]u8 = undefined;
    const body = prefix_len + common_len;
    // 요청 번호 0.
    try std.testing.expectError(error.InvalidRequestId, encode(.{ .dialog_closed = .{ .browser = 1, .request = 0 } }, &buf));
    var len = try encode(.{ .dialog_closed = .{ .browser = 1, .request = 1 } }, &buf);
    std.mem.writeInt(u32, buf[body + 8 ..][0..4], 0, .big);
    try std.testing.expectError(error.InvalidRequestId, decodeExact(buf[0..len]));
    // 모르는 종류·방식.
    len = try encode(.{ .js_dialog = .{ .browser = 1, .request = 1, .kind = .alert, .origin = "", .message = "" } }, &buf);
    buf[body + 12] = 4;
    try std.testing.expectError(error.UnknownDialogKind, decodeExact(buf[0..len]));
    buf[body + 12] = 0;
    buf[body + 13] = 2; // offer_suppress 는 bool
    try std.testing.expectError(error.InvalidBool, decodeExact(buf[0..len]));
    len = try encode(.{ .file_dialog = .{ .browser = 1, .request = 1, .mode = .save } }, &buf);
    buf[body + 12] = 4;
    try std.testing.expectError(error.UnknownFileDialogMode, decodeExact(buf[0..len]));
    // 대화상자 글: 줄바꿈·탭은 받고 ESC·NUL·DEL 은 거절(페이지가 통제하는 글 — 주입).
    for ([_][]const u8{ "\x1b]0;pwn\x07", "a\x00b", "a\x7fb" }) |bad| {
        try std.testing.expectError(error.ControlCharacter, encode(.{ .js_dialog = .{ .browser = 1, .request = 1, .kind = .alert, .origin = "", .message = bad } }, &buf));
        try std.testing.expectError(error.ControlCharacter, encode(.{ .dialog_reply = .{ .browser = 1, .request = 1, .accept = true, .text = bad } }, &buf));
    }
    // 출처: `scheme://host[:port]` 만 — 경로·사용자 정보·불투명 출처·공백·제어 문자는 위장 자리다.
    for ([_][]const u8{ "https://x/\n", "https://a.b/path", "https://www.apple.com@evil.test", "maru", "data:text/html,hi", "https://a b", "HTTPS://a.b", "https://", "https://a.b:", "https://a.b:123456", "://a.b", "https://evil\u{202E}moc.elgoog", "https://apple.com\u{2044}login", "https://a\u{2028}b", "https://a\u{200B}b", "https://a\u{0085}b" }) |bad| {
        try std.testing.expectError(error.InvalidOrigin, encode(.{ .js_dialog = .{ .browser = 1, .request = 1, .kind = .alert, .origin = bad, .message = "" } }, &buf));
    }
    for ([_][]const u8{ "https://example.com", "http://127.0.0.1:8080", "http://[::1]:3000", "https://한국.kr", "chrome-extension://abc" }) |good| {
        _ = try encode(.{ .js_dialog = .{ .browser = 1, .request = 1, .kind = .alert, .origin = good, .message = "" } }, &buf);
    }
    // 경로: 절대 경로만, 제어 문자 없이.
    for ([_][]const u8{ "", "relative/a.png", "/a\nb" }) |bad| {
        const got = encode(.{ .file_dialog_path = .{ .browser = 1, .request = 1, .path = bad } }, &buf);
        try std.testing.expect(got == error.InvalidPath or got == error.ControlCharacter);
    }
    // 글 상한(4 KiB) — 경계는 받고 하나 넘으면 거절. 출처도 같은 상한이다(URL 상한 32 KiB 가 아니라).
    var big: [max_text_bytes + 1]u8 = undefined;
    @memset(&big, 'a');
    var large: [max_frame_bytes]u8 = undefined;
    _ = try encode(.{ .js_dialog = .{ .browser = 1, .request = 1, .kind = .alert, .origin = "", .message = big[0..max_text_bytes] } }, &large);
    try std.testing.expectError(error.TextTooLarge, encode(.{ .js_dialog = .{ .browser = 1, .request = 1, .kind = .alert, .origin = "", .message = &big } }, &large));
    var long_origin: [fields.max_origin_bytes + 1]u8 = undefined;
    @memset(&long_origin, 'a');
    @memcpy(long_origin[0..8], "https://");
    try std.testing.expectError(error.InvalidOrigin, encode(.{ .js_dialog = .{ .browser = 1, .request = 1, .kind = .alert, .origin = &long_origin, .message = "" } }, &large));
    _ = try encode(.{ .js_dialog = .{ .browser = 1, .request = 1, .kind = .alert, .origin = long_origin[0..fields.max_origin_bytes], .message = "" } }, &large);
}

// ── 권한(W5b) ────────────────────────────────────────────────────────────────────────────────────────────

test "permission messages round trip and go the right way" {
    const asked = (try roundTrip(.{ .permission_request = .{
        .browser = 7,
        .request = 3,
        .origin = "https://meet.example",
        .kinds = message_mod.PermissionKind.notifications.bit() | message_mod.PermissionKind.geolocation.bit(),
    } })).permission_request;
    try std.testing.expectEqual(@as(u32, 0x8100), asked.kinds);
    try std.testing.expectEqual(@as(u8, 0), asked.media);
    try std.testing.expectEqualStrings("https://meet.example", asked.origin);
    const media = (try roundTrip(.{ .permission_request = .{ .browser = 7, .request = 4, .origin = "", .media = message_mod.MediaPermission.camera.bit() | message_mod.MediaPermission.microphone.bit() } })).permission_request;
    try std.testing.expectEqual(@as(u8, 0b11), media.media);
    try std.testing.expectEqual(@as(u32, 0), media.kinds);
    inline for (.{ message_mod.PermissionResult.accept, .deny, .dismiss, .ignore }) |result| {
        try std.testing.expectEqual(result, (try roundTrip(.{ .permission_reply = .{ .browser = 7, .request = 3, .result = result } })).permission_reply.result);
        const by_human = (try roundTrip(.{ .permission_reply = .{ .browser = 7, .request = 3, .result = result, .user = true } })).permission_reply;
        try std.testing.expect(by_human.user and by_human.result == result); // W9e② v20c N3
    }
    try std.testing.expectEqual(message_mod.Direction.to_maru, Tag.permission_request.direction());
    try std.testing.expectEqual(message_mod.Direction.to_sidecar, Tag.permission_reply.direction());
}

test "permission fields fail closed both ways" {
    var buf: [512]u8 = undefined;
    const body = prefix_len + common_len;
    // 정의되지 않은 비트·둘 다 빈 요청·둘 다 찬 요청.
    for ([_][2]u32{ .{ 1 << 29, 0 }, .{ 1 << 31, 0 }, .{ 0, 0b1_0000 }, .{ 0, 0 }, .{ 1, 1 } }) |bad| {
        try std.testing.expectError(error.InvalidPermissions, encode(.{ .permission_request = .{ .browser = 1, .request = 1, .origin = "", .kinds = bad[0], .media = @intCast(bad[1]) } }, &buf));
    }
    var len = try encode(.{ .permission_request = .{ .browser = 1, .request = 1, .origin = "", .kinds = 1 } }, &buf);
    // kinds 의 윗 비트를 켜면 거절.
    buf[body + 12] = 0x20;
    try std.testing.expectError(error.InvalidPermissions, decodeExact(buf[0..len]));
    buf[body + 12] = 0;
    // media 도 싣으면(둘 다) 거절.
    buf[body + 16] = 1;
    try std.testing.expectError(error.InvalidPermissions, decodeExact(buf[0..len]));
    buf[body + 16] = 0;
    // 기억된 허용 표시는 위치만 청한 요청에만(W5b2) — 다른 종류에 붙이면 거절.
    buf[body + 17] = 1;
    try std.testing.expectError(error.InvalidPermissions, decodeExact(buf[0..len]));
    buf[body + 17] = 0;
    try std.testing.expectError(error.InvalidPermissions, encode(.{ .permission_request = .{ .browser = 1, .request = 1, .origin = "", .kinds = 0x8100, .remembered = true } }, &buf));
    try std.testing.expectError(error.InvalidPermissions, encode(.{ .permission_request = .{ .browser = 1, .request = 1, .origin = "", .media = 2, .remembered = true } }, &buf));
    // 출처는 대화상자와 같은 규칙.
    try std.testing.expectError(error.InvalidOrigin, encode(.{ .permission_request = .{ .browser = 1, .request = 1, .origin = "https://apple.com@evil.test", .kinds = 1 } }, &buf));
    // 요청 번호 0·모르는 답.
    try std.testing.expectError(error.InvalidRequestId, encode(.{ .permission_reply = .{ .browser = 1, .request = 0, .result = .accept } }, &buf));
    len = try encode(.{ .permission_reply = .{ .browser = 1, .request = 1, .result = .deny } }, &buf);
    buf[body + 12] = 4;
    try std.testing.expectError(error.UnknownPermissionResult, decodeExact(buf[0..len]));
}

// ── 웹 알림(W5c) ──────────────────────────────────────────────────────────────────────────────────────────

test "web notifications round trip, go the right way, and fail closed" {
    const shown = (try roundTrip(.{ .web_notification = .{ .browser = 7, .notification = 3, .origin = "https://chat.example", .title = "새 메시지", .body = "안녕\n하세요" } })).web_notification;
    try std.testing.expectEqual(@as(u32, 3), shown.notification);
    try std.testing.expectEqualStrings("https://chat.example", shown.origin);
    try std.testing.expectEqualStrings("새 메시지", shown.title);
    try std.testing.expectEqualStrings("안녕\n하세요", shown.body);
    try std.testing.expectEqual(@as(u32, 3), (try roundTrip(.{ .web_notification_click = .{ .browser = 7, .notification = 3 } })).web_notification_click.notification);
    try std.testing.expectEqual(message_mod.Direction.to_maru, Tag.web_notification.direction());
    try std.testing.expectEqual(message_mod.Direction.to_sidecar, Tag.web_notification_click.direction());
    var buf: [512]u8 = undefined;
    // 출처 없는 알림·위장 출처·제어 문자·누를 수 없는 번호로 누르기는 거절.
    try std.testing.expectError(error.InvalidNotification, encode(.{ .web_notification = .{ .browser = 1, .notification = 1, .origin = "", .title = "t" } }, &buf));
    try std.testing.expectError(error.InvalidOrigin, encode(.{ .web_notification = .{ .browser = 1, .notification = 1, .origin = "https://apple.com@evil.test", .title = "t" } }, &buf));
    try std.testing.expectError(error.ControlCharacter, encode(.{ .web_notification = .{ .browser = 1, .notification = 1, .origin = "https://a.b", .title = "\x1b]0;x\x07" } }, &buf));
    try std.testing.expectError(error.InvalidNotification, encode(.{ .web_notification_click = .{ .browser = 1, .notification = 0 } }, &buf));
    const len = try encode(.{ .web_notification_click = .{ .browser = 1, .notification = 5 } }, &buf);
    std.mem.writeInt(u32, buf[len - 4 ..][0..4], 0, .big);
    try std.testing.expectError(error.InvalidNotification, decodeExact(buf[0..len]));
}

// ── 위치(W5b2) ────────────────────────────────────────────────────────────────────────────────────────────

test "geolocation round trips and its numbers fail closed" {
    const remembered = (try roundTrip(.{ .permission_request = .{ .browser = 7, .request = 3, .origin = "https://maps.example", .kinds = message_mod.PermissionKind.geolocation.bit(), .remembered = true } })).permission_request;
    try std.testing.expect(remembered.remembered);
    const at = (try roundTrip(.{ .geolocation = .{ .browser = 7, .request = 3, .available = true, .latitude = -33.8688, .longitude = 151.2093, .accuracy = 12.5 } })).geolocation;
    try std.testing.expect(at.available and at.latitude == -33.8688 and at.longitude == 151.2093 and at.accuracy == 12.5);
    try std.testing.expect(!(try roundTrip(.{ .geolocation = .{ .browser = 7, .request = 3, .available = false } })).geolocation.available);
    try std.testing.expectEqual(message_mod.Direction.to_sidecar, Tag.geolocation.direction());
    var buf: [256]u8 = undefined;
    const nan = std.math.nan(f64);
    const inf = std.math.inf(f64);
    for ([_][3]f64{ .{ 91, 0, 10 }, .{ -90.5, 0, 10 }, .{ 0, 180.1, 10 }, .{ 0, -181, 10 }, .{ 0, 0, 0 }, .{ 0, 0, -1 }, .{ 0, 0, 2e7 }, .{ nan, 0, 10 }, .{ 0, inf, 10 }, .{ 0, 0, nan } }) |bad| {
        try std.testing.expectError(error.InvalidGeolocation, encode(.{ .geolocation = .{ .browser = 1, .request = 1, .available = true, .latitude = bad[0], .longitude = bad[1], .accuracy = bad[2] } }, &buf));
    }
    // 없음이면 좌표는 모두 0.
    try std.testing.expectError(error.InvalidGeolocation, encode(.{ .geolocation = .{ .browser = 1, .request = 1, .available = false, .latitude = 1 } }, &buf));
    // 받는 쪽도 같은 규칙 — 위도 자리를 NaN 으로 바꾸면 거절.
    const len = try encode(.{ .geolocation = .{ .browser = 1, .request = 1, .available = true, .latitude = 1, .longitude = 2, .accuracy = 3 } }, &buf);
    const body = prefix_len + common_len;
    std.mem.writeInt(u64, buf[body + 13 ..][0..8], @bitCast(nan), .big);
    try std.testing.expectError(error.InvalidGeolocation, decodeExact(buf[0..len]));
    buf[body + 12] = 2; // available 은 bool
    try std.testing.expectError(error.InvalidBool, decodeExact(buf[0..len]));
}

comptime {
    // 가장 큰 대화상자 frame(글 셋 상한)도 frame 상한 안에 든다.
    std.debug.assert(prefix_len + common_len + 8 + 4 + 2 + 3 * (4 + max_text_bytes) <= max_frame_bytes);
}

// ── 제안 목록(W6m①) ───────────────────────────────────────────────────────────────────────────────────────

comptime {
    // 가장 큰 제안 목록 frame 도 frame 상한 안에 든다.
    std.debug.assert(prefix_len + common_len + 8 + 4 + 16 + 2 + 4 + message_mod.max_datalist_bytes <= max_frame_bytes);
}

test "datalist messages round trip — Korean, empty label, the builder's blob" {
    var blob: [256]u8 = undefined;
    var builder: fields.DatalistBuilder = .{ .buf = &blob };
    try std.testing.expect(builder.add("apple", "apple")); // 값과 같은 레이블은 비운다
    try std.testing.expect(builder.add("사과", "빨간 과일"));
    try std.testing.expect(builder.add("", "빈 값은 건너뛴다")); // 빈 값 — 쌓지 않지만 다음 항목은 받는다
    try std.testing.expectEqual(@as(u16, 2), builder.count);
    const shown = (try roundTrip(.{ .datalist_show = .{ .browser = 7, .list = 3, .field = .{ .x = -2, .y = 40, .width = 300, .height = 40 }, .count = builder.count, .items = builder.items() } })).datalist_show;
    try std.testing.expectEqual(@as(u32, 3), shown.list);
    try std.testing.expectEqual(@as(i32, -2), shown.field.x);
    var it: fields.DatalistItems = .{ .bytes = shown.items };
    const first = (try it.next()).?;
    try std.testing.expectEqualStrings("apple", first.value);
    try std.testing.expectEqualStrings("", first.label);
    const second = (try it.next()).?;
    try std.testing.expectEqualStrings("사과", second.value);
    try std.testing.expectEqualStrings("빨간 과일", second.label);
    try std.testing.expect((try it.next()) == null);
    try std.testing.expectEqual(@as(u32, 3), (try roundTrip(.{ .datalist_hide = .{ .browser = 7, .list = 3 } })).datalist_hide.list);
    const pick = (try roundTrip(.{ .datalist_pick = .{ .browser = 7, .list = 3, .index = 1 } })).datalist_pick;
    try std.testing.expectEqual(@as(u16, 1), pick.index);
    try std.testing.expectEqual(message_mod.Direction.to_maru, Tag.datalist_show.direction());
    try std.testing.expectEqual(message_mod.Direction.to_maru, Tag.datalist_hide.direction());
    try std.testing.expectEqual(message_mod.Direction.to_sidecar, Tag.datalist_pick.direction());
}

test "datalist closed fields fail closed" {
    var buf: [max_frame_bytes]u8 = undefined;
    const one = "\x00\x01a\x00\x00";
    const field: message_mod.Rect = .{ .x = 0, .y = 0, .width = 10, .height = 10 };
    // 목록 번호 0 · 항목 0 개 · 개수와 덩어리가 어긋남 · 남는 바이트 · 빈 값 · 값과 같은 레이블 · 제어 문자 · 잘린 UTF-8.
    try std.testing.expectError(error.InvalidDatalist, encode(.{ .datalist_show = .{ .browser = 1, .list = 0, .field = field, .count = 1, .items = one } }, &buf));
    try std.testing.expectError(error.InvalidDatalist, encode(.{ .datalist_show = .{ .browser = 1, .list = 1, .field = field, .count = 0, .items = "" } }, &buf));
    try std.testing.expectError(error.InvalidDatalist, encode(.{ .datalist_show = .{ .browser = 1, .list = 1, .field = field, .count = 2, .items = one } }, &buf));
    try std.testing.expectError(error.InvalidLength, encode(.{ .datalist_show = .{ .browser = 1, .list = 1, .field = field, .count = 1, .items = one ++ "\x00" } }, &buf));
    try std.testing.expectError(error.InvalidDatalist, encode(.{ .datalist_show = .{ .browser = 1, .list = 1, .field = field, .count = 1, .items = "\x00\x00\x00\x00" } }, &buf));
    try std.testing.expectError(error.InvalidDatalist, encode(.{ .datalist_show = .{ .browser = 1, .list = 1, .field = field, .count = 1, .items = "\x00\x01a\x00\x01a" } }, &buf));
    try std.testing.expectError(error.ControlCharacter, encode(.{ .datalist_show = .{ .browser = 1, .list = 1, .field = field, .count = 1, .items = "\x00\x02a\x1b\x00\x00" } }, &buf));
    try std.testing.expectError(error.InvalidUtf8, encode(.{ .datalist_show = .{ .browser = 1, .list = 1, .field = field, .count = 1, .items = "\x00\x01\xea\x00\x00" } }, &buf));
    // 고른 번호는 상한 밖이면 안 된다, 목록 번호 0 도.
    try std.testing.expectError(error.InvalidDatalist, encode(.{ .datalist_pick = .{ .browser = 1, .list = 1, .index = message_mod.max_datalist_items } }, &buf));
    try std.testing.expectError(error.InvalidDatalist, encode(.{ .datalist_pick = .{ .browser = 1, .list = 0, .index = 0 } }, &buf));
    // 상한: 항목 수 · 글 하나의 길이.
    var many: [message_mod.max_datalist_bytes]u8 = undefined;
    var builder: fields.DatalistBuilder = .{ .buf = &many };
    var n: u32 = 0;
    while (n < message_mod.max_datalist_items + 10) : (n += 1) _ = builder.add("x", "");
    try std.testing.expectEqual(message_mod.max_datalist_items, builder.count);
    try std.testing.expect(!builder.add("y", ""));
    // 긴 글은 글자 경계에서 자르고(건너뛰지 않는다 — 번호가 어긋나지 않게), 제어 문자는 공백, 다듬어 값과 같아진 레이블은 비운다.
    const long = array_repeat.repeat("가", (message_mod.max_datalist_text_bytes / 3 + 1));
    var room: [2 * message_mod.max_datalist_text_bytes + 8]u8 = undefined;
    var clamp: fields.DatalistBuilder = .{ .buf = &room };
    try std.testing.expect(clamp.add(long, "a\x01b"));
    try std.testing.expect(clamp.add("a\x07", "a "));
    try std.testing.expectEqual(@as(u16, 2), clamp.count);
    var it: fields.DatalistItems = .{ .bytes = clamp.items() };
    const cut = (try it.next()).?;
    try std.testing.expect(cut.value.len <= message_mod.max_datalist_text_bytes and cut.value.len % 3 == 0);
    try std.testing.expectEqualStrings("a b", cut.label);
    try std.testing.expectEqualStrings("", (try it.next()).?.label);
    try fields.checkDatalistItems(clamp.count, clamp.items());
    // 덩어리 바이트 상한 — 버퍼가 차면 false.
    var tiny: [8]u8 = undefined;
    var full: fields.DatalistBuilder = .{ .buf = &tiny };
    try std.testing.expect(full.add("ab", ""));
    try std.testing.expect(!full.add("cd", ""));
}

// ── 다운로드(W10a) ─────────────────────────────────────────────────────────────────────────────────────────

comptime {
    // 가장 큰 다운로드 frame(주소·이름·MIME 상한)도 frame 상한 안에 든다.
    std.debug.assert(prefix_len + common_len + 8 + 4 + 3 * 4 + message_mod.max_download_url_bytes + message_mod.max_download_name_bytes + message_mod.max_download_mime_bytes + 8 <= max_frame_bytes);
}

test "download messages round trip, flow the right way, and fail closed (W10a)" {
    const begin = (try roundTrip(.{ .download_begin = .{ .browser = 7, .download = 3, .url = "https://a/새.zip", .name = "새 파일.zip", .mime = "application/zip", .total = -1 } })).download_begin;
    try std.testing.expectEqualStrings("새 파일.zip", begin.name);
    try std.testing.expectEqual(@as(i64, -1), begin.total);
    const update = (try roundTrip(.{ .download_update = .{ .browser = 7, .download = 3, .state = .browser_closed, .received = 5, .total = 4, .reason = 0 } })).download_update;
    try std.testing.expectEqual(message_mod.DownloadState.browser_closed, update.state);
    try std.testing.expectEqual(@as(i64, 5), update.received); // 크기보다 많이 받아도 된다(서버가 길이를 거짓으로)
    try std.testing.expectEqualStrings("", (try roundTrip(.{ .download_decide = .{ .browser = 7, .download = 3, .path = "" } })).download_decide.path);
    try std.testing.expectEqual(message_mod.DownloadAction.cancel, (try roundTrip(.{ .download_control = .{ .browser = 7, .download = 3, .action = .cancel } })).download_control.action);
    try std.testing.expectEqual(message_mod.Direction.to_maru, Tag.download_begin.direction());
    try std.testing.expectEqual(message_mod.Direction.to_maru, Tag.download_update.direction());
    try std.testing.expectEqual(message_mod.Direction.to_sidecar, Tag.download_decide.direction());
    try std.testing.expectEqual(message_mod.Direction.to_sidecar, Tag.download_control.direction());

    var buf: [max_frame_bytes]u8 = undefined;
    const ok: message_mod.DownloadBegin = .{ .browser = 1, .download = 1, .url = "", .name = "a", .mime = "", .total = 0 };
    var bad = ok;
    bad.download = 0;
    try std.testing.expectError(error.InvalidDownload, encode(.{ .download_begin = bad }, &buf));
    for ([_][]const u8{ "", ".", "..", "a/b" }) |name| {
        bad = ok;
        bad.name = name;
        try std.testing.expectError(error.InvalidDownload, encode(.{ .download_begin = bad }, &buf));
    }
    bad = ok;
    bad.name = "a\x0d";
    try std.testing.expectError(error.ControlCharacter, encode(.{ .download_begin = bad }, &buf));
    bad = ok;
    bad.total = -2;
    try std.testing.expectError(error.InvalidDownload, encode(.{ .download_begin = bad }, &buf));
    bad = ok;
    bad.name = array_repeat.repeat("a", (message_mod.max_download_name_bytes + 1));
    try std.testing.expectError(error.InvalidDownload, encode(.{ .download_begin = bad }, &buf));
    try std.testing.expectError(error.InvalidDownload, encode(.{ .download_update = .{ .browser = 1, .download = 1, .state = .complete, .received = -1, .total = 0, .reason = 0 } }, &buf));
    try std.testing.expectError(error.InvalidPath, encode(.{ .download_decide = .{ .browser = 1, .download = 1, .path = "relative" } }, &buf));
    try std.testing.expectError(error.InvalidDownload, encode(.{ .download_control = .{ .browser = 1, .download = 0, .action = .cancel } }, &buf));
    // 모르는 상태·동작은 decode 가 거절한다.
    const len = try encode(.{ .download_update = .{ .browser = 1, .download = 1, .state = .complete, .received = 0, .total = 0, .reason = 0 } }, &buf);
    buf[prefix_len + common_len + 8 + 4] = 9;
    try std.testing.expectError(error.InvalidDownload, decodeExact(buf[0..len]));
}

// ── 콘솔(W9c①) ─────────────────────────────────────────────────────────────────────────────────────────

test "W9c①: console_message round-trips level, docs_back, the drop counts (old-document ones with their docs_back) and multi-line text, and flows to maru" {
    const got = (try roundTrip(.{ .console_message = .{ .browser = 7, .level = .@"error", .docs_back = 2, .dropped_errors = 3, .dropped_other = 40_000, .dropped_old = 70_000, .dropped_old_back = 255, .text = "Uncaught Error: 첫 줄\n\t둘째" } })).console_message;
    try std.testing.expectEqual(@as(u64, 7), got.browser);
    try std.testing.expectEqual(message_mod.ConsoleLevel.@"error", got.level);
    try std.testing.expectEqual(@as(u8, 2), got.docs_back);
    try std.testing.expect(got.has_entry);
    try std.testing.expectEqual(@as(u32, 3), got.dropped_errors);
    try std.testing.expectEqual(@as(u32, 40_000), got.dropped_other);
    try std.testing.expectEqual(@as(u32, 70_000), got.dropped_old);
    try std.testing.expectEqual(@as(u8, 255), got.dropped_old_back);
    try std.testing.expectEqualStrings("Uncaught Error: 첫 줄\n\t둘째", got.text);
    // 255 까지 그대로(글은 위에서 본 뒤 — `roundTrip` 은 같은 버퍼를 쓴다).
    try std.testing.expectEqual(@as(u8, 255), (try roundTrip(.{ .console_message = .{ .browser = 7, .docs_back = 255, .text = "x" } })).console_message.docs_back);
    inline for (.{ message_mod.ConsoleLevel.log, .info, .warn, .debug }) |level|
        try std.testing.expectEqual(level, (try roundTrip(.{ .console_message = .{ .browser = 7, .level = level, .text = "" } })).console_message.level);
    try std.testing.expectEqual(@as(u64, 9), (try roundTrip(.{ .error_page = .{ .browser = 9, .error_code = -105 } })).error_page.browser);
    try std.testing.expectEqual(message_mod.Direction.to_maru, Tag.console_message.direction());
    try std.testing.expectEqual(message_mod.Direction.to_maru, Tag.error_page.direction());
}

test "W9c①: console text has its own 8192-byte cap (not the 4 KiB title cap), must be UTF-8 and refuses control characters" {
    var buf: [max_frame_bytes]u8 = undefined;
    const full = array_repeat.repeat("가", (wire.max_console_text_bytes / 3)) ++ "ab"; // 정확히 8192 바이트
    try std.testing.expectEqual(wire.max_console_text_bytes, full.len);
    try std.testing.expect(full.len > max_text_bytes);
    try std.testing.expectEqual(full.len, (try roundTrip(.{ .console_message = .{ .browser = 1, .text = full } })).console_message.text.len);
    try std.testing.expectError(error.TextTooLarge, encode(.{ .console_message = .{ .browser = 1, .text = full ++ "c" } }, &buf));
    try std.testing.expectError(error.ControlCharacter, encode(.{ .console_message = .{ .browser = 1, .text = "a\x1b[2Jb" } }, &buf));
    try std.testing.expectError(error.InvalidUtf8, encode(.{ .console_message = .{ .browser = 1, .text = "a\xffb" } }, &buf));
    // decode 도 같은 검사를 지난다 — 받은 쪽이 상한·제어 문자를 다시 거절한다.
    const len = try encode(.{ .console_message = .{ .browser = 1, .text = "ab" } }, &buf);
    var bad = buf;
    bad[len - 1] = 0x07;
    try std.testing.expectError(error.ControlCharacter, decodeExact(bad[0..len]));
    bad = buf;
    std.mem.writeInt(u32, bad[len - 6 ..][0..4], @intCast(wire.max_console_text_bytes + 1), .big);
    try std.testing.expectError(error.TextTooLarge, decodeExact(bad[0..len]));
}

test "W9c①: a drop-only console_message carries counts only — closed fields both ways, and an unknown level is refused" {
    var buf: [256]u8 = undefined;
    const body = prefix_len + common_len;
    const only = (try roundTrip(.{ .console_message = .{ .browser = 1, .dropped_errors = 5, .has_entry = false } })).console_message;
    try std.testing.expect(!only.has_entry);
    try std.testing.expectEqual(@as(u32, 5), only.dropped_errors);
    // 앞 문서의 버린 수만 실은 frame 도 버린 수만 싣는 frame 이다(4 회차 A).
    const old_only = (try roundTrip(.{ .console_message = .{ .browser = 1, .dropped_old = 2, .dropped_old_back = 3, .has_entry = false } })).console_message;
    try std.testing.expectEqual(@as(u32, 2), old_only.dropped_old);
    try std.testing.expectEqual(@as(u8, 3), old_only.dropped_old_back);
    // 항목이 없으면 수준은 log, 글은 비고, `docs_back` 은 0 이고, 버린 수가 있어야 한다. 앞 문서의 버린 수와 그 `docs_back` 은 함께 0 이거나
    // 함께 0 이 아니다(줄이 있어도).
    const bad_drop_only = [_]message_mod.ConsoleMessage{
        .{ .browser = 1, .dropped_errors = 1, .has_entry = false, .level = .warn },
        .{ .browser = 1, .dropped_errors = 1, .has_entry = false, .text = "x" },
        .{ .browser = 1, .dropped_errors = 1, .has_entry = false, .docs_back = 1 },
        .{ .browser = 1, .has_entry = false },
        .{ .browser = 1, .dropped_old = 1, .has_entry = false },
        .{ .browser = 1, .dropped_old_back = 1, .has_entry = false },
        .{ .browser = 1, .dropped_errors = 1, .dropped_old_back = 1, .has_entry = false },
        .{ .browser = 1, .dropped_old = 1, .text = "x" },
        .{ .browser = 1, .dropped_old_back = 1, .text = "x" },
    };
    for (bad_drop_only) |m| try std.testing.expectError(error.InvalidConsole, encode(.{ .console_message = m }, &buf));
    // decode 쪽: 앞 문서의 버린 수만 있고 그 `docs_back` 이 0 인 frame(또는 거꾸로)은 거절한다.
    var len = try encode(.{ .console_message = .{ .browser = 1, .dropped_other = 1, .text = "x" } }, &buf);
    const old_at = body + 8 + 1 + 1 + 4 + 4;
    const has_entry_at = old_at + 4 + 1;
    var bad = buf;
    std.mem.writeInt(u32, bad[old_at..][0..4], 1, .big);
    try std.testing.expectError(error.InvalidConsole, decodeExact(bad[0..len]));
    bad = buf;
    bad[old_at + 4] = 1;
    try std.testing.expectError(error.InvalidConsole, decodeExact(bad[0..len]));
    bad[old_at + 3] = 9;
    try std.testing.expectEqual(@as(u32, 9), (try decodeExact(bad[0..len])).console_message.dropped_old);
    // 항목 표시를 지운 frame 은 글이 남아 거절된다.
    bad = buf;
    bad[has_entry_at] = 0;
    try std.testing.expectError(error.InvalidConsole, decodeExact(bad[0..len]));
    bad = buf;
    bad[has_entry_at] = 2;
    try std.testing.expectError(error.InvalidBool, decodeExact(bad[0..len]));
    bad = buf;
    bad[body + 8] = 5; // 정의되지 않은 수준
    try std.testing.expectError(error.InvalidConsole, decodeExact(bad[0..len]));
    // `docs_back` 은 어느 바이트든 줄에는 받지만, 버린 수만 싣는 frame 에서는 0 이어야 한다.
    bad = buf;
    bad[body + 9] = 0xff;
    try std.testing.expectEqual(@as(u8, 0xff), (try decodeExact(bad[0..len])).console_message.docs_back);
    const only_len = try encode(.{ .console_message = .{ .browser = 1, .dropped_other = 1, .has_entry = false } }, &buf);
    bad = buf;
    bad[body + 9] = 1;
    try std.testing.expectError(error.InvalidConsole, decodeExact(bad[0..only_len]));
    len = try encode(.{ .error_page = .{ .browser = 1, .error_code = -105 } }, &buf);
    std.mem.writeInt(u64, buf[body..][0..8], 0, .big);
    try std.testing.expectError(error.InvalidBrowserId, decodeExact(buf[0..len]));
}

test "W9c① 적대 리뷰 1 회차: 콘솔 프레임을 무작위로 망가뜨려도 풀기는 무너지지 않고 풀린 값은 닫힌 칸 규칙을 지킨다" {
    var prng = std.Random.DefaultPrng.init(0x9c1);
    const r = prng.random();
    const seeds = [_]Message{
        .{ .console_message = .{ .browser = 3, .level = .warn, .docs_back = 3, .dropped_errors = 2, .dropped_other = 1, .dropped_old = 7, .dropped_old_back = 3, .text = "a\tb\n한 \xe2\x80\xae" } },
        .{ .console_message = .{ .browser = 3, .dropped_other = 4, .has_entry = false } },
        .{ .console_message = .{ .browser = 3, .dropped_old = 4, .dropped_old_back = 1, .has_entry = false } },
        .{ .error_page = .{ .browser = 3, .error_code = -105 } },
        .{ .error_page = .{ .browser = 3, .error_code = -105, .url = "http://a.test/\xed\x95\x9c?q=1" } }, // wire 29: 실패 주소
    };
    var buf: [max_frame_bytes]u8 = undefined;
    var ok: usize = 0;
    for (0..300_000) |i| {
        const seed = seeds[i % seeds.len];
        const len = try encode(seed, &buf);
        var frame = buf;
        var n = len;
        const muts = r.intRangeAtMost(usize, 1, 6);
        for (0..muts) |_| {
            switch (r.intRangeLessThan(u8, 0, 3)) {
                0 => frame[r.intRangeLessThan(usize, 0, n)] = r.int(u8),
                1 => n = r.intRangeAtMost(usize, 1, n),
                else => if (n < 64) {
                    frame[n] = r.int(u8);
                    n += 1;
                },
            }
        }
        // 절반은 머리의 길이를 맞춰 둔다 — 몸통 풀기까지 닿게
        if (r.boolean() and n >= 4) std.mem.writeInt(u32, frame[0..4], @intCast(n - 4), .big);
        const m = decodeExact(frame[0..n]) catch continue;
        ok += 1;
        switch (m) {
            .console_message => |v| try fields.checkConsoleMessage(v),
            else => {},
        }
    }
    try std.testing.expect(ok > 0); // 몸통 풀기까지 닿았다
}

// ── 네트워크(W9d①) ───────────────────────────────────────────────────────────────────────────────────────

const net_fields_mod = @import("net_fields.zig");

fn testHeaders(b: *net_fields_mod.HeaderBuilder) message_mod.NetHeaderBlock {
    _ = b.add("Cookie", "sid=abc; theme=dark");
    _ = b.add("Accept", "*/*");
    return b.block();
}

test "W9d①: 네트워크 메시지 여섯이 왕복하고 방향이 맞다 — 헤더 덩어리·표시·종류·결과·시각" {
    var hb: net_fields_mod.HeaderBuilder = .{};
    const headers = testHeaders(&hb);
    const begin = (try roundTrip(.{ .net_begin = .{ .browser = 7, .request = std.math.maxInt(u64) - 1, .flags = .{ .main_frame = true, .navigation = true, .url_truncated = true }, .resource_type = 0, .time_ms = 1_760_000_000_123, .method = "POST", .url = "https://a.test/로그인?x=1", .initiator = "https://a.test", .site = "a.test", .host = "a.test", .headers = headers } })).net_begin;
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64) - 1), begin.request);
    try std.testing.expect(begin.flags.main_frame and begin.flags.navigation and begin.flags.url_truncated and !begin.flags.subframe);
    try std.testing.expectEqualStrings("POST", begin.method);
    try std.testing.expectEqualStrings("https://a.test/로그인?x=1", begin.url);
    try std.testing.expectEqualStrings("a.test", begin.host); // W9d① 적대 리뷰 3 회차 T1: 자르기 전의 온 주소에서 읽은 호스트
    // 잘리지 않은 주소는 사용자 정보를 실을 수 있다(설정 켬 — maru 가 읽는 쪽마다 지운다).
    try std.testing.expectEqualStrings("https://u:p@a.test/", (try roundTrip(.{ .net_begin = .{ .browser = 7, .request = 1, .url = "https://u:p@a.test/", .host = "a.test" } })).net_begin.url);
    try std.testing.expectEqual(@as(u64, 1_760_000_000_123), begin.time_ms);
    var it = net_fields_mod.HeaderIterator.init(begin.headers);
    try std.testing.expectEqualStrings("sid=abc; theme=dark", it.next().?.value);
    try std.testing.expectEqualStrings("Accept", it.next().?.name);
    const redirect = (try roundTrip(.{ .net_redirect = .{ .browser = 7, .request = 1, .status = 307, .flags = .{ .hsts = true }, .time_ms = 5, .url = "https://b.test/", .host = "b.test" } })).net_redirect;
    try std.testing.expect(redirect.flags.hsts);
    try std.testing.expectEqualStrings("b.test", redirect.host);
    try std.testing.expectEqual(@as(u16, 307), redirect.status);
    const response = (try roundTrip(.{ .net_response = .{ .browser = 7, .request = 1, .status = 0, .mime = "", .flags = .{ .stripped = true } } })).net_response;
    try std.testing.expect(response.flags.stripped);
    const e = (try roundTrip(.{ .net_end = .{ .browser = 7, .request = 1, .outcome = .canceled, .error_code = -3, .received = 1 << 40 } })).net_end;
    try std.testing.expectEqual(message_mod.NetOutcome.canceled, e.outcome);
    try std.testing.expectEqual(@as(i32, -3), e.error_code);
    try std.testing.expectEqual(@as(u64, 1 << 40), e.received);
    try std.testing.expectEqual(@as(u32, 9), (try roundTrip(.{ .net_dropped = .{ .browser = 7, .count = 9 } })).net_dropped.count);
    // W9d② 재검증 5 차 (B): 서비스 워커 몫으로 넘긴 수만 있어도 된다(둘 다 0 은 아니다).
    const swd = (try roundTrip(.{ .net_dropped = .{ .browser = 7, .count = 0, .sw_inflight_cap = 4 } })).net_dropped;
    try std.testing.expect(swd.count == 0 and swd.sw_inflight_cap == 4);
    const watch = (try roundTrip(.{ .net_watch = .{ .browser = 7, .on = true, .full = false, .host_count = 4, .hosts = .{ "a.test", "b.test", "127.0.0.1", "localhost" } } })).net_watch;
    try std.testing.expect(watch.on and !watch.full and !watch.any_host);
    // W9d① 적대 리뷰 3 회차: 어느 호스트든 grant 는 제 칸으로 — 사이트에 묶인 호스트와 함께 온다.
    const both = (try roundTrip(.{ .net_watch = .{ .browser = 7, .on = true, .any_host = true, .host_count = 1, .hosts = .{ "a.test", "", "", "" } } })).net_watch;
    try std.testing.expect(both.any_host and both.host_count == 1);
    try std.testing.expectEqualStrings("localhost", watch.hosts[3]);
    try std.testing.expectEqual(message_mod.Direction.to_sidecar, Tag.net_watch.direction());
    inline for (.{ Tag.net_begin, Tag.net_redirect, Tag.net_response, Tag.net_end, Tag.net_dropped }) |t| try std.testing.expectEqual(message_mod.Direction.to_maru, t.direction());
}

test "W9d①: 네트워크의 닫힌 칸은 양쪽에서 거절한다 — 요청 0, 짝이 맞지 않는 표시, 모르는 종류·결과, 상한, 꺼진 watch 의 호스트, 호스트 칸·잘린 주소의 사용자 정보(3 회차)" {
    var buf: [max_frame_bytes]u8 = undefined;
    const ok_begin: message_mod.NetBegin = .{ .browser = 1, .request = 2, .url = "https://a.test/" };
    _ = try encode(.{ .net_begin = ok_begin }, &buf);
    const bad_begins = [_]message_mod.NetBegin{
        .{ .browser = 1, .request = 0, .url = "https://a.test/" },
        .{ .browser = 1, .request = 2, .url = "" },
        .{ .browser = 1, .request = 2, .url = "https://a.test/" ++ array_repeat.repeat("x", message_mod.max_net_url_bytes) },
        .{ .browser = 1, .request = 2, .url = "https://a.test/\x1b" },
        .{ .browser = 1, .request = 2, .url = "https://a.test/", .method = "G T" },
        .{ .browser = 1, .request = 2, .url = "https://a.test/", .flags = .{ .main_frame = true, .subframe = true } },
        .{ .browser = 1, .request = 2, .url = "https://a.test/", .flags = .{ .service_worker = true, .main_frame = true } },
        // 5 회차 B1: 앞 문서 표시는 하위 프레임의 것만.
        .{ .browser = 1, .request = 2, .url = "https://a.test/", .flags = .{ .main_frame = true, .previous_document = true } },
        .{ .browser = 1, .request = 2, .url = "https://a.test/", .flags = .{ .service_worker = true, .previous_document = true } },
        .{ .browser = 1, .request = 2, .url = "https://a.test/", .resource_type = 18 },
        .{ .browser = 1, .request = 2, .url = "https://a.test/", .resource_type = 21 },
        .{ .browser = 1, .request = 2, .url = "https://a.test/", .initiator = array_repeat.repeat("x", (message_mod.max_net_origin_bytes + 1)) },
        .{ .browser = 1, .request = 2, .url = "https://a.test/", .headers = .{ .count = 2, .bytes = "\x01a\x00\x00" } },
        // W9d① 적대 리뷰 3 회차 T1: 호스트 칸은 소문자 호스트이거나 빈 글, 잘린 주소의 권한 부분에 사용자 정보가 없다.
        .{ .browser = 1, .request = 2, .url = "https://a.test/", .host = "A.test" },
        .{ .browser = 1, .request = 2, .url = "https://a.test/", .host = "a.test/x" },
        .{ .browser = 1, .request = 2, .url = "https://a.test/", .host = array_repeat.repeat("h", (message_mod.max_net_host_bytes + 1)) },
        .{ .browser = 1, .request = 2, .url = "https://u:p@a.test/long", .host = "a.test", .flags = .{ .url_truncated = true } },
    };
    for (bad_begins) |b| try std.testing.expect(std.meta.isError(encode(.{ .net_begin = b }, &buf)));
    try std.testing.expectError(error.InvalidNetwork, encode(.{ .net_redirect = .{ .browser = 1, .request = 2, .status = 99, .url = "https://a/" } }, &buf));
    try std.testing.expectError(error.InvalidNetwork, encode(.{ .net_response = .{ .browser = 1, .request = 2, .status = 1000 } }, &buf));
    try std.testing.expectError(error.InvalidNetwork, encode(.{ .net_response = .{ .browser = 1, .request = 2, .status = 200, .flags = .{ .url_truncated = true } } }, &buf));
    try std.testing.expectError(error.InvalidNetwork, encode(.{ .net_end = .{ .browser = 1, .request = 2, .outcome = .success, .error_code = -2 } }, &buf));
    try std.testing.expectError(error.InvalidNetwork, encode(.{ .net_end = .{ .browser = 1, .request = 2, .error_code = 1 } }, &buf));
    try std.testing.expectError(error.InvalidNetwork, encode(.{ .net_dropped = .{ .browser = 1, .count = 0 } }, &buf));
    try std.testing.expectError(error.InvalidNetwork, encode(.{ .net_watch = .{ .browser = 1, .on = false, .host_count = 1, .hosts = .{ "a.test", "", "", "" } } }, &buf));
    try std.testing.expectError(error.InvalidNetwork, encode(.{ .net_watch = .{ .browser = 1, .on = false, .full = true } }, &buf));
    try std.testing.expectError(error.InvalidNetwork, encode(.{ .net_watch = .{ .browser = 1, .on = false, .any_host = true } }, &buf));
    try std.testing.expectError(error.InvalidNetwork, encode(.{ .net_redirect = .{ .browser = 1, .request = 2, .status = 302, .url = "https://b/", .host = "B" } }, &buf));
    try std.testing.expectError(error.InvalidNetwork, encode(.{ .net_redirect = .{ .browser = 1, .request = 2, .status = 302, .url = "https://u@b/x", .host = "b", .flags = .{ .url_truncated = true } } }, &buf));
    _ = try encode(.{ .net_redirect = .{ .browser = 1, .request = 2, .status = 302, .url = "https://b/x", .host = "b", .flags = .{ .url_truncated = true } } }, &buf);
    // 권한이 없는 주소(`data:` 안의 `://`)는 잘려도 사용자 정보가 아니다 — 받는다.
    _ = try encode(.{ .net_begin = .{ .browser = 1, .request = 2, .url = "data:text/plain,mailto://a@b", .flags = .{ .url_truncated = true } } }, &buf);
    _ = try encode(.{ .net_begin = .{ .browser = 1, .request = 2, .url = "news:abc@x.test", .flags = .{ .url_truncated = true } } }, &buf);
    try std.testing.expectError(error.InvalidNetwork, encode(.{ .net_watch = .{ .browser = 1, .on = true, .host_count = 1, .hosts = .{ "A.test", "", "", "" } } }, &buf));
    // decode 쪽: 쓰지 않는 비트·모르는 결과·헤더 개수 어긋남.
    const body = prefix_len + common_len;
    var len = try encode(.{ .net_begin = ok_begin }, &buf);
    var bad = buf;
    bad[body + 16] = 0x80; // flags 의 앞 문서 표시만 — 하위 프레임 없이(5 회차 B1)
    try std.testing.expectError(error.InvalidNetwork, decodeExact(bad[0..len]));
    bad = buf;
    bad[body + 18] = 18; // 비은 자원 종류(W9d②: 둘째 표시 다음 칸)
    try std.testing.expectError(error.InvalidNetwork, decodeExact(bad[0..len]));
    bad = buf;
    bad[body + 17] = 0x04; // W9d②: 둘째 표시의 쓰지 않는 비트(W9d④ 가 0x02 를 `mocked` 로 썼다)
    try std.testing.expectError(error.InvalidNetwork, decodeExact(bad[0..len]));
    bad = buf;
    bad[body + 17] = 0x03; // W9d④: 가짜로 고른 요청은 본문을 CDP 로 받지 않는다(둘이 함께 오지 않는다)
    try std.testing.expectError(error.InvalidNetwork, decodeExact(bad[0..len]));
    bad = buf;
    bad[body + 17] = 0x01; // body_expected 만은 받는다
    try std.testing.expect((try decodeExact(bad[0..len])).net_begin.flags2.body_expected);
    bad = buf;
    bad[len - 3] = 1; // 헤더 개수 1 인데 바이트 0
    try std.testing.expectError(error.InvalidNetwork, decodeExact(bad[0..len]));
    len = try encode(.{ .net_end = .{ .browser = 1, .request = 2 } }, &buf);
    bad = buf;
    bad[body + 16] = 3; // 모르는 결과
    try std.testing.expectError(error.InvalidNetwork, decodeExact(bad[0..len]));
    len = try encode(.{ .net_watch = .{ .browser = 1, .on = true, .host_count = 1, .hosts = .{ "a.test", "", "", "" } } }, &buf);
    bad = buf;
    bad[body + 11] = 5; // 호스트 수가 상한을 넘는다(켬·설정·어느 호스트든 다음 칸)
    try std.testing.expectError(error.InvalidNetwork, decodeExact(bad[0..len]));
}

test "W9d①: 가장 큰 net_begin(주소 2 KiB·헤더 64 개 8 KiB·출처·호스트 상한)도 frame 상한 안에서 왕복한다" {
    var hb: net_fields_mod.HeaderBuilder = .{};
    var i: usize = 0;
    while (hb.count < message_mod.max_net_header_count) : (i += 1) {
        var nb: [8]u8 = undefined;
        if (!hb.add(std.fmt.bufPrint(&nb, "h{d}", .{i}) catch unreachable, array_repeat.repeat("v", 120))) break;
    }
    try std.testing.expectEqual(@as(u8, message_mod.max_net_header_count), hb.count);
    const url = "https://a.test/" ++ array_repeat.repeat("u", (message_mod.max_net_url_bytes - 15));
    const o = "https://" ++ array_repeat.repeat("o", (message_mod.max_net_origin_bytes - 8));
    const got = (try roundTrip(.{ .net_begin = .{ .browser = 1, .request = 1, .method = array_repeat.repeat("x", message_mod.max_net_method_bytes), .url = url, .initiator = o, .site = array_repeat.repeat("s", message_mod.max_net_origin_bytes), .host = array_repeat.repeat("h", message_mod.max_net_host_bytes), .headers = hb.block() } })).net_begin;
    try std.testing.expectEqual(message_mod.max_net_url_bytes, got.url.len);
    try std.testing.expectEqual(@as(u8, message_mod.max_net_header_count), got.headers.count);
}

test "W9d①: 네트워크 프레임을 무작위로 망가뜨려도 풀기는 무너지지 않고 풀린 값은 닫힌 칸 규칙을 지킨다" {
    var prng = std.Random.DefaultPrng.init(0x9d1);
    const r = prng.random();
    var hb: net_fields_mod.HeaderBuilder = .{};
    const headers = testHeaders(&hb);
    const seeds = [_]Message{
        .{ .net_begin = .{ .browser = 3, .request = 9, .flags = .{ .subframe = true }, .resource_type = 13, .method = "GET", .url = "https://a.test/x", .initiator = "https://b.test", .site = "a.test", .host = "a.test", .headers = headers } },
        .{ .net_redirect = .{ .browser = 3, .request = 9, .status = 302, .url = "https://c.test/", .host = "c.test", .headers = headers } },
        .{ .net_response = .{ .browser = 3, .request = 9, .status = 200, .mime = "application/json", .headers = headers } },
        .{ .net_end = .{ .browser = 3, .request = 9, .outcome = .failed, .error_code = -105, .received = 3 } },
        .{ .net_dropped = .{ .browser = 3, .count = 1 } },
        .{ .net_watch = .{ .browser = 3, .on = true, .full = true, .host_count = 1, .hosts = .{ "a.test", "", "", "" } } },
        .{ .net_watch = .{ .browser = 3, .on = true, .any_host = true } },
    };
    var buf: [max_frame_bytes]u8 = undefined;
    var ok: usize = 0;
    for (0..200_000) |i| {
        const seed = seeds[i % seeds.len];
        const len = try encode(seed, &buf);
        var frame: [512]u8 = undefined;
        @memcpy(frame[0..len], buf[0..len]);
        var n = len;
        for (0..r.intRangeAtMost(usize, 1, 6)) |_| {
            switch (r.intRangeLessThan(u8, 0, 3)) {
                0 => frame[r.intRangeLessThan(usize, 0, n)] = r.int(u8),
                1 => n = r.intRangeAtMost(usize, 1, n),
                else => if (n < frame.len) {
                    frame[n] = r.int(u8);
                    n += 1;
                },
            }
        }
        if (r.boolean() and n >= 4) std.mem.writeInt(u32, frame[0..4], @intCast(n - 4), .big);
        const m = decodeExact(frame[0..n]) catch continue;
        ok += 1;
        switch (m) {
            .net_begin => |v| try net_fields_mod.checkBegin(v),
            .net_redirect => |v| try net_fields_mod.checkRedirect(v),
            .net_response => |v| try net_fields_mod.checkResponse(v),
            .net_end => |v| try net_fields_mod.checkEnd(v),
            .net_watch => |v| try net_fields_mod.checkWatch(v),
            else => {},
        }
    }
    try std.testing.expect(ok > 0);
}

// ── 응답 본문 기록(W9d②) ─────────────────────────────────────────────────────────────────────────────────
// 시험이 증명하는 것: 본문 넷(`net_record`·`net_body_data`·`net_body_end`·`net_record_state`)과 `net_begin` 의 둘째 표시가 왕복하고 방향이
// 맞다, 바이트 배치가 골든과 같다(버전 22 — 따로 설치되는 maru 와 sidecar 가 같은 바이트를 읽는다), 닫힌 칸(세션·요청 0, 빈·큰 조각,
// 본문 상한 넘는 끝, 모르는 상태, 잡지 않은 본문의 크기·글 표시, 켬과 세션 어긋남)은 양쪽에서 거절한다, 무작위로 망가뜨려도 풀린 값은 규칙을
// 지킨다. 브라우저 탭에서 중요한 이유 — 본문 바이트는 페이지·서버가 고른 것이고 maru 는 sidecar 를 공격 입력으로 다룬다.

test "W9d②: 본문 기록 넷이 왕복하고 방향이 맞다 — net_begin 의 body_expected 도" {
    const rec = (try roundTrip(.{ .net_record = .{ .browser = 7, .on = true, .session = 0xfffffffe } })).net_record;
    try std.testing.expect(rec.on and rec.session == 0xfffffffe);
    try std.testing.expect(!(try roundTrip(.{ .net_record = .{ .browser = 7, .on = false } })).net_record.on);
    const big = array_repeat.repeat("가", 5000); // 15 000 바이트 — 조각 상한 16 KiB 안
    const data = (try roundTrip(.{ .net_body_data = .{ .browser = 7, .session = 3, .request = std.math.maxInt(u64) - 2, .offset = 1024 * 1024 - big.len, .bytes = big } })).net_body_data;
    try std.testing.expectEqualStrings(big, data.bytes);
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64) - 2), data.request);
    const end = (try roundTrip(.{ .net_body_end = .{ .browser = 7, .session = 3, .request = 5, .state = .captured, .flags = .{ .binary = true, .credentialed = true }, .size = 1024 * 1024, .decoded = 1 << 40 } })).net_body_end;
    try std.testing.expect(end.state == .captured and end.flags.binary and end.flags.credentialed and !end.flags.redecoded);
    try std.testing.expectEqual(@as(u64, 1 << 40), end.decoded);
    inline for (@import("type_info_fields").fields(message_mod.NetBodyState)) |f| {
        const st: message_mod.NetBodyState = @fromBackingInt(@intCast(f.value));
        try std.testing.expectEqual(st, (try roundTrip(.{ .net_body_end = .{ .browser = 7, .session = 3, .request = 5, .state = st } })).net_body_end.state);
    }
    inline for (@import("type_info_fields").fields(message_mod.NetRecordStatus)) |f| {
        const st: message_mod.NetRecordStatus = @fromBackingInt(@intCast(f.value));
        try std.testing.expectEqual(st, (try roundTrip(.{ .net_record_state = .{ .browser = 7, .session = 3, .status = st } })).net_record_state.status);
    }
    const begin = (try roundTrip(.{ .net_begin = .{ .browser = 7, .request = 9, .flags2 = .{ .body_expected = true }, .url = "https://a.test/", .host = "a.test" } })).net_begin;
    try std.testing.expect(begin.flags2.body_expected);
    try std.testing.expectEqual(message_mod.Direction.to_sidecar, Tag.net_record.direction());
    inline for (.{ Tag.net_body_data, Tag.net_body_end, Tag.net_record_state }) |t| try std.testing.expectEqual(message_mod.Direction.to_maru, t.direction());
}

test "W9d②: 본문 frame 의 바이트 배치 골든(버전 30 — devtools_call 의 frame 이 올렸다, 본문 frame 의 배치는 22 와 같다) — net_record·net_body_end·net_body_data·net_record_state" {
    var buf: [128]u8 = undefined;
    var len = try encode(.{ .net_record = .{ .browser = 0x0102, .on = true, .session = 0x0a0b0c0d } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 20, 'M', 'W', 'E', 'B', 0, 35, 135, 0, 0, 0, 0, 0, 0, 1, 2, 1, 0x0a, 0x0b, 0x0c, 0x0d }, buf[0..len]);
    len = try encode(.{ .net_body_end = .{ .browser = 1, .session = 2, .request = 3, .state = .captured, .flags = .{ .redecoded = true, .credentialed = true }, .size = 0x0100, .decoded = 0x0200 } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{
        0, 0, 0, 41, 'M', 'W', 'E', 'B', 0, 35, 75, // 머리
        0, 0, 0, 0, 0, 0, 0, 1, // browser
        0, 0, 0, 2, // session
        0, 0, 0, 0, 0, 0, 0, 3, // request
        0, 0b1010, // state captured · flags(redecoded·credentialed)
        0, 0, 1, 0, // size
        0, 0, 0, 0, 0, 0, 2, 0, // decoded
    }, buf[0..len]);
    len = try encode(.{ .net_body_data = .{ .browser = 1, .session = 2, .request = 3, .offset = 4, .bytes = "hi" } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 35, 'M', 'W', 'E', 'B', 0, 35, 74, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 3, 0, 0, 0, 4, 0, 2, 'h', 'i' }, buf[0..len]);
    len = try encode(.{ .net_record_state = .{ .browser = 1, .session = 2, .status = .failed } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 20, 'M', 'W', 'E', 'B', 0, 35, 76, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 2, 3 }, buf[0..len]);
}

test "W9d②: 본문의 닫힌 칸은 양쪽에서 거절한다 — 세션·요청 0, 빈·큰 조각, 본문 상한 넘는 끝, 잡지 않은 본문의 크기·글 표시, 켬과 세션 어긋남" {
    var buf: [max_frame_bytes]u8 = undefined;
    const over = array_repeat.repeat("x", (message_mod.net_body_chunk_bytes + 1));
    const bad = [_]Message{
        .{ .net_record = .{ .browser = 1, .on = true, .session = 0 } },
        .{ .net_record = .{ .browser = 1, .on = false, .session = 4 } },
        .{ .net_body_data = .{ .browser = 1, .session = 0, .request = 2, .offset = 0, .bytes = "a" } },
        .{ .net_body_data = .{ .browser = 1, .session = 1, .request = 0, .offset = 0, .bytes = "a" } },
        .{ .net_body_data = .{ .browser = 1, .session = 1, .request = 2, .offset = 0, .bytes = "" } },
        .{ .net_body_data = .{ .browser = 1, .session = 1, .request = 2, .offset = 0, .bytes = over } },
        .{ .net_body_data = .{ .browser = 1, .session = 1, .request = 2, .offset = message_mod.max_net_body_bytes, .bytes = "a" } },
        .{ .net_body_end = .{ .browser = 1, .session = 0, .request = 2, .state = .captured } },
        .{ .net_body_end = .{ .browser = 1, .session = 1, .request = 0, .state = .captured } },
        .{ .net_body_end = .{ .browser = 1, .session = 1, .request = 2, .state = .captured, .size = message_mod.max_net_body_bytes + 1 } },
        .{ .net_body_end = .{ .browser = 1, .session = 1, .request = 2, .state = .over_cap, .size = 5 } },
        .{ .net_body_end = .{ .browser = 1, .session = 1, .request = 2, .state = .not_text, .flags = .{ .binary = true } } },
        .{ .net_body_end = .{ .browser = 1, .session = 1, .request = 2, .state = .unmatched, .flags = .{ .redecoded = true } } },
        .{ .net_body_end = .{ .browser = 1, .session = 1, .request = 2, .state = .captured, .flags = .{ .redecoded = true, .chromium_decoded = true } } },
        .{ .net_body_end = .{ .browser = 1, .session = 1, .request = 2, .state = .captured, .flags = .{ .binary = true, .redecoded = true } } },
        .{ .net_body_end = .{ .browser = 1, .session = 1, .request = 2, .state = .captured, .flags = .{ ._reserved = 1 } } },
        .{ .net_record_state = .{ .browser = 1, .session = 0, .status = .on } },
        .{ .net_record_state = .{ .browser = 1, .session = 0, .status = .paused } },
    };
    for (bad) |m| try std.testing.expect(std.meta.isError(encode(m, &buf)));
    _ = try encode(.{ .net_record_state = .{ .browser = 1, .session = 0, .status = .off } }, &buf); // 꺼짐은 세션이 없어도
    _ = try encode(.{ .net_body_end = .{ .browser = 1, .session = 1, .request = 2, .state = .unmatched, .flags = .{ .credentialed = true } } }, &buf); // 자격 표시는 어느 상태든
    // decode 쪽: 모르는 상태·기록 상태, 조각 길이 상한.
    const body = prefix_len + common_len;
    var len = try encode(.{ .net_body_end = .{ .browser = 1, .session = 1, .request = 2, .state = .busy } }, &buf);
    var b = buf;
    // 모르는 본문 상태 — 마지막 상태 다음 값(상태가 늘어도 「모르는 값」 으로 남게).
    b[body + 20] = @as(u8, @intCast(std.enums.values(message_mod.NetBodyState).len));
    try std.testing.expectError(error.InvalidNetwork, decodeExact(b[0..len]));
    b = buf;
    b[body + 21] = 0x10; // 쓰지 않는 표시 비트
    try std.testing.expectError(error.InvalidNetwork, decodeExact(b[0..len]));
    len = try encode(.{ .net_record_state = .{ .browser = 1, .session = 1, .status = .on } }, &buf);
    b = buf;
    b[body + 12] = 4;
    try std.testing.expectError(error.InvalidNetwork, decodeExact(b[0..len]));
    len = try encode(.{ .net_body_data = .{ .browser = 1, .session = 1, .request = 2, .offset = 0, .bytes = "ab" } }, &buf);
    b = buf;
    b[body + 24] = 0x40; // 조각 길이 16 KiB 넘게(길이가 frame 과 어긋나기 전에 상한으로)
    try std.testing.expect(std.meta.isError(decodeExact(b[0..len])));
    len = try encode(.{ .net_record = .{ .browser = 1, .on = true, .session = 1 } }, &buf);
    b = buf;
    b[body + 8] = 2; // bool 이 아니다
    try std.testing.expect(std.meta.isError(decodeExact(b[0..len])));
}

test "W9d②: 가장 큰 본문 조각(16 KiB)도 frame 상한 안에서 왕복하고, 본문 상한의 마지막 조각까지 받는다" {
    const chunk = array_repeat.repeat("z", message_mod.net_body_chunk_bytes);
    const got = (try roundTrip(.{ .net_body_data = .{ .browser = 1, .session = 1, .request = 1, .offset = message_mod.max_net_body_bytes - chunk.len, .bytes = chunk } })).net_body_data;
    try std.testing.expectEqual(message_mod.net_body_chunk_bytes, got.bytes.len);
}

test "W9d②: 본문 frame 을 무작위로 망가뜨려도 풀기는 무너지지 않고 풀린 값은 닫힌 칸 규칙을 지킨다" {
    var prng = std.Random.DefaultPrng.init(0x9d2);
    const r = prng.random();
    const seeds = [_]Message{
        .{ .net_record = .{ .browser = 3, .on = true, .session = 9 } },
        .{ .net_body_data = .{ .browser = 3, .session = 9, .request = 8, .offset = 0, .bytes = "{\"k\":\"v\"}" } },
        .{ .net_body_end = .{ .browser = 3, .session = 9, .request = 8, .state = .captured, .flags = .{ .chromium_decoded = true }, .size = 9, .decoded = 9 } },
        .{ .net_body_end = .{ .browser = 3, .session = 9, .request = 8, .state = .ambiguous } },
        .{ .net_record_state = .{ .browser = 3, .session = 9, .status = .on } },
        .{ .net_begin = .{ .browser = 3, .request = 8, .flags2 = .{ .body_expected = true }, .url = "https://a.test/x", .host = "a.test" } },
    };
    var buf: [max_frame_bytes]u8 = undefined;
    var ok: usize = 0;
    for (0..200_000) |i| {
        const seed = seeds[i % seeds.len];
        const len = try encode(seed, &buf);
        var frame: [512]u8 = undefined;
        @memcpy(frame[0..len], buf[0..len]);
        var n = len;
        for (0..r.intRangeAtMost(usize, 1, 6)) |_| {
            switch (r.intRangeLessThan(u8, 0, 3)) {
                0 => frame[r.intRangeLessThan(usize, 0, n)] = r.int(u8),
                1 => n = r.intRangeAtMost(usize, 1, n),
                else => if (n < frame.len) {
                    frame[n] = r.int(u8);
                    n += 1;
                },
            }
        }
        if (r.boolean() and n >= 4) std.mem.writeInt(u32, frame[0..4], @intCast(n - 4), .big);
        const m = decodeExact(frame[0..n]) catch continue;
        ok += 1;
        switch (m) {
            .net_record => |v| try net_fields_mod.checkRecord(v),
            .net_body_data => |v| try net_fields_mod.checkBodyData(v),
            .net_body_end => |v| try net_fields_mod.checkBodyEnd(v),
            .net_record_state => |v| try net_fields_mod.checkRecordState(v),
            .net_begin => |v| try net_fields_mod.checkBegin(v),
            else => {},
        }
    }
    try std.testing.expect(ok > 0);
}

// ── 요청 막기(W9d③) ─────────────────────────────────────────────────────────────────────────────────────
// 시험이 증명하는 것: 막기 셋(`net_block`·`net_block_state`·`net_block_hits`)과 바뀐 칸(`net_end` 의 막기 표시·규칙 번호, `error_page` 의 오류 번호·
// 막은 규칙, `navigate`·`nav_action` 의 `user`)이 왕복하고 방향이 맞다, 바이트 배치가 골든과 같다(버전 30 — 배치는 23 과 같다), 닫힌 칸(규칙 수·번호 0·중복·종류
// 마스크·호스트·정규형이 아닌 패턴·엄격 사이트, 빈 차이, 표시의 짝)은 양쪽에서 거절한다, 가장 큰 막기 frame(규칙 32 개·사이트·패턴 상한)이
// frame 상한 안에서 왕복한다, 무작위로 망가뜨려도 풀린 값은 규칙을 지킨다. 브라우저 탭에서 중요한 이유 — 막기 규칙이 사용자 탭의 요청을 막는다
// (maru 와 sidecar 가 같은 규칙을 봐야 하고, sidecar 가 보낸 수는 공격 입력으로 다룬다).

fn testBlock(count: u8) message_mod.NetBlock {
    var v: message_mod.NetBlock = .{ .browser = 7, .generation = 3, .strict_site = "a.test", .count = count };
    const patterns = [_][]const u8{ "https://a.test/api", "*://*.track.test/*", "http://127.0.0.1:5555/blk/*" };
    for (v.rules[0..count], 0..) |*r, i| r.* = .{ .id = @intCast(i + 1), .types = if (i % 2 == 0) 0 else 1 << 4, .site = "a.test", .pattern = patterns[i % patterns.len] };
    return v;
}

test "W9d③: 막기 셋과 바뀐 칸이 왕복하고 방향이 맞다 — 규칙·엄격 사이트·상태·수·끝의 막기 표시·오류 페이지·사용자 이동" {
    const b = (try roundTrip(.{ .net_block = testBlock(3) })).net_block;
    try std.testing.expectEqual(@as(u8, 3), b.count);
    try std.testing.expectEqual(@as(u32, 3), b.generation);
    try std.testing.expectEqualStrings("a.test", b.strict_site);
    try std.testing.expectEqualStrings("*://*.track.test/*", b.rules[1].pattern);
    try std.testing.expectEqual(@as(u32, 1 << 4), b.rules[1].types);
    const off = (try roundTrip(.{ .net_block = .{ .browser = 7, .generation = 4 } })).net_block; // 모두 지움·엄격 끔
    try std.testing.expect(off.count == 0 and off.strict_site.len == 0);
    inline for (@import("type_info_fields").fields(message_mod.NetStrictState)) |f| {
        const st: message_mod.NetStrictState = @fromBackingInt(@intCast(f.value));
        try std.testing.expectEqual(st, (try roundTrip(.{ .net_block_state = .{ .browser = 7, .generation = 9, .ok = true, .strict = st } })).net_block_state.strict);
    }
    var hits: message_mod.NetBlockHits = .{ .browser = 7, .unrecorded = 2, .skipped_unknown_page = 1, .sw_shared_with_unruled_tab = true, .count = 2 };
    hits.entries[0] = .{ .rule_id = 1, .hits = 5 };
    hits.entries[1] = .{ .rule_id = 9, .sw_hits = 1, .sw_not_applied = std.math.maxInt(u32) };
    const h = (try roundTrip(.{ .net_block_hits = hits })).net_block_hits;
    try std.testing.expect(h.sw_shared_with_unruled_tab and h.unrecorded == 2 and h.skipped_unknown_page == 1);
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), h.entries[1].sw_not_applied);
    const e = (try roundTrip(.{ .net_end = .{ .browser = 7, .request = 1, .outcome = .failed, .error_code = -20, .flags = .{ .blocked = true }, .rule_id = 4 } })).net_end;
    try std.testing.expect(e.flags.blocked and e.rule_id == 4);
    const sw = (try roundTrip(.{ .net_end = .{ .browser = 7, .request = 1, .flags = .{ .sw_not_applied = true }, .rule_id = 2 } })).net_end;
    try std.testing.expect(sw.flags.sw_not_applied and !sw.flags.blocked);
    const ep = (try roundTrip(.{ .error_page = .{ .browser = 7, .error_code = -2, .blocked_rule = 6 } })).error_page;
    try std.testing.expect(ep.error_code == -2 and ep.blocked_rule == 6);
    try std.testing.expect((try roundTrip(.{ .navigate = .{ .browser = 7, .url = "https://a.test/", .user = true } })).navigate.user);
    try std.testing.expect(!(try roundTrip(.{ .navigate = .{ .browser = 7, .url = "https://a.test/" } })).navigate.user);
    try std.testing.expect((try roundTrip(.{ .nav_action = .{ .browser = 7, .action = .back, .user = true } })).nav_action.user);
    try std.testing.expectEqual(message_mod.Direction.to_sidecar, Tag.net_block.direction());
    inline for (.{ Tag.net_block_state, Tag.net_block_hits }) |t| try std.testing.expectEqual(message_mod.Direction.to_maru, t.direction());
}

test "W9d③: 막기 frame 의 바이트 배치 골든(버전 30 — devtools_call 의 frame 이 올렸다; error_page 는 끝에 주소 칸(29), 나머지 배치는 23 과 같다) — net_block·net_block_state·net_block_hits·net_end·error_page·navigate·nav_action" {
    var buf: [256]u8 = undefined;
    var v: message_mod.NetBlock = .{ .browser = 1, .generation = 0x0102, .strict_site = "a.t", .count = 1 };
    v.rules[0] = .{ .id = 5, .types = 0x10, .site = "a.t", .pattern = "https://a.t/x" };
    var len = try encode(.{ .net_block = v }, &buf);
    try std.testing.expectEqualSlices(u8, &.{
        0, 0, 0, 51, 'M', 'W', 'E', 'B', 0, 35, 136, // 머리
        0, 0, 0, 0, 0, 0, 0, 1, // browser
        0, 0, 1, 2, // generation
        3, 'a', '.', 't', // 엄격 사이트
        1, // 규칙 수
        0, 0, 0, 5, // 번호
        0, 0, 0, 0x10, // 종류 마스크(image)
        3, 'a', '.', 't', // 사이트
        0, 13, 'h', 't', 't', 'p', 's', ':', '/', '/', 'a', '.', 't', '/', 'x', // 패턴
    }, buf[0..len]);
    len = try encode(.{ .net_block_state = .{ .browser = 1, .generation = 2, .ok = true, .strict = .failed } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 21, 'M', 'W', 'E', 'B', 0, 35, 77, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 2, 1, 2 }, buf[0..len]);
    var hits: message_mod.NetBlockHits = .{ .browser = 1, .generation = 9, .unrecorded = 2, .skipped_unknown_page = 3, .strict_redirect_missed = 4, .strict_redirect_bypassed = 5, .sw_shared_with_unruled_tab = true, .count = 1 };
    hits.entries[0] = .{ .rule_id = 5, .hits = 6, .sw_hits = 7, .sw_not_applied = 8 };
    len = try encode(.{ .net_block_hits = hits }, &buf);
    try std.testing.expectEqualSlices(u8, &.{
        0, 0, 0, 53, 'M', 'W', 'E', 'B', 0, 35, 78, // 머리
        0, 0, 0, 0, 0, 0, 0, 1, // browser
        0, 0, 0, 9, // 세대
        0, 0, 0, 2, 0, 0, 0, 3, // 기록 없이 막음·페이지 모름
        0, 0, 0, 4, 0, 0, 0, 5, // 엄격 리다이렉트 — 들어와 덮지 못함·나가며 건너뜀
        1, 1, // 나눔·항목 수
        0, 0, 0, 5, 0, 0, 0, 6, 0, 0, 0, 7, 0, 0, 0, 8, // 규칙 5 의 수
    }, buf[0..len]);
    len = try encode(.{ .net_end = .{ .browser = 1, .request = 2, .outcome = .failed, .error_code = -20, .received = 0, .time_ms = 3, .flags = .{ .blocked = true }, .rule_id = 5 } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{
        0, 0, 0, 49, 'M', 'W', 'E', 'B', 0, 35, 72, // 머리
        0, 0, 0, 0, 0, 0, 0, 1, // browser
        0, 0, 0, 0, 0, 0, 0, 2, // request
        2, // failed
        0xff, 0xff, 0xff, 0xec, // -20
        0, 0, 0, 0, 0, 0, 0, 0, // received
        0, 0, 0, 0, 0, 0, 0, 3, // time
        1, // 표시(blocked)
        0, 0, 0, 5, // 규칙
    }, buf[0..len]);
    len = try encode(.{ .error_page = .{ .browser = 1, .error_code = -20, .blocked_rule = 5 } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 27, 'M', 'W', 'E', 'B', 0, 35, 68, 0, 0, 0, 0, 0, 0, 0, 1, 0xff, 0xff, 0xff, 0xec, 0, 0, 0, 5, 0, 0, 0, 0 }, buf[0..len]);
    // wire 29: 실패한 주소.
    len = try encode(.{ .error_page = .{ .browser = 1, .error_code = -105, .url = "http://x/" } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 36, 'M', 'W', 'E', 'B', 0, 35, 68, 0, 0, 0, 0, 0, 0, 0, 1, 0xff, 0xff, 0xff, 0x97, 0, 0, 0, 0, 0, 0, 0, 9, 'h', 't', 't', 'p', ':', '/', '/', 'x', '/' }, buf[0..len]);
    len = try encode(.{ .navigate = .{ .browser = 1, .url = "a:", .user = true } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 22, 'M', 'W', 'E', 'B', 0, 35, 6, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 2, 'a', ':', 1 }, buf[0..len]);
    len = try encode(.{ .nav_action = .{ .browser = 1, .action = .reload, .user = true } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 17, 'M', 'W', 'E', 'B', 0, 35, 9, 0, 0, 0, 0, 0, 0, 0, 1, 2, 1 }, buf[0..len]);
}

test "wire 29: error_page 의 실패 주소 — 왕복(빈 글·마지막 홉·상한 정확히), 제어 문자·잘못된 UTF-8·상한 넘침은 양쪽에서 거절한다" {
    var buf: [max_frame_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("", (try roundTrip(.{ .error_page = .{ .browser = 3, .error_code = -105 } })).error_page.url);
    try std.testing.expectEqualStrings("http://127.0.0.1:1/af-hop", (try roundTrip(.{ .error_page = .{ .browser = 3, .error_code = -312, .url = "http://127.0.0.1:1/af-hop" } })).error_page.url);
    const full = "http://a/" ++ array_repeat.repeat("x", wire.max_url_bytes - "http://a/".len);
    try std.testing.expectEqual(wire.max_url_bytes, (try roundTrip(.{ .error_page = .{ .browser = 3, .error_code = -2, .url = full } })).error_page.url.len);
    for ([_][]const u8{ "http://a/\x01", "http://a/\xff", full ++ "x" }) |bad| {
        try std.testing.expect(std.meta.isError(encode(.{ .error_page = .{ .browser = 3, .error_code = -2, .url = bad } }, &buf)));
    }
    // 손으로 만든 frame — 주소 바이트를 제어 문자로 바꾸면 decoder 도 거절한다.
    const len = try encode(.{ .error_page = .{ .browser = 3, .error_code = -2, .url = "http://a/z" } }, &buf);
    var bad = buf;
    bad[len - 1] = 0x07;
    try std.testing.expect(std.meta.isError(decodeExact(bad[0..len])));
    // 길이 칸이 상한을 넘으면 본문을 읽기 전에 거절한다.
    var long = buf;
    std.mem.writeInt(u32, long[len - 14 ..][0..4], @intCast(wire.max_url_bytes + 1), .big);
    try std.testing.expect(std.meta.isError(decodeExact(long[0..len])));
}

test "W9d③: 막기의 닫힌 칸은 양쪽에서 거절한다 — 규칙 33 개·번호 0·중복·모르는 종류 비트·서비스 워커 종류·대문자 사이트·풀리지 않는 패턴·정규형이 아닌 패턴·엄격 사이트, 빈 차이, 표시의 짝, 양수 오류" {
    var buf: [max_frame_bytes]u8 = undefined;
    _ = try encode(.{ .net_block = testBlock(3) }, &buf);
    var bad_blocks: [9]message_mod.NetBlock = undefined;
    for (&bad_blocks) |*b| b.* = testBlock(3);
    bad_blocks[0].rules[1].id = 0;
    bad_blocks[1].rules[2].id = 1;
    bad_blocks[2].rules[0].types = 1 << 21;
    bad_blocks[3].rules[0].types = 1 << 15; // service_worker
    bad_blocks[4].rules[0].site = "A.test";
    bad_blocks[5].rules[0].pattern = "ws://a.test/";
    bad_blocks[6].rules[0].pattern = "HTTPS://a.test/api"; // 정규형이 아니다
    bad_blocks[7].strict_site = "a.test/x";
    bad_blocks[8].rules[0].site = "";
    for (bad_blocks) |b| try std.testing.expect(std.meta.isError(encode(.{ .net_block = b }, &buf)));
    var many = testBlock(3);
    many.count = 33;
    try std.testing.expect(std.meta.isError(encode(.{ .net_block = many }, &buf)));
    try std.testing.expectError(error.InvalidNetwork, encode(.{ .net_block_state = .{ .browser = 1, .generation = 1, .ok = false, .strict = .on } }, &buf));
    try std.testing.expectError(error.InvalidNetwork, encode(.{ .net_block_hits = .{ .browser = 1 } }, &buf)); // 빈 차이
    var zero_entry: message_mod.NetBlockHits = .{ .browser = 1, .count = 1 };
    zero_entry.entries[0] = .{ .rule_id = 1 };
    try std.testing.expectError(error.InvalidNetwork, encode(.{ .net_block_hits = zero_entry }, &buf));
    zero_entry.entries[0] = .{ .rule_id = 0, .hits = 1 };
    try std.testing.expectError(error.InvalidNetwork, encode(.{ .net_block_hits = zero_entry }, &buf));
    var dup: message_mod.NetBlockHits = .{ .browser = 1, .count = 2 };
    dup.entries[0] = .{ .rule_id = 3, .hits = 1 };
    dup.entries[1] = .{ .rule_id = 3, .hits = 1 };
    try std.testing.expectError(error.InvalidNetwork, encode(.{ .net_block_hits = dup }, &buf));
    const bad_ends = [_]message_mod.NetEnd{
        .{ .browser = 1, .request = 2, .outcome = .failed, .error_code = -20, .flags = .{ .blocked = true } }, // 규칙 없음
        .{ .browser = 1, .request = 2, .outcome = .failed, .error_code = -20, .rule_id = 3 }, // 표시 없음
        .{ .browser = 1, .request = 2, .outcome = .success, .flags = .{ .blocked = true }, .rule_id = 3 }, // 막힌 요청이 성공
        .{ .browser = 1, .request = 2, .outcome = .failed, .error_code = -20, .flags = .{ .blocked = true, .sw_not_applied = true }, .rule_id = 3 },
        .{ .browser = 1, .request = 2, .flags = .{ ._reserved = 1 } },
    };
    for (bad_ends) |e| try std.testing.expectError(error.InvalidNetwork, encode(.{ .net_end = e }, &buf));
    try std.testing.expectError(error.InvalidNetwork, encode(.{ .error_page = .{ .browser = 1, .error_code = 0 } }, &buf));
    try std.testing.expectError(error.InvalidNetwork, encode(.{ .error_page = .{ .browser = 1, .error_code = 2 } }, &buf));
    // decode 쪽: 모르는 엄격 상태, bool 아닌 user, 패턴 길이 상한.
    const body = prefix_len + common_len;
    var len = try encode(.{ .net_block_state = .{ .browser = 1, .generation = 1, .ok = true } }, &buf);
    var b = buf;
    b[body + 13] = 3;
    try std.testing.expectError(error.InvalidNetwork, decodeExact(b[0..len]));
    len = try encode(.{ .navigate = .{ .browser = 1, .url = "https://a.test/" } }, &buf);
    b = buf;
    b[len - 1] = 2;
    try std.testing.expect(std.meta.isError(decodeExact(b[0..len])));
    len = try encode(.{ .nav_action = .{ .browser = 1, .action = .back } }, &buf);
    b = buf;
    b[len - 1] = 7;
    try std.testing.expect(std.meta.isError(decodeExact(b[0..len])));
}

test "W9d③: 가장 큰 net_block(규칙 32 개 — 사이트 253·패턴 512 바이트·엄격 사이트 253)도 frame 상한 안에서 왕복한다" {
    var v: message_mod.NetBlock = .{ .browser = 1, .generation = std.math.maxInt(u32), .count = message_mod.max_net_block_rules };
    const host = array_repeat.repeat("h", message_mod.max_net_host_bytes);
    const pattern = "https://a.test/" ++ array_repeat.repeat("p", message_mod.max_net_block_pattern_bytes - 15);
    v.strict_site = host;
    for (&v.rules, 0..) |*r, i| r.* = .{ .id = @intCast(i + 1), .types = @import("net_block.zig").types_mask_valid, .site = host, .pattern = pattern };
    const got = (try roundTrip(.{ .net_block = v })).net_block;
    try std.testing.expectEqual(@as(u8, message_mod.max_net_block_rules), got.count);
    try std.testing.expectEqual(message_mod.max_net_block_pattern_bytes, got.rules[31].pattern.len);
    var buf: [max_frame_bytes]u8 = undefined;
    const len = try encode(.{ .net_block = v }, &buf);
    try std.testing.expect(len > 24 * 1024 and len <= max_frame_bytes); // 계획 §8 의 어림(약 25 KiB) — 실제 25 110 바이트(`stream.zig` 의 v20b R14f 가 수를 고정한다)
}

test "W9d③: 막기 frame 을 무작위로 망가뜨려도 풀기는 무너지지 않고 풀린 값은 닫힌 칸 규칙을 지킨다" {
    var prng = std.Random.DefaultPrng.init(0x9d3);
    const r = prng.random();
    var hits: message_mod.NetBlockHits = .{ .browser = 3, .unrecorded = 1, .count = 1 };
    hits.entries[0] = .{ .rule_id = 2, .hits = 3 };
    const seeds = [_]Message{
        .{ .net_block = testBlock(3) },
        .{ .net_block_state = .{ .browser = 3, .generation = 2, .ok = true, .strict = .on } },
        .{ .net_block_hits = hits },
        .{ .net_end = .{ .browser = 3, .request = 9, .outcome = .failed, .error_code = -20, .flags = .{ .blocked = true }, .rule_id = 2 } },
        .{ .error_page = .{ .browser = 3, .error_code = -20, .blocked_rule = 2 } },
        .{ .navigate = .{ .browser = 3, .url = "https://a.test/", .user = true } },
        .{ .nav_action = .{ .browser = 3, .action = .forward, .user = true } },
    };
    var buf: [max_frame_bytes]u8 = undefined;
    var ok: usize = 0;
    for (0..200_000) |i| {
        const seed = seeds[i % seeds.len];
        const len = try encode(seed, &buf);
        var frame: [512]u8 = undefined;
        @memcpy(frame[0..len], buf[0..len]);
        var n = len;
        for (0..r.intRangeAtMost(usize, 1, 6)) |_| {
            switch (r.intRangeLessThan(u8, 0, 3)) {
                0 => frame[r.intRangeLessThan(usize, 0, n)] = r.int(u8),
                1 => n = r.intRangeAtMost(usize, 1, n),
                else => if (n < frame.len) {
                    frame[n] = r.int(u8);
                    n += 1;
                },
            }
        }
        if (r.boolean() and n >= 4) std.mem.writeInt(u32, frame[0..4], @intCast(n - 4), .big);
        const m = decodeExact(frame[0..n]) catch continue;
        ok += 1;
        switch (m) {
            .net_block => |v| try net_fields_mod.checkBlock(v),
            .net_block_state => |v| try net_fields_mod.checkBlockState(v),
            .net_block_hits => |v| try net_fields_mod.checkBlockHits(v),
            .net_end => |v| try net_fields_mod.checkEnd(v),
            .error_page => |v| try net_fields_mod.checkErrorPage(v),
            else => {},
        }
    }
    try std.testing.expect(ok > 0);
}

// ── 가짜 응답(W9d④) ─────────────────────────────────────────────────────────────────────────────────────
// 시험이 증명하는 것: 가짜 여섯(`net_mock_rule`·`net_mock_body`·`net_mock_commit`·`net_mock_state`·`net_mock_ack`·`net_mock_hits`)과 바뀐 칸(`net_end`
// 의 `mocked`·`mock_redirected`, `net_begin` 둘째 표시의 `mocked`)이 왕복하고 방향이 맞다, 바이트 배치가 골든과 같다(버전 30 — 배치는 24 와 같다), 닫힌 칸(번호 0·
// 차례·종류·메서드·표시와 실행 사이트의 짝·정규형 패턴·상태·본문 번호와 길이·본문 금지 상태·content_type·그려지는 종류·Location·허용 목록 밖
// 머리·Location 머리, 조각 범위, 빈 차이, 표시의 짝)은 양쪽에서 거절한다, 가장 큰 규칙 frame(머리 32 개·8 KiB·Location 2 KiB·패턴 512)이 frame
// 상한 안에서 왕복한다, 무작위로 망가뜨려도 풀린 값은 규칙을 지킨다. 브라우저 탭에서 중요한 이유 — 가짜 응답은 그 사이트로서 페이지에 들어간다
// (maru 와 sidecar 가 같은 규칙을 봐야 하고 — 머리 허용 목록·다운로드 거절 — sidecar 가 보낸 수와 확인은 공격 입력으로 다룬다).

fn testMockHeaders(b: *net_fields_mod.HeaderBuilder) message_mod.NetHeaderBlock {
    _ = b.add("Access-Control-Allow-Origin", "*");
    _ = b.add("X-Mock", "1");
    return b.block();
}

fn testMockRule(hb: *net_fields_mod.HeaderBuilder) message_mod.NetMockRule {
    return .{
        .browser = 7,
        .generation = 3,
        .index = 1,
        .id = 9,
        .types = 1 << 13,
        .methods = 1 | 4,
        .flags = .{ .exec_site_bound = true, .human_nav_real = true },
        .site = "a.test",
        .exec_site = "a.test",
        .pattern = "https://a.test/api/*",
        .status = 200,
        .body_id = 5,
        .body_len = 15,
        .content_type = "application/json",
        .headers = testMockHeaders(hb),
    };
}

test "W9d④: 가짜 여섯과 바뀐 칸이 왕복하고 방향이 맞다 — 규칙·본문 조각·맺음·상태·확인·수·끝의 가짜 표시·시작의 mocked" {
    var hb: net_fields_mod.HeaderBuilder = .{};
    const r = (try roundTrip(.{ .net_mock_rule = testMockRule(&hb) })).net_mock_rule;
    try std.testing.expect(r.id == 9 and r.index == 1 and r.generation == 3 and r.methods == 5 and r.flags.exec_site_bound and r.flags.human_nav_real);
    try std.testing.expectEqualStrings("application/json", r.content_type);
    try std.testing.expectEqual(@as(u8, 2), r.headers.count);
    const redirect = (try roundTrip(.{ .net_mock_rule = .{ .browser = 7, .generation = 1, .id = 2, .site = "a.test", .pattern = "https://a.test/r", .status = 302, .content_type = "text/plain; charset=utf-8", .location = "/next" } })).net_mock_rule;
    try std.testing.expectEqualStrings("/next", redirect.location);
    const body = (try roundTrip(.{ .net_mock_body = .{ .browser = 7, .body_id = 5, .offset = 3, .total = 15, .bytes = "hello" } })).net_mock_body;
    try std.testing.expect(body.offset == 3 and body.total == 15);
    try std.testing.expectEqualStrings("hello", body.bytes);
    const commit = (try roundTrip(.{ .net_mock_commit = .{ .browser = 7, .generation = 3, .count = 2, .strict_site = "a.test" } })).net_mock_commit;
    try std.testing.expect(commit.count == 2);
    try std.testing.expectEqualStrings("a.test", commit.strict_site);
    try std.testing.expect((try roundTrip(.{ .net_mock_commit = .{ .browser = 7, .generation = 4 } })).net_mock_commit.count == 0); // 모두 지움
    inline for (@import("type_info_fields").fields(message_mod.NetStrictState)) |f| {
        const st: message_mod.NetStrictState = @fromBackingInt(@intCast(f.value));
        try std.testing.expectEqual(st, (try roundTrip(.{ .net_mock_state = .{ .browser = 7, .generation = 9, .ok = true, .strict = st } })).net_mock_state.strict);
    }
    try std.testing.expectEqual(@as(u32, 65536), (try roundTrip(.{ .net_mock_ack = .{ .browser = 7, .body_id = 5, .received = 65536 } })).net_mock_ack.received);
    var hits: message_mod.NetMockHits = .{ .browser = 7, .unrecorded = 1, .busy = 88, .skipped_unknown_page = 2, .page_controlled = true, .count = 2 };
    hits.entries[0] = .{ .rule_id = 1, .hits = 5 };
    hits.entries[1] = .{ .rule_id = 9, .sw_not_mocked = std.math.maxInt(u32) };
    hits.entries[2] = .{ .rule_id = 10, .frame_not_mocked = 3 }; // 허락 밖 프레임의 수만 있는 항목도 빈 항목이 아니다
    hits.count = 3;
    const h = (try roundTrip(.{ .net_mock_hits = hits })).net_mock_hits;
    try std.testing.expect(h.page_controlled and h.busy == 88 and h.entries[1].sw_not_mocked == std.math.maxInt(u32) and h.entries[2].frame_not_mocked == 3);
    const e = (try roundTrip(.{ .net_end = .{ .browser = 7, .request = 1, .outcome = .failed, .error_code = -2, .flags = .{ .mocked = true }, .rule_id = 4 } })).net_end;
    try std.testing.expect(e.flags.mocked and !e.flags.blocked and e.rule_id == 4); // CORS 로 떨어진 가짜도 mocked
    const both = (try roundTrip(.{ .net_end = .{ .browser = 7, .request = 1, .flags = .{ .mocked = true, .mock_redirected = true }, .rule_id = 4, .mock_body_id = 77 } })).net_end;
    try std.testing.expect(both.flags.mocked and both.flags.mock_redirected and both.mock_body_id == 77);
    const b = (try roundTrip(.{ .net_begin = .{ .browser = 7, .request = 1, .flags2 = .{ .mocked = true }, .url = "https://a.test/api/x" } })).net_begin;
    try std.testing.expect(b.flags2.mocked and !b.flags2.body_expected);
    inline for (.{ Tag.net_mock_rule, Tag.net_mock_body, Tag.net_mock_commit }) |t| try std.testing.expectEqual(message_mod.Direction.to_sidecar, t.direction());
    inline for (.{ Tag.net_mock_state, Tag.net_mock_ack, Tag.net_mock_hits }) |t| try std.testing.expectEqual(message_mod.Direction.to_maru, t.direction());
}

test "W9d④: 가짜 frame 의 바이트 배치 골든(버전 30 — devtools_call 의 frame 이 올렸다, 배치는 24 와 같다) — net_mock_rule·net_mock_body·net_mock_commit·net_mock_state·net_mock_ack·net_mock_hits·net_end" {
    var buf: [256]u8 = undefined;
    var len = try encode(.{ .net_mock_rule = .{ .browser = 1, .generation = 0x0102, .index = 0, .id = 5, .types = 0, .methods = 1, .flags = .{ .exec_site_bound = true }, .site = "a.t", .exec_site = "a.t", .pattern = "https://a.t/x", .status = 302, .body_id = 0, .body_len = 0, .content_type = "text/html", .location = "/y" } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{
        0, 0, 0, 81, 'M', 'W', 'E', 'B', 0, 35, 137, // 머리
        0, 0, 0, 0, 0, 0, 0, 1, // browser
        0, 0, 1, 2, // generation
        0, // index
        0, 0, 0, 5, // id
        0, 0, 0, 0, // 종류
        1, // 메서드(GET)
        1, // 표시(exec_site_bound)
        3, 'a', '.', 't', // 사이트
        3, 'a', '.', 't', // 실행 사이트
        0, 13, 'h', 't', 't', 'p', 's', ':', '/', '/', 'a', '.', 't', '/', 'x', // 패턴
        1, 0x2e, // 302
        0, 0, 0, 0, 0, 0, 0, 0, // 본문 번호·길이
        0, 9, 't', 'e', 'x', 't', '/', 'h', 't', 'm', 'l', // content_type
        0, 2, '/', 'y', // Location
        0, 0, 0, // 머리 없음
    }, buf[0..len]);
    len = try encode(.{ .net_mock_body = .{ .browser = 1, .body_id = 2, .offset = 3, .total = 9, .bytes = "ab" } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 31, 'M', 'W', 'E', 'B', 0, 35, 138, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 2, 0, 0, 0, 3, 0, 0, 0, 9, 0, 2, 'a', 'b' }, buf[0..len]);
    len = try encode(.{ .net_mock_commit = .{ .browser = 1, .generation = 2, .count = 3, .strict_site = "a.t" } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 24, 'M', 'W', 'E', 'B', 0, 35, 139, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 2, 3, 3, 'a', '.', 't' }, buf[0..len]);
    len = try encode(.{ .net_mock_state = .{ .browser = 1, .generation = 2, .ok = true, .strict = .on } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 21, 'M', 'W', 'E', 'B', 0, 35, 79, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 2, 1, 1 }, buf[0..len]);
    len = try encode(.{ .net_mock_ack = .{ .browser = 1, .body_id = 2, .received = 0x010000 } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 23, 'M', 'W', 'E', 'B', 0, 35, 80, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 2, 0, 1, 0, 0 }, buf[0..len]);
    var hits: message_mod.NetMockHits = .{ .browser = 1, .unrecorded = 2, .busy = 3, .skipped_unknown_page = 4, .page_controlled = true, .count = 1 };
    hits.entries[0] = .{ .rule_id = 5, .hits = 6, .sw_not_mocked = 7, .frame_not_mocked = 8 };
    len = try encode(.{ .net_mock_hits = hits }, &buf);
    try std.testing.expectEqualSlices(u8, &.{
        0, 0, 0, 45, 'M', 'W', 'E', 'B', 0, 35, 81, // 머리
        0, 0, 0, 0, 0, 0, 0, 1, // browser
        0, 0, 0, 2, 0, 0, 0, 3, 0, 0, 0, 4, 1, 1, // 기록 없이·줄 수 없음·페이지 모름·서비스 워커·항목 수
        0, 0, 0, 5, 0, 0, 0, 6, 0, 0, 0, 7, 0, 0, 0, 8, // 규칙 5 의 수(맞음·서비스 워커·허락 밖 프레임 — v1 SEVERE-1)
    }, buf[0..len]);
    len = try encode(.{ .net_end = .{ .browser = 1, .request = 2, .outcome = .success, .received = 0, .time_ms = 3, .flags = .{ .mocked = true, .mock_redirected = true }, .rule_id = 5, .mock_body_id = 0x0607 } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{
        0, 0, 0, 53, 'M', 'W', 'E', 'B', 0, 35, 72, // 머리
        0, 0, 0, 0, 0, 0, 0, 1, // browser
        0, 0, 0, 0, 0, 0, 0, 2, // request
        0, // success
        0, 0, 0, 0, // 오류 없음
        0, 0, 0, 0, 0, 0, 0, 0, // received
        0, 0, 0, 0, 0, 0, 0, 3, // time
        0x0c, // 표시(mocked·mock_redirected)
        0, 0, 0, 5, // 규칙
        0, 0, 6, 7, // 가짜가 준 본문 번호(mocked 일 때만 — v2 R11 곁)
    }, buf[0..len]);
    // 가짜 리다이렉트만(mocked 없음)이면 본문 번호 칸이 없다 — 머리 길이 49(본문 번호 칸 4 바이트 적다).
    len = try encode(.{ .net_end = .{ .browser = 1, .request = 2, .flags = .{ .mock_redirected = true }, .rule_id = 5 } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 49 }, buf[0..4]);
}

test "W9d④: 가짜의 닫힌 칸은 양쪽에서 거절한다 — 규칙의 번호·차례·종류·메서드·표시 짝·패턴·상태·본문·content_type·Location·머리, 조각 범위, 빈 차이, 끝의 표시 짝" {
    var buf: [max_frame_bytes]u8 = undefined;
    var hb: net_fields_mod.HeaderBuilder = .{};
    const good = testMockRule(&hb);
    _ = try encode(.{ .net_mock_rule = good }, &buf);
    var bad_hb: net_fields_mod.HeaderBuilder = .{};
    _ = bad_hb.add("Set-Cookie", "a=1");
    var loc_hb: net_fields_mod.HeaderBuilder = .{};
    _ = loc_hb.add("Location", "/x");
    var bads: [22]message_mod.NetMockRule = @splat(good);
    bads[0].id = 0;
    bads[1].index = 32;
    bads[2].types = 1 << 15; // service_worker
    bads[3].types = 1 << 19; // preload
    bads[4].methods = 1 << 7;
    bads[5].flags = .{ .exec_site_bound = false }; // 실행 사이트가 있는데 표시가 없다
    bads[6].exec_site = ""; // 표시가 있는데 실행 사이트가 없다
    bads[7].pattern = "HTTPS://a.test/api/*"; // 정규형이 아니다
    bads[8].status = 101;
    bads[9].body_id = 0; // 길이가 있는데 번호가 없다
    bads[10].body_len = message_mod.max_net_mock_body_bytes + 1;
    bads[11].status = 204; // 본문이 있는 204
    bads[12].content_type = "nope";
    bads[13].types = 0; // 문서로 맞을 수 있는 규칙의 그려지지 않는 종류
    bads[13].content_type = "application/octet-stream";
    bads[14].status = 302; // Location 없는 리다이렉트
    bads[15].location = "/x"; // 200 의 Location
    bads[16].status = 302;
    bads[16].location = "//evil.test/";
    bads[17].headers = bad_hb.block(); // 허용 목록 밖 머리
    bads[18].headers = loc_hb.block(); // Location 은 제 칸으로
    bads[19].site = "A.test";
    bads[20].flags._reserved = 1;
    bads[21].body_len = 0; // 번호가 있는데 길이가 없다
    for (bads, 0..) |b, i| {
        if (!std.meta.isError(encode(.{ .net_mock_rule = b }, &buf))) {
            std.debug.print("bad mock rule {d} encoded\n", .{i});
            return error.TestUnexpectedResult;
        }
    }
    const bad_bodies = [_]message_mod.NetMockBody{
        .{ .browser = 1, .body_id = 0, .offset = 0, .total = 2, .bytes = "ab" },
        .{ .browser = 1, .body_id = 1, .offset = 1, .total = 2, .bytes = "ab" }, // 끝을 넘는다
        .{ .browser = 1, .body_id = 1, .offset = 0, .total = 2, .bytes = "" },
        .{ .browser = 1, .body_id = 1, .offset = 0, .total = message_mod.max_net_mock_body_bytes + 1, .bytes = "ab" },
        .{ .browser = 1, .body_id = 1, .offset = std.math.maxInt(u32), .total = 2, .bytes = "ab" },
    };
    for (bad_bodies) |b| try std.testing.expect(std.meta.isError(encode(.{ .net_mock_body = b }, &buf)));
    try std.testing.expect(std.meta.isError(encode(.{ .net_mock_commit = .{ .browser = 1, .generation = 1, .count = 33 } }, &buf)));
    try std.testing.expect(std.meta.isError(encode(.{ .net_mock_commit = .{ .browser = 1, .generation = 1, .strict_site = "a.test/x" } }, &buf)));
    try std.testing.expectError(error.InvalidNetwork, encode(.{ .net_mock_state = .{ .browser = 1, .generation = 1, .ok = false, .strict = .on } }, &buf));
    try std.testing.expectError(error.InvalidNetwork, encode(.{ .net_mock_ack = .{ .browser = 1, .body_id = 0, .received = 1 } }, &buf));
    try std.testing.expectError(error.InvalidNetwork, encode(.{ .net_mock_ack = .{ .browser = 1, .body_id = 1, .received = 0 } }, &buf));
    try std.testing.expectError(error.InvalidNetwork, encode(.{ .net_mock_ack = .{ .browser = 1, .body_id = 1, .received = message_mod.max_net_mock_body_bytes + 1 } }, &buf));
    try std.testing.expectError(error.InvalidNetwork, encode(.{ .net_mock_hits = .{ .browser = 1 } }, &buf)); // 빈 차이
    var zero: message_mod.NetMockHits = .{ .browser = 1, .count = 1 };
    zero.entries[0] = .{ .rule_id = 1 };
    try std.testing.expectError(error.InvalidNetwork, encode(.{ .net_mock_hits = zero }, &buf));
    var dup: message_mod.NetMockHits = .{ .browser = 1, .count = 2 };
    dup.entries[0] = .{ .rule_id = 3, .hits = 1 };
    dup.entries[1] = .{ .rule_id = 3, .hits = 1 };
    try std.testing.expectError(error.InvalidNetwork, encode(.{ .net_mock_hits = dup }, &buf));
    const bad_ends = [_]message_mod.NetEnd{
        .{ .browser = 1, .request = 2, .flags = .{ .mocked = true } }, // 규칙 없음
        .{ .browser = 1, .request = 2, .outcome = .failed, .error_code = -20, .flags = .{ .blocked = true, .mocked = true }, .rule_id = 3 }, // 막기와 함께
        .{ .browser = 1, .request = 2, .flags = .{ .sw_not_applied = true, .mock_redirected = true }, .rule_id = 3 },
        .{ .browser = 1, .request = 2, .flags = .{ ._reserved = 1 } },
        .{ .browser = 1, .request = 2, .flags = .{ .mock_redirected = true }, .rule_id = 3, .mock_body_id = 4 }, // 본문 번호는 mocked 일 때만
        .{ .browser = 1, .request = 2, .mock_body_id = 4 },
    };
    for (bad_ends) |e| try std.testing.expectError(error.InvalidNetwork, encode(.{ .net_end = e }, &buf));
    try std.testing.expectError(error.InvalidNetwork, encode(.{ .net_begin = .{ .browser = 1, .request = 2, .flags2 = .{ .mocked = true, .body_expected = true }, .url = "https://a.test/" } }, &buf));
    // decode 쪽: 모르는 엄격 상태, bool 아닌 ok·page_controlled.
    const body = prefix_len + common_len;
    var len = try encode(.{ .net_mock_state = .{ .browser = 1, .generation = 1, .ok = true } }, &buf);
    var b = buf;
    b[body + 13] = 3;
    try std.testing.expectError(error.InvalidNetwork, decodeExact(b[0..len]));
    b = buf;
    b[body + 12] = 2;
    try std.testing.expect(std.meta.isError(decodeExact(b[0..len])));
    var one: message_mod.NetMockHits = .{ .browser = 1, .busy = 1 };
    len = try encode(.{ .net_mock_hits = one }, &buf);
    b = buf;
    b[body + 20] = 2; // page_controlled
    try std.testing.expect(std.meta.isError(decodeExact(b[0..len])));
    one.busy = 0;
    try std.testing.expectError(error.InvalidNetwork, encode(.{ .net_mock_hits = one }, &buf));
}

test "W9d④: 가장 큰 net_mock_rule(머리 32 개·8 KiB·Location 2 KiB·패턴 512·content_type 256·사이트 253)도 frame 상한 안에서 왕복한다" {
    var hb: net_fields_mod.HeaderBuilder = .{};
    const value = array_repeat.repeat("v", 250);
    var names: [32][8]u8 = undefined;
    for (0..32) |i| {
        const name = std.fmt.bufPrint(&names[i], "X-H{d:0>2}", .{i}) catch unreachable;
        try std.testing.expect(hb.add(name, value[0 .. 256 - name.len]));
    }
    try std.testing.expectEqual(@as(usize, 32 * 256), hb.payload);
    const host = array_repeat.repeat("h", message_mod.max_net_host_bytes);
    const location = "/" ++ array_repeat.repeat("l", message_mod.max_net_mock_location_bytes - 1);
    const pattern = "https://a.test/" ++ array_repeat.repeat("p", message_mod.max_net_block_pattern_bytes - 15);
    const ctype = "text/html; x=" ++ array_repeat.repeat("c", message_mod.max_net_mock_content_type_bytes - 13);
    const v: message_mod.NetMockRule = .{ .browser = 1, .generation = std.math.maxInt(u32), .index = 31, .id = std.math.maxInt(u32), .types = @import("net_mock_rules.zig").types_mask_valid, .methods = @import("net_mock_rules.zig").methods_mask_valid, .flags = .{ .exec_site_bound = true, .human_nav_real = true }, .site = host, .exec_site = host, .pattern = pattern, .status = 308, .body_id = 1, .body_len = message_mod.max_net_mock_body_bytes, .content_type = ctype, .location = location, .headers = hb.block() };
    const got = (try roundTrip(.{ .net_mock_rule = v })).net_mock_rule;
    try std.testing.expectEqual(@as(u8, 32), got.headers.count);
    try std.testing.expectEqual(message_mod.max_net_mock_location_bytes, got.location.len);
    var buf: [max_frame_bytes]u8 = undefined;
    const len = try encode(.{ .net_mock_rule = v }, &buf);
    try std.testing.expect(len > 11 * 1024 and len <= max_frame_bytes); // 계획 §9 의 어림(약 11 KiB)
}

test "W9d④: 가짜 frame 을 무작위로 망가뜨려도 풀기는 무너지지 않고 풀린 값은 닫힌 칸 규칙을 지킨다" {
    var prng = std.Random.DefaultPrng.init(0x9d4);
    const r = prng.random();
    var hb: net_fields_mod.HeaderBuilder = .{};
    var hits: message_mod.NetMockHits = .{ .browser = 3, .busy = 1, .count = 1 };
    hits.entries[0] = .{ .rule_id = 2, .hits = 3 };
    const seeds = [_]Message{
        .{ .net_mock_rule = testMockRule(&hb) },
        .{ .net_mock_rule = .{ .browser = 3, .generation = 1, .id = 2, .site = "a.test", .pattern = "https://a.test/r", .status = 307, .content_type = "text/plain", .location = "https://b.test/x" } },
        .{ .net_mock_body = .{ .browser = 3, .body_id = 4, .offset = 0, .total = 20, .bytes = "0123456789" } },
        .{ .net_mock_commit = .{ .browser = 3, .generation = 2, .count = 2, .strict_site = "a.test" } },
        .{ .net_mock_state = .{ .browser = 3, .generation = 2, .ok = true, .strict = .on } },
        .{ .net_mock_ack = .{ .browser = 3, .body_id = 4, .received = 20 } },
        .{ .net_mock_hits = hits },
        .{ .net_end = .{ .browser = 3, .request = 9, .flags = .{ .mocked = true }, .rule_id = 2 } },
    };
    var buf: [max_frame_bytes]u8 = undefined;
    var ok: usize = 0;
    for (0..200_000) |i| {
        const seed = seeds[i % seeds.len];
        const len = try encode(seed, &buf);
        var frame: [512]u8 = undefined;
        @memcpy(frame[0..len], buf[0..len]);
        var n = len;
        for (0..r.intRangeAtMost(usize, 1, 6)) |_| {
            switch (r.intRangeLessThan(u8, 0, 3)) {
                0 => frame[r.intRangeLessThan(usize, 0, n)] = r.int(u8),
                1 => n = r.intRangeAtMost(usize, 1, n),
                else => if (n < frame.len) {
                    frame[n] = r.int(u8);
                    n += 1;
                },
            }
        }
        if (r.boolean() and n >= 4) std.mem.writeInt(u32, frame[0..4], @intCast(n - 4), .big);
        const m = decodeExact(frame[0..n]) catch continue;
        ok += 1;
        switch (m) {
            .net_mock_rule => |v| try net_fields_mod.checkMockRule(v),
            .net_mock_body => |v| try net_fields_mod.checkMockBody(v),
            .net_mock_commit => |v| try net_fields_mod.checkMockCommit(v),
            .net_mock_state => |v| try net_fields_mod.checkMockState(v),
            .net_mock_ack => |v| try net_fields_mod.checkMockAck(v),
            .net_mock_hits => |v| try net_fields_mod.checkMockHits(v),
            .net_end => |v| try net_fields_mod.checkEnd(v),
            else => {},
        }
    }
    try std.testing.expect(ok > 0);
}

// ── 기기 흉내(W9e①) ─────────────────────────────────────────────────────────────────────────────────────
// 시험이 증명하는 것: 흉내 둘(`emulation`·`emulation_state`)이 왕복하고 방향이 맞다, 바이트 배치가 골든과 같다(버전 25), 닫힌 칸(표시와 값의
// 짝 — 표시 없는 무리의 값·값 없는 표시, 범위 — 가로·세로·배율·64 Mpx·위·경도·정확도·NaN·-0, 글 모양 — UA 의 줄바꿈·비 ASCII, 언어·ICU·
// 시간대 글자, client hints 브랜드, 모르는 enum, 쓰지 않는 비트, 출처 목록, 상태의 마스크·까닭·줄임)은 양쪽에서 거절한다, 가장 큰 흉내 frame 이
// frame 상한 안에서 왕복한다, 무작위로 망가뜨려도 풀린 값은 규칙을 지킨다. 브라우저 탭에서 중요한 이유 — 흉내 값은 sidecar 가 CDP JSON 에 글로
// 이어 붙이고 서버에 머리로 나간다(받는 쪽이 모양을 믿으면 머리·JSON 끼워 넣기가 된다).

fn testEmulation() message_mod.Emulation {
    var v: message_mod.Emulation = .{
        .browser = 7,
        .generation = 3,
        .flags = .{ .site_bound = true, .viewport = true, .touch = true, .mobile = true, .ua = true, .hints = true, .locale = true, .timezone = true, .geo = true, .media = true, .vision = true },
        .site = "a.test",
        .width = 390,
        .height = 844,
        .dsf = 3,
        .ua = "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/154.0.0.0 Mobile Safari/537.36",
        .platform = "Linux armv8l",
        .accept_language = "fr-FR,fr",
        .icu_locale = "fr_FR",
        .timezone = "Asia/Kolkata",
        .latitude = 48.8566,
        .longitude = 2.3522,
        .accuracy = 50,
        .media = .{ .color_scheme = .light, .forced_colors = .active },
        .vision = .deuteranopia,
        .restore_count = 1,
    };
    v.hints.brand_count = 2;
    v.hints.brands[0] = .{ .brand = "Chromium", .version = "154" };
    v.hints.brands[1] = .{ .brand = "Not A(Brand", .version = "99" };
    v.hints.platform = "Android";
    v.hints.mobile = true;
    v.restore[0] = "https://a.test";
    return v;
}

test "W9e①: 흉내 둘이 왕복하고 방향이 맞다 — 무리 모두·client hints·위치·미디어·색각·되돌릴 출처, 상태의 마스크·줄임·대신 허용한 출처" {
    const e = (try roundTrip(.{ .emulation = testEmulation() })).emulation;
    try std.testing.expect(e.flags.viewport and e.flags.touch and e.flags.mobile and !e.flags.landscape and e.width == 390 and e.height == 844 and e.dsf == 3);
    try std.testing.expectEqualStrings("Chromium", e.hints.brands[0].brand);
    try std.testing.expectEqual(@as(u8, 2), e.hints.brand_count);
    try std.testing.expect(e.hints.mobile);
    try std.testing.expectEqualStrings("fr_FR", e.icu_locale);
    try std.testing.expectEqualStrings("Asia/Kolkata", e.timezone);
    try std.testing.expectEqual(@as(f64, 48.8566), e.latitude);
    try std.testing.expectEqual(message_mod.EmuForcedColors.active, e.media.forced_colors);
    try std.testing.expectEqual(message_mod.EmuVision.deuteranopia, e.vision);
    try std.testing.expectEqualStrings("https://a.test", e.restore[0]);
    const off = (try roundTrip(.{ .emulation = .{ .browser = 7, .generation = 4 } })).emulation; // 모두 지움
    try std.testing.expect(@as(u16, @bitCast(off.flags)) == 0 and off.restore_count == 0);
    const unavailable = (try roundTrip(.{ .emulation = .{ .browser = 7, .generation = 5, .flags = .{ .geo = true, .geo_unavailable = true } } })).emulation;
    try std.testing.expect(unavailable.flags.geo_unavailable and unavailable.latitude == 0);
    var st: message_mod.EmulationState = .{ .browser = 7, .generation = 3, .on_site = false, .alive = false, .pending = true, .fit_scale = 0.45, .active_mask = 0b101, .failed_mask = 0b1000, .reason = .timezone_unknown, .auto_count = 1 };
    st.auto_allowed[0] = "http://127.0.0.1:5555";
    const s = (try roundTrip(.{ .emulation_state = st })).emulation_state;
    try std.testing.expect(!s.on_site and !s.alive and s.pending and s.fit_scale == 0.45 and s.active_mask == 0b101 and s.failed_mask == 0b1000);
    try std.testing.expectEqual(message_mod.EmuFailReason.timezone_unknown, s.reason);
    try std.testing.expectEqualStrings("http://127.0.0.1:5555", s.auto_allowed[0]);
    try std.testing.expectEqual(message_mod.Direction.to_sidecar, Tag.emulation.direction());
    try std.testing.expectEqual(message_mod.Direction.to_maru, Tag.emulation_state.direction());
}

test "W9e①: 흉내 frame 의 바이트 배치 골든(버전 30 — 배치는 W9e② 가 CPU·네트워크 칸 넷과 풀림 셋을 끝에 더한 26 과 같다) — emulation·emulation_state" {
    var buf: [256]u8 = undefined;
    var len = try encode(.{ .emulation = .{ .browser = 1, .generation = 0x0102, .flags = .{ .viewport = true, .timezone = true }, .width = 390, .height = 844, .dsf = 2, .timezone = "UTC" } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{
        0, 0, 0, 94, 'M', 'W', 'E', 'B', 0, 35, 140, // 머리
        0, 0, 0, 0, 0, 0, 0, 1, // browser
        0, 0, 1, 2, // generation
        0x00, 0x82, // 표시(viewport·timezone)
        0, // 사이트
        0x01, 0x86, 0x03, 0x4c, // 390 × 844
        0x40, 0x00, 0x00, 0x00, // dsf 2.0
        0, 0, // ua
        0, // platform
        0, 0, // 브랜드·전체 목록
        0, 0, 0, 0, 0, 0, // hints 글 다섯·mobile
        0, 0, // accept_language·icu
        3, 'U', 'T', 'C', // 시간대
        0, 0, 0, 0, 0, 0, 0, 0, // 위도
        0, 0, 0, 0, 0, 0, 0, 0, // 경도
        0, 0, 0, 0, 0, 0, 0, 0, // 정확도
        0, 0, 0, 0, 0, 0, // 미디어 다섯·색각
        0, // 되돌릴 출처
        0, 0, 0, 0, // W9e② cpu_rate
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 지연·내려받기·올리기
    }, buf[0..len]);
    len = try encode(.{ .emulation_state = .{ .browser = 1, .generation = 2, .on_site = true, .alive = true, .fit_scale = 0.5, .active_mask = 0x0009, .failed_mask = 0x0002, .reason = .cdp_error } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{
        0, 0, 0, 36, 'M', 'W', 'E', 'B', 0, 35, 82, // 머리
        0, 0, 0, 0, 0, 0, 0, 1, // browser
        0, 0, 0, 2, // generation
        1, 1, 0, // 사이트 안·살아 있음·기다림 없음
        0x3f, 0x00, 0x00, 0x00, // 0.5
        0, 0x09, 0, 0x02, // 걸림·실패
        3, // cdp_error
        0, // 출처
        0, 0, 0, 0, // W9e② 풀린 무리·cpu·network 까닭
    }, buf[0..len]);
}

test "W9e①: 흉내의 닫힌 칸은 양쪽에서 거절한다 — 표시와 값의 짝·범위·글 모양·enum·쓰지 않는 비트·출처, 상태의 마스크·까닭·줄임" {
    var buf: [max_frame_bytes]u8 = undefined;
    const good = testEmulation();
    _ = try encode(.{ .emulation = good }, &buf);
    var bads: [34]message_mod.Emulation = @splat(good);
    bads[0].flags.offline = true; // W9e②: 네트워크 표시 없는 오프라인
    bads[1].site = ""; // 묶였는데 사이트 없음
    bads[2].flags.site_bound = false; // 사이트가 있는데 묶이지 않음
    bads[3].width = 0;
    bads[4].height = 4097;
    bads[5].dsf = 0.25;
    bads[6].dsf = std.math.nan(f32);
    bads[7].width = 4096; // 4096 × 4096 × 3² > 64 Mpx
    bads[7].height = 4096;
    bads[8].ua = "Mozilla\r\nX-Evil: 1";
    bads[9].ua = "Mozilla 한";
    bads[10].ua = "";
    bads[11].platform = "a\x00b";
    bads[12].hints.brand_count = 0; // hints 표시가 있는데 브랜드가 없다
    bads[13].hints.brands[0].version = "";
    bads[14].flags.hints = false; // 표시가 없는데 hints 값
    bads[15].accept_language = "fr-FR;q=0.9";
    bads[16].icu_locale = "fr-FR";
    bads[17].timezone = "Asia/Kolkata\"";
    bads[18].timezone = "";
    bads[19].latitude = 91;
    bads[20].longitude = -181;
    bads[21].accuracy = 100_001;
    bads[22].latitude = std.math.inf(f64);
    bads[23].media = .{}; // 미디어 표시인데 칸이 없다
    bads[24].vision = .none; // 색각 표시인데 값이 없다
    bads[25].restore[0] = "file://x";
    bads[26].restore_count = 9;
    bads[27].restore[1] = "https://b.test"; // 수 밖의 출처
    bads[28].flags.viewport = false; // 가로·세로가 남았다
    bads[29].flags.ua = false; // UA 가 남았다
    bads[30].flags.geo_unavailable = true; // 「없음」 인데 좌표
    bads[31].flags.locale = false;
    bads[32].flags.timezone = false;
    bads[33].restore[0] = "https://a.test/path";
    for (bads, 0..) |b, i| {
        if (!std.meta.isError(encode(.{ .emulation = b }, &buf))) {
            std.debug.print("bad emulation {d} encoded\n", .{i});
            return error.TestUnexpectedResult;
        }
    }
    // 표시 없는 터치·모바일·가로.
    try std.testing.expectError(error.InvalidEmulation, encode(.{ .emulation = .{ .browser = 1, .flags = .{ .touch = true } } }, &buf));
    try std.testing.expectError(error.InvalidEmulation, encode(.{ .emulation = .{ .browser = 1, .flags = .{ .geo_unavailable = true } } }, &buf));
    try std.testing.expectError(error.InvalidEmulation, encode(.{ .emulation = .{ .browser = 1, .latitude = -0.0 } }, &buf));
    const bad_states = [_]message_mod.EmulationState{
        .{ .browser = 1, .active_mask = 1 << 9 }, // W9e②: 무리는 cpu·network(7·8)까지
        .{ .browser = 1, .active_mask = 1, .failed_mask = 1, .reason = .cdp_error },
        .{ .browser = 1, .failed_mask = 1 }, // 까닭 없는 실패
        .{ .browser = 1, .reason = .cdp_error }, // 실패 없는 까닭
        .{ .browser = 1, .fit_scale = 0 },
        .{ .browser = 1, .fit_scale = 1.5 },
        .{ .browser = 1, .fit_scale = std.math.nan(f32) },
        .{ .browser = 1, .auto_count = 9 },
        .{ .browser = 1, .auto_count = 1 }, // 빈 출처
    };
    for (bad_states) |v| try std.testing.expectError(error.InvalidEmulation, encode(.{ .emulation_state = v }, &buf));
    // decode 쪽: 모르는 미디어·색각·까닭, bool 아닌 칸.
    const body = prefix_len + common_len;
    const len = try encode(.{ .emulation = .{ .browser = 1, .flags = .{ .vision = true }, .vision = .protanopia } }, &buf);
    var b = buf;
    b[len - 18] = 7; // 색각 7 은 없다(W9e② 의 16 바이트가 뒤에 붙었다)
    try std.testing.expect(std.meta.isError(decodeExact(b[0..len])));
    b = buf;
    b[len - 19] = 4; // 대비 4 는 없다
    try std.testing.expect(std.meta.isError(decodeExact(b[0..len])));
    const slen = try encode(.{ .emulation_state = .{ .browser = 1, .failed_mask = 1, .reason = .cdp_error } }, &buf);
    b = buf;
    b[slen - 6] = 5; // 까닭 5 는 없다(W9e② 가 4 = process_shared 를 더했다, 뒤에 풀림 넷)
    try std.testing.expect(std.meta.isError(decodeExact(b[0..slen])));
    b = buf;
    b[body + 12] = 2; // on_site 가 bool 이 아니다
    try std.testing.expect(std.meta.isError(decodeExact(b[0..slen])));
}

test "W9e①: 가장 큰 emulation(UA 512·client hints 상한·언어·시간대·출처 여덟)도 frame 상한 안에서 왕복한다" {
    const host = array_repeat.repeat("h", message_mod.max_net_host_bytes);
    const ua = array_repeat.repeat("u", message_mod.max_emu_ua_bytes);
    const hint = array_repeat.repeat("x", message_mod.max_emu_hint_bytes);
    const origin = "https://" ++ array_repeat.repeat("o", @import("fields.zig").max_origin_bytes - 8);
    var v: message_mod.Emulation = .{
        .browser = 1,
        .generation = std.math.maxInt(u32),
        .flags = .{ .site_bound = true, .viewport = true, .touch = true, .mobile = true, .landscape = true, .ua = true, .hints = true, .locale = true, .timezone = true, .geo = true, .media = true, .vision = true },
        .site = host,
        .width = 4096,
        .height = 4096,
        .dsf = 1,
        .ua = ua,
        .platform = array_repeat.repeat("p", message_mod.max_emu_platform_bytes),
        .accept_language = array_repeat.repeat("a", message_mod.max_emu_accept_language_bytes),
        .icu_locale = array_repeat.repeat("i", message_mod.max_emu_icu_locale_bytes),
        .timezone = array_repeat.repeat("t", message_mod.max_emu_timezone_bytes),
        .latitude = -90,
        .longitude = 180,
        .accuracy = message_mod.max_emu_accuracy,
        .media = .{ .type = .print, .color_scheme = .dark, .reduced_motion = .reduce, .forced_colors = .off, .contrast = .no_preference },
        .vision = .tritanopia,
        .restore_count = message_mod.max_emu_geo_origins,
    };
    v.hints = .{ .brand_count = 4, .full_count = 4, .platform = hint, .platform_version = hint, .architecture = hint, .model = hint, .bitness = hint, .mobile = true };
    for (0..4) |i| {
        v.hints.brands[i] = .{ .brand = hint, .version = hint };
        v.hints.full_list[i] = .{ .brand = hint, .version = hint };
    }
    for (&v.restore) |*o| o.* = origin;
    const got = (try roundTrip(.{ .emulation = v })).emulation;
    try std.testing.expectEqual(message_mod.max_emu_ua_bytes, got.ua.len);
    try std.testing.expectEqual(@as(u8, 8), got.restore_count);
    var buf: [max_frame_bytes]u8 = undefined;
    const len = try encode(.{ .emulation = v }, &buf);
    try std.testing.expectEqual(prefix_len + common_len + emu_fields.max_emulation_body_bytes, len); // 상한 셈이 실제와 같다
    try std.testing.expect(len > 3 * 1024 and len <= max_frame_bytes); // 계획 §8 의 어림(≈2.2 KiB)에 출처 여덟이 더해졌다
}

test "W9e①: 흉내 frame 을 무작위로 망가뜨려도 풀기는 무너지지 않고 풀린 값은 닫힌 칸 규칙을 지킨다" {
    var prng = std.Random.DefaultPrng.init(0x9e1);
    const r = prng.random();
    var st: message_mod.EmulationState = .{ .browser = 3, .generation = 2, .fit_scale = 0.45, .active_mask = 3, .failed_mask = 4, .reason = .process_shared_conflict, .auto_count = 1 };
    st.auto_allowed[0] = "https://a.test";
    const seeds = [_]Message{
        .{ .emulation = testEmulation() },
        .{ .emulation = .{ .browser = 3, .generation = 1, .flags = .{ .geo = true, .geo_unavailable = true, .timezone = true }, .timezone = "Etc/GMT+5" } },
        .{ .emulation_state = st },
        .{ .emulation_state = .{ .browser = 3, .generation = 9 } },
    };
    var buf: [max_frame_bytes]u8 = undefined;
    var ok: usize = 0;
    for (0..200_000) |i| {
        const seed = seeds[i % seeds.len];
        const len = try encode(seed, &buf);
        var frame: [1024]u8 = undefined;
        @memcpy(frame[0..len], buf[0..len]);
        var n = len;
        for (0..r.intRangeAtMost(usize, 1, 6)) |_| {
            switch (r.intRangeLessThan(u8, 0, 3)) {
                0 => frame[r.intRangeLessThan(usize, 0, n)] = r.int(u8),
                1 => n = r.intRangeAtMost(usize, 1, n),
                else => if (n < frame.len) {
                    frame[n] = r.int(u8);
                    n += 1;
                },
            }
        }
        if (r.boolean() and n >= 4) std.mem.writeInt(u32, frame[0..4], @intCast(n - 4), .big);
        const m = decodeExact(frame[0..n]) catch continue;
        ok += 1;
        switch (m) {
            .emulation => |v| try emu_fields.checkEmulation(v),
            .emulation_state => |v| try emu_fields.checkState(v),
            else => {},
        }
    }
    try std.testing.expect(ok > 0);
}

// W9e① 변이 시험: 닫힌 칸의 경계 — 머리 값으로 나가는 글의 DEL, 언어 목록의 `;`, ICU 의 첫 글자, 시간대의 끝 `/`·빈칸, 가로 4097(세로가
// 아니어도), 정확히 64 Mpx 는 받는다, 위도·정확도의 아래 경계, http(s) 아닌 출처, 수 밖의 브랜드·전체 목록 다섯, client hints 의 제어 문자,
// 표시 없는 가로·미디어·색각, 상태의 출처 모양, 줄임의 세로 0·만분의 일 내림.
test "W9e① 변이: 흉내 닫힌 칸의 경계 — DEL·`;`·앞 쉼표·ICU 첫 글자·시간대 끝 `/`·빈칸·가로 4097·64 Mpx 정확히·위도/정확도 아래·출처 모양·브랜드 수 밖·hints 제어 문자·표시 없는 가로/미디어/색각·상태 출처·줄임" {
    var buf: [max_frame_bytes]u8 = undefined;
    const good = testEmulation();
    var bads: [20]message_mod.Emulation = @splat(good);
    bads[0].ua = "Mozilla\x7f";
    bads[1].accept_language = "fr;FR";
    bads[2].icu_locale = "1fr";
    bads[3].timezone = "Asia/";
    bads[4].timezone = "Asia/Kol kata";
    bads[5].width = 4097;
    bads[6].accuracy = -0.5;
    bads[7].latitude = -90.5;
    bads[8].restore[0] = "ftp://a.test";
    bads[9].hints.full_count = 5;
    bads[10].hints.brands[3] = .{ .brand = "X", .version = "1" }; // brand_count 2 밖
    bads[11].hints.model = "a\x01";
    bads[12] = .{ .browser = 7, .flags = .{ .landscape = true } };
    bads[13].flags.media = false; // 미디어 값이 남았다
    bads[14].flags.vision = false; // 색각 값이 남았다
    bads[15].platform = "p\x7f";
    bads[16].hints.full_count = 1; // 전체 목록 칸이 비었다
    bads[17].hints.brands[0].brand = "B\x7f";
    bads[18].hints = .{ .platform = "Android" }; // hints 표시인데 브랜드가 하나도 없다(칸은 모두 비었다)
    bads[19].accept_language = ",fr"; // 목록이 쉼표로 시작한다
    for (bads, 0..) |b, i| {
        if (!std.meta.isError(encode(.{ .emulation = b }, &buf))) {
            std.debug.print("bad emulation {d} encoded\n", .{i});
            return error.TestUnexpectedResult;
        }
    }
    // 정확히 64 Mpx(4096 × 4096 × 2²)는 받는다.
    _ = try encode(.{ .emulation = .{ .browser = 1, .flags = .{ .viewport = true }, .width = 4096, .height = 4096, .dsf = 2 } }, &buf);
    var st: message_mod.EmulationState = .{ .browser = 1, .auto_count = 1 };
    st.auto_allowed[0] = "file://x";
    try std.testing.expectError(error.InvalidEmulation, encode(.{ .emulation_state = st }, &buf));
    try std.testing.expectEqual(@as(f32, 1), emu_fields.fitScale(640, 0, 390, 844)); // 세로를 모르면 1
    try std.testing.expectEqual(@as(f32, 0.6666), emu_fields.fitScale(200, 200, 300, 300)); // 만분의 일로 내린다(반올림하면 pane 을 넘는다)
}

// ── 성능 trace·CPU·네트워크 조건(W9e②) ───────────────────────────────────────────────────────────────────
// 시험이 증명하는 것: 흉내의 새 칸(CPU 배수·네트워크 지연·처리량·오프라인)과 상태의 풀림(무리·까닭)이 왕복하고, trace 넷(`trace`·`trace_state`·
// `trace_data`·`trace_frames`)이 왕복하며 방향이 맞다, 바이트 배치가 골든과 같다(버전 30 — 배치는 26 과 같다), 닫힌 칸(CPU 1 이하·20 넘음·NaN·-0·표시 없는 값,
// 오프라인의 수치·네트워크 표시 없는 오프라인, 처리량 1..15·상한 넘음, 지연 상한 넘음, 풀림의 무리 밖·까닭 짝·걸린 무리와 겹침·네트워크를
// 「CPU 나눔」 으로 풂, trace 세대 0·길이 범위·`start` 밖의 표시, 상태마다 까닭·시작 전 바이트, 조각 크기·16 MiB 끝, 프레임 id 수·글자·남은 칸)
// 은 양쪽에서 거절한다, 가장 큰 trace frame 이 frame 상한 안이다, 무작위로 망가뜨려도 풀린 값은 규칙을 지킨다. 브라우저 탭에서 중요한 이유 —
// CPU·네트워크 값은 sidecar 가 CDP JSON 에 글로 이어 붙이고, trace 바이트와 프레임 id 는 신뢰할 수 없는 쪽(sidecar)에서 와서 maru 가 풀고
// 거른다.

test "W9e②: 흉내의 CPU·네트워크·오프라인과 상태의 풀림이 왕복한다, trace 넷이 왕복하고 방향이 맞다" {
    const e = (try roundTrip(.{ .emulation = .{ .browser = 7, .generation = 2, .flags = .{ .cpu = true, .network = true }, .cpu_rate = 4, .latency_ms = 2000, .download_kbps = 400, .upload_kbps = 0 } })).emulation;
    try std.testing.expect(e.flags.cpu and e.flags.network and !e.flags.offline and e.cpu_rate == 4 and e.latency_ms == 2000 and e.download_kbps == 400 and e.upload_kbps == 0);
    const off = (try roundTrip(.{ .emulation = .{ .browser = 7, .generation = 3, .flags = .{ .network = true, .offline = true } } })).emulation;
    try std.testing.expect(off.flags.offline and off.latency_ms == 0);
    const st = (try roundTrip(.{ .emulation_state = .{ .browser = 7, .generation = 3, .active_mask = 1, .released_mask = 0b1_1000_0000, .cpu_release = .process_shared, .network_release = .human_input } })).emulation_state;
    try std.testing.expectEqual(@as(u16, 0b1_1000_0000), st.released_mask);
    try std.testing.expectEqual(message_mod.EmuReleaseReason.process_shared, st.cpu_release);
    try std.testing.expectEqual(message_mod.EmuReleaseReason.human_input, st.network_release);
    const t = (try roundTrip(.{ .trace = .{ .browser = 7, .generation = 1, .action = .start, .duration_ms = 5000, .screenshots = true, .reload = true } })).trace;
    try std.testing.expect(t.action == .start and t.duration_ms == 5000 and t.screenshots and t.reload);
    const ts = (try roundTrip(.{ .trace_state = .{ .browser = 7, .generation = 1, .state = .done, .reason = .buffer_full, .focus_emulated = true, .data_loss = true, .truncated = true, .covered_ms = 1800, .gz_bytes = 9_650_000, .frames = 918 } })).trace_state;
    try std.testing.expect(ts.state == .done and ts.reason == .buffer_full and ts.focus_emulated and ts.data_loss and ts.truncated and ts.covered_ms == 1800 and ts.gz_bytes == 9_650_000 and ts.frames == 918);
    try std.testing.expect(!(try roundTrip(.{ .trace_state = .{ .browser = 7, .generation = 1, .state = .done, .reason = .duration } })).trace_state.truncated);
    const td = (try roundTrip(.{ .trace_data = .{ .browser = 7, .generation = 1, .offset = 16384, .bytes = "\x1f\x8b\x08" } })).trace_data;
    try std.testing.expect(td.offset == 16384);
    try std.testing.expectEqualSlices(u8, "\x1f\x8b\x08", td.bytes);
    var fr: message_mod.TraceFrames = .{ .browser = 7, .generation = 1, .count = 2 };
    fr.ids[0] = "9B1A4C3E2D7F6A5B8C9D0E1F2A3B4C5D";
    fr.ids[1] = "abc";
    const tf = (try roundTrip(.{ .trace_frames = fr })).trace_frames;
    try std.testing.expectEqual(@as(u8, 2), tf.count);
    try std.testing.expectEqualStrings("abc", tf.ids[1]);
    try std.testing.expectEqual(message_mod.Direction.to_sidecar, Tag.trace.direction());
    inline for (.{ Tag.trace_state, Tag.trace_data, Tag.trace_frames }) |tag| try std.testing.expectEqual(message_mod.Direction.to_maru, tag.direction());
}

test "W9e②: trace frame 의 바이트 배치 골든(버전 30 — 배치는 26 과 같다) — trace·trace_state·trace_data·trace_frames" {
    var buf: [256]u8 = undefined;
    var len = try encode(.{ .trace = .{ .browser = 1, .generation = 2, .action = .start, .duration_ms = 5000, .screenshots = true } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 26, 'M', 'W', 'E', 'B', 0, 35, 141, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 2, 1, 0, 0, 0x13, 0x88, 1, 0 }, buf[0..len]);
    len = try encode(.{ .trace_state = .{ .browser = 1, .generation = 2, .state = .done, .reason = .duration, .focus_emulated = true, .covered_ms = 5000, .gz_bytes = 0x010203, .frames = 3 } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{
        0, 0, 0, 34, 'M', 'W', 'E', 'B', 0, 35, 83, // 머리
        0, 0, 0, 0, 0, 0, 0, 1, // browser
        0, 0, 0, 2, // generation
        4, 2, 1, // done·duration·focus 흉내(잃은 자료 없음)
        0, 0, 0x13, 0x88, // 덮은 시간
        0, 1, 2, 3, // gzip 바이트
        0, 0, 0, 3, // 프레임 수
    }, buf[0..len]);
    // 자름(A4-1)은 표시의 셋째 비트.
    len = try encode(.{ .trace_state = .{ .browser = 1, .generation = 2, .state = .done, .reason = .buffer_full, .data_loss = true, .truncated = true, .covered_ms = 1, .gz_bytes = 5, .frames = 1 } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 4, 3, 6 }, buf[prefix_len + common_len + 12 .. prefix_len + common_len + 15]);
    // 프로세스 나눔(결정 12)은 넷째 비트.
    len = try encode(.{ .trace_state = .{ .browser = 1, .generation = 2, .state = .done, .reason = .duration, .shared_process = true, .covered_ms = 1, .gz_bytes = 5, .frames = 1 } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 4, 2, 8 }, buf[prefix_len + common_len + 12 .. prefix_len + common_len + 15]);
    try std.testing.expect((try decodeExact(buf[0..len])).trace_state.shared_process);
    // 그 밖의 비트(다섯째)는 받는 쪽이 거절한다.
    buf[prefix_len + common_len + 14] = 0x10 | 8;
    try std.testing.expectError(error.InvalidTrace, decodeExact(buf[0..len]));
    len = try encode(.{ .trace_data = .{ .browser = 1, .generation = 2, .offset = 7, .bytes = "ab" } }, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 27, 'M', 'W', 'E', 'B', 0, 35, 84, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 2, 0, 0, 0, 7, 0, 2, 'a', 'b' }, buf[0..len]);
    var fr: message_mod.TraceFrames = .{ .browser = 1, .generation = 2, .count = 1 };
    fr.ids[0] = "A1";
    len = try encode(.{ .trace_frames = fr }, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 23, 'M', 'W', 'E', 'B', 0, 35, 85, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 2, 1, 2, 'A', '1' }, buf[0..len]);
}

test "W9e②: CPU·네트워크·풀림·trace 의 닫힌 칸은 양쪽에서 거절한다" {
    var buf: [max_frame_bytes]u8 = undefined;
    const bad_emus = [_]message_mod.Emulation{
        .{ .browser = 1, .flags = .{ .cpu = true }, .cpu_rate = 1 }, // 1 은 끔 — 표시 없이 보낸다
        .{ .browser = 1, .flags = .{ .cpu = true }, .cpu_rate = 20.5 },
        .{ .browser = 1, .flags = .{ .cpu = true }, .cpu_rate = std.math.nan(f32) },
        .{ .browser = 1, .cpu_rate = 4 }, // 표시 없는 값
        .{ .browser = 1, .cpu_rate = -0.0 },
        .{ .browser = 1, .flags = .{ .network = true }, .latency_ms = 10_001 },
        .{ .browser = 1, .flags = .{ .network = true }, .download_kbps = 15 },
        .{ .browser = 1, .flags = .{ .network = true }, .upload_kbps = 1_000_001 },
        .{ .browser = 1, .flags = .{ .network = true, .offline = true }, .latency_ms = 1 }, // 오프라인에 수치
        .{ .browser = 1, .flags = .{ .offline = true } }, // 네트워크 표시 없는 오프라인
        .{ .browser = 1, .latency_ms = 5 }, // 표시 없는 지연
        .{ .browser = 1, .download_kbps = 400 },
    };
    for (bad_emus, 0..) |v, i| if (!std.meta.isError(encode(.{ .emulation = v }, &buf))) {
        std.debug.print("bad W9e② emulation {d} encoded\n", .{i});
        return error.TestUnexpectedResult;
    };
    const cpu_bit: u16 = 1 << 7;
    const net_bit: u16 = 1 << 8;
    const bad_states = [_]message_mod.EmulationState{
        .{ .browser = 1, .released_mask = 1, .cpu_release = .human_input }, // 풀 수 있는 무리는 cpu·network 만
        .{ .browser = 1, .released_mask = cpu_bit }, // 까닭 없는 풀림
        .{ .browser = 1, .cpu_release = .human_input }, // 풀림 없는 까닭
        .{ .browser = 1, .released_mask = net_bit, .network_release = .process_shared }, // 네트워크는 탭 단위
        .{ .browser = 1, .active_mask = cpu_bit, .released_mask = cpu_bit, .cpu_release = .human_input }, // 걸렸는데 풀렸다
    };
    for (bad_states, 0..) |v, i| if (!std.meta.isError(encode(.{ .emulation_state = v }, &buf))) {
        std.debug.print("bad W9e② state {d} encoded\n", .{i});
        return error.TestUnexpectedResult;
    };
    const bad_traces = [_]message_mod.Trace{
        .{ .browser = 1, .generation = 0, .action = .stop },
        .{ .browser = 1, .generation = 1, .action = .start, .duration_ms = 999 },
        .{ .browser = 1, .generation = 1, .action = .start, .duration_ms = 30_001 },
        .{ .browser = 1, .generation = 1, .action = .stop, .duration_ms = 5000 },
        .{ .browser = 1, .generation = 1, .action = .abort, .screenshots = true },
        .{ .browser = 1, .generation = 1, .action = .stop, .reload = true },
    };
    for (bad_traces) |v| try std.testing.expectError(error.InvalidTrace, encode(.{ .trace = v }, &buf));
    const bad_tstates = [_]message_mod.TraceState{
        .{ .browser = 1, .generation = 0, .state = .recording },
        .{ .browser = 1, .generation = 1, .state = .recording, .reason = .duration },
        .{ .browser = 1, .generation = 1, .state = .done }, // 끝은 왜 멈췄는지 싣는다
        .{ .browser = 1, .generation = 1, .state = .done, .reason = .human_input },
        .{ .browser = 1, .generation = 1, .state = .discarded, .reason = .busy },
        .{ .browser = 1, .generation = 1, .state = .discarded, .reason = .cdp_error }, // 실패의 까닭은 버림에 싣지 않는다(변이 P4)
        .{ .browser = 1, .generation = 1, .state = .failed, .reason = .requested },
        .{ .browser = 1, .generation = 1, .state = .recording, .gz_bytes = 1 }, // 시작 전 바이트
        .{ .browser = 1, .generation = 1, .state = .starting, .data_loss = true },
        .{ .browser = 1, .generation = 1, .state = .done, .reason = .requested, .gz_bytes = message_mod.max_trace_gz_bytes + 1 },
        .{ .browser = 1, .generation = 1, .state = .done, .reason = .requested, .covered_ms = 2 * message_mod.max_trace_duration_ms + 1 }, // 덮은 시간이 길이의 두 배를 넘음
        .{ .browser = 1, .generation = 1, .state = .done, .reason = .requested, .frames = message_mod.max_trace_frames_total + 1 },
        .{ .browser = 1, .generation = 1, .state = .discarded, .reason = .aborted, .truncated = true }, // 자름은 끝에만(A4-1)
        .{ .browser = 1, .generation = 1, .state = .receiving, .truncated = true },
        .{ .browser = 1, .generation = 1, .state = .failed, .reason = .too_large, .truncated = true },
        .{ .browser = 1, .generation = 1, .state = .recording, .shared_process = true }, // 프로세스 나눔은 끝에만(결정 12)
        .{ .browser = 1, .generation = 1, .state = .discarded, .reason = .aborted, .shared_process = true },
    };
    for (bad_tstates) |v| try std.testing.expectError(error.InvalidTrace, encode(.{ .trace_state = v }, &buf));
    const big = array_repeat.repeat("z", message_mod.trace_chunk_bytes + 1);
    const bad_data = [_]message_mod.TraceData{
        .{ .browser = 1, .generation = 1, .offset = 0, .bytes = "" },
        .{ .browser = 1, .generation = 0, .offset = 0, .bytes = "a" },
        .{ .browser = 1, .generation = 1, .offset = 0, .bytes = big },
        .{ .browser = 1, .generation = 1, .offset = message_mod.max_trace_gz_bytes, .bytes = "a" }, // 16 MiB 를 넘는 끝
    };
    for (bad_data) |v| try std.testing.expectError(error.InvalidTrace, encode(.{ .trace_data = v }, &buf));
    var fr: message_mod.TraceFrames = .{ .browser = 1, .generation = 1, .count = 1 };
    fr.ids[0] = "ABC";
    var bad_frames: [5]message_mod.TraceFrames = @splat(fr);
    bad_frames[0].count = 0;
    bad_frames[1].ids[0] = "AB\"C"; // 16 진이 아니다(JSON 을 깰 수 있다)
    bad_frames[2].ids[0] = "";
    bad_frames[3].ids[1] = "DEF"; // 수 밖의 칸
    bad_frames[4].ids[0] = array_repeat.repeat("A", message_mod.max_trace_frame_id_bytes + 1);
    for (bad_frames) |v| try std.testing.expectError(error.InvalidTrace, encode(.{ .trace_frames = v }, &buf));
    // decode 쪽: 모르는 동작·상태·까닭, 쓰지 않는 표시 비트, 65 개.
    var len = try encode(.{ .trace = .{ .browser = 1, .generation = 1, .action = .stop } }, &buf);
    var b = buf;
    b[prefix_len + common_len + 12] = 4; // 동작 4 는 없다
    try std.testing.expect(std.meta.isError(decodeExact(b[0..len])));
    len = try encode(.{ .trace_state = .{ .browser = 1, .generation = 1, .state = .recording } }, &buf);
    b = buf;
    b[prefix_len + common_len + 12] = 7; // 상태 7 은 없다
    try std.testing.expect(std.meta.isError(decodeExact(b[0..len])));
    b = buf;
    b[prefix_len + common_len + 14] = 8; // 표시의 쓰지 않는 비트
    try std.testing.expect(std.meta.isError(decodeExact(b[0..len])));
    b = buf;
    b[prefix_len + common_len + 14] = 4; // 자름 비트는 기록 중에 실리지 않는다(A4-1)
    try std.testing.expect(std.meta.isError(decodeExact(b[0..len])));
    len = try encode(.{ .trace_frames = fr }, &buf);
    b = buf;
    b[prefix_len + common_len + 12] = 65;
    try std.testing.expect(std.meta.isError(decodeExact(b[0..len])));
}

test "W9e②: 가장 큰 trace_frames(64 × 64 자)·trace_data(16 KiB)와 CPU·네트워크를 더한 가장 큰 emulation 도 frame 상한 안에서 왕복한다" {
    var fr: message_mod.TraceFrames = .{ .browser = 1, .generation = std.math.maxInt(u32), .count = message_mod.max_trace_frame_ids };
    for (&fr.ids) |*id| id.* = array_repeat.repeat("F", message_mod.max_trace_frame_id_bytes);
    var buf: [max_frame_bytes]u8 = undefined;
    var len = try encode(.{ .trace_frames = fr }, &buf);
    try std.testing.expectEqual(prefix_len + common_len + trace_fields.max_frames_body_bytes, len);
    const got = (try roundTrip(.{ .trace_frames = fr })).trace_frames;
    try std.testing.expectEqual(@as(u8, 64), got.count);
    const chunk = array_repeat.repeat("\x00", message_mod.trace_chunk_bytes);
    len = try encode(.{ .trace_data = .{ .browser = 1, .generation = 1, .offset = message_mod.max_trace_gz_bytes - message_mod.trace_chunk_bytes, .bytes = chunk } }, &buf);
    try std.testing.expectEqual(prefix_len + common_len + trace_fields.max_data_body_bytes, len);
    try std.testing.expect(len <= max_frame_bytes);
}

test "W9e②: 흉내(CPU·네트워크)·상태(풀림)·trace frame 을 무작위로 망가뜨려도 풀기는 무너지지 않고 풀린 값은 닫힌 칸 규칙을 지킨다" {
    var prng = std.Random.DefaultPrng.init(0x9e2);
    const r = prng.random();
    var fr: message_mod.TraceFrames = .{ .browser = 3, .generation = 2, .count = 3 };
    fr.ids[0] = "9B1A4C3E2D7F6A5B8C9D0E1F2A3B4C5D";
    fr.ids[1] = "0";
    fr.ids[2] = "fe";
    const seeds = [_]Message{
        .{ .emulation = .{ .browser = 3, .generation = 1, .flags = .{ .cpu = true, .network = true }, .cpu_rate = 6, .latency_ms = 563, .download_kbps = 1440, .upload_kbps = 675 } },
        .{ .emulation = .{ .browser = 3, .generation = 1, .flags = .{ .network = true, .offline = true } } },
        .{ .emulation_state = .{ .browser = 3, .generation = 2, .released_mask = 1 << 7, .cpu_release = .process_shared } },
        .{ .trace = .{ .browser = 3, .generation = 2, .action = .start, .duration_ms = 30_000, .screenshots = true } },
        .{ .trace_state = .{ .browser = 3, .generation = 2, .state = .failed, .reason = .too_large, .gz_bytes = 16_000_000 } },
        .{ .trace_data = .{ .browser = 3, .generation = 2, .offset = 32, .bytes = "\x1f\x8b\x08\x00abc" } },
        .{ .trace_frames = fr },
    };
    var buf: [max_frame_bytes]u8 = undefined;
    var ok: usize = 0;
    for (0..200_000) |i| {
        const seed = seeds[i % seeds.len];
        const len = try encode(seed, &buf);
        var frame: [1024]u8 = undefined;
        @memcpy(frame[0..len], buf[0..len]);
        var n = len;
        for (0..r.intRangeAtMost(usize, 1, 6)) |_| {
            switch (r.intRangeLessThan(u8, 0, 3)) {
                0 => frame[r.intRangeLessThan(usize, 0, n)] = r.int(u8),
                1 => n = r.intRangeAtMost(usize, 1, n),
                else => if (n < frame.len) {
                    frame[n] = r.int(u8);
                    n += 1;
                },
            }
        }
        if (r.boolean() and n >= 4) std.mem.writeInt(u32, frame[0..4], @intCast(n - 4), .big);
        const m = decodeExact(frame[0..n]) catch continue;
        ok += 1;
        switch (m) {
            .emulation => |v| try emu_fields.checkEmulation(v),
            .emulation_state => |v| try emu_fields.checkState(v),
            .trace => |v| try trace_fields.checkTrace(v),
            .trace_state => |v| try trace_fields.checkState(v),
            .trace_data => |v| try trace_fields.checkData(v),
            .trace_frames => |v| try trace_fields.checkFrames(v),
            else => {},
        }
    }
    try std.testing.expect(ok > 0);
}
