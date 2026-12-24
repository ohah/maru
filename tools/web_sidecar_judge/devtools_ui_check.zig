//! DevTools(wire 33) 판정 — 진짜 `maru-web-host` 가 창 없는 DevTools 를 대상 탭에 잇는가. 판정자가 **maru 역할**로 `devtools_open` 을 보내고, 화면의
//! 글을 그 화면의 CDP 로 읽는다. 페이지는 `http.zig` 의 `/du?k=…`.
//!
//!   dui-open        화면이 뜨고 실제 문서가 보인다(다른 사이트 iframe·worker 의 콘솔까지), 페이지 자리는 왼쪽(처음 위치는 오른쪽 붙이기)
//!   dui-dock        화면의 위치 단추(아래·왼쪽·오른쪽)를 누르면 페이지 자리가 그대로 온다. 「분리」도 알리고, 다시 붙이면 새 자리가 온다
//!   dui-resize      화면의 크기를 바꾸면 페이지 자리가 따라온다
//!   dui-device      휴대폰 화면 흉내 — 페이지 자리가 그 기기 크기가 되고 페이지가 그 폭을 안다. 끄면 돌아온다
//!   dui-large       16 MiB 를 넘는 답은 조각으로 가고 화면이 센 크기와 맞는다(글자가 ASCII 가 아니어도)
//!   dui-two         두 탭에 하나씩 — 저마다 제 문서를 보인다
//!   dui-inspect     `devtools_inspect` 가 그 자리의 요소를 고른다
//!   dui-pick        화면의 요소 고르기로 페이지를 누르면 그 요소가 골라진다(페이지의 누름은 가지 않는다)
//!   dui-typed       사람의 키로 콘솔에 친 식이 돈다
//!   dui-menu        우클릭 메뉴는 화면이 스스로 그린다
//!   dui-copy        화면의 「복사」가 클립보드에 간다
//!   dui-pause       `debugger` 로 멈추고 F8 로 이어 간다. 그동안 다른 탭은 산다
//!   dui-detach      멈춘 채 화면을 닫으면 페이지가 이어 돌고, 화면이 바꾼 user agent 가 돌아온다
//!   dui-nav         다른 사이트로 옮기거나 렌더러가 죽은 뒤 다시 열어도 화면이 따라온다
//!   dui-reload      화면을 다시 불러도 다시 붙는다
//!   dui-record      네트워크 본문 기록과 함께 — 새로고침의 요청·본문 수가 화면이 없을 때와 같다
//!   dui-guard       화면은 다른 주소로 가지 못하고, maru 가 만들지 않은 `devtools://` 문서는 다리를 쓰지 못하고, 한 탭에 둘은 열리지 않는다
//!   dui-close       화면의 ✕ 는 화면만 닫고, 대상 탭이 닫히면(멈춘 채로도) 화면도 닫힌다
//!   dui-quiet       그동안 host 의 창 0 개, 재진입 0 번, 붙은 채 끝내도 종료 0
//!
//! 별도 창(wire 34 — `runWindow`, `--devtools-window` 로 이것만):
//!   duw-undock      「분리」하면 틀이 온다. 화면은 제 창의 크기로 돌고, 페이지는 틀을 다 쓴다. 페이지가 숨은 동안에도 콘솔이 돈다
//!   duw-phone       분리한 채 휴대폰 화면 — 자리는 틀 안이고, 틀의 손잡이를 끌면 바뀌고, 기기 목록은 틀이 스스로 그린다. 끄면 돌아온다
//!   duw-raise       요소를 고르거나 `debugger` 에서 멈추면 앞으로 나오려 한다
//!   duw-redock      다시 붙이면 새 자리가 오고, 또 분리하면 그 틀을 다시 쓴다
//!   duw-reload      화면을 다시 불러도 틀은 하나뿐이다(옛 틀은 닫힌다)
//!   duw-guard       틀은 다른 주소로 가지 못하고 팝업을 열지 못한다. 화면도 틀 밖의 것은 열지 못한다. maru 가 만들지 않은 devtools 문서는 틀을 열지 못한다
//!   duw-zoom        ⌘=·⌘- 가 화면과 틀을 키우고 줄인다. 페이지의 배율과 자리는 한 순간도 바뀌지 않는다
//!   duw-zoom-kept   배율은 다시 열어도 남고 ⌘0 이 되돌린다
//!   duw-remember    닫으면 틀도 닫힌다. 다시 열면 누르지 않아도 분리한 채로 뜬다
//!   duw-close       휴대폰 화면을 켜고 멈춘 채 대상 탭을 닫으면 화면과 틀이 모두 닫힌다. 네이티브 창 0 개

const std = @import("std");
const protocol = @import("web_sidecar_protocol");
const pasteboard = @import("web_sidecar_pasteboard");
const os = @import("os.zig");
const windows = @import("windows.zig");
const Host = @import("host.zig").Host;
const browsers_check = @import("browsers_check.zig");

const zoom_js = "Math.round(devicePixelRatio*100)+' '+innerWidth";

pub const Report = *const fn (ok: bool, name: []const u8, detail: []const u8) void;

const page_tab: u64 = 51;
const other_tab: u64 = 52;
const front_tab: u64 = 61;
const other_front: u64 = 62;
const wait_ms = 20_000;
const size: protocol.message.ViewSize = .{ .width = 1100, .height = 700, .scale = 1 };
const board = "maru.judge.devtools";
const gpa = std.heap.c_allocator;

/// 화면(또는 페이지)의 글 — 그림자 DOM 안까지, 빈칸과 폭 0 글자는 뺀다.
const text_js = "(function(){var o=[];function w(n){for(var c of n.childNodes){if(c.nodeType===3){if(!/^(STYLE|SCRIPT)$/.test(n.nodeName))o.push(c.textContent)}else{w(c);if(c.shadowRoot)w(c.shadowRoot)}}}w(document.body);return o.join('').replace(/[\\u200b\\s]/g,'')})()";
/// 이름표가 그 글로 시작하는 보이는 요소의 가운데 「x y」.
const find_js = "(function(l){function f(n){for(var c of n.childNodes){if(c.nodeType!==1)continue;var t=c.getAttribute('aria-label')||c.getAttribute('title')||'';if(t.indexOf(l)===0){var r=c.getBoundingClientRect();var z=devicePixelRatio;if(r.width)return Math.round((r.x+r.width/2)*z)+' '+Math.round((r.y+r.height/2)*z)}var x=f(c)||(c.shadowRoot&&f(c.shadowRoot));if(x)return x}return ''}return f(document.body)})";

/// 판정자 하나의 자리 — 온 것을 적고 그 브라우저의 CDP 로 식을 돌린다(`video_frame_check` 도 쓴다).
pub const Seat = struct {
    host: *Host,
    port: u16,
    /// 글을 읽는 화면.
    front: u64 = front_tab,
    title: [2][64]u8 = undefined,
    title_len: [2]usize = .{ 0, 0 },
    dock: ?protocol.message.DevtoolsDock = null,
    docks: usize = 0,
    /// 붙은 채·분리한 채로 페이지 자리가 바뀐 수.
    moved: usize = 0,
    undocked: usize = 0,
    closed: [8]u64 = undefined,
    closed_len: usize = 0,
    refused: usize = 0,
    opened: [128]u8 = undefined,
    opened_len: usize = 0,
    opened_by: u64 = 0,
    counts: [256]usize = @splat(0),
    /// 분리한 화면의 틀(마지막)과 온 수.
    frame: u64 = 0,
    frames: usize = 0,
    raised: usize = 0,
    /// 마지막 우클릭 메뉴.
    menu: u32 = 0,
    menu_flags: protocol.message.ContextMenuFlags = .{},
    call: u32 = 0,

    pub fn take(self: *Seat, m: protocol.message.Message) void {
        self.counts[@backingInt(m)] += 1;
        switch (m) {
            .title_changed => |v| if (v.browser == page_tab or v.browser == other_tab) {
                const i: usize = if (v.browser == page_tab) 0 else 1;
                self.title_len[i] = @min(v.text.len, 64);
                @memcpy(self.title[i][0..self.title_len[i]], v.text[0..self.title_len[i]]);
            },
            .devtools_dock => |v| {
                if (self.dock) |old| if (old.docked == v.docked and v.page.width > 1 and !std.meta.eql(old.page, v.page)) {
                    self.moved += 1;
                };
                self.dock = v;
                self.docks += 1;
                if (!v.docked) self.undocked += 1;
            },
            .devtools_frame => |v| if (v.front == front_tab) {
                self.frame = v.browser;
                self.frames += 1;
            },
            .context_menu => |v| {
                self.menu = v.menu;
                self.menu_flags = v.flags;
            },
            .devtools_raise => |id| if (id == front_tab) {
                self.raised += 1;
            },
            .browser_closed => |id| if (self.closed_len < self.closed.len) {
                self.closed[self.closed_len] = id;
                self.closed_len += 1;
            },
            .failure => |v| if (v.code == .browser_create_failed) {
                self.refused += 1;
            },
            .open_tab => |v| {
                self.opened_by = v.browser;
                self.opened_len = @min(v.url.len, self.opened.len);
                @memcpy(self.opened[0..self.opened_len], v.url[0..self.opened_len]);
            },
            else => {},
        }
    }

    pub fn pump(self: *Seat, ms: i64) void {
        const deadline = os.nowMs() + ms;
        while (os.nowMs() < deadline) if (self.host.next(10) catch null) |m| self.take(m);
    }

    pub fn wasClosed(self: *const Seat, id: u64) bool {
        return std.mem.indexOfScalar(u64, self.closed[0..self.closed_len], id) != null;
    }

    pub fn untilClosed(self: *Seat, id: u64) bool {
        const deadline = os.nowMs() + wait_ms;
        while (os.nowMs() < deadline and !self.wasClosed(id)) self.pump(20);
        return self.wasClosed(id);
    }

    pub fn pageTitle(self: *const Seat, i: usize) []const u8 {
        return self.title[i][0..self.title_len[i]];
    }

    pub fn untilTitle(self: *Seat, i: usize, want: []const u8) bool {
        const deadline = os.nowMs() + wait_ms;
        while (os.nowMs() < deadline and !std.mem.startsWith(u8, self.pageTitle(i), want)) self.pump(20);
        return std.mem.startsWith(u8, self.pageTitle(i), want);
    }

    /// 그 브라우저의 CDP 호출 하나 — 결과 JSON(부른 쪽이 놓는다). 시한·실패면 null.
    pub fn cdp(self: *Seat, browser: u64, method: []const u8, params: []const u8, ms: i64) ?[]u8 {
        self.call += 1;
        const id = self.call;
        self.host.send(.{ .devtools_call = .{ .browser = browser, .call = id, .method = method, .params_size = @intCast(params.len) } }) catch return null;
        var off: usize = 0;
        while (off < params.len) {
            const n = @min(protocol.message.devtools_chunk_bytes, params.len - off);
            self.host.send(.{ .devtools_call_data = .{ .browser = browser, .call = id, .bytes = params[off..][0..n] } }) catch return null;
            off += n;
        }
        var out: std.ArrayList(u8) = .empty;
        const deadline = os.nowMs() + ms;
        while (os.nowMs() < deadline) {
            const m = (self.host.next(10) catch null) orelse continue;
            switch (m) {
                .devtools_result_data => |v| if (v.call == id) out.appendSlice(gpa, v.bytes) catch return null,
                .devtools_result => |v| if (v.call == id) {
                    if (v.status == .ok) return out.toOwnedSlice(gpa) catch null;
                    out.deinit(gpa);
                    return null;
                },
                else => self.take(m),
            }
        }
        out.deinit(gpa);
        return null;
    }

    /// 식의 값(글). 글이 아니거나 시한이면 null. `out` 에 담는다.
    pub fn eval(self: *Seat, browser: u64, expression: []const u8, out: []u8, ms: i64) ?[]const u8 {
        const params = std.fmt.allocPrint(gpa, "{{\"expression\":{f},\"returnByValue\":true}}", .{std.json.fmt(expression, .{})}) catch return null;
        defer gpa.free(params);
        const result = self.cdp(browser, "Runtime.evaluate", params, ms) orelse return null;
        defer gpa.free(result);
        const parsed = std.json.parseFromSlice(std.json.Value, gpa, result, .{}) catch return null;
        defer parsed.deinit();
        const r = parsed.value.object.get("result") orelse return null;
        const value = r.object.get("value") orelse return null;
        if (value != .string) return null;
        const n = @min(value.string.len, out.len);
        @memcpy(out[0..n], value.string[0..n]);
        return out[0..n];
    }

    /// 약속을 기다리는 식(사람의 동작으로 친다)의 값(글).
    pub fn run(self: *Seat, browser: u64, expression: []const u8, out: []u8, ms: i64) ?[]const u8 {
        const params = std.fmt.allocPrint(gpa, "{{\"expression\":{f},\"returnByValue\":true,\"awaitPromise\":true,\"userGesture\":true}}", .{std.json.fmt(expression, .{})}) catch return null;
        defer gpa.free(params);
        const result = self.cdp(browser, "Runtime.evaluate", params, ms) orelse return null;
        defer gpa.free(result);
        const parsed = std.json.parseFromSlice(std.json.Value, gpa, result, .{}) catch return null;
        defer parsed.deinit();
        const value = (parsed.value.object.get("result") orelse return null).object.get("value") orelse return null;
        if (value != .string) return null;
        const n = @min(value.string.len, out.len);
        @memcpy(out[0..n], value.string[0..n]);
        return out[0..n];
    }

    /// 화면의 글에 그 글이 보일 때까지.
    pub fn shows(self: *Seat, want: []const u8) bool {
        return self.showsWithin(want, wait_ms);
    }

    pub fn showsWithin(self: *Seat, want: []const u8, ms: i64) bool {
        var e: [1024]u8 = undefined;
        var out: [8]u8 = undefined;
        const expression = std.fmt.bufPrint(&e, "String({s}.includes({f}))", .{ text_js, std.json.fmt(want, .{}) }) catch return false;
        const deadline = os.nowMs() + ms;
        while (os.nowMs() < deadline) {
            if (self.eval(self.front, expression, &out, 2_000)) |v| if (std.mem.eql(u8, v, "true")) return true;
            self.pump(50);
        }
        return false;
    }

    pub fn at(self: *Seat, label: []const u8) ?protocol.message.Point {
        var e: [1024]u8 = undefined;
        var out: [32]u8 = undefined;
        const expression = std.fmt.bufPrint(&e, "{s}({f})", .{ find_js, std.json.fmt(label, .{}) }) catch return null;
        const text = self.eval(self.front, expression, &out, 3_000) orelse return null;
        const space = std.mem.indexOfScalar(u8, text, ' ') orelse return null;
        return .{ .x = std.fmt.parseInt(i32, text[0..space], 10) catch return null, .y = std.fmt.parseInt(i32, text[space + 1 ..], 10) catch return null };
    }

    pub fn press(self: *Seat, browser: u64, button: protocol.message.MouseButton, point: protocol.message.Point) !void {
        try self.host.send(.{ .mouse = .{ .browser = browser, .kind = .move, .point = point } });
        try self.host.send(.{ .mouse = .{ .browser = browser, .kind = .down, .button = button, .point = point, .click_count = 1 } });
        try self.host.send(.{ .mouse = .{ .browser = browser, .kind = .up, .button = button, .point = point, .click_count = 1 } });
    }

    /// 이름표로 찾아 누른다.
    pub fn pressLabel(self: *Seat, label: []const u8) !bool {
        const deadline = os.nowMs() + 5_000;
        while (os.nowMs() < deadline) {
            if (self.at(label)) |p| {
                try self.press(self.front, .left, p);
                return true;
            }
            self.pump(50);
        }
        return false;
    }

    pub fn typeText(self: *Seat, text: []const u8) !void {
        for (text) |ch| {
            const enter = ch == '\n';
            var k: protocol.message.Key = .{ .browser = front_tab, .kind = .raw_down, .native_key_code = if (enter) 36 else 0, .character = if (enter) 13 else ch, .unmodified_character = if (enter) 13 else ch };
            try self.host.send(.{ .key = k });
            k.kind = .char;
            try self.host.send(.{ .key = k });
            k.kind = .up;
            try self.host.send(.{ .key = k });
        }
    }

    pub fn key(self: *Seat, browser: u64, native: u8, ch: u16) !void {
        var k: protocol.message.Key = .{ .browser = browser, .kind = .raw_down, .native_key_code = native, .character = ch, .unmodified_character = ch };
        try self.host.send(.{ .key = k });
        k.kind = .up;
        try self.host.send(.{ .key = k });
    }

    /// 화면에 ⌘ 키.
    pub fn command(self: *Seat, native: u8, ch: u16) !void {
        var k: protocol.message.Key = .{ .browser = front_tab, .kind = .raw_down, .native_key_code = native, .character = ch, .unmodified_character = ch, .modifiers = .{ .command = true } };
        try self.host.send(.{ .key = k });
        k.kind = .up;
        try self.host.send(.{ .key = k });
        self.pump(300);
    }

    pub fn openFront(self: *Seat) !bool {
        self.dock = null;
        self.closed_len = 0;
        try self.host.send(.{ .devtools_open = .{ .browser = front_tab, .target = page_tab, .size = size } });
        return self.elements();
    }

    /// Elements 를 앞에 두고 문서가 보일 때까지 — 화면은 마지막에 보던 자리(멈춘 뒤면 Sources)로 뜬다.
    pub fn elements(self: *Seat) !bool {
        const deadline = os.nowMs() + wait_ms;
        while (os.nowMs() < deadline) {
            _ = try self.pressLabel("Elements");
            if (self.showsWithin("</body>", 1_500)) return true;
        }
        return false;
    }

    pub fn go(self: *Seat, kind: []const u8, want: []const u8) !bool {
        var u: [128]u8 = undefined;
        self.title_len[0] = 0;
        try self.host.send(.{ .navigate = .{ .browser = page_tab, .url = try self.url(&u, "127.0.0.1", kind) } });
        return self.untilTitle(0, want);
    }

    pub fn url(self: *const Seat, buf: []u8, name: []const u8, kind: []const u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "http://{s}:{d}/du?k={s}", .{ name, self.port, kind });
    }

    /// 위치 단추를 누르고 온 자리.
    pub fn dockTo(self: *Seat, label: []const u8) !?protocol.message.DevtoolsDock {
        if (!try self.pressLabel("Customize and control")) return null;
        self.pump(300);
        const before = self.docks;
        if (!try self.pressLabel(label)) return null;
        const deadline = os.nowMs() + 5_000;
        while (os.nowMs() < deadline and self.docks == before) self.pump(20);
        self.pump(400);
        return if (self.docks == before) null else self.dock;
    }

    /// 새로고침 한 번에 온 요청·본문 끝 수.
    pub fn reloadCounts(self: *Seat) ![2]usize {
        self.pump(1_200);
        const begin = self.counts[@backingInt(protocol.message.Tag.net_begin)];
        const body = self.counts[@backingInt(protocol.message.Tag.net_body_data)];
        try self.host.send(.{ .nav_action = .{ .browser = page_tab, .action = .reload } });
        self.pump(1_800);
        return .{ self.counts[@backingInt(protocol.message.Tag.net_begin)] - begin, self.counts[@backingInt(protocol.message.Tag.net_body_data)] - body };
    }
};

fn rectIs(d: ?protocol.message.DevtoolsDock, x: i32, w: u32, h: u32) bool {
    const v = d orelse return false;
    return v.docked and v.page.x == x and v.page.y == 0 and v.page.width == w and v.page.height == h;
}

fn dockText(d: ?protocol.message.DevtoolsDock, buf: []u8) []const u8 {
    const v = d orelse return "없음";
    return std.fmt.bufPrint(buf, "{s} {d},{d} {d}×{d}", .{ if (v.docked) "붙음" else "분리", v.page.x, v.page.y, v.page.width, v.page.height }) catch "";
}

pub fn run(report: Report, host_path: [:0]const u8, profile_dir: []const u8, port: u16) !void {
    var detail: [700]u8 = undefined;
    var u: [128]u8 = undefined;
    var t: [512]u8 = undefined;
    var arg_buf: [1100]u8 = undefined;
    var log_buf: [1100]u8 = undefined;
    const log_path = try std.fmt.bufPrintSentinel(&log_buf, "{s}.log", .{profile_dir}, 0);
    defer pasteboard.dispose(board);
    var host = try Host.spawnWith(host_path, try std.fmt.bufPrintSentinel(&arg_buf, "--profile-dir={s}", .{profile_dir}, 0), log_path, &.{"MARU_WEB_TEST_PASTEBOARD=" ++ board});
    var stopped = false;
    defer if (!stopped) {
        host.send(.shutdown) catch {};
        _ = host.wait(wait_ms);
    };
    try browsers_check.handshake(&host);
    var s: Seat = .{ .host = &host, .port = port };
    try host.send(.{ .create_browser = .{ .browser = page_tab, .size = size, .hidden = false, .url = try s.url(&u, "127.0.0.1", "main") } });
    try host.send(.{ .create_browser = .{ .browser = other_tab, .size = size, .hidden = false, .url = try s.url(&u, "127.0.0.1", "second") } });
    if (!s.untilTitle(0, "du main") or !s.untilTitle(1, "du second")) return error.PageNotReady;

    const started = os.nowMs();
    const opened = try s.openFront();
    const took = os.nowMs() - started;
    const console = try s.pressLabel("Console") and s.shows("frompage") and s.shows("fromframe") and s.shows("fromworker");
    var d1: [64]u8 = undefined;
    report(opened and console and rectIs(s.dock, 0, 545, 700), "dui-open", std.fmt.bufPrint(&detail, "문서 {} · 페이지·iframe·worker 콘솔 {} · 자리 {s} · {d} ms", .{ opened, console, dockText(s.dock, &d1), took }) catch "");
    if (!opened) return error.DevtoolsNotReady;

    // 사람의 키 — 콘솔에 친다.
    try host.send(.{ .set_focus = .{ .browser = front_tab, .value = true } });
    s.pump(200);
    try s.typeText("6*7+'typed'\n");
    const typed = s.shows("42typed");
    report(typed, "dui-typed", "콘솔에 친 6*7+'typed'");

    const bottom = try s.dockTo("Dock to bottom");
    const left = try s.dockTo("Dock to left");
    const right = try s.dockTo("Dock to right");
    s.undocked = 0;
    _ = try s.dockTo("Undock");
    const undocked = s.undocked;
    const back_right = try s.dockTo("Dock to right");
    var d2: [64]u8 = undefined;
    var d3: [64]u8 = undefined;
    var d4: [64]u8 = undefined;
    report(rectIs(bottom, 0, 1100, 400) and rectIs(left, 555, 545, 700) and rectIs(right, 0, 545, 700) and undocked > 0 and rectIs(back_right, 0, 545, 700), "dui-dock", std.fmt.bufPrint(&detail, "아래 {s} · 왼쪽 {s} · 오른쪽 {s} · 분리 알림 {d}, 다시 오른쪽 {s}", .{ dockText(bottom, &d1), dockText(left, &d2), dockText(right, &d3), undocked, dockText(back_right, &d4) }) catch "");

    try host.send(.{ .resize = .{ .browser = front_tab, .size = .{ .width = 900, .height = 600, .scale = 1 } } });
    s.pump(700);
    const smaller = s.dock;
    try host.send(.{ .resize = .{ .browser = front_tab, .size = size } });
    s.pump(700);
    report(rectIs(smaller, 0, 345, 600) and rectIs(s.dock, 0, 545, 700), "dui-resize", std.fmt.bufPrint(&detail, "900×600 {s} · 1100×700 {s}", .{ dockText(smaller, &d1), dockText(s.dock, &d2) }) catch "");

    const device_on = try s.pressLabel("Toggle device toolbar");
    s.pump(1_200);
    const phone = s.dock;
    if (phone) |p| try host.send(.{ .resize = .{ .browser = page_tab, .size = .{ .width = p.page.width, .height = p.page.height, .scale = 1 } } });
    s.pump(400);
    const phone_width = std.fmt.parseInt(u32, s.eval(page_tab, "String(innerWidth)", &t, 3_000) orelse "0", 10) catch 0;
    const device_off = try s.pressLabel("Toggle device toolbar");
    s.pump(1_000);
    try host.send(.{ .resize = .{ .browser = page_tab, .size = size } });
    s.pump(400);
    const plain_width = std.fmt.parseInt(u32, s.eval(page_tab, "String(innerWidth)", &t, 3_000) orelse "0", 10) catch 0;
    report(device_on and device_off and phone != null and phone.?.page.y > 0 and phone.?.page.width < 545 and phone_width > 200 and phone_width != plain_width and plain_width == size.width and rectIs(s.dock, 0, 545, 700), "dui-device", std.fmt.bufPrint(&detail, "자리 {s} · 페이지 폭 {d}, 끄면 {d}·{s}", .{ dockText(phone, &d1), phone_width, plain_width, dockText(s.dock, &d2) }) catch "");

    // 큰 답 — 화면이 받은 조각의 합과 첫 조각이 알린 크기.
    _ = s.eval(front_tab, "(function(){var A=InspectorFrontendAPI,f=A.dispatchMessageChunk;window.__c=[0,0,0];A.dispatchMessageChunk=function(m,n){if(n)window.__c=[0,Number(n),0];window.__c[0]+=m.length;window.__c[2]++;return f.call(A,m,n)};" ++
        "InspectorFrontendHost.sendMessageToBackend(JSON.stringify({id:99999990,method:'Runtime.evaluate',params:{expression:\"'한'.repeat(3)+'x'.repeat(2e7)+'글'\",returnByValue:true}}));return ''})()", &t, 3_000);
    s.pump(2_500);
    const large = s.eval(front_tab, "window.__c.join(' ')", &t, 5_000) orelse "";
    var large_it = std.mem.splitScalar(u8, large, ' ');
    const got = std.fmt.parseInt(u64, large_it.next() orelse "", 10) catch 0;
    const told = std.fmt.parseInt(u64, large_it.next() orelse "", 10) catch 1;
    const pieces = std.fmt.parseInt(u64, large_it.next() orelse "", 10) catch 0;
    report(got == told and got > 20_000_000 and pieces == 2 and try s.elements(), "dui-large", large);

    // 두 탭 — 다른 탭에도 연다.
    try host.send(.{ .devtools_open = .{ .browser = other_front, .target = other_tab, .size = size } });
    s.front = other_front;
    const second = try s.elements() and s.shows("SecondPage") and !s.showsWithin("HelloDevTools", 400);
    s.front = front_tab;
    const first = s.shows("HelloDevTools") and !s.showsWithin("SecondPage", 400);
    try host.send(.{ .destroy_browser = other_front });
    const other_closed = s.untilClosed(other_front);
    report(second and first and other_closed, "dui-two", std.fmt.bufPrint(&detail, "둘째 {} · 첫째 {} · 둘째만 닫힘 {}", .{ second, first, other_closed }) catch "");

    try host.send(.{ .devtools_inspect = .{ .browser = page_tab, .point = .{ .x = 60, .y = 120 } } });
    const inspected = s.shows("h1#hello.big");
    report(inspected, "dui-inspect", "60,120 의 제목");

    // 우클릭 메뉴 — 고른 요소의 줄에서. 화면이 그린다(maru 에 메뉴를 청하지 않는다).
    const menus = s.counts[@backingInt(protocol.message.Tag.context_menu)];
    const row = s.eval(front_tab, "(function(){function f(n){for(var c of n.childNodes){if(c.nodeType!==1)continue;if(c.classList.contains('selected')&&c.tagName==='LI'){var r=c.getBoundingClientRect();return Math.round(r.x+60)+' '+Math.round(r.y+6)}var x=f(c)||(c.shadowRoot&&f(c.shadowRoot));if(x)return x}return ''}return f(document.body)})()", &t, 3_000) orelse "";
    var menu = false;
    var copied = false;
    if (std.mem.indexOfScalar(u8, row, ' ')) |space| {
        try s.press(front_tab, .right, .{ .x = try std.fmt.parseInt(i32, row[0..space], 10), .y = try std.fmt.parseInt(i32, row[space + 1 ..], 10) });
        menu = s.showsWithin("Duplicateelement", 5_000) and s.counts[@backingInt(protocol.message.Tag.context_menu)] == menus;
        try s.key(front_tab, 53, 27);
        s.pump(200);
    }
    report(menu, "dui-menu", row);
    // 화면이 글을 복사하는 길(`DevToolsHost.copyText` — 「선택자 복사」·「cURL 로 복사」가 쓴다).
    _ = s.eval(front_tab, "(DevToolsHost.copyText('복사한 글'),'')", &t, 3_000);
    s.pump(400);
    const clip = pasteboard.readText(board, "public.utf8-plain-text", &t) orelse "";
    copied = std.mem.eql(u8, clip, "복사한 글");
    report(copied, "dui-copy", clip);

    // 요소 고르기 — 화면의 단추를 누르고 페이지를 누른다. 누름은 페이지에 가지 않는다(단추 위면 멈췄을 것이다).
    const pick_on = try s.pressLabel("Select an element");
    s.pump(400);
    try s.press(page_tab, .left, .{ .x = 60, .y = 30 });
    const picked = s.showsWithin("button#b", 5_000);
    report(pick_on and picked and std.mem.eql(u8, s.pageTitle(0), "du main"), "dui-pick", s.pageTitle(0));

    // 멈춤 — 다른 탭은 산다. F8 로 잇는다.
    s.pump(300);
    try s.press(page_tab, .left, .{ .x = 60, .y = 30 });
    const paused = s.shows("Debuggerpaused");
    const alive = s.eval(other_tab, "document.title", &t, 3_000) != null;
    const held = std.mem.eql(u8, s.pageTitle(0), "du main");
    try s.key(front_tab, 100, 0xF70B);
    const resumed = s.untilTitle(0, "resumed 1");
    report(paused and alive and held and resumed, "dui-pause", std.fmt.bufPrint(&detail, "멈춤 {} · 다른 탭 {} · 멈춘 동안 제목 그대로 {} · F8 뒤 {s}", .{ paused, alive, held, s.pageTitle(0) }) catch "");

    // 멈춘 채 화면을 닫는다.
    _ = s.eval(front_tab, "(InspectorFrontendHost.sendMessageToBackend(JSON.stringify({id:99999998,method:'Emulation.setUserAgentOverride',params:{userAgent:'DUI-UA'}})),'')", &t, 3_000);
    s.pump(300);
    var ua_buf: [256]u8 = undefined;
    const ua_on = std.mem.eql(u8, s.eval(page_tab, "navigator.userAgent", &ua_buf, 3_000) orelse "", "DUI-UA");
    try s.press(page_tab, .left, .{ .x = 60, .y = 30 });
    const paused_again = s.shows("Debuggerpaused");
    try host.send(.{ .destroy_browser = front_tab });
    const went_on = s.untilTitle(0, "resumed 2");
    const front_closed = s.untilClosed(front_tab);
    const ua_back = std.mem.startsWith(u8, s.eval(page_tab, "navigator.userAgent", &ua_buf, 3_000) orelse "", "Mozilla/5.0");
    try s.press(page_tab, .left, .{ .x = 60, .y = 30 });
    const free = s.untilTitle(0, "resumed 3");
    report(ua_on and paused_again and went_on and front_closed and ua_back and free, "dui-detach", std.fmt.bufPrint(&detail, "바꾼 UA {} · 멈춤 {} · 닫자 이어짐 {} · UA 돌아옴 {} · 다시 눌러도 안 멈춤 {}", .{ ua_on, paused_again, went_on, ua_back, free }) catch "");

    // 이동·죽음.
    _ = try s.openFront();
    try host.send(.{ .navigate = .{ .browser = page_tab, .url = try s.url(&u, "localhost", "second") } });
    const cross = s.shows("SecondPage");
    os.intended_crash_host = host.pid; // 어느 렌더러가 그 페이지의 것인지 밖에서 알 수 없어 `Page.crash` 로 죽인다 — 크래시 보고 하나가 남는다
    if (s.cdp(page_tab, "Page.crash", "{}", 2_000)) |r| gpa.free(r);
    const lost = s.showsWithin("disconnected", 8_000);
    const back = try s.go("main", "du main") and s.shows("HelloDevTools");
    report(cross and lost and back, "dui-nav", std.fmt.bufPrint(&detail, "다른 사이트 {} · 죽음을 알림 {} · 다시 열면 이어짐 {}", .{ cross, lost, back }) catch "");

    if (s.cdp(front_tab, "Page.reload", "{}", 3_000)) |r| gpa.free(r);
    s.pump(500);
    const again = try s.elements() and s.shows("HelloDevTools");
    report(again, "dui-reload", "화면을 다시 불렀다");

    // 막을 것 — 화면의 이동, 다른 브라우저의 devtools 문서, 두 번째 화면.
    try host.send(.{ .navigate = .{ .browser = front_tab, .url = try s.url(&u, "127.0.0.1", "second") } });
    s.pump(700);
    const stayed = std.mem.startsWith(u8, s.eval(front_tab, "location.href", &t, 3_000) orelse "", "devtools://devtools/bundled/");
    const refused = s.refused;
    try host.send(.{ .devtools_open = .{ .browser = 71, .target = page_tab, .size = size } });
    try host.send(.{ .devtools_open = .{ .browser = 72, .target = front_tab, .size = size } });
    s.pump(400);
    const twice = s.refused - refused;
    const docks = s.docks;
    try host.send(.{ .navigate = .{ .browser = other_tab, .url = "devtools://devtools/bundled/devtools_app.html?can_dock=true" } });
    s.pump(2_500);
    const other_href = s.eval(other_tab, "location.protocol+(document.body?document.body.innerText.length:0)", &ua_buf, 3_000) orelse "";
    const silent = s.docks == docks;
    report(stayed and twice == 2 and silent, "dui-guard", std.fmt.bufPrint(&detail, "이동 막힘 {} · 둘째·화면의 화면 거절 {d}/2 · 남의 devtools 문서({s})의 말 버림 {}", .{ stayed, twice, other_href, silent }) catch "");

    // 새 탭 — 사람이 화면을 누른 뒤에만.
    _ = s.eval(front_tab, "(DevToolsHost.sendMessageToEmbedder(JSON.stringify({id:0,method:'openInNewTab',params:['file:///etc/passwd']})),'')", &t, 3_000);
    if (s.at("Elements")) |p| try s.press(front_tab, .left, p);
    s.pump(200);
    _ = s.eval(front_tab, "(DevToolsHost.sendMessageToEmbedder(JSON.stringify({id:0,method:'openInNewTab',params:['https://a.example/x']})),'')", &t, 3_000);
    s.pump(400);
    report(s.opened_by == front_tab and std.mem.eql(u8, s.opened[0..s.opened_len], "https://a.example/x"), "dui-open-tab", s.opened[0..s.opened_len]);

    // 화면의 ✕.
    s.closed_len = 0;
    const cross_mark = try s.pressLabel("Close");
    const only_front = s.untilClosed(front_tab) and !s.wasClosed(page_tab);
    const page_alive = s.eval(page_tab, "document.title", &t, 3_000) != null;

    // 네트워크 기록과 함께.
    try host.send(.{ .net_watch = .{ .browser = page_tab, .on = true, .full = true, .any_host = true } });
    try host.send(.{ .net_record = .{ .browser = page_tab, .on = true, .session = 7 } });
    const plain = try s.reloadCounts();
    _ = try s.openFront();
    const beside = try s.reloadCounts();
    report(plain[0] > 0 and plain[1] > 0 and std.meta.eql(plain, beside), "dui-record", std.fmt.bufPrint(&detail, "화면 없이 요청 {d}·본문 {d}, 화면과 함께 {d}·{d}", .{ plain[0], plain[1], beside[0], beside[1] }) catch "");
    try host.send(.{ .net_record = .{ .browser = page_tab, .on = false } });
    try host.send(.{ .net_watch = .{ .browser = page_tab, .on = false } });

    // 멈춘 채 대상 탭을 닫는다.
    try s.press(page_tab, .left, .{ .x = 60, .y = 30 });
    const paused_last = s.shows("Debuggerpaused");
    const native = windows.ownedBy(host.pid);
    s.closed_len = 0;
    try host.send(.{ .destroy_browser = page_tab });
    const both = s.untilClosed(page_tab) and s.untilClosed(front_tab);
    report(cross_mark and only_front and page_alive and paused_last and both, "dui-close", std.fmt.bufPrint(&detail, "✕ {}·화면만 {}·페이지 산다 {} · 멈춘 대상 탭을 닫자 둘 다 {}", .{ cross_mark, only_front, page_alive, both }) catch "");

    // 붙은 채로 끝낸다.
    s.title_len[0] = 0;
    try host.send(.{ .create_browser = .{ .browser = page_tab, .size = size, .hidden = false, .url = try s.url(&u, "127.0.0.1", "main") } });
    const last = s.untilTitle(0, "du main") and try s.openFront();
    try host.send(.shutdown);
    stopped = true;
    const code = host.wait(wait_ms);
    const log = @import("print_check.zig").readAll(log_path) orelse "";
    const reentrant = std.mem.count(u8, log, "eentran") + std.mem.count(u8, log, "eentered");
    report(native == 0 and last and code != null and code.? == 0 and reentrant == 0, "dui-quiet", std.fmt.bufPrint(&detail, "창 {d} · 붙은 채 {} 종료 {?d} · 재진입 {d}", .{ native, last, code, reentrant }) catch "");
}

/// 틀이 하나 더 올 때까지.
fn untilFrame(s: *Seat, before: usize) bool {
    const deadline = os.nowMs() + 5_000;
    while (os.nowMs() < deadline and s.frames == before) s.pump(20);
    return s.frames > before;
}

fn loose(d: ?protocol.message.DevtoolsDock, w: u32, h: u32) bool {
    const v = d orelse return false;
    return !v.docked and v.page.x == 0 and v.page.y == 0 and v.page.width == w and v.page.height == h;
}

fn sized(s: *Seat, browser: u64, width: u32, height: u32) !void {
    try s.host.send(.{ .resize = .{ .browser = browser, .size = .{ .width = width, .height = height, .scale = 1 } } });
}

fn innerSize(s: *Seat, browser: u64, out: []u8) []const u8 {
    return s.eval(browser, "innerWidth+'x'+innerHeight", out, 3_000) orelse "";
}

/// 분리한 DevTools — maru 처럼 틀을 탭 크기로, 화면을 제 창 크기로 맞춘다.
pub fn runWindow(report: Report, host_path: [:0]const u8, profile_dir: []const u8, port: u16) !void {
    var detail: [700]u8 = undefined;
    var u: [128]u8 = undefined;
    var t: [256]u8 = undefined;
    var t2: [256]u8 = undefined;
    var d1: [64]u8 = undefined;
    var d2: [64]u8 = undefined;
    var arg_buf: [1100]u8 = undefined;
    var log_buf: [1100]u8 = undefined;
    const log_path = try std.fmt.bufPrintSentinel(&log_buf, "{s}.log", .{profile_dir}, 0);
    const own_board = board ++ ".window";
    defer pasteboard.dispose(own_board);
    var host = try Host.spawnWith(host_path, try std.fmt.bufPrintSentinel(&arg_buf, "--profile-dir={s}", .{profile_dir}, 0), log_path, &.{"MARU_WEB_TEST_PASTEBOARD=" ++ own_board});
    var stopped = false;
    defer if (!stopped) {
        host.send(.shutdown) catch {};
        _ = host.wait(wait_ms);
    };
    try browsers_check.handshake(&host);
    var s: Seat = .{ .host = &host, .port = port };
    for ([_]u64{ 81, 82, 83, 84 }) |id| try host.send(.{ .popup_reserve = .{ .browser = id } });
    try host.send(.{ .create_browser = .{ .browser = page_tab, .size = size, .hidden = false, .url = try s.url(&u, "127.0.0.1", "main") } });
    try host.send(.{ .create_browser = .{ .browser = other_tab, .size = size, .hidden = false, .url = try s.url(&u, "127.0.0.1", "second") } });
    if (!s.untilTitle(0, "du main") or !s.untilTitle(1, "du second")) return error.PageNotReady;
    if (!try s.openFront()) return error.DevtoolsNotReady;

    // 분리.
    _ = try s.dockTo("Undock");
    const framed = s.frames == 1 and s.frame == 81;
    if (!framed) report(false, "duw-undock", "틀이 오지 않았다");
    if (!framed) return error.NoFrame;
    try sized(&s, front_tab, 900, 600);
    try sized(&s, s.frame, size.width, size.height);
    s.pump(700);
    const whole = loose(s.dock, size.width, size.height);
    const own_size = std.mem.eql(u8, innerSize(&s, front_tab, &t), "900x600");
    const live = try s.elements() and s.shows("HelloDevTools");
    for ([_]u64{ page_tab, s.frame }) |id| try host.send(.{ .set_hidden = .{ .browser = id, .value = true } });
    try host.send(.{ .set_focus = .{ .browser = front_tab, .value = true } });
    _ = try s.pressLabel("Console");
    s.pump(300);
    try s.typeText("6*7+'hidden'\n");
    const hidden = s.shows("42hidden");
    for ([_]u64{ page_tab, s.frame }) |id| try host.send(.{ .set_hidden = .{ .browser = id, .value = false } });
    report(whole and own_size and live and hidden, "duw-undock", std.fmt.bufPrint(&detail, "페이지 자리 {s} · 화면 900×600 {} · 문서 {} · 숨은 동안 콘솔 {}", .{ dockText(s.dock, &d1), own_size, live, hidden }) catch "");

    // 휴대폰 화면 — 도구는 틀에 있다.
    const on = try s.pressLabel("Toggle device toolbar");
    s.pump(1_200);
    const phone = s.dock;
    if (phone) |p| try sized(&s, page_tab, p.page.width, p.page.height);
    s.pump(400);
    const phone_width = std.fmt.parseInt(u32, s.eval(page_tab, "String(innerWidth)", &t, 3_000) orelse "0", 10) catch 0;
    const menus = s.counts[@backingInt(protocol.message.Tag.context_menu)];
    try s.press(s.frame, .left, .{ .x = 316, .y = 13 });
    const front_was = s.front;
    s.front = s.frame;
    const list = s.showsWithin("iPhone", 3_000) and s.counts[@backingInt(protocol.message.Tag.context_menu)] == menus;
    s.front = front_was;
    try s.key(s.frame, 53, 27);
    s.pump(300);
    if (phone) |p| {
        const x = p.page.x + @as(i32, @intCast(p.page.width)) + 9;
        const held: protocol.message.Modifiers = .{ .left_button = true };
        try host.send(.{ .mouse = .{ .browser = s.frame, .kind = .move, .point = .{ .x = x, .y = 373 } } });
        try host.send(.{ .mouse = .{ .browser = s.frame, .kind = .down, .point = .{ .x = x, .y = 373 }, .click_count = 1 } });
        for ([_]i32{ 20, 40, 60 }) |dx| {
            try host.send(.{ .mouse = .{ .browser = s.frame, .kind = .move, .point = .{ .x = x + dx, .y = 373 }, .modifiers = held } });
            s.pump(60);
        }
        try host.send(.{ .mouse = .{ .browser = s.frame, .kind = .up, .point = .{ .x = x + 60, .y = 373 }, .click_count = 1 } });
    }
    s.pump(500);
    const dragged = s.dock;
    const off = try s.pressLabel("Toggle device toolbar");
    s.pump(900);
    try sized(&s, page_tab, size.width, size.height);
    s.pump(400);
    const plain = std.mem.eql(u8, innerSize(&s, page_tab, &t), "1100x700");
    report(on and off and phone != null and !phone.?.docked and phone.?.page.y > 0 and phone.?.page.width < size.width and phone_width > 200 and phone_width != size.width and list and
        dragged.?.page.width > phone.?.page.width and plain and loose(s.dock, size.width, size.height), "duw-phone", std.fmt.bufPrint(&detail, "틀 안 {s} · 페이지 폭 {d} · 기기 목록 {} · 끌면 {s} · 끄면 {}", .{ dockText(phone, &d1), phone_width, list, dockText(dragged, &d2), plain }) catch "");

    // 앞으로 나오기.
    s.raised = 0;
    try host.send(.{ .devtools_inspect = .{ .browser = page_tab, .point = .{ .x = 60, .y = 120 } } });
    const inspected = s.shows("h1#hello.big");
    s.pump(200);
    const by_inspect = s.raised;
    try s.press(page_tab, .left, .{ .x = 60, .y = 30 });
    const paused = s.shows("Debuggerpaused");
    s.pump(200);
    const by_pause = s.raised - by_inspect;
    try s.key(front_tab, 100, 0xF70B);
    const resumed = s.untilTitle(0, "resumed 1");
    report(inspected and by_inspect > 0 and paused and by_pause > 0 and resumed, "duw-raise", std.fmt.bufPrint(&detail, "검사 {d} 번 · 멈춤 {d} 번 · F8 로 이음 {}", .{ by_inspect, by_pause, resumed }) catch "");

    // 다시 붙이고 또 분리한다.
    try sized(&s, front_tab, size.width, size.height);
    const right = try s.dockTo("Dock to right");
    const frames = s.frames;
    const again = try s.dockTo("Undock");
    s.pump(400);
    const reused = s.frames == frames and !s.wasClosed(s.frame);
    report(rectIs(right, 0, 545, 700) and again != null and reused and loose(s.dock, size.width, size.height), "duw-redock", std.fmt.bufPrint(&detail, "붙임 {s} · 또 분리 {s} · 같은 틀 {}", .{ dockText(right, &d1), dockText(s.dock, &d2), reused }) catch "");

    // 화면을 다시 부른다.
    const old = s.frame;
    if (s.cdp(front_tab, "Page.reload", "{}", 3_000)) |r| gpa.free(r);
    const fresh = untilFrame(&s, frames);
    const old_closed = s.untilClosed(old);
    try sized(&s, s.frame, size.width, size.height);
    const reloaded = try s.elements() and s.shows("HelloDevTools");
    report(fresh and s.frame != old and old_closed and !s.wasClosed(s.frame) and reloaded, "duw-reload", std.fmt.bufPrint(&detail, "틀 {d} → {d} · 옛 틀 닫힘 {} · 문서 {}", .{ old, s.frame, old_closed, reloaded }) catch "");

    // 막을 것.
    const count = s.frames;
    const tabs = s.counts[@backingInt(protocol.message.Tag.popup_created)] + s.counts[@backingInt(protocol.message.Tag.open_tab)];
    try host.send(.{ .navigate = .{ .browser = s.frame, .url = try s.url(&u, "127.0.0.1", "second") } });
    _ = s.eval(s.frame, "(window.open('devtools://devtools/bundled/device_mode_emulation_frame.html'),window.open('about:blank'),'')", &t, 3_000);
    _ = s.eval(front_tab, "(window.open('devtools://devtools/bundled/inspector.html'),window.open('about:blank'),window.open('http://127.0.0.1/'),'')", &t, 3_000);
    try host.send(.{ .navigate = .{ .browser = other_tab, .url = "devtools://devtools/bundled/devtools_app.html?can_dock=true" } });
    s.pump(2_500);
    const href = s.eval(s.frame, "location.href", &t, 3_000) orelse "";
    const stayed = std.mem.startsWith(u8, href, "devtools://devtools/bundled/device_mode_emulation_frame.html");
    const none = s.frames == count and s.counts[@backingInt(protocol.message.Tag.popup_created)] + s.counts[@backingInt(protocol.message.Tag.open_tab)] == tabs;
    report(stayed and none, "duw-guard", std.fmt.bufPrint(&detail, "틀의 주소 그대로 {} · 새 창·새 탭 없음 {}", .{ stayed, none }) catch "");

    // 확대 — 분리한 화면과 틀은 커지고 페이지는 그대로다. 배율은 다시 열어도 남는다(아래에서 되돌린다).
    try sized(&s, front_tab, 900, 600);
    try host.send(.{ .set_focus = .{ .browser = front_tab, .value = true } });
    _ = try s.pressLabel("Console");
    s.pump(300);
    s.moved = 0;
    try s.command(24, '=');
    try s.command(24, '=');
    s.pump(700);
    const larger = std.mem.eql(u8, s.eval(front_tab, zoom_js, &t, 3_000) orelse "", "125 720");
    const frame_larger = std.mem.eql(u8, s.eval(s.frame, zoom_js, &t2, 3_000) orelse "", "125 880");
    const page_same = std.mem.eql(u8, s.eval(page_tab, zoom_js, &d2, 3_000) orelse "", "100 1100") and loose(s.dock, size.width, size.height);
    try s.command(27, '-');
    s.pump(700);
    const smaller = std.mem.eql(u8, s.eval(front_tab, zoom_js, &d1, 3_000) orelse "", "110 818");
    report(larger and frame_larger and page_same and smaller and s.moved == 0, "duw-zoom", std.fmt.bufPrint(&detail, "⌘= 두 번 {} · 틀도 {} · 페이지 그대로 {} · ⌘- {} · 그동안 자리가 흔들린 수 {d}", .{ larger, frame_larger, page_same, smaller, s.moved }) catch "");

    // 닫고 다시 연다 — 고른 위치는 프로필에 남는다.
    s.closed_len = 0;
    const last = s.frame;
    try host.send(.{ .destroy_browser = front_tab });
    const both = s.untilClosed(front_tab) and s.untilClosed(last);
    for ([_]u64{ 85, 86 }) |id| try host.send(.{ .popup_reserve = .{ .browser = id } });
    s.undocked = 0;
    const seen = s.frames;
    const reopened = try s.openFront();
    const remembered = untilFrame(&s, seen) and s.undocked > 0;
    try sized(&s, s.frame, size.width, size.height);
    s.pump(400);
    report(both and reopened and remembered and loose(s.dock, size.width, size.height), "duw-remember", std.fmt.bufPrint(&detail, "틀도 닫힘 {} · 다시 열자 분리한 채 {} {s}", .{ both, remembered, dockText(s.dock, &d1) }) catch "");

    // 배율은 남았고 ⌘0 으로 되돌아온다.
    const kept = s.eval(front_tab, "String(Math.round(devicePixelRatio*100))", &t, 3_000) orelse "";
    const kept_ok = std.mem.eql(u8, kept, "110");
    try host.send(.{ .set_focus = .{ .browser = front_tab, .value = true } });
    _ = try s.pressLabel("Console");
    s.pump(300);
    try s.command(29, '0');
    s.pump(700);
    const reset = std.mem.eql(u8, s.eval(front_tab, "String(Math.round(devicePixelRatio*100))", &t2, 3_000) orelse "", "100");
    report(kept_ok and reset and loose(s.dock, size.width, size.height), "duw-zoom-kept", std.fmt.bufPrint(&detail, "다시 열어도 110 {} · ⌘0 {} · 자리 {s}", .{ kept_ok, reset, dockText(s.dock, &d1) }) catch "");

    // 휴대폰 화면을 켜고 멈춘 채 대상 탭을 닫는다.
    _ = try s.pressLabel("Toggle device toolbar");
    s.pump(800);
    _ = s.eval(front_tab, "(InspectorFrontendHost.sendMessageToBackend(JSON.stringify({id:99999991,method:'Runtime.evaluate',params:{expression:'setTimeout(function(){debugger},0)'}})),'')", &t2, 3_000);
    const stuck = s.shows("Debuggerpaused");
    const native = windows.ownedBy(host.pid);
    s.closed_len = 0;
    try host.send(.{ .destroy_browser = page_tab });
    const all = s.untilClosed(page_tab) and s.untilClosed(front_tab) and s.untilClosed(s.frame);
    try host.send(.shutdown);
    stopped = true;
    const code = host.wait(wait_ms);
    const log = @import("print_check.zig").readAll(log_path) orelse "";
    const reentrant = std.mem.count(u8, log, "eentran") + std.mem.count(u8, log, "eentered");
    report(stuck and all and native == 0 and code != null and code.? == 0 and reentrant == 0, "duw-close", std.fmt.bufPrint(&detail, "멈춤 {} · 화면·틀 닫힘 {} · 창 {d} · 종료 {?d} · 재진입 {d}", .{ stuck, all, native, code, reentrant }) catch "");
}
