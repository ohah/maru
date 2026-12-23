//! Chromium 이 띄우려는 macOS 인쇄 창을 창 없이 대신 답한다 — 「이 용지로, 이 PDF 파일에」. Objective-C 런타임을 직접 부른다.
//!
//! Chromium 의 인쇄(드라이버를 프로세스 안에서 부르는 길 — `app.zig` 가 고른다)는 `-[NSPrintPanel runModalWithPrintInfo:]` 로 사용자에게
//! 묻고, 확인이면 `printInfo` 를 읽어 그 용지로 문서를 그려 그 대상에 쓴다. 이 클래스의 두 메서드를 바꿔 묻지 않고 곧바로 답한다 — 그래서
//! `window.print()` 가 그리기가 끝날 때까지 페이지를 멈추는 것, iframe·팝업의 인쇄가 그 프레임을 그리는 것이 Chrome 그대로다(실측
//! 2026-12-23). 사용자에게 보이는 인쇄 창은 maru 가 그 PDF 로 띄운다.
//!
//! `-[NSAlert runModal]` 도 바꾼다: Chromium 은 인쇄가 실패하면 오류 창을 이것으로 띄우는데, 그 창은 sidecar 의 UI 스레드를 — 모든 웹 탭을 —
//! 세우고 종료도 막았다(실측). sidecar 는 창을 띄우지 않으므로 기록만 남기고 취소로 답한다.
//!
//! 하나라도 바꾸지 못하면 `install` 이 false 다 — 인쇄를 켜지 않는다(`preferences.zig`).

const std = @import("std");
const protocol = @import("web_sidecar_protocol");

const Size = protocol.print_rules.Size;
const Id = ?*anyopaque;
const Sel = ?*anyopaque;

extern fn objc_getClass(name: [*:0]const u8) Id;
extern fn sel_registerName(name: [*:0]const u8) Sel;
extern fn objc_msgSend() void;
extern fn class_getInstanceMethod(class: Id, selector: Sel) Id;
extern fn method_getTypeEncoding(method: Id) ?[*:0]const u8;
extern fn method_setImplementation(method: Id, imp: *const anyopaque) ?*const anyopaque;
extern fn PMSessionSetDestination(session: Id, settings: Id, destination: u16, format: Id, location: Id) i32;

const destination_file: u16 = 2; // kPMDestinationFile
const modal_ok: isize = 1; // NSModalResponseOK
const modal_cancel: isize = 0;

/// 어느 파일에 어떤 용지로 — null 이면 취소(그 인쇄는 없던 일이 된다).
pub const Answer = struct { path: [:0]const u8, paper: Size };
pub const Ask = *const fn (default: Size) ?Answer;

var ask_fn: ?Ask = null;
/// 마지막으로 답한 `NSPrintInfo`(+1) — Chromium 이 `runModalWithPrintInfo:` 뒤에 `printInfo` 로 읽는다.
var answered: Id = null;

fn msg0(receiver: Id, selector: [*:0]const u8) Id {
    const f: *const fn (Id, Sel) callconv(.c) Id = @ptrCast(&objc_msgSend);
    return f(receiver, sel_registerName(selector));
}

fn string(text: [:0]const u8) Id {
    const f: *const fn (Id, Sel, [*:0]const u8) callconv(.c) Id = @ptrCast(&objc_msgSend);
    return f(objc_getClass("NSString"), sel_registerName("stringWithUTF8String:"), text.ptr);
}

/// 두 메서드를 바꾼다. 브라우저를 만들기 전에 한 번.
pub fn install(ask: Ask) bool {
    ask_fn = ask;
    const panel = objc_getClass("NSPrintPanel");
    const alert = objc_getClass("NSAlert");
    // 모양이 다르면(미래의 macOS) 건드리지 않는다 — 셋 다 확인한 뒤에 바꾼다.
    const run = method(panel, "runModalWithPrintInfo:", 'q') orelse return false;
    const info = method(panel, "printInfo", '@') orelse return false;
    const alert_run = method(alert, "runModal", 'q') orelse return false;
    _ = method_setImplementation(run, @ptrCast(&runModalWithPrintInfo));
    _ = method_setImplementation(info, @ptrCast(&printInfo));
    _ = method_setImplementation(alert_run, @ptrCast(&alertRunModal));
    return true;
}

fn method(class: Id, selector: [*:0]const u8, returns: u8) Id {
    if (class == null) return null;
    const found = class_getInstanceMethod(class, sel_registerName(selector)) orelse return null;
    const types = method_getTypeEncoding(found) orelse return null;
    return if (types[0] == returns) found else null;
}

fn runModalWithPrintInfo(_: Id, _: Sel, info: Id) callconv(.c) isize {
    const ask = ask_fn orelse return modal_cancel;
    if (info == null) return modal_cancel;
    const get: *const fn (Id, Sel) callconv(.c) Size2 = @ptrCast(&objc_msgSend);
    const size = get(info, sel_registerName("paperSize"));
    const answer = ask(.{ .w = size.w, .h = size.h }) orelse return modal_cancel;
    if (answer.paper.w != size.w or answer.paper.h != size.h) {
        const set: *const fn (Id, Sel, Size2) callconv(.c) void = @ptrCast(&objc_msgSend);
        set(info, sel_registerName("setPaperSize:"), .{ .w = answer.paper.w, .h = answer.paper.h });
    }
    const make: *const fn (Id, Sel, Id) callconv(.c) Id = @ptrCast(&objc_msgSend);
    const url = make(objc_getClass("NSURL"), sel_registerName("fileURLWithPath:"), string(answer.path));
    if (url == null) return modal_cancel;
    const status = PMSessionSetDestination(msg0(info, "PMPrintSession"), msg0(info, "PMPrintSettings"), destination_file, string("application/pdf"), url);
    if (status != 0) {
        std.debug.print("maru-web-host: cannot print to a file ({d})\n", .{status});
        return modal_cancel;
    }
    _ = msg0(info, "retain");
    if (answered != null) _ = msg0(answered, "release");
    answered = info;
    return modal_ok;
}

/// NSSize — arm64 는 d0·d1, x86_64 는 xmm0·xmm1 로 오간다(C ABI 의 double 둘짜리 구조체).
const Size2 = extern struct { w: f64, h: f64 };

fn printInfo(_: Id, _: Sel) callconv(.c) Id {
    return answered;
}

fn alertRunModal(alert: Id, _: Sel) callconv(.c) isize {
    const text = msg0(alert, "messageText");
    const utf8: *const fn (Id, Sel) callconv(.c) ?[*:0]const u8 = @ptrCast(&objc_msgSend);
    const words: []const u8 = if (text != null) if (utf8(text, sel_registerName("UTF8String"))) |z| std.mem.span(z) else "" else "";
    std.debug.print("maru-web-host: suppressed a native alert: {s}\n", .{words[0..@min(words.len, 200)]});
    return modal_cancel;
}
