//! Chromium 탭 인쇄(wire 32) — 페이지를 PDF 로 만들어 maru 에 알린다. 사용자에게 보이는 macOS 인쇄 창은 maru 의 것이다.
//!
//! 길: `print` 명령·안 쓴 ⌘P(`request`) 또는 페이지의 `window.print()` → Chromium 이 그 프레임을 인쇄하려고 `NSPrintPanel` 을 부른다 →
//! `print_panel.zig` 가 `answer` 에 묻는다 → 우리 파일로 답한다 → 다 써지면(`poll`) `print_ready`.
//!
//! Chromium 의 원래 인쇄 길을 쓰는 까닭(실측 2026-12-23): 흔한 페이지는 `print()` 가 끝날 때까지 멈추는 것에 기댄다 — 본문을 영수증으로 바꾸고
//! `print()` 뒤 되돌리기, 숨은 iframe·팝업에 쓰고 `print()` 뒤 곧바로 없애기. 나중에 따로 PDF 를 만들면(`print_to_pdf`) 되돌린 화면이나 주
//! 문서가 찍힌다.
//!
//! 인쇄 창 질문에는 **어느 브라우저인지가 없다**. 렌더러(`renderer.zig`)가 `window.print` 앞뒤에 표시를 보내고(`begin`·`end` — `print()` 는
//! 그 사이 두 번 동기로 UI 스레드를 거치므로 표시가 질문보다 먼저 온다), 사람이 청한 것은 여기서 안다. 표시 없이 온 질문(`document.
//! execCommand('print')`·PDF 뷰어의 인쇄 단추)은 방금 사람이 만진 탭의 것으로 보고, 그런 탭이 없으면 취소한다.
//!
//! 되풀이하는 페이지: 사람의 입력 없이 부르는 `print()` 는 Chromium 이 스스로 띄엄띄엄 받고(2·2·2·4·8·16·32 초… — 판정 `print-spam`), 여기서는
//! 한 탭에 하나만 만든다. 보일 차례를 기다리는 것의 수는 maru 가 막는다.
//!
//! 모두 UI 스레드에서 돈다.

const std = @import("std");
const c = @import("cef.zig").c;
const protocol = @import("web_sidecar_protocol");
const object = @import("object.zig");
const library = @import("library.zig");
const browsers = @import("browsers.zig");
const client = @import("client.zig");
const registry_mod = @import("registry.zig");
const renderer = @import("renderer.zig");
const print_page = @import("print_page.zig");
const print_panel = @import("print_panel.zig");

const rules = protocol.print_rules;
const BrowserId = protocol.message.BrowserId;

/// 청했지만 아직 인쇄 창 질문이 오지 않은 인쇄.
const Pending = struct {
    browser: BrowserId,
    opener: BrowserId,
    size: ?rules.PageSize = null,
    since_ms: u64,
    state: enum {
        /// 사람이 청했다 — 렌더러에 `@page` 를 묻는 중(`ask_ms` 까지).
        asking,
        /// 사람이 청했고 Chromium 에 인쇄를 시켰다.
        user,
        /// 페이지의 `window.print()` 안이다.
        page,
    },
};

/// Chromium 이 쓰고 있는 PDF.
const Job = struct {
    browser: BrowserId,
    opener: BrowserId,
    number: u32,
    size: i64 = -1,
    grew_ms: u64,
};

/// `@page` 답을 기다리는 시간 — 바쁜 페이지면 기본 용지로 찍는다.
const ask_ms = 400;
/// 사람이 청한 뒤 질문까지·파일이 자라지 않는 채로 기다리는 시간. 넘으면 못 만든 것이다(긴 문서의 배치 계산이 이 안에 든다).
const stall_ms = 60_000;
const poll_ms = 50;
/// 표시 없는 질문을 그 탭의 것으로 보는 시간.
const recent_input_ms = 5_000;

var pending: [8]Pending = undefined;
var pending_len: usize = 0;
var jobs: [8]?Job = @splat(null);
var next_number: u32 = 0;
var dir_buf: [1100]u8 = undefined;
var dir: []const u8 = "";
var path_buf: [1200]u8 = undefined;
var poll_task: c.cef_task_t = undefined;
var poll_posted = false;

/// 인쇄 길을 준비한다(브라우저를 만들기 전 — `host_main`). `private_dir` 는 이 프로필의 0700 폴더. false 면 인쇄를 켜지 않는다.
pub fn install(private_dir: []const u8) bool {
    if (private_dir.len == 0 or private_dir.len > dir_buf.len) return false;
    @memcpy(dir_buf[0..private_dir.len], private_dir);
    dir = dir_buf[0..private_dir.len];
    poll_task = object.zeroed(c.cef_task_t);
    object.staticRefCounted(&poll_task.base);
    poll_task.execute = &poll;
    return print_panel.install(&answer);
}

/// 사람이 그 탭을 인쇄하라고 했다. 만들지 못해도 `print_ready`(번호 0)로 답한다 — 이미 하고 있으면 그 답 하나.
pub fn request(browser: BrowserId) void {
    const entry = browsers.state.registry.byId(browser) orelse return;
    if (entry.closing) return;
    if (jobOf(browser) != null) return;
    for (pending[0..pending_len]) |p| if (p.browser == browser and p.state != .page) return;
    if (dir.len == 0 or !add(entry, .asking, null)) return send(browser, 0);
    const handle: [*c]c.cef_browser_t = @ptrCast(@alignCast(entry.handle));
    const frame = handle.*.get_main_frame.?(handle);
    if (frame != null) {
        defer object.release(frame);
        renderer.sendEmpty(browsers.state.api, frame, renderer.print_ask_message);
    }
    postPoll();
}

/// 렌더러의 `maru.print` — [0] 종류, [1] `@page` 의 size 글.
pub fn onMessage(id: BrowserId, msg: [*c]c.cef_process_message_t) void {
    const entry = browsers.state.registry.byId(id) orelse return;
    const list = msg.*.get_argument_list.?(msg);
    if (list == null) return;
    defer object.release(list);
    const kind = list.*.get_int.?(list, 0);
    if (kind == print_page.end) return drop(id, .page);
    var text_buf: [rules.max_page_size_text + 4]u8 = undefined;
    const text = list.*.get_string.?(list, 1);
    defer if (text != null) browsers.state.api.string_userfree_utf16_free(text);
    const size = rules.parsePageSize(library.readString(browsers.state.api, text, &text_buf));
    if (kind == print_page.begin) {
        drop(id, .page); // 짝을 잃은 옛 표시
        _ = add(entry, .page, size);
    } else if (kind == print_page.size_reply) {
        for (pending[0..pending_len]) |*p| if (p.browser == id and p.state == .asking) {
            p.size = size;
            start(p);
            return;
        };
    }
}

/// 사람이 그 탭을 눌렀거나 쳤다.
pub fn input(browser: BrowserId) void {
    const entry = browsers.state.registry.byId(browser) orelse return;
    entry.print_input_ms = client.nowMs();
}

/// 렌더러가 죽었거나 브라우저가 닫혔다 — 질문은 오지 않는다. 쓰고 있던 PDF 는 그대로 기다린다(팝업은 `print()` 뒤 곧바로 닫힌다).
pub fn forget(browser: BrowserId) void {
    drop(browser, .page);
    for (pending[0..pending_len]) |p| if (p.browser == browser) {
        send(browser, 0);
        break;
    };
    drop(browser, .asking);
    drop(browser, .user);
}

fn add(entry: *registry_mod.Entry, state: @FieldType(Pending, "state"), size: ?rules.PageSize) bool {
    if (pending_len == pending.len) return false;
    pending[pending_len] = .{ .browser = entry.id, .opener = openerOf(entry), .size = size, .since_ms = client.nowMs(), .state = state };
    pending_len += 1;
    return true;
}

fn drop(browser: BrowserId, state: @FieldType(Pending, "state")) void {
    for (pending[0..pending_len], 0..) |p, i| if (p.browser == browser and p.state == state) return remove(i);
}

/// 그 상태의 것 하나를 꺼낸다 — 오래된 것은 버린다(프레임이 떨어져 나가 `end` 가 오지 않은 표시).
fn take(state: @FieldType(Pending, "state"), now: u64) ?Pending {
    var i: usize = 0;
    while (i < pending_len) {
        const p = pending[i];
        if (p.state != state) {
            i += 1;
            continue;
        }
        remove(i);
        if (now -| p.since_ms < stall_ms) return p;
    }
    return null;
}

fn remove(index: usize) void {
    var i = index;
    while (i + 1 < pending_len) : (i += 1) pending[i] = pending[i + 1];
    pending_len -= 1;
}

fn start(p: *Pending) void {
    p.state = .user;
    p.since_ms = client.nowMs();
    const entry = browsers.state.registry.byId(p.browser) orelse return;
    if (entry.closing) return;
    const handle: [*c]c.cef_browser_t = @ptrCast(@alignCast(entry.handle));
    const host = handle.*.get_host.?(handle);
    if (host == null) return;
    defer object.release(host);
    host.*.print.?(host);
}

fn openerOf(entry: *const registry_mod.Entry) BrowserId {
    const handle: [*c]c.cef_browser_t = @ptrCast(@alignCast(entry.handle));
    if (handle.*.is_popup.?(handle) == 0) return 0;
    const host = handle.*.get_host.?(handle);
    if (host == null) return 0;
    defer object.release(host);
    const opener = browsers.state.registry.byCefId(host.*.get_opener_identifier.?(host)) orelse return 0;
    return opener.id;
}

fn jobOf(browser: BrowserId) ?*Job {
    for (&jobs) |*slot| if (slot.*) |*j| if (j.browser == browser) return j;
    return null;
}

/// 인쇄 창 질문(`print_panel`) — 이 인쇄를 어느 파일에 어떤 용지로 쓸지. null 이면 취소다.
fn answer(default: rules.Size) ?print_panel.Answer {
    const now = client.nowMs();
    var asked: Pending = undefined;
    if (take(.page, now) orelse take(.user, now)) |p| {
        asked = p; // 페이지의 표시가 먼저다 — 그 `print()` 가 지금 렌더러를 멈추고 이 질문을 기다린다
    } else {
        var found: ?*registry_mod.Entry = null;
        for (&browsers.state.registry.slots) |*slot| if (slot.*) |*e| {
            if (e.print_input_ms == 0 or now -| e.print_input_ms > recent_input_ms) continue;
            if (found == null or e.print_input_ms > found.?.print_input_ms) found = e;
        };
        const entry = found orelse return null;
        asked = .{ .browser = entry.id, .opener = openerOf(entry), .since_ms = now, .state = .page };
    }
    const free = for (&jobs) |*s| {
        if (s.* == null) break s;
    } else null;
    const slot = free orelse {
        if (asked.state == .user) send(asked.browser, 0);
        return null;
    };
    if (browsers.state.shutting_down or jobOf(asked.browser) != null) return null;
    next_number +%= 1;
    if (next_number == 0) next_number = 1;
    const path = pathOf(next_number) orelse return null;
    slot.* = .{ .browser = asked.browser, .opener = asked.opener, .number = next_number, .grew_ms = now };
    postPoll();
    return .{ .path = path, .paper = rules.paper(asked.size, default) };
}

fn pathOf(number: u32) ?[:0]const u8 {
    return std.fmt.bufPrintSentinel(&path_buf, "{s}/{d}.pdf", .{ dir, number }, 0) catch null;
}

fn postPoll() void {
    if (poll_posted) return;
    poll_posted = browsers.state.api.post_delayed_task(c.TID_UI, &poll_task, poll_ms) != 0;
}

fn poll(_: [*c]c.cef_task_t) callconv(.c) void {
    poll_posted = false;
    const now = client.nowMs();
    var i: usize = 0;
    while (i < pending_len) {
        const p = &pending[i];
        if (p.state == .asking and now -| p.since_ms >= ask_ms) {
            start(p); // 답이 늦다 — 기본 용지로
        } else if (p.state == .user and now -| p.since_ms >= stall_ms) {
            const browser = p.browser;
            remove(i);
            send(browser, 0);
            continue;
        }
        i += 1;
    }
    for (&jobs) |*slot| if (slot.*) |*job| {
        const path = pathOf(job.number) orelse continue;
        const seen = look(path);
        if (seen.done and seen.size == job.size) {
            const finished = job.*;
            slot.* = null;
            // `print()` 뒤 곧바로 닫힌 팝업이면 그것을 연 탭에 보인다.
            if (alive(finished.browser)) {
                send(finished.browser, finished.number);
            } else if (finished.opener != 0 and alive(finished.opener)) {
                send(finished.opener, finished.number);
            } else _ = std.c.unlink(path);
        } else if (seen.size != job.size) {
            job.size = seen.size;
            job.grew_ms = now;
        } else if (now -| job.grew_ms >= stall_ms) {
            const browser = job.browser;
            slot.* = null;
            _ = std.c.unlink(path);
            send(browser, 0);
        }
    };
    for (jobs) |slot| if (slot != null) return postPoll();
    for (pending[0..pending_len]) |p| if (p.state != .page) return postPoll();
}

fn alive(browser: BrowserId) bool {
    const entry = browsers.state.registry.byId(browser) orelse return false;
    return !entry.closing;
}

fn look(path: [:0]const u8) struct { size: i64, done: bool } {
    const fd = std.c.open(path, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true });
    if (fd < 0) return .{ .size = -1, .done = false };
    defer _ = std.c.close(fd);
    const end = std.c.lseek(fd, 0, std.c.SEEK.END);
    if (end <= 0) return .{ .size = 0, .done = false };
    var tail: [16]u8 = undefined;
    const from = @max(0, end - tail.len);
    const n = std.c.pread(fd, &tail, tail.len, from);
    return .{ .size = end, .done = n > 0 and rules.finished(tail[0..@intCast(n)]) };
}

fn send(browser: BrowserId, number: u32) void {
    browsers.state.writer.send(.{ .print_ready = .{ .browser = browser, .job = number } }) catch {};
}
