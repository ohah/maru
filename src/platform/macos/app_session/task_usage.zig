//! 작업마다 쓴 토큰 — 대화 파일을 조금씩 이어 읽어 센다. 총괄 화면이 보일 때만 읽고, 한 tick 에 읽는 양을 정해 둬 화면이 멈추지 않는다. 세는 규칙은
//! `maru.session.agent_usage` 에 있다. SSH 로 연 작업은 파일이 저쪽 컴퓨터에 있어 세지 못한다.
const std = @import("std");
const builtin = @import("builtin");
const maru = @import("maru");
const root = @import("../app_session.zig");
const agent_ops = @import("agent.zig");
const task_chief = @import("task_chief.zig");
const pure = maru.session.agent_usage;
const i18n = maru.i18n;
const AppSession = root.AppSession;
const Term = root.Term;
pub const Tally = pure.Tally;

/// 창보다 오래 살고 모든 창이 함께 본다(메인 스레드에서만 만진다).
const gpa = std.heap.smp_allocator;
const One = struct { path: []u8, counter: pure.Counter };
/// 대화 하나. 하위 에이전트의 것은 곁의 폴더에 따로 적힌다.
const Talk = struct { id: []u8, provider: maru.agent_role.Provider, files: std.ArrayList(One) = .empty, due_ms: u64 = 0 };
var talks: std.ArrayList(Talk) = .empty;
var turn: usize = 0;
/// 한 tick 에 읽는 양과, 파일이 자랐는지 다시 보는 간격.
const chunk_bytes = 1024 * 1024;
const again_ms = 5000;
const max_talks = 256;

fn idOf(term: *const Term) struct { maru.agent_role.Provider, []const u8 } {
    const provider: maru.agent_role.Provider = if (task_chief.runnerOf(term) == .codex) .codex else .claude;
    const live = agent_ops.liveTalk(term, if (provider == .codex) .codex else .claude);
    return .{ provider, if (live.len > 0) live else agent_ops.endedTalk(term, provider) };
}
fn find(id: []const u8) ?*Talk {
    for (talks.items) |*talk| if (std.mem.eql(u8, talk.id, id)) return talk;
    return null;
}
/// 지금까지 센 것(아직 모르면 null).
pub fn of(term: *const Term) ?Tally {
    const id = idOf(term)[1];
    const talk = if (id.len > 0) find(id) orelse return null else return null;
    if (talk.files.items.len == 0) return null;
    var sum: Tally = .{};
    for (talk.files.items) |*one| sum = sum.plus(one.counter.tally);
    return sum;
}

/// 보이는 작업들 가운데 하나를 한 덩이 읽는다. 센 것이 달라졌으면 `.counted`, 볼 때가 된 대화가 없으면 `.idle`.
pub fn pump(self: *AppSession, terms: []const *Term) enum { counted, looked, idle } {
    const now = root.monotonicMs();
    for (terms) |term| {
        const provider, const id = idOf(term);
        if (id.len == 0 or root.termCwdIsRemote(term) or find(id) != null or talks.items.len == max_talks) continue;
        const owned = gpa.dupe(u8, id) catch return .idle;
        talks.append(gpa, .{ .id = owned, .provider = provider }) catch {
            gpa.free(owned);
            return .idle;
        };
    }
    for (0..talks.items.len) |_| {
        turn = (turn + 1) % talks.items.len;
        const talk = &talks.items[turn];
        const wanted = for (terms) |term| {
            if (std.mem.eql(u8, idOf(term)[1], talk.id)) break true;
        } else false;
        if (!wanted) continue;
        if (now < talk.due_ms) continue;
        // 읽을 것이 남은 동안은 tick 마다 한 덩이씩, 다 읽었으면 한동안 파일을 열지도 않는다 — 하위 에이전트의 파일은 수백 개일 수 있다.
        for (talk.files.items) |*one| if (step(self, one)) return .counted;
        list(self, talk) catch {};
        for (talk.files.items) |*one| if (one.counter.offset == 0 and step(self, one)) return .counted;
        talk.due_ms = now + again_ms;
        return .looked;
    }
    return .idle;
}
/// 그 대화의 파일들을 찾는다. 찾은 것은 다시 찾지 않고, 하위 에이전트의 폴더만 새로 본다.
fn list(self: *AppSession, talk: *Talk) !void {
    if (talk.files.items.len == 0) {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        try add(talk, agent_ops.transcriptPath(self, talk.provider, talk.id, &buf) orelse return);
    }
    const main = talk.files.items[0].path;
    if (talk.provider != .claude or !std.mem.endsWith(u8, main, ".jsonl")) return;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const beside = try std.fmt.bufPrint(&buf, "{s}/subagents", .{main[0 .. main.len - ".jsonl".len]});
    var dir = std.Io.Dir.cwd().openDir(self.io, beside, .{ .iterate = true }) catch return;
    defer dir.close(self.io);
    var it = dir.iterate();
    next: while (it.next(self.io) catch null) |entry| if (std.mem.endsWith(u8, entry.name, ".jsonl")) {
        for (talk.files.items) |*one| if (std.mem.eql(u8, std.fs.path.basename(one.path), entry.name)) continue :next;
        var path: [std.fs.max_path_bytes]u8 = undefined;
        try add(talk, try std.fmt.bufPrint(&path, "{s}/{s}", .{ beside, entry.name }));
    };
}
fn add(talk: *Talk, path: []const u8) !void {
    const owned = try gpa.dupe(u8, path);
    errdefer gpa.free(owned);
    try talk.files.append(gpa, .{ .path = owned, .counter = .{ .provider = talk.provider } });
}
var chunk: [chunk_bytes]u8 = undefined;
/// 한 덩이. 더 읽은 것이 있으면 true.
fn step(self: *AppSession, one: *One) bool {
    const file = std.Io.Dir.cwd().openFile(self.io, one.path, .{}) catch return false;
    defer file.close(self.io);
    const size = (file.stat(self.io) catch return false).size;
    if (size < one.counter.offset) { // 파일이 새로 시작됐다
        one.counter.deinit(gpa);
        one.counter = .{ .provider = one.counter.provider };
    }
    if (size <= one.counter.offset) return false;
    const want: usize = @intCast(@min(size - one.counter.offset, chunk.len));
    const got = file.readPositionalAll(self.io, chunk[0..want], one.counter.offset) catch return false;
    const before = one.counter.offset;
    one.counter.feed(gpa, chunk[0..got], got == chunk.len) catch return false;
    return one.counter.offset != before;
}

/// 짧게 줄인 수. 단위는 말마다 다르다(만 · 억, K · M).
pub fn text(a: std.mem.Allocator, n: u64) ![]const u8 {
    const small: u64, const big: u64 = if (i18n.lang() == .ko) .{ 10_000, 100_000_000 } else .{ 1000, 1_000_000 };
    if (n < small) return std.fmt.allocPrint(a, "{d}", .{n});
    const count = if (n < big) try std.fmt.allocPrint(a, "{d}", .{n / small}) else try std.fmt.allocPrint(a, "{d}.{d}", .{ n / big, n / (big / 10) % 10 });
    return i18n.format(try a.alloc(u8, 48), i18n.t(if (n < big) .usage_small_unit else .usage_big_unit), &.{.{ .s = count }});
}

/// 그 파일로 대화 하나를 세운 뒤(`null` 이면 세워 둔 것) 더 읽을 것이 없을 때까지 센다.
pub fn countForTest(self: *AppSession, provider: maru.agent_role.Provider, path: ?[]const u8) !Tally {
    comptime std.debug.assert(builtin.is_test);
    if (path) |file| {
        try talks.append(gpa, .{ .id = try gpa.dupe(u8, "test"), .provider = provider });
        try add(&talks.items[talks.items.len - 1], file);
    }
    const talk = find("test").?;
    try list(self, talk);
    var sum: Tally = .{};
    for (talk.files.items) |*one| {
        while (step(self, one)) {}
        sum = sum.plus(one.counter.tally);
    }
    return sum;
}
pub fn clearForTest() void {
    comptime std.debug.assert(builtin.is_test);
    for (talks.items) |*talk| {
        for (talk.files.items) |*one| {
            one.counter.deinit(gpa);
            gpa.free(one.path);
        }
        talk.files.deinit(gpa);
        gpa.free(talk.id);
    }
    talks.clearAndFree(gpa);
    turn = 0;
}
