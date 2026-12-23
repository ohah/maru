//! 인쇄(wire 32) 판정 — 진짜 `maru-web-host` 가 페이지를 PDF 로 만들어 `print_ready` 로 알리는가. 판정자가 **maru 역할**로 `print` 를 보내거나 페이지의
//! 단추를 누르고, 알림이 가리키는 `<프로필>/print/<번호>.pdf` 의 글·용지·쪽 수를 읽고 지운다. 페이지는 `http.zig` 의 `/pr?k=…`.
//!
//!   print-swap         본문을 영수증으로 바꾸고 `print()` 뒤 곧바로 되돌리는 페이지 — PDF 에는 영수증만 있다
//!   print-iframe       숨은 iframe 에 쓰고 `print()` 뒤 곧바로 없애는 페이지 — iframe 의 글만
//!   print-popup        팝업에 쓰고 `print()` 뒤 곧바로 닫는 페이지 — 팝업의 글, 알림은 팝업을 연 탭으로
//!   print-cross-origin 다른 출처의 iframe 이 스스로 부른 `print()` — 그 iframe 의 글
//!   print-events       `beforeprint` 가 바꾼 글이 찍히고 `afterprint` 가 뒤에 온다
//!   print-paper        `@page` — 가로 A4 는 842×595, 라벨 80×200 mm 는 227×567, 화면 전용 매체의 `@page` 는 보지 않는다
//!   print-command      maru 의 `print`(⌘P·메뉴) — 여러 쪽, 그 문서의 `@page` 용지(letter)로
//!   print-key          페이지가 쓰지 않은 ⌘P 는 인쇄, 페이지가 막은 ⌘P 는 인쇄하지 않는다
//!   print-exec         `document.execCommand('print')`(표시 없이 온다) — 방금 누른 그 탭의 것
//!   print-hidden-tab   다른 탭이 인쇄해도 알림은 그 탭으로(두 탭이 동시에)
//!   print-spam         입력 없이 200 ms 마다 부르는 페이지 — Chromium 이 띄엄띄엄 받아 6 초에 세 번까지다(이 제한은 Chromium 것이다 — 바뀌면 알게)
//!   print-loop         누른 뒤 3 초 동안 쉬지 않고 부르는 페이지 — 받은 것은 모두 끝나고(못 만들었다는 알림 0), 그 뒤의 인쇄도 곧 된다
//!   print-pdf-tab      PDF 를 연 탭 — 원본 PDF 의 쪽 수대로
//!   print-quiet        그동안 host 의 창 0 개·오류 창 0 번, 남은 파일 0 개, 종료 0

const std = @import("std");
const protocol = @import("web_sidecar_protocol");
const os = @import("os.zig");
const http = @import("http.zig");
const windows = @import("windows.zig");
const Host = @import("host.zig").Host;
const browsers_check = @import("browsers_check.zig");

pub const Report = *const fn (ok: bool, name: []const u8, detail: []const u8) void;

const main_tab: u64 = 41;
const other_tab: u64 = 42;
const popup_tab: u64 = 43;
const wait_ms = 15_000;
const ready_ms = 10_000;
const button = protocol.message.Point{ .x = 100, .y = 30 };
const blank = protocol.message.Point{ .x = 700, .y = 550 };

const Id = ?*anyopaque;
const CGRect = extern struct { x: f64, y: f64, w: f64, h: f64 };
extern fn objc_getClass(name: [*:0]const u8) Id;
extern fn sel_registerName(name: [*:0]const u8) Id;
extern fn objc_msgSend() void;
extern fn CFURLCreateFromFileSystemRepresentation(allocator: Id, bytes: [*]const u8, len: isize, directory: u8) Id;
extern fn CFRelease(value: Id) void;
extern fn CGPDFDocumentCreateWithURL(url: Id) Id;
extern fn CGPDFDocumentGetNumberOfPages(document: Id) usize;
extern fn CGPDFDocumentGetPage(document: Id, number: usize) Id;
extern fn CGPDFPageGetBoxRect(page: Id, box: c_int) CGRect;
extern fn CGPDFDocumentRelease(document: Id) void;

fn msg(receiver: Id, name: [*:0]const u8) Id {
    const f: *const fn (Id, Id) callconv(.c) Id = @ptrCast(&objc_msgSend);
    return f(receiver, sel_registerName(name));
}

fn msg1(receiver: Id, name: [*:0]const u8, arg: Id) Id {
    const f: *const fn (Id, Id, Id) callconv(.c) Id = @ptrCast(&objc_msgSend);
    return f(receiver, sel_registerName(name), arg);
}

const Pdf = struct {
    pages: usize = 0,
    w: f64 = 0,
    h: f64 = 0,
    text_buf: [4096]u8 = undefined,
    text_len: usize = 0,

    fn text(self: *const Pdf) []const u8 {
        return self.text_buf[0..self.text_len];
    }

    fn has(self: *const Pdf, want: []const u8) bool {
        return std.mem.indexOf(u8, self.text(), want) != null;
    }

    fn sized(self: *const Pdf, w: f64, h: f64) bool {
        return @abs(self.w - w) < 1.5 and @abs(self.h - h) < 1.5;
    }

    fn read(path: [:0]const u8) Pdf {
        var out: Pdf = .{};
        const url = CFURLCreateFromFileSystemRepresentation(null, path.ptr, @intCast(path.len), 0) orelse return out;
        defer CFRelease(url);
        const doc = CGPDFDocumentCreateWithURL(url) orelse return out;
        defer CGPDFDocumentRelease(doc);
        out.pages = CGPDFDocumentGetNumberOfPages(doc);
        if (out.pages > 0) {
            const r = CGPDFPageGetBoxRect(CGPDFDocumentGetPage(doc, 1), 0);
            out.w = r.w;
            out.h = r.h;
        }
        _ = std.c.dlopen("/System/Library/Frameworks/PDFKit.framework/PDFKit", .{ .NOW = true }) orelse return out;
        const pool = msg(msg(objc_getClass("NSAutoreleasePool"), "alloc"), "init");
        defer _ = msg(pool, "drain");
        const kit = msg1(msg(objc_getClass("PDFDocument"), "alloc"), "initWithURL:", url) orelse return out;
        defer _ = msg(kit, "release");
        const string = msg(kit, "string") orelse return out;
        const utf8: *const fn (Id, Id) callconv(.c) ?[*:0]const u8 = @ptrCast(&objc_msgSend);
        const z = std.mem.span(utf8(string, sel_registerName("UTF8String")) orelse return out);
        out.text_len = @min(z.len, out.text_buf.len);
        @memcpy(out.text_buf[0..out.text_len], z[0..out.text_len]);
        return out;
    }
};

const Seat = struct {
    host: *Host,
    dir: []const u8,
    port: u16,
    ready: [64]protocol.message.PrintReady = undefined,
    ready_len: usize = 0,
    seen: usize = 0,
    title_buf: [96]u8 = undefined,
    title_len: usize = 0,
    popups: usize = 0,

    fn step(self: *Seat) void {
        const message = (self.host.next(20) catch null) orelse return;
        switch (message) {
            .print_ready => |v| if (self.ready_len < self.ready.len) {
                self.ready[self.ready_len] = v;
                self.ready_len += 1;
            },
            .title_changed => |v| if (v.browser == main_tab) {
                self.title_len = @min(v.text.len, self.title_buf.len);
                @memcpy(self.title_buf[0..self.title_len], v.text[0..self.title_len]);
            },
            .popup_created => self.popups += 1,
            else => {},
        }
    }

    fn pump(self: *Seat, ms: u32) void {
        const deadline = os.nowMs() + ms;
        while (os.nowMs() < deadline) self.step();
    }

    fn title(self: *const Seat) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    fn untilTitle(self: *Seat, want: []const u8, ms: u32) bool {
        const deadline = os.nowMs() + ms;
        while (os.nowMs() < deadline) {
            if (std.mem.startsWith(u8, self.title(), want)) return true;
            self.step();
        }
        return false;
    }

    /// 다음 알림 — 이미 온 것부터 차례로.
    fn next(self: *Seat, ms: u32) ?protocol.message.PrintReady {
        const deadline = os.nowMs() + ms;
        while (self.seen == self.ready_len) {
            if (os.nowMs() >= deadline) return null;
            self.step();
        }
        self.seen += 1;
        return self.ready[self.seen - 1];
    }

    fn click(self: *Seat, browser: u64, point: protocol.message.Point) !void {
        try self.host.send(.{ .mouse = .{ .browser = browser, .kind = .move, .point = point } });
        try self.host.send(.{ .mouse = .{ .browser = browser, .kind = .down, .button = .left, .point = point, .modifiers = .{ .left_button = true }, .click_count = 1 } });
        try self.host.send(.{ .mouse = .{ .browser = browser, .kind = .up, .button = .left, .point = point, .click_count = 1 } });
    }

    fn key(self: *Seat, browser: u64) !void {
        var k: protocol.message.Key = .{ .browser = browser, .kind = .raw_down, .modifiers = .{ .command = true }, .windows_key_code = 'P', .native_key_code = 35, .character = 'p', .unmodified_character = 'p' };
        try self.host.send(.{ .key = k });
        k.kind = .up;
        try self.host.send(.{ .key = k });
    }

    /// `/pr?k=<kind>` 를 열고 준비를 기다린다.
    fn open(self: *Seat, kind: []const u8) !void {
        var u: [128]u8 = undefined;
        self.title_len = 0;
        try self.host.send(.{ .navigate = .{ .browser = main_tab, .url = try std.fmt.bufPrint(&u, "http://127.0.0.1:{d}/pr?k={s}", .{ self.port, kind }) } });
        if (!self.untilTitle("ready", wait_ms)) return error.PageNotReady;
        self.pump(150);
    }

    fn path(self: *const Seat, buf: []u8, job: u32) [:0]const u8 {
        return std.fmt.bufPrintSentinel(buf, "{s}/{d}.pdf", .{ self.dir, job }, 0) catch unreachable;
    }

    /// 알림의 PDF 를 읽고 지운다.
    fn collect(self: *const Seat, ready: ?protocol.message.PrintReady) Pdf {
        const r = ready orelse return .{};
        if (r.job == 0) return .{};
        var buf: [1200]u8 = undefined;
        const p = self.path(&buf, r.job);
        const pdf = Pdf.read(p);
        _ = std.c.unlink(p);
        return pdf;
    }

    /// 열고 단추를 누른 뒤의 PDF. `from` 은 알림의 탭.
    fn pressed(self: *Seat, kind: []const u8, from: *u64) !Pdf {
        try self.open(kind);
        if (std.mem.eql(u8, kind, "xo") and !self.untilTitle("ready up", wait_ms)) return error.PageNotReady; // 다른 출처의 iframe 이 떴다
        try self.click(main_tab, button);
        const r = self.next(ready_ms);
        from.* = if (r) |v| v.browser else 0;
        _ = self.untilTitle("done", 3_000);
        return self.collect(r);
    }
};

fn describe(buf: []u8, pdf: *const Pdf, title: []const u8) []const u8 {
    const text = pdf.text()[0..@min(pdf.text_len, 60)];
    var clean: [60]u8 = undefined;
    for (text, 0..) |ch, i| clean[i] = if (ch == '\n') ' ' else ch;
    return std.fmt.bufPrint(buf, "{d} 쪽 · {d:.0}×{d:.0} · 「{s}」 · 제목 {s}", .{ pdf.pages, pdf.w, pdf.h, clean[0..text.len], title }) catch "";
}

pub fn run(report: Report, host_path: [:0]const u8, profile_dir: []const u8, port: u16) !void {
    var detail: [512]u8 = undefined;
    var u: [128]u8 = undefined;
    var arg_buf: [1100]u8 = undefined;
    var dir_buf: [1100]u8 = undefined;
    var log_buf: [1100]u8 = undefined;
    const log_path = try std.fmt.bufPrintSentinel(&log_buf, "{s}.log", .{profile_dir}, 0);
    var host = try Host.spawnLogged(host_path, try std.fmt.bufPrintSentinel(&arg_buf, "--profile-dir={s}", .{profile_dir}, 0), log_path);
    var stopped = false;
    defer if (!stopped) {
        host.send(.shutdown) catch {};
        _ = host.wait(wait_ms);
    };
    try browsers_check.handshake(&host);
    var s: Seat = .{ .host = &host, .dir = try std.fmt.bufPrint(&dir_buf, "{s}/{s}", .{ profile_dir, protocol.message.PrintReady.dir_name }), .port = port };
    const size: protocol.message.ViewSize = .{ .width = 800, .height = 600, .scale = 2 };
    try host.send(.{ .create_browser = .{ .browser = main_tab, .size = size, .hidden = false, .url = browsers_check.url(&u, port, "/pr?k=long") } });
    if (!s.untilTitle("ready", wait_ms)) return error.PageNotReady;
    try host.send(.{ .set_focus = .{ .browser = main_tab, .value = true } });
    s.pump(400);
    try s.click(main_tab, blank); // 새 브라우저는 첫 입력을 잃을 수 있다
    s.pump(200);

    // maru 의 명령 — 여러 쪽, 이 문서의 @page(letter).
    try host.send(.{ .print = main_tab });
    try host.send(.{ .print = main_tab }); // 겹친 청은 한 번이다
    const command_ready = s.next(ready_ms);
    var pdf = s.collect(command_ready);
    const pages = pdf.pages;
    const twice = s.next(1_200);
    report(pdf.pages > 3 and pdf.sized(612, 792) and pdf.has("긴 문서의 끝") == false and pdf.has("LONG 1") and twice == null and command_ready.?.browser == main_tab, "print-command", describe(&detail, &pdf, s.title()));

    var from: u64 = 0;
    pdf = try s.pressed("swap", &from);
    report(pdf.pages == 1 and pdf.has("RECEIPT") and !pdf.has("ORIGINAL") and from == main_tab and std.mem.eql(u8, s.title(), "done ORIGINAL"), "print-swap", describe(&detail, &pdf, s.title()));

    pdf = try s.pressed("iframe", &from);
    report(pdf.pages == 1 and pdf.has("INVOICE") and !pdf.has("ORIGINAL") and from == main_tab and std.mem.startsWith(u8, s.title(), "done"), "print-iframe", describe(&detail, &pdf, s.title()));

    try host.send(.{ .popup_reserve = .{ .browser = popup_tab } });
    pdf = try s.pressed("popup", &from);
    report(pdf.pages == 1 and pdf.has("TICKET") and !pdf.has("ORIGINAL") and from == main_tab and s.popups == 1 and std.mem.startsWith(u8, s.title(), "done"), "print-popup", describe(&detail, &pdf, s.title()));

    pdf = try s.pressed("xo", &from);
    report(pdf.pages == 1 and pdf.has("OTHER SITE") and !pdf.has("ORIGINAL") and from == main_tab, "print-cross-origin", describe(&detail, &pdf, s.title()));

    pdf = try s.pressed("events", &from);
    report(pdf.has("BEFORE") and !pdf.has("ORIGINAL") and std.mem.eql(u8, s.title(), "done ba"), "print-events", describe(&detail, &pdf, s.title()));

    const land = try s.pressed("land", &from);
    const label = try s.pressed("label", &from);
    const screen = try s.pressed("screen", &from);
    const plain = @max(screen.w, screen.h) < 900 and screen.h > screen.w; // 이 Mac 의 기본 용지(세로)
    report(land.sized(842, 595) and label.sized(227, 567) and label.has("LABEL") and plain, "print-paper", std.fmt.bufPrint(&detail, "가로 A4 {d:.0}×{d:.0} · 라벨 {d:.0}×{d:.0} · 화면 전용 @page {d:.0}×{d:.0}", .{ land.w, land.h, label.w, label.h, screen.w, screen.h }) catch "");

    try s.open("swap");
    try s.key(main_tab);
    pdf = s.collect(s.next(ready_ms));
    const key_plain = pdf.has("ORIGINAL");
    try s.open("keep");
    try s.key(main_tab);
    const kept = s.untilTitle("done kept", 3_000);
    const key_ready = s.next(1_200);
    report(key_plain and kept and key_ready == null, "print-key", std.fmt.bufPrint(&detail, "안 쓴 ⌘P 가 인쇄 {} · 페이지가 막음 {} · 막은 뒤 알림 {}", .{ key_plain, kept, key_ready != null }) catch "");

    pdf = try s.pressed("exec", &from);
    report(pdf.has("ORIGINAL") and from == main_tab, "print-exec", describe(&detail, &pdf, s.title()));

    // 두 탭이 함께 — 다른 탭은 명령으로, 이 탭은 단추로.
    try host.send(.{ .create_browser = .{ .browser = other_tab, .size = size, .hidden = false, .url = browsers_check.url(&u, port, "/pr?k=second") } });
    s.pump(1_000);
    try s.open("swap");
    try host.send(.{ .print = other_tab });
    try s.click(main_tab, button);
    var right: u32 = 0;
    for (0..2) |_| {
        const r = s.next(ready_ms) orelse break;
        const one = s.collect(r);
        if (r.browser == other_tab and one.has("SECOND TAB")) right += 1;
        if (r.browser == main_tab and one.has("RECEIPT")) right += 1;
    }
    report(right == 2, "print-hidden-tab", std.fmt.bufPrint(&detail, "제 탭으로 온 것 {d}/2", .{right}) catch "");

    // 되풀이 — 입력 없이 200 ms 마다.
    var before = s.ready_len;
    try s.open("spam");
    const started = os.nowMs();
    while (os.nowMs() - started < 6_000) s.step();
    const spam_jobs = s.ready_len - before;
    const spam_title = s.title();
    const calls = std.fmt.parseInt(u32, spam_title[if (std.mem.lastIndexOfScalar(u8, spam_title, ' ')) |i| i + 1 else 0..], 10) catch 0;
    report(spam_jobs >= 1 and spam_jobs <= 3 and calls > 10, "print-spam", std.fmt.bufPrint(&detail, "6 초에 {d} 번(셋까지) · 부른 수 {d}", .{ spam_jobs, calls }) catch "");
    try s.open("loop");
    while (s.next(1_500)) |r| _ = s.collect(r);
    before = s.ready_len;
    try s.click(main_tab, button);
    _ = s.untilTitle("done", 8_000);
    s.pump(1_000);
    var made: usize = 0;
    var refused: usize = 0;
    while (s.seen < s.ready_len) {
        const r = s.next(0).?;
        if (r.job == 0) refused += 1 else if (s.collect(r).pages == 1) made += 1;
    }
    try host.send(.{ .print = main_tab });
    const again = s.collect(s.next(3_000));
    report(made >= 2 and refused == 0 and again.has("ORIGINAL"), "print-loop", std.fmt.bufPrint(&detail, "만든 것 {d} · 못 만든 것 {d} · 제목 {s} · 바로 뒤 인쇄 {d} 쪽", .{ made, refused, s.title(), again.pages }) catch "");

    // PDF 탭 — 위에서 만든 것과 같은 긴 문서를 다시 만들어 서버에 올린다.
    try s.open("long");
    try host.send(.{ .print = main_tab });
    if (s.next(ready_ms)) |r| {
        var buf: [1200]u8 = undefined;
        const p = s.path(&buf, r.job);
        http.print_pdf = readAll(p) orelse "";
        _ = std.c.unlink(p);
    }
    s.title_len = 0;
    try host.send(.{ .navigate = .{ .browser = main_tab, .url = browsers_check.url(&u, port, "/pr.pdf") } });
    s.pump(2_500);
    try host.send(.{ .print = main_tab });
    pdf = s.collect(s.next(ready_ms));
    report(pages > 3 and pdf.pages == pages and pdf.has("LONG 1"), "print-pdf-tab", describe(&detail, &pdf, s.title()));

    const shown = windows.ownedBy(host.pid);
    const left = files(s.dir);
    stopped = true;
    host.send(.shutdown) catch {};
    const code = host.wait(wait_ms);
    const log = readAll(log_path) orelse "";
    const alerts = std.mem.count(u8, log, "suppressed a native alert");
    report(shown == 0 and left == 0 and alerts == 0 and code == 0, "print-quiet", std.fmt.bufPrint(&detail, "host 창 {d} · 남은 파일 {d} · 오류 창 {d} · 종료 {?d}", .{ shown, left, alerts, code }) catch "");
}

fn files(dir: []const u8) usize {
    var buf: [1200]u8 = undefined;
    const d = std.c.opendir(std.fmt.bufPrintSentinel(&buf, "{s}", .{dir}, 0) catch return 999) orelse return 999;
    defer _ = std.c.closedir(d);
    var n: usize = 0;
    while (std.c.readdir(d)) |entry| {
        if (entry.name[0] != '.') n += 1;
    }
    return n;
}

pub fn readAll(path: [:0]const u8) ?[]const u8 {
    const fd = std.c.open(path, .{ .ACCMODE = .RDONLY });
    if (fd < 0) return null;
    defer _ = std.c.close(fd);
    const end = std.c.lseek(fd, 0, std.c.SEEK.END);
    if (end <= 0) return null;
    const out = std.heap.c_allocator.alloc(u8, @intCast(end)) catch return null;
    const n = std.c.pread(fd, out.ptr, out.len, 0);
    return if (n == end) out else null;
}
