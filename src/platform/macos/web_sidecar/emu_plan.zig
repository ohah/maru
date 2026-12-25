//! 기기 흉내의 명령 열(W9e① — docs/plans/web-osr-backend.md 「W9e① 결정·실측」 §7). CEF 를 모른다 — 탭마다 maru 가 바란 상태(`want` —
//! `emulation` frame 그대로), Chromium 에 걸어 둔 것(`sent` — 명령 종류마다 인자 JSON 의 해시), 렌더러가 살아 있는가(`alive`), 맨 위 페이지가
//! grant 사이트 안인가(`on_site`), pane 크기(`pane_w`·`pane_h` DIP)를 쥐고 **무엇을 보낼지**(명령과 그 인자 JSON)만 정한다. 보내기·답 받기는
//! `emulation.zig` 가 한다(`net_domain.zig` 와 `blocking.zig` 의 나눔과 같다).
//!
//! 규칙(실측 근거는 계획 §1):
//!   - **바뀐 것만** 보낸다 — 종류마다 지금 바라는 인자 JSON 의 해시가 건 것과 다를 때만(같은 값을 다시 보내지 않는다 — E20 비용은 작지만
//!     metrics 를 다시 걸면 그 문서가 다시 배치된다).
//!   - **렌더러가 없으면 아무것도 보내지 않는다**(빈 열). 렌더러가 죽은 탭에 `setDeviceMetricsOverride` 를 보내면 sidecar 가 통째로 죽었다
//!     (E11 — 세 번). 이미 건 흉내는 Chromium 이 새 렌더러에 다시 건다(E4) — 되살아나면 그동안 쌓인 **차이만** 보낸다.
//!   - 사이트에 묶인 탭(사용자 탭 — 사용자 결정 Q1)이 사이트 밖이면 **모두 지운다**(돌아오면 다시 건다).
//!   - 사이트 밖 문서에서 사이트 안으로 가는 이동은 **커밋까지 탭 전체에 아무것도 걸지 않는다**(`hold` — `heldUntilCommit`): 그 홉의 주 프레임 문서
//!     요청 하나에만 흉내 `User-Agent`·`Accept-Language`·client hints 를 직접 넣고(`injection` — `emu_inject.zig` 가 IO 스레드에서), 모든 무리는 새
//!     문서의 커밋(`navigate`)에서 건다. 화면 흉내를 홉에서 걸면 응답을 기다리는 동안 옛(밖의) 문서가 흉내 폭·배율을 봤고(옮긴 판 검증 2 회차), UA
//!     호출을 홉에서 걸면 그 옛 문서가 만든 iframe·form 대상·Worker 의 요청이 허락하지 않은 사이트로 흉내 UA·Accept-Language 를 실었다(집중 검증
//!     1 회차 — 밖의 페이지는 느린 주소로 그 기다림을 늘릴 수 있다; 사용자 결정 2026-11-12 「그 한 요청만 머리를 직접 넣기」).
//!   - 지움의 꼴: 미디어는 네 기능 이름을 모두 빈 값으로(`{}` 는 forced-colors 를 지우지 않았다 — E17), UA 는 `{"userAgent":""}`, 시간대는
//!     `{"timezoneId":""}`, 언어는 `{}`, 색각은 `{"type":"none"}`, 화면은 `Emulation.clearDeviceMetricsOverride`, 터치는 `{"enabled":false}`.
//!   - UA 와 언어의 머리 쪽(`Accept-Language`)은 **한 호출**이다(`setUserAgentOverride` — 뒤 호출에 acceptLanguage 가 없으면 기본으로 돌아간다,
//!     E7). UA 흉내가 없으면 `userAgent:""` 에 acceptLanguage 만 — 기본 UA·client hints 를 그대로 둔다(E7).
//!   - 화면은 pane 에 맞춰 줄인다(사용자 결정 Q3 — Chromium 의 `scale`): fit = min(1, pane 폭 / 흉내 폭, pane 높이 / 흉내 높이). pane 크기가
//!     바뀌면 다시 셈해 다시 보낸다(Chromium 은 셈하지 않는다 — E2).
//!   - 위치는 CDP 를 여기서 보내지 않는다 — W5b2 와 한 칸(`permissions.zig`)이 건다. 이 표는 「무엇을 바라는가」 만 정한다.
//!
//! W9e②: 무리 `cpu`(`Emulation.setCPUThrottlingRate` — 지움은 `{"rate":1}`)와 풀림 회차 — sidecar 가 혼자 푼 무리(사람이 몸·CPU 를 나누는 남의
//! 프레임)는 maru 가 그 무리를 지운 frame 을 보낼 때까지 걸지 않는다(PLAN v2 §5.3 — 그 사이 온 덧쓰기·재생이 풀린 조건을 다시 걸지 않게).
//! 네트워크 조건은 이 표가 바람만 정하고(`target`) 걸기는 `net_domain` 이 한다(같은 Network 도메인 — `blocking.zig`).
//!
//! 시험이 증명하는 것: 바뀐 것만 명령, 지움 꼴(미디어 네 이름 빈 값·UA ""·시간대 ""·언어 {}·색각 none), 죽은 동안 빈 열·되살아나면 쌓인 차이만,
//! metrics 는 살아 있을 때만(변이: 이 검사를 지우면 시험이 실패한다), 사이트 밖 모두 지움·돌아오면 다시, 밖→안 홉의 기다림(탭 전체에 아무것도·상태는 밖,
//! 그 홉의 문서 요청에 넣을 머리 — 넣지 않는 경우·client hints 의 꼴·Accept-Language 의 q 값), fit 셈과 resize, 답 받기의 마스크·까닭, 번호 대역,
//! 거꾸로 경주 게이트(`Tab.gateWanted`·`Gate`·`docChanging` — 사용자 결정 2026-11-14: 언제 지움의 답을 기다리는가·홉과 어긋나지 않음·줄의 규칙·
//! 가상 홉 뒤 되돌림·`javascript:`).

const std = @import("std");
const protocol = @import("web_sidecar_protocol");

const msg = protocol.message;
const emu_fields = protocol.emu_fields;
const net_policy = protocol.net_policy;

/// 흉내의 CDP 번호 대역 — 다른 사용처와 겹치지 않는다(권한·알림 수만 번대, 엄격 [1<<27, 1<<27 + 1<<20), 본문 [1<<28, 1<<29),
/// DevTools [1<<29, 1<<30), 미디어 [1<<30, ..)). 계획 v2 §5 는 [1<<28, 1<<29) 라 적었지만 그 자리는 `net_body_table` 의 대역이다(코드).
pub const id_base: i32 = 1 << 26;
pub const id_end: i32 = (1 << 26) + (1 << 20);

/// 명령 종류 — 차례가 보내는 차례다(화면 → 터치 → 머리 → 언어 → 시간대 → 미디어 → 색각 → 위치 → CPU).
pub const Kind = enum(u4) { metrics, touch, ua, locale, timezone, media, vision, geo, cpu };
pub const kind_count = 9;

/// 걸어 둔 값이 무엇인지 모른다(답을 받기 전에 DevTools 가 떨어졌다) — 다음 계획이 다시 보낸다.
const unknown_hash: u64 = std.math.maxInt(u64);

pub const Cmd = struct {
    kind: Kind,
    /// 참 = 건다(`set`), 거짓 = 지운다.
    set: bool,
    /// CDP 메서드(위치는 빈 글 — `permissions.zig` 가 건다).
    method: []const u8,
    /// 인자 JSON(`Cmds.buf` 를 빌린다). 위치는 `geo` 를 본다.
    params: []const u8,
    /// 위치: 좌표(`unavailable` 이면 「없음」). set 거짓이면 maru 의 W5b2 상태로 돌린다.
    geo: struct { unavailable: bool = false, latitude: f64 = 0, longitude: f64 = 0, accuracy: f64 = 0 } = .{},
};

pub const Cmds = struct {
    items: [kind_count]Cmd = undefined,
    len: usize = 0,
    buf: [6 * 1024]u8 = undefined,
    used: usize = 0,

    pub fn slice(self: *const Cmds) []const Cmd {
        return self.items[0..self.len];
    }
};

/// 명령 종류의 무리(마스크 — `emulation_state`). UA 호출은 UA 흉내가 없으면 언어 무리다(Accept-Language 만 실었다).
pub fn groupOf(kind: Kind, ua_set: bool) msg.EmuGroup {
    return switch (kind) {
        .metrics, .touch => .viewport,
        .ua => if (ua_set) .user_agent else .locale,
        .locale => .locale,
        .timezone => .timezone,
        .media => .media,
        .vision => .vision,
        .geo => .geolocation,
        .cpu => .cpu,
    };
}

const cpu_bit: u16 = @as(u16, 1) << @backingInt(msg.EmuGroup.cpu);
const net_bit: u16 = @as(u16, 1) << @backingInt(msg.EmuGroup.network);

pub const Status = enum { idle, pending, ok, failed };

/// 사이트 안으로 가는 이동이 커밋되기 전(사이트 밖 문서가 아직 보인다) 미루는 종류인가 — **모두**. 실측(CEF 154, 판정 `emu-site-bound-slow-hop`):
/// 화면을 홉에서 걸면 옛 문서가 기다림 내내 화면·배율 흉내를 봤고(시간대·언어·터치·미디어는 보지 않았다 — DevTools 가 커밋까지 렌더러 쪽 명령을
/// 붙잡는 것으로 보인다), UA 호출(`.ua` — UA·client hints·Accept-Language)을 홉에서 걸면 렌더러 쪽(navigator·옛 문서의 fetch)은 붙잡혔지만
/// 브라우저 쪽에서 만드는 이동 요청 — 옛 문서가 만든 iframe 문서·form 대상·dedicated Worker 스크립트 — 이 곧 흉내 머리를 싣고 허락하지 않은
/// 사이트로 갔다(집중 검증 1 회차 SEVERE). 그 홉의 문서 요청 하나는 `Tab.injection` 이 머리로 직접 채운다(사용자 결정 2026-11-12). 렌더러 쪽 명령은
/// 홉에서 보내도 Chromium 이 이동 동안 붙잡아 커밋 뒤에 닿으므로 미뤄서 잃는 것은 없다 — 새 문서의 첫 스크립트와는 겨룬다(그 사이트의 렌더러가 이미 떠
/// 있으면 — 밖의 문서가 품은 그 사이트 iframe, 또는 응답을 기다리는 동안 미리 뜬 렌더러 — 가끔 수 ms 진다: 사용자 결정 2026-11-12 「받아들이고 문서에 적기」,
/// 판정 `emu-site-bound-reused-renderer`·`emu-site-bound-slow-hop` 의 `-first-script(obs)`).
pub fn heldUntilCommit(kind: Kind) bool {
    _ = kind;
    return true;
}

/// fit 셈의 단일 출처는 `emu_fields.fitScale`(maru 도 같은 셈으로 결과의 `fit_scale` 을 미리 보인다).
pub const fitScale = emu_fields.fitScale;

/// maru 가 바란 상태의 사본 — `emulation` 몸통을 그대로 쥔다(풀면 글은 이 버퍼를 빌린다).
const Stored = struct {
    bytes: [emu_fields.max_emulation_body_bytes]u8 = undefined,
    len: usize = 0,

    fn put(self: *Stored, v: msg.Emulation) !void {
        var cursor = protocol.wire.Cursor.init(&self.bytes);
        try emu_fields.writeEmulation(&cursor, v);
        self.len = cursor.pos;
    }

    fn get(self: *const Stored) ?msg.Emulation {
        if (self.len == 0) return null;
        var cursor = protocol.wire.ReadCursor.init(self.bytes[0..self.len]);
        return emu_fields.readEmulation(&cursor) catch null;
    }
};

/// 페이지가 보는 화면(CSS px)과 기기 배율.
pub const Viewport = struct { width: u32, height: u32, dsf: f32 };

pub const Tab = struct {
    want: Stored = .{},
    generation: u32 = 0,
    /// 종류마다 Chromium 에 걸어 둔 인자 JSON 의 해시(0 = 지움 — 처음 상태, `unknown_hash` = 모름).
    sent: [kind_count]u64 = @splat(0),
    status: [kind_count]Status = @splat(.idle),
    /// 종류마다 그 무리가 UA 흉내였는가(UA 호출의 무리 — 걸 때의 것).
    ua_was_set: bool = false,
    reason: msg.EmuFailReason = .none,
    alive: bool = true,
    on_site: bool = true,
    /// 사이트 안으로 가는 주 프레임 이동이 커밋 전이고 지금 보이는 문서는 사이트 밖이다 — 탭 전체에는 아무것도 걸지 않고(`heldUntilCommit`) 그 홉의
    /// 문서 요청에만 머리를 넣는다(`injection`). 상태는 사이트 밖으로 알린다(maru 의 입력 줄임·테두리는 옛 문서에 걸리지 않는다). 커밋·끊김·오류
    /// 페이지(`navigate`)가 끈다.
    hold: bool = false,
    /// 사이트에 묶인 흉내를 실을 자식 DevTools 세션(`Session`)이 아직 붙지 않았다 — 계획은 빈 열이고 상태는 `pending`(쌓인 차이 — `held`). 세션이
    /// ready 가 되면 부른 쪽(`emulation.zig`)이 내리고 계획을 다시 돌린다. root 로 낸 흉내는 그 세션을 떼어도 지워지지 않으므로 섞어 내지 않는다.
    parked: bool = false,
    pane_w: u32 = 0,
    pane_h: u32 = 0,
    /// 마지막으로 보낸 metrics 의 fit(상태가 싣는다).
    fit: f32 = 1,
    /// 스크린샷을 찍으려고 면을 키운 동안 붙들 화면(`capture.zig`) — 화면 흉내가 없을 때만 낸다. 흉내가 아니라 상태에는 싣지 않는다.
    pin: ?Viewport = null,
    /// 흉내를 자식 세션에 거는 탭이다 — 붙들 화면은 root 에 건다(`rootMetrics` — 스크린샷이 root 로 간다). `emulation.run` 이 적는다.
    in_session: bool = false,
    /// W9e②: sidecar 가 혼자 푼 무리(cpu·network 비트)와 그 까닭 — maru 가 그 무리를 뺀 frame 을 보낼 때까지 걸지 않고 상태에 싣는다.
    released: u16 = 0,
    cpu_release: msg.EmuReleaseReason = .none,
    network_release: msg.EmuReleaseReason = .none,

    /// maru 의 새 상태. 사이트가 바뀌었을 수 있다 — `on_site` 는 부른 쪽이 지금 맨 위 호스트로 다시 정한다(`siteCovers`). W9e②: 풀린 무리를
    /// 뺀 frame 이 오면 그 풀림은 maru 가 받았다 — 다음에 그 무리를 실은 frame 은 에이전트가 다시 건 것이다.
    pub fn setWant(self: *Tab, v: msg.Emulation) !void {
        try self.want.put(v);
        self.generation = v.generation;
        if (self.released & cpu_bit != 0 and !v.flags.cpu) {
            self.released &= ~cpu_bit;
            self.cpu_release = .none;
        }
        if (self.released & net_bit != 0 and !v.flags.network) {
            self.released &= ~net_bit;
            self.network_release = .none;
        }
    }

    /// W9e②: 걸린(바라는) 무리를 sidecar 가 혼자 푼다 — 사람이 그 탭을 몸(`human_input`)·CPU 를 나누는 남의 프레임(`process_shared`, cpu 만).
    /// 그 무리를 바라지 않거나 이미 풀었으면 거짓. 참이면 부른 쪽이 계획을 다시 돌리고 상태를 보낸다.
    pub fn release(self: *Tab, group: msg.EmuGroup, why: msg.EmuReleaseReason) bool {
        const w = self.want.get() orelse return false;
        switch (group) {
            .cpu => {
                if (!w.flags.cpu or self.released & cpu_bit != 0) return false;
                self.released |= cpu_bit;
                self.cpu_release = why;
            },
            .network => {
                if (!w.flags.network or self.released & net_bit != 0 or why == .process_shared) return false;
                self.released |= net_bit;
                self.network_release = why;
            },
            else => return false,
        }
        return true;
    }

    pub fn wanted(self: *const Tab) ?msg.Emulation {
        return self.want.get();
    }

    /// 사이트에 묶였으면 그 호스트를 덮는가(묶이지 않았으면 늘 참). 호스트를 모르면(http(s) 가 아니다) 밖이다. IO 스레드의 응답 판단과 같은 셈
    /// (`leaving` — 홉과 떼기가 어긋나지 않게 한 함수).
    pub fn siteCovers(self: *const Tab, host: ?[]const u8) bool {
        const w = self.want.get() orelse return true;
        if (!w.flags.site_bound) return true;
        return !leaving(w.site, host);
    }

    /// 지금 걸려야 하는 상태(사이트 밖이면 빈 상태, 풀린 무리는 뺀다). 네트워크 조건은 `blocking.zig` 가 이것을 보고 건다.
    pub fn target(self: *const Tab) msg.Emulation {
        var w = self.want.get() orelse return .{ .browser = 0 };
        if (w.flags.site_bound and !self.on_site) return .{ .browser = w.browser };
        if (self.released & cpu_bit != 0) {
            w.flags.cpu = false;
            w.cpu_rate = 0;
        }
        if (self.released & net_bit != 0) {
            w.flags.network = false;
            w.flags.offline = false;
            w.latency_ms = 0;
            w.download_kbps = 0;
            w.upload_kbps = 0;
        }
        return w;
    }

    /// W9e②: 네트워크 조건에 지금 걸려야 하는 상태(`emulation.syncConditions` 가 `blocking.zig` 에 넘긴다) — 밖→안 홉의 커밋을 기다리는 동안(`hold`)은
    /// 빈 상태다. W9e① 의 「기다리는 동안 탭 전체에 아무것도 걸지 않는다」(사용자 결정 2026-11-12)를 네트워크 조건에도 — 옛(밖의) 문서와 그 문서가
    /// 만든 요청이 허락하지 않은 사이트에서 지연·느림을 받지 않게(main 위로 옮길 때 더함 — 옛 W9e② 는 `target` 을 그대로 썼다). 커밋(`navigate`)
    /// 뒤의 계획이 건다 — 새 문서의 첫 요청들은 조건보다 앞설 수 있다(E12 꼴).
    pub fn networkTarget(self: *const Tab) msg.Emulation {
        if (self.hold) return .{ .browser = if (self.want.get()) |w| w.browser else 0 };
        return self.target();
    }

    /// 그 종류에 지금 걸려야 하는 상태 — 커밋을 기다리는 동안(`hold`) 미루는 종류(지금은 모두 — `heldUntilCommit`)는 빈 상태.
    fn targetFor(self: *const Tab, kind: Kind) msg.Emulation {
        if (self.hold and heldUntilCommit(kind)) return .{ .browser = if (self.want.get()) |w| w.browser else 0 };
        return self.target();
    }

    /// 무엇을 보낼지 — 바뀐 종류만. 렌더러가 없으면 빈 열(E11), 흉내 세션을 붙이는 동안(`parked`)도 빈 열. 보낸다고 정한 종류는 `sent` 를 그
    /// 값으로 두고 `pending` 이다.
    pub fn plan(self: *Tab, out: *Cmds) void {
        out.* = .{};
        if (!self.alive or self.parked) return;
        const tm = self.targetFor(.metrics);
        self.fit = if (tm.flags.viewport) fitScale(self.pane_w, self.pane_h, tm.width, tm.height) else 1;
        inline for (@import("type_info_fields").fields(Kind)) |f| {
            const kind: Kind = @fromBackingInt(@intCast(f.value));
            if (kind == .metrics and self.pinned() and !self.in_session) self.planPin(out) else self.planKind(kind, self.targetFor(kind), out);
        }
    }

    /// 지금 걸려야 하는 화면 흉내.
    pub fn viewport(self: *const Tab) ?Viewport {
        const t = self.targetFor(.metrics);
        return if (t.flags.viewport) .{ .width = t.width, .height = t.height, .dsf = t.dsf } else null;
    }

    fn pinned(self: *const Tab) bool {
        return self.pin != null and self.viewport() == null;
    }

    /// 찍는 동안 root 에 걸 화면 인자(`in_session` 인 탭 — 까닭은 `emulation.zig` 의 「찍는 동안의 화면」). 흉내도 붙든 것도 없으면 null.
    pub fn rootMetrics(self: *const Tab, buf: []u8) ?[]const u8 {
        if (self.viewport() == null) return pinParams(self.pin orelse return null, buf) catch null;
        var cmd: Cmd = .{ .kind = .metrics, .set = false, .method = "", .params = "" };
        const params = buildParams(.metrics, self.targetFor(.metrics), self.fit, buf, &cmd) catch return null;
        return if (cmd.set) params else null;
    }

    /// 걸어 둔 화면이 다른 것에 덮였다 — 다음 계획이 다시 보낸다(걸 것이 없으면 지움을).
    pub fn metricsLost(self: *Tab) void {
        self.sent[@backingInt(Kind.metrics)] = unknown_hash;
    }

    /// 붙든 화면을 건다 — 답을 기다리지 않고(`idle`) 상태에도 보이지 않는다. 방향(`screenOrientation`)은 적지 않는다: 페이지가 방향 바뀜을 보지 않게.
    fn planPin(self: *Tab, out: *Cmds) void {
        const p = self.pin.?;
        const i = @backingInt(Kind.metrics);
        const params = pinParams(p, out.buf[out.used..]) catch return;
        const raw = std.hash.Wyhash.hash(i, params);
        const h: u64 = if (raw == 0 or raw == unknown_hash) 1 else raw;
        if (h == self.sent[i]) return;
        out.used += params.len;
        out.items[out.len] = .{ .kind = .metrics, .set = true, .method = "Emulation.setDeviceMetricsOverride", .params = params };
        out.len += 1;
        self.sent[i] = h;
        self.status[i] = .idle;
    }

    fn pinParams(p: Viewport, buf: []u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "{{\"width\":{d},\"height\":{d},\"deviceScaleFactor\":{d},\"mobile\":false}}", .{ p.width, p.height, p.dsf });
    }

    fn planKind(self: *Tab, kind: Kind, t: msg.Emulation, out: *Cmds) void {
        const i = @backingInt(kind);
        var cmd: Cmd = .{ .kind = kind, .set = false, .method = "", .params = "" };
        const rest = out.buf[out.used..];
        const params = buildParams(kind, t, self.fit, rest, &cmd) catch return; // 버퍼는 가장 큰 인자를 담는다(시험) — 못 담으면 보내지 않는다
        const h: u64 = if (!cmd.set) 0 else blk: {
            // 위치는 값의 바이트로(구조체 그대로는 채움 바이트가 정해지지 않아 같은 값이 다른 해시가 된다).
            var gb: [25]u8 = undefined;
            if (kind == .geo) {
                std.mem.writeInt(u64, gb[0..8], @bitCast(cmd.geo.latitude), .little);
                std.mem.writeInt(u64, gb[8..16], @bitCast(cmd.geo.longitude), .little);
                std.mem.writeInt(u64, gb[16..24], @bitCast(cmd.geo.accuracy), .little);
                gb[24] = @intFromBool(cmd.geo.unavailable);
            }
            const raw = std.hash.Wyhash.hash(@backingInt(kind), if (kind == .geo) &gb else params);
            break :blk if (raw == 0 or raw == unknown_hash) 1 else raw;
        };
        if (h == self.sent[i]) return;
        cmd.params = params;
        out.used += params.len;
        out.items[out.len] = cmd;
        out.len += 1;
        self.sent[i] = h;
        self.status[i] = if (cmd.set) .pending else .idle;
        if (kind == .ua) self.ua_was_set = t.flags.ua;
        if (kind == .geo) self.status[i] = if (cmd.set) .ok else .idle; // 위치는 답을 기다리지 않는다(`permissions.zig` 가 곧 건다)
    }

    /// W9e②: 걸지 않기로 했다(CPU 를 나누는 남의 프레임 — `process_shared`). 그 종류는 실패이고 걸어 둔 것은 지움으로 친다(부른 쪽이 지움을
    /// 보낸다 — 앞 값이 남지 않게).
    pub fn refuse(self: *Tab, kind: Kind, why: msg.EmuFailReason) void {
        const i = @backingInt(kind);
        self.status[i] = .failed;
        self.sent[i] = 0;
        if (self.reason == .none) self.reason = why;
    }

    /// 보내지 못했다(`send_dev_tools_message` 가 0) — 그 종류는 실패, 다음 바뀜에 다시.
    pub fn sendFailed(self: *Tab, kind: Kind) void {
        if (kind == .metrics and self.pinned()) return; // 흉내가 아니다 — maru 에 실패로 알리지 않는다
        self.status[@backingInt(kind)] = .failed;
        if (self.reason == .none) self.reason = .cdp_error;
    }

    /// CDP 의 답. `err_json` 은 실패의 오류 객체(까닭을 가른다 — 「already in effect」 는 같은 프로세스의 팝업이 쥔 것: E13).
    pub fn answered(self: *Tab, kind: Kind, ok: bool, err_json: []const u8) void {
        const i = @backingInt(kind);
        if (self.status[i] != .pending) return;
        if (ok) {
            self.status[i] = .ok;
            return;
        }
        self.status[i] = .failed;
        const why: msg.EmuFailReason = if (std.mem.indexOf(u8, err_json, "already in effect") != null)
            .process_shared_conflict
        else if (kind == .timezone and std.ascii.findIgnoreCase(err_json, "invalid timezone") != null)
            .timezone_unknown
        else
            .cdp_error;
        if (self.reason == .none) self.reason = why;
    }

    /// DevTools 가 떨어졌다(렌더러가 죽음 등) — 답을 기다리던 종류는 걸렸는지 모른다: 다음 계획이 다시 보낸다.
    pub fn detached(self: *Tab) void {
        for (&self.status, &self.sent) |*st, *s| if (st.* == .pending) {
            st.* = .idle;
            s.* = unknown_hash;
        };
    }

    pub fn rendererGone(self: *Tab) void {
        self.alive = false;
        self.pin = null; // 찍던 것은 끝났다 — 걸린 것은 되살아난 뒤의 계획이 지운다
        self.detached();
    }

    /// 흉내를 실은 자식 세션을 뗐다·잃었다 — Chromium 은 그 세션이 건 흉내를 세션과 함께 지운다(`Target.detachFromTarget` — 브라우저 쪽 머리와
    /// 렌더러 쪽 덮어쓰기 모두). 그래서 세션에 실린 종류(위치 빼고 — 위치는 `permissions.zig` 가 root 에서 건다)는 지운 것(`sent` 0)이고 답을 더
    /// 기다리지 않는다(뗀 세션의 답은 세션과 함께 버려질 수 있다 — 기다리면 `pending` 이 계속 참이었다, ATTACK2 A2-2). 다음 계획이 사이트 안이면 새
    /// 세션으로 모두 다시 건다.
    pub fn sessionGone(self: *Tab) void {
        for (&self.status, &self.sent, 0..) |*st, *s, i| {
            if (i == @backingInt(Kind.geo)) continue;
            s.* = 0;
            if (st.* != .failed) st.* = .idle;
        }
    }

    /// 길(root ↔ 세션)을 바꾸기 전에 옛 길에 건 것을 모두 지울 명령(위치 빼고). 지움을 낸다고 정한 종류는 `sent` 0 이다(ATTACK2 A2-1 — maru 는
    /// 마지막 상태만 보내므로 묶이지 않은 흉내에서 묶인 흉내로 곧 바뀔 수 있다: root 에 건 것은 세션을 떼도 남는다).
    pub fn planClear(self: *Tab, out: *Cmds) void {
        out.* = .{};
        if (!self.alive) return; // 죽은 렌더러에는 내지 않는다(E11) — 되살아난 뒤 그 길의 계획이 정한다
        const empty: msg.Emulation = .{ .browser = if (self.want.get()) |w| w.browser else 0 };
        inline for (@import("type_info_fields").fields(Kind)) |f| {
            const kind: Kind = @fromBackingInt(@intCast(f.value));
            if (kind != .geo) self.planKind(kind, empty, out);
        }
    }

    /// 새 렌더러(주 프레임 `on_load_start`) — 참이면 부른 쪽이 계획을 다시 돌린다.
    pub fn rendererBack(self: *Tab) bool {
        if (self.alive) return false;
        self.alive = true;
        return true;
    }

    /// 맨 위 문서가 섰다(커밋 — `on_load_start`) 또는 이동이 끊겨 옛 문서가 남았다: 그 문서의 호스트로 사이트 안팎을 정하고 커밋 기다림을 끝낸다.
    /// 바뀌었으면 참(부른 쪽이 계획을 다시 돌린다).
    pub fn navigate(self: *Tab, host: ?[]const u8) bool {
        const now = self.siteCovers(host);
        const changed = now != self.on_site or self.hold;
        self.on_site = now;
        self.hold = false;
        return changed;
    }

    /// 주 프레임 이동 홉(`on_before_browse` — 커밋 전, 리다이렉트마다)의 호스트와 지금 보이는(커밋된) 문서의 호스트. 사이트 밖 문서에서 사이트 안으로
    /// 가면 커밋까지 탭 전체에 아무것도 걸지 않고 그 홉의 문서 요청에만 머리(`hold` — `injection`), 안에서 안이면 모두, 밖으로 가면 곧 모두 지운다.
    /// 바뀌었으면 참.
    pub fn hop(self: *Tab, host: ?[]const u8, shown: ?[]const u8) bool {
        const now = self.siteCovers(host);
        const hold = now and !self.siteCovers(shown);
        if (now == self.on_site and hold == self.hold) return false;
        self.on_site = now;
        self.hold = hold;
        return true;
    }

    /// maru 가 시작한 주 프레임 이동(주소·뒤로·앞으로·우클릭 메뉴의 뒤로·앞으로)이 `dest`(그 문서의 호스트 — 모르면 null, 밖)으로 갈 때 먼저 지우고 그
    /// 답을 기다려야 하는가(거꾸로 경주 게이트 — 사용자 결정 2026-11-14 「maru 가 시작한 이동만 막기」). 사이트 안 문서에 걸린 흉내가 있고 대상이 사이트
    /// 밖일 때만 — 홉(`hop`)이 안→밖으로 지우는 바로 그 경우다(같은 `siteCovers` — 게이트와 홉이 어긋나지 않는다). 캐시에서 오는 뒤로는 홉에서 커밋까지가
    /// 짧아, 홉에서 낸 지움이 이동 동안 붙잡혔다가 새 렌더러에 옛 상태가 선 뒤에야 닿았다(실측 — 부하 22 에서 27/40·21/40 이 첫 스크립트·pageshow 에서
    /// 흉내를 봤다); 이동을 시작하기 **전에** 지움의 답을 받으면 0/40. 렌더러가 죽었거나(보낼 곳이 없다)·밖→안 기다림(`hold` — 걸린 것이 없다)·걸린 CDP
    /// 흉내가 없거나(위치는 브라우저 쪽이라 새 렌더러에 옛 상태로 붙지 않는다)·**다른 주 프레임 이동이 진행 중**(`nav_in_progress` — 이동이 시작된 뒤 낸
    /// 렌더러 쪽 명령은 커밋까지 답이 오지 않아(실측 0/6) 기다림은 시한만큼 늦기만 한다)이면 거짓 — 지금처럼 곧 이동한다.
    pub fn gateWanted(self: *const Tab, dest: ?[]const u8, nav_in_progress: bool) bool {
        if (!self.alive or self.hold or nav_in_progress or !self.on_site) return false;
        const w = self.want.get() orelse return false;
        if (!w.flags.site_bound or self.siteCovers(dest)) return false;
        for (self.sent, 0..) |s, i| if (s != 0 and i != @backingInt(Kind.geo)) return true;
        return false;
    }

    /// 밖→안 홉을 기다리는 동안(`hold`) 그 홉의 주 프레임 문서 요청 하나에 넣을 머리 — UA·언어 흉내가 있을 때만(아니면 거짓, `out` 은 그대로).
    /// 탭 전체의 걸기는 커밋까지 미루므로(`heldUntilCommit`) 허락한 사이트로 가는 그 요청만 흉내 머리를 싣는다(사용자 결정 2026-11-12). 지움·철회·
    /// 다른 사이트로 바뀐 `emulation`(부른 쪽이 `hop` 을 다시 돌린다)·커밋·끊김은 `hold` 를 내리거나 흉내를 비워 거짓이 된다.
    pub fn injection(self: *const Tab, out: *Inject) bool {
        if (!self.hold or !self.on_site) return false;
        const w = self.want.get() orelse return false;
        if (!w.flags.site_bound or !(w.flags.ua or w.flags.locale)) return false;
        out.* = Inject.build(w) catch return false; // 버퍼는 가장 큰 흉내를 담는다(시험) — 못 담으면 넣지 않는다(흉내 머리가 한 요청 늦을 뿐)
        return true;
    }

    /// pane 크기(DIP) — 흉내 화면이 있고 fit 이 바뀌면 참.
    pub fn resize(self: *Tab, w: u32, h: u32) bool {
        self.pane_w = w;
        self.pane_h = h;
        const t = self.targetFor(.metrics);
        if (!t.flags.viewport) return false;
        return fitScale(w, h, t.width, t.height) != self.fit;
    }

    /// 아직 답을 기다리는 종류가 있는가.
    pub fn waiting(self: *const Tab) bool {
        for (self.status) |s| if (s == .pending) return true;
        return false;
    }

    /// 죽은 동안(상태 `waiting_renderer`)·흉내 세션을 붙이는 동안(`parked` — 상태는 그냥 `pending`) 쌓인 바뀜이 있는가 — 계획을 돌려 보지 않고,
    /// 바라는 것과 건 것이 다른 종류가 있는지만.
    pub fn held(self: *const Tab) bool {
        if (self.alive and !self.parked) return false;
        var copy = self.*;
        copy.alive = true;
        copy.parked = false;
        var cmds: Cmds = .{};
        copy.plan(&cmds);
        return cmds.len > 0;
    }

    /// `emulation_state` — 무리마다 걸림(걸린 종류가 모두 답 `ok`)·실패(하나라도 실패), 지운 종류는 셈하지 않는다.
    pub fn state(self: *const Tab, browser: msg.BrowserId) msg.EmulationState {
        var active: u16 = 0;
        var failed: u16 = 0;
        var pending: u16 = 0;
        for (self.status, 0..) |st, i| {
            const kind: Kind = @fromBackingInt(@intCast(i));
            if (self.sent[i] == 0 and st != .failed) continue;
            const bit: u16 = @as(u16, 1) << @backingInt(groupOf(kind, self.ua_was_set));
            switch (st) {
                .ok => active |= bit,
                .failed => failed |= bit,
                .pending => pending |= bit,
                .idle => {},
            }
        }
        active &= ~(failed | pending);
        // 풀린 무리는 걸려 있지 않다고 답한다 — 렌더러가 죽은 동안 풀면 지움을 아직 못 냈어도(새 렌더러에서 낸다) 「걸림」 과 「풀림」 이 함께
        // 서면 wire 가 그 상태를 거절해 maru 가 풀림을 받지 못했다(구현 적대 리뷰 2 회차 M-b).
        active &= ~self.released;
        const t = self.targetFor(.metrics);
        return .{
            .browser = browser,
            .generation = self.generation,
            .on_site = self.on_site and !self.hold,
            .alive = self.alive,
            .pending = pending != 0 or self.held(),
            .fit_scale = if (t.flags.viewport and self.alive) self.fit else if (t.flags.viewport) fitScale(self.pane_w, self.pane_h, t.width, t.height) else 1,
            .active_mask = active,
            .failed_mask = failed,
            .reason = if (failed != 0) (if (self.reason == .none) .cdp_error else self.reason) else .none,
            .released_mask = self.released,
            .cpu_release = self.cpu_release,
            .network_release = self.network_release,
        };
    }

    /// 새 세대를 받으면 앞 세대의 실패 까닭을 지운다(실패한 종류는 값이 바뀌면 다시 보낸다).
    pub fn newGeneration(self: *Tab) void {
        self.reason = .none;
        for (&self.status, &self.sent) |*st, *s| if (st.* == .failed) {
            st.* = .idle;
            s.* = unknown_hash; // 같은 값이어도 한 번 더 해 본다(같은 세대 안에서는 다시 보내지 않는다)
        };
    }
};

// ── 거꾸로 경주 게이트(사용자 결정 2026-11-14 「maru 가 시작한 이동만 막기」) ─────────────────────────────────────────────

/// 지움의 답을 기다리는 상한(ms — 사용자 결정 2026-11-14). 답은 부하 22 에서도 0.35–0.43 ms 에 왔다(실측 40 판) — 늦는 길은 옛 문서의 주 스레드가 바쁠
/// 때뿐이고 그때 답은 그 일이 끝나야 온다(바쁜 페이지 300 ms: 10/10 시한까지) — 긴 시한은 보호를 더하지 않고 사람의 뒤로를 늦춘다. 시한이 지나면
/// 이동을 그대로 시작한다(지금 동작 — 경주는 남는다).
pub const gate_deadline_ms: i64 = 100;
/// 게이트를 연(이동을 낸) 뒤 이 안에 주 프레임 홉·떠나기 확인·커밋·끊김이 없으면 이동이 일어나지 않은 것으로 보고 지움을 되돌린다(공격 A8 — 기록
/// 이동이 주 프레임을 옮기지 않는 항목 등에서 흉내가 꺼진 채 남지 않게).
pub const gate_safety_ms: i64 = 1000;

/// 게이트가 붙잡는 maru 의 이동 하나(사람의 것이든 아니든 같다 — 막기의 옛 D2 토큰을 낼 때 걸던 `user` 는 2026-11-18 걷었다). 메뉴의 뒤로·앞으로는
/// CEF 의 메뉴 명령과 같다.
pub const GateAction = enum { back, forward, reload, navigate, menu_back, menu_forward };
pub const GateStep = struct { action: GateAction };

/// 탭 하나의 게이트 줄 — 지움의 답을 기다리는 동안 온 maru 의 이동을 차례대로 쥔다. 규칙: 주소 이동은 줄을 그것 하나로 바꾼다(새 주소가 진행 중
/// 이동을 대신한다 — Chrome 과 같다; 주소 사본은 부른 쪽이 하나 쥔다), 뒤로·앞으로·새로고침은 뒤에 붙는다, 줄이 차면 `full` — 부른 쪽이 곧 연다
/// (버리지 않는다 — 지연 상한이 사라지지 않게). 마감은 처음 시작한 때로부터 `gate_deadline_ms` — 다시 걸어도(`restart`) 처음 마감 그대로다.
pub const Gate = struct {
    pub const capacity = 8;
    steps: [capacity]GateStep = undefined,
    len: usize = 0,
    deadline_ms: i64 = 0,
    active: bool = false,

    pub fn start(self: *Gate, now_ms: i64) void {
        self.* = .{ .active = true, .deadline_ms = now_ms + gate_deadline_ms };
    }

    /// 열 때 남은 줄로 다시 기다린다(마감은 처음 것).
    pub fn restart(self: *Gate, deadline_ms: i64, rest: []const GateStep) void {
        self.* = .{ .active = true, .deadline_ms = deadline_ms };
        for (rest) |s| _ = self.push(s);
    }

    pub const Push = enum { queued, full };

    pub fn push(self: *Gate, step: GateStep) Push {
        if (step.action == .navigate) {
            self.steps[0] = step;
            self.len = 1;
            return .queued;
        }
        if (self.len == capacity) return .full;
        self.steps[self.len] = step;
        self.len += 1;
        return .queued;
    }

    pub fn hasNavigate(self: *const Gate) bool {
        for (self.steps[0..self.len]) |s| if (s.action == .navigate) return true;
        return false;
    }

    pub fn due(self: *const Gate, now_ms: i64) bool {
        return self.active and now_ms >= self.deadline_ms;
    }

    /// 줄을 꺼내고 게이트를 닫는다(열기·멈춤).
    pub fn take(self: *Gate, out: *[capacity]GateStep) []const GateStep {
        const n = self.len;
        @memcpy(out[0..n], self.steps[0..n]);
        self.* = .{};
        return out[0..n];
    }
};

/// 그 주소로 가는 이동이 문서를 바꾸는가 — `javascript:` 는 지금 문서 안에서 돌아 커밋이 없다(지우면 흉내가 꺼진 채 남는다 — 공격 A10). 앞의 공백·
/// 제어 문자와 사이의 탭·줄바꿈은 Chromium(GURL)처럼 건너뛰고 스킴은 대소문자를 가리지 않는다. `about:`·`data:`·`file:` 은 문서를 세운다(호스트가
/// 없어 밖 — 홉과 같다). 잘못 가려 게이트해도 이동이 없으면 안전망(`gate_safety_ms`)이 되돌린다.
pub fn docChanging(url: []const u8) bool {
    const want = "javascript:";
    var i: usize = 0;
    while (i < url.len and url[i] <= 0x20) i += 1;
    var k: usize = 0;
    while (i < url.len and k < want.len) : (i += 1) {
        const ch = url[i];
        if (ch == '\t' or ch == '\n' or ch == '\r') continue;
        if (std.ascii.toLower(ch) != want[k]) return true;
        k += 1;
    }
    return k < want.len;
}

// ── 흉내 전용 자식 세션(사용자 결정 2026-11-17 「틈 막기」 — 계획 (g)) ─────────────────────────────────────────────────────
//
// 사이트에 묶인 흉내를 탭의 기본(root) DevTools 연결이 아니라 그 탭 자신의 page 타깃에 붙인 자식 세션(`Target.attachToTarget{flatten}`)으로 낸다.
// 페이지가 사이트 밖으로 가면 홉에서 지금처럼 지움을 내고(브라우저 쪽 머리가 곧 꺼진다), 떠나는 이동의 주 프레임 문서 **응답**에서 그 세션을 통째로
// 뗀다 — 뗀 세션은 새 문서의 렌더러에 붙지 않아, 홉에서 낸 지움이 이동 동안 붙잡혀 새 렌더러에 옛 흉내가 선 뒤에야 닿던 경주(데워진 렌더러에서 보통
// 부하 39/100·무거운 부하 50/50 — 재실측 2026-11-17)가 없다. 떼고 곧 빈 세션을 다시 붙여 다음 사이트 안 커밋에서 다시 건다. 응답이 오지 않는 이동은
// 커밋에서 뗀다(늦은 길 — 지금과 같은 경주). 이 표는 단계만 정한다 — 보내기·답 가르기·IO 의 응답은 `emulation.zig`·`emu_inject.zig`.

/// CDP sessionId·targetId 의 상한(Chromium 은 32 자 16 진 — 넉넉히; `net_body_sw.max_sid_bytes` 와 같다).
pub const max_session_bytes: usize = 64;

/// 흉내 명령이 갈 길. `root` 는 지금 동작(사이트에 묶이지 않은 흉내·붙기 실패), `session` 은 자식 세션, `wait` 은 세션을 붙이는 동안(계획을 멈춘다 —
/// `Tab.parked`).
pub const Route = enum { root, session, wait };

pub const SessionPhase = enum { none, info, attaching, ready };

/// 지금 낼 Target 호출.
pub const SessionStep = enum { none, info, attach };

pub const Session = struct {
    phase: SessionPhase = .none,
    /// root 로 되돌아갔다(붙기가 두 번 실패) — 그 탭이 닫힐 때까지 지금 동작(로그 `fallback root`).
    root: bool = false,
    /// 이 세션으로 걸기를 냈다 — 떼면 그 흉내가 함께 사라진다. 이 동안 IO 가 그 탭의 주 프레임 문서 응답을 본다(무장 — 처리기는 요청이 시작될 때 한
    /// 번 고르므로 「밖으로 가는 홉」 이 아니라 이것으로 무장한다: 사이트 안 주소가 302 로 밖에 보내는 꼴 — ATTACK2 A1-3).
    dirty: bool = false,
    /// 붙기가 한 번 실패해 targetId 를 다시 읽는 중.
    retried: bool = false,
    /// 기다리는 Target 호출의 번호(0 = 없음).
    call: i32 = 0,
    sid_buf: [max_session_bytes]u8 = undefined,
    sid_len: usize = 0,
    target_buf: [max_session_bytes]u8 = undefined,
    target_len: usize = 0,

    pub fn sid(self: *const Session) ?[]const u8 {
        return if (self.phase == .ready and self.sid_len != 0) self.sid_buf[0..self.sid_len] else null;
    }

    pub fn target(self: *const Session) ?[]const u8 {
        return if (self.target_len == 0) null else self.target_buf[0..self.target_len];
    }

    /// 그 탭의 흉내(바람이 사이트에 묶였는가)가 갈 길.
    pub fn route(self: *const Session, site_bound: bool) Route {
        if (!site_bound or self.root) return .root;
        return if (self.phase == .ready) .session else .wait;
    }

    /// 지금 낼 Target 호출 — 묶인 바람이 있고 세션이 없고(호출을 기다리지 않고) 렌더러가 살아 있을 때(죽은 탭에는 내지 않는다 — E11 의 같은 조심).
    /// targetId 를 알면 곧 붙는다(탭의 page 타깃은 이동해도 같다).
    pub fn next(self: *const Session, site_bound: bool, alive: bool) SessionStep {
        if (!site_bound or self.root or !alive or self.phase != .none) return .none;
        return if (self.target_len == 0) .info else .attach;
    }

    /// 그 호출을 냈다(번호 `id`).
    pub fn sent(self: *Session, step: SessionStep, id: i32) void {
        switch (step) {
            .none => return,
            .info => self.phase = .info,
            .attach => self.phase = .attaching,
        }
        self.call = id;
    }

    /// 호출을 내지 못했다 — 붙기 실패와 같다.
    pub fn sendFailed(self: *Session) Outcome {
        self.call = 0;
        return self.failed();
    }

    pub const Outcome = enum { none, attach, ready, root };

    /// `Target.getTargetInfo` 의 답 — targetId 를 쥐고 붙기로(`attach`), 못 읽었으면 실패(`root` 또는 다시).
    pub fn infoAnswered(self: *Session, id: i32, target_id: ?[]const u8) Outcome {
        if (self.phase != .info or id != self.call) return .none;
        self.call = 0;
        const t = target_id orelse return self.failed();
        if (t.len == 0 or t.len > max_session_bytes) return self.failed();
        @memcpy(self.target_buf[0..t.len], t);
        self.target_len = t.len;
        self.phase = .none;
        return .attach;
    }

    /// `Target.attachToTarget` 의 답 — sessionId 를 쥐고 ready(빈 세션), 못 읽었으면 실패.
    pub fn attachAnswered(self: *Session, id: i32, session_id: ?[]const u8) Outcome {
        if (self.phase != .attaching or id != self.call) return .none;
        self.call = 0;
        const s = session_id orelse return self.failed();
        if (s.len == 0 or s.len > max_session_bytes) return self.failed();
        @memcpy(self.sid_buf[0..s.len], s);
        self.sid_len = s.len;
        self.phase = .ready;
        self.dirty = false;
        self.retried = false;
        return .ready;
    }

    /// 실패 — 처음이면 targetId 를 버리고 다시 읽는다(prerender 활성화 등으로 바뀌었을 수 있다 — ATTACK2 A2-7), 두 번째면 root.
    fn failed(self: *Session) Outcome {
        self.phase = .none;
        self.sid_len = 0;
        if (!self.retried) {
            self.retried = true;
            self.target_len = 0;
            return .attach; // 부른 쪽이 `next` 로 다시(이제 `info`)
        }
        self.root = true;
        return .root;
    }

    /// 이 세션으로 걸기를 냈다.
    pub fn applied(self: *Session) void {
        if (self.phase == .ready) self.dirty = true;
    }

    /// 무장 — IO 가 그 탭의 주 프레임 문서 응답을 보고 사이트 밖이면 뗀다.
    pub fn armed(self: *const Session) bool {
        return self.phase == .ready and self.dirty;
    }

    /// 뗐다(응답·커밋·길 바꿈) 또는 잃었다(세션을 찾을 수 없다·root 관찰자 떨어짐) — 새 세션을 붙일 수 있다(targetId 는 쥔다).
    pub fn gone(self: *Session) void {
        self.phase = .none;
        self.call = 0;
        self.sid_len = 0;
        self.dirty = false;
    }
};

/// 사이트 `site`(grant 호스트) 밖인가 — 호스트를 모르면(http(s) 가 아니다) 밖. 홉(`Tab.siteCovers`)과 IO 의 응답 판단이 같은 셈을 쓴다.
pub fn leaving(site: []const u8, host: ?[]const u8) bool {
    return !net_policy.hostCovers(site, host orelse return true);
}

// ── 인자 JSON ───────────────────────────────────────────────────────────────────────────────────────────

const Writer = std.Io.Writer;

fn mediaTypeName(v: msg.EmuMediaType) []const u8 {
    return switch (v) {
        .none => "",
        .screen => "screen",
        .print => "print",
    };
}

fn visionName(v: msg.EmuVision) []const u8 {
    return switch (v) {
        .none => "none",
        .blurred_vision => "blurredVision",
        .reduced_contrast => "reducedContrast",
        .achromatopsia => "achromatopsia",
        .deuteranopia => "deuteranopia",
        .protanopia => "protanopia",
        .tritanopia => "tritanopia",
    };
}

fn schemeName(v: msg.EmuColorScheme) []const u8 {
    return switch (v) {
        .none => "",
        .light => "light",
        .dark => "dark",
    };
}

fn motionName(v: msg.EmuReducedMotion) []const u8 {
    return switch (v) {
        .none => "",
        .reduce => "reduce",
        .no_preference => "no-preference",
    };
}

fn forcedName(v: msg.EmuForcedColors) []const u8 {
    return switch (v) {
        .none => "",
        .active => "active",
        .off => "none",
    };
}

fn contrastName(v: msg.EmuContrast) []const u8 {
    return switch (v) {
        .none => "",
        .more => "more",
        .less => "less",
        .no_preference => "no-preference",
    };
}

fn writeBrandList(s: *std.json.Stringify, list: []const msg.EmuBrand) !void {
    try s.beginArray();
    for (list) |b| {
        try s.beginObject();
        try s.objectField("brand");
        try s.write(b.brand);
        try s.objectField("version");
        try s.write(b.version);
        try s.endObject();
    }
    try s.endArray();
}

/// 그 종류의 인자 JSON 을 `buf` 에 쓴다(지움이면 지움 꼴) — `cmd.set`·`cmd.method`·`cmd.geo` 를 채운다.
pub fn buildParams(kind: Kind, t: msg.Emulation, fit: f32, buf: []u8, cmd: *Cmd) ![]const u8 {
    var w: Writer = .fixed(buf);
    var s: std.json.Stringify = .{ .writer = &w, .options = .{} };
    switch (kind) {
        .metrics => if (t.flags.viewport) {
            cmd.set = true;
            cmd.method = "Emulation.setDeviceMetricsOverride";
            try s.beginObject();
            try s.objectField("width");
            try s.write(t.width);
            try s.objectField("height");
            try s.write(t.height);
            try s.objectField("deviceScaleFactor");
            try s.print("{d}", .{t.dsf});
            try s.objectField("mobile");
            try s.write(t.flags.mobile);
            try s.objectField("scale");
            try s.print("{d:.4}", .{fit});
            try s.objectField("screenOrientation");
            try s.print("{s}", .{if (t.flags.landscape) "{\"type\":\"landscapePrimary\",\"angle\":90}" else "{\"type\":\"portraitPrimary\",\"angle\":0}"});
            try s.endObject();
        } else {
            cmd.method = "Emulation.clearDeviceMetricsOverride";
            try w.writeAll("{}");
        },
        .touch => {
            cmd.method = "Emulation.setTouchEmulationEnabled";
            if (t.flags.viewport and t.flags.touch) {
                cmd.set = true;
                try w.writeAll("{\"enabled\":true,\"maxTouchPoints\":5}");
            } else try w.writeAll("{\"enabled\":false}");
        },
        .ua => {
            cmd.method = "Emulation.setUserAgentOverride";
            if (t.flags.ua or t.flags.locale) {
                cmd.set = true;
                try s.beginObject();
                try s.objectField("userAgent");
                try s.write(if (t.flags.ua) t.ua else "");
                if (t.flags.locale) {
                    try s.objectField("acceptLanguage");
                    try s.write(t.accept_language);
                }
                if (t.flags.ua and t.platform.len != 0) {
                    try s.objectField("platform");
                    try s.write(t.platform);
                }
                if (t.flags.ua and t.flags.hints) {
                    const h = t.hints;
                    try s.objectField("userAgentMetadata");
                    try s.beginObject();
                    try s.objectField("brands");
                    try writeBrandList(&s, h.brands[0..h.brand_count]);
                    if (h.full_count > 0) {
                        try s.objectField("fullVersionList");
                        try writeBrandList(&s, h.full_list[0..h.full_count]);
                    }
                    try s.objectField("platform");
                    try s.write(h.platform);
                    try s.objectField("platformVersion");
                    try s.write(h.platform_version);
                    try s.objectField("architecture");
                    try s.write(h.architecture);
                    try s.objectField("model");
                    try s.write(h.model);
                    try s.objectField("mobile");
                    try s.write(h.mobile);
                    if (h.bitness.len != 0) {
                        try s.objectField("bitness");
                        try s.write(h.bitness);
                    }
                    try s.endObject();
                }
                try s.endObject();
            } else try w.writeAll("{\"userAgent\":\"\"}");
        },
        .locale => {
            cmd.method = "Emulation.setLocaleOverride";
            if (t.flags.locale) {
                cmd.set = true;
                try s.beginObject();
                try s.objectField("locale");
                try s.write(t.icu_locale);
                try s.endObject();
            } else try w.writeAll("{}");
        },
        .timezone => {
            cmd.method = "Emulation.setTimezoneOverride";
            if (t.flags.timezone) {
                cmd.set = true;
                try s.beginObject();
                try s.objectField("timezoneId");
                try s.write(t.timezone);
                try s.endObject();
            } else try w.writeAll("{\"timezoneId\":\"\"}");
        },
        .media => {
            cmd.method = "Emulation.setEmulatedMedia";
            // 지움도 네 기능 이름을 다 싣는다 — `{}` 는 forced-colors 를 지우지 않았다(E17).
            const m: msg.EmuMedia = if (t.flags.media) t.media else .{};
            cmd.set = t.flags.media;
            try s.beginObject();
            try s.objectField("media");
            try s.write(mediaTypeName(m.type));
            try s.objectField("features");
            try s.beginArray();
            const names = [_][]const u8{ "prefers-color-scheme", "prefers-reduced-motion", "forced-colors", "prefers-contrast" };
            const values = [_][]const u8{ schemeName(m.color_scheme), motionName(m.reduced_motion), forcedName(m.forced_colors), contrastName(m.contrast) };
            for (names, values) |n, v| {
                try s.beginObject();
                try s.objectField("name");
                try s.write(n);
                try s.objectField("value");
                try s.write(v);
                try s.endObject();
            }
            try s.endArray();
            try s.endObject();
        },
        .vision => {
            cmd.method = "Emulation.setEmulatedVisionDeficiency";
            cmd.set = t.flags.vision;
            try s.beginObject();
            try s.objectField("type");
            try s.write(visionName(if (t.flags.vision) t.vision else .none));
            try s.endObject();
        },
        .geo => {
            cmd.method = "";
            if (t.flags.geo) {
                cmd.set = true;
                cmd.geo = if (t.flags.geo_unavailable) .{ .unavailable = true } else .{ .latitude = t.latitude, .longitude = t.longitude, .accuracy = t.accuracy };
            }
        },
        // W9e②: 렌더러 프로세스 전체에 걸린다(같은 프로세스의 팝업도 — c1). 1 이 끔(c1).
        .cpu => {
            cmd.method = "Emulation.setCPUThrottlingRate";
            if (t.flags.cpu) {
                cmd.set = true;
                try w.print("{{\"rate\":{d}}}", .{t.cpu_rate});
            } else try w.writeAll("{\"rate\":1}");
        },
    }
    return w.buffered();
}

// ── 밖→안 홉의 문서 요청 하나에 넣는 머리(사용자 결정 2026-11-12 「그 한 요청만 머리를 직접 넣기」) ─────────────────────

/// client hints 머리 중 흉내 metadata 로 값을 셀 수 있는 것(소문자). 이 밖의 `sec-ch-ua*`(full-version·form-factors 등)는 맞출 값을 모르므로
/// 고쳐 쓸 때 뺀다(그 요청 하나는 그 머리가 없다 — 커밋 뒤 요청부터 Chromium 이 흉내 metadata 로 셈한다).
pub const hint_names = [_][]const u8{
    "sec-ch-ua",
    "sec-ch-ua-mobile",
    "sec-ch-ua-platform",
    "sec-ch-ua-platform-version",
    "sec-ch-ua-arch",
    "sec-ch-ua-model",
    "sec-ch-ua-bitness",
    "sec-ch-ua-full-version-list",
    "sec-ch-ua-wow64",
};

/// 가장 큰 흉내(UA 512·Accept-Language 128 의 q 값·브랜드 넷 둘·글 다섯 — 모두 이스케이프 두 배)를 담는다(시험).
const inject_buf_bytes = 6 * 1024;

/// 그 요청에 넣을 머리. 값은 `buf` 의 자리(`Span`)로 쥔다 — IO 스레드의 표(`emu_inject.zig`)가 구조체를 복사해 가도 맞게. `Accept-Language` 는
/// 넣어도 CEF 154 가 그 요청을 진짜 값으로 냈다(실측 — 그 한 요청의 언어는 늦다, `emu_inject.zig`).
pub const Inject = struct {
    const Span = struct { off: u16 = 0, len: u16 = 0 };
    pub const Hints = enum(u8) {
        /// 건드리지 않는다(UA 흉내가 없다 — 언어만이면 기본 UA·client hints 그대로: E7).
        keep,
        /// 모두 뺀다(UA 흉내에 metadata 가 없다 — Chromium 도 그 흉내 아래에서는 client hints 를 보내지 않았다: `emu-ua-none-safari`).
        drop,
        /// 요청에 있는 것만 흉내 metadata 의 값으로(낮은 엔트로피 셋은 믿을 만한 출처에만, 높은 것은 그 사이트가 Accept-CH 로 청했을 때만 실린다 —
        /// 없는 머리를 더하지 않는다), 셀 수 없는 것은 뺀다.
        rewrite,
    };
    pub const Action = union(enum) { keep, drop, set: []const u8 };

    ua: ?Span = null,
    accept_language: ?Span = null,
    hints: Hints = .keep,
    /// `hints == .rewrite` 일 때 `hint_names` 마다의 값(null = 뺀다).
    hint_values: [hint_names.len]?Span = @splat(null),
    buf: [inject_buf_bytes]u8 = undefined,
    used: usize = 0,

    fn text(self: *const Inject, s: Span) []const u8 {
        return self.buf[s.off..][0..s.len];
    }

    pub fn userAgent(self: *const Inject) ?[]const u8 {
        return if (self.ua) |s| self.text(s) else null;
    }

    pub fn acceptLanguage(self: *const Inject) ?[]const u8 {
        return if (self.accept_language) |s| self.text(s) else null;
    }

    /// 요청에 있는 머리 하나를 어떻게 하나(이름은 대소문자 무시). `User-Agent`·`Accept-Language` 는 요청에 없어도 부른 쪽이 더한다(`userAgent`·
    /// `acceptLanguage`).
    pub fn action(self: *const Inject, name: []const u8) Action {
        if (std.ascii.eqlIgnoreCase(name, "user-agent")) return if (self.userAgent()) |v| .{ .set = v } else .keep;
        if (std.ascii.eqlIgnoreCase(name, "accept-language")) return if (self.acceptLanguage()) |v| .{ .set = v } else .keep;
        if (name.len < 9 or !std.ascii.eqlIgnoreCase(name[0..9], "sec-ch-ua")) return .keep;
        switch (self.hints) {
            .keep => return .keep,
            .drop => return .drop,
            .rewrite => {
                for (hint_names, self.hint_values) |n, v| if (std.ascii.eqlIgnoreCase(name, n)) return if (v) |s| .{ .set = self.text(s) } else .drop;
                return .drop;
            },
        }
    }

    fn put(self: *Inject, comptime f: anytype, args: anytype) !Span {
        var w: Writer = .fixed(self.buf[self.used..]);
        try f(&w, args);
        const n = w.buffered().len;
        const s: Span = .{ .off = @intCast(self.used), .len = @intCast(n) };
        self.used += n;
        return s;
    }

    /// 흉내 상태에서 — Chromium 이 커밋 뒤 탭 전체의 `setUserAgentOverride` 로 낼 머리와 같은 꼴(판정 `emu-site-bound-slow-hop` 이 커밋 뒤
    /// 요청의 머리와 견준다).
    pub fn build(w: msg.Emulation) !Inject {
        var out: Inject = .{};
        if (w.flags.ua) out.ua = try out.put(writeRaw, w.ua);
        if (w.flags.locale) out.accept_language = try out.put(writeAcceptLanguage, w.accept_language);
        if (w.flags.ua) {
            if (!w.flags.hints) {
                out.hints = .drop;
            } else {
                out.hints = .rewrite;
                const h = w.hints;
                out.hint_values[0] = try out.put(writeBrandHeader, h.brands[0..h.brand_count]);
                out.hint_values[1] = try out.put(writeRaw, if (h.mobile) "?1" else "?0");
                out.hint_values[2] = try out.put(writeSfString, h.platform);
                out.hint_values[3] = try out.put(writeSfString, h.platform_version);
                out.hint_values[4] = try out.put(writeSfString, h.architecture);
                out.hint_values[5] = try out.put(writeSfString, h.model);
                out.hint_values[6] = try out.put(writeSfString, h.bitness);
                // 전체 목록을 주지 않은 흉내면 Chromium 이 무엇을 셀지 재지 않았다 — 뺀다.
                if (h.full_count > 0) out.hint_values[7] = try out.put(writeBrandHeader, h.full_list[0..h.full_count]);
                out.hint_values[8] = try out.put(writeRaw, "?0"); // metadata 의 wow64 를 보내지 않는다 — 거짓
            }
        }
        return out;
    }
};

fn writeRaw(w: *Writer, v: []const u8) !void {
    try w.writeAll(v);
}

/// Chromium 이 `setUserAgentOverride` 의 `acceptLanguage` 목록에 붙이는 q 값과 같은 꼴(`fr-FR,fr` → `fr-FR,fr;q=0.9` — 실측 E7·이 판정의
/// 커밋 뒤 요청): 첫째는 q 없이, 다음부터 0.9 에서 0.1 씩 내려 0.1 에서 멈춘다, 빈 항목은 건너뛴다.
fn writeAcceptLanguage(w: *Writer, list: []const u8) !void {
    var q: u8 = 10;
    var it = std.mem.tokenizeScalar(u8, list, ',');
    while (it.next()) |lang| {
        if (q == 10) try w.writeAll(lang) else try w.print(",{s};q=0.{d}", .{ lang, q });
        if (q > 1) q -= 1;
    }
}

/// 구조화 머리(RFC 8941)의 문자열 — `"` 와 `\` 만 이스케이프(글은 인쇄 가능한 ASCII 로 검사를 지났다 — `emu_fields.printable`).
fn writeSfString(w: *Writer, v: []const u8) !void {
    try w.writeByte('"');
    for (v) |ch| {
        if (ch == '"' or ch == '\\') try w.writeByte('\\');
        try w.writeByte(ch);
    }
    try w.writeByte('"');
}

/// `Sec-CH-UA`·`Sec-CH-UA-Full-Version-List` — `"브랜드";v="버전"` 을 `, ` 로 잇는다(버전이 비면 `;v=` 없이).
fn writeBrandHeader(w: *Writer, list: []const msg.EmuBrand) !void {
    for (list, 0..) |b, i| {
        if (i > 0) try w.writeAll(", ");
        try writeSfString(w, b.brand);
        if (b.version.len != 0) {
            try w.writeAll(";v=");
            try writeSfString(w, b.version);
        }
    }
}

// ── 시험 ────────────────────────────────────────────────────────────────────────────────────────────────

const testing = std.testing;
const array_repeat = @import("array_repeat");

fn phone() msg.Emulation {
    return .{ .browser = 1, .generation = 1, .flags = .{ .viewport = true, .mobile = true, .touch = true }, .width = 390, .height = 844, .dsf = 3 };
}

fn kinds(c: *const Cmds) [kind_count]?bool {
    var out: [kind_count]?bool = @splat(null);
    for (c.slice()) |x| out[@backingInt(x.kind)] = x.set;
    return out;
}

fn find(c: *const Cmds, kind: Kind) ?Cmd {
    for (c.slice()) |x| if (x.kind == kind) return x;
    return null;
}

test "W9e①: 바뀐 것만 명령 — 화면·터치를 걸고, 같은 상태는 다시 보내지 않고, 시간대만 더하면 시간대만, 무리를 빼면 그 지움만" {
    var t: Tab = .{ .pane_w = 640, .pane_h = 400 };
    try t.setWant(phone());
    var c: Cmds = .{};
    t.plan(&c);
    try testing.expectEqual(@as(usize, 2), c.len);
    const m = find(&c, .metrics).?;
    try testing.expect(m.set);
    try testing.expectEqualStrings("Emulation.setDeviceMetricsOverride", m.method);
    try testing.expectEqualStrings("{\"width\":390,\"height\":844,\"deviceScaleFactor\":3,\"mobile\":true,\"scale\":0.4739,\"screenOrientation\":{\"type\":\"portraitPrimary\",\"angle\":0}}", m.params);
    try testing.expectEqualStrings("{\"enabled\":true,\"maxTouchPoints\":5}", find(&c, .touch).?.params);
    t.plan(&c);
    try testing.expectEqual(@as(usize, 0), c.len); // 같은 상태
    var v = phone();
    v.generation = 2;
    v.flags.timezone = true;
    v.timezone = "Asia/Kolkata";
    try t.setWant(v);
    t.plan(&c);
    try testing.expectEqual(@as(usize, 1), c.len);
    try testing.expectEqualStrings("{\"timezoneId\":\"Asia/Kolkata\"}", find(&c, .timezone).?.params);
    v.flags.touch = false;
    try t.setWant(v);
    t.plan(&c);
    try testing.expectEqual(@as(usize, 1), c.len);
    try testing.expectEqualStrings("{\"enabled\":false}", find(&c, .touch).?.params);
}

test "W9e①: 지움 꼴 — 미디어는 네 이름을 빈 값으로(E17), UA 는 \"\", 시간대 \"\", 언어 {}, 색각 none, 화면은 clear" {
    var t: Tab = .{ .pane_w = 2000, .pane_h = 2000 };
    var v = phone();
    v.flags.ua = true;
    v.ua = "UA/1";
    v.flags.locale = true;
    v.accept_language = "fr-FR,fr";
    v.icu_locale = "fr_FR";
    v.flags.timezone = true;
    v.timezone = "UTC";
    v.flags.media = true;
    v.media = .{ .forced_colors = .active };
    v.flags.vision = true;
    v.vision = .achromatopsia;
    try t.setWant(v);
    var c: Cmds = .{};
    t.plan(&c);
    try testing.expectEqual(@as(usize, 7), c.len);
    try testing.expectEqualStrings("{\"userAgent\":\"UA/1\",\"acceptLanguage\":\"fr-FR,fr\"}", find(&c, .ua).?.params);
    try testing.expectEqualStrings("{\"locale\":\"fr_FR\"}", find(&c, .locale).?.params);
    try testing.expectEqualStrings("{\"media\":\"\",\"features\":[{\"name\":\"prefers-color-scheme\",\"value\":\"\"},{\"name\":\"prefers-reduced-motion\",\"value\":\"\"},{\"name\":\"forced-colors\",\"value\":\"active\"},{\"name\":\"prefers-contrast\",\"value\":\"\"}]}", find(&c, .media).?.params);
    try testing.expectEqualStrings("{\"type\":\"achromatopsia\"}", find(&c, .vision).?.params);
    try testing.expect(std.mem.indexOf(u8, find(&c, .metrics).?.params, "\"scale\":1.0000") != null); // pane 이 크면 1
    try t.setWant(.{ .browser = 1, .generation = 2 }); // 모두 지움
    t.plan(&c);
    try testing.expectEqual(@as(usize, 7), c.len);
    for (c.slice()) |x| try testing.expect(!x.set);
    try testing.expectEqualStrings("{}", find(&c, .metrics).?.params);
    try testing.expectEqualStrings("Emulation.clearDeviceMetricsOverride", find(&c, .metrics).?.method);
    try testing.expectEqualStrings("{\"userAgent\":\"\"}", find(&c, .ua).?.params);
    try testing.expectEqualStrings("{}", find(&c, .locale).?.params);
    try testing.expectEqualStrings("{\"timezoneId\":\"\"}", find(&c, .timezone).?.params);
    try testing.expectEqualStrings("{\"media\":\"\",\"features\":[{\"name\":\"prefers-color-scheme\",\"value\":\"\"},{\"name\":\"prefers-reduced-motion\",\"value\":\"\"},{\"name\":\"forced-colors\",\"value\":\"\"},{\"name\":\"prefers-contrast\",\"value\":\"\"}]}", find(&c, .media).?.params);
    try testing.expectEqualStrings("{\"type\":\"none\"}", find(&c, .vision).?.params);
    try testing.expectEqualStrings("{\"enabled\":false}", find(&c, .touch).?.params);
    t.plan(&c);
    try testing.expectEqual(@as(usize, 0), c.len); // 처음 상태로 돌아왔다
}

test "W9e①: 언어만이면 UA 를 건드리지 않고 Accept-Language 만(E7) — 무리는 언어, UA 를 더하면 한 호출에 둘, client hints 와 platform" {
    var t: Tab = .{};
    try t.setWant(.{ .browser = 1, .generation = 1, .flags = .{ .locale = true }, .accept_language = "fr-FR,fr", .icu_locale = "fr_FR" });
    var c: Cmds = .{};
    t.plan(&c);
    try testing.expectEqualStrings("{\"userAgent\":\"\",\"acceptLanguage\":\"fr-FR,fr\"}", find(&c, .ua).?.params);
    t.answered(.ua, true, "");
    t.answered(.locale, true, "");
    const st = t.state(1);
    try testing.expectEqual(@as(u16, 1 << @backingInt(msg.EmuGroup.locale)), st.active_mask);
    var v: msg.Emulation = .{ .browser = 1, .generation = 2, .flags = .{ .locale = true, .ua = true, .hints = true }, .accept_language = "fr-FR,fr", .icu_locale = "fr_FR", .ua = "Mozilla/5.0 \"x\" Chrome/154.0.0.0", .platform = "Linux armv8l" };
    v.hints.brand_count = 1;
    v.hints.brands[0] = .{ .brand = "Chromium", .version = "154" };
    v.hints.platform = "Android";
    v.hints.mobile = true;
    try t.setWant(v);
    t.plan(&c);
    try testing.expectEqual(@as(usize, 1), c.len); // 언어(Intl)는 그대로 — UA 호출만
    try testing.expectEqualStrings("{\"userAgent\":\"Mozilla/5.0 \\\"x\\\" Chrome/154.0.0.0\",\"acceptLanguage\":\"fr-FR,fr\",\"platform\":\"Linux armv8l\",\"userAgentMetadata\":{\"brands\":[{\"brand\":\"Chromium\",\"version\":\"154\"}],\"platform\":\"Android\",\"platformVersion\":\"\",\"architecture\":\"\",\"model\":\"\",\"mobile\":true}}", find(&c, .ua).?.params);
    t.answered(.ua, true, "");
    try testing.expect(t.state(1).active_mask & (1 << @backingInt(msg.EmuGroup.user_agent)) != 0);
}

test "스크린샷의 붙들기: 화면 흉내가 없을 때만 지금 크기로 걸고 놓으면 지운다 — 방향은 적지 않고, 상태·실패로 보이지 않는다" {
    var t: Tab = .{ .pane_w = 640, .pane_h = 400 };
    var c: Cmds = .{};
    t.pin = .{ .width = 640, .height = 400, .dsf = 2 };
    t.plan(&c);
    try testing.expectEqual(@as(usize, 1), c.len);
    try testing.expectEqualStrings("Emulation.setDeviceMetricsOverride", c.slice()[0].method);
    try testing.expectEqualStrings("{\"width\":640,\"height\":400,\"deviceScaleFactor\":2,\"mobile\":false}", c.slice()[0].params);
    try testing.expect(!t.waiting() and t.viewport() == null);
    t.sendFailed(.metrics);
    const st = t.state(1);
    try testing.expect(st.active_mask == 0 and st.failed_mask == 0 and !st.pending and st.fit_scale == 1);
    t.plan(&c);
    try testing.expectEqual(@as(usize, 0), c.len); // 같은 크기
    t.pin = null;
    t.plan(&c);
    try testing.expectEqual(@as(usize, 1), c.len);
    try testing.expectEqualStrings("Emulation.clearDeviceMetricsOverride", c.slice()[0].method);
    // 화면 흉내가 있으면 그것이 붙든다 — 아무것도 더 내지 않는다.
    try t.setWant(phone());
    t.plan(&c);
    t.pin = .{ .width = 640, .height = 400, .dsf = 2 };
    t.plan(&c);
    try testing.expectEqual(@as(usize, 0), c.len);
    try testing.expectEqual(Viewport{ .width = 390, .height = 844, .dsf = 3 }, t.viewport().?);
}

test "세션에 거는 탭의 스크린샷: 붙들 화면은 계획에 나오지 않고 root 에 걸 인자로 — 흉내가 있으면 그것, 없으면 탭 크기, 덮이면 다시 낸다" {
    var t: Tab = .{ .pane_w = 640, .pane_h = 400, .in_session = true };
    var c: Cmds = .{};
    var buf: [512]u8 = undefined;
    try testing.expect(t.rootMetrics(&buf) == null);
    t.pin = .{ .width = 640, .height = 400, .dsf = 2 };
    t.plan(&c);
    try testing.expectEqual(@as(usize, 0), c.len);
    try testing.expectEqualStrings("{\"width\":640,\"height\":400,\"deviceScaleFactor\":2,\"mobile\":false}", t.rootMetrics(&buf).?);
    try t.setWant(phone());
    t.plan(&c);
    try testing.expectEqualStrings(find(&c, .metrics).?.params, t.rootMetrics(&buf).?);
    t.plan(&c);
    try testing.expectEqual(@as(usize, 0), c.len);
    t.metricsLost();
    t.plan(&c);
    try testing.expect(c.len == 1 and c.slice()[0].kind == .metrics and c.slice()[0].set);
    // 흉내를 지운 뒤 덮였으면 지움을 다시 낸다.
    var none: Tab = .{ .pane_w = 640, .pane_h = 400 };
    none.metricsLost();
    none.plan(&c);
    try testing.expectEqual(@as(usize, 1), c.len);
    try testing.expectEqualStrings("Emulation.clearDeviceMetricsOverride", c.slice()[0].method);
}

test "스크린샷의 붙들기: 찍는 동안 흉내가 걸리면 흉내로 바뀌고, 렌더러가 죽으면 놓아 되살아난 뒤 지운다" {
    var t: Tab = .{ .pane_w = 640, .pane_h = 400 };
    var c: Cmds = .{};
    t.pin = .{ .width = 640, .height = 400, .dsf = 2 };
    t.plan(&c);
    try t.setWant(phone());
    t.plan(&c);
    try testing.expect(std.mem.indexOf(u8, find(&c, .metrics).?.params, "\"width\":390") != null);
    t.pin = null;
    t.plan(&c);
    try testing.expectEqual(@as(usize, 0), c.len); // 놓아도 흉내는 그대로
    t = .{ .pane_w = 640, .pane_h = 400 };
    t.pin = .{ .width = 640, .height = 400, .dsf = 2 };
    t.plan(&c);
    t.rendererGone();
    try testing.expect(t.pin == null);
    t.plan(&c);
    try testing.expectEqual(@as(usize, 0), c.len); // 죽은 탭에는 내지 않는다(E11)
    try testing.expect(t.rendererBack());
    t.plan(&c);
    try testing.expectEqual(@as(usize, 1), c.len);
    try testing.expectEqualStrings("Emulation.clearDeviceMetricsOverride", c.slice()[0].method);
}

test "W9e①: 렌더러가 죽은 동안은 빈 열 — 화면·시간대를 바꿔도 보내지 않고, 되살아나면 쌓인 차이만(E11·E4)" {
    var t: Tab = .{ .pane_w = 640, .pane_h = 400 };
    try t.setWant(phone());
    var c: Cmds = .{};
    t.plan(&c);
    t.answered(.metrics, true, "");
    t.answered(.touch, true, "");
    t.rendererGone();
    var v = phone();
    v.generation = 2;
    v.width = 412;
    v.flags.timezone = true;
    v.timezone = "UTC";
    try t.setWant(v);
    t.plan(&c);
    try testing.expectEqual(@as(usize, 0), c.len); // 죽은 탭에 metrics 를 보내지 않는다
    try testing.expect(t.held());
    try testing.expect(t.state(1).pending and !t.state(1).alive);
    try testing.expect(t.resize(800, 500) or true); // 죽은 동안의 resize 도 보내지 않는다
    t.plan(&c);
    try testing.expectEqual(@as(usize, 0), c.len);
    try testing.expect(t.rendererBack());
    try testing.expect(!t.rendererBack());
    t.plan(&c);
    try testing.expectEqual(@as(usize, 2), c.len); // 화면(폭·fit 바뀜)·시간대 — 터치는 그대로라 보내지 않는다
    try testing.expect(find(&c, .metrics) != null and find(&c, .timezone) != null and find(&c, .touch) == null);
}

test "W9e①: 답을 받기 전에 DevTools 가 떨어지면 그 종류는 모른다 — 되살아난 뒤 다시 보낸다" {
    var t: Tab = .{ .pane_w = 640, .pane_h = 400 };
    try t.setWant(phone());
    var c: Cmds = .{};
    t.plan(&c);
    t.answered(.touch, true, "");
    t.rendererGone(); // metrics 의 답이 오지 않았다
    try testing.expect(t.rendererBack());
    t.plan(&c);
    try testing.expectEqual(@as(usize, 1), c.len);
    try testing.expect(find(&c, .metrics).?.set);
}

test "W9e①: 사이트에 묶인 탭 — 사이트 밖이면 모두 지우고(위치도) 돌아오면 다시, 하위 도메인은 안, 호스트 모름은 밖" {
    var t: Tab = .{};
    try t.setWant(.{ .browser = 1, .generation = 1, .flags = .{ .site_bound = true, .timezone = true, .geo = true }, .site = "a.test", .timezone = "UTC", .latitude = 1, .longitude = 2, .accuracy = 3 });
    try testing.expect(!t.navigate("www.a.test")); // 안 → 안
    var c: Cmds = .{};
    t.plan(&c);
    try testing.expectEqual(@as(usize, 2), c.len);
    try testing.expectEqual(@as(f64, 2), find(&c, .geo).?.geo.longitude);
    var again: Cmds = .{};
    t.plan(&again);
    try testing.expectEqual(@as(usize, 0), again.len); // 같은 위치를 다시 보내지 않는다(해시가 값의 바이트로)
    t.answered(.timezone, true, "");
    try testing.expect(t.navigate("bank.test"));
    t.plan(&c);
    try testing.expectEqual(@as(usize, 2), c.len);
    try testing.expect(!find(&c, .timezone).?.set and !find(&c, .geo).?.set);
    try testing.expect(!t.state(1).on_site);
    try testing.expectEqual(@as(u16, 0), t.state(1).active_mask);
    try testing.expect(!t.navigate(null)); // about:blank — 여전히 밖
    t.plan(&c);
    try testing.expectEqual(@as(usize, 0), c.len); // 같은 상태 — 위치도 다시 보내지 않는다
    try testing.expect(t.navigate("a.test"));
    t.plan(&c);
    try testing.expectEqual(@as(usize, 2), c.len);
    try testing.expect(find(&c, .timezone).?.set);
    // 묶이지 않은 탭(에이전트 탭)은 어디서든 안이다.
    var agent: Tab = .{};
    try agent.setWant(.{ .browser = 2, .generation = 1, .flags = .{ .timezone = true }, .timezone = "UTC" });
    try testing.expect(!agent.navigate("bank.test") and agent.on_site);
}

test "W9e①: 밖의 문서에서 사이트 안으로 가는 홉은 커밋까지 탭 전체에 아무것도 걸지 않는다 — 상태는 밖·기다림 없음, 그 홉의 문서 요청에만 머리, 커밋이 모두 건다, 끊김·안→밖은 머리를 거둔다" {
    var t: Tab = .{ .pane_w = 640, .pane_h = 400 };
    var v = phone();
    v.flags.site_bound = true;
    v.site = "a.test";
    v.flags.ua = true;
    v.ua = "UA/1";
    v.flags.timezone = true;
    v.timezone = "UTC";
    try t.setWant(v);
    try testing.expect(t.navigate("bank.test")); // 밖의 문서
    var c: Cmds = .{};
    t.plan(&c);
    try testing.expectEqual(@as(usize, 0), c.len);
    var inj: Inject = .{};
    try testing.expect(!t.injection(&inj)); // 밖의 문서 — 넣지 않는다
    // 밖 → 안 홉: 탭 전체에는 아무것도(UA 호출도 — 옛 문서의 iframe·Worker 요청이 흉내 UA 를 실었다: 집중 검증 1 회차), 상태는 밖이고 기다리는
    // 답이 없다(옮긴 판 검증 L1 — 전에는 UA 의 답이 커밋 뒤에 와 기다림 내내 pending 이었다). 그 홉의 문서 요청에만 흉내 머리.
    try testing.expect(t.hop("www.a.test", "bank.test"));
    try testing.expect(t.hold);
    t.plan(&c);
    try testing.expectEqual(@as(usize, 0), c.len);
    const mid = t.state(1);
    try testing.expect(!mid.on_site and mid.fit_scale == 1 and mid.active_mask == 0 and !mid.pending);
    try testing.expect(t.injection(&inj));
    try testing.expectEqualStrings("UA/1", inj.userAgent().?);
    try testing.expect(inj.acceptLanguage() == null);
    try testing.expect(!t.hop("a.test", "bank.test")); // 안 → 안 리다이렉트 — 그대로 기다리고 그 홉에도 넣는다
    try testing.expect(t.injection(&inj));
    try testing.expect(!t.resize(320, 200)); // 기다리는 동안 화면 흉내는 없다
    _ = t.resize(640, 400);
    // 커밋: 모두 건다(UA 도), 머리 넣기는 끝.
    try testing.expect(t.navigate("a.test"));
    try testing.expect(!t.hold and !t.injection(&inj));
    t.plan(&c);
    try testing.expectEqual(@as(usize, 4), c.len);
    try testing.expect(find(&c, .metrics).?.set and find(&c, .touch).?.set and find(&c, .ua).?.set and find(&c, .timezone).?.set);
    try testing.expect(t.state(1).on_site);
    // 안의 문서에서 안으로 가는 홉은 기다리지 않는다(이미 걸려 있다), 밖으로 가는 홉은 곧 모두 지운다.
    try testing.expect(!t.hop("a.test", "a.test"));
    try testing.expect(!t.injection(&inj));
    try testing.expect(t.hop("bank.test", "a.test"));
    try testing.expect(!t.hold);
    t.plan(&c);
    try testing.expectEqual(@as(usize, 4), c.len);
    for (c.slice()) |x| try testing.expect(!x.set);
    // 안의 문서 → 밖(리다이렉트) → 다시 안: 보이는 문서가 안이라 곧 모두(머리는 넣지 않는다 — 탭 전체가 이미 싣는다).
    try testing.expect(t.hop("a.test", "a.test"));
    try testing.expect(!t.hold and !t.injection(&inj));
    t.plan(&c);
    try testing.expectEqual(@as(usize, 4), c.len);
    // 끊긴 홉(204·다운로드): 밖의 문서에서 안으로 — 아무것도 걸지 않았으니 지울 것도 없고, 머리 넣기가 끝난다.
    try testing.expect(t.hop("bank.test", "a.test"));
    t.plan(&c);
    try testing.expect(t.navigate("bank.test") == false); // 커밋된 밖의 문서 — 이미 밖
    try testing.expect(t.hop("a.test", "bank.test") and t.hold);
    t.plan(&c);
    try testing.expectEqual(@as(usize, 0), c.len);
    try testing.expect(t.navigate("bank.test")); // 끊김 — 옛 문서(밖)
    try testing.expect(!t.hold and !t.on_site and !t.injection(&inj));
    t.plan(&c);
    try testing.expectEqual(@as(usize, 0), c.len);
    // 밖 → 안(302) → 밖: 밖으로 가는 홉에는 넣지 않는다.
    try testing.expect(t.hop("a.test", "bank.test") and t.injection(&inj));
    try testing.expect(t.hop("bank.test", "bank.test"));
    try testing.expect(!t.hold and !t.injection(&inj));
    // 보이는 문서를 모르면(about:blank 등) 밖과 같이 기다린다; 묶이지 않은 탭은 기다리지 않는다.
    try testing.expect(t.hop("a.test", null) and t.hold);
    var agent: Tab = .{};
    try agent.setWant(.{ .browser = 2, .generation = 1, .flags = .{ .timezone = true }, .timezone = "UTC" });
    try testing.expect(!agent.hop("a.test", "bank.test") and !agent.hold and !agent.injection(&inj));
}

test "W9e①: 머리 넣기 — 기다리는 동안 지움·철회·다른 사이트·UA 없는 흉내는 넣지 않는다, 언어만이면 UA·client hints 를 그대로, metadata 없는 UA 는 client hints 를 뺀다" {
    var t: Tab = .{};
    var v: msg.Emulation = .{ .browser = 1, .generation = 1, .flags = .{ .site_bound = true, .ua = true, .locale = true }, .site = "a.test", .ua = "UA/1", .accept_language = "fr-FR,fr", .icu_locale = "fr_FR" };
    try t.setWant(v);
    _ = t.navigate("bank.test");
    try testing.expect(t.hop("a.test", "bank.test"));
    var inj: Inject = .{};
    try testing.expect(t.injection(&inj));
    try testing.expectEqualStrings("UA/1", inj.action("User-Agent").set);
    try testing.expectEqualStrings("fr-FR,fr;q=0.9", inj.action("accept-language").set);
    // metadata 없는 UA — Chromium 도 그 흉내 아래에서는 client hints 를 보내지 않는다(`emu-ua-none-safari`): 모두 뺀다.
    try testing.expect(inj.action("Sec-CH-UA") == .drop and inj.action("sec-ch-ua-platform") == .drop and inj.action("Sec-CH-UA-Mobile") == .drop and inj.action("sec-ch-ua-form-factors") == .drop);
    try testing.expect(inj.action("Accept") == .keep and inj.action("Cookie") == .keep and inj.action("sec-ch-u") == .keep and inj.action("Sec-Fetch-Mode") == .keep);
    // 언어만: UA 와 client hints 는 그대로(E7 — 빈 userAgent + acceptLanguage 와 같다).
    v.generation = 2;
    v.flags.ua = false;
    v.ua = "";
    try t.setWant(v);
    try testing.expect(t.injection(&inj));
    try testing.expect(inj.action("User-Agent") == .keep and inj.action("Sec-CH-UA") == .keep and inj.userAgent() == null);
    try testing.expectEqualStrings("fr-FR,fr;q=0.9", inj.acceptLanguage().?);
    // UA·언어가 없는 흉내(화면만) — 넣을 머리가 없다.
    try t.setWant(.{ .browser = 1, .generation = 3, .flags = .{ .site_bound = true, .timezone = true }, .site = "a.test", .timezone = "UTC" });
    try testing.expect(!t.injection(&inj));
    // 기다리는 동안 지움(철회와 같은 빈 frame) — 부른 쪽이 `hop` 을 다시 돌린다: 묶이지 않아 기다리지 않고 넣지 않는다.
    try t.setWant(v);
    try testing.expect(t.injection(&inj));
    try t.setWant(.{ .browser = 1, .generation = 4 });
    _ = t.hop("a.test", "bank.test");
    try testing.expect(!t.hold and !t.injection(&inj));
    // 기다리는 동안 다른 사이트로 바뀐 grant — 그 홉은 이제 밖이다.
    var other = v;
    other.generation = 5;
    other.site = "c.test";
    try t.setWant(other);
    _ = t.hop("a.test", "bank.test");
    try testing.expect(!t.hold and !t.on_site and !t.injection(&inj));
}

test "W9e①: 머리 넣기의 값 — client hints 는 흉내 metadata 의 구조화 머리(이스케이프·빈 버전), 요청에 있는 것만 고치고 셀 수 없는 것은 뺀다, Accept-Language 의 q 값, 가장 큰 흉내도 담는다" {
    var v: msg.Emulation = .{ .browser = 1, .generation = 1, .flags = .{ .site_bound = true, .ua = true, .hints = true }, .site = "a.test", .ua = "Mozilla/5.0 Android" };
    v.hints.brand_count = 3;
    v.hints.brands[0] = .{ .brand = "Chromium", .version = "154" };
    v.hints.brands[1] = .{ .brand = "Not A(Brand", .version = "99" };
    v.hints.brands[2] = .{ .brand = "a\"b\\c", .version = "" };
    v.hints.platform = "Android";
    v.hints.platform_version = "14.0.0";
    v.hints.model = "Pixel 8";
    v.hints.mobile = true;
    var inj = try Inject.build(v);
    try testing.expectEqualStrings("\"Chromium\";v=\"154\", \"Not A(Brand\";v=\"99\", \"a\\\"b\\\\c\"", inj.action("sec-ch-ua").set);
    try testing.expectEqualStrings("?1", inj.action("Sec-CH-UA-Mobile").set);
    try testing.expectEqualStrings("\"Android\"", inj.action("Sec-CH-UA-Platform").set);
    try testing.expectEqualStrings("\"14.0.0\"", inj.action("sec-ch-ua-platform-version").set);
    try testing.expectEqualStrings("\"Pixel 8\"", inj.action("sec-ch-ua-model").set);
    try testing.expectEqualStrings("\"\"", inj.action("sec-ch-ua-arch").set);
    try testing.expectEqualStrings("?0", inj.action("sec-ch-ua-wow64").set);
    try testing.expect(inj.action("sec-ch-ua-full-version-list") == .drop); // 전체 목록을 주지 않았다 — Chromium 의 값을 모른다
    try testing.expect(inj.action("sec-ch-ua-full-version") == .drop and inj.action("sec-ch-ua-form-factors") == .drop);
    try testing.expect(inj.acceptLanguage() == null and inj.action("Accept-Language") == .keep);
    v.hints.full_count = 1;
    v.hints.full_list[0] = .{ .brand = "Chromium", .version = "154.0.1.2" };
    v.hints.mobile = false;
    inj = try Inject.build(v);
    try testing.expectEqualStrings("\"Chromium\";v=\"154.0.1.2\"", inj.action("Sec-CH-UA-Full-Version-List").set);
    try testing.expectEqualStrings("?0", inj.action("sec-ch-ua-mobile").set);
    // 구조체를 복사해도 값이 맞다(IO 스레드의 표가 복사해 간다 — 값을 자리로 쥔다).
    const copy = inj;
    try testing.expectEqualStrings("Mozilla/5.0 Android", copy.userAgent().?);
    // q 값: 0.1 씩 내려 0.1 에서 멈춘다, 빈 항목은 건너뛴다.
    var al: msg.Emulation = .{ .browser = 1, .flags = .{ .locale = true }, .accept_language = "a,,b,c,d,e,f,g,h,i,j,k,l", .icu_locale = "a" };
    inj = try Inject.build(al);
    try testing.expectEqualStrings("a,b;q=0.9,c;q=0.8,d;q=0.7,e;q=0.6,f;q=0.5,g;q=0.4,h;q=0.3,i;q=0.2,j;q=0.1,k;q=0.1,l;q=0.1", inj.acceptLanguage().?);
    al.accept_language = "fr";
    inj = try Inject.build(al);
    try testing.expectEqualStrings("fr", inj.acceptLanguage().?);
    // 가장 큰 흉내 — UA 512, 언어 128(항목 64 개), 브랜드 넷 둘·글 다섯 모두 이스케이프 두 배.
    const hint = array_repeat.repeat("\"", 64);
    var big: msg.Emulation = .{ .browser = 1, .flags = .{ .ua = true, .hints = true, .locale = true }, .ua = array_repeat.repeat("u", 512), .accept_language = "a" ++ array_repeat.repeat(",a", 63) ++ "a", .icu_locale = "a" };
    big.hints = .{ .brand_count = 4, .full_count = 4, .platform = hint, .platform_version = hint, .architecture = hint, .model = hint, .bitness = hint, .mobile = true };
    for (0..4) |i| {
        big.hints.brands[i] = .{ .brand = hint, .version = hint };
        big.hints.full_list[i] = .{ .brand = hint, .version = hint };
    }
    inj = try Inject.build(big);
    try testing.expect(inj.action("sec-ch-ua-full-version-list").set.len > 4 * 2 * 128);
    try testing.expect(inj.acceptLanguage().?.len > 128);
}

test "W9e①: fit — pane 보다 작으면 1, 크면 줄이고 만분의 일로 내린다, pane 크기가 바뀌면 다시 보낸다(E2), 크기를 모르면 1" {
    try testing.expectEqual(@as(f32, 1), fitScale(1280, 900, 390, 844));
    try testing.expectEqual(@as(f32, 0.4739), fitScale(640, 400, 390, 844));
    try testing.expectEqual(@as(f32, 0.5), fitScale(640, 400, 1280, 800));
    try testing.expectEqual(@as(f32, 1), fitScale(0, 0, 390, 844));
    var t: Tab = .{ .pane_w = 640, .pane_h = 400 };
    try t.setWant(phone());
    var c: Cmds = .{};
    t.plan(&c);
    try testing.expect(!t.resize(640, 400));
    try testing.expect(t.resize(800, 500));
    t.plan(&c);
    try testing.expectEqual(@as(usize, 1), c.len);
    try testing.expect(std.mem.indexOf(u8, find(&c, .metrics).?.params, "\"scale\":0.5924") != null);
    try testing.expectEqual(@as(f32, 0.5924), t.fit);
    var none: Tab = .{};
    try testing.expect(!none.resize(1, 1)); // 흉내 화면이 없으면 다시 셈할 것이 없다
}

test "W9e①: 답의 마스크와 까닭 — 시간대를 모르면 timezone_unknown, 「already in effect」 는 process_shared_conflict(E13), 그 밖은 cdp_error, 새 세대는 실패를 지운다" {
    var t: Tab = .{};
    try t.setWant(.{ .browser = 1, .generation = 1, .flags = .{ .timezone = true, .locale = true }, .timezone = "Mars/Base", .accept_language = "fr", .icu_locale = "fr" });
    var c: Cmds = .{};
    t.plan(&c);
    try testing.expect(t.state(1).pending);
    t.answered(.timezone, false, "{\"code\":-32000,\"message\":\"Invalid timezone id\"}");
    t.answered(.ua, true, "");
    t.answered(.locale, false, "{\"code\":-32000,\"message\":\"Another locale override is already in effect\"}");
    var st = t.state(1);
    try testing.expect(!st.pending);
    try testing.expectEqual(@as(u16, (1 << @backingInt(msg.EmuGroup.timezone)) | (1 << @backingInt(msg.EmuGroup.locale))), st.failed_mask);
    try testing.expectEqual(msg.EmuFailReason.timezone_unknown, st.reason); // 첫 까닭
    try testing.expectEqual(@as(u16, 0), st.active_mask & (1 << @backingInt(msg.EmuGroup.locale))); // 언어 무리의 한쪽이 실패면 실패
    try emu_fields.checkState(st);
    t.newGeneration();
    t.plan(&c);
    try testing.expectEqual(@as(usize, 2), c.len); // 실패한 둘을 한 번 더
    t.answered(.timezone, false, "{\"message\":\"boom\"}");
    st = t.state(1);
    try testing.expectEqual(msg.EmuFailReason.cdp_error, st.reason);
    t.sendFailed(.locale);
    try emu_fields.checkState(t.state(1));
}

test "W9e①: 가장 큰 인자(UA 512·client hints 상한)도 명령 버퍼에 들고, 번호 대역은 다른 사용처와 겹치지 않는다" {
    const hint = array_repeat.repeat("x", 64);
    var v: msg.Emulation = .{ .browser = 1, .generation = 1, .flags = .{ .ua = true, .hints = true, .locale = true, .viewport = true, .touch = true, .landscape = true, .timezone = true, .media = true, .vision = true, .geo = true }, .ua = array_repeat.repeat("\"", 512), .platform = array_repeat.repeat("p", 64), .accept_language = array_repeat.repeat("a", 128), .icu_locale = array_repeat.repeat("i", 40), .timezone = array_repeat.repeat("t", 64), .width = 1, .height = 1, .dsf = 1, .media = .{ .type = .print, .color_scheme = .dark, .reduced_motion = .no_preference, .forced_colors = .off, .contrast = .no_preference }, .vision = .tritanopia, .latitude = 1, .cpu_rate = 20 };
    v.flags.cpu = true; // W9e②
    v.hints = .{ .brand_count = 4, .full_count = 4, .platform = hint, .platform_version = hint, .architecture = hint, .model = hint, .bitness = hint, .mobile = true };
    for (0..4) |i| {
        v.hints.brands[i] = .{ .brand = array_repeat.repeat("\\", 64), .version = hint };
        v.hints.full_list[i] = .{ .brand = hint, .version = hint };
    }
    var t: Tab = .{};
    try t.setWant(v);
    var c: Cmds = .{};
    t.plan(&c);
    try testing.expectEqual(@as(usize, kind_count), c.len); // 아무것도 버퍼 때문에 빠지지 않았다
    try testing.expect(std.mem.indexOf(u8, find(&c, .metrics).?.params, "landscapePrimary") != null);
    try testing.expect(id_base > 0 and id_end <= (1 << 27)); // 엄격 [1<<27, ..)·본문 [1<<28, ..)·DevTools [1<<29, ..)·미디어 [1<<30, ..) 아래
    try testing.expect(id_base > 1_000_000); // 권한·알림의 작은 번호(+1 씩)와도
}

// ── W9e① 변이 시험(변이 캠페인이 찾은 빈틈) ──
// 시험이 증명하는 것: 위치는 경도·정확도만 바뀌어도, 좌표 (0,0,0) 과 「없음」 사이를 오가도 다시 건다(해시가 값의 칸마다), 지운 종류는 답을
// 기다리지 않고(지움은 답을 쫓지 않는다 — 기다리면 상태를 영영 보내지 않는다) 위치는 걸자마자 걸림이다, 지운 뒤 늦게 온 옛 답은 버린다,
// 「already in effect」 하나만이면 까닭은 process_shared_conflict, 살아 있는 탭은 쌓인 것이 없다(DevTools 가 떨어져도 pending 이 아니다),
// 보내지 못한 지움도 실패로 보인다, 죽은 동안 바꾼 화면의 줄임은 새 크기로 셈한다.
test "W9e① 변이: 위치 해시는 값의 칸마다·지움은 기다리지 않는다·늦은 옛 답·까닭 하나·살아 있는 탭·보내지 못한 지움·죽은 동안의 줄임" {
    // 위치 — 경도만·정확도만 바꿔도 다시 건다(EP06), 좌표 (0,0,0) ↔ 「없음」 도(EP07).
    var t: Tab = .{};
    var v: msg.Emulation = .{ .browser = 1, .generation = 1, .flags = .{ .geo = true }, .latitude = 1, .longitude = 2, .accuracy = 3 };
    try t.setWant(v);
    var c: Cmds = .{};
    t.plan(&c);
    try testing.expectEqual(@as(usize, 1), c.len);
    // 위치는 답을 기다리지 않는다 — 곧 걸림(EP10).
    try testing.expect(!t.waiting());
    var st = t.state(1);
    try testing.expect(!st.pending);
    try testing.expectEqual(@as(u16, 1 << @backingInt(msg.EmuGroup.geolocation)), st.active_mask);
    v.generation = 2;
    v.longitude = 5;
    try t.setWant(v);
    t.plan(&c);
    try testing.expectEqual(@as(usize, 1), c.len);
    try testing.expectEqual(@as(f64, 5), find(&c, .geo).?.geo.longitude);
    v.generation = 3;
    v.accuracy = 9;
    try t.setWant(v);
    t.plan(&c);
    try testing.expectEqual(@as(usize, 1), c.len);
    v = .{ .browser = 1, .generation = 4, .flags = .{ .geo = true } }; // 좌표 (0,0,0)
    try t.setWant(v);
    t.plan(&c);
    try testing.expectEqual(@as(usize, 1), c.len);
    try testing.expect(!find(&c, .geo).?.geo.unavailable);
    v.generation = 5;
    v.flags.geo_unavailable = true;
    try t.setWant(v);
    t.plan(&c);
    try testing.expectEqual(@as(usize, 1), c.len);
    try testing.expect(find(&c, .geo).?.geo.unavailable);

    // 지움은 답을 기다리지 않는다(EP09), 지운 뒤 늦게 온 옛 답은 버린다(EP12).
    var z: Tab = .{};
    try z.setWant(.{ .browser = 1, .generation = 1, .flags = .{ .timezone = true }, .timezone = "UTC" });
    z.plan(&c);
    z.answered(.timezone, true, "");
    try z.setWant(.{ .browser = 1, .generation = 2 });
    z.plan(&c);
    try testing.expectEqual(@as(usize, 1), c.len);
    try testing.expect(!c.items[0].set);
    try testing.expect(!z.waiting());
    z.answered(.timezone, false, "{\"message\":\"late\"}");
    st = z.state(1);
    try testing.expect(!st.pending);
    try testing.expectEqual(@as(u16, 0), st.failed_mask);
    try testing.expectEqual(msg.EmuFailReason.none, st.reason);
    // 보내지 못한 지움(호스트 없음)도 실패로 보인다(EP23).
    z.sendFailed(.timezone);
    try testing.expectEqual(@as(u16, 1 << @backingInt(msg.EmuGroup.timezone)), z.state(1).failed_mask);

    // 「already in effect」 하나만 — process_shared_conflict(EP13).
    var p: Tab = .{};
    try p.setWant(.{ .browser = 1, .generation = 1, .flags = .{ .timezone = true }, .timezone = "UTC" });
    p.plan(&c);
    p.answered(.timezone, false, "{\"code\":-32000,\"message\":\"Timezone override is already in effect\"}");
    try testing.expectEqual(msg.EmuFailReason.process_shared_conflict, p.state(1).reason);

    // 살아 있는 탭은 쌓인 것이 없다 — DevTools 가 떨어져 모르게 된 종류가 있어도 pending 이 아니다(EP21).
    var a: Tab = .{ .pane_w = 640, .pane_h = 400 };
    try a.setWant(phone());
    a.plan(&c);
    a.detached();
    try testing.expect(!a.held());
    try testing.expect(!a.state(1).pending);

    // 죽은 동안 바꾼 화면 — 상태의 줄임은 새 크기로(EP24).
    var d: Tab = .{ .pane_w = 640, .pane_h = 400 };
    try d.setWant(phone());
    d.plan(&c);
    d.rendererGone();
    var wide = phone();
    wide.generation = 2;
    wide.height = 400;
    try d.setWant(wide);
    try testing.expectEqual(fitScale(640, 400, 390, 400), d.state(1).fit_scale);
}

test "W9e②: CPU — 걸면 setCPUThrottlingRate 의 배수, 지움은 rate 1, 무리는 cpu, 같은 값은 다시 보내지 않는다" {
    var t: Tab = .{};
    try t.setWant(.{ .browser = 1, .generation = 1, .flags = .{ .cpu = true }, .cpu_rate = 4 });
    var c: Cmds = .{};
    t.plan(&c);
    try testing.expectEqual(@as(usize, 1), c.len);
    const cpu = find(&c, .cpu).?;
    try testing.expect(cpu.set);
    try testing.expectEqualStrings("Emulation.setCPUThrottlingRate", cpu.method);
    try testing.expectEqualStrings("{\"rate\":4}", cpu.params);
    t.answered(.cpu, true, "");
    try testing.expectEqual(@as(u16, 1 << 7), t.state(1).active_mask);
    t.plan(&c);
    try testing.expectEqual(@as(usize, 0), c.len);
    try t.setWant(.{ .browser = 1, .generation = 2, .flags = .{ .cpu = true }, .cpu_rate = 2.5 });
    t.plan(&c);
    try testing.expectEqualStrings("{\"rate\":2.5}", find(&c, .cpu).?.params);
    try t.setWant(.{ .browser = 1, .generation = 3 });
    t.plan(&c);
    const clear = find(&c, .cpu).?;
    try testing.expect(!clear.set);
    try testing.expectEqualStrings("{\"rate\":1}", clear.params);
    try testing.expectEqual(msg.EmuGroup.cpu, groupOf(.cpu, false));
}

test "W9e②: 풀림 회차 — 풀린 CPU 는 곧 지우고 상태에 까닭, 그 무리를 실은 늦은 frame 은 걸지 않는다, maru 가 무리를 뺀 frame 을 보내면 풀림이 끝나고 다시 걸 수 있다" {
    var t: Tab = .{};
    try t.setWant(.{ .browser = 1, .generation = 1, .flags = .{ .cpu = true, .network = true }, .cpu_rate = 6, .latency_ms = 400 });
    var c: Cmds = .{};
    t.plan(&c);
    t.answered(.cpu, true, "");
    try testing.expect(t.release(.cpu, .process_shared));
    try testing.expect(!t.release(.cpu, .human_input)); // 이미 풀었다
    t.plan(&c);
    try testing.expectEqualStrings("{\"rate\":1}", find(&c, .cpu).?.params);
    var st = t.state(1);
    try testing.expectEqual(@as(u16, 1 << 7), st.released_mask);
    try testing.expectEqual(msg.EmuReleaseReason.process_shared, st.cpu_release);
    try testing.expectEqual(@as(u16, 0), st.active_mask & (1 << 7));
    // maru 가 풀림을 받기 전에 보낸 덧쓰기(무리가 남았다) — 걸지 않는다.
    try t.setWant(.{ .browser = 1, .generation = 2, .flags = .{ .cpu = true, .network = true }, .cpu_rate = 6, .latency_ms = 400 });
    t.plan(&c);
    try testing.expect(find(&c, .cpu) == null);
    try testing.expect(!t.target().flags.cpu);
    try testing.expect(t.target().flags.network); // 네트워크는 풀리지 않았다
    // 네트워크는 「CPU 를 나누는 남의 프레임」 으로 풀지 않는다(탭 단위), 사람이 몰면 푼다.
    try testing.expect(!t.release(.network, .process_shared));
    try testing.expect(t.release(.network, .human_input));
    try testing.expect(!t.target().flags.network and t.target().latency_ms == 0);
    st = t.state(1);
    try testing.expectEqual(@as(u16, (1 << 7) | (1 << 8)), st.released_mask);
    try testing.expectEqual(msg.EmuReleaseReason.human_input, st.network_release);
    // maru 가 둘을 뺀 frame — 풀림이 끝난다.
    try t.setWant(.{ .browser = 1, .generation = 3 });
    try testing.expectEqual(@as(u16, 0), t.state(1).released_mask);
    // 에이전트가 다시 건다 — 걸린다.
    try t.setWant(.{ .browser = 1, .generation = 4, .flags = .{ .cpu = true }, .cpu_rate = 3 });
    t.plan(&c);
    try testing.expectEqualStrings("{\"rate\":3}", find(&c, .cpu).?.params);
    // 바라지 않는 무리는 풀 수 없다.
    try t.setWant(.{ .browser = 1, .generation = 5 });
    try testing.expect(!t.release(.cpu, .human_input));
    try testing.expect(!t.release(.viewport, .human_input));
}

test "W9e② 적대 리뷰 2 회차: 렌더러가 죽은 동안 사람이 몰아 풀면 — 지움은 쌓이지만 상태는 걸림 없이 풀림만, wire 가 받는다" {
    var t: Tab = .{};
    try t.setWant(.{ .browser = 1, .generation = 1, .flags = .{ .cpu = true }, .cpu_rate = 4 });
    var c: Cmds = .{};
    t.plan(&c);
    t.answered(.cpu, true, "");
    try testing.expect(t.state(1).active_mask & (1 << 7) != 0);
    t.rendererGone();
    t.detached();
    try testing.expect(t.release(.cpu, .human_input));
    c = .{};
    t.plan(&c);
    try testing.expectEqual(@as(usize, 0), c.len); // 죽은 렌더러에는 내지 않는다
    const st = t.state(1);
    try testing.expectEqual(@as(u16, 1 << 7), st.released_mask);
    try testing.expectEqual(@as(u16, 0), st.active_mask & (1 << 7));
    try emu_fields.checkState(st);
}

test "W9e②: 사이트 밖·풀림의 target 은 네트워크 조건도 뺀다(블로킹 쪽이 이것을 보고 건다)" {
    var t: Tab = .{};
    try t.setWant(.{ .browser = 1, .generation = 1, .flags = .{ .site_bound = true, .network = true, .offline = true }, .site = "a.test" });
    t.on_site = t.siteCovers("a.test");
    try testing.expect(t.target().flags.offline);
    _ = t.navigate("b.test");
    try testing.expect(!t.target().flags.network and !t.target().flags.offline);
}

test "W9e② main 위로 옮김: 밖→안 홉의 커밋을 기다리는 동안 네트워크 조건도 걸지 않는다 — 기다림 전·커밋 뒤는 건다(W9e① 「탭 전체에 아무것도」)" {
    var t: Tab = .{};
    try t.setWant(.{ .browser = 1, .generation = 1, .flags = .{ .site_bound = true, .network = true }, .site = "a.test", .latency_ms = 400 });
    try testing.expect(t.navigate("bank.test")); // 밖의 문서 — 사이트 밖
    try testing.expect(!t.networkTarget().flags.network);
    try testing.expect(t.hop("a.test", "bank.test") and t.hold); // 밖 → 안 홉
    try testing.expect(t.target().flags.network); // 바람은 안이다
    try testing.expect(!t.networkTarget().flags.network); // 그래도 기다리는 동안은 걸지 않는다
    try testing.expect(t.navigate("a.test")); // 커밋
    try testing.expectEqual(@as(u32, 400), t.networkTarget().latency_ms);
    try testing.expect(t.networkTarget().flags.network);
}

// ── W9e① 거꾸로 경주 게이트(사용자 결정 2026-11-14 「maru 가 시작한 이동만 막기」) ──
// 시험이 증명하는 것: 게이트는 사이트 안 문서에 걸린 CDP 흉내가 있고 대상이 밖일 때만(하위 도메인·같은 호스트는 안, 호스트 모름은 밖, 렌더러 죽음·
// 밖→안 기다림·이미 밖·묶이지 않은 탭·건 것 없음·위치만·진행 중 이동은 아님 — 0 지연), 게이트와 홉이 같은 표에서 어긋나지 않는다, 줄의 규칙(주소는
// 줄을 대신·뒤로·앞으로·새로고침은 뒤에·차면 full·마감은 처음 것), 가상 홉 뒤 온 새 흉내는 다시 걸지 않고 되돌림이 다시 건다, `javascript:` 는 문서를
// 바꾸지 않는다.

fn boundTz(gen: u32) msg.Emulation {
    return .{ .browser = 1, .generation = gen, .flags = .{ .site_bound = true, .timezone = true }, .site = "a.test", .timezone = "UTC" };
}

test "W9e① 게이트: gateWanted — 사이트 안 문서에 걸린 CDP 흉내가 있고 대상이 밖일 때만, 그 밖은 0 지연(진행 중 이동 — A4 — 도)" {
    var c: Cmds = .{};
    var t: Tab = .{};
    try t.setWant(boundTz(1));
    _ = t.navigate("a.test");
    t.plan(&c);
    try testing.expect(t.gateWanted("bank.test", false));
    try testing.expect(t.gateWanted(null, false)); // about:blank·data:·file: — 호스트 없음은 밖(홉과 같다)
    try testing.expect(!t.gateWanted("a.test", false));
    try testing.expect(!t.gateWanted("www.a.test", false)); // 하위 도메인은 안
    try testing.expect(!t.gateWanted("bank.test", true)); // 다른 주 프레임 이동이 진행 중 — 답이 오지 않는다(실측 0/6)
    t.answered(.timezone, true, "");
    try testing.expect(t.gateWanted("bank.test", false)); // 답을 받은 뒤도
    var dead = t;
    dead.rendererGone();
    try testing.expect(!dead.gateWanted("bank.test", false));
    var held = t;
    try testing.expect(held.navigate("bank.test"));
    try testing.expect(held.hop("a.test", "bank.test") and held.hold);
    try testing.expect(!held.gateWanted("c.test", false)); // 밖→안 기다림 — 걸린 것이 없다
    var off = t;
    try testing.expect(off.navigate("bank.test"));
    try testing.expect(!off.gateWanted("c.test", false)); // 이미 밖
    var cleared = t;
    try cleared.setWant(.{ .browser = 1, .generation = 2, .flags = .{ .site_bound = true }, .site = "a.test" });
    cleared.plan(&c);
    try testing.expectEqual(@as(usize, 1), c.len); // 시간대 지움
    try testing.expect(!cleared.gateWanted("bank.test", false)); // 건 것이 없다
    var agent: Tab = .{};
    try agent.setWant(.{ .browser = 2, .generation = 1, .flags = .{ .timezone = true }, .timezone = "UTC" });
    agent.plan(&c);
    try testing.expect(!agent.gateWanted("bank.test", false)); // 묶이지 않은 탭(에이전트 탭)
    var none: Tab = .{};
    try testing.expect(!none.gateWanted("bank.test", false));
    var geo: Tab = .{};
    try geo.setWant(.{ .browser = 3, .generation = 1, .flags = .{ .site_bound = true, .geo = true }, .site = "a.test", .latitude = 1 });
    _ = geo.navigate("a.test");
    geo.plan(&c);
    try testing.expect(geo.sent[@backingInt(Kind.geo)] != 0);
    try testing.expect(!geo.gateWanted("bank.test", false)); // 위치만 — 브라우저 쪽이라 기다릴 CDP 지움이 없다
    var lost: Tab = .{};
    try lost.setWant(boundTz(1));
    _ = lost.navigate("a.test");
    lost.plan(&c);
    lost.detached(); // 답 전에 DevTools 가 떨어졌다 — 걸렸는지 모른다(`unknown_hash`): 걸린 것으로 친다
    try testing.expect(lost.gateWanted("bank.test", false));
}

test "W9e① 게이트: 같은 표에서 「게이트 참 ⇔ 홉이 안→밖으로 바꾼다」 — 둘이 어긋나지 않는다(공격 A7)" {
    const targets = [_]?[]const u8{ "a.test", "www.a.test", "A.TEST", "x.y.a.test", "bank.test", "evila.test", "a.test.evil", "test", "", null };
    for (targets) |target| {
        var c: Cmds = .{};
        var t: Tab = .{};
        try t.setWant(boundTz(1));
        _ = t.navigate("a.test");
        t.plan(&c);
        const g = t.gateWanted(target, false);
        var h = t;
        const was_on = h.on_site;
        _ = h.hop(target, "a.test");
        try testing.expectEqual(was_on and !h.on_site, g);
        h.plan(&c);
        try testing.expectEqual(g, c.len == 1 and !c.items[0].set); // 게이트가 참이면 홉이 지운다, 아니면 아무것도
    }
}

test "W9e① 게이트: 줄 — 주소는 줄을 대신하고 뒤로·앞으로·새로고침은 뒤에, 차면 full, 마감은 처음 것(다시 걸어도)" {
    var g: Gate = .{};
    try testing.expect(!g.active and !g.due(1 << 40));
    g.start(1000);
    try testing.expect(g.active and !g.due(1099) and g.due(1000 + gate_deadline_ms));
    try testing.expectEqual(Gate.Push.queued, g.push(.{ .action = .back }));
    try testing.expectEqual(Gate.Push.queued, g.push(.{ .action = .forward }));
    try testing.expectEqual(Gate.Push.queued, g.push(.{ .action = .reload }));
    try testing.expectEqual(@as(usize, 3), g.len);
    try testing.expect(!g.hasNavigate());
    try testing.expectEqual(Gate.Push.queued, g.push(.{ .action = .navigate })); // 진행 중 이동을 대신한다
    try testing.expectEqual(@as(usize, 1), g.len);
    try testing.expect(g.hasNavigate() and g.steps[0].action == .navigate);
    _ = g.push(.{ .action = .menu_back });
    try testing.expectEqual(GateAction.menu_back, g.steps[1].action);
    while (g.len < Gate.capacity) _ = g.push(.{ .action = .back });
    try testing.expectEqual(Gate.Push.full, g.push(.{ .action = .forward })); // 버리지 않는다 — 부른 쪽이 곧 연다
    try testing.expectEqual(@as(usize, Gate.capacity), g.len);
    try testing.expectEqual(Gate.Push.queued, g.push(.{ .action = .navigate })); // 찼어도 주소는 줄을 대신한다
    try testing.expectEqual(@as(usize, 1), g.len);
    _ = g.push(.{ .action = .back });
    _ = g.push(.{ .action = .forward });
    var out: [Gate.capacity]GateStep = undefined;
    const steps = g.take(&out);
    try testing.expectEqual(@as(usize, 3), steps.len);
    try testing.expect(steps[0].action == .navigate and steps[1].action == .back and steps[2].action == .forward);
    try testing.expect(!g.active and g.len == 0 and !g.due(1 << 40));
    g.restart(1100, steps[1..]); // 남은 줄로 다시 — 마감은 처음 것
    try testing.expect(g.active and g.len == 2 and g.deadline_ms == 1100 and g.due(1100) and !g.due(1099));
}

test "W9e① 게이트: 가상 홉 — 지운 뒤 기다리는 동안 온 새 흉내는 다시 걸지 않고(상태는 밖), 이동이 일어나지 않으면 되돌림이 다시 건다" {
    var c: Cmds = .{};
    var t: Tab = .{ .pane_w = 640, .pane_h = 400 };
    var v = phone();
    v.flags.site_bound = true;
    v.site = "a.test";
    v.flags.timezone = true;
    v.timezone = "UTC";
    try t.setWant(v);
    _ = t.navigate("a.test");
    t.plan(&c);
    try testing.expectEqual(@as(usize, 3), c.len);
    for (c.slice()) |x| t.answered(x.kind, true, "");
    try testing.expect(t.gateWanted("bank.test", false));
    try testing.expect(t.hop("bank.test", "a.test")); // 게이트의 가상 홉 — 대상의 호스트로
    t.plan(&c);
    try testing.expectEqual(@as(usize, 3), c.len);
    for (c.slice()) |x| try testing.expect(!x.set);
    try testing.expect(!t.state(1).pending and !t.state(1).on_site); // 지움의 답은 상태가 기다리지 않는다(A12)
    try testing.expect(!t.gateWanted("bank.test", false)); // 이미 밖 — 다음 이동은 곧
    // 기다리는 동안 온 maru 의 새 흉내(같은 값, 새 세대) — `apply` 는 홉을 알면 그 홉으로 정한다: 다시 걸지 않는다.
    v.generation = 2;
    try t.setWant(v);
    try testing.expect(!t.hop("bank.test", "a.test"));
    t.plan(&c);
    try testing.expectEqual(@as(usize, 0), c.len);
    // 이동이 일어나지 않았다(떠나기 확인의 머무르기·멈춤·안전망) — 지금 문서로 되돌리면 다시 건다.
    try testing.expect(t.navigate("a.test"));
    t.plan(&c);
    try testing.expectEqual(@as(usize, 3), c.len);
    for (c.slice()) |x| try testing.expect(x.set);
    try testing.expect(t.gateWanted("bank.test", false));
}

test "W9e① 게이트: javascript: 주소는 문서를 바꾸지 않는다 — 앞 공백·제어 문자·사이의 탭·줄바꿈·대소문자(공격 A10), 다른 스킴은 바꾼다" {
    try testing.expect(docChanging("https://bank.test/"));
    try testing.expect(docChanging("about:blank"));
    try testing.expect(docChanging("data:text/html,x"));
    try testing.expect(docChanging("file:///tmp/x.html"));
    try testing.expect(docChanging(""));
    try testing.expect(docChanging("javascript"));
    try testing.expect(docChanging("javascripts:x"));
    try testing.expect(docChanging("http://javascript:80/"));
    try testing.expect(!docChanging("javascript:alert(1)"));
    try testing.expect(!docChanging("  JavaScript:void(0)"));
    try testing.expect(!docChanging("\x01\x1f java\tscr\nipt\r:x"));
}

// ── (g) 흉내 전용 자식 세션(사용자 결정 2026-11-17 「틈 막기」) ───────────────────────────────────────────────────────────────

test "W9e① (g) 세션: 묶인 바람이면 info → attach → ready(빈 세션), 묶이지 않으면 root, 죽은 렌더러에는 붙지 않고, targetId 를 쥐면 다시 붙기는 곧 attach" {
    var s: Session = .{};
    try testing.expectEqual(Route.root, s.route(false)); // 묶이지 않은 흉내(에이전트 탭·#4737 뒤 사용자 탭) — 지금 동작
    try testing.expectEqual(SessionStep.none, s.next(false, true));
    try testing.expectEqual(Route.wait, s.route(true));
    try testing.expectEqual(SessionStep.none, s.next(true, false)); // 죽은 렌더러(E11 의 같은 조심)
    try testing.expectEqual(SessionStep.info, s.next(true, true));
    s.sent(.info, 10);
    try testing.expectEqual(SessionStep.none, s.next(true, true)); // 답을 기다린다 — 두 번 내지 않는다
    try testing.expectEqual(Session.Outcome.none, s.infoAnswered(11, "T1")); // 다른 번호
    try testing.expectEqual(Session.Outcome.attach, s.infoAnswered(10, "T1"));
    try testing.expectEqual(SessionStep.attach, s.next(true, true));
    s.sent(.attach, 12);
    try testing.expectEqual(Route.wait, s.route(true));
    try testing.expect(s.sid() == null);
    try testing.expectEqual(Session.Outcome.ready, s.attachAnswered(12, "S1"));
    try testing.expectEqual(Route.session, s.route(true));
    try testing.expectEqualStrings("S1", s.sid().?);
    try testing.expect(!s.armed()); // 빈 세션 — 걸기를 내기 전에는 무장하지 않는다
    try testing.expectEqual(Session.Outcome.none, s.attachAnswered(12, "S9")); // 늦은 같은 답
    try testing.expectEqualStrings("S1", s.sid().?);
    s.gone();
    try testing.expectEqual(SessionStep.attach, s.next(true, true)); // 탭의 page 타깃은 이동해도 같다 — 다시 읽지 않는다
    try testing.expectEqualStrings("T1", s.target().?);
}

test "W9e① (g) 세션 실패: 처음 실패는 targetId 를 다시 읽고 두 번째면 root(그 뒤 붙지 않는다), 못 읽은 답·빈 id·너무 긴 id 도 실패" {
    var s: Session = .{};
    s.sent(.info, 1);
    try testing.expectEqual(Session.Outcome.attach, s.infoAnswered(1, "T1"));
    s.sent(.attach, 2);
    try testing.expectEqual(Session.Outcome.attach, s.attachAnswered(2, null)); // 첫 실패 — 다시
    try testing.expect(s.target() == null);
    try testing.expectEqual(SessionStep.info, s.next(true, true));
    s.sent(.info, 3);
    try testing.expectEqual(Session.Outcome.root, s.infoAnswered(3, "")); // 두 번째 실패
    try testing.expectEqual(Route.root, s.route(true));
    try testing.expectEqual(SessionStep.none, s.next(true, true));
    var long: Session = .{};
    long.sent(.info, 1);
    try testing.expectEqual(Session.Outcome.attach, long.infoAnswered(1, "T"));
    long.sent(.attach, 2);
    const too_long: [max_session_bytes + 1]u8 = @splat('x');
    try testing.expectEqual(Session.Outcome.attach, long.attachAnswered(2, &too_long));
    var unsent: Session = .{};
    try testing.expectEqual(Session.Outcome.attach, unsent.sendFailed()); // 내지 못함도 실패
    try testing.expectEqual(Session.Outcome.root, unsent.sendFailed());
    // 다시 붙은 뒤에는 실패를 새로 센다.
    var again: Session = .{};
    again.sent(.info, 1);
    _ = again.infoAnswered(1, "T");
    again.sent(.attach, 2);
    _ = again.attachAnswered(2, null);
    again.sent(.info, 3);
    _ = again.infoAnswered(3, "T");
    again.sent(.attach, 4);
    try testing.expectEqual(Session.Outcome.ready, again.attachAnswered(4, "S"));
    again.gone();
    again.sent(.attach, 5);
    try testing.expectEqual(Session.Outcome.attach, again.attachAnswered(5, null)); // root 가 아니다
}

test "W9e① (g) 무장: ready 세션으로 걸기를 내면 무장, 지움만으로는 풀리지 않고(떠나는 응답이 뗀다), 떼면 풀리고 다시 붙은 세션은 깨끗하다" {
    var s: Session = .{};
    s.applied();
    try testing.expect(!s.armed()); // 세션이 없다
    s.sent(.info, 1);
    _ = s.infoAnswered(1, "T");
    s.sent(.attach, 2);
    _ = s.attachAnswered(2, "S");
    s.applied();
    try testing.expect(s.armed());
    s.gone();
    try testing.expect(!s.armed() and s.sid() == null and s.phase == .none);
    s.sent(.attach, 3);
    _ = s.attachAnswered(3, "S2");
    try testing.expect(!s.armed());
}

test "W9e① (g) 멈춘 계획: 세션을 붙이는 동안 빈 열·상태 pending(차이가 있을 때만), 풀면 모두 건다, 사이트 밖이면 멈춰도 pending 이 아니다" {
    var t: Tab = .{ .pane_w = 640, .pane_h = 400 };
    try t.setWant(boundTz(1));
    _ = t.navigate("a.test");
    t.parked = true;
    var c: Cmds = .{};
    t.plan(&c);
    try testing.expectEqual(@as(usize, 0), c.len);
    try testing.expect(t.state(1).pending and t.state(1).alive); // maru 는 「sent」(죽은 렌더러의 waiting_renderer 가 아니다)
    t.parked = false;
    t.plan(&c);
    try testing.expectEqual(@as(usize, 1), c.len);
    try testing.expect(find(&c, .timezone).?.set);
    var off: Tab = .{};
    try off.setWant(boundTz(1));
    _ = off.navigate("bank.test");
    off.parked = true;
    try testing.expect(!off.state(1).pending);
}

test "W9e① (g) 세션을 뗐다: 위치 빼고 모두 지운 것으로(실패 까닭은 남김), 사이트 안이면 다음 계획이 새 세션으로 모두 다시 건다 — 위치는 다시 내지 않는다" {
    var t: Tab = .{ .pane_w = 640, .pane_h = 400 };
    var v = phone();
    v.flags.site_bound = true;
    v.site = "a.test";
    v.flags.timezone = true;
    v.timezone = "UTC";
    v.flags.geo = true;
    v.latitude = 1;
    try t.setWant(v);
    _ = t.navigate("a.test");
    var c: Cmds = .{};
    t.plan(&c);
    try testing.expectEqual(@as(usize, 4), c.len); // 화면·터치·시간대·위치
    t.answered(.timezone, false, "{\"message\":\"Invalid timezone\"}");
    t.sessionGone();
    try testing.expect(!t.waiting());
    try testing.expectEqual(Status.failed, t.status[@backingInt(Kind.timezone)]);
    try testing.expect(t.sent[@backingInt(Kind.geo)] != 0);
    t.plan(&c);
    try testing.expectEqual(@as(usize, 3), c.len);
    try testing.expect(find(&c, .geo) == null and find(&c, .metrics).?.set and find(&c, .timezone).?.set);
    // 사이트 밖에서 뗐으면(응답 떼기 — 홉이 이미 지웠다) 다시 낼 것이 없다.
    var off = t;
    try testing.expect(off.navigate("bank.test"));
    off.plan(&c);
    off.sessionGone();
    off.plan(&c);
    try testing.expectEqual(@as(usize, 0), c.len);
}

test "W9e① (g) 길 바꿈의 지움: root 에 건 것(위치 빼고)을 모두 지우고 sent 0, 이미 지웠으면 빈 열, 죽은 렌더러에는 내지 않는다" {
    var t: Tab = .{ .pane_w = 640, .pane_h = 400 };
    var v = phone();
    v.flags.timezone = true;
    v.timezone = "UTC";
    v.flags.geo = true;
    v.latitude = 1;
    try t.setWant(v);
    var c: Cmds = .{};
    t.plan(&c);
    t.planClear(&c);
    try testing.expectEqual(@as(usize, 3), c.len);
    for (c.slice()) |x| try testing.expect(!x.set and x.kind != .geo);
    try testing.expectEqualStrings("Emulation.clearDeviceMetricsOverride", find(&c, .metrics).?.method);
    t.planClear(&c);
    try testing.expectEqual(@as(usize, 0), c.len);
    try testing.expect(t.sent[@backingInt(Kind.geo)] != 0);
    var dead: Tab = .{};
    try dead.setWant(boundTz(1));
    dead.plan(&c);
    dead.rendererGone();
    dead.planClear(&c);
    try testing.expectEqual(@as(usize, 0), c.len);
}

test "W9e① (g) 같은 표에서 「응답이 떠남이다(leaving)」 ⇔ 「홉이 사이트 밖으로 본다(!siteCovers)」 — IO 의 떼기와 UI 의 홉이 어긋나지 않는다" {
    const hosts = [_]?[]const u8{ "a.test", "www.a.test", "A.TEST", "x.y.a.test", "bank.test", "evila.test", "a.test.evil", "test", "", null, "a.test." };
    var t: Tab = .{};
    try t.setWant(boundTz(1));
    for (hosts) |h| {
        try testing.expectEqual(!t.siteCovers(h), leaving("a.test", h));
        var g = t;
        _ = g.navigate("a.test");
        const was_on = g.on_site;
        _ = g.hop(h, "a.test");
        try testing.expectEqual(was_on and !g.on_site, leaving("a.test", h));
    }
    try testing.expect(leaving("a.test", null) and !leaving("a.test", "a.test") and leaving("a.test", "bank.test"));
}
