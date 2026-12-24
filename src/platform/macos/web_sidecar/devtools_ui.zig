//! Chromium DevTools(사용자 결정 2026-12-23) — 페이지와 같은 탭 안에 붙는다. CEF 는 창 없는 DevTools 를 거절하므로(`show_dev_tools` 는 네이티브 창을
//! 연다 — 실측 CEF 154) DevTools **화면**을 보통 창 없는 브라우저로 만들고, 화면이 자기를 띄운 쪽에 하는 말을 렌더러에서 가로채(`devtools_page.zig`)
//! 대상 탭의 CDP 자식 세션에 잇는다(`devtools_link.zig`). 원격 디버깅 포트는 열지 않는다(W9 결정).
//!
//! - **누가 다리를 쓰나**: maru 가 `devtools_open` 으로 만든 브라우저의 주 프레임만. 다른 탭이 `devtools://` 문서를 열어도(웹페이지는 갈 수 없다 — 실측)
//!   그 말은 버린다. 화면의 탭은 `devtools://devtools/bundled/` 밖으로 가지 못하고 팝업을 열지 못한다.
//! - **자리**: 화면은 탭 전체를 덮고, 페이지가 들어갈 사각형을 알려 준다(`devtools_dock`) — 위치 단추·경계 끌기·휴대폰 화면이 모두 화면 안의 일이다.
//! - **별도 창**: 분리한 화면은 maru 가 제 창에 그린다. 화면이 연 틀(`page.frame_url`)은 이어 받아(`new_tab.zig`) 페이지 탭 밑에 깔게 한다 — 막으면 분리한 채
//!   휴대폰 화면이 되지 않는다(실측). 틀은 스스로 닫히지 않는다 — 화면이 닫히거나 다시 불리면 여기서 닫는다.
//! - **닫기**: 세션을 **먼저 뗀다** — 떼지 않으면 `debugger` 로 멈춘 페이지가 계속 멈춰 있고 바꾼 흉내가 남는다(실측). 대상 탭이 닫히면 화면도 닫는다.
//! - 관찰자 콜백 안에서는 보내지 않는다(CEF 의 재진입 검사 — `devtools.zig` 와 같다): 다음 단계는 UI task 가 보낸다.

const std = @import("std");
const protocol = @import("web_sidecar_protocol");
const message = protocol.message;
const c = @import("cef.zig").c;
const object = @import("object.zig");
const library = @import("library.zig");
const browsers = @import("browsers.zig");
const registry_mod = @import("registry.zig");
const pasteboard = @import("pasteboard.zig");
const page = @import("devtools_page.zig");
const link_mod = @import("devtools_link.zig");

const allocator = std.heap.c_allocator;
const BrowserId = message.BrowserId;

const Slot = struct {
    front: BrowserId,
    front_cef: c_int,
    target: BrowserId,
    target_cef: c_int,
    reg: [*c]c.cef_registration_t,
    link: link_mod.Link = .{},
    /// 분리한 화면이 연 틀(없으면 0).
    frame: BrowserId = 0,
    /// 세션이 설 때까지 화면이 보낸 것.
    queue: std.ArrayList([]u8) = .empty,
    /// 화면이 준비되면 고를 자리(우클릭 「검사」).
    inspect: ?message.Point = null,
    /// 화면이 다 떴다(`readyForTest`) — 그 전의 고르기는 화면이 듣지 못한다.
    front_ready: bool = false,
};

/// 열 수 있는 DevTools 수 — 탭마다 하나, sidecar 의 브라우저 상한 안.
var slots: [registry_mod.capacity / 2]?Slot = @splat(null);
var next_id: i64 = link_mod.id_base;
var observer: c.cef_dev_tools_message_observer_t = undefined;
var task: c.cef_task_t = undefined;
var ready = false;
var task_posted = false;

fn init() void {
    if (ready) return;
    ready = true;
    observer = object.zeroed(c.cef_dev_tools_message_observer_t);
    object.staticRefCounted(&observer.base);
    observer.on_dev_tools_message = &onRaw;
    task = object.zeroed(c.cef_task_t);
    object.staticRefCounted(&task.base);
    task.execute = &runTask;
}

/// 화면의 번호 또는 대상 탭의 번호로(둘은 겹치지 않는다 — maru 의 한 발급기).
fn slotOf(front: BrowserId, target: BrowserId) ?*Slot {
    for (&slots) |*s| if (s.*) |*v| if (v.front == front or v.target == target) return v;
    return null;
}

/// CEF 의 browser identifier 로 — `front` 면 화면의 것, 아니면 대상 탭의 것.
fn slotOfCef(browser: [*c]c.cef_browser_t, front: bool) ?*Slot {
    const cef_id = browser.*.get_identifier.?(browser);
    for (&slots) |*s| if (s.*) |*v| if ((if (front) v.front_cef else v.target_cef) == cef_id) return v;
    return null;
}

fn hostOf(id: BrowserId) ?[*c]c.cef_browser_host_t {
    const entry = browsers.state.registry.byId(id) orelse return null;
    const browser: [*c]c.cef_browser_t = @ptrCast(@alignCast(entry.handle));
    const host = browser.*.get_host.?(browser);
    return if (host == null) null else host;
}

fn fail(id: BrowserId, detail: []const u8) void {
    browsers.state.writer.send(.{ .failure = .{ .browser = id, .code = .browser_create_failed, .detail = detail } }) catch {};
}

/// maru 가 그 탭에 DevTools 를 붙인다. 화면의 브라우저를 만들고(`browser_created` 로 답한다) 대상 탭의 관찰자를 단다. 세션은 화면이 뜨면(`hello`) 붙인다.
pub fn open(v: message.DevtoolsOpen) void {
    init();
    const target = browsers.state.registry.byId(v.target) orelse return fail(v.browser, "devtools: no such tab");
    if (target.closing or target.devtools) return fail(v.browser, "devtools: the tab cannot be inspected");
    if (slotOf(0, v.target) != null) return fail(v.browser, "devtools: already open on this tab");
    const free = for (&slots) |*s| {
        if (s.* == null) break s;
    } else return fail(v.browser, "devtools: too many open");
    const target_cef = target.cef_id;
    const reg = blk: {
        const host = hostOf(v.target) orelse return fail(v.browser, "devtools: no such tab");
        defer object.release(host);
        break :blk host.*.add_dev_tools_message_observer.?(host, &observer);
    };
    if (reg == null) return fail(v.browser, "devtools: the tab refused an observer");
    browsers.create(.{ .browser = v.browser, .size = v.size, .hidden = false, .url = page.url }, browsers.state.writer);
    const front = browsers.state.registry.byId(v.browser) orelse return object.release(reg); // 못 만들었다 — `create` 가 알렸다
    front.devtools = true;
    free.* = .{ .front = v.browser, .front_cef = front.cef_id, .target = v.target, .target_cef = target_cef, .reg = reg };
}

/// 그 자리의 요소를 Elements 에서 고른다 — 화면이 아직 뜨는 중이면 뜬 뒤에(마지막 것).
pub fn inspect(v: message.DevtoolsInspect) void {
    const s = slotOf(0, v.browser) orelse return;
    s.inspect = v.point;
    flushInspect(s);
}

fn flushInspect(s: *Slot) void {
    if (!s.front_ready or s.link.state != .ready) return;
    const at = s.inspect orelse return;
    s.inspect = null;
    var buf: [1024]u8 = undefined;
    send(s, link_mod.inspectMessage(&buf, at.x, at.y, s.link.sid) orelse return);
}

fn send(s: *const Slot, json: []const u8) void {
    const host = hostOf(s.target) orelse return;
    defer object.release(host);
    if (host.*.send_dev_tools_message.?(host, json.ptr, json.len) == 0) std.debug.print("maru-web-host: devtools: a message was refused\n", .{});
}

/// 렌더러(화면의 주 프레임)가 보낸 말 — `[0]` 종류, `[1]` 글.
pub fn onMessage(browser: [*c]c.cef_browser_t, frame: [*c]c.cef_frame_t, msg: [*c]c.cef_process_message_t) void {
    const s = slotOfCef(browser, true) orelse return;
    if (frame.*.is_main.?(frame) == 0) return;
    const list = msg.*.get_argument_list.?(msg);
    if (list == null) return;
    defer object.release(list);
    const value = list.*.get_string.?(list, 1);
    defer if (value != null) browsers.state.api.string_userfree_utf16_free(value);
    const text = if (value == null or value.*.str == null) allocator.dupe(u8, "") catch return else std.unicode.utf16LeToUtf8Alloc(allocator, value.*.str[0..value.*.length]) catch return;
    var keep = false;
    defer if (!keep) allocator.free(text);
    switch (list.*.get_int.?(list, 0)) {
        page.hello => restart(s),
        page.protocol => {
            if (s.link.state == .ready) return forward(s, text);
            if (s.link.state == .failed) return;
            s.queue.append(allocator, text) catch return;
            keep = true;
        },
        page.dock => if (link_mod.parseDock(text)) |d| browsers.state.writer.send(.{ .devtools_dock = .{
            .browser = s.front,
            .docked = d.docked,
            .page = .{ .x = d.x, .y = d.y, .width = d.w, .height = d.h },
        } }) catch {},
        page.close => browsers.destroyOwn(s.front),
        page.zoom => zoomFront(s, text),
        page.raise => browsers.state.writer.send(.{ .devtools_raise = s.front }) catch {},
        page.open_tab => @import("new_tab.zig").openFromDevtools(s.front, text),
        page.copy => _ = pasteboard.writeText(@import("context_menu.zig").boardName(), text, false),
        page.ready => {
            s.front_ready = true;
            flushInspect(s);
        },
        else => {},
    }
}

/// 새 화면 문서 — 옛 세션을 떼고 처음부터 붙는다(화면의 「다시 불러오기」).
fn restart(s: *Slot) void {
    s.front_ready = false;
    dropFrame(s);
    dropQueue(s);
    if (s.link.restart()) |old| detach(s, old);
    step(s);
}

fn detach(s: *const Slot, sid: link_mod.Sid) void {
    var buf: [160]u8 = undefined;
    send(s, std.fmt.bufPrint(&buf, "{{\"id\":{d},\"method\":\"Target.detachFromTarget\",\"params\":{{\"sessionId\":\"{s}\"}}}}", .{ takeId(), sid }) catch return);
}

fn takeId() i64 {
    defer next_id = if (next_id + 1 >= link_mod.id_end) link_mod.id_base else next_id + 1;
    return next_id;
}

/// 보낼 단계면 보낸다(관찰자 콜백 밖에서만).
fn step(s: *Slot) void {
    var buf: [192]u8 = undefined;
    switch (s.link.state) {
        .want_info => {
            s.link.req = takeId();
            s.link.state = .info; // 답은 보내는 부름 안에서 올 수 있다
            send(s, std.fmt.bufPrint(&buf, "{{\"id\":{d},\"method\":\"Target.getTargetInfo\"}}", .{s.link.req}) catch return);
        },
        .want_attach => {
            s.link.req = takeId();
            s.link.state = .attach;
            send(s, std.fmt.bufPrint(&buf, "{{\"id\":{d},\"method\":\"Target.attachToTarget\",\"params\":{{\"targetId\":\"{s}\",\"flatten\":true}}}}", .{ s.link.req, s.link.target }) catch return);
        },
        .ready => {
            var queue = s.queue;
            s.queue = .empty;
            defer queue.deinit(allocator);
            for (queue.items) |text| {
                forward(s, text);
                allocator.free(text);
            }
            flushInspect(s);
        },
        .failed => {
            std.debug.print("maru-web-host: devtools: could not attach to the tab\n", .{});
            dropQueue(s);
        },
        .idle, .info, .attach => {},
    }
}

fn forward(s: *const Slot, text: []const u8) void {
    if (!link_mod.needsSession(text)) return send(s, text);
    if (text.len < 2 or text[text.len - 1] != '}') return;
    const out = std.fmt.allocPrint(allocator, "{s},\"sessionId\":\"{s}\"}}", .{ text[0 .. text.len - 1], s.link.sid }) catch return;
    defer allocator.free(out);
    send(s, out);
}

fn postTask() void {
    if (task_posted) return;
    task_posted = browsers.state.api.post_task(c.TID_UI, &task) != 0;
}

fn runTask(_: [*c]c.cef_task_t) callconv(.c) void {
    task_posted = false;
    for (&slots) |*slot| if (slot.*) |*s| switch (s.link.state) {
        .want_info, .want_attach, .failed => step(s),
        .ready => if (s.queue.items.len > 0 or s.inspect != null) step(s),
        else => {},
    };
}

/// 대상 탭의 원시 메시지 — 우리 root 호출의 답과 화면의 세션 것만 삼킨다(1).
fn onRaw(_: [*c]c.cef_dev_tools_message_observer_t, browser: [*c]c.cef_browser_t, ptr: ?*const anyopaque, size: usize) callconv(.c) c_int {
    defer object.releaseArg(browser);
    if (browser == null or ptr == null) return 0;
    const s = slotOfCef(browser, false) orelse return 0;
    const m = @as([*]const u8, @ptrCast(ptr.?))[0..size];
    switch (s.link.take(allocator, m)) {
        .not_ours => {
            if (!s.link.answered(m)) return 0;
            postTask();
        },
        .swallow => {},
        .child => deliver(s, m, ""),
        .root => |cut| deliver(s, m[0..cut], "}"),
    }
    return 1;
}

/// 그 세션이 화면의 것인가 — 다른 관찰자(네트워크 본문 기록)는 모르는 세션의 워커를 maru 가 멈춰 붙인 것으로 보고 놓거나 뗀다.
pub fn ownsSession(browser: [*c]c.cef_browser_t, sid: []const u8) bool {
    const s = slotOfCef(browser, false) orelse return false;
    return s.link.owns(sid);
}

/// 한 번에 넘기는 글 — 넘으면 화면의 조각 받기(`dispatchMessageChunk`)로 나눈다(Chromium 도 IPC 상한의 1/4 에서 나눈다).
const chunk_bytes = 16 * 1024 * 1024;

/// 화면에 메시지를 넘긴다(`tail` 은 sessionId 를 떼어 낸 자리의 `}`).
fn deliver(s: *const Slot, body: []const u8, tail: []const u8) void {
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(allocator);
    const text = if (tail.len == 0) body else std.mem.concat(allocator, u8, &.{ body, tail }) catch return;
    defer if (tail.len != 0) allocator.free(text);
    if (text.len <= chunk_bytes) {
        code.print(allocator, "DevToolsAPI.dispatchMessage({f})", .{std.json.fmt(text, .{})}) catch return;
        return run(s, code.items);
    }
    // 화면은 첫 조각의 크기(글자 수 — UTF-16)까지 모은다. CDP 의 JSON 은 ASCII 지만 아니어도 글자를 쪼개지 않는다.
    const units = std.unicode.calcUtf16LeLen(text) catch return;
    var at: usize = 0;
    while (at < text.len) {
        var end = @min(at + chunk_bytes, text.len);
        while (end < text.len and text[end] & 0xC0 == 0x80) end -= 1;
        code.clearRetainingCapacity();
        code.print(allocator, "DevToolsAPI.dispatchMessageChunk({f},{d})", .{ std.json.fmt(text[at..end], .{}), if (at == 0) units else 0 }) catch return;
        run(s, code.items);
        at = end;
    }
}

fn run(s: *const Slot, code: []const u8) void {
    const entry = browsers.state.registry.byId(s.front) orelse return;
    if (entry.closing) return;
    const browser: [*c]c.cef_browser_t = @ptrCast(@alignCast(entry.handle));
    const frame = browser.*.get_main_frame.?(browser);
    if (frame == null) return;
    defer object.release(frame);
    var script = std.mem.zeroes(c.cef_string_t);
    library.setString(browsers.state.api, &script, code);
    defer browsers.state.api.string_utf16_clear(&script);
    var url = std.mem.zeroes(c.cef_string_t);
    frame.*.execute_java_script.?(frame, &script, &url, 0);
}

/// 화면의 확대·축소·원래대로(⌘+·⌘-·⌘0) — Chromium 의 단계 그대로다. 배율은 Chromium 이 `devtools://` 의 것으로 프로필에 적어 다음에 열 때도, 다른 탭의 화면과
/// 틀에도 같다. 페이지의 배율은 그대로다(실측). 화면이 곧 새 배율로 페이지 자리를 다시 잰다.
fn zoomFront(s: *const Slot, method: []const u8) void {
    const host = hostOf(s.front) orelse return;
    defer object.release(host);
    const command = if (std.mem.eql(u8, method, "zoomIn")) c.CEF_ZOOM_COMMAND_IN else if (std.mem.eql(u8, method, "zoomOut")) c.CEF_ZOOM_COMMAND_OUT else c.CEF_ZOOM_COMMAND_RESET;
    host.*.zoom.?(host, @intCast(command));
}

/// 분리한 화면이 제 틀을 여는가 — 화면이 여는 팝업은 이것만 받는다.
pub fn opensFrame(browser: [*c]c.cef_browser_t, url: []const u8) bool {
    return slotOfCef(browser, true) != null and std.mem.startsWith(u8, url, page.frame_url);
}

/// 틀의 브라우저가 만들어졌다(번호로 등록한 뒤). 그 사이 화면이 닫혔으면 틀도 닫는다.
pub fn frameCreated(front: BrowserId, id: BrowserId) void {
    const s = slotOf(front, 0) orelse return browsers.destroyOwn(id);
    if (browsers.state.registry.byId(id)) |entry| entry.devtools = true; // 화면처럼 — 밖으로 가지 못하고 팝업·인쇄가 없다
    dropFrame(s);
    s.frame = id;
    browsers.state.writer.send(.{ .devtools_frame = .{ .front = front, .browser = id } }) catch {};
}

fn dropFrame(s: *Slot) void {
    const id = s.frame;
    s.frame = 0;
    if (id != 0) browsers.destroyOwn(id);
}

/// 화면의 주 프레임이 그 주소로 가도 되는가.
pub fn mayNavigate(url: []const u8) bool {
    return std.mem.startsWith(u8, url, page.url_prefix);
}

fn dropQueue(s: *Slot) void {
    for (s.queue.items) |text| allocator.free(text);
    s.queue.clearRetainingCapacity();
}

/// 그 브라우저가 닫힌다(닫기를 청할 때와 닫힌 뒤 — 둘 다 불러도 된다). 화면이면 세션을 떼고, 대상 탭이면 화면을 닫는다.
pub fn closing(id: BrowserId) void {
    for (&slots) |*slot| if (slot.*) |*v| if (v.frame == id) {
        v.frame = 0;
    };
    if (slotOf(id, 0)) |s| {
        dropFrame(s);
        if (s.link.restart()) |sid| detach(s, sid);
        object.release(s.reg);
        dropQueue(s);
        s.queue.deinit(allocator);
        s.link.deinit(allocator);
        for (&slots) |*slot| if (slot.*) |v| if (v.front == id) {
            slot.* = null;
        };
    } else if (slotOf(0, id)) |s| browsers.destroyOwn(s.front);
}
