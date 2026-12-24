//! 「동영상 프레임 복사」 판정(wire 35) — 진짜 `maru-web-host`. 동영상은 페이지에서 녹화한다(왼쪽 빨강·오른쪽 파랑). 복사된 그림은 페이지에 다시 넣어 크기와 색을 읽는다.
//!
//!   frame-same      같은 출처(blob:)의 동영상 — 스크롤한 페이지에서도 화면에 작게 보이는 동영상이 제 크기의 PNG 로 복사된다
//!   frame-other     다른 출처의 동영상 — 화면에 보이는 크기로 복사되고, 재생 단추는 찍히지 않고, 복사한 뒤 단추가 돌아온다
//!   frame-iframe    같은 출처 iframe 안 — 두 길 모두 그 동영상만 담는다
//!   frame-cross     다른 사이트 iframe 안 — 메뉴에서 꺼져 있고, 청해도 클립보드는 그대로다
//!   frame-large     4K 프레임을 복사하는 동안 다른 탭이 멈추지 않는다

const std = @import("std");
const protocol = @import("web_sidecar_protocol");
const pasteboard = @import("web_sidecar_pasteboard");
const os = @import("os.zig");
const http = @import("http.zig");
const Host = @import("host.zig").Host;
const browsers_check = @import("browsers_check.zig");
const Seat = @import("devtools_ui_check.zig").Seat;

pub const Report = *const fn (ok: bool, name: []const u8, detail: []const u8) void;

const page_tab: u64 = 51;
const other_tab: u64 = 52;
const board = "maru.judge.frame";
const gpa = std.heap.c_allocator;
const size: protocol.message.ViewSize = .{ .width = 900, .height = 600, .scale = 1 };

/// 녹화 — `rec` 에 바이트, `blob` 에 주소. `place(부모 문서, 주소, 왼쪽, 위)` 는 320 폭의 동영상을 놓고 멈춘 첫 그림까지 기다린다.
const setup_js =
    \\(async function(){var c=document.createElement('canvas');c.width=640;c.height=360;var x=c.getContext('2d');
    \\function draw(){x.fillStyle='rgb(200,40,60)';x.fillRect(0,0,320,360);x.fillStyle='rgb(40,60,200)';x.fillRect(320,0,320,360)}draw();
    \\var t=setInterval(draw,40),r=new MediaRecorder(c.captureStream(25),{mimeType:'video/webm',videoBitsPerSecond:4000000}),p=[];r.ondataavailable=function(e){p.push(e.data)};
    \\r.start();await new Promise(function(d){setTimeout(d,900)});var done=new Promise(function(d){r.onstop=d});r.stop();await done;clearInterval(t);
    \\var b=new Blob(p,{type:'video/webm'});window.rec=new Uint8Array(await b.arrayBuffer());window.blob=URL.createObjectURL(b);
    \\window.place=async function(doc,src,l,t){doc.querySelectorAll('video').forEach(function(v){v.remove()});var v=doc.createElement('video');v.muted=true;v.controls=true;
    \\v.style.cssText='position:absolute;left:'+l+'px;top:'+t+'px;width:320px;height:200px;background:#0f0';v.src=src;doc.body.appendChild(v);window.v=v;
    \\await v.play();await new Promise(function(d){setTimeout(d,300)});v.pause();return 'ok'};
    \\document.body.innerHTML='';document.body.style.cssText='margin:0;height:3000px;background:#fff';return String(window.rec.length)})()
;
/// 클립보드의 그림 — 「폭x높이 왼쪽색 오른쪽색 아래가운데색」(색은 r·g·b 를 8 단계로 어림한 글자).
const read_js =
    \\(async function(b){var i=await createImageBitmap(await (await fetch('data:image/png;base64,'+b)).blob()),c=new OffscreenCanvas(i.width,i.height),x=c.getContext('2d');x.drawImage(i,0,0);
    \\function at(px,py){var d=x.getImageData(px,py,1,1).data;return d[0]>150&&d[1]<90&&d[2]<110?'R':d[2]>150&&d[0]<90&&d[1]<110?'B':'?'+[d[0],d[1],d[2]]}
    \\var w=i.width,h=i.height;return w+'x'+h+' '+at(w>>2,h>>1)+at(3*w>>2,h>>1)+at(w>>2,h-8)+at(3*w>>2,h-8)+at(3,3)})
;

fn copied(s: *Seat, out: []u8) []const u8 {
    const png = pasteboardPng() orelse return "없음";
    defer gpa.free(png);
    const enc = std.base64.standard.Encoder;
    const text = gpa.alloc(u8, enc.calcSize(png.len)) catch return "";
    defer gpa.free(text);
    const code = std.fmt.allocPrint(gpa, "{s}(\"{s}\")", .{ read_js, enc.encode(text, png) }) catch return "";
    defer gpa.free(code);
    return s.run(other_tab, code, out, 8_000) orelse "읽지 못함";
}

fn pasteboardPng() ?[]u8 {
    const len = pasteboard.dataLength(board, "public.png");
    if (len == 0) return null;
    const buf = gpa.alloc(u8, len) catch return null;
    if (pasteboard.readData(board, "public.png", buf) == len) return buf;
    gpa.free(buf);
    return null;
}

fn rightClick(s: *Seat, x: i32, y: i32) !bool {
    const before = s.menu;
    try s.press(page_tab, .right, .{ .x = x, .y = y });
    const deadline = os.nowMs() + 3_000;
    while (os.nowMs() < deadline and s.menu == before) s.pump(20);
    return s.menu != before;
}

fn pick(s: *Seat) !void {
    try s.host.send(.{ .context_menu_command = .{ .browser = page_tab, .menu = s.menu, .command = .copy_media_frame } });
}

/// 우클릭해 고르고, 클립보드가 바뀔 때까지.
fn copyAt(s: *Seat, x: i32, y: i32) !bool {
    if (!try rightClick(s, x, y) or !s.menu_flags.media_frame) return false;
    const before = pasteboard.changeCount(board);
    try pick(s);
    const deadline = os.nowMs() + 8_000;
    while (os.nowMs() < deadline and !arrived(before)) s.pump(20);
    return arrived(before);
}

/// 새 그림이 들어왔는가 — 쓰는 쪽은 비운 뒤 채우므로 바뀐 것만 보면 빈 순간을 읽는다.
fn arrived(before: isize) bool {
    return pasteboard.changeCount(board) != before and pasteboard.dataLength(board, "public.png") != 0;
}

pub fn run(report: Report, host_path: [:0]const u8, profile_dir: []const u8, port: u16) !void {
    var detail: [600]u8 = undefined;
    var u: [128]u8 = undefined;
    var t: [900]u8 = undefined;
    var c1: [128]u8 = undefined;
    var c2: [128]u8 = undefined;
    var arg_buf: [1100]u8 = undefined;
    var log_buf: [1100]u8 = undefined;
    const log_path = try std.fmt.bufPrintSentinel(&log_buf, "{s}.log", .{profile_dir}, 0);
    defer pasteboard.dispose(board);
    var host = try Host.spawnWith(host_path, try std.fmt.bufPrintSentinel(&arg_buf, "--profile-dir={s}", .{profile_dir}, 0), log_path, &.{"MARU_WEB_TEST_PASTEBOARD=" ++ board});
    defer {
        host.send(.shutdown) catch {};
        _ = host.wait(15_000);
    }
    try browsers_check.handshake(&host);
    var s: Seat = .{ .host = &host, .port = port };
    try host.send(.{ .create_browser = .{ .browser = page_tab, .size = size, .hidden = false, .url = try s.url(&u, "127.0.0.1", "second") } });
    try host.send(.{ .create_browser = .{ .browser = other_tab, .size = size, .hidden = false, .url = try s.url(&u, "127.0.0.1", "second") } });
    if (!s.untilTitle(0, "du second") or !s.untilTitle(1, "du second")) return error.PageNotReady;
    const total = std.fmt.parseInt(usize, s.run(page_tab, setup_js, &t, 10_000) orelse "0", 10) catch 0;
    var video: std.ArrayList(u8) = .empty;
    defer video.deinit(gpa);
    while (video.items.len < total) {
        var e: [160]u8 = undefined;
        const part = s.eval(page_tab, try std.fmt.bufPrint(&e, "btoa(String.fromCharCode.apply(null,rec.subarray({d},{d})))", .{ video.items.len, video.items.len + 600 }), &t, 3_000) orelse return error.NoVideo;
        const dec = std.base64.standard.Decoder;
        try dec.decode(try video.addManyAsSlice(gpa, try dec.calcSizeForSlice(part)), part);
    }
    if (total == 0) return error.NoVideo;
    http.video = video.items;
    defer http.video = "";

    // 같은 출처 — 300 px 스크롤한 페이지, 화면의 100,100 에 320×200(위아래 10 px 는 빈 띠).
    _ = s.run(page_tab, "place(document,blob,100,400).then(function(r){scrollTo(0,300);return r})", &t, 8_000);
    s.pump(300);
    const same = try copyAt(&s, 260, 200);
    const same_png = copied(&s, &c1);
    report(same and std.mem.eql(u8, same_png, "640x360 RBRBR"), "frame-same", same_png);

    // 다른 출처.
    const remote = try std.fmt.bufPrint(&c2, "http://localhost:{d}/vid.webm", .{port});
    var code: [300]u8 = undefined;
    _ = s.run(page_tab, try std.fmt.bufPrint(&code, "place(document,'{s}',100,400)", .{remote}), &t, 8_000);
    s.pump(300);
    const other = try copyAt(&s, 260, 200);
    s.pump(300);
    const other_png = copied(&s, &c1);
    const controls = std.mem.eql(u8, s.eval(page_tab, "String(v.controls)", &t, 3_000) orelse "", "true");
    report(other and std.mem.eql(u8, other_png, "320x180 RBRBR") and controls, "frame-other", std.fmt.bufPrint(&detail, "{s} · 단추 돌아옴 {}", .{ other_png, controls }) catch "");

    // 같은 출처 iframe(테두리 5) 안 — 두 길.
    _ = s.run(page_tab, "(async function(){document.querySelectorAll('video').forEach(function(v){v.remove()});scrollTo(0,0);var f=document.createElement('iframe');f.style.cssText='position:absolute;left:50px;top:40px;width:500px;height:400px;border:5px solid #888';f.src='/du?k=second';document.body.appendChild(f);await new Promise(function(d){f.onload=d});f.contentDocument.body.innerHTML='';window.f=f;return await place(f.contentDocument,blob,60,80)})()", &t, 8_000);
    s.pump(300);
    const inner = try copyAt(&s, 270, 220);
    const inner_ok = inner and std.mem.eql(u8, copied(&s, &c1), "640x360 RBRBR");
    _ = s.run(page_tab, try std.fmt.bufPrint(&code, "place(f.contentDocument,'{s}',60,80)", .{remote}), &t, 8_000);
    s.pump(300);
    const inner_other = try copyAt(&s, 270, 220);
    s.pump(200);
    const inner_png = copied(&s, &c1);
    report(inner_ok and inner_other and std.mem.eql(u8, inner_png, "320x180 RBRBR"), "frame-iframe", std.fmt.bufPrint(&detail, "같은 출처 {} · 다른 출처 {s}", .{ inner_ok, inner_png }) catch "");

    // 다른 사이트 iframe — 동영상 문서 그대로.
    _ = s.run(page_tab, try std.fmt.bufPrint(&code, "(async function(){{f.src='{s}';await new Promise(function(d){{f.onload=d}});return 'ok'}})()", .{remote}), &t, 8_000);
    s.pump(700);
    const menu = try rightClick(&s, 300, 240);
    const video_menu = s.menu_flags.media_video;
    const off = !s.menu_flags.media_frame;
    const before = pasteboard.changeCount(board);
    try pick(&s);
    s.pump(700);
    report(menu and video_menu and off and pasteboard.changeCount(board) == before, "frame-cross", std.fmt.bufPrint(&detail, "동영상 메뉴 {} · 꺼짐 {} · 클립보드 그대로 {}", .{ video_menu, off, pasteboard.changeCount(board) == before }) catch "");

    // 4K — 잡음 그림이라 PNG 가 크다. 고른 뒤 다른 탭에 계속 물어 가장 긴 답을 잰다.
    _ = s.run(page_tab, "(async function(){f.remove();var c=document.createElement('canvas');c.width=3840;c.height=2160;var x=c.getContext('2d'),d=x.createImageData(3840,2160),a=new Uint32Array(d.data.buffer);for(var i=0;i<a.length;i++)a[i]=0xff000000|(Math.random()*0xffffff);x.putImageData(d,0,0);var v=document.createElement('video');v.muted=true;v.style.cssText='position:absolute;left:100px;top:100px;width:320px;height:180px';v.srcObject=c.captureStream(0);document.body.appendChild(v);v.srcObject.getVideoTracks()[0].requestFrame();await v.play();v.pause();return 'ok'})()", &t, 15_000);
    s.pump(500);
    const large_menu = try rightClick(&s, 260, 190);
    const count = pasteboard.changeCount(board);
    const began = os.nowMs();
    if (large_menu) try pick(&s);
    var slowest: i64 = 0;
    while (os.nowMs() - began < 15_000 and !arrived(count)) {
        const asked = os.nowMs();
        _ = s.eval(other_tab, "'1'", &t, 5_000);
        slowest = @max(slowest, os.nowMs() - asked);
    }
    const took = os.nowMs() - began;
    const png = pasteboardPng();
    defer if (png) |p| gpa.free(p);
    const bytes: usize = if (png) |p| p.len else 0;
    const right_size = bytes > 24 and std.mem.readInt(u32, png.?[16..20], .big) == 3840 and std.mem.readInt(u32, png.?[20..24], .big) == 2160;
    report(large_menu and right_size and slowest < 400, "frame-large", std.fmt.bufPrint(&detail, "3840×2160 {} · {d} MB · {d} ms · 그동안 다른 탭의 가장 긴 답 {d} ms", .{ right_size, bytes / 1_000_000, took, slowest }) catch "");
}
