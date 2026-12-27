//! Slack 화면 따라가기 — 에이전트가 MCP 로 읽은 Slack 채널·스레드를 maru 의 Slack 탭이 함께 보인다(순수 판단).
//! 탭을 열고 옮기는 일은 `platform/macos/app_session/slack_follow.zig` 가 한다. 계약: docs/slack-follow.md.
//!
//! **훅 payload 는 신뢰하지 않는다.** 거기서 가져오는 것은 채널 번호와 메시지 시각뿐이고, 글자 집합이 맞을 때만 쓴다. 주소의 호스트는
//! 여기 상수 하나라, 무엇이 오든 `app.slack.com` 밖으로는 가지 않는다.

const std = @import("std");

/// 새 Slack 탭의 첫 주소. 로그인했으면 Slack 이 스스로 `…/client/<워크스페이스>/…` 로 옮기고, 안 했으면 로그인 뒤 여기로 돌아온다.
pub const home = "https://app.slack.com/client";

/// 앞 이동에서 이만큼 지나야 다시 옮긴다. 에이전트는 스레드 여럿을 한꺼번에 읽는데, 그때마다 옮기면 어느 것도 다 뜨지 못한다.
pub const settle_ms: i64 = 1500;

pub const max_url = home.len + 4 * max_id + 32;
const max_id = 24;

/// 보일 자리 — 채널 하나, 또는 그 채널의 스레드 하나.
pub const Target = struct {
    channel_buf: [max_id]u8 = undefined,
    channel_len: u8 = 0,
    thread_buf: [max_id]u8 = undefined,
    thread_len: u8 = 0,

    /// 그 도구 호출이 Slack 의 채널이나 스레드를 읽는 것이면 그 자리. 이름은 Slack MCP 의 것이다 — 서버 이름은 붙이는 쪽마다 다르다
    /// (`mcp__plugin_slack_slack__slack_read_thread` · `mcp__codex_apps__slack__slack_read_thread`, 실측 2026-12-27).
    pub fn fromTool(tool_name: []const u8, channel_id: []const u8, message_ts: []const u8) ?Target {
        if (!std.mem.startsWith(u8, tool_name, "mcp__")) return null;
        const in_thread = std.mem.endsWith(u8, tool_name, "__slack_read_thread");
        if (!in_thread and !std.mem.endsWith(u8, tool_name, "__slack_read_channel")) return null;
        // 사람 번호(`U…` — 도구는 DM 을 이것으로도 받는다)로는 대화의 주소를 만들 수 없다.
        if (!isId(channel_id, "CGD")) return null;
        var out: Target = .{};
        @memcpy(out.channel_buf[0..channel_id.len], channel_id);
        out.channel_len = @intCast(channel_id.len);
        if (in_thread and isTimestamp(message_ts)) {
            @memcpy(out.thread_buf[0..message_ts.len], message_ts);
            out.thread_len = @intCast(message_ts.len);
        }
        return out;
    }

    pub fn channel(self: *const Target) []const u8 {
        return self.channel_buf[0..self.channel_len];
    }

    pub fn thread(self: *const Target) []const u8 {
        return self.thread_buf[0..self.thread_len];
    }

    pub fn eql(self: *const Target, other: *const Target) bool {
        return std.mem.eql(u8, self.channel(), other.channel()) and std.mem.eql(u8, self.thread(), other.thread());
    }
};

/// 브라우저 탭 하나가 드는 것. 메모리에만 있다 — 되살린 탭은 주소로 알아본다.
pub const Follow = struct {
    /// maru 가 이 일로 연 탭인가.
    mine: bool = false,
    /// 로그인을 지나 Slack 화면에 닿은 적이 있는가.
    reached: bool = false,
    pending: ?Target = null,
    shown: ?Target = null,
    moved_ms: ?i64 = null,

    /// 이 탭이 그 워크스페이스의 Slack 탭인가 — Slack 화면이 떠 있으면 누가 열었든 그렇다. maru 가 연 탭은 로그인하는 동안 다른 주소(회사
    /// 로그인·Google)를 지나므로 Slack 에 처음 닿을 때까지 붙든다. 닿은 뒤에 사람이 다른 곳으로 옮겼으면 놓는다.
    pub fn holds(self: *const Follow, address: []const u8) bool {
        if (teamOf(address) != null) return true;
        return self.mine and (!self.reached or onSlack(address));
    }

    /// 지금 옮길 주소(없으면 null). `in_use` — 사람이 그 페이지에 키를 치고 있다: 읽던 화면도 쓰던 글도 빼앗지 않고, 사람이 떠나면 마지막에 읽은
    /// 자리로 간다. 막 로그인한 탭은 예외다(그 자리를 보려고 로그인했다).
    pub fn step(self: *Follow, address: []const u8, now_ms: i64, in_use: bool, buf: *[max_url]u8) ?[]const u8 {
        const team = teamOf(address) orelse return null;
        const arrived = self.mine and !self.reached;
        self.reached = true;
        const target = self.pending orelse return null;
        if (self.at(&target, address)) {
            self.shown = target;
            self.pending = null;
            return null;
        }
        if (in_use and !arrived) return null;
        if (self.moved_ms) |last| if (now_ms -| last < settle_ms) return null;
        const url = (if (target.thread_len == 0)
            std.fmt.bufPrint(buf, home ++ "/{s}/{s}", .{ team, target.channel() })
        else
            std.fmt.bufPrint(buf, home ++ "/{s}/{s}/thread/{s}-{s}", .{ team, target.channel(), target.channel(), target.thread() })) catch return null;
        self.shown = target;
        self.pending = null;
        self.moved_ms = now_ms;
        return url;
    }

    /// 이미 그 자리인가. 에이전트는 긴 채널을 여러 번에 나눠 읽는다 — 그때마다 페이지를 다시 불러오지 않는다.
    fn at(self: *const Follow, target: *const Target, address: []const u8) bool {
        if (!std.mem.eql(u8, segment(address, 1), target.channel())) return false;
        if (self.shown) |*shown| return shown.eql(target);
        return target.thread_len == 0;
    }
};

/// Slack 화면의 워크스페이스 번호(`https://app.slack.com/client/<여기>/…`). 그 화면이 아니면 null. 묶음 조직은 `E…` 다.
pub fn teamOf(address: []const u8) ?[]const u8 {
    const team = segment(address, 0);
    return if (isId(team, "TE")) team else null;
}

/// `home` 뒤의 `index` 번째 칸(없으면 빈 글).
fn segment(address: []const u8, index: usize) []const u8 {
    if (!std.mem.startsWith(u8, address, home ++ "/")) return "";
    const rest = address[home.len + 1 ..];
    const path = rest[0 .. std.mem.indexOfAny(u8, rest, "?#") orelse rest.len];
    var it = std.mem.splitScalar(u8, path, '/');
    for (0..index) |_| _ = it.next() orelse return "";
    return it.next() orelse "";
}

fn onSlack(address: []const u8) bool {
    const scheme = "https://";
    if (address.len == 0) return true; // 아직 아무 데도 가지 않았다
    if (!std.mem.startsWith(u8, address, scheme)) return false;
    const rest = address[scheme.len..];
    const host = rest[0 .. std.mem.indexOfAny(u8, rest, "/?#:") orelse rest.len];
    return std.mem.eql(u8, host, "slack.com") or std.mem.endsWith(u8, host, ".slack.com");
}

fn isId(text: []const u8, first: []const u8) bool {
    if (text.len < 2 or text.len > max_id or std.mem.indexOfScalar(u8, first, text[0]) == null) return false;
    for (text) |c| if (!std.ascii.isUpper(c) and !std.ascii.isDigit(c)) return false;
    return true;
}

fn isTimestamp(text: []const u8) bool {
    const dot = std.mem.indexOfScalar(u8, text, '.') orelse return false;
    if (dot == 0 or dot + 1 == text.len or text.len > max_id) return false;
    for (text, 0..) |c, i| if (i != dot and !std.ascii.isDigit(c)) return false;
    return true;
}

const testing = std.testing;
const read_channel = "mcp__plugin_slack_slack__slack_read_channel";
const read_thread = "mcp__codex_apps__slack__slack_read_thread";

test "slack follow: 채널과 스레드를 읽는 도구만, 번호와 시각이 맞을 때만 자리가 된다" {
    const thread = Target.fromTool(read_thread, "C052SP71M2B", "1797210479.141449").?;
    try testing.expectEqualStrings("C052SP71M2B", thread.channel());
    try testing.expectEqualStrings("1797210479.141449", thread.thread());
    const channel = Target.fromTool(read_channel, "D0123456789", "1797210479.141449").?;
    try testing.expectEqualStrings("", channel.thread()); // 채널 읽기의 시각은 스레드가 아니다
    try testing.expectEqualStrings("", Target.fromTool(read_thread, "C1", "p1797210479141449").?.thread()); // 시각이 아니면 채널까지만

    const bad = [_][3][]const u8{
        .{ "mcp__plugin_slack_slack__slack_send_message", "C1", "" }, // 읽기가 아니다
        .{ "mcp__plugin_slack_slack__slack_search_public", "C1", "" },
        .{ "slack_read_channel", "C1", "" }, // MCP 도구가 아니다
        .{ "Bash", "C1", "" },
        .{ read_channel, "", "" },
        .{ read_channel, "U0123456789", "" }, // 사람 번호로는 대화 주소가 없다
        .{ read_channel, "general", "" },
        .{ read_channel, "C1/../../evil", "" },
        .{ read_channel, "C1?x=1", "" },
        .{ read_channel, "C111111111111111111111111", "" },
    };
    for (bad) |row| try testing.expectEqual(@as(?Target, null), Target.fromTool(row[0], row[1], row[2]));
}

test "slack follow: 워크스페이스는 Slack 화면의 주소에서만 읽는다" {
    try testing.expectEqualStrings("T02ABC", teamOf("https://app.slack.com/client/T02ABC").?);
    try testing.expectEqualStrings("E02ABC", teamOf("https://app.slack.com/client/E02ABC/C1?cdn=1").?);
    const none = [_][]const u8{
        "",
        home,
        home ++ "/",
        home ++ "/login",
        "https://app.slack.com/workspace-signin?redir=/client/T02ABC",
        "https://app.slack.com.evil.test/client/T02ABC",
        "http://app.slack.com/client/T02ABC",
        "https://evil.test/https://app.slack.com/client/T02ABC",
    };
    for (none) |address| try testing.expectEqual(@as(?[]const u8, null), teamOf(address));
}

test "slack follow: 로그인할 때까지 기다렸다가 마지막에 읽은 자리로 한 번 간다" {
    var buf: [max_url]u8 = undefined;
    var page: Follow = .{ .mine = true, .pending = Target.fromTool(read_channel, "C1", "") };
    // 로그인하는 동안은 옮기지 않지만, 그 탭은 계속 Slack 탭이다(두 번째 탭을 열지 않는다).
    for ([_][]const u8{ "", home, "https://app.slack.com/workspace-signin", "https://accounts.google.com/v3/signin" }) |address| {
        try testing.expect(page.holds(address));
        try testing.expectEqual(@as(?[]const u8, null), page.step(address, 0, false, &buf));
    }
    page.pending = Target.fromTool(read_thread, "C2", "17.5"); // 그사이 다른 스레드를 읽었다
    // 막 로그인한 사람은 그 페이지에 키를 두고 있다 — 그래도 처음 한 번은 간다.
    try testing.expectEqualStrings(home ++ "/T1/C2/thread/C2-17.5", page.step(home ++ "/T1/C9", 10, true, &buf).?);
    try testing.expectEqual(@as(?[]const u8, null), page.step(home ++ "/T1/C2/thread/C2-17.5", 5000, false, &buf)); // 한 번뿐이다

    // Slack 에 닿은 뒤 사람이 그 탭을 다른 곳으로 옮겼으면 놓는다. Slack 안(다시 로그인)은 붙든다.
    try testing.expect(!page.holds("https://example.test/"));
    try testing.expect(!page.holds("https://slack.com.evil.test/"));
    try testing.expect(page.holds("https://slack.com/signin"));
    // 사람이 연 Slack 탭도 쓴다. 다른 탭은 아니다.
    const other: Follow = .{};
    try testing.expect(other.holds(home ++ "/T1/C2"));
    try testing.expect(!other.holds("https://slack.com/signin") and !other.holds(""));
}

test "slack follow: 몰아 읽으면 마지막 것만, 같은 자리는 다시 부르지 않고, 사람이 쓰는 동안은 기다린다" {
    var buf: [max_url]u8 = undefined;
    const here = home ++ "/T1/C1";
    var page: Follow = .{ .mine = true };
    page.pending = Target.fromTool(read_channel, "C1", "");
    try testing.expectEqual(@as(?[]const u8, null), page.step(here, 0, false, &buf)); // 이미 그 채널이다
    try testing.expect(page.pending == null);

    page.pending = Target.fromTool(read_thread, "C1", "1.1");
    try testing.expectEqualStrings(here ++ "/thread/C1-1.1", page.step(here, 0, false, &buf).?);
    page.pending = Target.fromTool(read_thread, "C1", "2.2");
    try testing.expectEqual(@as(?[]const u8, null), page.step(here, settle_ms - 1, false, &buf)); // 앞 것이 아직 뜨는 중
    page.pending = Target.fromTool(read_thread, "C1", "3.3");
    try testing.expectEqualStrings(here ++ "/thread/C1-3.3", page.step(here, settle_ms, false, &buf).?);

    page.pending = Target.fromTool(read_thread, "C1", "3.3"); // 같은 스레드를 이어 읽는다
    try testing.expectEqual(@as(?[]const u8, null), page.step(here ++ "/thread/C1-3.3", 9000, false, &buf));
    page.pending = Target.fromTool(read_thread, "C1", "3.3"); // 사람이 다른 채널로 갔으면 다시 간다
    try testing.expect(page.step(home ++ "/T1/C7", 9000, false, &buf) != null);

    page.pending = Target.fromTool(read_channel, "C8", "");
    try testing.expectEqual(@as(?[]const u8, null), page.step(here, 20_000, true, &buf));
    try testing.expectEqualStrings(home ++ "/T1/C8", page.step(here, 20_001, false, &buf).?); // 떠나면 간다
}
