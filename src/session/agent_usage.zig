//! 대화 파일(jsonl)에서 쓴 토큰을 센다(순수). 모델을 부르지 않고 파일에 남은 것만 읽는다. 덩이로 나눠 먹이며, 끊긴 줄은 다음 덩이와 잇는다.
const std = @import("std");
const testing = std.testing;
const Provider = @import("../agent_role.zig").Provider;

pub const Tally = struct {
    /// 새로 읽은 것(캐시에 적은 것까지).
    fresh: u64 = 0,
    /// 저장해 둔 것을 다시 읽은 것 — 요금이 훨씬 싸다.
    cached: u64 = 0,
    output: u64 = 0,

    pub fn total(self: Tally) u64 {
        return self.fresh +| self.cached +| self.output;
    }
    pub fn plus(self: Tally, other: Tally) Tally {
        return .{ .fresh = self.fresh +| other.fresh, .cached = self.cached +| other.cached, .output = self.output +| other.output };
    }
};

/// 파일 하나를 이어서 센다.
pub const Counter = struct {
    provider: Provider,
    tally: Tally = .{},
    /// 다음에 읽을 자리.
    offset: u64 = 0,
    /// 이미 센 답들(Claude 는 답 하나를 조각마다 한 줄씩 적는다 — 사용량은 같다).
    seen: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// 한 덩이에 끝나지 않는 긴 줄을 지나는 중이다. 큰 도구 출력이고 사용량은 없다.
    skipping: bool = false,

    pub fn deinit(self: *Counter, a: std.mem.Allocator) void {
        self.seen.deinit(a);
    }
    /// `chunk` 는 `offset` 부터의 글이다. 끝이 끊긴 줄은 먹지 않는다 — 다음에 그 줄의 처음부터 다시 준다. `last` 면 더 큰 덩이를 줄 수 없다.
    pub fn feed(self: *Counter, a: std.mem.Allocator, chunk: []const u8, full: bool) !void {
        const end = if (std.mem.lastIndexOfScalar(u8, chunk, '\n')) |at| at + 1 else {
            // 덩이가 가득 찼는데 줄이 안 끝났으면 그 줄은 건너뛴다. 덜 찼으면 아직 쓰는 중인 줄이다.
            if (full) {
                self.offset += chunk.len;
                self.skipping = true;
            }
            return;
        };
        var lines = std.mem.splitScalar(u8, chunk[0 .. end - 1], '\n');
        while (lines.next()) |line| {
            if (self.skipping) self.skipping = false else try self.count(a, line);
        }
        self.offset += end;
    }
    fn count(self: *Counter, a: std.mem.Allocator, line: []const u8) !void {
        switch (self.provider) {
            .claude => {
                // 글 속의 따옴표는 `\"` 로 적히므로, 이 모양은 줄의 뼈대에서만 나온다.
                if (std.mem.indexOf(u8, line, "\"type\":\"assistant\"") == null) return;
                const at = std.mem.indexOf(u8, line, "\"usage\":{") orelse return;
                const usage = line[at..];
                if (between(line, "\"id\":\"msg_", "\"")) |id| if ((try self.seen.getOrPut(a, std.hash.Wyhash.hash(0, id))).found_existing) return;
                self.tally = self.tally.plus(.{
                    .fresh = number(usage, "\"input_tokens\":") +| number(usage, "\"cache_creation_input_tokens\":"),
                    .cached = number(usage, "\"cache_read_input_tokens\":"),
                    .output = number(usage, "\"output_tokens\":"),
                });
            },
            .codex => {
                // 처음부터의 합을 적는다 — 마지막 것이 전부다.
                const usage = between(line, "\"total_token_usage\":{", "}") orelse return;
                const cached = number(usage, "\"cached_input_tokens\":");
                self.tally = .{ .fresh = number(usage, "\"input_tokens\":") -| cached, .cached = cached, .output = number(usage, "\"output_tokens\":") };
            },
        }
    }
};
fn between(text: []const u8, open: []const u8, close: []const u8) ?[]const u8 {
    const from = (std.mem.indexOf(u8, text, open) orelse return null) + open.len;
    return text[from .. std.mem.indexOfPos(u8, text, from, close) orelse return null];
}
fn number(text: []const u8, name: []const u8) u64 {
    const from = (std.mem.indexOf(u8, text, name) orelse return 0) + name.len;
    var end = from;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    return std.fmt.parseInt(u64, text[from..end], 10) catch 0;
}

test "agent usage: 답 하나는 한 번만 세고, 끊긴 줄은 잇고, 글 속의 같은 모양은 세지 않는다" {
    const a = testing.allocator;
    const line = "{\"type\":\"assistant\",\"message\":{\"id\":\"msg_1\",\"usage\":{\"input_tokens\":2,\"cache_creation_input_tokens\":100,\"cache_read_input_tokens\":1000,\"output_tokens\":30,\"iterations\":[{\"input_tokens\":9}]}}}\n";
    const other = "{\"type\":\"assistant\",\"message\":{\"id\":\"msg_2\",\"usage\":{\"input_tokens\":1,\"cache_read_input_tokens\":5,\"output_tokens\":4}}}\n";
    const text = line ++ line ++ "{\"type\":\"user\",\"message\":{\"content\":\"\\\"type\\\":\\\"assistant\\\" \\\"usage\\\":{\\\"input_tokens\\\":777}\"}}\n" ++ other;
    for ([_]usize{ text.len, line.len + 7, 260 }) |size| {
        var c: Counter = .{ .provider = .claude };
        defer c.deinit(a);
        while (c.offset < text.len) {
            const rest = text[@intCast(c.offset)..];
            const before = c.offset;
            try c.feed(a, rest[0..@min(size, rest.len)], rest.len >= size);
            if (c.offset == before) break;
        }
        try testing.expectEqualDeep(Tally{ .fresh = 103, .cached = 1005, .output = 34 }, c.tally);
    }
    // 한 덩이보다 긴 줄은 건너뛰고 그 뒤를 센다. 아직 쓰는 중인 줄은 기다린다.
    var c: Counter = .{ .provider = .claude };
    defer c.deinit(a);
    const long: [300]u8 = @splat('x');
    try c.feed(a, &long, true);
    try c.feed(a, "xx\n" ++ other[0..40], false);
    try testing.expect(c.tally.total() == 0 and c.offset == 303);
    try c.feed(a, other, false);
    try testing.expectEqual(@as(u64, 10), c.tally.total());
}
test "agent usage: Codex 는 마지막 합이 전부다" {
    const a = testing.allocator;
    var c: Counter = .{ .provider = .codex };
    defer c.deinit(a);
    try c.feed(a, "{\"total_token_usage\":{\"input_tokens\":10,\"cached_input_tokens\":4,\"output_tokens\":1}}\n{\"total_token_usage\":{\"input_tokens\":33238,\"cached_input_tokens\":25612,\"cache_write_input_tokens\":0,\"output_tokens\":473,\"total_tokens\":33711}}\n", false);
    try testing.expectEqualDeep(Tally{ .fresh = 7626, .cached = 25612, .output = 473 }, c.tally);
    try testing.expectEqual(@as(u64, 33711), c.tally.total());
}
