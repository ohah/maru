//! sidecar 가 든 브라우저 목록(W1c) — maru 의 `BrowserId` 와 CEF browser 를 잇는다. CEF 를 모른다(핸들은 불투명
//! 포인터) — 그래서 CEF SDK 없이 기본 test 에서 시험이 돈다.

const std = @import("std");
const protocol = @import("web_sidecar_protocol");
const TitleGate = @import("title_gate.zig").TitleGate;
const ConsoleGate = @import("console_gate.zig").Gate;
const DocFrames = @import("net_gate.zig").DocFrames;

const BrowserId = protocol.message.BrowserId;
const ViewSize = protocol.message.ViewSize;

/// 한 sidecar 가 드는 브라우저 상한. 브라우저당 약 66MB(§13.1 실측)라 이 수면 이미 2GB 가 넘는다.
pub const capacity = 32;

pub const Entry = struct {
    id: BrowserId,
    /// CEF 의 browser identifier — CEF 콜백은 이것으로만 브라우저를 알려 준다.
    cef_id: c_int,
    /// CEF browser. 목록이 참조 하나를 쥐고, 닫힐 때(`on_before_close`) 푼다.
    handle: *anyopaque,
    size: ViewSize,
    closing: bool = false,
    /// 받은 그리기 콜백 수(관측점).
    paints: u64 = 0,
    /// maru 가 숨겼다(`create_browser.hidden`·`set_hidden` — W9e②: 숨은 탭의 trace 는 측정하는 동안만 focus 흉내를 켠다).
    hidden: bool = false,
    title: TitleGate = .{},
    /// 콘솔 줄 조절과 방금 떠난 출처들(W9c① — `console_gate`).
    console: ConsoleGate = .{},
    /// iframe 마다 그 문서를 연 주 문서 세대(W9d① 적대 리뷰 5 회차 B1 — 떠난 문서의 iframe 이 보낸 요청에 표시, `net_gate.DocFrames`).
    net_docs: DocFrames = .{},
    /// D9 — CPU 경로로 그렸다고 이미 알렸다(한 번만).
    gpu_unavailable_sent: bool = false,
    /// 이 브라우저의 픽셀 링 생산자(W2 — `ring_producer.Producer`). 목록은 CEF·mach 를 몰라 불투명하게 든다.
    frames: ?*anyopaque = null,
    /// 열린 팝업 위젯의 링 생산자(W6a). 팝업이 열려 처음 그릴 때 만들고 닫히면 버린다 — 다시 열면 새 링(이어지는 새 세대)으로
    /// 시작해 옛 목록이 비치지 않는다.
    popup_frames: ?*anyopaque = null,
    /// 다음 팝업 링의 세대 — 팝업 생산자를 버려도 이어 간다. 그래야 maru 가 닫히기 직전의 링과 다음 팝업의 링을 세대로 가른다
    /// (W6a① 적대 검증 — 생산자마다 1 부터면 둘이 같은 세대였다).
    popup_generation: u32 = 1,
    /// 팝업이 열려 있다(`on_popup_show(1)` ~ `(0)`·렌더러 사망). 방어로 셋에 쓴다 — 닫힌 뒤 늦게 온 팝업 그림이 생산자를 되살려
    /// 다음 팝업의 첫 세대로 옛 목록을 싣지 않게(4 차 — CEF 154 에서는 관측되지 않았다. CEF 는 열림 → 사각형 → 그림 순으로
    /// 부른다, 착수 전 실측), 닫힘 알림을 열린 팝업에만 한 번(6 차), 열림 없이 온 사각형은 알리지 않게(7 차). W6a① 적대 검증.
    popup_open: bool = false,
    /// 마지막으로 보낸 툴팁 글의 해시와 비었는지(W6b) — CEF 는 요소 안에서 움직일 때마다 같은 글을 다시 부른다(실측). 연달아
    /// 같은 글은 보내지 않는다. 빈 글도 하나의 값이다(처음은 빈 글).
    tooltip_hash: u64 = 0,
    tooltip_nonempty: bool = false,
    /// 쥔 우클릭 메뉴(W6c — `context_menu.Held`, CEF 메뉴 콜백을 든다). 목록은 CEF 를 몰라 불투명하게 든다.
    context_menu: ?*anyopaque = null,
    /// 밖에서 끌어 온 조각과 끌기 상태(W6d① — `drag.Pending`). 목록은 CEF 를 몰라 불투명하게 든다.
    drag: ?*anyopaque = null,
    /// 이 끌기에서 마지막으로 알린 받아들이는 동작(W6d① — 같은 것은 다시 안 보낸다, enter 에서 비운다).
    drag_operation: ?u32 = null,
    /// 마지막으로 알린 커서(W4 — 같은 것은 다시 안 보낸다).
    cursor: ?protocol.message.WebCursor = null,
    /// 마지막으로 알린 IME 조합 사각형(W4 — 같은 것은 다시 안 보낸다).
    ime_bounds: ?protocol.message.Rect = null,
    /// 새 탭 한 장(W6e — `new_tab`). maru 가 보낸 누름·키가 주고 새 탭 하나가 쓴다.
    new_tab_credit_ms: i64 = 0,
    /// 밖에서 끌어 온 것을 놓은 시각(ms, 0 = 없음 — W6e)과 놓은 것(링크 주소 또는 첫 파일 경로 — `drag` 가 놓는다). 페이지가 받지 않은
    /// 놓기는 Chromium 이 `on_open_urlfrom_tab`(앞 탭·제스처 1 — 실측)으로 그 주소를 연다. Chrome 처럼 지금 탭에서 이동시킨다(W6d① 사용자
    /// 결정) — 놓은 뒤 잠깐, 그 주소일 때만(`new_tab.drop_navigation_ms`·`dropMatches`).
    drop_at_ms: i64 = 0,
    drop_url: ?[]u8 = null,
    /// 바깥이 마지막으로 스크롤한 때(W6m③ — 단조 ms, 0 = 없음). iframe 의 제안 목록 원점이 낡았는가(`datalist.onScrolled`).
    datalist_scrolled_ms: i64 = 0,
    drop_is_path: bool = false,
    /// 페이지 찾기 한 판(P0-2 — maru 의 번호와 CEF identifier 의 짝, `protocol.find`). identifier 의 셈도 브라우저마다 하나다.
    find: protocol.find.Session = .{},
    /// 사람이 마지막으로 누르거나 친 때(`print.zig` — 표시 없이 온 인쇄가 어느 탭의 것인가).
    print_input_ms: u64 = 0,
    /// DevTools 화면이다(`devtools_ui`) — 인쇄·뒤로·팝업·다른 곳으로의 이동이 없다.
    devtools: bool = false,
    /// 스크린샷을 찍으려고 키운 면(`capture.zig`) — CEF 가 물으면 `size` 대신 이것으로 답한다.
    capture_size: ?ViewSize = null,
    /// 면을 키우기부터 되돌려 놓기까지 — 그동안의 프레임은 maru 에 보내지 않는다.
    capturing: bool = false,
    /// 마지막 크기 바꾸기 뒤의 마지막 그리기가 그 크기였다 — CEF 가 쥐고 있던 크기가 페이지에 닿았다는 증거(`capture.zig`).
    painted_fits: bool = false,
    /// 크기를 마지막으로 바꾼 때(단조 ms).
    resized_ms: u64 = 0,
    /// 주 문서가 마지막으로 선 때(단조 ms, 0 = 모름 — `capture.committed`).
    committed_ms: i64 = 0,

    /// 본 화면을 이 픽셀 크기로 그렸다(±1 px — CEF 의 올림).
    pub fn notePaint(self: *Entry, w: usize, h: usize) void {
        const want = self.capture_size orelse self.size;
        const ww = @as(f64, @floatFromInt(want.width)) * want.scale;
        const wh = @as(f64, @floatFromInt(want.height)) * want.scale;
        self.painted_fits = @abs(@as(f64, @floatFromInt(w)) - ww) <= 1 and @abs(@as(f64, @floatFromInt(h)) - wh) <= 1;
    }
};

pub const Error = error{ Duplicate, Full };

pub const Registry = struct {
    slots: [capacity]?Entry = @splat(null),

    pub fn add(self: *Registry, entry: Entry) Error!void {
        if (self.byId(entry.id) != null) return error.Duplicate;
        for (&self.slots) |*slot| {
            if (slot.* == null) {
                slot.* = entry;
                return;
            }
        }
        return error.Full;
    }

    pub fn byId(self: *Registry, id: BrowserId) ?*Entry {
        for (&self.slots) |*slot| {
            if (slot.*) |*entry| if (entry.id == id) return entry;
        }
        return null;
    }

    pub fn byCefId(self: *Registry, cef_id: c_int) ?*Entry {
        for (&self.slots) |*slot| {
            if (slot.*) |*entry| if (entry.cef_id == cef_id) return entry;
        }
        return null;
    }

    /// 목록에서 빼고 돌려준다 — 호출자가 쥔 참조를 푼다.
    pub fn remove(self: *Registry, cef_id: c_int) ?Entry {
        for (&self.slots) |*slot| {
            if (slot.*) |entry| if (entry.cef_id == cef_id) {
                slot.* = null;
                return entry;
            };
        }
        return null;
    }

    pub fn count(self: *const Registry) usize {
        var n: usize = 0;
        for (self.slots) |slot| {
            if (slot != null) n += 1;
        }
        return n;
    }

    pub fn full(self: *const Registry) bool {
        return self.count() == capacity;
    }
};

const test_size: ViewSize = .{ .width = 10, .height = 10, .scale = 1 };
var test_handles: [capacity + 1]u8 = undefined;

fn testEntry(id: BrowserId, cef_id: c_int) Entry {
    return .{ .id = id, .cef_id = cef_id, .handle = &test_handles[@intCast(cef_id)], .size = test_size };
}

test "add finds by maru id and by CEF id, remove hands the entry back once" {
    var registry: Registry = .{};
    try registry.add(testEntry(100, 1));
    try registry.add(testEntry(200, 2));
    try std.testing.expectEqual(@as(c_int, 2), registry.byId(200).?.cef_id);
    try std.testing.expectEqual(@as(BrowserId, 100), registry.byCefId(1).?.id);
    try std.testing.expectEqual(@as(BrowserId, 100), registry.remove(1).?.id);
    try std.testing.expect(registry.remove(1) == null);
    try std.testing.expect(registry.byId(100) == null);
    try std.testing.expectEqual(@as(usize, 1), registry.count());
}

test "duplicate maru id is refused, and capacity is a hard limit" {
    var registry: Registry = .{};
    try registry.add(testEntry(7, 1));
    try std.testing.expectError(error.Duplicate, registry.add(testEntry(7, 2)));
    var id: BrowserId = 8;
    while (registry.count() < capacity) : (id += 1) try registry.add(testEntry(id, @intCast(id - 6)));
    try std.testing.expect(registry.full());
    try std.testing.expectError(error.Full, registry.add(testEntry(999, capacity)));
    // 빈 자리가 생기면 다시 받는다.
    _ = registry.remove(1);
    try registry.add(testEntry(999, capacity));
}

test "그려진 크기: 지금 바라는 크기(스크린샷 동안은 키운 면)와 1 px 안이면 맞다" {
    var e = testEntry(1, 1);
    e.size = .{ .width = 641, .height = 401, .scale = 1.5 }; // 961.5 × 601.5 px
    e.notePaint(962, 602);
    try std.testing.expect(e.painted_fits);
    e.notePaint(961, 599);
    try std.testing.expect(!e.painted_fits);
    e.capture_size = .{ .width = 1000, .height = 401, .scale = 1.5 };
    e.notePaint(962, 602);
    try std.testing.expect(!e.painted_fits);
    e.notePaint(1500, 601);
    try std.testing.expect(e.painted_fits);
}
