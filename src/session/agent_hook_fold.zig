//! 상한을 넘는 훅 payload 를 줄인다 — 설치된 셸 커맨드가 하던 일의 native 판(순수, docs/agent-hooks.md §4.1).
//!
//! 셸 내장 `read` 는 파이프에서 한 바이트씩 읽고 그 뒤의 접기도 셸 글자 연산이라, 1 MB payload 하나가 바쁜 기계에서 1.5 초 예산을 다 썼다. 그러면
//! 사건이 사라지고 provider 화면에는 시간 초과가 뜬다. `agent-hooks guard` 가 먼저 이것으로 줄여 넘기면 셸은 늘 32 KiB 안만 읽는다.
//!
//! **답은 셸의 것과 같다.** 다른 것은 자원 한도뿐이다: 셸은 따옴표 2048 개·중첩 32 단에서 포기하고 `__oversized__` 로 적지만 여기서는 끝까지 읽는다.
//! 셸 쪽 접기는 그대로 둔다 — guard 없이 도는 옛 커맨드와 원격이 쓴다.

const std = @import("std");
const command = @import("agent_hook_command.zig");
const event = @import("agent_hook_event.zig");

/// 줄인 결과가 들어갈 자리. 상한 안이면 받은 것을 그대로 돌려주므로 이만큼이면 된다.
pub const max_output = command.max_payload_bytes;
const max_depth = 1024;
const max_text = event.max_tool_use_id_len;

/// 상한 안의 payload 를 돌려준다(그대로거나, `buf` 에 줄인 것).
pub fn reduce(payload: []const u8, buf: *[max_output]u8) []const u8 {
    if (payload.len <= max_output) return payload;
    return withoutHunks(payload, buf) orelse project(payload, buf) orelse
        "{\"hook_event_name\":\"" ++ event.oversized_marker ++ "\"}";
}

/// `bashEditDiff` 의 hunks 만 잘라 낸다 — 필요한 것은 바뀐 파일 목록뿐이고, hunks 가 상한을 넘기는 까닭일 때가 많다.
fn withoutHunks(payload: []const u8, buf: *[max_output]u8) ?[]const u8 {
    const opening = "\"bashEditDiff\":{\"files\":";
    const more = "\"moreFiles\":";
    const at = std.mem.indexOf(u8, payload, opening) orelse return null;
    const rest = (std.mem.indexOf(u8, payload, more) orelse return null) + more.len;
    const kept = std.fmt.bufPrint(buf, "{s}\"bashEditDiff\":{{{s}{s}", .{ payload[0..at], more, payload[rest..] }) catch return null;
    return if (std.mem.indexOf(u8, kept, "\"changedFiles\":") != null) kept else null; // 키 순서가 바뀌었다
}

const Key = enum { hook_event_name, session_id, turn_id, prompt_id, agent_id, tool_name, tool_use_id, notification_type, stop_hook_active, tool_input };

/// 최상위의 짧은 메타데이터만 남긴다. 안쪽 객체의 같은 이름은 신원이 아니므로 보지 않는다. JSON 이 아니거나 신원이 이상하면 null.
fn project(payload: []const u8, buf: *[max_output]u8) ?[]const u8 {
    var scan: Scan = .{ .s = payload };
    var meta: std.ArrayList(u8) = .initBuffer(buf[1024..]);
    var name: ?[]const u8 = null;
    var seen: std.EnumSet(Key) = .empty;
    if (scan.next() != '{') return null;
    if (scan.peek() == '}') return null;
    while (true) {
        const key = std.meta.stringToEnum(Key, scan.key() orelse return null);
        if (key) |k| {
            if (seen.contains(k)) return null; // 어느 쪽이 진짜인지 모른다
            seen.insert(k);
        }
        const value = scan.value() orelse return null;
        if (key) |k| switch (k) {
            .hook_event_name => name = short(value) orelse return null,
            .tool_input => meta.appendSliceBounded(",\"tool_input\":null") catch return null,
            .stop_hook_active => {
                if (value.kind != .boolean and value.kind != .null) return null;
                meta.printBounded(",\"{s}\":{s}", .{ @tagName(k), value.raw }) catch return null;
            },
            else => switch (value.kind) {
                .null => meta.printBounded(",\"{s}\":null", .{@tagName(k)}) catch return null,
                .string => {
                    const text = short(value) orelse return null;
                    if (k == .tool_use_id and !command.tool_use_id_class.accepts(text)) {} else meta.printBounded(",\"{s}\":\"{s}\"", .{ @tagName(k), text }) catch return null;
                },
                else => return null,
            },
        };
        switch (scan.next()) {
            ',' => {},
            '}' => break,
            else => return null,
        }
    }
    if (scan.next() != 0 or scan.i != payload.len) return null; // 뒤에 다른 것이 붙었다
    const known = for (command.claude_events) |e| {
        if (std.mem.eql(u8, e.name, name orelse return null)) break true;
    } else std.mem.eql(u8, name.?, "Interrupt");
    if (!known) return null;
    const head = std.fmt.bufPrint(buf[0..1024], "{{\"hook_event_name\":\"{s}\"", .{name.?}) catch return null;
    std.mem.copyForwards(u8, buf[head.len..], meta.items);
    const len = head.len + meta.items.len;
    if (len == buf.len) return null;
    buf[len] = '}';
    return buf[0 .. len + 1];
}

/// 짧은 문자열의 글(이스케이프된 그대로). 문자열이 아니거나 길면 null.
fn short(value: Scan.Value) ?[]const u8 {
    if (value.kind != .string or value.raw.len > max_text) return null;
    for (value.raw) |c| if (c == 0x7F) return null;
    return value.raw;
}

/// 문법만 확인하며 훑는다. 짝 없는 surrogate(`\ud83d`)나 깨진 UTF-8 은 셸처럼 넘긴다 — 잘린 출력에 실제로 온다. 그래서 `std.json` 을 쓰지 않는다.
const Scan = struct {
    s: []const u8,
    i: usize = 0,

    const Kind = enum { object, array, string, number, boolean, null };
    const Value = struct { kind: Kind, raw: []const u8 };

    /// 빈칸을 건너뛴 다음 글자(없으면 0).
    fn peek(self: *Scan) u8 {
        while (self.i < self.s.len and std.mem.indexOfScalar(u8, " \t\r", self.s[self.i]) != null) self.i += 1;
        return if (self.i < self.s.len) self.s[self.i] else 0;
    }
    fn next(self: *Scan) u8 {
        const c = self.peek();
        if (c != 0) self.i += 1;
        return c;
    }
    /// `"이름" :`
    fn key(self: *Scan) ?[]const u8 {
        if (self.peek() != '"') return null;
        const text = self.string() orelse return null;
        return if (self.next() == ':') text else null;
    }
    fn string(self: *Scan) ?[]const u8 {
        self.i += 1;
        const start = self.i;
        while (self.i < self.s.len) {
            const c = self.s[self.i];
            self.i += 1;
            if (c == '"') return self.s[start .. self.i - 1];
            if (c < 0x20) return null;
            if (c != '\\') continue;
            if (self.i == self.s.len) return null;
            const escaped = self.s[self.i];
            self.i += 1;
            if (escaped == 'u') {
                if (self.s.len - self.i < 4) return null;
                for (self.s[self.i..][0..4]) |h| if (!std.ascii.isHex(h)) return null;
                self.i += 4;
            } else if (std.mem.indexOfScalar(u8, "\"\\/bfnrt", escaped) == null) return null;
        }
        return null;
    }
    fn digits(self: *Scan) bool {
        const start = self.i;
        while (self.i < self.s.len and std.ascii.isDigit(self.s[self.i])) self.i += 1;
        return self.i > start;
    }
    fn at(self: *const Scan, c: u8) bool {
        return self.i < self.s.len and self.s[self.i] == c;
    }
    fn number(self: *Scan) bool {
        if (self.at('-')) self.i += 1;
        if (self.at('0')) self.i += 1 else if (!self.digits()) return false;
        if (self.at('.')) {
            self.i += 1;
            if (!self.digits()) return false;
        }
        if (self.at('e') or self.at('E')) {
            self.i += 1;
            if (self.at('+') or self.at('-')) self.i += 1;
            if (!self.digits()) return false;
        }
        return true;
    }
    fn literal(self: *Scan, word: []const u8) bool {
        if (!std.mem.startsWith(u8, self.s[self.i..], word)) return false;
        self.i += word.len;
        return true;
    }
    /// 값 하나를 통째로 지난다. 되부르지 않는다 — 깊은 중첩이 스택을 쓰지 않게.
    fn value(self: *Scan) ?Value {
        var objects: std.StaticBitSet(max_depth) = .empty; // 단마다 객체인가(아니면 배열)
        var depth: usize = 0;
        const first = self.peek();
        const start = self.i;
        while (true) {
            var closed = true; // 이 값이 끝났나
            switch (self.peek()) {
                '{', '[' => |c| {
                    if (depth == max_depth) return null;
                    self.i += 1;
                    objects.setValue(depth, c == '{');
                    depth += 1;
                    if (self.peek() != if (c == '{') @as(u8, '}') else ']') {
                        if (c == '{' and self.key() == null) return null;
                        closed = false;
                    }
                },
                '"' => _ = self.string() orelse return null,
                't' => if (!self.literal("true")) return null,
                'f' => if (!self.literal("false")) return null,
                'n' => if (!self.literal("null")) return null,
                else => if (!self.number()) return null,
            }
            if (!closed) continue;
            while (depth > 0) {
                const object = objects.isSet(depth - 1);
                switch (self.next()) {
                    ',' => {
                        if (object and self.key() == null) return null;
                        break;
                    },
                    '}' => if (!object) return null,
                    ']' => if (object) return null,
                    else => return null,
                }
                depth -= 1;
            }
            if (depth > 0) continue;
            return .{ .raw = if (first == '"') self.s[start + 1 .. self.i - 1] else self.s[start..self.i], .kind = switch (first) {
                '{' => .object,
                '[' => .array,
                '"' => .string,
                't', 'f' => .boolean,
                'n' => .null,
                else => .number,
            } };
        }
    }
};

const testing = std.testing;

fn folded(a: std.mem.Allocator, comptime template: []const u8, bulk: []const u8) ![]const u8 {
    const payload = try std.mem.replaceOwned(u8, a, template, "$", bulk);
    const buf = try a.create([max_output]u8);
    return reduce(payload, buf);
}

test "hook fold: 상한 안이면 그대로, 넘으면 최상위 신원만 남긴다" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const small = "{\"hook_event_name\":\"Stop\"}";
    var buf: [max_output]u8 = undefined;
    try testing.expect(reduce(small, &buf).ptr == small.ptr);
    const bulk = try a.alloc(u8, 3 * max_output);
    @memset(bulk, 'x');
    // 안쪽의 agent_id 는 신원이 아니고, 도구에 준 것은 비운다. 빈칸과 순서는 상관없다.
    try testing.expectEqualStrings(
        "{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"s-1\",\"agent_id\":null,\"tool_name\":\"Write\",\"tool_input\":null,\"tool_use_id\":\"toolu_1\",\"stop_hook_active\":false}",
        try folded(a, "{ \"session_id\":\"s-1\",\"agent_id\":null,\"hook_event_name\" : \"PreToolUse\",\"tool_name\":\"Write\",\"tool_input\":{\"agent_id\":\"FAKE\",\"content\":\"$\"},\"n\":[-1.5e+3,{},[]],\"tool_use_id\":\"toolu_1\",\"stop_hook_active\":false}", bulk),
    );
    // 못 쓰는 도구 번호는 빼고 나머지는 남긴다.
    try testing.expectEqualStrings("{\"hook_event_name\":\"Stop\"}", try folded(a, "{\"tool_use_id\":\"a b\",\"hook_event_name\":\"Stop\",\"t\":\"$\"}", bulk));
}

test "hook fold: 따옴표와 중첩이 아무리 많아도 무슨 사건인지 잃지 않는다" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bulk: std.ArrayList(u8) = .empty;
    for (0..40_000) |_| try bulk.appendSlice(a, "say(\\\"hi\\\\n\\ud83d\\\");");
    try testing.expectEqualStrings("{\"hook_event_name\":\"PostToolUse\",\"tool_input\":null}", try folded(a, "{\"hook_event_name\":\"PostToolUse\",\"tool_input\":{\"c\":\"$\"}}", bulk.items));
    var deep: [400]u8 = undefined;
    @memset(deep[0..200], '[');
    @memset(deep[200..], ']');
    const payload = try std.fmt.allocPrint(a, "{{\"hook_event_name\":\"Stop\",\"d\":{s},\"t\":\"{s}\"}}", .{ deep, bulk.items });
    try testing.expectEqualStrings("{\"hook_event_name\":\"Stop\"}", reduce(payload, try a.create([max_output]u8)));
}

test "hook fold: 바뀐 파일 목록은 살리고, 신원이 이상하거나 JSON 이 아니면 표식만 남긴다" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bulk = try a.alloc(u8, 2 * max_output);
    @memset(bulk, 'x');
    try testing.expectEqualStrings(
        "{\"hook_event_name\":\"PostToolUse\",\"tool_response\":{\"bashEditDiff\":{\"moreFiles\":0,\"changedFiles\":[\"a.zig\"]}}}",
        try folded(a, "{\"hook_event_name\":\"PostToolUse\",\"tool_response\":{\"bashEditDiff\":{\"files\":[\"$\"],\"moreFiles\":0,\"changedFiles\":[\"a.zig\"]}}}", bulk),
    );
    const lost = "{\"hook_event_name\":\"" ++ event.oversized_marker ++ "\"}";
    inline for (.{
        "{\"hook_event_name\":\"Stop\",\"hook_event_name\":\"Stop\",\"t\":\"$\"}", // 두 번
        "{\"hook_event_name\":\"NewEvent\",\"t\":\"$\"}", // 모르는 이름
        "{\"hook_event_name\":\"Stop\",\"agent_id\":7,\"t\":\"$\"}",
        "{\"hook_event_name\":\"Stop\",\"agent_id\":\"$\"}", // 너무 긴 신원
        "{\"nested\":{\"hook_event_name\":\"Stop\"},\"t\":\"$\"}",
        "{\"hook_event_name\":\"Stop\",\"t\":\"$\"} tail",
        "{\"hook_event_name\":\"Stop\",\"t\":\"$\",}",
        "{\"hook_event_name\":\"Stop\",\"t\":\"$\\q\"}",
        "{\"hook_event_name\":\"Stop\",\"t\":[\"$\"}",
        "{\"hook_event_name\":\"Stop\",\"t\":\"$",
        "[\"$\"]",
    }) |template| try testing.expectEqualStrings(lost, try folded(a, template, bulk));
}
