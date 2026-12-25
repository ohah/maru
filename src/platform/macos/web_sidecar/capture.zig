//! 스크린샷을 찍기 전에 면을 키우고, 숨은 탭의 크기를 페이지에 닿게 한다 — 무엇을 할지는 `shot_plan.zig`(까닭도 거기), 여기는 CEF 에 옮기는 절반.
//!
//! - `devtools.dispatchCall` 이 root 의 `Page.captureScreenshot`·`Page.getLayoutMetrics` 를 보내기 전에 묻는다(`intercept`). 면이 모자라지 않고 걸린 일이
//!   없으면 예전처럼 곧 보낸다. 아니면 호출을 세우고(`Call.parked` — 시한이면 `send_failed`) 여기서 차례를 돌린다.
//! - 면을 키운 동안 `getViewRect` 는 키운 크기를 답하고(`Entry.capture_size`), 페이지는 제 viewport 를 그대로 보며(`emulation.pin`), 그 프레임은 maru 에
//!   보내지 않는다(`Entry.capturing` — pane 에 키운 그림이 비치지 않게). 끝나면 다시 그리게 한다.
//! - 명령은 늘 task 에서 낸다 — 관찰자 콜백 안에서 보내면 `check_reentrancy` 로 죽는다(`emulation.zig` 와 같은 사고).
//!
//! 스레드: 모두 UI 스레드.

const std = @import("std");
const protocol = @import("web_sidecar_protocol");
const c = @import("cef.zig").c;
const object = @import("object.zig");
const browsers = @import("browsers.zig");
const registry_mod = @import("registry.zig");
const devtools = @import("devtools.zig");
const table_mod = @import("devtools_table.zig");
const emulation = @import("emulation.zig");
const plan = @import("shot_plan.zig");

const message = protocol.message;
const BrowserId = message.BrowserId;

/// 걸린 일이 있는 동안 시한을 보는 주기.
const tick_ms = 50;

const Slot = struct {
    browser: BrowserId,
    shot: plan.Shot = .{},
    /// 스크린샷이 끝났다 — 화면을 다시 맞춘다(`emulation.shotEnded`).
    ended: bool = false,
};

var slots: [registry_mod.capacity]?Slot = @splat(null);
var next_id: i32 = plan.id_base;
var now_task: c.cef_task_t = undefined;
var tick_task: c.cef_task_t = undefined;
var ready = false;
var now_posted = false;
var tick_posted = false;

fn logOn() bool {
    return std.c.getenv("MARU_WEB_TEST_SHOT_LOG") != null;
}

fn find(id: BrowserId) ?*Slot {
    for (&slots) |*s| if (s.*) |*v| if (v.browser == id) return v;
    return null;
}

fn ensure(id: BrowserId) ?*Slot {
    if (find(id)) |s| return s;
    for (&slots) |*s| if (s.* == null) {
        s.* = .{ .browser = id };
        return &s.*.?;
    };
    return null;
}

fn initTasks() void {
    if (ready) return;
    ready = true;
    for ([_]*c.cef_task_t{ &now_task, &tick_task }) |t| {
        t.* = object.zeroed(c.cef_task_t);
        object.staticRefCounted(&t.base);
    }
    now_task.execute = &runNow;
    tick_task.execute = &runTick;
}

/// 걸린 일이 있으면 곧 다시 본다(답이 왔다·호출이 세워졌다).
pub fn poke() void {
    if (now_posted) return;
    for (slots) |s| {
        if (s != null) break;
    } else return;
    initTasks();
    now_posted = browsers.state.api.post_task(c.TID_UI, &now_task) != 0;
}

fn ensureTick() void {
    if (tick_posted) return;
    for (slots) |s| {
        if (s != null) break;
    } else return;
    initTasks();
    tick_posted = browsers.state.api.post_delayed_task(c.TID_UI, &tick_task, tick_ms) != 0;
}

fn runNow(_: [*c]c.cef_task_t) callconv(.c) void {
    now_posted = false;
    runAll();
}

fn runTick(_: [*c]c.cef_task_t) callconv(.c) void {
    tick_posted = false;
    runAll();
}

fn runAll() void {
    if (browsers.state.shutting_down) return;
    for (&slots) |*s| step(s);
    ensureTick();
}

/// 숨은 탭의 크기가 바뀌었다(또는 바뀐 크기의 프레임이 오기 전에 숨었다) — 페이지에 닿게 한다.
pub fn resizedHidden(entry: *const registry_mod.Entry) void {
    const s = ensure(entry.id) orelse return;
    s.shot.markStale(devtools.nowMs());
    ensureTick();
}

/// 보내기 전의 root 호출 — 세웠으면 참(부른 쪽은 보내지 않는다).
pub fn intercept(entry: *const registry_mod.Entry, call: *table_mod.Call) bool {
    const kind = kindOf(call) orelse return false;
    const slot = find(entry.id);
    switch (kind) {
        // 크기가 닿기를 기다리는 동안만 세운다(키운 동안의 viewport 는 붙들려 있다).
        .metrics => if (slot == null or slot.?.shot.moving()) return false,
        .kick => if (slot == null or !slot.?.shot.moving()) return false,
        .shot => if (slot == null and !waiting(entry, devtools.shotSentAt(entry.id, false)) and needOf(entry, call) == .fits) return false,
    }
    if (ensure(entry.id) == null) return false;
    call.parked = true;
    poke();
    return true;
}

const Kind = enum { shot, kick, metrics };

fn kindOf(call: *const table_mod.Call) ?Kind {
    if (call.frame_len > 0) return null;
    if (std.mem.eql(u8, call.method(), "Page.getLayoutMetrics")) return .metrics;
    if (!call.isShot()) return null;
    return if (call.isKick()) .kick else .shot;
}

fn needOf(entry: *const registry_mod.Entry, call: *const table_mod.Call) plan.Need {
    const page: plan.Page = if (emulation.viewport(entry.cef_id)) |v|
        .{ .width = @floatFromInt(v.width), .height = @floatFromInt(v.height), .dsf = if (v.dsf > 0) v.dsf else entry.size.scale }
    else
        .{ .width = @floatFromInt(entry.size.width), .height = @floatFromInt(entry.size.height), .dsf = entry.size.scale };
    return plan.need(std.heap.c_allocator, call.params.items, page, entry.size);
}

/// 그때 보낸 스크린샷이 아직 답할 만한가.
fn waiting(entry: *const registry_mod.Entry, sent: ?i64) bool {
    return if (sent) |at| !plan.lost(at, entry.committed_ms, devtools.nowMs()) else false;
}

/// 주 문서가 섰다(`on_load_start`) — 그 전에 보낸 스크린샷의 답은 오지 않을 수 있다. 지켜보다가 잃었으면 답한다: 예전에는 그 호출이 시한(35 초)까지
/// 탭의 자리 둘 가운데 하나를 쥐어, 두 번이면 그 탭의 모든 호출이 `busy` 였다.
pub fn committed(entry: *registry_mod.Entry) void {
    entry.committed_ms = devtools.nowMs();
    if (devtools.shotSentAt(entry.id, false) == null) return;
    _ = ensure(entry.id);
    ensureTick();
}

/// 우리 kick 의 답이면 참(`devtools.onResult` — 관찰자 콜백 안이다: 적기만 한다).
pub fn answered(cef_id: c_int, id: c_int, ok: bool) bool {
    if (id < plan.id_base or id >= plan.id_end) return false;
    const entry = browsers.state.registry.byCefId(cef_id) orelse return true;
    const mine = if (find(entry.id)) |s| s.shot.answered(id, ok) else false;
    if (!mine) emulation.shotLate(cef_id);
    ended(entry);
    poke();
    return true;
}

/// root 로 보낸 스크린샷 하나가 끝났다(답·포기 — 콜백 안일 수 있다: 적기만 한다).
pub fn ended(entry: *const registry_mod.Entry) void {
    if (emulation.shotMatters(entry.cef_id)) if (ensure(entry.id)) |s| {
        s.ended = true;
    };
    poke();
}

/// 답을 기다리는 스크린샷이 있는가(kick 도).
pub fn inFlight(id: BrowserId) bool {
    if (find(id)) |s| if (s.shot.kick_id != 0) return true;
    return devtools.shotSentAt(id, false) != null or devtools.shotSentAt(id, true) != null;
}

/// 렌더러가 죽었다·DevTools 가 떨어졌다·탭이 닫힌다 — 세운 호출은 `devtools.failBrowser` 가 답했다. 되돌리기는 task 에서.
pub fn abandon(id: BrowserId) void {
    if (find(id)) |s| s.shot = .{ .phase = if (s.shot.moving()) .aborted else .idle };
    if (browsers.state.registry.byId(id)) |entry| ended(entry);
}

fn step(slot: *?Slot) void {
    // 한 번에 할 일은 몇 걸음이다 — 끝없이 돌지 않게만 막는다(남은 것은 다음 주기).
    for (0..8) |_| {
        const s = &(slot.* orelse return);
        const entry = browsers.state.registry.byId(s.browser) orelse {
            slot.* = null;
            return;
        };
        if (entry.closing) {
            slot.* = null;
            return;
        }
        while (devtools.sweptShot(entry.id, entry.committed_ms)) |cdp| devtools.giveUp(cdp, no_answer_error);
        if (s.ended) {
            s.ended = false;
            emulation.shotEnded(entry, inFlight(entry.id) or s.shot.moving());
        }
        const now = devtools.nowMs();
        var grown = entry.size;
        const parked = devtools.oldestParked(entry.id);
        const action = s.shot.next(.{
            .now_ms = now,
            .hidden = entry.hidden,
            .alive = emulation.isAlive(entry.cef_id),
            .parked = if (parked) |p| .{ .call = p.call, .kind = switch (kindOf(p) orelse .metrics) {
                .metrics, .kick => .free,
                .shot => switch (needOf(entry, p)) {
                    .fits => .direct,
                    .too_large => .too_large,
                    .grow => |g| blk: {
                        grown = g;
                        break :blk .grow;
                    },
                },
            } } else null,
            .busy = waiting(entry, if (s.shot.phase == .shooting) devtools.sentAt(s.shot.cdp) else devtools.shotSentAt(entry.id, false)),
            .kicked = waiting(entry, devtools.shotSentAt(entry.id, true)),
            .can_pin = emulation.canPin(entry.cef_id),
            .painted = entry.painted_fits,
        });
        if (logOn() and action != .wait) std.debug.print("shot: b={d} {s} -> {s}\n", .{ entry.id, @tagName(action), @tagName(s.shot.phase) });
        switch (action) {
            .wait => return,
            .release => {
                // 답을 잃은 kick 은 `ended` 로 오지 않는다 — 자리를 풀기 전에 화면을 되돌린다.
                if (emulation.shotMatters(entry.cef_id) and !inFlight(entry.id)) emulation.shotEnded(entry, false);
                slot.* = null;
                return;
            },
            .kick => kick(s, entry, now),
            .send => |call| _ = devtools.sendParked(entry.id, call),
            .too_large => |call| devtools.refuseParked(entry.id, call, too_large_error),
            .grow => {
                entry.capturing = true;
                emulation.pin(entry);
                entry.capture_size = grown;
                if (logOn()) std.debug.print("shot: b={d} surface {d}x{d}\n", .{ entry.id, grown.width, grown.height });
                wasResized(entry);
                kick(s, entry, now);
            },
            .shoot => |call| s.shot.cdp = devtools.sendParked(entry.id, call) orelse 0,
            .fail => |call| {
                devtools.refuseParked(entry.id, call, no_frame_error);
                shrink(s, entry, now);
            },
            .shrink => {
                devtools.giveUp(s.shot.cdp, no_answer_error);
                shrink(s, entry, now);
            },
            .finish => {
                if (entry.capture_size != null) {
                    entry.capture_size = null;
                    wasResized(entry);
                }
                emulation.unpin(entry);
                entry.capturing = false;
                const host = hostOf(entry) orelse continue;
                defer object.release(host);
                host.*.invalidate.?(host, c.PET_VIEW); // 버린 프레임 대신 지금 화면을 그린다
            },
        }
    }
}

const too_large_error = "{\"code\":-32000,\"message\":\"the screenshot would be too large (over 65 million pixels or 16384 pixels on a side) - use a smaller scale\"}";
const no_answer_error = "{\"code\":-32000,\"message\":\"the screenshot did not finish - the page navigated or stopped drawing while it was taken\"}";
const no_frame_error = "{\"code\":-32000,\"message\":\"the page did not draw a frame at the screenshot size\"}";

fn shrink(s: *Slot, entry: *registry_mod.Entry, now: i64) void {
    entry.capture_size = null;
    wasResized(entry);
    kick(s, entry, now);
}

fn hostOf(entry: *const registry_mod.Entry) ?[*c]c.cef_browser_host_t {
    const browser: [*c]c.cef_browser_t = @ptrCast(@alignCast(entry.handle));
    const host = browser.*.get_host.?(browser);
    return if (host == null) null else host;
}

fn wasResized(entry: *registry_mod.Entry) void {
    entry.painted_fits = false;
    const host = hostOf(entry) orelse return;
    defer object.release(host);
    host.*.was_resized.?(host);
}

/// 프레임 하나를 강제하는 1×1 스크린샷(maru 의 kick 과 같은 인자, 제 번호). 보내지 못하면 답이 오지 않은 것과 같다(시한).
fn kick(s: *Slot, entry: *const registry_mod.Entry, now: i64) void {
    const id = next_id;
    next_id = if (next_id + 1 >= plan.id_end) plan.id_base else next_id + 1;
    emulation.shotStarting(entry);
    s.shot.kicking(id, now);
    var buf: [256]u8 = undefined;
    const json = std.fmt.bufPrint(&buf, "{{\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}", .{ id, message.devtools_kick_method, message.devtools_kick_params }) catch unreachable;
    devtools.sendOwn(entry, json);
}
