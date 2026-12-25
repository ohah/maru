//! 스크린샷의 **내용** 판정(2026-12-25 — `--screenshot`). 크기만 보던 판정(`emu-screenshot-size`)은 모자란 곳을 같은 그림으로 되풀이해 채운
//! PNG 를 통과시켰다. 문서의 자리마다 색이 다른 바둑판을 찍어 PNG 를 풀고, 찍힌 색이 그 자리의 색인지 견준다.
const std = @import("std");
const protocol = @import("web_sidecar_protocol");
const emu = @import("emulation_check.zig");
const os = @import("os.zig");

const msg = protocol.message;
const Report = emu.Report;
const Run = emu.Run;

/// 바둑판 한 칸의 변(CSS px)과 문서의 크기. 칸의 색 = (열 × 8, 행 × 6, 128) — 가로로 되풀이돼도 세로로 되풀이돼도 틀린다.
const cell = 100;
pub const grid_html = "<!doctype html><title>grid</title><style>html,body{margin:0}canvas{display:block}::-webkit-scrollbar{display:none}</style><canvas id=c width=3000 height=4000></canvas><script>" ++
    "var x=document.getElementById('c').getContext('2d');for(var r=0;r<40;r++)for(var k=0;k<30;k++){x.fillStyle='rgb('+k*8+','+r*6+',128)';x.fillRect(k*100,r*100,100,100)}" ++
    "window.V=function(){return JSON.stringify({iw:innerWidth,ih:innerHeight,dpr:devicePixelRatio,sx:scrollX,sy:scrollY,rs:window.RS||0,vis:document.visibilityState})};addEventListener('resize',function(){window.RS=(window.RS||0)+1})</script>";

pub const Image = struct {
    width: u32,
    height: u32,
    /// RGB 만(알파는 버린다).
    rgb: []u8,

    fn at(self: Image, x: u32, y: u32) [3]u8 {
        const i = (@as(usize, y) * self.width + x) * 3;
        return self.rgb[i..][0..3].*;
    }
};

/// Chromium 이 내는 꼴(8 비트 RGB·RGBA, interlace 없음)만 푼다.
pub fn decodePng(gpa: std.mem.Allocator, png: []const u8) !Image {
    if (png.len < 33 or !std.mem.eql(u8, png[0..8], "\x89PNG\r\n\x1a\n")) return error.NotPng;
    const w = std.mem.readInt(u32, png[16..20], .big);
    const h = std.mem.readInt(u32, png[20..24], .big);
    const channels: usize = switch (png[25]) {
        2 => 3,
        6 => 4,
        else => return error.Unsupported,
    };
    if (png[24] != 8 or png[28] != 0) return error.Unsupported;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(gpa);
    var off: usize = 8;
    while (off + 12 <= png.len) {
        const n = std.mem.readInt(u32, png[off..][0..4], .big);
        if (off + 12 + n > png.len) return error.Truncated;
        if (std.mem.eql(u8, png[off + 4 ..][0..4], "IDAT")) try idat.appendSlice(gpa, png[off + 8 ..][0..n]);
        off += 12 + n;
    }
    const stride = w * channels;
    const raw = try gpa.alloc(u8, (stride + 1) * h);
    defer gpa.free(raw);
    var in: std.Io.Reader = .fixed(idat.items);
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    var inflate: std.compress.flate.Decompress = .init(&in, .zlib, window);
    try inflate.reader.readSliceAll(raw);
    const rgb = try gpa.alloc(u8, @as(usize, w) * h * 3);
    errdefer gpa.free(rgb);
    for (0..h) |y| {
        const line = raw[y * (stride + 1) + 1 ..][0..stride];
        const above: ?[]const u8 = if (y == 0) null else raw[(y - 1) * (stride + 1) + 1 ..][0..stride];
        for (line, 0..) |*b, i| {
            const left: i32 = if (i >= channels) line[i - channels] else 0;
            const up: i32 = if (above) |a| a[i] else 0;
            const corner: i32 = if (above != null and i >= channels) above.?[i - channels] else 0;
            const predicted: i32 = switch (raw[y * (stride + 1)]) {
                0 => 0,
                1 => left,
                2 => up,
                3 => @divFloor(left + up, 2),
                4 => blk: {
                    const p = left + up - corner;
                    const pl = @abs(p - left);
                    const pu = @abs(p - up);
                    const pc = @abs(p - corner);
                    break :blk if (pl <= pu and pl <= pc) left else if (pu <= pc) up else corner;
                },
                else => return error.BadFilter,
            };
            b.* +%= @intCast(predicted & 0xff);
        }
        for (0..w) |x| @memcpy(rgb[(y * w + x) * 3 ..][0..3], line[x * channels ..][0..3]);
    }
    return .{ .width = w, .height = h, .rgb = rgb };
}

/// 찍을 것: 문서 좌표의 사각형(CSS px)과 출력 배율. `clip` 이 거짓이면 clip 없이(보이는 화면 그대로).
const Shot = struct { x: f64, y: f64, w: f64, h: f64, scale: f64 = 1, dpr: f64, clip: bool = true };

const Verdict = struct { ok: bool, text: []const u8 };

fn paramsOf(s: Shot, buf: []u8) ![]const u8 {
    if (!s.clip) return "{\"format\":\"png\"}";
    return std.fmt.bufPrint(buf, "{{\"format\":\"png\",\"clip\":{{\"x\":{d},\"y\":{d},\"width\":{d},\"height\":{d},\"scale\":{d}}}}}", .{ s.x, s.y, s.w, s.h, s.scale });
}

/// 찍어서 견준다. 크기는 기대의 ±1 px, 색은 칸 가운데 쪽만(경계 8 CSS px 은 건너뛴다) ±3.
fn check(r: *Run, b: u64, s: Shot, out: []u8) !Verdict {
    var pb: [256]u8 = undefined;
    const st = try r.call(b, "Page.captureScreenshot", try paramsOf(s, &pb), 20_000);
    if (st == null or st.? != .ok) return .{ .ok = false, .text = try std.fmt.bufPrint(out, "답 {s} {s}", .{ if (st) |v| @tagName(v) else "timeout", r.result.items[0..@min(r.result.items.len, 200)] }) };
    return judge(r.gpa, r.result.items, s, out);
}

/// 답(`{"data":…}`)의 그림을 문서의 바둑판과 견준다.
fn judge(gpa: std.mem.Allocator, body: []const u8, s: Shot, out: []u8) !Verdict {
    const Body = struct { data: []const u8 };
    const parsed = try std.json.parseFromSlice(Body, gpa, body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const dec = std.base64.standard.Decoder;
    const png = try gpa.alloc(u8, try dec.calcSizeForSlice(parsed.value.data));
    defer gpa.free(png);
    try dec.decode(png, parsed.value.data);
    const img = try decodePng(gpa, png);
    defer gpa.free(img.rgb);
    const want_w = s.w * s.scale * s.dpr;
    const want_h = s.h * s.scale * s.dpr;
    const size_ok = @abs(@as(f64, @floatFromInt(img.width)) - want_w) <= 1.5 and @abs(@as(f64, @floatFromInt(img.height)) - want_h) <= 1.5;
    var wrong: u32 = 0;
    var seen: u32 = 0;
    var first: ?struct { x: u32, y: u32, got: [3]u8, want: [3]i32 } = null;
    const steps = 40;
    for (0..steps) |j| for (0..steps) |i| {
        const px: u32 = @intCast((i * 2 + 1) * img.width / (steps * 2));
        const py: u32 = @intCast((j * 2 + 1) * img.height / (steps * 2));
        const dx = s.x + (@as(f64, @floatFromInt(px)) + 0.5) / (s.scale * s.dpr);
        const dy = s.y + (@as(f64, @floatFromInt(py)) + 0.5) / (s.scale * s.dpr);
        const mx = @mod(dx, cell);
        const my = @mod(dy, cell);
        if (mx < 8 or mx > cell - 8 or my < 8 or my > cell - 8) continue;
        const want: [3]i32 = .{ @as(i32, @intFromFloat(dx / cell)) * 8, @as(i32, @intFromFloat(dy / cell)) * 6, 128 };
        const got = img.at(px, py);
        seen += 1;
        for (want, got) |a, g| if (@abs(a - @as(i32, g)) > 3) {
            wrong += 1;
            if (first == null) first = .{ .x = px, .y = py, .got = got, .want = want };
            break;
        };
    };
    var w: std.Io.Writer = .fixed(out);
    try w.print("png {d}×{d}(기대 {d}×{d}) 틀린 점 {d}/{d}", .{ img.width, img.height, want_w, want_h, wrong, seen });
    if (first) |f| try w.print(" 첫 틀린 점 ({d},{d}) 색 {any} 기대 {any}", .{ f.x, f.y, f.got, f.want });
    return .{ .ok = size_ok and wrong == 0 and seen > 100, .text = w.buffered() };
}

/// 찍고, 그림과 함께 페이지가 아무것도 못 봤는지도 본다 — viewport·배율·스크롤·resize 사건 수(`V()`)가 앞뒤로 같다.
fn say(report: Report, r: *Run, b: u64, name: []const u8, s: Shot) !void {
    var o: [400]u8 = undefined;
    var o2: [400]u8 = undefined;
    var d: [700]u8 = undefined;
    var full: [1600]u8 = undefined;
    const before = r.ev(b, "V()", &o);
    const t0 = os.nowMs();
    const v = check(r, b, s, &d) catch |err| Verdict{ .ok = false, .text = @errorName(err) };
    const took = os.nowMs() - t0;
    r.pump(300); // 되돌리기는 답 뒤에 끝난다
    const after = r.ev(b, "V()", &o2);
    const same = std.mem.eql(u8, before, after);
    report(v.ok and same, name, std.fmt.bufPrint(&full, "{s} {d} ms · 페이지 {s} {s}{s}", .{ v.text, took, if (same) "그대로" else "바뀜: 앞", before, if (same) "" else after }) catch v.text);
}

/// 두 호출을 답을 기다리지 않고 잇달아 보낸다 — 둘 다의 답.
const Pair = struct {
    status: [2]?msg.DevtoolsStatus = @splat(null),
    body: [2]std.ArrayList(u8) = @splat(.empty),

    fn deinit(self: *Pair, gpa: std.mem.Allocator) void {
        for (&self.body) |*b| b.deinit(gpa);
    }
};

const pair_base = 900_000;
var pair_next: u32 = pair_base;

fn post(r: *Run, b: u64, method: []const u8, params: []const u8) !u32 {
    pair_next += 1;
    try r.host.send(.{ .devtools_call = .{ .browser = b, .call = pair_next, .method = method, .params_size = @intCast(params.len) } });
    if (params.len > 0) try r.host.send(.{ .devtools_call_data = .{ .browser = b, .call = pair_next, .bytes = params } });
    return pair_next;
}

fn collect(r: *Run, ids: [2]u32, out: *Pair, ms: u32) !void {
    const deadline = os.nowMs() + ms;
    while (os.nowMs() < deadline and (out.status[0] == null or out.status[1] == null)) {
        r.pollFrames();
        const m = (r.host.next(20) catch null) orelse continue;
        switch (m) {
            .devtools_result_data => |v| for (ids, 0..) |id, i| {
                if (v.call == id) try out.body[i].appendSlice(r.gpa, v.bytes);
            },
            .devtools_result => |v| for (ids, 0..) |id, i| {
                if (v.call == id) out.status[i] = v.status;
            },
            else => r.take(m),
        }
    }
}

fn verdictOf(r: *Run, p: *const Pair, i: usize, s: Shot, out: []u8) Verdict {
    if (p.status[i] == null or p.status[i].? != .ok) return .{ .ok = false, .text = if (p.status[i]) |v| @tagName(v) else "timeout" };
    return judge(r.gpa, p.body[i].items, s, out) catch |err| Verdict{ .ok = false, .text = @errorName(err) };
}

fn has(s: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, s, needle) != null;
}

pub fn run(report: Report, host_path: [:0]const u8, root: []const u8) !void {
    try emu.startServer();
    // 판정자 손잡이 `SHOT_ONLY=pages|crash|refit`: 그 무리만(변이·되풀이 판). 모르는 이름은 실패.
    const only: ?[]const u8 = if (std.c.getenv("SHOT_ONLY")) |v| std.mem.span(v) else null;
    var ran = false;
    for ([_][]const u8{ "pages", "crash", "refit" }, [_]*const fn (Report, [:0]const u8, []const u8) anyerror!void{ pages, crashes, refits }) |name, group| {
        if (only) |o| if (!std.mem.eql(u8, o, name)) continue;
        ran = true;
        try group(report, host_path, root);
    }
    if (!ran) report(false, "shot-only", only.?);
}

/// 흉내가 걸린 탭을 찍는 동안·막 찍은 뒤에 pane 크기가 바뀐다 — 줄임이 새 크기의 것으로 남아야 한다. Chromium 은 스크린샷(1×1 kick 도)이 끝날 때 시작할
/// 때의 화면 흉내를 되돌린다: 그사이 다시 건 줄임이 옛것으로 덮이면 pane 에 옛 크기로 줄어든 화면이 남는다. 링의 첫 줄(초록 100 CSS px)로 잰다.
fn refits(report: Report, host_path: [:0]const u8, root: []const u8) !void {
    var sess: emu.Session = undefined;
    try emu.open(&sess, host_path, root, "shot-refit");
    defer sess.deinit();
    const r = &sess.run;
    var u: [256]u8 = undefined;
    var full: [600]u8 = undefined;
    var segs: [16]emu.Seg = undefined;
    try r.create(1, emu.uLoop(&u, "/vp"));
    _ = try r.emulate(1, .{ .browser = 0, .flags = .{ .viewport = true, .touch = true }, .width = 390, .height = 844, .dsf = 3 });
    const small: msg.ViewSize = .{ .width = 640, .height = 400, .scale = 2 };
    const wide: msg.ViewSize = .{ .width = 800, .height = 500, .scale = 2 };
    const kick_params = msg.devtools_kick_params;
    // 큰 그림은 면을 키워 찍는다, kick 은 지금 면 그대로다. 보내고 이만큼 뒤, 답을 받고 이만큼 뒤에 바꾼다.
    const Case = struct { name: []const u8, params: []const u8, after: bool, waits: []const u32 };
    var now = small;
    for ([_]Case{
        .{ .name = "shot-refit-during", .params = "{\"format\":\"png\"}", .after = false, .waits = &.{ 0, 5, 20, 40, 60, 90, 120, 160, 200, 250 } },
        .{ .name = "shot-refit-after", .params = "{\"format\":\"png\"}", .after = true, .waits = &.{ 0, 0, 0, 3, 5, 10, 15, 20, 30, 50 } },
        .{ .name = "shot-refit-kick", .params = kick_params, .after = false, .waits = &.{ 0, 0, 1, 2, 3, 5, 8, 10, 15, 20 } },
    }) |case| {
        var bad: u32 = 0;
        var at: usize = 0;
        var text: [300]u8 = undefined;
        for (case.waits) |wait| {
            now = if (now.width == small.width) wide else small;
            const fit: f64 = if (now.width == small.width) 0.4739 else 0.5924;
            var p: Pair = .{};
            defer p.deinit(r.gpa);
            p.status[1] = .ok;
            const id = try post(r, 1, "Page.captureScreenshot", case.params);
            // 기다리는 동안 온 답을 잃지 않게 `collect` 로 기다린다(`pump` 는 버린다).
            try collect(r, .{ id, 0 }, &p, if (case.after) 15_000 else wait);
            if (case.after and wait > 0) r.pump(wait);
            try r.host.send(.{ .resize = .{ .browser = 1, .size = now } });
            if (p.status[0] == null) try collect(r, .{ id, 0 }, &p, 15_000);
            r.pump(900);
            const row = r.views[1].row(40, &segs);
            const got: f64 = if (row.segs.len > 0 and row.segs[0].color == 0x00ff00) @floatFromInt(row.segs[0].len) else 0;
            if (p.status[0] != .ok or row.width != now.width * 2 or @abs(got - fit * 200) > 4) {
                bad += 1;
                const s = std.fmt.bufPrint(text[at..], " [{d} ms: {s} 링 {d} 초록 {d}/{d:.0}]", .{ wait, if (p.status[0]) |x| @tagName(x) else "timeout", row.width, got, fit * 200 }) catch "";
                at += s.len;
            }
        }
        report(bad == 0, case.name, std.fmt.bufPrint(&full, "{d} 번 가운데 틀린 것 {d}{s}", .{ case.waits.len, bad, text[0..at] }) catch "");
    }

    // 사이트에 묶인 흉내는 자식 DevTools 세션에 걸리고 스크린샷은 root 로 간다 — 찍은 그림도 흉내 화면이고, 찍은 뒤에도 페이지는 흉내 화면을 본다.
    // 사이트 밖(흉내 없음)이면 제 크기. 탭마다 첫 스크린샷이 다르다(앞 것이 흉내를 풀면 뒤가 가려진다).
    var o: [400]u8 = undefined;
    const phone_v = "\"iw\":390,\"ih\":844,\"dpr\":3";
    const bound: msg.Emulation = .{ .browser = 0, .flags = .{ .viewport = true, .site_bound = true }, .site = "127.0.0.1", .width = 390, .height = 844, .dsf = 3 };
    const phone: Shot = .{ .x = 0, .y = 0, .w = 390, .h = 844, .dpr = 3, .clip = false };
    const part: Shot = .{ .x = 0, .y = 0, .w = 200, .h = 200, .dpr = 3 };
    for ([_]u64{ 2, 3, 4 }, [_]?Shot{ phone, part, null }, [_][]const u8{ "shot-bound-full", "shot-bound-part", "shot-bound-kick" }) |b, shot, name| {
        try r.create(b, emu.uLoop(&u, "/grid"));
        _ = try r.emulate(b, bound);
        r.pump(500);
        var d1: [300]u8 = undefined;
        var ok = has(r.ev(b, "V()", &o), phone_v);
        var text: []const u8 = "kick";
        if (shot) |s| {
            const v = check(r, b, s, &d1) catch |err| Verdict{ .ok = false, .text = @errorName(err) };
            ok = ok and v.ok;
            text = v.text;
        } else ok = ok and (try r.call(b, "Page.captureScreenshot", kick_params, 15_000)) == .ok;
        r.pump(700);
        const v = r.ev(b, "V()", &o);
        const state = r.st[b];
        report(ok and has(v, phone_v) and state != null and !state.?.pending and state.?.failed_mask == 0, name, std.fmt.bufPrint(&full, "{s} · 뒤 {s}", .{ text, v }) catch "");
    }
    try sayBound(report, r, 2, "shot-bound-again", phone);
    // root 에 건 화면은 찍은 뒤 남지 않는다 — 남으면 사이트 밖 문서가 흉내를 본다(root 의 마지막 명령이 지움).
    {
        const log = emu.logFrom(root, "shot-refit", 0);
        var last: [5]?bool = @splat(null);
        var it = std.mem.splitScalar(u8, log, '\n');
        while (it.next()) |line| if (std.mem.endsWith(u8, line, "(shot)")) {
            const b = std.fmt.parseInt(usize, emu.wordAfter(line, "emu: cdp b="), 10) catch continue;
            if (b < last.len) last[b] = has(line, "clearDeviceMetricsOverride");
        };
        report(last[2] == true and last[3] == true and last[4] == true, "shot-bound-root-cleared", std.fmt.bufPrint(&full, "탭 2 {any} · 3 {any} · 4 {any}", .{ last[2], last[3], last[4] }) catch "");
    }
    // 숨은 채 크기가 바뀌면 sidecar 가 스스로 kick 을 보낸다 — 그것도 흉내를 풀지 않는다.
    try r.host.send(.{ .set_hidden = .{ .browser = 3, .value = true } });
    try r.host.send(.{ .resize = .{ .browser = 3, .size = wide } });
    r.pump(1200);
    try sayBound(report, r, 3, "shot-bound-hidden-resized", phone);
    try r.nav(2, emu.uLocal(&u, "/grid"));
    r.pump(500);
    try say(report, r, 2, "shot-bound-offsite", .{ .x = 0, .y = 0, .w = 640, .h = 400, .dpr = 2, .scale = 2 });
    try r.nav(2, emu.uLoop(&u, "/grid"));
    r.pump(500);
    try sayBound(report, r, 2, "shot-bound-back", phone);
}

/// 묶인 흉내의 스크린샷 — 끝날 때 흉내를 지우고 다시 걸어야 해서 페이지는 `resize` 를 한 번 본다(크기는 그대로). 그보다 많으면 실패.
fn sayBound(report: Report, r: *Run, b: u64, name: []const u8, s: Shot) !void {
    var d: [300]u8 = undefined;
    var full: [900]u8 = undefined;
    var ob: [400]u8 = undefined;
    var oa: [400]u8 = undefined;
    const before = r.ev(b, "V()", &ob);
    const v = check(r, b, s, &d) catch |err| Verdict{ .ok = false, .text = @errorName(err) };
    r.pump(700);
    const after = r.ev(b, "V()", &oa);
    const same = has(before, "\"iw\":390,\"ih\":844,\"dpr\":3") and has(after, "\"iw\":390,\"ih\":844,\"dpr\":3");
    const seen = (emu.jsonNum(after, "rs") orelse 99) - (emu.jsonNum(before, "rs") orelse 0);
    report(v.ok and same and seen <= 1, name, std.fmt.bufPrint(&full, "{s} · resize {d} 번 · 뒤 {s}", .{ v.text, seen, after }) catch "");
}

fn pages(report: Report, host_path: [:0]const u8, root: []const u8) !void {
    var sess: emu.Session = undefined;
    try emu.open(&sess, host_path, root, "shot");
    defer sess.deinit();
    const r = &sess.run;
    var u: [256]u8 = undefined;
    var o: [400]u8 = undefined;
    // 보이는 탭 640×400@2.
    try r.create(1, emu.uLoop(&u, "/grid"));
    try say(report, r, 1, "shot-plain", .{ .x = 0, .y = 0, .w = 640, .h = 400, .dpr = 2, .clip = false });
    try say(report, r, 1, "shot-clip", .{ .x = 0, .y = 0, .w = 640, .h = 400, .dpr = 2 });
    try say(report, r, 1, "shot-half", .{ .x = 0, .y = 0, .w = 640, .h = 400, .dpr = 2, .scale = 0.5 });
    try say(report, r, 1, "shot-double", .{ .x = 0, .y = 0, .w = 640, .h = 400, .dpr = 2, .scale = 2 });
    _ = r.ev(1, "scrollTo(700,1300)", &o);
    r.pump(300);
    try say(report, r, 1, "shot-scrolled-plain", .{ .x = 700, .y = 1300, .w = 640, .h = 400, .dpr = 2, .clip = false });
    try say(report, r, 1, "shot-scrolled-double", .{ .x = 700, .y = 1300, .w = 640, .h = 400, .dpr = 2, .scale = 2 });
    // 흉내 — pane 보다 높다·넓다.
    _ = r.ev(1, "scrollTo(0,0)", &o);
    _ = try r.emulate(1, .{ .browser = 0, .flags = .{ .viewport = true }, .width = 390, .height = 844, .dsf = 3 });
    try say(report, r, 1, "shot-emu-tall", .{ .x = 0, .y = 0, .w = 390, .h = 844, .dpr = 3, .clip = false });
    try say(report, r, 1, "shot-emu-tall-clip", .{ .x = 0, .y = 0, .w = 390, .h = 844, .dpr = 3 });
    _ = try r.emulate(1, .{ .browser = 0, .flags = .{ .viewport = true }, .width = 1600, .height = 380, .dsf = 2 });
    try say(report, r, 1, "shot-emu-wide", .{ .x = 0, .y = 0, .w = 1600, .h = 380, .dpr = 2, .clip = false });
    try say(report, r, 1, "shot-emu-wide-clip", .{ .x = 0, .y = 0, .w = 1600, .h = 380, .dpr = 2 });
    // 숨긴 탭에서 pane 크기가 바뀐다.
    try r.create(2, emu.uLoop(&u, "/grid"));
    try r.host.send(.{ .set_hidden = .{ .browser = 2, .value = true } });
    r.pump(500);
    try say(report, r, 2, "shot-hidden", .{ .x = 0, .y = 0, .w = 640, .h = 400, .dpr = 2, .clip = false });
    try r.host.send(.{ .resize = .{ .browser = 2, .size = .{ .width = 500, .height = 300, .scale = 2 } } });
    r.pump(800);
    try say(report, r, 2, "shot-hidden-shrunk", .{ .x = 0, .y = 0, .w = 500, .h = 300, .dpr = 2, .clip = false });
    _ = r.ev(2, "scrollTo(0,1000)", &o);
    r.pump(300);
    try say(report, r, 2, "shot-hidden-shrunk-scrolled", .{ .x = 0, .y = 1000, .w = 500, .h = 300, .dpr = 2, .clip = false });
    // 숨긴 채 잇달아 바뀐다(앱이 켜지며 창을 되살릴 때의 모양) — 첫 크기가 큰 채로 만들어 곧 숨기고 줄인다.
    try r.host.send(.{ .create_browser = .{ .browser = 3, .size = .{ .width = 900, .height = 700, .scale = 2 }, .hidden = true, .url = emu.uLoop(&u, "/grid") } });
    try r.host.send(.{ .resize = .{ .browser = 3, .size = .{ .width = 500, .height = 300, .scale = 2 } } });
    r.pump(3000);
    try say(report, r, 3, "shot-born-hidden", .{ .x = 0, .y = 0, .w = 500, .h = 300, .dpr = 2, .clip = false });
    try r.host.send(.{ .resize = .{ .browser = 3, .size = .{ .width = 900, .height = 700, .scale = 2 } } });
    try r.host.send(.{ .resize = .{ .browser = 3, .size = .{ .width = 520, .height = 320, .scale = 2 } } });
    try r.host.send(.{ .resize = .{ .browser = 3, .size = .{ .width = 600, .height = 360, .scale = 2 } } });
    r.pump(800);
    _ = r.ev(3, "scrollTo(0,1000)", &o);
    r.pump(300);
    try say(report, r, 3, "shot-born-hidden-resized", .{ .x = 0, .y = 1000, .w = 600, .h = 360, .dpr = 2, .clip = false });
    try say(report, r, 3, "shot-born-hidden-resized-clip", .{ .x = 0, .y = 1000, .w = 600, .h = 360, .dpr = 2 });

    // ── 면을 키우는 동안 일어나는 일 ──
    const kick = msg.devtools_kick_params;
    const whole: Shot = .{ .x = 0, .y = 0, .w = 640, .h = 400, .dpr = 2, .scale = 2 };
    const plain: Shot = .{ .x = 0, .y = 0, .w = 640, .h = 400, .dpr = 2, .clip = false };
    var pb: [256]u8 = undefined;
    var full: [1800]u8 = undefined;
    var d1: [700]u8 = undefined;
    var d2: [700]u8 = undefined;
    const big = try std.fmt.bufPrint(&pb, "{s}", .{try paramsOf(whole, &full)});
    try r.host.send(.{ .destroy_browser = 2 });
    try r.host.send(.{ .destroy_browser = 3 });
    try r.create(4, emu.uLoop(&u, "/grid"));

    // maru 의 화면: 키운 그림이 링에 가지 않고(새 링이 없다), 찍는 동안 바뀐 화면은 끝난 뒤 보인다.
    {
        const g0 = if (r.views[4].center()) |v| v.generation else 0;
        _ = r.ev(4, "setTimeout(function(){x.fillStyle='rgb(1,250,2)';x.fillRect(0,0,3000,4000)},30);0", &o);
        const st = try r.call(4, "Page.captureScreenshot", big, 20_000);
        r.pump(900);
        const v = r.views[4].center();
        const ok = st != null and st.? == .ok and v != null and v.?.generation == g0 and v.?.width == 1280 and v.?.height == 800;
        report(ok, "shot-visible-ring", std.fmt.bufPrint(&full, "링 세대 {d} → {d} · {d}×{d}", .{ g0, if (v) |x| x.generation else 0, if (v) |x| x.width else 0, if (v) |x| x.height else 0 }) catch "");
        report(v != null and v.?.rgb == 0x01fa02, "shot-visible-repaint", std.fmt.bufPrint(&full, "찍는 동안 바뀐 색 — 링 가운데 {x:0>6}(기대 01fa02)", .{if (v) |x| x.rgb else 0}) catch "");
    }
    try r.nav(4, emu.uLoop(&u, "/grid?2"));

    // 잇달아 보낸 둘(탭의 자리 둘) — 배율 2 와 화면 그대로, 배율 2 와 maru 의 kick.
    {
        var p: Pair = .{};
        defer p.deinit(r.gpa);
        try collect(r, .{ try post(r, 4, "Page.captureScreenshot", big), try post(r, 4, "Page.captureScreenshot", "{\"format\":\"png\"}") }, &p, 20_000);
        const a = verdictOf(r, &p, 0, whole, &d1);
        const c = verdictOf(r, &p, 1, plain, &d2);
        report(a.ok and c.ok, "shot-two-at-once", std.fmt.bufPrint(&full, "배율 2: {s} · 그대로: {s}", .{ a.text, c.text }) catch "");
    }
    {
        var p: Pair = .{};
        defer p.deinit(r.gpa);
        try collect(r, .{ try post(r, 4, "Page.captureScreenshot", kick), try post(r, 4, "Page.captureScreenshot", big) }, &p, 20_000);
        const a = verdictOf(r, &p, 1, whole, &d1);
        r.pump(300);
        const v = r.ev(4, "V()", &o);
        report(a.ok and p.status[0] != null and p.status[0].? == .ok and has(v, "\"iw\":640,\"ih\":400") and has(v, "\"rs\":0"), "shot-after-kick", std.fmt.bufPrint(&full, "{s} · 뒤 {s}", .{ a.text, v }) catch "");
    }
    // kick 이 키우기·찍기·되돌리기의 어느 때에 와도 그림은 온전하고 kick 도 답을 받는다(찍는 동안 겹치면 Chromium 이 그림을 섞는다).
    {
        var bad: u32 = 0;
        var text: []const u8 = "";
        const waits = [_]u32{ 0, 30, 60, 90, 110, 130, 150, 170, 190, 210, 230, 260 };
        for (waits) |wait| {
            var p: Pair = .{};
            defer p.deinit(r.gpa);
            const id = try post(r, 4, "Page.captureScreenshot", big);
            const at = os.nowMs() + wait;
            try collect(r, .{ id, 0 }, &p, wait);
            while (os.nowMs() < at) r.pump(1);
            try collect(r, .{ id, try post(r, 4, "Page.captureScreenshot", kick) }, &p, 20_000);
            const a = verdictOf(r, &p, 0, whole, &d1);
            if (!a.ok or p.status[1] != .ok) {
                bad += 1;
                text = std.fmt.bufPrint(&d2, " [{d} ms: {s} · kick {s}]", .{ wait, a.text, if (p.status[1]) |x| @tagName(x) else "timeout" }) catch "";
            }
            r.pump(100);
        }
        const v = r.ev(4, "V()", &o);
        report(bad == 0 and has(v, "\"iw\":640,\"ih\":400") and has(v, "\"rs\":0"), "shot-before-kick", std.fmt.bufPrint(&full, "{d} 번 가운데 틀린 것 {d}{s} · 뒤 {s}", .{ waits.len, bad, text, v }) catch "");
    }

    // 찍는 동안 pane 크기가 바뀐다 — 끝나면 페이지와 링이 새 크기다.
    for ([_]bool{ false, true }) |hidden| {
        try r.host.send(.{ .set_hidden = .{ .browser = 4, .value = hidden } });
        r.pump(300);
        var p: Pair = .{};
        defer p.deinit(r.gpa);
        const id = try post(r, 4, "Page.captureScreenshot", big);
        const size: msg.ViewSize = if (hidden) .{ .width = 640, .height = 400, .scale = 2 } else .{ .width = 700, .height = 500, .scale = 2 };
        r.pump(20);
        try r.host.send(.{ .resize = .{ .browser = 4, .size = size } });
        p.status[1] = .ok;
        try collect(r, .{ id, 0 }, &p, 20_000);
        r.pump(1200);
        const v = r.ev(4, "V()", &o);
        const want = if (hidden) "\"iw\":640,\"ih\":400" else "\"iw\":700,\"ih\":500";
        const ring = r.views[4].center();
        const ring_ok = hidden or (ring != null and ring.?.width == 1400 and ring.?.height == 1000);
        report(p.status[0] != null and has(v, want) and ring_ok, if (hidden) "shot-resize-during-hidden" else "shot-resize-during", std.fmt.bufPrint(&full, "답 {s} · {s} · 링 {d}×{d}", .{ if (p.status[0]) |x| @tagName(x) else "timeout", v, if (ring) |x| x.width else 0, if (ring) |x| x.height else 0 }) catch "");
    }
    try r.host.send(.{ .set_hidden = .{ .browser = 4, .value = false } });
    r.pump(500);

    // 찍는 동안 흉내를 걸고 푼다.
    {
        var p: Pair = .{};
        defer p.deinit(r.gpa);
        const id = try post(r, 4, "Page.captureScreenshot", big);
        const st = try r.emulate(4, .{ .browser = 0, .flags = .{ .viewport = true }, .width = 390, .height = 844, .dsf = 3 });
        _ = id;
        r.pump(1500);
        const v = r.ev(4, "V()", &o);
        report(st != null and !st.?.pending and st.?.failed_mask == 0 and has(v, "\"iw\":390,\"ih\":844,\"dpr\":3"), "shot-emulate-during", std.fmt.bufPrint(&full, "{s}", .{v}) catch "");
        try say(report, r, 4, "shot-emulate-during-after", .{ .x = 0, .y = 0, .w = 390, .h = 844, .dpr = 3, .clip = false });
        _ = try r.emulate(4, .{ .browser = 0 });
        try say(report, r, 4, "shot-emulate-cleared", whole);
    }

    // 상한을 넘으면 그림 대신 까닭.
    {
        const st = try r.call(4, "Page.captureScreenshot", "{\"format\":\"png\",\"clip\":{\"x\":0,\"y\":0,\"width\":640,\"height\":400,\"scale\":13}}", 20_000);
        report(st != null and st.? == .cdp_error and has(r.result.items, "too large"), "shot-too-large", r.result.items[0..@min(r.result.items.len, 200)]);
        // 상한 바로 아래(8000 px 폭)는 찍힌다.
        try say(report, r, 4, "shot-large", .{ .x = 0, .y = 0, .w = 640, .h = 400, .dpr = 2, .scale = 6.25 });
    }

    // 크기를 바꾸고 프레임이 오기 전에 숨는다 · 숨은 채 크기를 바꾸고 곧 viewport 를 묻는다.
    {
        var bad: u32 = 0;
        var last: []const u8 = "";
        for (0..12) |i| {
            try r.host.send(.{ .set_hidden = .{ .browser = 4, .value = false } });
            r.pump(60);
            const w: u32 = 500 + @as(u32, @intCast(i)) * 10;
            try r.host.send(.{ .resize = .{ .browser = 4, .size = .{ .width = 900, .height = 600, .scale = 2 } } });
            try r.host.send(.{ .resize = .{ .browser = 4, .size = .{ .width = w, .height = 400, .scale = 2 } } });
            try r.host.send(.{ .set_hidden = .{ .browser = 4, .value = true } });
            r.pump(500);
            last = r.ev(4, "String(innerWidth)", &o);
            if ((std.fmt.parseInt(u32, last, 10) catch 0) != w) bad += 1;
        }
        report(bad == 0, "shot-hide-after-resize", std.fmt.bufPrint(&full, "12 번 가운데 옛 크기로 남은 것 {d} (마지막 {s})", .{ bad, last }) catch "");
        bad = 0;
        for (0..12) |i| {
            const w: u32 = 500 + @as(u32, @intCast(i)) * 10;
            try r.host.send(.{ .resize = .{ .browser = 4, .size = .{ .width = 900, .height = 600, .scale = 2 } } });
            try r.host.send(.{ .resize = .{ .browser = 4, .size = .{ .width = w, .height = 400, .scale = 2 } } });
            _ = try r.call(4, "Page.getLayoutMetrics", "{}", 5000);
            var nb: [160]u8 = undefined;
            const want = try std.fmt.bufPrint(&nb, "\"cssLayoutViewport\":{{\"pageX\":0,\"pageY\":0,\"clientWidth\":{d},\"clientHeight\":400}}", .{w});
            if (!has(r.result.items, want)) bad += 1;
        }
        report(bad == 0, "shot-hidden-metrics", std.fmt.bufPrint(&full, "12 번 가운데 옛 크기 {d}", .{bad}) catch "");
        try r.host.send(.{ .resize = .{ .browser = 4, .size = .{ .width = 640, .height = 400, .scale = 2 } } });
        try r.host.send(.{ .set_hidden = .{ .browser = 4, .value = false } });
        r.pump(500);
    }

    // 찍는 동안 이동한다 — Chromium 은 그 답을 영영 주지 않을 때가 있다(지금 면으로 찍던 것은 10 번에 10 번). 그래도 곧(5 초 안) 답하고, 새 문서는
    // 제 크기이고, 화면이 이어지고, 다시 찍힌다.
    for ([_]Shot{ whole, plain }, [_][]const u8{ "shot-navigate-during", "shot-navigate-during-plain" }) |s, name| {
        var worst: i64 = 0;
        var lost: u32 = 0;
        var bad: u32 = 0;
        var text: []const u8 = "";
        for (0..10) |i| {
            const before = r.loads[4];
            const id = try post(r, 4, "Page.captureScreenshot", try paramsOf(s, &pb));
            r.host.send(.{ .navigate = .{ .browser = 4, .url = try std.fmt.bufPrint(&full, "{s}{d}", .{ emu.uLoop(&u, "/grid?n"), i }) } }) catch {};
            const t0 = os.nowMs();
            var p: Pair = .{};
            defer p.deinit(r.gpa);
            p.status[1] = .ok;
            try collect(r, .{ id, 0 }, &p, 8_000);
            if (p.status[0] == null or p.status[0].? != .ok) lost += 1;
            const took: i64 = @intCast(os.nowMs() - t0);
            _ = r.until(Run.loadsAt, 4, before + 1, 10_000);
            r.pump(100);
            const t1 = os.nowMs();
            const v = check(r, 4, s, &d1) catch |err| Verdict{ .ok = false, .text = @errorName(err) };
            const again: i64 = @intCast(os.nowMs() - t1);
            worst = @max(worst, @max(took, again));
            r.pump(300);
            const pg = r.ev(4, "V()", &o);
            const ring = r.views[4].center();
            if (!v.ok or !has(pg, "\"iw\":640,\"ih\":400,\"dpr\":2") or !has(pg, "\"rs\":0") or ring == null or ring.?.width != 1280 or ring.?.height != 800) {
                bad += 1;
                text = std.fmt.bufPrint(&d2, " 틀림: {s} {s}", .{ v.text, pg }) catch "";
            }
        }
        report(bad == 0 and worst < 5_000, name, std.fmt.bufPrint(&full, "10 번 · 그림을 못 받은 것 {d} · 가장 오래 {d} ms · 뒤가 틀린 것 {d}{s}", .{ lost, worst, bad, text }) catch "");
    }
}

/// 죽은 렌더러의 답을 기다리지 않고 되돌렸는가 — 새 문서가 서기 전에 키운 것마다 `finish` 가 있다(host 로그). 죽음의 줄이 없으면(흉내 자리가 아직
/// 없던 때 — 붙들기 전) 볼 것이 없다.
fn restoredBeforeCommit(log: []const u8) bool {
    const gone = std.mem.lastIndexOf(u8, log, "emu: renderer gone b=1") orelse return true;
    const commit = std.mem.indexOfPos(u8, log, gone, "emu: commit b=1") orelse return false;
    return emu.countIn(log[0..commit], "shot: b=1 grow") == emu.countIn(log[0..commit], "shot: b=1 finish");
}

/// 찍는 동안 렌더러가 죽는다 — 호출은 답을 받고, 다시 불러온 페이지는 제 크기이고(붙든 viewport 가 남지 않는다), 다시 찍힌다. 제 세션에서:
/// 스크린샷 하나가 떠 있는 5 ms 쯤에 렌더러가 죽으면 Chromium 이 sidecar 를 통째로 죽일 때가 있다(고치기 전의 sidecar 에서도 — 1×1 kick 하나로도
/// 실측). 우리 쪽에서 막을 수 없는 일이라 그 회차는 적기만 한다.
fn crashes(report: Report, host_path: [:0]const u8, root: []const u8) !void {
    for ([_]u32{ 0, 8, 25, 60, 120 }) |wait| {
        var sess: emu.Session = undefined;
        var nb: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&nb, "shot-crash-{d}", .{wait});
        try emu.open(&sess, host_path, root, name);
        defer sess.deinit();
        const r = &sess.run;
        var u: [256]u8 = undefined;
        var o: [400]u8 = undefined;
        var pb: [256]u8 = undefined;
        var full: [1800]u8 = undefined;
        const whole: Shot = .{ .x = 0, .y = 0, .w = 640, .h = 400, .dpr = 2, .scale = 2 };
        try r.create(1, emu.uLoop(&u, "/grid"));
        const id = try post(r, 1, "Page.captureScreenshot", try paramsOf(whole, &pb));
        var p: Pair = .{};
        defer p.deinit(r.gpa);
        const kill_at = os.nowMs() + wait;
        try collect(r, .{ id, 0 }, &p, wait); // 죽이기 전에 온 답도 답이다
        while (os.nowMs() < kill_at) r.pump(1);
        _ = r.killRenderers();
        p.status[1] = .ok;
        collect(r, .{ id, 0 }, &p, 5_000) catch {};
        r.pump(500);
        const before = r.loads[1];
        r.host.send(.{ .nav_action = .{ .browser = 1, .action = .reload } }) catch {
            report(true, "shot-crash(obs)", std.fmt.bufPrint(&full, "{d} ms 뒤 죽임 — sidecar 도 죽었다(Chromium)", .{wait}) catch "");
            continue;
        };
        _ = r.until(Run.loadsAt, 1, before + 1, 10_000);
        r.pump(800);
        var d: [700]u8 = undefined;
        const back = restoredBeforeCommit(emu.logFrom(root, name, 0));
        const v = r.ev(1, "V()", &o);
        const again = check(r, 1, whole, &d) catch |err| Verdict{ .ok = false, .text = @errorName(err) };
        report(back and p.status[0] != null and has(v, "\"iw\":640,\"ih\":400,\"dpr\":2") and again.ok, "shot-crash", std.fmt.bufPrint(&full, "{d} ms 뒤 죽임 · 답 {s} · 곧 되돌림 {} · {s} · 다시 {s}", .{ wait, if (p.status[0]) |x| @tagName(x) else "timeout", back, v, again.text }) catch "");
    }
}
