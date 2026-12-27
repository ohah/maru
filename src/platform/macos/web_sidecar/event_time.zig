//! 넣는 입력의 시각 — CEF(macOS)는 `send_mouse_*`·`send_key_event` 로 넣은 입력의 시각을 인자로 받지 않고 `[NSApp currentEvent]` 의
//! `timestamp` 에서 읽는다(`browser_platform_delegate_native_mac.mm` 의 `currentEventTimestamp`). 이 프로세스의 입력은 NSEvent 가 아니라
//! 파이프로 오므로 그 값은 0 이거나(이벤트를 받은 적이 없다) **마지막으로 처리한 상관없는 이벤트**(화면 구성·활성화 등)의 것이다.
//!
//! 낡은 시각은 페이지를 죽인다: 누름이 주소를 바꾸고(`history.pushState`) 화면을 다시 그리면 Chromium 156 의 soft navigation 측정이
//! 「누른 시각 > 문서를 연 시각」 을 `CHECK` 하고(`SoftNavigationHeuristics::ReportSoftNavigationToMetrics`), 문서가 그 낡은 이벤트보다
//! 나중에 열렸으면 렌더러가 스스로 끝난다(2026-12-28 Slack — 크래시 보고 다섯). 0 이면 그 측정을 건너뛰어 살아남아 늘 나지는 않는다.
//! 측정을 끄는 기능 스위치는 없다. 페이지가 보는 `event.timeStamp` 도 같은 값이라 함께 틀렸다.
//!
//! 그래서 입력을 넣는 동안만 `currentEvent` 가 지금 시각의 이벤트를 답하게 한다. 그 밖에는 원래 구현의 답 그대로다. UI 스레드에서만 쓴다.

const std = @import("std");
const net_body = @import("net_body.zig");

const Id = ?*anyopaque;
const Sel = ?*anyopaque;
const Point = extern struct { x: f64 = 0, y: f64 = 0 };

extern fn objc_getClass(name: [*:0]const u8) Id;
extern fn object_getClass(object: Id) Id;
extern fn sel_registerName(name: [*:0]const u8) Sel;
extern fn objc_msgSend() void;
extern fn class_getInstanceMethod(class: Id, selector: Sel) Id;
extern fn method_getImplementation(method: Id) ?*const anyopaque;
extern fn method_setImplementation(method: Id, imp: *const anyopaque) ?*const anyopaque;
extern fn objc_autoreleasePoolPush() ?*anyopaque;
extern fn objc_autoreleasePoolPop(pool: ?*anyopaque) void;

const CurrentEvent = *const fn (Id, Sel) callconv(.c) Id;

const application_defined: usize = 15; // NSEventTypeApplicationDefined

var original: ?CurrentEvent = null;
/// 지금 넣고 있는 입력의 이벤트(`Scope` 안에서만).
var injecting: Id = null;

/// CEF 를 초기화한 뒤(NSApp 이 선 뒤) 한 번. 못 바꾸면 false — 입력은 예전처럼 들어간다.
pub fn install() bool {
    const get: CurrentEvent = @ptrCast(&objc_msgSend);
    const app = get(objc_getClass("NSApplication"), sel_registerName("sharedApplication")) orelse return false;
    const method = class_getInstanceMethod(object_getClass(app), sel_registerName("currentEvent")) orelse return false;
    original = @ptrCast(@alignCast(method_getImplementation(method) orelse return false));
    _ = method_setImplementation(method, @ptrCast(&currentEvent));
    if (std.c.getenv(test_stale_env) != null) postStaleEvent(app);
    return true;
}

/// 판정자 전용(`input-time`): 켜질 때의 이벤트 하나를 AppKit 줄에 넣어, 뒤에 열린 문서보다 낡은 `currentEvent` 를 만든다 — 제품에서는 화면 구성
/// 바뀜 같은 이벤트가 하는 일이다. 이것 없이는 `currentEvent` 가 비어 마우스 쪽의 틀림이 드러나지 않는다(실측).
const test_stale_env = "MARU_WEB_TEST_STALE_EVENT";

fn postStaleEvent(app: Id) void {
    const pool = objc_autoreleasePoolPush();
    defer objc_autoreleasePoolPop(pool);
    const post: *const fn (Id, Sel, Id, u8) callconv(.c) void = @ptrCast(&objc_msgSend);
    post(app, sel_registerName("postEvent:atStart:"), eventNow(), 0);
}

fn currentEvent(self: Id, selector: Sel) callconv(.c) Id {
    if (injecting) |event| return event;
    return original.?(self, selector);
}

/// 입력 하나를 넣는 동안. CEF 는 UI 스레드의 `send_*` 안에서 바로 시각을 읽는다.
pub const Scope = struct {
    pool: ?*anyopaque,

    pub fn begin() Scope {
        const pool = objc_autoreleasePoolPush();
        injecting = if (original == null) null else eventNow();
        return .{ .pool = pool };
    }

    pub fn end(self: Scope) void {
        injecting = null;
        objc_autoreleasePoolPop(self.pool);
    }
};

/// 시각만 뜻이 있는 지금의 이벤트(autorelease). `NSEvent.timestamp` 는 깨어 있던 초 — Chromium 의 TimeTicks 와 같은 mach 시계다.
fn eventNow() Id {
    const seconds = @as(f64, @floatFromInt(net_body.machUs())) / 1_000_000;
    const make: *const fn (Id, Sel, usize, Point, usize, f64, isize, Id, c_short, isize, isize) callconv(.c) Id = @ptrCast(&objc_msgSend);
    return make(objc_getClass("NSEvent"), sel_registerName("otherEventWithType:location:modifierFlags:timestamp:windowNumber:context:subtype:data1:data2:"), application_defined, .{}, 0, seconds, 0, null, 0, 0, 0);
}
