//! DevTools 화면 하나와 대상 탭의 CDP 세션을 잇는 표(CEF 를 모르는 부분 — `pure_tests`, 보내기는 `devtools_ui.zig`).
//!
//! 화면은 대상 탭의 root 연결을 maru 의 다른 기능(에이전트의 CDP·네트워크 기록·흉내)과 나눠 쓰지 않는다. 화면마다 `Target.attachToTarget{flatten}` 으로 만든
//! **자식 세션**을 하나 갖고, 화면의 메시지에 그 `sessionId` 를 붙여 보내고 그 세션의 메시지에서 떼어 돌려준다. 그래서 화면이 켠 도메인·중단점·흉내는 그
//! 세션의 것이고, 세션을 떼면 Chromium 이 모두 되돌린다(실측 — 멈춘 페이지가 이어 돌고 바꾼 user agent 가 돌아온다).
//!
//! 화면은 그 세션 안에서 iframe·worker 에 또 붙는다 — 그 세션들(`children`)도 화면의 것이다. 처음 보는 세션은 우리 세션이 `Target.attachedToTarget` 으로
//! 알린 것만 받는다(같은 root 연결로 maru 의 다른 세션 — iframe 업로드·서비스 워커 기록 — 의 메시지도 온다).

const std = @import("std");
const raw = @import("net_body_sw.zig"); // 원시 메시지 가르기(끝의 sessionId·머리의 id·사건 이름)
const frames = @import("devtools_frames.zig");

pub const sid_len = 32;
pub const Sid = [sid_len]u8;

/// 이 표의 root 호출 번호 대역(다른 사용처: trace 1<<25, frame 세션 1<<24, 흉내 1<<26, 기록 1<<28, 호출 표 1<<29, 막기 1<<27).
pub const id_base: i64 = 1 << 23;
pub const id_end: i64 = id_base + (1 << 20);
/// 화면의 세션 안에서 maru 가 보내는 것(요소 고르기)의 번호 — 화면의 번호(1 부터 오른다)와 겹치지 않는다. 답은 화면에 넘기지 않는다.
pub const own_id: i64 = 1 << 30;

/// `want_*` 는 아직 보내지 않았다(관찰자 콜백 안에서는 보내지 못한다 — 보내면 CEF 의 재진입 검사에 걸린다).
pub const State = enum { idle, want_info, info, want_attach, attach, ready, failed };

pub const Link = struct {
    state: State = .idle,
    /// 기다리는 root 호출의 번호.
    req: i64 = 0,
    target: Sid = undefined,
    sid: Sid = undefined,
    children: std.AutoHashMapUnmanaged(Sid, void) = .empty,

    pub fn deinit(self: *Link, gpa: std.mem.Allocator) void {
        self.children.deinit(gpa);
        self.* = .{};
    }

    /// 새 문서의 화면 — 처음부터. 떼어야 할 옛 세션이 있으면 돌려준다.
    pub fn restart(self: *Link) ?Sid {
        const old: ?Sid = if (self.state == .ready) self.sid else null;
        self.children.clearRetainingCapacity();
        self.state = .want_info;
        self.req = 0;
        return old;
    }

    pub fn owns(self: *const Link, sid: []const u8) bool {
        if (self.state != .ready or sid.len != sid_len) return false;
        return std.mem.eql(u8, sid, &self.sid) or self.children.contains(sid[0..sid_len].*);
    }

    /// root 의 답 — 우리 것이면 다음 단계로 가고 true.
    pub fn answered(self: *Link, m: []const u8) bool {
        const id = raw.resultId(m) orelse return false;
        if (id != self.req or self.req == 0) return false;
        self.req = 0;
        const ok = raw.resultOk(m);
        switch (self.state) {
            .info => {
                const id_text = (if (ok) fieldOf(m, "\"targetId\":\"") else null) orelse return self.fail();
                self.target = id_text;
                self.state = .want_attach;
            },
            .attach => {
                const sid = (if (ok) fieldOf(m, "\"sessionId\":\"") else null) orelse return self.fail();
                self.sid = sid;
                self.state = .ready;
            },
            else => {},
        }
        return true;
    }

    fn fail(self: *Link) bool {
        self.state = .failed;
        return true;
    }

    pub const Taken = union(enum) {
        /// 우리 세션의 것이 아니다.
        not_ours,
        /// 우리 것이지만 화면에 넘기지 않는다.
        swallow,
        /// 우리 세션 자신의 것 — `cut` 앞까지가 메시지이고 `}` 를 붙이면 된다.
        root: usize,
        /// 화면의 자식 세션의 것 — 그대로 넘긴다.
        child,
    };

    /// 세션 메시지(끝에 sessionId)를 가른다. iframe·worker 의 붙음·떨어짐을 여기서 센다.
    pub fn take(self: *Link, gpa: std.mem.Allocator, m: []const u8) Taken {
        const sid = raw.sessionTail(m) orelse return .not_ours;
        if (!self.owns(sid)) return .not_ours;
        if (raw.eventMethod(m)) |method| {
            const attached = std.mem.eql(u8, method, "Target.attachedToTarget");
            if (attached or std.mem.eql(u8, method, "Target.detachedFromTarget")) if (frames.sessionIdOf(m)) |child| if (child.len == sid_len) {
                if (attached) self.children.put(gpa, child[0..sid_len].*, {}) catch {} else _ = self.children.remove(child[0..sid_len].*);
            };
        }
        if (!std.mem.eql(u8, sid, &self.sid)) return .child;
        if (raw.resultId(m)) |id| if (id == own_id) return .swallow;
        return .{ .root = m.len - (",\"sessionId\":\"".len + sid_len + 2) };
    }
};

fn fieldOf(m: []const u8, key: []const u8) ?Sid {
    const at = std.mem.indexOf(u8, m, key) orelse return null;
    const rest = m[at + key.len ..];
    if (rest.len <= sid_len or rest[sid_len] != '"') return null;
    for (rest[0..sid_len]) |b| if (!std.ascii.isHex(b)) return null;
    return rest[0..sid_len].*;
}

/// 화면이 보낸 메시지에 붙일 꼬리 — 이미 자식 세션의 것이면(끝에 sessionId) null(그대로 보낸다).
pub fn needsSession(text: []const u8) bool {
    return raw.sessionTail(text) == null;
}

/// 화면이 알린 자리(`1,x,y,w,h`). 모양이 다르거나 음수 크기면 null.
pub const Dock = struct { docked: bool, x: i32, y: i32, w: u32, h: u32 };

pub fn parseDock(text: []const u8) ?Dock {
    var it = std.mem.splitScalar(u8, text, ',');
    const docked = it.next() orelse return null;
    if (docked.len != 1 or (docked[0] != '0' and docked[0] != '1')) return null;
    var v: [4]i32 = undefined;
    for (&v) |*n| {
        n.* = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
        if (n.* < -max_extent or n.* > max_extent) return null;
    }
    if (it.next() != null or v[2] < 0 or v[3] < 0) return null;
    return .{ .docked = docked[0] == '1', .x = v[0], .y = v[1], .w = @intCast(v[2]), .h = @intCast(v[3]) };
}

const max_extent = 16384;

/// view 자리의 요소를 Elements 에서 고르는 식 — 같은 출처의 iframe 과 그림자 DOM 안까지 내려간다. `inspect` 는 콘솔의 명령이다(`includeCommandLineAPI`).
pub fn inspectMessage(buf: []u8, x: i32, y: i32, sid: Sid) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{{\"id\":{d},\"method\":\"Runtime.evaluate\",\"params\":{{\"includeCommandLineAPI\":true,\"expression\":\"" ++
        "(function(){{var x={d},y={d},r=document,e=null,n;for(;;){{n=r.elementFromPoint(x,y);if(!n||n===e)break;e=n;if(e.shadowRoot){{r=e.shadowRoot;continue}}" ++
        "var d=null;try{{d=e.contentDocument}}catch(_){{}}if(!d)break;var b=e.getBoundingClientRect();x-=b.left+e.clientLeft;y-=b.top+e.clientTop;r=d}}" ++
        "inspect(e||document.documentElement)}})()\"}},\"sessionId\":\"{s}\"}}", .{ own_id, x, y, sid }) catch null;
}

const a_sid = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
const b_sid = "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB";
const c_sid = "CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC";

fn testReady(link: *Link) !void {
    _ = link.restart();
    link.state = .info;
    link.req = id_base;
    try std.testing.expect(link.answered("{\"id\":8388608,\"result\":{\"targetInfo\":{\"targetId\":\"" ++ c_sid ++ "\",\"type\":\"page\"}}}"));
    try std.testing.expectEqual(State.want_attach, link.state);
    try std.testing.expectEqualStrings(c_sid, &link.target);
    link.state = .attach;
    link.req = id_base + 1;
    try std.testing.expect(!link.answered("{\"id\":7,\"result\":{\"sessionId\":\"" ++ b_sid ++ "\"}}")); // 남의 답
    try std.testing.expect(link.answered("{\"id\":8388609,\"result\":{\"sessionId\":\"" ++ a_sid ++ "\"}}"));
    try std.testing.expectEqual(State.ready, link.state);
}

test "a link walks info, attach, ready, and a refused step stops it without a session" {
    const gpa = std.testing.allocator;
    var link: Link = .{};
    defer link.deinit(gpa);
    try testReady(&link);
    try std.testing.expect(link.owns(a_sid) and !link.owns(b_sid) and !link.owns("AB"));
    // 다시 시작하면 뗄 옛 세션을 돌려주고 그 세션의 것이 더는 우리 것이 아니다.
    try std.testing.expectEqualStrings(a_sid, &link.restart().?);
    try std.testing.expect(!link.owns(a_sid) and link.restart() == null);
    link.state = .attach;
    link.req = id_base + 2;
    try std.testing.expect(link.answered("{\"id\":8388610,\"error\":{\"code\":-32602,\"message\":\"No target\"}}"));
    try std.testing.expectEqual(State.failed, link.state);
}

test "only the front end's own sessions pass: its child frames and workers join and leave, other maru sessions stay out" {
    const gpa = std.testing.allocator;
    var link: Link = .{};
    defer link.deinit(gpa);
    try testReady(&link);
    const event = "{\"method\":\"Console.x\",\"params\":{}";
    const own = event ++ ",\"sessionId\":\"" ++ a_sid ++ "\"}";
    try std.testing.expectEqualStrings(event, own[0..link.take(gpa, own).root]);
    const child = event ++ ",\"sessionId\":\"" ++ b_sid ++ "\"}";
    try std.testing.expect(link.take(gpa, child) == .not_ours);
    // 남의 세션이 알린 붙음은 세지 않는다 — 우리 세션이 알린 것만.
    const joined = "{\"method\":\"Target.attachedToTarget\",\"params\":{\"sessionId\":\"" ++ b_sid ++ "\",\"targetInfo\":{}},\"sessionId\":\"";
    try std.testing.expect(link.take(gpa, joined ++ c_sid ++ "\"}") == .not_ours);
    try std.testing.expect(link.take(gpa, child) == .not_ours);
    try std.testing.expect(link.take(gpa, joined ++ a_sid ++ "\"}") == .root);
    try std.testing.expect(link.take(gpa, child) == .child);
    try std.testing.expect(link.take(gpa, "{\"method\":\"Target.detachedFromTarget\",\"params\":{\"sessionId\":\"" ++ b_sid ++ "\"},\"sessionId\":\"" ++ a_sid ++ "\"}") == .root);
    try std.testing.expect(link.take(gpa, child) == .not_ours);
    // 요소 고르기의 답은 화면에 넘기지 않는다. root 의 메시지(sessionId 없음)는 우리 것이 아니다.
    try std.testing.expect(link.take(gpa, "{\"id\":1073741824,\"result\":{},\"sessionId\":\"" ++ a_sid ++ "\"}") == .swallow);
    try std.testing.expect(link.take(gpa, event ++ "}") == .not_ours);
}

test "front-end text: a child's message keeps its session, a page string that looks like one does not count, dock text is checked" {
    try std.testing.expect(needsSession("{\"id\":1,\"method\":\"DOM.enable\"}"));
    try std.testing.expect(needsSession("{\"id\":1,\"method\":\"Runtime.evaluate\",\"params\":{\"expression\":\"x\",\"sessionId\":\"AB\"}}"));
    try std.testing.expect(!needsSession("{\"id\":1,\"method\":\"DOM.enable\",\"sessionId\":\"" ++ b_sid ++ "\"}"));
    try std.testing.expectEqual(Dock{ .docked = true, .x = 555, .y = 0, .w = 545, .h = 700 }, parseDock("1,555,0,545,700").?);
    try std.testing.expect(!parseDock("0,0,0,0,0").?.docked);
    for ([_][]const u8{ "", "1", "2,0,0,1,1", "1,0,0,1", "1,0,0,1,1,1", "1,0,0,-1,1", "1,0,0,1,99999", "1,NaN,0,1,1" }) |bad| try std.testing.expect(parseDock(bad) == null);
    var buf: [1024]u8 = undefined;
    const text = inspectMessage(&buf, 12, -3, a_sid.*).?;
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, text, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(own_id, parsed.value.object.get("id").?.integer);
    try std.testing.expect(std.mem.indexOf(u8, parsed.value.object.get("params").?.object.get("expression").?.string, "x=12,y=-3") != null);
}
