//! 스크린샷 면 키우기의 순수한 절반 — 얼마나 키워야 하는가와 다음에 무엇을 할까(CEF 를 모른다; CEF 쪽은 `capture.zig`).
//!
//! 왜 키우나: Chromium 의 `Page.captureScreenshot` 은 낼 그림이 화면보다 크면(출력 배율 2, pane 보다 큰 기기 흉내) 뷰를 그 크기로 키운 뒤 찍는다.
//! CEF 의 창 없는(OSR) 뷰는 그 부름을 받지 않아 면이 pane 크기로 남고, Chromium 은 모자란 곳을 같은 그림을 되풀이해 채웠다 — 크기는 맞고 내용은
//! 틀린 PNG 였다(실측 CEF 156: 640×400@2 탭의 배율 2 는 견준 점 1088 가운데 816 이 틀렸다; 면을 먼저 키우면 0). 그래서 sidecar 가 면을 먼저 키우고,
//! 찍고, 되돌린다. 그동안 페이지는 제 viewport 를 그대로 본다(`emulation.pin`).
//!
//! 왜 kick 을 끼우나: CEF 는 크기 바꾸기를 하나만 띄워 두고 다음 것은 프레임이 올 때까지 쥔다. 숨은 탭은 프레임이 없어 마지막 크기가 페이지에
//! 닿지 않았다(실측: 900×700 → 520×320 → 600×360 뒤에도 페이지는 900×700). 1×1 스크린샷(kick)이 프레임 하나를 강제한다. 하나로 모자랄 때가
//! 있다 — 앞 크기의 프레임이 먼저 온다(실측 12 번에 8 번) — 그래서 횟수가 아니라 **그려진 면의 크기**(`Entry.painted_fits`)를 본다: 숨은 탭도 kick
//! 마다 그리기 콜백이 온다.

const std = @import("std");
const protocol = @import("web_sidecar_protocol");
const ViewSize = protocol.message.ViewSize;

/// 이 모듈의 CDP 번호 대역 — 가장 낮은 다른 대역(`input.edit_key_id`·`devtools_link.id_base` = 1 << 23) 아래, 권한·알림의 작은 번호 위.
pub const id_base: i32 = 1 << 22;
pub const id_end: i32 = (1 << 22) + (1 << 20);

/// 낼 그림의 상한 — 한 변은 GPU 텍스처 한 장, 전체는 maru 가 출력 배율을 접는 상한(`web_cdp_page.max_snapshot_pixels` 6400 만)에 올림 몫을 더한 것.
pub const max_side_px: f64 = 16_384;
pub const max_pixels: f64 = 65_000_000;

/// 숨은 탭의 크기가 바뀐 뒤 이만큼 조용하면 페이지에 닿게 한다(창 크기를 끄는 동안 매번 그리지 않게).
pub const settle_ms: i64 = 100;
/// kick 하나를 기다리는 시한 — 이동하는 순간의 kick 은 답이 오지 않는다(`web_osr` 의 kick 과 같다).
pub const kick_ms: i64 = 1_000;
/// 바라는 크기로 그려질 때까지 kick 을 해 보는 횟수.
pub const max_kicks: u8 = 5;
/// 숨은 탭은 바라는 크기의 그리기를 잇달아 이만큼 본다 — A → B → A 로 바뀌면 바꾸기 전 A 의 프레임이 먼저 온다.
pub const settle_fits: u8 = 2;
/// 답이 없는 kick 을 이만큼 겪으면 그만둔다 — 페이지가 멈췄다. 그동안 보이는 탭은 새 프레임을 받지 못한다.
pub const max_lost: u8 = 2;
/// 스크린샷의 답을 기다리는 상한 — 8000×5000 이 2 초쯤이다(실측). 면을 키운 채 호출의 시한(35 초)까지 두지 않는다.
pub const shot_ms: i64 = 10_000;
/// 찍는 동안 새 문서가 서면 그 답은 오지 않을 수 있다(실측 — kick 과 같다). 곧 올 답은 기다려 준다.
pub const commit_grace_ms: i64 = 2_000;

/// `sent_ms` 에 보낸 스크린샷이 이동에 휩쓸려 답이 오지 않는가. `committed_ms` 는 그 탭의 주 문서가 마지막으로 선 때(0 = 모름).
pub fn swept(sent_ms: i64, committed_ms: i64, now_ms: i64) bool {
    return committed_ms >= sent_ms and now_ms - committed_ms >= commit_grace_ms;
}

/// 그 답을 더 기다리지 않을 때인가(다음 스크린샷·면 되돌리기).
pub fn lost(sent_ms: i64, committed_ms: i64, now_ms: i64) bool {
    return now_ms - sent_ms >= shot_ms or swept(sent_ms, committed_ms, now_ms);
}

/// 페이지의 viewport(CSS px)와 기기 배율.
pub const Page = struct { width: f64, height: f64, dsf: f64 };

pub const Need = union(enum) { fits, grow: ViewSize, too_large };

/// 이 스크린샷에 면이 얼마나 커야 하나. 인자를 못 읽으면 `fits` — Chromium 이 제 오류로 답한다. clip 없는 `captureBeyondViewport` 는 문서 크기를
/// 여기서 알 수 없어 키우지 않는다(maru 는 보내지 않는다).
pub fn need(gpa: std.mem.Allocator, params: []const u8, page: Page, view: ViewSize) Need {
    var w = page.width;
    var h = page.height;
    if (params.len > 0) {
        const Clip = struct { width: f64, height: f64, scale: f64 = 1 };
        const parsed = std.json.parseFromSlice(struct { clip: ?Clip = null }, gpa, params, .{ .ignore_unknown_fields = true }) catch return .fits;
        defer parsed.deinit();
        if (parsed.value.clip) |k| {
            w = k.width * k.scale;
            h = k.height * k.scale;
        }
    }
    // 올림 전에 조금 덜어 낸다 — 같은 크기가 부동소수 오차로 1 px 커져 헛되이 키우지 않게.
    const px_w = @ceil(w * page.dsf - 0.001);
    const px_h = @ceil(h * page.dsf - 0.001);
    if (!(px_w > 0 and px_h > 0)) return .fits; // NaN 도 여기로
    const scale: f64 = view.scale;
    const have_w = @as(f64, @floatFromInt(view.width)) * scale;
    const have_h = @as(f64, @floatFromInt(view.height)) * scale;
    if (px_w <= have_w and px_h <= have_h) return .fits;
    if (px_w > max_side_px or px_h > max_side_px or px_w * px_h > max_pixels) return .too_large;
    return .{ .grow = .{
        .width = @max(view.width, @as(u32, @intFromFloat(@ceil(px_w / scale)))),
        .height = @max(view.height, @as(u32, @intFromFloat(@ceil(px_h / scale)))),
        .scale = view.scale,
    } };
}

pub const Phase = enum {
    idle,
    /// 숨은 탭의 마지막 크기가 페이지에 닿기를 기다린다.
    settling,
    /// 면을 키우고 그 크기의 프레임을 기다린다.
    growing,
    /// 찍고 있다.
    shooting,
    /// 면을 되돌리고 그 크기의 프레임을 기다린다 — 그 뒤에 viewport 를 놓는다(먼저 놓으면 페이지가 키운 크기를 본다).
    shrinking,
    /// 렌더러·DevTools 가 떨어졌다 — 기다리지 않고 되돌린다.
    aborted,
};

/// 세워 둔 호출 가운데 가장 먼저 온 것.
pub const Parked = struct {
    call: u32,
    kind: enum {
        /// 면을 바꾸지 않는 동안이면 언제든 보낸다(`Page.getLayoutMetrics`·maru 의 kick).
        free,
        /// 지금 면으로 찍는다.
        direct,
        grow,
        too_large,
    },
};

pub const Input = struct {
    now_ms: i64,
    hidden: bool = false,
    /// 렌더러가 살아 있다(죽은 탭은 새 렌더러가 지금 크기로 선다).
    alive: bool = true,
    parked: ?Parked = null,
    /// 보낸 스크린샷(kick 빼고)이 답을 기다린다(`lost` 가 아니다) — 그 그림이 끝나기 전에 다음 것을 보내지 않는다.
    busy: bool = false,
    /// 보낸 kick 이 답을 기다린다 — Chromium 은 스크린샷이 끝날 때 시작할 때의 viewport 를 되돌린다: 겹치면 붙든 viewport 가 풀린다.
    kicked: bool = false,
    /// viewport 를 붙들 수 있다(`emulation.canPin` — 흉내 세션을 붙이는 동안은 못 한다).
    can_pin: bool = true,
    /// 마지막 크기 바꾸기 뒤의 마지막 그리기가 그 크기였다(`Entry.painted_fits`).
    painted: bool = false,
};

pub const Action = union(enum) {
    /// 답·시한에 다시 본다.
    wait,
    /// 할 일이 없다 — 자리를 푼다.
    release,
    kick,
    send: u32,
    too_large: u32,
    /// 붙들고, 면을 키우고, kick.
    grow: u32,
    shoot: u32,
    /// 찍기가 끝났거나 답을 잃었다 — 아직 답하지 않은 호출이면 실패로 답하고, 면을 되돌리고 kick.
    shrink,
    /// 키운 프레임이 오지 않았다 — 그 호출을 실패로 답하고 `shrink` 와 같이.
    fail: u32,
    /// viewport 를 놓고 화면을 다시 그린다.
    finish,
};

pub const Shot = struct {
    phase: Phase = .idle,
    /// 숨은 탭의 크기가 바뀌었고 페이지에 닿았는지 모른다.
    stale: bool = false,
    stale_ms: i64 = 0,
    /// 기다리는 kick 의 번호(0 = 없음)와 보낸 때.
    kick_id: i32 = 0,
    kick_at: i64 = 0,
    kick_ok: bool = false,
    /// 이 단계에서 보낸 kick 수와, 잇달아 바라는 크기였던 수.
    kicks: u8 = 0,
    fits: u8 = 0,
    losses: u8 = 0,
    call: u32 = 0,
    /// 보낸 스크린샷의 CDP 번호(`capture.zig` 가 아직 기다리는지 본다).
    cdp: i32 = 0,

    pub fn markStale(self: *Shot, now_ms: i64) void {
        self.stale = true;
        self.stale_ms = now_ms;
    }

    /// kick 을 보낸다 — 번호는 보내기 **전에** 적는다(답이 보내는 안에서 올 수 있다).
    pub fn kicking(self: *Shot, id: i32, now_ms: i64) void {
        self.kick_id = id;
        self.kick_at = now_ms;
        self.kick_ok = false;
    }

    /// 우리 kick 의 답이면 참.
    pub fn answered(self: *Shot, id: i32, ok: bool) bool {
        if (id == 0 or self.kick_id != id) return false;
        self.kick_id = 0;
        self.kick_ok = ok;
        return true;
    }

    /// 면을 키우거나 되돌리는 중인가 — 이때 온 스크린샷·kick 은 세운다.
    pub fn moving(self: *const Shot) bool {
        return switch (self.phase) {
            .growing, .shooting, .shrinking, .aborted => true,
            .idle, .settling => false,
        };
    }

    fn enter(self: *Shot, phase: Phase) void {
        self.phase = phase;
        self.kicks = 1; // 부른 쪽이 이 걸음에서 하나를 보낸다
        self.fits = 0;
        self.losses = 0;
    }

    /// kick 을 하나 더 보낼 수 있으면 센다.
    fn again(self: *Shot) bool {
        if (self.kicks >= max_kicks) return false;
        self.kicks += 1;
        return true;
    }

    fn kickState(self: *Shot, now_ms: i64) enum { waiting, ok, lost } {
        if (self.kick_id == 0) return if (self.kick_ok) .ok else .lost;
        if (now_ms - self.kick_at < kick_ms) return .waiting;
        self.kick_id = 0; // 늦은 답은 받지 않는다
        return .lost;
    }

    pub fn next(self: *Shot, in: Input) Action {
        switch (self.phase) {
            .idle => {
                if (!in.hidden or !in.alive) self.stale = false; // 보이는 탭은 스스로 그린다
                if (self.stale and (in.parked != null or in.now_ms - self.stale_ms >= settle_ms)) {
                    if (in.busy) return .wait; // 그 스크린샷이 프레임을 강제한다 — 끝난 뒤에 본다
                    self.stale = false;
                    self.enter(.settling);
                    return .kick;
                }
                const p = in.parked orelse return if (self.stale or in.busy) .wait else .release;
                if (p.kind == .free) return .{ .send = p.call };
                if (in.busy) return .wait;
                switch (p.kind) {
                    .free => unreachable,
                    .direct => return .{ .send = p.call },
                    .too_large => return .{ .too_large = p.call },
                    .grow => {
                        if (in.kicked or !in.can_pin) return .wait;
                        self.enter(.growing);
                        self.call = p.call;
                        return .{ .grow = p.call };
                    },
                }
            },
            .settling => {
                switch (self.kickState(in.now_ms)) {
                    .waiting => return .wait,
                    .ok => {
                        self.fits = if (in.painted) self.fits + 1 else 0;
                        if (self.fits < settle_fits and self.again()) return .kick;
                    },
                    .lost => {}, // 이동하는 순간이다 — 새 문서는 지금 크기로 선다
                }
                self.phase = .idle;
                return self.next(in);
            },
            .growing => {
                const st = self.kickState(in.now_ms);
                if (st == .waiting) return .wait;
                if (st == .ok and in.painted) {
                    self.phase = .shooting;
                    return .{ .shoot = self.call };
                }
                if (st == .lost) self.losses += 1;
                if (self.losses < max_lost and self.again()) return .kick;
                self.enter(.shrinking);
                return .{ .fail = self.call };
            },
            .shooting => {
                if (in.busy) return .wait;
                self.enter(.shrinking);
                return .shrink;
            },
            .shrinking => {
                const st = self.kickState(in.now_ms);
                if (st == .waiting) return .wait;
                const back = st == .ok and in.painted;
                if (!back and st == .ok and self.again()) return .kick;
                self.phase = .idle;
                if (!back and in.hidden) self.markStale(in.now_ms); // 되돌린 크기가 닿았는지 모른다
                return .finish;
            },
            .aborted => {
                self.phase = .idle;
                return .finish;
            },
        }
    }
};

const testing = std.testing;
const pane: ViewSize = .{ .width = 640, .height = 400, .scale = 2 };
const plain = "{\"format\":\"png\"}";

test "need: 화면 그대로·작은 조각·같은 크기는 키우지 않는다" {
    const page: Page = .{ .width = 640, .height = 400, .dsf = 2 };
    try testing.expectEqual(Need.fits, need(testing.allocator, plain, page, pane));
    try testing.expectEqual(Need.fits, need(testing.allocator, "", page, pane));
    try testing.expectEqual(Need.fits, need(testing.allocator, "{\"clip\":{\"x\":0,\"y\":900,\"width\":640,\"height\":400,\"scale\":1}}", page, pane));
    try testing.expectEqual(Need.fits, need(testing.allocator, "{\"clip\":{\"x\":0,\"y\":0,\"width\":640,\"height\":400,\"scale\":0.5}}", page, pane));
    // 부동소수 오차는 1 px 로 치지 않는다.
    try testing.expectEqual(Need.fits, need(testing.allocator, "{\"clip\":{\"x\":0,\"y\":0,\"width\":640.0000001,\"height\":400,\"scale\":1}}", page, pane));
    // 못 읽는 인자·말이 안 되는 clip 은 Chromium 이 답한다.
    try testing.expectEqual(Need.fits, need(testing.allocator, "{\"clip\":7}", page, pane));
    try testing.expectEqual(Need.fits, need(testing.allocator, "{\"clip\":{\"width\":-1,\"height\":5}}", page, pane));
}

test "need: 배율 2 와 pane 보다 큰 흉내는 낼 픽셀만큼 — 작은 쪽 변은 pane 그대로" {
    const page: Page = .{ .width = 640, .height = 400, .dsf = 2 };
    try testing.expectEqual(Need{ .grow = .{ .width = 1280, .height = 800, .scale = 2 } }, need(testing.allocator, "{\"clip\":{\"x\":0,\"y\":0,\"width\":640,\"height\":400,\"scale\":2}}", page, pane));
    // 390×844@3 = 1170×2532 px → 585×1266 DIP. 폭은 pane(640)이 더 크다.
    try testing.expectEqual(Need{ .grow = .{ .width = 640, .height = 1266, .scale = 2 } }, need(testing.allocator, plain, .{ .width = 390, .height = 844, .dsf = 3 }, pane));
    // 한 변만 넘어도 키운다, 나누어떨어지지 않으면 올린다.
    try testing.expectEqual(Need{ .grow = .{ .width = 641, .height = 400, .scale = 2 } }, need(testing.allocator, plain, .{ .width = 1281, .height = 10, .dsf = 1 }, pane));
}

test "need: 텍스처 한 장·전체 픽셀 상한을 넘으면 찍지 않는다" {
    try testing.expectEqual(Need.too_large, need(testing.allocator, plain, .{ .width = 8193, .height = 10, .dsf = 2 }, pane));
    try testing.expectEqual(Need.too_large, need(testing.allocator, plain, .{ .width = 10, .height = 8193, .dsf = 2 }, pane));
    try testing.expectEqual(Need.too_large, need(testing.allocator, plain, .{ .width = 8100, .height = 8100, .dsf = 1 }, pane));
    // maru 가 접는 상한(8000 × 8000)은 된다.
    try testing.expectEqual(Need{ .grow = .{ .width = 4000, .height = 4000, .scale = 2 } }, need(testing.allocator, plain, .{ .width = 8000, .height = 8000, .dsf = 1 }, pane));
}

test "키우는 스크린샷: 붙들고 키움 → 그 크기로 그려짐 → 찍음 → 되돌림 → 탭 크기로 그려짐 → 놓음, 그동안은 기다린다" {
    var s: Shot = .{};
    const parked: Input = .{ .now_ms = 0, .parked = .{ .call = 7, .kind = .grow } };
    try testing.expectEqual(Action{ .grow = 7 }, s.next(parked));
    try testing.expect(s.moving());
    s.kicking(100, 0);
    try testing.expectEqual(Action.wait, s.next(parked));
    try testing.expect(!s.answered(99, true)); // 남의 번호
    try testing.expect(s.answered(100, true));
    var drawn = parked;
    try testing.expectEqual(Action.kick, s.next(drawn)); // 답은 왔지만 앞 크기로 그렸다
    s.kicking(101, 1);
    try testing.expect(s.answered(101, true));
    drawn.painted = true;
    try testing.expectEqual(Action{ .shoot = 7 }, s.next(drawn));
    try testing.expectEqual(Action.wait, s.next(.{ .now_ms = 9_000, .busy = true, .painted = true })); // 큰 그림은 오래 걸린다 — 시한은 호출의 것
    try testing.expectEqual(Action.shrink, s.next(.{ .now_ms = 9_001, .painted = true }));
    s.kicking(102, 9_001);
    try testing.expectEqual(Action.wait, s.next(.{ .now_ms = 9_002 }));
    try testing.expect(s.answered(102, true));
    try testing.expectEqual(Action.kick, s.next(.{ .now_ms = 9_003 })); // 아직 키운 크기 — 지금 놓으면 페이지가 그 크기를 본다
    s.kicking(103, 9_003);
    try testing.expect(s.answered(103, true));
    try testing.expectEqual(Action.finish, s.next(.{ .now_ms = 9_010, .painted = true }));
    try testing.expect(!s.moving());
    try testing.expectEqual(Action.release, s.next(.{ .now_ms = 9_010 }));
}

test "키우기 전: 다른 스크린샷·kick 이 답을 기다리거나 붙들 수 없으면 기다린다 — 지금 면으로 찍을 것은 kick 을 기다리지 않는다" {
    var s: Shot = .{};
    const grow: Parked = .{ .call = 7, .kind = .grow };
    try testing.expectEqual(Action.wait, s.next(.{ .now_ms = 0, .parked = grow, .busy = true }));
    try testing.expectEqual(Action.wait, s.next(.{ .now_ms = 0, .parked = grow, .kicked = true }));
    try testing.expectEqual(Action.wait, s.next(.{ .now_ms = 0, .parked = grow, .can_pin = false }));
    const direct: Parked = .{ .call = 8, .kind = .direct };
    try testing.expectEqual(Action.wait, s.next(.{ .now_ms = 0, .parked = direct, .busy = true }));
    try testing.expectEqual(Action{ .send = 8 }, s.next(.{ .now_ms = 0, .parked = direct, .kicked = true }));
    try testing.expectEqual(Action{ .send = 9 }, s.next(.{ .now_ms = 0, .parked = .{ .call = 9, .kind = .free }, .busy = true }));
    try testing.expectEqual(Action.wait, s.next(.{ .now_ms = 0, .busy = true })); // 그 답을 잃는지 끝까지 본다
    try testing.expectEqual(Action{ .too_large = 10 }, s.next(.{ .now_ms = 0, .parked = .{ .call = 10, .kind = .too_large } }));
}

test "키운 크기로 그려지지 않으면 kick 을 다시 해 보고, 끝내 안 되면 찍지 않고 실패로 — 면은 되돌린다" {
    var s: Shot = .{};
    try testing.expectEqual(Action{ .grow = 7 }, s.next(.{ .now_ms = 0, .parked = .{ .call = 7, .kind = .grow } }));
    s.kicking(1, 0);
    try testing.expectEqual(Action.kick, s.next(.{ .now_ms = kick_ms, .painted = true })); // 답 없음 — 그려졌어도 믿지 않는다
    try testing.expect(!s.answered(1, true)); // 늦은 답은 새 kick 의 것이 아니다
    var id: i32 = 2;
    s.kicking(id, kick_ms);
    try testing.expect(s.answered(id, true));
    id += 1;
    while (id <= max_kicks) : (id += 1) {
        try testing.expectEqual(Action.kick, s.next(.{ .now_ms = kick_ms }));
        s.kicking(id, kick_ms);
        try testing.expect(s.answered(id, true)); // 답은 오지만 크기가 아니다
    }
    try testing.expectEqual(Action{ .fail = 7 }, s.next(.{ .now_ms = kick_ms }));
    s.kicking(50, kick_ms);
    try testing.expect(s.answered(50, true));
    try testing.expectEqual(Action.finish, s.next(.{ .now_ms = kick_ms, .painted = true }));
    // 멈춘 페이지: 답이 두 번 없으면(또는 오류 답이면) 다섯 번을 채우지 않는다.
    try testing.expectEqual(Action{ .grow = 8 }, s.next(.{ .now_ms = 0, .parked = .{ .call = 8, .kind = .grow } }));
    s.kicking(60, 0);
    try testing.expectEqual(Action.kick, s.next(.{ .now_ms = kick_ms }));
    s.kicking(61, kick_ms);
    try testing.expect(s.answered(61, false));
    try testing.expectEqual(Action{ .fail = 8 }, s.next(.{ .now_ms = kick_ms + 1 }));
}

test "잃은 답: 찍는 동안 새 문서가 서고 2 초, 아니면 10 초 — 보내기 전에 선 문서는 세지 않는다" {
    try testing.expect(!lost(1_000, 0, 1_000 + shot_ms - 1));
    try testing.expect(lost(1_000, 0, 1_000 + shot_ms));
    try testing.expect(!lost(1_000, 1_020, 1_020 + commit_grace_ms - 1));
    try testing.expect(lost(1_000, 1_020, 1_020 + commit_grace_ms));
    try testing.expect(!lost(1_000, 999, 1_000 + commit_grace_ms));
    try testing.expect(!swept(1_000, 0, 1_000 + shot_ms) and swept(1_000, 1_000, 1_000 + commit_grace_ms)); // 느린 것은 휩쓸린 것이 아니다
}

/// 숨은 탭의 kick 하나와 그 답.
fn kicked(s: *Shot, id: i32, now_ms: i64) !void {
    s.kicking(id, now_ms);
    try testing.expect(s.answered(id, true));
}

test "숨은 탭의 크기: 조용해지면 kick, 바라는 크기로 잇달아 두 번 그려질 때까지 — 스크린샷이 기다리면 곧" {
    var s: Shot = .{};
    s.markStale(1_000);
    try testing.expectEqual(Action.wait, s.next(.{ .now_ms = 1_000 + settle_ms - 1, .hidden = true }));
    try testing.expectEqual(Action.kick, s.next(.{ .now_ms = 1_000 + settle_ms, .hidden = true }));
    try kicked(&s, 1, 1_100);
    const shot: Input = .{ .now_ms = 1_110, .hidden = true, .parked = .{ .call = 3, .kind = .free } };
    var drawn = shot;
    drawn.painted = true;
    try testing.expectEqual(Action.kick, s.next(drawn)); // 한 번은 바꾸기 전의 같은 크기일 수 있다
    try kicked(&s, 2, 1_110);
    try testing.expectEqual(Action.kick, s.next(shot)); // 사이 크기로 그렸다 — 처음부터
    try kicked(&s, 3, 1_110);
    try testing.expectEqual(Action.kick, s.next(drawn));
    s.kicking(4, 1_110);
    try testing.expectEqual(Action.wait, s.next(drawn));
    try testing.expect(s.answered(4, true));
    try testing.expectEqual(Action{ .send = 3 }, s.next(drawn));
    // 끝내 그 크기가 아니어도 붙잡아 두지 않는다.
    s.markStale(2_000);
    try testing.expectEqual(Action.kick, s.next(shot)); // 기다리는 호출이 있다 — 조용해지기를 기다리지 않는다
    for (1..max_kicks) |i| {
        try kicked(&s, @intCast(10 + i), 2_000);
        try testing.expectEqual(Action.kick, s.next(shot));
    }
    try kicked(&s, 20, 2_000);
    try testing.expectEqual(Action{ .send = 3 }, s.next(shot));
}

test "숨은 탭의 크기: 답이 없으면(이동하는 순간) 시한 뒤에 보내고, 그 사이 또 바뀌면 다시, 보이거나 죽은 탭은 하지 않는다" {
    var s: Shot = .{};
    const parked: Parked = .{ .call = 3, .kind = .direct };
    s.markStale(2_000);
    try testing.expectEqual(Action.wait, s.next(.{ .now_ms = 2_000, .hidden = true, .parked = parked, .busy = true })); // 앞 그림이 끝난 뒤
    try testing.expectEqual(Action.kick, s.next(.{ .now_ms = 2_000, .hidden = true, .parked = parked }));
    s.kicking(3, 2_000);
    try testing.expect(!s.moving());
    try testing.expectEqual(Action{ .send = 3 }, s.next(.{ .now_ms = 2_000 + kick_ms, .hidden = true, .parked = parked }));
    s.markStale(3_000);
    try testing.expectEqual(Action.kick, s.next(.{ .now_ms = 3_100, .hidden = true }));
    s.kicking(4, 3_100);
    s.markStale(3_105);
    try testing.expectEqual(Action.wait, s.next(.{ .now_ms = 3_100 + kick_ms - 1, .hidden = true }));
    try testing.expectEqual(Action.kick, s.next(.{ .now_ms = 3_100 + kick_ms, .hidden = true })); // 또 바뀐 것
    s = .{};
    s.markStale(5_000);
    try testing.expectEqual(Action.release, s.next(.{ .now_ms = 6_000, .hidden = false }));
    s.markStale(5_000);
    try testing.expectEqual(Action.release, s.next(.{ .now_ms = 6_000, .hidden = true, .alive = false }));
}

test "렌더러가 떨어지면 기다리지 않고 되돌린다, 되돌린 크기로 그려지지 않은 숨은 탭은 다시 본다" {
    var s: Shot = .{ .phase = .aborted };
    try testing.expect(s.moving());
    try testing.expectEqual(Action.finish, s.next(.{ .now_ms = 0, .busy = true }));
    try testing.expectEqual(Action.release, s.next(.{ .now_ms = 0 }));
    for ([_]bool{ true, false }) |hidden| {
        s = .{ .phase = .shrinking, .kicks = 1 };
        s.kicking(1, 0);
        try testing.expectEqual(Action.finish, s.next(.{ .now_ms = kick_ms, .hidden = hidden, .painted = true }));
        try testing.expectEqual(hidden, s.stale); // 답이 오지 않았다
    }
    s = .{ .phase = .shrinking, .kicks = max_kicks };
    try kicked(&s, 1, 0);
    try testing.expectEqual(Action.finish, s.next(.{ .now_ms = 1, .hidden = true }));
    try testing.expect(s.stale);
}

test "번호 대역은 다른 사용처와 겹치지 않는다" {
    try testing.expect(id_base > 1_000_000); // 권한·알림의 작은 번호(+1 씩)
    try testing.expect(id_end <= @import("devtools_link.zig").id_base);
    try testing.expect(id_end <= 1 << 23); // `input.edit_key_id`
}
