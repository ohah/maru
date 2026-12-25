//! sidecar 가 쥔 DevTools 호출 표(W9-0b — CEF 를 모르는 부분, `pure_tests`). maru 가 `devtools_call` 로 시작하고 인자 조각
//! (`devtools_call_data`)을 다 보내면 CDP 메시지(`{"id","method","params"}`)를 만들어 CEF 에 보낸다(`devtools.zig`). 답은 그
//! 메시지 번호로 찾는다.
//!
//! - 메시지 번호는 다른 DevTools 사용처와 겹치지 않는 대역 `[1<<29, 1<<30)` 이다 — 권한(0 부터)·알림(20000 부터)·미디어 메뉴
//!   (1<<30 부터). 관찰자는 브라우저의 DevTools 세션을 함께 쓰므로 모두가 모든 결과를 받는다 — 대역으로 제 것만 고른다.
//! - 인자는 JSON **객체** 하나여야 한다 — 그대로 이어 붙이므로, 객체가 아니면(`1},"id":7`) 메시지 모양을 바꿀 수 있다. 메서드
//!   이름은 wire 가 이미 영숫자와 `.` 로 닫았다.
//! - 자리는 전체 `max_devtools_calls`·탭마다 `max_devtools_calls_per_browser` 개 — maru 도 그만큼만 기다리지만, 답을 영영 못 받는
//!   호출(렌더러가 멈추면 CDP 는 답도 detach 도 주지 않는다)이 자리를 막지 않게 `stale_ms` 가 지난 것은 `takeStale` 이 꺼낸다
//!   (`devtools.zig` 가 주기적으로). 탭마다 상한이 있어 멈춘 페이지 하나가 다른 탭의 호출을 막지 못한다.
//! - 인자 중첩 깊이도 본다 — CDP 파서의 깊이 한도를 넘으면 번호 없는 오류가 나 그 호출은 답을 받지 못한다.

const array_repeat = @import("array_repeat");

const std = @import("std");
const frames_mod = @import("devtools_frames.zig");
const shot_plan = @import("shot_plan.zig");
const protocol = @import("web_sidecar_protocol");
const message = protocol.message;
const BrowserId = message.BrowserId;

pub const capacity = message.max_devtools_calls;
pub const id_base: i32 = 1 << 29;
pub const id_end: i32 = 1 << 30;

pub const Phase = enum { collecting, sent };

pub const Call = struct {
    browser: BrowserId,
    call: u32,
    method_buf: [message.max_devtools_method_bytes]u8 = undefined,
    method_len: usize,
    params: std.ArrayList(u8) = .empty,
    params_size: u32,
    phase: Phase = .collecting,
    /// 보낸 CDP 메시지 번호(보내기 전 0).
    cdp_id: i32 = 0,
    started_ms: i64,
    /// 보낸 때(보내기 전 0).
    sent_ms: i64 = 0,
    /// maru 의 kick(`message.devtools_kick_*` 와 꼭 같은 호출) — 짧은 시한(`kick_stale_ms`)에 놓는다(W9b②-3 적대 리뷰 3 회차).
    kick: bool = false,
    /// wire 30: 보낼 frame(다른 사이트 iframe 의 세션 — 비면 root). `devtools_frames.zig`.
    frame_buf: [message.max_devtools_frame_bytes]u8 = undefined,
    frame_len: u8 = 0,
    /// 인자를 다 받았지만 그 frame 의 세션이 붙기를, root 면 스크린샷 면·탭 크기(`capture.zig`)를 기다린다(아직 보내지 않았다 — 시한이면 `send_failed`).
    parked: bool = false,
    /// 보낸 frame 세션의 세대(`devtools_frames.Session.gen` — 답·시한이 그 세션의 셈만 돌려놓게).
    sent_gen: u32 = 0,

    pub fn frame(self: *const Call) []const u8 {
        return self.frame_buf[0..self.frame_len];
    }

    pub fn method(self: *const Call) []const u8 {
        return self.method_buf[0..self.method_len];
    }

    /// root 의 스크린샷인가(maru 의 kick 도 — `isKick` 이 가른다).
    pub fn isShot(self: *const Call) bool {
        return self.frame_len == 0 and std.mem.eql(u8, self.method(), message.devtools_kick_method);
    }

    /// maru 의 kick 과 꼭 같은 호출인가(보내기 전 — 보낸 뒤에는 `kick`).
    pub fn isKick(self: *const Call) bool {
        return self.isShot() and std.mem.eql(u8, self.params.items, message.devtools_kick_params);
    }

    /// 인자를 다 받았는가(인자 없는 호출은 처음부터).
    pub fn complete(self: *const Call) bool {
        return self.params.items.len == self.params_size;
    }

    pub fn deinit(self: *Call, gpa: std.mem.Allocator) void {
        self.params.deinit(gpa);
    }
};

pub const BeginError = error{ Busy, Duplicate, Forbidden };

/// maru 를 거쳐 오는 호출이 부를 수 없는 메서드(W9d② — J4·J6·J13): `Network.enable`·`Network.disable` 은 본문 기록이 건 버퍼 상한을 바꾸거나
/// (disable 뒤 enable {} 이면 12 MB 본문이 돌아왔다 — J4-D) 기록을 말없이 끈다(J6). `Fetch.*` 는 요청을 가로채 바꾼다(막기·가짜 응답은 따로
/// 묻는 W9d③·④ 의 몫이다). 세션이 하나라 이 호출과 sidecar 의 기록이 같은 Network 도메인을 쓴다.
///
/// 재검증 5 차 S1(서비스 워커 갈래 새 설계 — 공격 2 A7·A16): `Target.*` 도 막는다 — 같은 세션에 sidecar 가 서비스 워커 auto-attach 를 건다.
/// 떼면(`setAutoAttach`·`detachFromTarget`) 워커 사건이 말없이 끊기고 멈춰 붙은 워커가 놓이기 앞에 떼어 영영 멈출 수 있으며(재검증 12 차 —
/// sidecar 는 새로 뜨는 워커를 멈춰 붙여 enable 뒤에 놓는다; 그 차례를 바꾸면 눈먼 때가 다시 생긴다), 다른 탭·브라우저 전체를 본다
/// (`setDiscoverTargets`). `Runtime.runIfWaitingForDebugger` 는 페이지 세션의 것이라 워커를 놓지 않는다(해가 없다 — 판정 `swwait-agent`). maru 가 쓰는 꼴 하나 — 인자 없는 `getTargetInfo`(그 탭 자신의
/// 주소: localStorage 의 출처 확인 — `web_cdp_storage.zig` 가 `{}` 로 보낸다)만 받는다(`targetParamsAllowed`). 재검증 6 차 F11: 전에는
/// `getTargets`·`activateTarget`·`targetId` 를 준 `getTargetInfo` 도 받아, 이 길을 쓰는 쪽이 다른 탭(사용자 탭 포함)의 주소와 다른 사이트 서비스
/// 워커의 스크립트 주소를 보고 다른 탭을 앞으로 올릴 수 있었다(v20l r11 실측 — 지금은 에이전트가 메서드를 고를 길이 없어 해가 없었다).
pub fn forbiddenMethod(method: []const u8) bool {
    if (std.mem.eql(u8, method, "Network.enable") or std.mem.eql(u8, method, "Network.disable")) return true;
    // W9d③: 막기·엄격 모드와 같은 것을 scope·⊘ 없이 바꾸는 길(§12 P1-11) — 서비스 워커 우회는 sidecar 의 `net_domain` 만 보낸다.
    // 20 회 검증 B DEF-4 와 표면 훑기(CDP Network·Fetch·Emulation — 기준: 막기를 피하거나 흉내 내는가):
    //   - `emulateNetworkConditionsByRule` — 주소 패턴마다 offline(실측 CEF 154: fetch TypeError, 서버 0 — 규칙 없는 막기).
    //   - `continueInterceptedRequest` — 가로챈 요청을 바꿔 보낸다(가로채기는 이미 막지만 짝을 함께 막는다).
    //   - `loadNetworkResource` — 프로필의 쿠키로 탭 길 밖에서 주소를 받아 온다(막힌 주소를 규칙 밖에서 받는 길 — 재지 않았다, 방어).
    //   남긴 것: `setCacheDisabled`(HTTP 캐시 응답도 막기가 본다), `setExtraHTTPHeaders`·쿠키(패턴은 주소만 본다), `replayXHR`(탭 길로 다시
    //   가 막힌다). `overrideNetworkState`·`setUserAgentOverride`·`Emulation.*` 는 막기와 무관하나 W9e① 의 흉내 한 주인 몫으로 아래에서 막는다.
    for ([_][]const u8{
        "Network.setBypassServiceWorker",
        "Network.setBlockedURLs",
        "Network.setRequestInterception",
        "Network.continueInterceptedRequest",
        "Network.emulateNetworkConditions",
        "Network.emulateNetworkConditionsByRule",
        "Network.loadNetworkResource",
    }) |m| {
        if (std.mem.eql(u8, method, m)) return true;
    }
    // 2 차 검증 NEW-1: 지킴은 바깥 메서드 이름만 본다 — `Target` 은 그 안에 다른 CDP 를 싣는 길이다(실측 CEF 154: `attachToTarget{flatten:false}`
    // 뒤 `sendMessageToTarget` 이 실은 `Network.enable`·`Network.setBlockedURLs` 가 지나 fetch 가 막혔다, 서버 0). 훑기(CDP 1.3 의 모든 도메인 —
    // 기준: 다른 세션·다른 브라우저를 열거나 메시지를 옮기는가): `Target.attachToTarget`·`attachToBrowserTarget`·`setAutoAttach`·`autoAttachRelated`
    // (둘째 세션), `sendMessageToTarget`(옮기기), `exposeDevToolsProtocol`(페이지 JS 에 CDP), `createTarget`·`createBrowserContext`(maru 가 모르는
    // 브라우저 — 규칙이 없다)·`closeTarget`·`activateTarget`·`detachFromTarget`·`setDiscoverTargets`·`setRemoteLocations`. 그래서 `Target.*` 를 모두
    // 막고 maru 가 쓰는 읽기 하나(`getTargetInfo` — 저장소 op 의 출처 확인)만 둔다. 다른 도메인에는 세션을 여는 메서드가 없다(`ServiceWorker.*` 는
    // 워커 상태만 — 그 요청은 서비스 워커 길로 와 막기가 본다, `Runtime.addBinding` 은 페이지 JS 에 함수만, `Browser.*`·`Tethering.*` 는 브라우저
    // 세션 것이라 세션을 열지 않는다 — 다만 `Browser.grantPermissions` 류는 탭 세션에서도 context 전체에 듣는다(W9e① E15 — 아래에서 막는다)).
    // 재검증 6 차 F11(W9d②): 그 읽기도 인자 없는 꼴만 — `targetId` 를 준 `getTargetInfo` 는 다른 탭을 본다(`targetParamsAllowed`).
    if (std.mem.startsWith(u8, method, "Target.")) return !std.mem.eql(u8, method, target_info_method);
    // 3 차 검증 N-B3-f: `Browser.executeBrowserCommand`(예: openTabSearch)는 CEF 154 에서 답하지 않고 그 탭의 뒤 DevTools 호출·`Runtime.evaluate` 를
    // 모두 멈추게 했다(실측 — 첫 훑기에서 남은 29 호출이 함께 멈췄다). maru 는 쓰지 않는다 — 막기와 무관한 방어.
    if (std.mem.eql(u8, method, "Browser.executeBrowserCommand")) return true;
    // W9e①: 기기 흉내의 한 주인은 sidecar 의 `emulation.zig` 다(계획 §2·§7) — maru 를 거친 호출이 흉내를 scope·◫ 없이 바꾸거나(UA·언어·위치),
    // 렌더러가 죽은 탭에 `setDeviceMetricsOverride` 를 보내 sidecar 를 통째로 죽이거나(실측 E11), context 전체에 위치 권한을 주지(E15) 못하게.
    // 네트워크 조건의 다른 둘(`ByRule` — 위 목록에 이미 있다 — 과 `overrideNetworkState`)도 막는다 — W9e② 의 CPU·네트워크 조건은 sidecar 만 건다
    // (`net_domain` 의 `cond_*`·`online_*`, CPU 는 `Emulation.setCPUThrottlingRate` — `Emulation.*` 로 막힌다).
    for ([_][]const u8{ "Network.setUserAgentOverride", "Network.overrideNetworkState", "Browser.grantPermissions", "Browser.setPermission", "Browser.resetPermissions" }) |m| {
        if (std.mem.eql(u8, method, m)) return true;
    }
    // W9e②: 성능 trace 의 한 주인은 sidecar 의 `tracing.zig` 다 — maru 를 거친 호출이 trace 를 시작·끝내거나 그 스트림을 읽거나(`IO.*` 는 같은
    // 세션이면 작은 수 핸들로 남의 스트림을 읽는다 — ATTACK_3 a3_io), isolate 전체를 담는 힙 스냅숏·프로필(사용자 iframe 의 비밀 — h1·o1)·
    // 프로세스 전체 지표(m1)를 얻지 못하게.
    for ([_][]const u8{ "Tracing.", "IO.", "HeapProfiler.", "Profiler.", "Performance.", "Memory.", "SystemInfo." }) |prefix| {
        if (std.mem.startsWith(u8, method, prefix)) return true;
    }
    return std.mem.startsWith(u8, method, "Fetch.") or std.mem.startsWith(u8, method, "Emulation.");
}

const target_info_method = "Target.getTargetInfo";

/// 재검증 6 차 F11: `Target.getTargetInfo` 는 인자가 없을 때만(빈 값 또는 빈 객체 `{}` — 공백은 받는다) — `targetId` 를 주면 다른 탭을 본다.
/// 다른 메서드는 여기서 보지 않는다(참). 인자 글 전체가 오기 전(`begin`)에는 크기로만 거른다(`target_params_max`).
pub fn targetParamsAllowed(method: []const u8, params: []const u8) bool {
    if (!std.mem.eql(u8, method, target_info_method)) return true;
    const p = std.mem.trim(u8, params, " \t\r\n");
    if (p.len == 0) return true;
    if (p[0] != '{' or p[p.len - 1] != '}') return false;
    return std.mem.trim(u8, p[1 .. p.len - 1], " \t\r\n").len == 0;
}

/// 인자 없는 `getTargetInfo` 의 인자 글이 가질 수 있는 크기의 위 끝(공백을 넉넉히) — 넘으면 `begin` 에서 곧 막는다.
const target_params_max: u32 = 64;

pub const AddResult = union(enum) {
    /// 모르는 호출 — 버린다(이미 실패로 답했다).
    unknown,
    more,
    ready: *Call,
    /// 알린 크기보다 많다 — 그 호출은 `invalid_request` 로 답하고 버린다.
    overflow: *Call,
    out_of_memory: *Call,
};

pub const Table = struct {
    slots: [capacity]?Call = @splat(null),
    next_id: i32 = id_base,
    /// 답을 기다리는 시한(판정자는 짧게 — `devtools.zig`).
    stale_ms: i64 = message.devtools_stale_ms,
    /// kick 의 시한(둘 가운데 짧은 것을 쓴다).
    kick_stale_ms: i64 = message.devtools_kick_stale_ms,

    pub fn deinit(self: *Table, gpa: std.mem.Allocator) void {
        for (&self.slots) |*s| if (s.*) |*v| v.deinit(gpa);
        self.* = .{};
    }

    pub fn isEmpty(self: *const Table) bool {
        for (self.slots) |s| if (s != null) return false;
        return true;
    }

    pub fn find(self: *Table, browser: BrowserId, call: u32) ?*Call {
        for (&self.slots) |*s| if (s.*) |*v| if (v.browser == browser and v.call == call) return v;
        return null;
    }

    /// 새 호출의 자리를 잡는다. 메서드 이름·크기는 wire 가 검사했다.
    pub fn begin(self: *Table, value: message.DevtoolsCall, now_ms: i64) BeginError!*Call {
        if (forbiddenMethod(value.method)) return error.Forbidden;
        // wire 30: frame 세션으로는 업로드가 쓰는 메서드만(둘째 세션이 새 특권 통로가 되지 않게 — 공격 A1-5).
        if (value.frame.len > 0 and !frames_mod.frameMethodAllowed(value.method)) return error.Forbidden;
        if (std.mem.eql(u8, value.method, target_info_method) and value.params_size > target_params_max) return error.Forbidden;
        if (self.find(value.browser, value.call) != null) return error.Duplicate;
        var of_browser: usize = 0;
        for (self.slots) |s| if (s) |v| if (v.browser == value.browser) {
            of_browser += 1;
        };
        if (of_browser >= message.max_devtools_calls_per_browser) return error.Busy;
        for (&self.slots) |*s| if (s.* == null) {
            s.* = .{ .browser = value.browser, .call = value.call, .method_len = value.method.len, .params_size = value.params_size, .started_ms = now_ms, .frame_len = @intCast(value.frame.len) };
            @memcpy(s.*.?.method_buf[0..value.method.len], value.method);
            @memcpy(s.*.?.frame_buf[0..value.frame.len], value.frame);
            return &s.*.?;
        };
        return error.Busy;
    }

    pub fn addData(self: *Table, gpa: std.mem.Allocator, value: message.DevtoolsData) AddResult {
        const c = self.find(value.browser, value.call) orelse return .unknown;
        if (c.phase != .collecting) return .{ .overflow = c };
        if (c.params.items.len + value.bytes.len > c.params_size) return .{ .overflow = c };
        c.params.appendSlice(gpa, value.bytes) catch return .{ .out_of_memory = c };
        return if (c.complete()) .{ .ready = c } else .more;
    }

    fn takeId(self: *Table) i32 {
        const id = self.next_id;
        self.next_id = if (self.next_id + 1 >= id_end) id_base else self.next_id + 1;
        return id;
    }

    pub const BuildError = error{ InvalidParams, OutOfMemory };

    /// 보낼 CDP 메시지를 만들고 번호를 매긴다(부른 쪽이 해제). 인자가 JSON 객체 하나가 아니면 `InvalidParams`.
    pub fn buildMessage(self: *Table, gpa: std.mem.Allocator, c: *Call) BuildError![]u8 {
        return self.buildMessageIn(gpa, c, null);
    }

    /// `buildMessage` 와 같되 자식 세션(`sid` — 16 진, `devtools_frames.sessionIdOf` 가 본 것)으로(wire 30 frame 호출).
    pub fn buildMessageIn(self: *Table, gpa: std.mem.Allocator, c: *Call, sid: ?[]const u8) BuildError![]u8 {
        std.debug.assert(c.complete() and c.phase == .collecting);
        const params = c.params.items;
        if (params.len != 0) {
            const first = std.mem.trimStart(u8, params, " \t\r\n");
            if (first.len == 0 or first[0] != '{') return error.InvalidParams;
            if (!try std.json.validate(gpa, params)) return error.InvalidParams;
            if (!protocol.fields.jsonDepthWithin(params, message.max_devtools_params_depth)) return error.InvalidParams;
        }
        if (!targetParamsAllowed(c.method(), params)) return error.InvalidParams; // 재검증 6 차 F11
        c.kick = std.mem.eql(u8, c.method(), message.devtools_kick_method) and std.mem.eql(u8, params, message.devtools_kick_params);
        const id = self.takeId();
        const json = if (sid) |sd| (if (params.len == 0)
            try std.fmt.allocPrint(gpa, "{{\"id\":{d},\"sessionId\":\"{s}\",\"method\":\"{s}\"}}", .{ id, sd, c.method() })
        else
            try std.fmt.allocPrint(gpa, "{{\"id\":{d},\"sessionId\":\"{s}\",\"method\":\"{s}\",\"params\":{s}}}", .{ id, sd, c.method(), params })) else if (params.len == 0)
            try std.fmt.allocPrint(gpa, "{{\"id\":{d},\"method\":\"{s}\"}}", .{ id, c.method() })
        else
            try std.fmt.allocPrint(gpa, "{{\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}", .{ id, c.method(), params });
        c.cdp_id = id;
        c.phase = .sent;
        c.params.clearAndFree(gpa); // 보냈다 — 결과를 기다리는 동안 쥐지 않는다
        return json;
    }

    /// 그 (탭, frame) 의 세워 둔 호출 하나(세션이 붙었다 — 보낸다; 붙지 못했다 — 답한다).
    pub fn nextParked(self: *Table, browser: BrowserId, frame: []const u8) ?*Call {
        for (&self.slots) |*s| if (s.*) |*v| if (v.parked and v.browser == browser and std.mem.eql(u8, v.frame(), frame)) return v;
        return null;
    }

    /// 그 탭의 세워 둔 root 호출 가운데 먼저 온 것(`capture.zig` — 면을 키우거나 크기가 닿기를 기다린다).
    pub fn oldestParkedRoot(self: *Table, browser: BrowserId) ?*Call {
        var best: ?*Call = null;
        for (&self.slots) |*s| if (s.*) |*v| if (v.parked and v.frame_len == 0 and v.browser == browser) {
            if (best == null or v.started_ms < best.?.started_ms) best = v;
        };
        return best;
    }

    /// 그 탭에 보내 답을 기다리는 스크린샷 가운데 마지막에 보낸 때 — `kick` 이면 maru 의 kick 만, 아니면 kick 이 아닌 것만. 없으면 null.
    pub fn shotSentAt(self: *const Table, browser: BrowserId, kick: bool) ?i64 {
        var at: ?i64 = null;
        for (self.slots) |s| if (s) |v| if (v.browser == browser and v.phase == .sent and v.kick == kick and v.isShot()) {
            at = @max(at orelse v.sent_ms, v.sent_ms);
        };
        return at;
    }

    /// 주 문서가 `committed_ms` 에 선 이동에 휩쓸린 스크린샷 하나의 CDP 번호(kick 은 제 짧은 시한이 있다).
    pub fn sweptShot(self: *const Table, browser: BrowserId, committed_ms: i64, now_ms: i64) ?i32 {
        for (self.slots) |s| if (s) |v| if (v.browser == browser and v.phase == .sent and !v.kick and v.isShot()) {
            if (shot_plan.swept(v.sent_ms, committed_ms, now_ms)) return v.cdp_id;
        };
        return null;
    }

    /// 그 번호로 보내 아직 답을 기다리는 호출.
    pub fn sentById(self: *Table, cdp_id: i32) ?*Call {
        for (&self.slots) |*s| if (s.*) |*v| if (v.phase == .sent and v.cdp_id == cdp_id) return v;
        return null;
    }

    /// 그 (탭, frame) 의 세션으로 보낸 호출 하나를 꺼낸다(세션이 사라졌다 — 답이 오지 않는다).
    pub fn takeSentIn(self: *Table, browser: BrowserId, frame: []const u8) ?Call {
        for (&self.slots) |*s| if (s.*) |v| if (v.phase == .sent and v.frame_len > 0 and v.browser == browser and std.mem.eql(u8, v.frame(), frame)) {
            s.* = null;
            return v;
        };
        return null;
    }

    /// 그 메시지 번호로 보낸 호출을 꺼낸다(대역 밖이거나 모르면 null — 다른 사용처의 결과).
    pub fn takeByCdpId(self: *Table, cdp_id: i32) ?Call {
        if (cdp_id < id_base or cdp_id >= id_end) return null;
        for (&self.slots) |*s| if (s.*) |v| if (v.phase == .sent and v.cdp_id == cdp_id) {
            s.* = null;
            return v;
        };
        return null;
    }

    /// frame 세션으로 온 답의 번호로 꺼낸다 — 그 번호가 대역 안이고, 그 호출이 **그 세션으로 보낸 것**(같은 탭·같은 frame·같은 세대)일 때만.
    /// 번호는 렌더러가 쓴 글이다: 탈취된 다른 사이트 iframe 렌더러가 제 세션에 짐작한 번호의 답을 보내 다른 탭·root 호출의 답을 가로채지 못하게,
    /// 대역 밖의 큰 수가 i32 변환에서 터지지 않게(적대 검증 13 회차 MED 둘).
    pub fn takeSessionAnswer(self: *Table, cdp_id: i64, browser: BrowserId, f: []const u8, gen: u32) ?Call {
        if (cdp_id < id_base or cdp_id >= id_end) return null;
        const id: i32 = @intCast(cdp_id);
        for (&self.slots) |*s| if (s.*) |v| if (v.phase == .sent and v.cdp_id == id) {
            if (v.browser != browser or v.frame_len == 0 or v.sent_gen != gen or !std.mem.eql(u8, v.frame(), f)) return null;
            s.* = null;
            return v;
        };
        return null;
    }

    pub fn take(self: *Table, c: *Call) Call {
        for (&self.slots) |*s| if (s.*) |*v| if (v == c) {
            const out = v.*;
            s.* = null;
            return out;
        };
        unreachable;
    }

    /// 그 브라우저의 호출 하나를 꺼낸다(DevTools 가 떨어졌다·브라우저가 닫혔다 — 부른 쪽이 null 까지 되풀이해 `detached` 로 답한다).
    pub fn takeForBrowser(self: *Table, browser: BrowserId) ?Call {
        for (&self.slots) |*s| if (s.*) |v| if (v.browser == browser) {
            s.* = null;
            return v;
        };
        return null;
    }

    /// 시한이 지난 호출 하나를 꺼낸다(null 까지 되풀이해 `expired` 로 답한다). kick 은 짧은 시한으로.
    pub fn takeStale(self: *Table, now_ms: i64) ?Call {
        for (&self.slots) |*s| if (s.*) |v| if (now_ms - v.started_ms >= self.staleOf(&v)) {
            s.* = null;
            return v;
        };
        return null;
    }

    fn staleOf(self: *const Table, c: *const Call) i64 {
        return if (c.kick) @min(self.stale_ms, self.kick_stale_ms) else self.stale_ms;
    }
};

const testing = std.testing;

fn callOf(browser: BrowserId, call: u32, method: []const u8, params_size: u32) message.DevtoolsCall {
    return .{ .browser = browser, .call = call, .method = method, .params_size = params_size };
}

test "인자 조각을 모아 CDP 메시지를 만들고, 대역 안의 번호로만 답을 찾는다" {
    var t: Table = .{};
    defer t.deinit(testing.allocator);
    const params = "{\"expression\":\"1+1\",\"returnByValue\":true}";
    const c = try t.begin(callOf(3, 7, "Runtime.evaluate", params.len), 0);
    try testing.expect(!c.complete());
    try testing.expectEqual(AddResult.more, t.addData(testing.allocator, .{ .browser = 3, .call = 7, .bytes = params[0..10] }));
    const ready = t.addData(testing.allocator, .{ .browser = 3, .call = 7, .bytes = params[10..] });
    try testing.expect(ready == .ready and ready.ready == c);
    const json = try t.buildMessage(testing.allocator, c);
    defer testing.allocator.free(json);
    try testing.expectEqualStrings("{\"id\":536870912,\"method\":\"Runtime.evaluate\",\"params\":{\"expression\":\"1+1\",\"returnByValue\":true}}", json);
    try testing.expectEqual(@as(usize, 0), c.params.capacity); // 보낸 뒤 인자를 쥐지 않는다
    // 다른 사용처의 번호(미디어 메뉴 1<<30 · 권한 0)는 모른다.
    try testing.expect(t.takeByCdpId(1 << 30) == null);
    try testing.expect(t.takeByCdpId(0) == null);
    var got = t.takeByCdpId(id_base).?;
    defer got.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 7), got.call);
    try testing.expect(t.find(3, 7) == null);
}

test "wire 30: frame 호출은 업로드의 메서드만 받고 frame 을 쥔다, 자식 세션 메시지는 sessionId 를 싣는다, 세운 호출·보낸 호출을 frame 으로 찾는다" {
    var t: Table = .{};
    defer t.deinit(testing.allocator);
    try testing.expectError(error.Forbidden, t.begin(.{ .browser = 3, .call = 1, .method = "Network.getCookies", .params_size = 0, .frame = "AB" }, 0));
    try testing.expectError(error.Forbidden, t.begin(.{ .browser = 3, .call = 1, .method = "Target.attachToTarget", .params_size = 0, .frame = "AB" }, 0));
    const c = try t.begin(.{ .browser = 3, .call = 1, .method = "DOM.describeNode", .params_size = 2, .frame = "AB" }, 0);
    try testing.expectEqualStrings("AB", c.frame());
    _ = t.addData(testing.allocator, .{ .browser = 3, .call = 1, .bytes = "{}" });
    c.parked = true;
    try testing.expect(t.nextParked(3, "AB") == c);
    try testing.expect(t.nextParked(3, "CD") == null);
    c.parked = false;
    const json = try t.buildMessageIn(testing.allocator, c, "5E55");
    defer testing.allocator.free(json);
    try testing.expectEqualStrings("{\"id\":536870912,\"sessionId\":\"5E55\",\"method\":\"DOM.describeNode\",\"params\":{}}", json);
    var gone = t.takeSentIn(3, "AB").?;
    gone.deinit(testing.allocator);
    try testing.expect(t.takeSentIn(3, "AB") == null);
}

test "적대 검증 13 회차: frame 세션의 답은 그 세션으로 보낸 호출만 꺼낸다 — 다른 탭·root·다른 frame·앞 세대·대역 밖(큰 수)은 버린다" {
    var t: Table = .{};
    defer t.deinit(testing.allocator);
    const root = try t.begin(callOf(4, 9, "Runtime.evaluate", 0), 0); // 다른 탭의 root 호출
    const j0 = try t.buildMessage(testing.allocator, root);
    testing.allocator.free(j0);
    const c = try t.begin(.{ .browser = 3, .call = 1, .method = "DOM.describeNode", .params_size = 0, .frame = "AB" }, 0);
    c.sent_gen = 7;
    const j1 = try t.buildMessageIn(testing.allocator, c, "5E55");
    testing.allocator.free(j1);
    try testing.expect(t.takeSessionAnswer(id_base, 3, "AB", 7) == null); // 그 번호는 다른 탭의 root 호출
    try testing.expect(t.takeSessionAnswer(id_base + 1, 4, "AB", 7) == null); // 다른 탭
    try testing.expect(t.takeSessionAnswer(id_base + 1, 3, "CD", 7) == null); // 다른 frame
    try testing.expect(t.takeSessionAnswer(id_base + 1, 3, "AB", 6) == null); // 앞 세대
    try testing.expect(t.takeSessionAnswer(@as(i64, std.math.maxInt(i32)) + 1, 3, "AB", 7) == null); // i32 를 넘는 수
    try testing.expect(t.takeSessionAnswer(999_999_999_999, 3, "AB", 7) == null);
    var got = t.takeSessionAnswer(id_base + 1, 3, "AB", 7).?;
    defer got.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 1), got.call);
    var other = t.takeByCdpId(id_base).?; // 다른 탭의 호출은 그대로 남았다
    other.deinit(testing.allocator);
}

test "인자 없는 호출은 params 없이, 번호는 대역 안에서 돈다" {
    var t: Table = .{ .next_id = id_end - 1 };
    defer t.deinit(testing.allocator);
    const c = try t.begin(callOf(3, 1, "Page.enable", 0), 0);
    try testing.expect(c.complete());
    const json = try t.buildMessage(testing.allocator, c);
    defer testing.allocator.free(json);
    try testing.expectEqualStrings("{\"id\":1073741823,\"method\":\"Page.enable\"}", json);
    try testing.expectEqual(id_base, t.next_id);
}

test "인자는 JSON 객체 하나여야 한다 — 이어 붙여 메시지 모양을 바꾸지 못한다" {
    var t: Table = .{};
    defer t.deinit(testing.allocator);
    for ([_][]const u8{ "1},\"id\":7", "[1]", "\"s\"", "{\"a\":1}x", "{\"a\":1},{\"b\":2}", "{", " ", "{\"a\":1}}" }) |bad| {
        const c = try t.begin(callOf(3, 9, "A.b", @intCast(bad.len)), 0);
        _ = t.addData(testing.allocator, .{ .browser = 3, .call = 9, .bytes = bad });
        try testing.expectError(error.InvalidParams, t.buildMessage(testing.allocator, c));
        var gone = t.take(c);
        gone.deinit(testing.allocator);
    }
    const c = try t.begin(callOf(3, 9, "A.b", 9), 0);
    _ = t.addData(testing.allocator, .{ .browser = 3, .call = 9, .bytes = " {\"a\":1}" ++ "\n" });
    const json = try t.buildMessage(testing.allocator, c);
    testing.allocator.free(json);
}

test "알린 크기를 넘는 조각·보낸 뒤의 조각은 넘침, 모르는 호출은 버림" {
    var t: Table = .{};
    defer t.deinit(testing.allocator);
    const c = try t.begin(callOf(3, 2, "A.b", 4), 0);
    try testing.expect(t.addData(testing.allocator, .{ .browser = 3, .call = 2, .bytes = "{\"a\":1}" }) == .overflow);
    try testing.expect(t.addData(testing.allocator, .{ .browser = 4, .call = 2, .bytes = "{}" }) == .unknown);
    var gone = t.take(c);
    gone.deinit(testing.allocator);
    const d = try t.begin(callOf(3, 2, "A.b", 2), 0);
    _ = t.addData(testing.allocator, .{ .browser = 3, .call = 2, .bytes = "{}" });
    testing.allocator.free(try t.buildMessage(testing.allocator, d));
    try testing.expect(t.addData(testing.allocator, .{ .browser = 3, .call = 2, .bytes = "{}" }) == .overflow);
}

test "kick(메서드와 인자가 꼭 같은 것)만 짧은 시한으로 꺼낸다 — 인자가 한 바이트라도 다르면 보통 시한" {
    var t: Table = .{};
    defer t.deinit(testing.allocator);
    const kp = message.devtools_kick_params;
    const not_kick = "{\"format\":\"jpeg\",\"quality\":1,\"clip\":{\"x\":0,\"y\":0,\"width\":2,\"height\":1,\"scale\":1}}";
    const cases = [_]struct { browser: BrowserId, method: []const u8, params: []const u8 }{
        .{ .browser = 3, .method = message.devtools_kick_method, .params = kp },
        .{ .browser = 3, .method = "Runtime.evaluate", .params = kp },
        .{ .browser = 4, .method = message.devtools_kick_method, .params = not_kick },
    };
    for (cases, 0..) |k, i| {
        const c = try t.begin(callOf(k.browser, @intCast(i + 1), k.method, @intCast(k.params.len)), 0);
        _ = t.addData(testing.allocator, .{ .browser = k.browser, .call = @intCast(i + 1), .bytes = k.params });
        testing.allocator.free(try t.buildMessage(testing.allocator, c));
    }
    try testing.expect(t.takeStale(message.devtools_kick_stale_ms - 1) == null);
    try testing.expectEqual(@as(u32, 1), t.takeStale(message.devtools_kick_stale_ms).?.call);
    try testing.expect(t.takeStale(message.devtools_kick_stale_ms) == null); // 나머지는 kick 이 아니다
    try testing.expectEqual(@as(u32, 2), t.takeStale(t.stale_ms).?.call);
    try testing.expectEqual(@as(u32, 3), t.takeStale(t.stale_ms).?.call);
    // 판정자가 시한을 kick 보다 짧게 줄이면 그것을 쓴다.
    t.stale_ms = 1_000;
    const c = try t.begin(callOf(3, 9, message.devtools_kick_method, kp.len), 0);
    _ = t.addData(testing.allocator, .{ .browser = 3, .call = 9, .bytes = kp });
    testing.allocator.free(try t.buildMessage(testing.allocator, c));
    try testing.expectEqual(@as(u32, 9), t.takeStale(1_000).?.call);
}

test "스크린샷: 보낸 것을 kick 과 갈라 세고, 세워 둔 root 호출은 먼저 온 것부터 — frame 호출은 아니다" {
    var t: Table = .{};
    defer t.deinit(testing.allocator);
    const kick = try t.begin(callOf(1, 1, message.devtools_kick_method, message.devtools_kick_params.len), 0);
    try testing.expect(t.addData(testing.allocator, .{ .browser = 1, .call = 1, .bytes = message.devtools_kick_params }) == .ready);
    try testing.expect(kick.isShot() and kick.isKick());
    testing.allocator.free(try t.buildMessage(testing.allocator, kick));
    kick.sent_ms = 3;
    try testing.expectEqual(3, t.shotSentAt(1, true));
    try testing.expect(t.shotSentAt(1, false) == null and t.shotSentAt(2, true) == null);
    const shot = try t.begin(callOf(1, 2, "Page.captureScreenshot", 0), 5);
    try testing.expect(shot.isShot() and !shot.isKick());
    try testing.expect(t.shotSentAt(1, false) == null); // 아직 보내지 않았다
    shot.parked = true;
    try testing.expectEqual(shot, t.oldestParkedRoot(1).?);
    try testing.expect(t.oldestParkedRoot(2) == null);
    shot.parked = false;
    testing.allocator.free(try t.buildMessage(testing.allocator, shot));
    const cdp = shot.cdp_id;
    shot.sent_ms = 7;
    try testing.expectEqual(7, t.shotSentAt(1, false));
    try testing.expectEqual(shot, t.sentById(cdp).?);
    const late_ms = 100 + shot_plan.commit_grace_ms;
    try testing.expectEqual(cdp, t.sweptShot(1, 100, late_ms).?); // kick(보낸 때 3)은 세지 않는다
    try testing.expect(t.sweptShot(1, 100, late_ms - 1) == null and t.sweptShot(1, 6, late_ms) == null and t.sweptShot(2, 100, late_ms) == null);
    var gone = t.takeByCdpId(cdp).?;
    gone.deinit(testing.allocator);
    try testing.expect(t.shotSentAt(1, false) == null and t.sentById(cdp) == null);
    // 먼저 온 것 — 자리의 차례가 아니라 온 때로(앞 자리가 비면 뒤에 온 것이 앞에 앉는다).
    const late = try t.begin(callOf(2, 9, "Page.captureScreenshot", 0), 20);
    const early = try t.begin(callOf(2, 8, "Page.getLayoutMetrics", 0), 10);
    late.parked = true;
    early.parked = true;
    try testing.expectEqual(early, t.oldestParkedRoot(2).?);
    early.parked = false;
    var framed = callOf(3, 1, "DOM.setFileInputFiles", 0);
    framed.frame = "ABCD";
    (try t.begin(framed, 0)).parked = true;
    try testing.expect(t.oldestParkedRoot(3) == null);
}

test "자리는 상한까지, 같은 번호는 거절, 브라우저·시한으로 꺼낸다" {
    var t: Table = .{};
    defer t.deinit(testing.allocator);
    // 탭마다 상한까지 — 전체가 찬다.
    for (0..capacity) |i| _ = try t.begin(callOf(@intCast(3 + i / message.max_devtools_calls_per_browser), @intCast(i + 1), "A.b", 0), @intCast(i * 1000));
    try testing.expectError(error.Busy, t.begin(callOf(99, 99, "A.b", 0), 0));
    try testing.expectError(error.Duplicate, t.begin(callOf(3, 1, "A.b", 0), 0));
    // 시한 — 처음 것(0 ms)만 지났다.
    try testing.expectEqual(@as(u32, 1), t.takeStale(t.stale_ms).?.call);
    try testing.expect(t.takeStale(t.stale_ms) == null);
    // 브라우저 4 의 것만 꺼낸다.
    var n: usize = 0;
    while (t.takeForBrowser(4)) |v| : (n += 1) try testing.expectEqual(@as(BrowserId, 4), v.browser);
    try testing.expectEqual(message.max_devtools_calls_per_browser, n);
    _ = try t.begin(callOf(4, 99, "A.b", 0), 0);
}

test "탭마다 상한 — 멈춘 탭 하나가 다른 탭의 자리를 막지 못한다" {
    var t: Table = .{};
    defer t.deinit(testing.allocator);
    for (0..message.max_devtools_calls_per_browser) |i| _ = try t.begin(callOf(3, @intCast(i + 1), "A.b", 0), 0);
    try testing.expectError(error.Busy, t.begin(callOf(3, 50, "A.b", 0), 0));
    _ = try t.begin(callOf(4, 50, "A.b", 0), 0);
}

test "인자 중첩이 깊으면 보내지 않는다(CDP 가 번호 없이 오류를 내 답이 오지 않는다)" {
    var t: Table = .{};
    defer t.deinit(testing.allocator);
    const deep = "{\"a\":" ++ array_repeat.repeat("[", 65) ++ array_repeat.repeat("]", 65) ++ "}";
    const c = try t.begin(callOf(3, 1, "A.b", deep.len), 0);
    _ = t.addData(testing.allocator, .{ .browser = 3, .call = 1, .bytes = deep });
    try testing.expectError(error.InvalidParams, t.buildMessage(testing.allocator, c));
}

test "W9d②: Network.enable·Network.disable·Fetch.* 는 보내지 않는다(본문 기록의 상한을 바꾸거나 기록을 끈다) — 다른 Network 메서드는 받는다" {
    var t: Table = .{};
    defer t.deinit(std.testing.allocator);
    for ([_][]const u8{ "Network.enable", "Network.disable", "Fetch.enable", "Fetch.continueRequest" }) |m| {
        try std.testing.expectError(error.Forbidden, t.begin(.{ .browser = 1, .call = 1, .method = m, .params_size = 0 }, 0));
    }
    _ = try t.begin(.{ .browser = 1, .call = 2, .method = "Network.getCookies", .params_size = 0 }, 0);
    try std.testing.expect(!forbiddenMethod("Network.enableX"));
    // W9d③ 20 회 검증 B DEF-4: 주소 패턴의 offline 흉내(규칙 없는 막기)와 그 짝들. 남긴 것은 막기를 피하지도 흉내 내지도 않는다.
    for ([_][]const u8{ "Network.emulateNetworkConditionsByRule", "Network.continueInterceptedRequest", "Network.loadNetworkResource", "Network.setBlockedURLs", "Network.setBypassServiceWorker" }) |m| try std.testing.expect(forbiddenMethod(m));
    for ([_][]const u8{ "Network.setCacheDisabled", "Network.setExtraHTTPHeaders", "Network.replayXHR", "Network.getCookies" }) |m| try std.testing.expect(!forbiddenMethod(m));
    try std.testing.expect(forbiddenMethod("Network.overrideNetworkState")); // W9e① 흉내 한 주인(아래 W9e① 시험)
    try std.testing.expect(!forbiddenMethod("NetworkX.enable"));
    // W9d③ 2 차 검증 NEW-1: Target 은 maru 가 쓰는 읽기 하나만 — 둘째 세션·메시지 옮기기·페이지 JS 의 CDP 는 막는다.
    for ([_][]const u8{ "Target.attachToTarget", "Target.attachToBrowserTarget", "Target.sendMessageToTarget", "Target.setAutoAttach", "Target.autoAttachRelated", "Target.exposeDevToolsProtocol", "Target.createTarget", "Target.createBrowserContext", "Target.getTargets" }) |m| try std.testing.expect(forbiddenMethod(m));
    try std.testing.expect(!forbiddenMethod("Target.getTargetInfo"));
    try std.testing.expect(!forbiddenMethod("TargetX.attachToTarget"));
    // 3 차 검증 N-B3-f: 탭의 DevTools 를 멈추게 한 브라우저 명령.
    try std.testing.expect(forbiddenMethod("Browser.executeBrowserCommand"));
    try std.testing.expect(!forbiddenMethod("Browser.getVersion"));
}

test "W9d② 재검증 5 차 S1·6 차 F11: Target.* 는 보내지 않는다(서비스 워커 세션을 떼거나 멈추게 하고 다른 탭을 본다) — maru 가 쓰는 인자 없는 getTargetInfo 하나만 받는다" {
    for ([_][]const u8{ "Target.setAutoAttach", "Target.autoAttachRelated", "Target.attachToTarget", "Target.attachToBrowserTarget", "Target.detachFromTarget", "Target.sendMessageToTarget", "Target.setDiscoverTargets", "Target.exposeDevToolsProtocol", "Target.createTarget", "Target.closeTarget", "Target.createBrowserContext", "Target.disposeBrowserContext", "Target.setRemoteLocations", "Target.somethingNew", "Target.getTargets", "Target.activateTarget", "Target.getTargetInfoX", "Target.getBrowserContexts" }) |m| {
        try std.testing.expect(forbiddenMethod(m));
    }
    for ([_][]const u8{ "Target.getTargetInfo", "TargetX.setAutoAttach", "Page.crash" }) |m| try std.testing.expect(!forbiddenMethod(m));
    // 인자: 없음·빈 객체만(maru 의 `web_cdp_storage` 는 `{}`).
    for ([_][]const u8{ "", "{}", " { } ", "{\n}" }) |p| try std.testing.expect(targetParamsAllowed("Target.getTargetInfo", p));
    for ([_][]const u8{ "{\"targetId\":\"A\"}", "{\"targetId\":\"\"}", "{\"x\":1}", "[]", "null" }) |p| try std.testing.expect(!targetParamsAllowed("Target.getTargetInfo", p));
    try std.testing.expect(targetParamsAllowed("Page.navigate", "{\"url\":\"x\"}"));
    // 실제 길: targetId 를 준 호출은 보내지 않고(`InvalidParams` — invalid_request), 큰 인자는 자리도 잡지 않는다, 빈 객체는 보낸다.
    var t: Table = .{};
    defer t.deinit(std.testing.allocator);
    const leak = "{\"targetId\":\"ABCDEF\"}";
    const c = try t.begin(.{ .browser = 1, .call = 1, .method = "Target.getTargetInfo", .params_size = leak.len }, 0);
    _ = t.addData(std.testing.allocator, .{ .browser = 1, .call = 1, .bytes = leak });
    try std.testing.expectError(error.InvalidParams, t.buildMessage(std.testing.allocator, c));
    try std.testing.expectError(error.Forbidden, t.begin(.{ .browser = 1, .call = 2, .method = "Target.getTargetInfo", .params_size = 4096 }, 0));
    const ok = try t.begin(.{ .browser = 1, .call = 3, .method = "Target.getTargetInfo", .params_size = 2 }, 0);
    _ = t.addData(std.testing.allocator, .{ .browser = 1, .call = 3, .bytes = "{}" });
    const json = try t.buildMessage(std.testing.allocator, ok);
    defer std.testing.allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"method\":\"Target.getTargetInfo\",\"params\":{}") != null);
}

test "W9e①: 흉내의 한 주인 — maru 를 거친 Emulation.*·Network.setUserAgentOverride·네트워크 조건·Browser.*Permission* 은 보내지 않는다, 비슷한 이름은 받는다" {
    var t: Table = .{};
    defer t.deinit(std.testing.allocator);
    for ([_][]const u8{ "Emulation.setDeviceMetricsOverride", "Emulation.setUserAgentOverride", "Emulation.setGeolocationOverride", "Emulation.clearDeviceMetricsOverride", "Emulation.setEmitTouchEventsForMouse", "Network.setUserAgentOverride", "Network.emulateNetworkConditionsByRule", "Network.overrideNetworkState", "Browser.grantPermissions", "Browser.setPermission", "Browser.resetPermissions" }) |m| {
        try std.testing.expectError(error.Forbidden, t.begin(.{ .browser = 1, .call = 1, .method = m, .params_size = 0 }, 0));
    }
    for ([_][]const u8{ "Browser.getVersion", "Page.captureScreenshot", "EmulationX.setTimezoneOverride", "Network.getCookies", "Browser.grantPermissionsX" }) |m| try std.testing.expect(!forbiddenMethod(m));
}

test "W9e②: 성능 trace·힙·프로필·지표는 maru 를 거친 호출이 부를 수 없다 — Tracing·IO·HeapProfiler·Profiler·Performance·Memory·SystemInfo, 비슷한 이름은 된다" {
    for ([_][]const u8{ "Tracing.start", "Tracing.end", "IO.read", "IO.close", "HeapProfiler.takeHeapSnapshot", "Profiler.start", "Performance.getMetrics", "Memory.getDOMCounters", "SystemInfo.getProcessInfo" }) |m| try std.testing.expect(forbiddenMethod(m));
    for ([_][]const u8{ "TracingX.start", "IOX.read", "Page.getLayoutMetrics", "DOM.getDocument" }) |m| try std.testing.expect(!forbiddenMethod(m));
}
