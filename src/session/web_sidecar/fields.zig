//! 웹 OSR sidecar 제어 채널의 닫힌 필드 규칙(W1a) — browser id 0 금지, view 크기·scale(NaN 거절), bool 0/1,
//! URL·글 상한과 UTF-8, 제어 문자 거절. encode 와 decode 가 **같은 검사 함수**(`validSize`·`checkUrl`·`checkText`)를
//! 지나야 한쪽만 느슨해지지 않는다.

const array_repeat = @import("array_repeat");

const std = @import("std");
const wire = @import("wire.zig");
const message = @import("message.zig");
const text_mod = @import("text.zig");

const Cursor = wire.Cursor;
const ReadCursor = wire.ReadCursor;
const Error = wire.Error;
const max_url_bytes = wire.max_url_bytes;
const max_text_bytes = wire.max_text_bytes;
const max_ime_text_bytes = wire.max_ime_text_bytes;
const BrowserId = message.BrowserId;
const ViewSize = message.ViewSize;
const Hello = message.Hello;
const Modifiers = message.Modifiers;
const Point = message.Point;
const Mouse = message.Mouse;
const TextRange = message.TextRange;
const Rect = message.Rect;
const max_pointer_extent = message.max_pointer_extent;

/// view 크기 상한(DIP). 가장 큰 Mac 화면(6K — 3008 DIP)의 다섯 배 남짓이라 view 로는 넉넉하다. 물리 픽셀(DIP × scale)
/// 상한은 픽셀 링이 따로 본다(W2 — IOSurface·Metal 텍스처 한도).
pub const max_view_extent: u32 = 16 * 1024;
pub const min_scale: f32 = 0.5;
pub const max_scale: f32 = 8.0;

pub fn writeBrowser(cursor: *Cursor, browser: BrowserId) Error!void {
    if (browser == 0) return error.InvalidBrowserId;
    try cursor.writeU64(browser);
}

pub fn readBrowser(cursor: *ReadCursor) Error!BrowserId {
    const browser = try cursor.readU64();
    if (browser == 0) return error.InvalidBrowserId;
    return browser;
}

pub fn validSize(size: ViewSize) bool {
    if (size.width == 0 or size.width > max_view_extent) return false;
    if (size.height == 0 or size.height > max_view_extent) return false;
    // NaN 은 두 비교가 모두 거짓이라 여기서 걸린다.
    return size.scale >= min_scale and size.scale <= max_scale;
}

pub fn writeSize(cursor: *Cursor, size: ViewSize) Error!void {
    if (!validSize(size)) return error.InvalidViewSize;
    try cursor.writeU32(size.width);
    try cursor.writeU32(size.height);
    try cursor.writeU32(@bitCast(size.scale));
}

pub fn readSize(cursor: *ReadCursor) Error!ViewSize {
    const size: ViewSize = .{
        .width = try cursor.readU32(),
        .height = try cursor.readU32(),
        .scale = @bitCast(try cursor.readU32()),
    };
    if (!validSize(size)) return error.InvalidViewSize;
    return size;
}

pub fn readBool(cursor: *ReadCursor) Error!bool {
    return switch (try cursor.readByte()) {
        0 => false,
        1 => true,
        else => error.InvalidBool,
    };
}

/// 입력 필드(W4). 좌표·스크롤 양은 `max_pointer_extent` 안, 수식자는 정의된 비트만, 범위는 없음이거나 순서가 맞고 글
/// 상한 안.
pub fn writeModifiers(cursor: *Cursor, modifiers: Modifiers) Error!void {
    if (modifiers._reserved != 0) return error.InvalidModifiers;
    try cursor.writeU16(@bitCast(modifiers));
}

pub fn readModifiers(cursor: *ReadCursor) Error!Modifiers {
    const modifiers: Modifiers = @bitCast(try cursor.readU16());
    if (modifiers._reserved != 0) return error.InvalidModifiers;
    return modifiers;
}

pub fn writeExtent(cursor: *Cursor, value: i32) Error!void {
    if (@abs(value) > max_pointer_extent) return error.InvalidCoordinate;
    try cursor.writeU32(@bitCast(value));
}

pub fn readExtent(cursor: *ReadCursor) Error!i32 {
    const value: i32 = @bitCast(try cursor.readU32());
    if (@abs(value) > max_pointer_extent) return error.InvalidCoordinate;
    return value;
}

pub fn writePoint(cursor: *Cursor, point: Point) Error!void {
    try writeExtent(cursor, point.x);
    try writeExtent(cursor, point.y);
}

pub fn readPoint(cursor: *ReadCursor) Error!Point {
    return .{ .x = try readExtent(cursor), .y = try readExtent(cursor) };
}

/// down·up 은 1 번째 이상의 클릭, move·leave 는 0.
pub fn validClickCount(mouse: Mouse) bool {
    return switch (mouse.kind) {
        .down, .up => mouse.click_count >= 1,
        .move, .leave => mouse.click_count == 0,
    };
}

/// `selection` 은 조합 글 안의 위치(글 상한 안), `replacement` 는 입력칸 전체 글 안의 위치라 순서만 본다(적대 검증 — 5000 자
/// 입력칸 끝의 조합이 거절됐다). 둘 다 「없음」이거나 순서가 맞아야 하고, 한쪽만 최댓값인 반쪽 「없음」은 거절한다.
pub const RangeKind = enum { selection, replacement };

pub fn validRange(range: TextRange, kind: RangeKind) bool {
    if (range.isNone()) return true;
    if (range.start > range.end or range.end == std.math.maxInt(u32)) return false;
    return switch (kind) {
        .selection => range.end <= max_ime_text_bytes,
        .replacement => true,
    };
}

pub fn writeRange(cursor: *Cursor, range: TextRange, kind: RangeKind) Error!void {
    if (!validRange(range, kind)) return error.InvalidRange;
    try cursor.writeU32(range.start);
    try cursor.writeU32(range.end);
}

pub fn readRange(cursor: *ReadCursor, kind: RangeKind) Error!TextRange {
    const range: TextRange = .{ .start = try cursor.readU32(), .end = try cursor.readU32() };
    if (!validRange(range, kind)) return error.InvalidRange;
    return range;
}

/// IME 글: 상한은 `max_ime_text_bytes`, UTF-8, 탭·줄바꿈(LF·CR)을 뺀 제어 문자는 거절한다 — 받아쓰기 「줄 바꿈」이 `\n` 을
/// 넣는다(적대 검증). 제목용 `checkText` 와 따로 둔다.
pub fn checkImeText(text: []const u8) Error!void {
    if (text.len > max_ime_text_bytes) return error.TextTooLarge;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
    for (text) |byte| {
        if (byte == '\t' or byte == '\n' or byte == '\r') continue;
        if (byte < 0x20 or byte == 0x7f) return error.ControlCharacter;
    }
}

pub fn writeImeText(cursor: *Cursor, text: []const u8) Error!void {
    try checkImeText(text);
    try cursor.writeU32(@intCast(text.len));
    try cursor.writeBytes(text);
}

pub fn readImeText(cursor: *ReadCursor) Error![]const u8 {
    const len = try cursor.readU32();
    if (len > max_ime_text_bytes) return error.TextTooLarge;
    const text = try cursor.readBytes(len);
    try checkImeText(text);
    return text;
}

/// 대화상자 글(W5a): 상한은 제목과 같은 `max_text_bytes`, UTF-8, 탭·줄바꿈(LF·CR)을 뺀 제어 문자는 거절한다 — 대화상자
/// 문구는 여러 줄이 흔하다. 제목(`checkText`)은 한 줄이라 따로 둔다.
pub fn checkDialogText(text: []const u8) Error!void {
    if (text.len > max_text_bytes) return error.TextTooLarge;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
    for (text) |byte| {
        if (byte == '\t' or byte == '\n' or byte == '\r') continue;
        if (byte < 0x20 or byte == 0x7f) return error.ControlCharacter;
    }
}

pub fn writeDialogText(cursor: *Cursor, text: []const u8) Error!void {
    try checkDialogText(text);
    try cursor.writeU32(@intCast(text.len));
    try cursor.writeBytes(text);
}

pub fn readDialogText(cursor: *ReadCursor) Error![]const u8 {
    const len = try cursor.readU32();
    if (len > max_text_bytes) return error.TextTooLarge;
    const text = try cursor.readBytes(len);
    try checkDialogText(text);
    return text;
}

/// 콘솔 글(W9c①) — 대화상자 글 규칙(UTF-8, 탭·줄바꿈만)에 상한만 `max_console_text_bytes`.
pub fn checkConsoleText(text: []const u8) Error!void {
    if (text.len > wire.max_console_text_bytes) return error.TextTooLarge;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
    for (text) |byte| {
        if (byte == '\t' or byte == '\n' or byte == '\r') continue;
        if (byte < 0x20 or byte == 0x7f) return error.ControlCharacter;
    }
}

/// 콘솔 줄의 닫힌 필드(W9c①) — encode 와 decode 가 함께 지난다. 앞 문서의 버린 수와 그 `docs_back` 은 함께 0 이거나 함께 0 이 아니다
/// (4 회차 A). 버린 수만 싣는 frame 은 수준 log·빈 글·`docs_back` 0·버린 수(셋 중 하나) 있음.
pub fn checkConsoleMessage(value: message.ConsoleMessage) Error!void {
    try checkConsoleText(value.text);
    if ((value.dropped_old == 0) != (value.dropped_old_back == 0)) return error.InvalidConsole;
    if (value.has_entry) return;
    if (value.level != .log or value.text.len != 0 or value.docs_back != 0) return error.InvalidConsole;
    if (value.dropped_errors == 0 and value.dropped_other == 0 and value.dropped_old == 0) return error.InvalidConsole;
}

pub fn writeConsoleMessage(cursor: *Cursor, value: message.ConsoleMessage) Error!void {
    try checkConsoleMessage(value);
    try writeBrowser(cursor, value.browser);
    try cursor.writeByte(@backingInt(value.level));
    try cursor.writeByte(value.docs_back);
    try cursor.writeU32(value.dropped_errors);
    try cursor.writeU32(value.dropped_other);
    try cursor.writeU32(value.dropped_old);
    try cursor.writeByte(value.dropped_old_back);
    try cursor.writeByte(@intFromBool(value.has_entry));
    try cursor.writeU32(@intCast(value.text.len));
    try cursor.writeBytes(value.text);
}

pub fn readConsoleMessage(cursor: *ReadCursor) Error!message.ConsoleMessage {
    const browser = try readBrowser(cursor);
    const level = std.enums.fromInt(message.ConsoleLevel, try cursor.readByte()) orelse return error.InvalidConsole;
    const docs_back = try cursor.readByte();
    const dropped_errors = try cursor.readU32();
    const dropped_other = try cursor.readU32();
    const dropped_old = try cursor.readU32();
    const dropped_old_back = try cursor.readByte();
    const has_entry = try readBool(cursor);
    const len = try cursor.readU32();
    // 상한은 본문을 읽기 전에 — 길이만으로 거절할 수 있다.
    if (len > wire.max_console_text_bytes) return error.TextTooLarge;
    const value: message.ConsoleMessage = .{
        .browser = browser,
        .level = level,
        .docs_back = docs_back,
        .dropped_errors = dropped_errors,
        .dropped_other = dropped_other,
        .dropped_old = dropped_old,
        .dropped_old_back = dropped_old_back,
        .has_entry = has_entry,
        .text = try cursor.readBytes(len),
    };
    try checkConsoleMessage(value);
    return value;
}

/// 파일 경로(W5a): 비지 않고, 절대 경로이고, `max_text_bytes` 안이고, UTF-8 이며 제어 문자가 없다. 경로는 maru 가 열기
/// 창에서 받은 것이라 sidecar 쪽은 이 규칙만 본다(파일이 있는지는 렌더러가 읽을 때 드러난다).
pub fn checkPath(path: []const u8) Error!void {
    if (path.len == 0 or path[0] != '/') return error.InvalidPath;
    if (path.len > max_text_bytes) return error.TextTooLarge;
    if (!std.unicode.utf8ValidateSlice(path)) return error.InvalidUtf8;
    if (hasControl(path)) return error.ControlCharacter;
}

pub fn writePath(cursor: *Cursor, path: []const u8) Error!void {
    try checkPath(path);
    try cursor.writeU32(@intCast(path.len));
    try cursor.writeBytes(path);
}

pub fn readPath(cursor: *ReadCursor) Error![]const u8 {
    const len = try cursor.readU32();
    if (len > max_text_bytes) return error.TextTooLarge;
    const path = try cursor.readBytes(len);
    try checkPath(path);
    return path;
}

/// 요청 번호는 0 이 아니다(browser id 와 같은 규칙 — 0 은 「없음」으로 남긴다).
pub fn writeRequest(cursor: *Cursor, browser: BrowserId, request: u32) Error!void {
    try writeBrowser(cursor, browser);
    if (request == 0) return error.InvalidRequestId;
    try cursor.writeU32(request);
}

pub fn readRequest(cursor: *ReadCursor) Error!message.Request {
    const browser = try readBrowser(cursor);
    const request = try cursor.readU32();
    if (request == 0) return error.InvalidRequestId;
    return .{ .browser = browser, .request = request };
}

/// 출처 상한 — 호스트 이름(253)과 scheme·포트가 들어간다. 대화상자 제목에 들어가므로 짧게 둔다.
pub const max_origin_bytes: usize = 255;

/// 출처: 빈 글(불투명 출처 — maru 는 「이 페이지」로 보인다)이거나 `scheme://host[:port]`. scheme 은 소문자·숫자·`+.-`,
/// 호스트는 글자·숫자·`.-_`·IPv6 대괄호(`[::1]`)와 유니코드 IDN(CEF 가 안전할 때만 유니코드로 준다), 포트는 숫자다. 경로·질의·
/// 사용자 정보(`@`)·공백·제어 문자는 거절한다 — 제목의 출처 자리에 사이트가 고른 글이 들어가면 위장이 된다(적대 검증).
pub fn checkOrigin(origin: []const u8) Error!void {
    if (origin.len == 0) return;
    if (origin.len > max_origin_bytes) return error.InvalidOrigin;
    if (!std.unicode.utf8ValidateSlice(origin)) return error.InvalidUtf8;
    const sep = std.mem.indexOf(u8, origin, "://") orelse return error.InvalidOrigin;
    if (sep == 0) return error.InvalidOrigin;
    for (origin[0..sep], 0..) |byte, i| {
        const ok = std.ascii.isLower(byte) or (i > 0 and (std.ascii.isDigit(byte) or byte == '+' or byte == '.' or byte == '-'));
        if (!ok) return error.InvalidOrigin;
    }
    var host = origin[sep + 3 ..];
    if (host.len == 0) return error.InvalidOrigin;
    // 포트: 마지막 `:` 뒤가 숫자면 뗀다(IPv6 대괄호 안의 `:` 는 `]` 뒤가 아니면 포트가 아니다).
    if (std.mem.lastIndexOfScalar(u8, host, ':')) |colon| {
        const after_bracket = std.mem.lastIndexOfScalar(u8, host, ']');
        if (after_bracket == null or after_bracket.? < colon) {
            const port = host[colon + 1 ..];
            if (port.len == 0 or port.len > 5) return error.InvalidOrigin;
            for (port) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidOrigin;
            host = host[0..colon];
        }
    }
    if (host.len == 0) return error.InvalidOrigin;
    if (host[0] == '[') {
        if (host[host.len - 1] != ']') return error.InvalidOrigin;
        for (host[1 .. host.len - 1]) |byte| if (!(std.ascii.isHex(byte) or byte == ':' or byte == '.')) return error.InvalidOrigin;
        return;
    }
    var it = std.unicode.Utf8View.initUnchecked(host).iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x80) {
            const byte: u8 = @intCast(cp);
            if (!(std.ascii.isAlphanumeric(byte) or byte == '.' or byte == '-' or byte == '_')) return error.InvalidOrigin;
        } else if (deceptive(cp)) return error.InvalidOrigin;
    }
}

/// IDN 호스트에 들어가면 제목을 속이는 글자 — C1 제어, 방향 제어(U+202E 등), 줄·문단 구분(NSAlert 에서 줄바꿈으로 보인다),
/// 폭 없는 글자, 빗금 닮은꼴(U+2044·U+2215·U+FF0F — 호스트 안에 가짜 경로를 그린다). CEF 의 보안 표시는 이런 글을 안 주지만
/// sidecar 는 믿지 않는다(적대 검증).
fn deceptive(cp: u21) bool {
    return (cp >= 0x80 and cp <= 0x9f) or (cp >= 0x200b and cp <= 0x200f) or (cp >= 0x2028 and cp <= 0x202e) or
        (cp >= 0x2060 and cp <= 0x206f) or cp == 0xfeff or cp == 0x2044 or cp == 0x2215 or cp == 0xff0f or cp == 0x00ad;
}

pub fn writeOrigin(cursor: *Cursor, origin: []const u8) Error!void {
    try checkOrigin(origin);
    try cursor.writeU32(@intCast(origin.len));
    try cursor.writeBytes(origin);
}

pub fn readOrigin(cursor: *ReadCursor) Error![]const u8 {
    const len = try cursor.readU32();
    if (len > max_origin_bytes) return error.InvalidOrigin;
    const origin = try cursor.readBytes(len);
    try checkOrigin(origin);
    return origin;
}

/// 권한 집합(W5b) — 정의된 비트만, 프롬프트·미디어 중 하나만(둘 다 비거나 둘 다 차면 거절). 기억된 허용 표시는 위치만 청한
/// 요청에만(W5b2).
pub fn checkPermissions(kinds: u32, media: u8, remembered: bool) Error!void {
    if (kinds & ~message.permission_kind_mask != 0 or media & ~message.permission_media_mask != 0) return error.InvalidPermissions;
    if ((kinds == 0) == (media == 0)) return error.InvalidPermissions;
    if (remembered and kinds != message.PermissionKind.geolocation.bit()) return error.InvalidPermissions;
}

/// 좌표(W5b2) — 없음이면 모두 0, 있으면 범위 안의 유한한 값.
pub fn checkGeolocation(value: message.Geolocation) Error!void {
    if (!value.available) {
        if (value.latitude != 0 or value.longitude != 0 or value.accuracy != 0) return error.InvalidGeolocation;
        return;
    }
    if (!std.math.isFinite(value.latitude) or !std.math.isFinite(value.longitude) or !std.math.isFinite(value.accuracy)) return error.InvalidGeolocation;
    if (value.latitude < -90 or value.latitude > 90 or value.longitude < -180 or value.longitude > 180) return error.InvalidGeolocation;
    if (!(value.accuracy > 0) or value.accuracy > message.max_geolocation_accuracy) return error.InvalidGeolocation;
}

pub fn writeF64(cursor: *Cursor, value: f64) Error!void {
    try cursor.writeU64(@bitCast(value));
}

pub fn readF64(cursor: *ReadCursor) Error!f64 {
    return @bitCast(try cursor.readU64());
}

pub fn writeRect(cursor: *Cursor, rect: Rect) Error!void {
    try writeExtent(cursor, rect.x);
    try writeExtent(cursor, rect.y);
    if (rect.width > max_pointer_extent or rect.height > max_pointer_extent) return error.InvalidCoordinate;
    try cursor.writeU32(rect.width);
    try cursor.writeU32(rect.height);
}

pub fn readRect(cursor: *ReadCursor) Error!Rect {
    const rect: Rect = .{
        .x = try readExtent(cursor),
        .y = try readExtent(cursor),
        .width = try cursor.readU32(),
        .height = try cursor.readU32(),
    };
    if (rect.width > max_pointer_extent or rect.height > max_pointer_extent) return error.InvalidCoordinate;
    return rect;
}

pub fn readHello(cursor: *ReadCursor) Error!Hello {
    return .{ .instance = try cursor.readU64(), .nonce = try cursor.readU64() };
}

/// 제안 목록의 한 항목(W6m①) — 값은 비지 않고, 레이블은 값과 다를 때만(아니면 빈 글).
pub const DatalistItem = struct { value: []const u8, label: []const u8 };

fn checkDatalistText(text: []const u8) Error!void {
    if (text.len > message.max_datalist_text_bytes) return error.InvalidDatalist;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
    if (hasControl(text)) return error.ControlCharacter;
}

/// 덩어리를 앞에서부터 읽는다 — `[u16 값 길이][값][u16 레이블 길이][레이블]` 의 연속. 항목마다 글 규칙을 본다.
pub const DatalistItems = struct {
    bytes: []const u8,
    pos: usize = 0,

    pub fn next(self: *DatalistItems) Error!?DatalistItem {
        if (self.pos == self.bytes.len) return null;
        var cursor = ReadCursor{ .bytes = self.bytes, .pos = self.pos };
        const value = try cursor.readBytes(try cursor.readU16());
        const label = try cursor.readBytes(try cursor.readU16());
        self.pos = cursor.pos;
        if (value.len == 0 or std.mem.eql(u8, value, label)) return error.InvalidDatalist;
        try checkDatalistText(value);
        try checkDatalistText(label);
        return .{ .value = value, .label = label };
    }
};

/// 덩어리 전체(W6m①): 1 개 이상 `max_datalist_items` 개 이하, `max_datalist_bytes` 안, 정확히 `count` 개로 끝난다.
pub fn checkDatalistItems(count: u16, items: []const u8) Error!void {
    if (count == 0 or count > message.max_datalist_items or items.len > message.max_datalist_bytes) return error.InvalidDatalist;
    var it: DatalistItems = .{ .bytes = items };
    var seen: u16 = 0;
    while (try it.next()) |_| {
        if (seen == count) return error.InvalidDatalist;
        seen += 1;
    }
    if (seen != count) return error.InvalidDatalist;
}

/// sidecar 쪽 — 호출자 버퍼에 덩어리를 쌓는다. 글은 글자 경계에서 `max_datalist_text_bytes` 로 자르고 제어 문자는 공백으로 —
/// 빈 값만 건너뛴다(대리 스크립트도 빈 값을 건너뛴다: 고른 번호가 스크립트가 쥔 항목과 같은 차례여야 한다). 상한(개수·
/// 바이트)에 닿으면 false 를 돌려주고 더 쌓지 않는다(뒤 항목만 빠져 앞 항목의 번호는 그대로다).
pub const DatalistBuilder = struct {
    buf: []u8,
    len: usize = 0,
    count: u16 = 0,

    pub fn add(self: *DatalistBuilder, value_in: []const u8, label_in: []const u8) bool {
        if (self.count >= message.max_datalist_items) return false;
        const value = text_mod.clampUtf8(value_in, message.max_datalist_text_bytes);
        if (value.len == 0) return true;
        const label = text_mod.clampUtf8(label_in, message.max_datalist_text_bytes);
        if (self.len + 2 + value.len + 2 + label.len > @min(self.buf.len, message.max_datalist_bytes)) return false;
        const value_at = self.len + 2;
        @memcpy(self.buf[value_at..][0..value.len], value);
        text_mod.replaceControl(self.buf[value_at..][0..value.len]);
        const label_at = value_at + value.len + 2;
        @memcpy(self.buf[label_at..][0..label.len], label);
        text_mod.replaceControl(self.buf[label_at..][0..label.len]);
        // 다듬은 뒤 값과 같은 레이블은 비운다(닫힌 필드 — 레이블은 값과 다를 때만).
        const label_len = if (std.mem.eql(u8, self.buf[value_at..][0..value.len], self.buf[label_at..][0..label.len])) 0 else label.len;
        std.mem.writeInt(u16, self.buf[self.len..][0..2], @intCast(value.len), .big);
        std.mem.writeInt(u16, self.buf[value_at + value.len ..][0..2], @intCast(label_len), .big);
        self.len = label_at + label_len;
        self.count += 1;
        return true;
    }

    pub fn items(self: *const DatalistBuilder) []const u8 {
        return self.buf[0..self.len];
    }
};

/// C0 제어 문자와 DEL. 제목·설명은 웹 페이지가 통제하는 글이라 ESC·OSC·NUL 이 maru 의 UI·로그·터미널 제목으로
/// 흘러가면 주입이 된다(적대 검증) — sidecar 는 `text.replaceControl` 로 치환해 보내고, 받는 쪽은 남아 있으면 거절한다.
/// URL 은 제어 문자를 퍼센트 인코딩해야 하므로 날것이 있으면 거절한다.
fn hasControl(bytes: []const u8) bool {
    for (bytes) |byte| if (byte < 0x20 or byte == 0x7f) return true;
    return false;
}

pub fn checkUrl(url: []const u8) Error!void {
    if (url.len == 0) return error.EmptyUrl;
    if (url.len > max_url_bytes) return error.UrlTooLarge;
    if (!std.unicode.utf8ValidateSlice(url)) return error.InvalidUtf8;
    if (hasControl(url)) return error.ControlCharacter;
}

pub fn checkText(text: []const u8) Error!void {
    if (text.len > max_text_bytes) return error.TextTooLarge;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
    if (hasControl(text)) return error.ControlCharacter;
}

pub fn writeUrl(cursor: *Cursor, url: []const u8) Error!void {
    try checkUrl(url);
    try cursor.writeU32(@intCast(url.len));
    try cursor.writeBytes(url);
}

pub fn readUrl(cursor: *ReadCursor) Error![]const u8 {
    const len = try cursor.readU32();
    // 길이만으로 거절할 수 있으면 본문을 읽기 전에 거절한다(같은 상한을 checkUrl 이 다시 본다).
    if (len > max_url_bytes) return error.UrlTooLarge;
    const url = try cursor.readBytes(len);
    try checkUrl(url);
    return url;
}

pub fn writeText(cursor: *Cursor, text: []const u8) Error!void {
    try checkText(text);
    try cursor.writeU32(@intCast(text.len));
    try cursor.writeBytes(text);
}

pub fn readText(cursor: *ReadCursor) Error![]const u8 {
    const len = try cursor.readU32();
    if (len > max_text_bytes) return error.TextTooLarge;
    const text = try cursor.readBytes(len);
    try checkText(text);
    return text;
}

/// 페이지 찾기 글(P0-2) — 비지 않고 `max_find_text_bytes` 까지, UTF-8, 제어 문자 없음(탭·줄바꿈도 — 오버레이 검색어는 한 줄이다).
pub fn checkFindText(text: []const u8) Error!void {
    if (text.len == 0 or text.len > wire.max_find_text_bytes) return error.InvalidFind;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
    if (hasControl(text)) return error.ControlCharacter;
}

/// `find`(P0-2): browser · request(0 아님) · forward · 글(u32 길이 + 바이트).
pub fn writeFind(cursor: *Cursor, value: message.Find) Error!void {
    try writeBrowser(cursor, value.browser);
    if (value.request == 0) return error.InvalidFind;
    try checkFindText(value.text);
    try cursor.writeU32(value.request);
    try cursor.writeByte(@intFromBool(value.forward));
    try cursor.writeU32(@intCast(value.text.len));
    try cursor.writeBytes(value.text);
}

pub fn readFind(cursor: *ReadCursor) Error!message.Find {
    const browser = try readBrowser(cursor);
    const request = try cursor.readU32();
    if (request == 0) return error.InvalidFind;
    const forward = try readBool(cursor);
    const len = try cursor.readU32();
    // 길이만으로 거절할 수 있으면 본문을 읽기 전에 거절한다(같은 상한을 `checkFindText` 가 다시 본다).
    if (len == 0 or len > wire.max_find_text_bytes) return error.InvalidFind;
    const text = try cursor.readBytes(len);
    try checkFindText(text);
    return .{ .browser = browser, .request = request, .forward = forward, .text = text };
}

/// 찾기 답의 닫힌 칸(P0-2) — request 0 아님, 차례는 일치 수를 넘지 않고, 일치가 없으면 차례도 0.
pub fn checkFindResult(value: message.FindResult) Error!void {
    if (value.request == 0) return error.InvalidFind;
    if (value.active > value.count) return error.InvalidFind;
    if (value.count == 0 and value.active != 0) return error.InvalidFind;
}

/// `find_result`(P0-2): browser · request · count · active · final.
pub fn writeFindResult(cursor: *Cursor, value: message.FindResult) Error!void {
    try writeBrowser(cursor, value.browser);
    try checkFindResult(value);
    try cursor.writeU32(value.request);
    try cursor.writeU32(value.count);
    try cursor.writeU32(value.active);
    try cursor.writeByte(@intFromBool(value.final));
}

pub fn readFindResult(cursor: *ReadCursor) Error!message.FindResult {
    const value: message.FindResult = .{
        .browser = try readBrowser(cursor),
        .request = try cursor.readU32(),
        .count = try cursor.readU32(),
        .active = try cursor.readU32(),
        .final = try readBool(cursor),
    };
    try checkFindResult(value);
    return value;
}

/// 사이트 권한 묻기(2026-11-18): request(0 아님) · 지울 종류(0 = 없음) · 지울 출처(종류가 있으면 비지 않은 출처, 없으면 빈 글).
pub fn checkSitePermissions(value: message.SitePermissions) Error!void {
    if (value.request == 0) return error.InvalidSitePermissions;
    if (value.reset_kind == 0) {
        if (value.reset_origin.len != 0) return error.InvalidSitePermissions;
        return;
    }
    _ = std.enums.fromInt(message.SitePermissionKind, value.reset_kind) orelse return error.InvalidSitePermissions;
    if (value.reset_origin.len == 0) return error.InvalidSitePermissions;
    try checkOrigin(value.reset_origin);
}

pub fn writeSitePermissions(cursor: *Cursor, value: message.SitePermissions) Error!void {
    try checkSitePermissions(value);
    try cursor.writeU32(value.request);
    try cursor.writeByte(value.reset_kind);
    try writeOrigin(cursor, value.reset_origin);
}

pub fn readSitePermissions(cursor: *ReadCursor) Error!message.SitePermissions {
    const value: message.SitePermissions = .{
        .request = try cursor.readU32(),
        .reset_kind = try cursor.readByte(),
        .reset_origin = try readOrigin(cursor),
    };
    try checkSitePermissions(value);
    return value;
}

/// 사이트 권한 목록의 닫힌 칸 — request 0 아님, 행 수는 상한·`total` 을 넘지 않는다, 행마다 아는 종류·결정과 비지 않은 출처.
pub fn checkSitePermissionsList(value: *const message.SitePermissionsList) Error!void {
    if (value.request == 0) return error.InvalidSitePermissions;
    if (value.count > message.max_site_permission_entries or value.count > value.total) return error.InvalidSitePermissions;
    for (value.slice()) |e| {
        if (e.origin.len == 0) return error.InvalidSitePermissions;
        try checkOrigin(e.origin);
    }
}

/// `site_permissions_list`: request · total · unlisted · count(u8) · 행마다 종류(u8) · 결정(u8) · 출처.
pub fn writeSitePermissionsList(cursor: *Cursor, value: *const message.SitePermissionsList) Error!void {
    try checkSitePermissionsList(value);
    try cursor.writeU32(value.request);
    try cursor.writeU32(value.total);
    try cursor.writeU32(value.unlisted);
    try cursor.writeByte(value.count);
    for (value.slice()) |e| {
        try cursor.writeByte(@backingInt(e.kind));
        try cursor.writeByte(@backingInt(e.setting));
        try writeOrigin(cursor, e.origin);
    }
}

pub fn readSitePermissionsList(cursor: *ReadCursor) Error!message.SitePermissionsList {
    var value: message.SitePermissionsList = .{
        .request = try cursor.readU32(),
        .total = try cursor.readU32(),
        .unlisted = try cursor.readU32(),
    };
    const count = try cursor.readByte();
    if (count > message.max_site_permission_entries) return error.InvalidSitePermissions;
    for (0..count) |i| {
        value.entries[i] = .{
            .kind = std.enums.fromInt(message.SitePermissionKind, try cursor.readByte()) orelse return error.InvalidSitePermissions,
            .setting = std.enums.fromInt(message.SitePermissionSetting, try cursor.readByte()) orelse return error.InvalidSitePermissions,
            .origin = try readOrigin(cursor),
        };
    }
    value.count = count;
    try checkSitePermissionsList(&value);
    return value;
}

/// bootstrap 이름은 1~127 바이트의 출력 가능한 ASCII(공백 제외)만 받는다 — 이름이 곧 신뢰 경계의 주소라 느슨하게 받지 않는다.
fn validService(name: []const u8) bool {
    if (name.len == 0 or name.len > wire.max_service_bytes) return false;
    for (name) |byte| if (byte <= 0x20 or byte >= 0x7f) return false;
    return true;
}

pub fn writeService(cursor: *Cursor, name: []const u8) Error!void {
    if (!validService(name)) return error.InvalidServiceName;
    try cursor.writeByte(@intCast(name.len));
    try cursor.writeBytes(name);
}

pub fn readService(cursor: *ReadCursor) Error![]const u8 {
    const len = try cursor.readByte();
    const name = try cursor.readBytes(len);
    if (!validService(name)) return error.InvalidServiceName;
    return name;
}

/// 끌어 온 조각(W6d①)의 종류별 규칙 — 비지 않는다. 경로는 `checkPath`, 글·HTML 은 IME 글 규칙(조각마다 `max_ime_text_bytes`,
/// 탭·줄바꿈 말고는 제어 문자 거절 — maru 가 공백으로 바꿔 보낸다), 주소는 `checkUrl`, 주소 제목은 대화상자 글 규칙.
pub fn checkDragData(kind: message.DragDataKind, bytes: []const u8) Error!void {
    if (bytes.len == 0) return error.InvalidDrag;
    switch (kind) {
        .path => try checkPath(bytes),
        .text, .html => try checkImeText(bytes),
        .url => try checkUrl(bytes),
        .url_title => try checkDialogText(bytes),
    }
}

fn dragDataLimit(kind: message.DragDataKind) usize {
    return switch (kind) {
        .path, .url_title => max_text_bytes,
        .text, .html => max_ime_text_bytes,
        .url => max_url_bytes,
    };
}

pub fn writeDragData(cursor: *Cursor, kind: message.DragDataKind, bytes: []const u8) Error!void {
    try checkDragData(kind, bytes);
    try cursor.writeByte(@backingInt(kind));
    try cursor.writeU32(@intCast(bytes.len));
    try cursor.writeBytes(bytes);
}

pub fn readDragData(cursor: *ReadCursor, browser: BrowserId) Error!message.DragData {
    const kind = std.enums.fromInt(message.DragDataKind, try cursor.readByte()) orelse return error.UnknownDragKind;
    const len = try cursor.readU32();
    if (len > dragDataLimit(kind)) return if (kind == .url) error.UrlTooLarge else error.TextTooLarge;
    const bytes = try cursor.readBytes(len);
    try checkDragData(kind, bytes);
    return .{ .browser = browser, .kind = kind, .bytes = bytes };
}

/// 끌기 알림의 닫힌 필드(W6d①): 허용 동작은 `drag_operation_mask` 안, leave 는 자리·수식키·허용 동작이 없고 drop 은 허용 동작이
/// 없다(놓을 때의 동작은 마지막 over 가 정했다 — CEF `drag_target_drop` 도 받지 않는다).
pub fn checkDragTarget(value: message.DragTarget) Error!void {
    if (value.allowed & ~message.drag_operation_mask != 0) return error.InvalidDrag;
    switch (value.kind) {
        .enter, .over => {},
        .leave => if (value.point.x != 0 or value.point.y != 0 or @as(u16, @bitCast(value.modifiers)) != 0 or value.allowed != 0) return error.InvalidDrag,
        .drop => if (value.allowed != 0) return error.InvalidDrag,
    }
    // 페이지 끌기 데이터는 enter 에서만 고른다.
    if (value.source != 0 and value.kind != .enter) return error.InvalidDrag;
}

/// 페이지가 시작한 끌기의 조각(W6d②) — 비지 않는다. 글·HTML 은 IME 글 규칙(sidecar 가 제어 문자를 공백으로 바꿔 보낸다),
/// 주소는 `checkUrl`, 제목은 대화상자 글 규칙, 그림은 바이트 그대로(조각마다 `max_ime_text_bytes` — maru 가 그림으로 풀어
/// 보고 못 풀면 버린다).
pub fn checkDragOutData(kind: message.DragOutDataKind, bytes: []const u8) Error!void {
    if (bytes.len == 0) return error.InvalidDrag;
    switch (kind) {
        .text, .html => try checkImeText(bytes),
        .url => try checkUrl(bytes),
        .url_title, .file_name => try checkDialogText(bytes),
        .image_png, .file_contents => if (bytes.len > max_ime_text_bytes) return error.TextTooLarge,
    }
}

fn dragOutDataLimit(kind: message.DragOutDataKind) usize {
    return switch (kind) {
        .url_title, .file_name => max_text_bytes,
        .text, .html, .image_png, .file_contents => max_ime_text_bytes,
        .url => max_url_bytes,
    };
}

pub fn writeDragOutData(cursor: *Cursor, value: message.DragOutData) Error!void {
    if (value.drag == 0) return error.InvalidDrag;
    try checkDragOutData(value.kind, value.bytes);
    try writeBrowser(cursor, value.browser);
    try cursor.writeU32(value.drag);
    try cursor.writeByte(@backingInt(value.kind));
    try cursor.writeU32(@intCast(value.bytes.len));
    try cursor.writeBytes(value.bytes);
}

pub fn readDragOutData(cursor: *ReadCursor) Error!message.DragOutData {
    const browser = try readBrowser(cursor);
    const drag = try cursor.readU32();
    if (drag == 0) return error.InvalidDrag;
    const kind = std.enums.fromInt(message.DragOutDataKind, try cursor.readByte()) orelse return error.UnknownDragKind;
    const len = try cursor.readU32();
    if (len > dragOutDataLimit(kind)) return if (kind == .url) error.UrlTooLarge else error.TextTooLarge;
    const bytes = try cursor.readBytes(len);
    try checkDragOutData(kind, bytes);
    return .{ .browser = browser, .drag = drag, .kind = kind, .bytes = bytes };
}

/// 페이지가 시작한 끌기(W6d②): 번호는 0 이 아니고, 허용 동작은 `drag_operation_mask` 안, 그림 크기는 view 상한 안이며 그림이
/// 없으면(크기 0) 잡은 자리도 0 이다.
pub fn checkDragOut(value: message.DragOut) Error!void {
    if (value.drag == 0 or value.allowed & ~message.drag_operation_mask != 0) return error.InvalidDrag;
    if (value.image_width > max_view_extent or value.image_height > max_view_extent) return error.InvalidDrag;
    if ((value.image_width == 0) != (value.image_height == 0)) return error.InvalidDrag;
    if (value.image_width == 0 and (value.hotspot.x != 0 or value.hotspot.y != 0)) return error.InvalidDrag;
    if (value.file_size > message.max_drag_file_bytes) return error.InvalidDrag;
}

/// DevTools 메서드 이름(W9-0b) — `Domain.method` 모양: 비지 않고 상한 안, 영숫자와 `.` 만, `.` 로 시작·끝나지 않는다.
pub fn checkDevtoolsMethod(method: []const u8) Error!void {
    if (method.len == 0 or method.len > message.max_devtools_method_bytes) return error.InvalidDevtools;
    if (method[0] == '.' or method[method.len - 1] == '.') return error.InvalidDevtools;
    for (method) |b| if (!std.ascii.isAlphanumeric(b) and b != '.') return error.InvalidDevtools;
}

/// JSON 의 객체·배열 중첩이 `max` 안인가(문자열 안의 괄호는 세지 않는다). 모양 검사는 하지 않는다 — `std.json.validate` 와 함께 쓴다.
pub fn jsonDepthWithin(bytes: []const u8, max: usize) bool {
    var depth: usize = 0;
    var in_string = false;
    var escaped = false;
    for (bytes) |b| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (b == '\\') {
                escaped = true;
            } else if (b == '"') in_string = false;
            continue;
        }
        switch (b) {
            '"' => in_string = true,
            '{', '[' => {
                depth += 1;
                if (depth > max) return false;
            },
            '}', ']' => depth -|= 1,
            else => {},
        }
    }
    return true;
}

pub fn checkDevtoolsCall(value: message.DevtoolsCall) Error!void {
    if (value.call == 0 or value.params_size > message.max_devtools_params_bytes) return error.InvalidDevtools;
    try checkDevtoolsMethod(value.method);
    try checkDevtoolsFrame(value.frame);
}

/// wire 30: 호출의 frame — 빈 글이거나 16 진 글자 1..`max_devtools_frame_bytes`(sidecar 가 JSON 에 그대로 싣는다 — 따옴표·역슬래시가 들어오면
/// 메시지 모양을 바꿀 수 있다).
pub fn checkDevtoolsFrame(frame: []const u8) Error!void {
    if (frame.len > message.max_devtools_frame_bytes) return error.InvalidDevtools;
    for (frame) |b| if (!std.ascii.isHex(b)) return error.InvalidDevtools;
}

pub fn checkDevtoolsData(value: message.DevtoolsData) Error!void {
    if (value.call == 0 or value.bytes.len == 0 or value.bytes.len > message.devtools_chunk_bytes) return error.InvalidDevtools;
}

pub fn checkDevtoolsResult(value: message.DevtoolsResult) Error!void {
    if (value.call == 0 or value.size > message.max_devtools_result_bytes) return error.InvalidDevtools;
    if (!value.status.carriesResult() and value.size != 0) return error.InvalidDevtools;
}

pub fn writeDevtoolsData(cursor: *Cursor, value: message.DevtoolsData) Error!void {
    try checkDevtoolsData(value);
    try writeBrowser(cursor, value.browser);
    try cursor.writeU32(value.call);
    try cursor.writeU32(@intCast(value.bytes.len));
    try cursor.writeBytes(value.bytes);
}

pub fn readDevtoolsData(cursor: *ReadCursor) Error!message.DevtoolsData {
    const browser = try readBrowser(cursor);
    const call = try cursor.readU32();
    const len = try cursor.readU32();
    if (len == 0 or len > message.devtools_chunk_bytes) return error.InvalidDevtools;
    const value: message.DevtoolsData = .{ .browser = browser, .call = call, .bytes = try cursor.readBytes(len) };
    try checkDevtoolsData(value);
    return value;
}

/// 파일 내용 끝(W6d③): 번호는 0 이 아니고, 크기는 상한 안이며 실패면 0.
pub fn checkDragFileReady(value: message.DragFileReady) Error!void {
    if (value.drag == 0 or value.size > message.max_drag_file_bytes or (!value.ok and value.size != 0)) return error.InvalidDrag;
}

pub fn checkDragSourceEnd(value: message.DragSourceEnd) Error!void {
    if (value.drag == 0) return error.InvalidDrag;
    try checkDragOperation(value.operation);
}

/// 페이지가 받아들이는 동작은 0 이거나 `drag_operation_mask` 안의 비트 하나다.
pub fn checkDragOperation(operation: u32) Error!void {
    if (operation & ~message.drag_operation_mask != 0 or @popCount(operation) > 1) return error.InvalidDrag;
}

/// 우클릭 메뉴(W6c)의 닫힌 필드 — `message.ContextMenuFlags` 주석.
pub fn checkContextMenu(menu: u32, flags: message.ContextMenuFlags, selection: []const u8) Error!void {
    if (menu == 0) return error.InvalidContextMenu;
    if (flags.link_openable and !flags.link) return error.InvalidContextMenu;
    if (flags.image_openable and !flags.image) return error.InvalidContextMenu;
    // W6h②: 동영상·오디오는 미디어 안의 둘 중 하나, 나머지 미디어 표지는 그중 하나와 함께만.
    if ((flags.media_video or flags.media_audio) and !flags.media) return error.InvalidContextMenu;
    if (flags.media_video and flags.media_audio) return error.InvalidContextMenu;
    const media_detail = flags.media_loop or flags.media_can_loop or flags.media_controls or flags.media_can_toggle_controls or
        flags.media_openable or flags.media_copyable;
    if (media_detail and !(flags.media_video or flags.media_audio)) return error.InvalidContextMenu;
    if (flags.media_frame and !flags.media_video) return error.InvalidContextMenu;
    if (flags._reserved != 0) return error.InvalidContextMenu;
    if (flags.image_loaded and !flags.image) return error.InvalidContextMenu;
    if (flags.selection_truncated and !flags.selection) return error.InvalidContextMenu;
    if (flags.selection != (selection.len != 0)) return error.InvalidContextMenu;
}

/// 다운로드(W10a) 글 — UTF-8, 제어 문자 없음, 상한 안(비어도 되는지는 부르는 쪽).
fn checkDownloadText(text: []const u8, max: usize) Error!void {
    if (text.len > max) return error.InvalidDownload;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
    if (hasControl(text)) return error.ControlCharacter;
}

pub fn checkDownloadBegin(value: message.DownloadBegin) Error!void {
    if (value.download == 0 or value.total < -1) return error.InvalidDownload;
    try checkDownloadText(value.url, message.max_download_url_bytes);
    try checkDownloadText(value.mime, message.max_download_mime_bytes);
    try checkDownloadText(value.name, message.max_download_name_bytes);
    if (value.name.len == 0 or std.mem.indexOfScalar(u8, value.name, '/') != null or
        std.mem.eql(u8, value.name, ".") or std.mem.eql(u8, value.name, "..")) return error.InvalidDownload;
}

pub fn checkDownloadUpdate(value: message.DownloadUpdate) Error!void {
    if (value.download == 0 or value.received < 0 or value.total < -1) return error.InvalidDownload;
}

pub fn checkDownloadDecide(value: message.DownloadDecide) Error!void {
    if (value.download == 0) return error.InvalidDownload;
    if (value.path.len != 0) try checkPath(value.path);
}

/// sidecar 쪽 — 서버·페이지가 정한 글을 보낼 수 있게 다듬는다(W10a): 글자 경계에서 `max` 로 자르고 제어 문자는 공백으로. 고칠 수
/// 없는 UTF-8 이면 빈 글. 결과는 `out` 안.
pub fn tidyDownloadText(text: []const u8, max: usize, out: []u8) []const u8 {
    const clamped = text_mod.clampUtf8(text, @min(max, out.len));
    @memcpy(out[0..clamped.len], clamped);
    text_mod.replaceControl(out[0..clamped.len]);
    return out[0..clamped.len];
}

/// sidecar 쪽 — 제안 이름을 파일 이름 하나로(W10a): 다듬고 `/` 는 `_` 로, 비거나 `.`·`..` 면 `download`.
pub fn tidyDownloadName(name: []const u8, out: []u8) []const u8 {
    const tidy = tidyDownloadText(name, message.max_download_name_bytes, out);
    for (out[0..tidy.len]) |*byte| if (byte.* == '/') {
        byte.* = '_';
    };
    if (tidy.len == 0 or std.mem.eql(u8, tidy, ".") or std.mem.eql(u8, tidy, "..")) {
        const fallback = "download";
        @memcpy(out[0..fallback.len], fallback);
        return out[0..fallback.len];
    }
    return out[0..tidy.len];
}

test "download names are tidied into one file name (W10a)" {
    var buf: [message.max_download_name_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("a_b c.txt", tidyDownloadName("a/b\x0dc.txt", &buf));
    try std.testing.expectEqualStrings("download", tidyDownloadName("..", &buf));
    try std.testing.expectEqualStrings("download", tidyDownloadName("", &buf));
    try std.testing.expectEqualStrings("download", tidyDownloadName("\xff\xfe", &buf)); // 고칠 수 없는 UTF-8
    const long = array_repeat.repeat("가", 100); // 300 바이트 — 글자 경계(255 → 255 = 85 글자)에서
    try std.testing.expectEqual(@as(usize, 255), tidyDownloadName(long, &buf).len);
    try checkDownloadBegin(.{ .browser = 1, .download = 1, .url = "", .name = tidyDownloadName("x/y", &buf), .mime = "", .total = -1 });
}
