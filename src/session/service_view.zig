//! 서비스 화면 — Slack · Notion · Jira · GitHub 를 사이드바 위 아이콘으로 여는 전용 브라우저 화면(순수 판단). 무엇을 읽은 도구 호출인가, 그것이 어느
//! 주소인가, 지금 옮겨도 되는가만 정한다. 탭을 만들고 옮기는 일은 `platform/macos/app_session/service_view.zig` 가 한다. 계약: docs/service-views.md.
//!
//! **훅 payload 는 신뢰하지 않는다.** 거기서 가져오는 것은 번호뿐이고, 글자 집합이 맞을 때만 쓴다. 주소의 호스트는 여기 상수이거나 사람이 설정에
//! 적은 것이라, 무엇이 오든 그 서비스 밖으로는 가지 않는다.

const std = @import("std");

/// 이름은 저장 파일(workspace.v1 의 `service`)과 설정 키에 남는다 — 바꾸지 않는다. 순서는 아이콘의 왼쪽에서 오른쪽이다.
pub const Service = enum(u8) {
    slack,
    notion,
    jira,
    github,

    pub const all = [_]Service{ .slack, .notion, .jira, .github };

    /// 화면에 보이는 이름(고유 명사라 번역하지 않는다).
    pub fn label(self: Service) []const u8 {
        return switch (self) {
            .slack => "Slack",
            .notion => "Notion",
            .jira => "Jira",
            .github => "GitHub",
        };
    }
};

const slack_home = "https://app.slack.com/client";
const notion_home = "https://app.notion.com";
const jira_suffix = ".atlassian.net";
const github_home = "https://github.com";

/// 앞 이동에서 이만큼 지나야 다시 옮긴다. 에이전트는 여럿을 한꺼번에 읽는데, 그때마다 옮기면 어느 것도 다 뜨지 못한다.
pub const settle_ms: i64 = 1500;

/// 가장 긴 것은 GitHub 의 `소유자/저장소/actions/runs/번호` 다(소유자 39자 · 저장소 100자).
const max_id = 176;
const max_thread = 40;
const max_site = 63 + jira_suffix.len;
pub const max_url = 256;

/// 도구 호출 하나에서 보는 것. 훅이 싣는 원문이라 어느 것도 그대로 쓰지 않는다.
pub const Call = struct {
    tool: []const u8,
    /// Slack MCP `channel_id` · `message_ts`.
    channel: []const u8 = "",
    message_ts: []const u8 = "",
    /// Notion MCP `id`(번호나 주소).
    page: []const u8 = "",
    /// Atlassian MCP `issueIdOrKey` · `cloudId`.
    issue: []const u8 = "",
    site: []const u8 = "",
    /// GitHub MCP `owner` · `repo` · `pullNumber` · `issue_number`.
    owner: []const u8 = "",
    repo: []const u8 = "",
    pull: []const u8 = "",
    issue_number: []const u8 = "",
    /// 셸 도구의 명령(JSON 글자 그대로).
    command: []const u8 = "",
};

/// 에이전트가 읽은 자리 하나 — Slack 채널이나 스레드, Notion 페이지, Jira 이슈, GitHub 의 PR · 이슈 · 실행 기록.
pub const Place = struct {
    service: Service,
    id_buf: [max_id]u8 = undefined,
    id_len: u8 = 0,
    /// Slack 스레드의 시각. 나머지는 비어 있다.
    thread_buf: [max_thread]u8 = undefined,
    thread_len: u8 = 0,

    /// 그 호출이 읽은 자리(아니면 null). MCP 서버 이름은 붙이는 쪽마다 다르다(`mcp__plugin_slack_slack__slack_read_thread` ·
    /// `mcp__codex_apps__notion__fetch` · `mcp__atlassian__getJiraIssue`, 실측 2026-12-28).
    pub fn of(call: Call, jira_site: []const u8) ?Place {
        if (!std.mem.startsWith(u8, call.tool, "mcp__")) {
            if (notionInCommand(call.command)) |page| return make(.notion, &page, "");
            if (jiraInCommand(call.command, jira_site)) |issue| return make(.jira, issue, "");
            return (githubInCommand(call.command) orelse return null).place();
        }
        const in_thread = std.mem.endsWith(u8, call.tool, "__slack_read_thread");
        if (in_thread or std.mem.endsWith(u8, call.tool, "__slack_read_channel")) {
            // 사람 번호(`U…` — 도구는 DM 을 이것으로도 받는다)로는 대화의 주소를 만들 수 없다.
            if (!isSlackId(call.channel, "CGD")) return null;
            return make(.slack, call.channel, if (in_thread and isTimestamp(call.message_ts)) call.message_ts else "");
        }
        if (std.mem.endsWith(u8, call.tool, "__notion-fetch") or std.mem.endsWith(u8, call.tool, "notion__fetch")) {
            const page = notionPage(call.page) orelse return null;
            return make(.notion, &page, "");
        }
        if (std.mem.endsWith(u8, call.tool, "__getJiraIssue")) {
            // 다른 회사의 것이면 여기 주소로 열 수 없다. 호스트가 아닌 번호(UUID)로 오면 가를 수 없어 믿는다.
            if (std.mem.indexOfScalar(u8, call.site, '.') != null) {
                const theirs = jiraSite(call.site) orelse return null;
                if (!std.ascii.eqlIgnoreCase(theirs, jira_site)) return null;
            }
            return if (isIssueKey(call.issue)) make(.jira, call.issue, "") else null;
        }
        if (std.ascii.findIgnoreCase(call.tool, "github") != null) {
            const pull = call.pull.len != 0;
            const page: GithubPage = .{ .owner = call.owner, .repo = call.repo, .kind = if (pull) .pull else .issues, .number = if (pull) call.pull else call.issue_number };
            return if (page.valid()) page.place() else null;
        }
        return null;
    }

    fn make(service: Service, id_text: []const u8, thread_text: []const u8) Place {
        var out: Place = .{ .service = service };
        @memcpy(out.id_buf[0..id_text.len], id_text);
        out.id_len = @intCast(id_text.len);
        @memcpy(out.thread_buf[0..thread_text.len], thread_text);
        out.thread_len = @intCast(thread_text.len);
        return out;
    }

    pub fn id(self: *const Place) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    pub fn thread(self: *const Place) []const u8 {
        return self.thread_buf[0..self.thread_len];
    }

    pub fn eql(self: *const Place, other: *const Place) bool {
        return self.service == other.service and std.mem.eql(u8, self.id(), other.id()) and std.mem.eql(u8, self.thread(), other.thread());
    }

    /// 그 자리의 주소. Slack 은 워크스페이스 번호가 훅에 없어 **지금 떠 있는 주소**에서 읽는다 — 로그인 전이면 아직 모른다(null).
    pub fn url(self: *const Place, address: []const u8, jira_site: []const u8, buf: *[max_url]u8) ?[]const u8 {
        return switch (self.service) {
            .slack => {
                const team = slackTeam(address) orelse return null;
                if (self.thread_len == 0) return std.fmt.bufPrint(buf, slack_home ++ "/{s}/{s}", .{ team, self.id() }) catch null;
                return std.fmt.bufPrint(buf, slack_home ++ "/{s}/{s}/thread/{s}-{s}", .{ team, self.id(), self.id(), self.thread() }) catch null;
            },
            .notion => std.fmt.bufPrint(buf, notion_home ++ "/p/{s}", .{self.id()}) catch null,
            .jira => if (jiraSite(jira_site)) |site| std.fmt.bufPrint(buf, "https://{s}/browse/{s}", .{ site, self.id() }) catch null else null,
            .github => std.fmt.bufPrint(buf, github_home ++ "/{s}", .{self.id()}) catch null,
        };
    }

    /// 주소가 이미 그 자리인가. Slack 은 스레드를 연 뒤 주소에서 그 부분을 지우므로 스레드인지는 알 수 없다(`View.at` 이 가른다).
    fn covers(self: *const Place, address: []const u8) bool {
        switch (self.service) {
            .slack => return std.mem.eql(u8, slackSegment(address, 1), self.id()),
            .notion => return if (notionPage(address)) |page| std.mem.eql(u8, &page, self.id()) else false,
            .jira => {
                const at = std.mem.indexOf(u8, address, "/browse/") orelse return false;
                const rest = address[at + "/browse/".len ..];
                return std.mem.eql(u8, rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len], self.id());
            },
            .github => {
                const ours = GithubPage.in(self.id()) orelse return false;
                return ours.eql(GithubPage.at(address) orelse return false);
            },
        }
    }
};

/// 서비스 화면 하나가 드는 것(`Tab.service`). `service` 만 저장한다.
pub const View = struct {
    service: Service,
    /// 사람이 막 아이콘으로 열었다 — 그 페이지에 키가 있어도 기다리는 자리로 먼저 데려간다(그것을 보려고 눌렀다).
    entering: bool = false,
    shown: ?Place = null,
    moved_ms: ?i64 = null,

    /// 지금 옮길 주소(없으면 null). 다 보였으면 `pending` 을 비운다. `in_use` — 사람이 그 페이지에 키를 치고 있다: 읽던 화면도 쓰던 글도 빼앗지
    /// 않고, 사람이 떠나면 마지막에 읽은 자리로 간다.
    pub fn step(self: *View, pending: *?Place, address: []const u8, jira_site: []const u8, now_ms: i64, in_use: bool, buf: *[max_url]u8) ?[]const u8 {
        const place = pending.* orelse {
            self.entering = false;
            return null;
        };
        if (self.at(&place, address)) {
            self.arrive(pending, place);
            return null;
        }
        // 로그인하는 중이면(메일에서 번호를 찾으러 창을 떠났을 수 있다) 저절로는 옮기지 않는다.
        if (!self.entering and (in_use or !owns(self.service, address, jira_site))) return null;
        if (self.moved_ms) |last| if (now_ms -| last < settle_ms) return null;
        const to = place.url(address, jira_site, buf) orelse return null;
        self.arrive(pending, place);
        self.moved_ms = now_ms;
        return to;
    }

    fn arrive(self: *View, pending: *?Place, place: Place) void {
        self.shown = place;
        self.entering = false;
        pending.* = null;
    }

    /// 이미 그 자리인가. 에이전트는 긴 채널을 여러 번에 나눠 읽는다 — 그때마다 페이지를 다시 불러오지 않는다.
    pub fn at(self: *const View, place: *const Place, address: []const u8) bool {
        if (!place.covers(address)) return false;
        if (place.service != .slack) return true;
        if (self.shown) |*shown| return shown.eql(place);
        return place.thread_len == 0;
    }
};

/// 새 화면의 첫 주소. 로그인하지 않았으면 그 서비스가 로그인 화면으로 옮긴다. Jira 는 회사 주소를 알아야 한다(없으면 null).
pub fn home(service: Service, jira_site: []const u8, buf: *[max_url]u8) ?[]const u8 {
    return switch (service) {
        .slack => slack_home,
        .notion => notion_home,
        .jira => std.fmt.bufPrint(buf, "https://{s}/jira", .{jiraSite(jira_site) orelse return null}) catch null,
        .github => github_home,
    };
}

/// 그 주소가 그 서비스의 화면인가 — 로그인 화면은 아니다(Slack 과 Jira 는 로그인을 다른 주소에서 한다).
pub fn owns(service: Service, address: []const u8, jira_site: []const u8) bool {
    const scheme = "https://";
    if (!std.mem.startsWith(u8, address, scheme)) return false;
    const rest = address[scheme.len..];
    const host = rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len];
    return switch (service) {
        .slack => std.mem.eql(u8, host, "app.slack.com"),
        .notion => isNotionHost(host) and !std.mem.startsWith(u8, rest[host.len..], "/login") and !std.mem.startsWith(u8, rest[host.len..], "/signup"),
        .jira => if (jiraSite(jira_site)) |site| std.ascii.eqlIgnoreCase(host, site) else false,
        .github => std.mem.eql(u8, host, "github.com") and !githubSignsIn(rest[host.len..]),
    };
}

/// 누른 링크를 제 화면에서 열 서비스 — Notion 페이지, 회사 Jira 의 이슈와 보드, Slack 의 대화, GitHub 의 저장소와 그 안의 화면이다. 같은 호스트라도 앱 연결 승인 · 첨부 파일 · Confluence
/// 처럼 연 자리에 남아야 하거나 그 화면이 아닌 것은 null 이다.
pub fn linkTo(url: []const u8, jira_site: []const u8) ?Service {
    if (notionPage(url) != null and std.mem.startsWith(u8, url, "https://")) return .notion;
    if (slackSegment(url, 0).len != 0) return .slack;
    if (githubLink(url)) return .github;
    if (!owns(.jira, url, jira_site)) return null;
    const rest = url["https://".len..];
    const path = rest[std.mem.indexOfScalar(u8, rest, '/') orelse return null ..];
    for ([_][]const u8{ "/browse/", "/jira/", "/issues/", "/projects/" }) |place| if (std.mem.startsWith(u8, path, place)) return .jira;
    return null;
}

/// 설정에 적은 회사 Jira(`이름.atlassian.net`). 주소째 붙여 넣은 것도 받는다. 그 모양이 아니면 null — 아이콘을 세우지 않는다.
pub fn jiraSite(text: []const u8) ?[]const u8 {
    const scheme = "https://";
    var host = std.mem.trim(u8, text, " \t");
    if (std.mem.startsWith(u8, host, scheme)) host = host[scheme.len..];
    host = host[0 .. std.mem.indexOfAny(u8, host, "/?#") orelse host.len];
    if (host.len > max_site or !std.mem.endsWith(u8, host, jira_suffix)) return null;
    const name = host[0 .. host.len - jira_suffix.len];
    if (name.len == 0) return null;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return null;
    return host;
}

/// 그 Slack 화면의 워크스페이스 번호(`https://app.slack.com/client/<여기>/…`). 그 화면이 아니면 null. 묶음 조직은 `E…` 다.
fn slackTeam(address: []const u8) ?[]const u8 {
    const team = slackSegment(address, 0);
    return if (isSlackId(team, "TE")) team else null;
}

fn slackSegment(address: []const u8, index: usize) []const u8 {
    if (!std.mem.startsWith(u8, address, slack_home ++ "/")) return "";
    const rest = address[slack_home.len + 1 ..];
    var it = std.mem.splitScalar(u8, rest[0 .. std.mem.indexOfAny(u8, rest, "?#") orelse rest.len], '/');
    for (0..index) |_| _ = it.next() orelse return "";
    return it.next() orelse "";
}

fn isSlackId(text: []const u8, first: []const u8) bool {
    if (text.len < 2 or text.len > 24) return false;
    if (std.mem.indexOfScalar(u8, first, text[0]) == null) return false;
    for (text) |c| if (!std.ascii.isUpper(c) and !std.ascii.isDigit(c)) return false;
    return true;
}

fn isTimestamp(text: []const u8) bool {
    const dot = std.mem.indexOfScalar(u8, text, '.') orelse return false;
    if (text.len > 24 or dot == 0 or dot + 1 == text.len) return false;
    for (text, 0..) |c, i| if (i != dot and !std.ascii.isDigit(c)) return false;
    return true;
}

/// `ABC-123`. 번호만 온 것(`10042`)은 주소를 만들 수 없다.
fn isIssueKey(text: []const u8) bool {
    if (text.len > 32) return false;
    const dash = std.mem.indexOfScalar(u8, text, '-') orelse return false;
    if (dash == 0 or dash + 1 == text.len or !std.ascii.isUpper(text[0])) return false;
    for (text[0..dash]) |c| if (!std.ascii.isUpper(c) and !std.ascii.isDigit(c) and c != '_') return false;
    for (text[dash + 1 ..]) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// 페이지 번호(16진수 32자, 소문자) — 번호 그대로(`-` 가 있어도 된다)거나 Notion 주소의 마지막 칸(`…/p/제목-<번호>`). 데이터 소스
/// (`collection://…`)나 다른 곳의 주소면 null.
fn notionPage(text: []const u8) ?[32]u8 {
    const scheme = "https://";
    const is_url = std.mem.startsWith(u8, text, scheme);
    var tail = text;
    if (is_url) {
        const rest = text[scheme.len..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
        if (!isNotionHost(rest[0..slash])) return null;
        const path = rest[slash..][0 .. std.mem.indexOfAny(u8, rest[slash..], "?#") orelse rest.len - slash];
        tail = path[std.mem.lastIndexOfScalar(u8, path, '/').? + 1 ..];
    }
    var out: [32]u8 = undefined;
    var left: usize = out.len;
    var i = tail.len;
    while (i > 0 and left > 0) {
        i -= 1;
        if (tail[i] == '-') continue;
        if (!std.ascii.isHex(tail[i])) return null;
        left -= 1;
        out[left] = std.ascii.toLower(tail[i]);
    }
    if (left != 0) return null;
    // 남은 앞부분은 주소의 제목뿐이고, 제목과 번호 사이에는 `-` 가 있다.
    if (i != 0 and (!is_url or tail[i - 1] != '-')) return null;
    return out;
}

fn isNotionHost(host: []const u8) bool {
    for ([_][]const u8{ "app.notion.com", "www.notion.com", "www.notion.so", "notion.so" }) |known| if (std.mem.eql(u8, host, known)) return true;
    return false;
}

/// 셸 명령에서 Notion CLI 가 연 페이지 — `ntn pages get <번호>` · `ntn pages edit <번호>` · `ntn api v1/pages/<번호>`. 여럿이면 마지막 것이다. 셸을 풀지
/// 않는다: 변수로 넘긴 번호는 모른다. `command` 는 JSON 글자 그대로라 줄바꿈이 `\\n` 두 글자로 온다.
fn notionInCommand(command: []const u8) ?[32]u8 {
    var found: ?[32]u8 = null;
    var want: enum { cli, group, verb, page, path } = .cli;
    var it: Words = .{ .text = command };
    while (it.next()) |word| {
        if (word.first) want = .cli;
        const text = word.text;
        if (want != .cli and std.mem.startsWith(u8, text, "-")) continue;
        switch (want) {
            .cli => if (std.mem.eql(u8, text, "ntn") or std.mem.endsWith(u8, text, "/ntn")) {
                want = .group;
            },
            .group => want = if (std.mem.eql(u8, text, "pages")) .verb else if (std.mem.eql(u8, text, "api")) .path else .cli,
            .verb => want = if (std.mem.eql(u8, text, "get") or std.mem.eql(u8, text, "edit")) .page else .cli,
            .page => {
                if (notionPage(text)) |page| found = page;
                want = .cli;
            },
            .path => {
                const prefix = "v1/pages/";
                const path = std.mem.trimStart(u8, text, "/");
                if (std.mem.startsWith(u8, path, prefix)) {
                    const rest = path[prefix.len..];
                    if (notionPage(rest[0 .. std.mem.indexOfAny(u8, rest, "/?") orelse rest.len])) |page| found = page;
                }
                want = .cli;
            },
        }
    }
    return found;
}

/// 셸 명령에서 Jira CLI 가 읽거나 고친 이슈 — Atlassian CLI(`twg jira workitem get <번호>` · `acli jira workitem view <번호>`)와 jira-cli
/// (`jira issue view <번호>` · `jira open <번호>`). 여럿이면 마지막 명령의 첫 이슈다. 옵션 이름으로 준 번호가 맨 번호보다 먼저다(글 속의 다른 이슈
/// 번호를 고르지 않게).
fn jiraInCommand(command: []const u8, jira_site: []const u8) ?[]const u8 {
    const Seen = struct {
        want: enum { cli, resource, verb, issue } = .cli,
        /// `twg` 만 `-s` 로 회사를 고른다(jira-cli 의 `-s` 는 제목이다).
        twg: bool = false,
        elsewhere: bool = false,
        named: bool = false,
        issue: ?[]const u8 = null,

        /// 회사를 고르는 옵션은 이슈 뒤에 올 수도 있어 명령이 끝나야 안다.
        fn end(self: @This(), earlier: ?[]const u8) ?[]const u8 {
            return if (self.elsewhere) earlier else self.issue orelse earlier;
        }
    };
    var found: ?[]const u8 = null;
    var seen: Seen = .{};
    var before: []const u8 = "";
    var it: Words = .{ .text = command };
    while (it.next()) |word| {
        if (word.first) {
            found = seen.end(found);
            seen = .{};
            before = "";
        }
        var option = if (std.mem.startsWith(u8, before, "-")) before else "";
        before = word.text;
        var text = word.text;
        if (std.mem.startsWith(u8, text, "-")) {
            const eq = std.mem.indexOfScalar(u8, text, '=') orelse continue;
            option = text[0..eq];
            text = text[eq + 1 ..];
        }
        if (seen.twg and isOneOf(option, &.{ "-s", "--site" })) {
            seen.elsewhere = !sameJiraSite(text, jira_site);
        } else switch (seen.want) {
            .cli => if (std.mem.eql(u8, std.fs.path.basenamePosix(text), "twg")) {
                seen.twg = true;
            } else if (std.mem.eql(u8, std.fs.path.basenamePosix(text), "jira")) {
                seen.want = .resource;
            },
            // 옵션의 값일 수 있는 낱말(`-o json`)은 지나친다.
            .resource => if (isOneOf(text, &.{ "workitem", "issue", "issues" })) {
                seen.want = .verb;
            } else if (isOneOf(text, &.{ "open", "browse", "navigate" })) {
                seen.want = .issue;
            } else if (option.len == 0) {
                seen.want = .cli;
            },
            .verb => if (isOneOf(text, &.{ "get", "view", "show", "edit", "update", "transition", "move", "mv" })) {
                seen.want = .issue;
            } else if (option.len == 0) {
                seen.want = .cli;
            },
            .issue => {
                const named = isOneOf(option, &.{ "--id", "--key", "--issue-id" });
                if (seen.issue == null or (named and !seen.named)) if (issueIn(text, jira_site)) |key| {
                    seen.issue = key;
                    seen.named = named;
                };
            },
        }
    }
    return seen.end(found);
}

/// GitHub 의 PR · 이슈 · 실행 기록 하나.
const GithubPage = struct {
    owner: []const u8,
    repo: []const u8,
    /// 이름은 주소에 쓰는 그대로다.
    kind: Kind,
    number: []const u8,

    const Kind = enum { pull, issues, @"actions/runs" };

    fn valid(self: GithubPage) bool {
        if (self.owner.len == 0 or self.owner.len > 39 or self.repo.len == 0 or self.repo.len > 100) return false;
        for (self.owner) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
        for (self.repo) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-_.", c) == null) return false;
        if (std.mem.eql(u8, self.repo, ".") or std.mem.eql(u8, self.repo, "..")) return false;
        return isNumber(self.number);
    }

    fn place(self: GithubPage) ?Place {
        var buf: [max_id]u8 = undefined;
        return Place.make(.github, std.fmt.bufPrint(&buf, "{s}/{s}/{s}/{s}", .{ self.owner, self.repo, @tagName(self.kind), self.number }) catch return null, "");
    }

    /// `소유자/저장소/pull/12` 로 시작하는 글(뒤에 `/files` 가 있어도 그 PR 이다).
    fn in(path: []const u8) ?GithubPage {
        var it = std.mem.splitScalar(u8, path, '/');
        const owner = it.next() orelse return null;
        const repo = it.next() orelse return null;
        const rest = it.rest();
        for (std.enums.values(Kind)) |kind| {
            const name = @tagName(kind);
            if (!std.mem.startsWith(u8, rest, name) or rest.len == name.len or rest[name.len] != '/') continue;
            const number = rest[name.len + 1 ..];
            const page: GithubPage = .{ .owner = owner, .repo = repo, .kind = kind, .number = number[0 .. std.mem.indexOfScalar(u8, number, '/') orelse number.len] };
            return if (page.valid()) page else null;
        }
        return null;
    }

    fn at(url: []const u8) ?GithubPage {
        return in(githubPath(url) orelse return null);
    }

    /// PR 과 이슈는 번호를 함께 쓴다 — PR 을 이슈 주소로 부르면 GitHub 이 PR 로 옮긴다. 이름의 대소문자는 가르지 않는다.
    fn eql(self: GithubPage, other: GithubPage) bool {
        return std.ascii.eqlIgnoreCase(self.owner, other.owner) and std.ascii.eqlIgnoreCase(self.repo, other.repo) and
            std.mem.eql(u8, self.number, other.number) and (self.kind == .@"actions/runs") == (other.kind == .@"actions/runs");
    }
};

/// `https://github.com/<여기>`(물음표 앞까지). 다른 호스트면 null.
fn githubPath(url: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, url, github_home ++ "/")) return null;
    const rest = url[github_home.len + 1 ..];
    return rest[0 .. std.mem.indexOfAny(u8, rest, "?#") orelse rest.len];
}

/// 로그인하거나 앱 연결을 승인하는 자리 — 그 창에서 끝나야 한다. `path` 는 `/` 로 시작한다.
fn githubSignsIn(path: []const u8) bool {
    if (path.len == 0) return false;
    const first = path[1 .. std.mem.indexOfAnyPos(u8, path, 1, "/?#") orelse path.len];
    return isOneOf(first, &.{ "login", "logout", "signup", "join", "session", "sessions", "settings", "apps", "marketplace" });
}

/// 저장소(`소유자/저장소`)이거나 그 안의 화면이다. 내려받는 주소(`releases/download` · `archive` · `raw`)는 화면이 아니다.
fn githubLink(url: []const u8) bool {
    const path = githubPath(url) orelse return false;
    if (githubSignsIn(url[github_home.len..])) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    const page: GithubPage = .{ .owner = it.next() orelse return false, .repo = it.next() orelse return false, .kind = .pull, .number = "1" };
    if (!page.valid()) return false;
    const inner = it.next() orelse return true;
    if (std.mem.eql(u8, inner, "releases")) return !std.mem.eql(u8, it.next() orelse "", "download");
    return isOneOf(inner, &.{ "", "pull", "pulls", "issues", "discussions", "actions", "commit", "commits", "compare", "tree", "blob", "branches", "tags", "wiki", "projects" });
}

fn isNumber(text: []const u8) bool {
    if (text.len == 0 or text.len > 20) return false;
    for (text) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// 셸 명령에서 GitHub CLI 가 읽거나 고친 자리 — `gh pr view 12 -R 소유자/저장소` · `gh issue … <주소>` · `gh run view <번호> -R …` ·
/// `gh api repos/소유자/저장소/pulls/12`. 여럿이면 마지막 것이다. 저장소를 적지 않은 번호는 어느 저장소인지 몰라 지나친다.
fn githubInCommand(command: []const u8) ?GithubPage {
    const Seen = struct {
        want: enum { cli, group, verb, page, path, done } = .cli,
        kind: GithubPage.Kind = .pull,
        number: []const u8 = "",
        repo: []const u8 = "",
        whole: ?GithubPage = null,

        /// 저장소는 번호 뒤에 올 수도 있어 명령이 끝나야 안다.
        fn end(self: @This(), earlier: ?GithubPage) ?GithubPage {
            if (self.whole) |page| return page;
            const name = githubPath(self.repo) orelse self.repo;
            const slash = std.mem.indexOfScalar(u8, name, '/') orelse return earlier;
            const page: GithubPage = .{ .owner = name[0..slash], .repo = name[slash + 1 ..], .kind = self.kind, .number = self.number };
            return if (page.valid()) page else earlier;
        }
    };
    var found: ?GithubPage = null;
    var seen: Seen = .{};
    var before: []const u8 = "";
    var it: Words = .{ .text = command, .quotes = true };
    while (it.next()) |word| {
        if (word.first) {
            found = seen.end(found);
            seen = .{};
            before = "";
        }
        var option = before;
        before = "";
        var text = word.text;
        if (std.mem.startsWith(u8, text, "-")) {
            const eq = std.mem.indexOfScalar(u8, text, '=') orelse {
                // 값을 받지 않는 옵션이면 다음 낱말은 제 자리의 것이다.
                if (!isOneOf(text, &.{ "--web", "--comments", "--patch", "--name-only", "--watch", "--required", "--log", "--log-failed", "--failed", "--verbose", "--exit-status", "--squash", "--merge", "--rebase", "--delete-branch", "--admin", "--auto", "--paginate", "--slurp", "--include", "--silent" })) before = text;
                continue;
            };
            option = text[0..eq];
            text = text[eq + 1 ..];
            if (text.len == 0) { // `--repo="…"` — 값은 따옴표 안이라 다음 낱말로 온다
                before = option;
                continue;
            }
        }
        if (seen.want != .cli and isOneOf(option, &.{ "-R", "--repo" })) {
            seen.repo = text;
        } else if (option.len == 0) switch (seen.want) {
            .cli => if (std.mem.eql(u8, std.fs.path.basenamePosix(text), "gh")) {
                seen.want = .group;
            },
            .group => {
                seen.want = .verb;
                if (std.mem.eql(u8, text, "pr")) seen.kind = .pull else if (std.mem.eql(u8, text, "issue")) seen.kind = .issues else if (std.mem.eql(u8, text, "run")) seen.kind = .@"actions/runs" else seen.want = if (std.mem.eql(u8, text, "api")) .path else .done;
            },
            .verb => seen.want = .page,
            .page => if (it.at == command.len or command[it.at] != '>') { // `2>/dev/null` 의 2 는 번호가 아니다
                seen.want = .done;
                if (isNumber(text)) seen.number = text else seen.whole = GithubPage.at(text);
            },
            .path => {
                seen.want = .done;
                seen.whole = githubApi(text);
            },
            .done => {},
        };
    }
    return seen.end(found);
}

/// `gh api` 의 길 — `repos/소유자/저장소/pulls/12/files` 는 그 PR 이다.
fn githubApi(text: []const u8) ?GithubPage {
    const prefix = "repos/";
    const path = std.mem.trimStart(u8, text, "/");
    if (!std.mem.startsWith(u8, path, prefix)) return null;
    var it = std.mem.splitScalar(u8, path[prefix.len .. std.mem.indexOfScalar(u8, path, '?') orelse path.len], '/');
    var page: GithubPage = .{ .owner = it.next() orelse return null, .repo = it.next() orelse return null, .kind = .pull, .number = "" };
    const group = it.next() orelse return null;
    if (std.mem.eql(u8, group, "issues")) {
        page.kind = .issues;
    } else if (std.mem.eql(u8, group, "actions")) {
        if (!std.mem.eql(u8, it.next() orelse "", "runs")) return null;
        page.kind = .@"actions/runs";
    } else if (!std.mem.eql(u8, group, "pulls")) return null;
    page.number = it.next() orelse return null;
    return if (page.valid()) page else null;
}

fn isOneOf(text: []const u8, known: []const []const u8) bool {
    for (known) |one| if (std.mem.eql(u8, text, one)) return true;
    return false;
}

/// 이슈 번호 — 번호 그대로거나(`A-1,A-2` 면 앞의 것) 설정에 적은 회사의 이슈 주소(`https://…/browse/A-1`).
fn issueIn(text: []const u8, jira_site: []const u8) ?[]const u8 {
    const scheme = "https://";
    var tail = text;
    if (std.mem.startsWith(u8, text, scheme)) {
        const page = "/browse/";
        const at = std.mem.indexOf(u8, text, page) orelse return null;
        const site = jiraSite(jira_site) orelse return null;
        if (!std.ascii.eqlIgnoreCase(text[scheme.len..at], site)) return null;
        tail = text[at + page.len ..];
    }
    const key = tail[0 .. std.mem.indexOfAny(u8, tail, ",/?#") orelse tail.len];
    return if (isIssueKey(key)) key else null;
}

/// `twg -s` 가 고른 회사가 설정에 적은 회사인가 — 이름만(`acme`)이거나 호스트다. 번호(UUID)로 오면 가를 수 없어 믿는다.
fn sameJiraSite(text: []const u8, jira_site: []const u8) bool {
    const ours = jiraSite(jira_site) orelse return false;
    if (jiraSite(text)) |theirs| return std.ascii.eqlIgnoreCase(theirs, ours);
    return std.ascii.eqlIgnoreCase(text, ours[0 .. ours.len - jira_suffix.len]) or std.mem.countScalar(u8, text, '-') == 4;
}

/// 명령의 낱말들. `first` — 새 명령의 첫 낱말이다(`;` `|` `&` 괄호나 줄바꿈 뒤). 따옴표는 떼고, 그 안의 빈칸은 가르지 않는다고 우기지 않는다(번호와
/// 명령 이름에는 빈칸이 없다). `quotes` 면 묶은 것을 한 낱말로 센다: `gh` 는 `--jq '.a | .b'` 뒤에 저장소를 적는 일이 잦다. 짝이 맞지 않는 `'`(글 속의
/// 아포스트로피)가 뒤의 명령을 삼키지 않게 한 줄 안에서만 묶고, `"$(명령)"` 은 풀어서 센다.
const Words = struct {
    text: []const u8,
    quotes: bool = false,
    at: usize = 0,

    const Word = struct { text: []const u8, first: bool };

    fn next(self: *Words) ?Word {
        var first = self.at == 0;
        while (self.at < self.text.len) switch (gap(self.text[self.at..])) {
            .none => break,
            .blank => |n| {
                if (self.quotes) if (self.quoted()) |text| return .{ .text = text, .first = first };
                self.at += n;
            },
            .end => |n| {
                self.at += n;
                first = true;
            },
        };
        const start = self.at;
        while (self.at < self.text.len and gap(self.text[self.at..]) == .none) self.at += 1;
        return if (self.at == start) null else .{ .text = self.text[start..self.at], .first = first };
    }

    /// 여기서 여는 따옴표로 묶은 글(지나간다). 묶은 것이 아니면 null.
    fn quoted(self: *Words) ?[]const u8 {
        const rest = self.text[self.at..];
        const mark = for ([_][]const u8{ "'", "\\\"" }) |mark| {
            if (std.mem.startsWith(u8, rest, mark)) break mark;
        } else return null;
        const inner = rest[mark.len..];
        var len: usize = 0;
        while (len < inner.len and !std.mem.startsWith(u8, inner[len..], mark)) {
            const slash = inner[len] == '\\' and len + 1 < inner.len;
            if (slash and inner[len + 1] == 'n' and mark.len == 1) return null; // 진짜 줄바꿈이다 — 셸의 `\n` 은 여기서 `\\n` 으로 온다
            if (slash and inner[len + 1] == '\\' and mark.len == 2) len += 2; // 셸이 풀어 쓰는 `\"` 는 닫는 것이 아니다
            len += if (len < inner.len and inner[len] == '\\') 2 else 1;
        }
        if (len >= inner.len) return null;
        const text = inner[0..len];
        if (std.mem.indexOf(u8, text, "$(") != null) return null;
        self.at += 2 * mark.len + len;
        return text;
    }

    fn gap(rest: []const u8) union(enum) { none, blank: usize, end: usize } {
        return switch (rest[0]) {
            ' ', '\t', '\'', '"' => .{ .blank = 1 },
            '\n', ';', '|', '&', '(', ')', '`', '<', '>' => .{ .end = 1 },
            '\\' => if (rest.len < 2) .{ .blank = 1 } else switch (rest[1]) {
                'n' => .{ .end = 2 },
                't', 'r', '"' => .{ .blank = 2 },
                else => .none,
            },
            else => .none,
        };
    }
};

const testing = std.testing;
const thread_tool = "mcp__plugin_slack_slack__slack_read_thread";
const page_id = "42a03641d648813c84caf4c8f3f1628f";
const acme = "acme.atlassian.net";
const long = "111111111111111111111111";

fn expectPlace(service: Service, id: []const u8, thread: []const u8, call: Call) !void {
    const place = Place.of(call, acme) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(service, place.service);
    try testing.expectEqualStrings(id, place.id());
    try testing.expectEqualStrings(thread, place.thread());
}

fn expectNothing(call: Call) !void {
    try testing.expect(Place.of(call, acme) == null);
}

test "service view: 어느 도구가 어느 자리를 읽나 — 이름은 서버마다 달라도 끝이 같고, 모양이 어긋난 번호는 버린다" {
    try expectPlace(.slack, "C1", "1.2", .{ .tool = thread_tool, .channel = "C1", .message_ts = "1.2" });
    try expectPlace(.slack, "D9", "", .{ .tool = "mcp__codex_apps__slack__slack_read_channel", .channel = "D9", .message_ts = "1.2" });
    try expectPlace(.slack, "C1", "", .{ .tool = thread_tool, .channel = "C1", .message_ts = "../x" });
    for ([_][]const u8{ "U1", "C", "c1", "C1/../x", "", "C" ++ long }) |bad| try expectNothing(.{ .tool = thread_tool, .channel = bad });
    try expectNothing(.{ .tool = "mcp__slack__slack_send_message", .channel = "C1" });
    try expectNothing(.{ .tool = "slack_read_channel", .channel = "C1" });

    for ([_][]const u8{ "mcp__notion__notion-fetch", "mcp__plugin_Notion_notion__notion-fetch", "mcp__codex_apps__notion__fetch" }) |tool| {
        try expectPlace(.notion, page_id, "", .{ .tool = tool, .page = page_id });
        try expectPlace(.notion, page_id, "", .{ .tool = tool, .page = "42A03641-d648-813c-84ca-f4c8f3f1628f" });
        try expectPlace(.notion, page_id, "", .{ .tool = tool, .page = "https://app.notion.com/p/Add-face-" ++ page_id ++ "?pvs=4" });
        try expectPlace(.notion, page_id, "", .{ .tool = tool, .page = "https://www.notion.so/team/" ++ page_id });
        for ([_][]const u8{ "collection://" ++ page_id, "x" ++ page_id, page_id ++ "0", page_id[1..], "", "https://evil.test/" ++ page_id, "https://app.notion.com/p/x" ++ page_id, "https://app.notion.com" }) |bad| try expectNothing(.{ .tool = tool, .page = bad });
    }
    try expectNothing(.{ .tool = "mcp__web__fetch", .page = page_id });

    const issue_tool = "mcp__atlassian__getJiraIssue";
    try expectPlace(.jira, "BACK-2015", "", .{ .tool = issue_tool, .issue = "BACK-2015", .site = acme });
    try expectPlace(.jira, "A1_B-7", "", .{ .tool = issue_tool, .issue = "A1_B-7", .site = "0b1c-uuid" });
    try expectNothing(.{ .tool = issue_tool, .issue = "BACK-2015", .site = "other.atlassian.net" });
    try expectNothing(.{ .tool = issue_tool, .issue = "BACK-2015", .site = "acme.test" });
    for ([_][]const u8{ "10042", "BACK-", "-1", "back-1", "BACK-1/x", "BACK-1x", "" }) |bad| try expectNothing(.{ .tool = issue_tool, .issue = bad, .site = acme });
}

test "service view: 셸에서 ntn 이 연 페이지 — 읽거나 고친 것만이고, 검색과 다른 명령은 아니다" {
    for ([_][]const u8{
        "ntn pages get " ++ page_id,
        "ntn pages get 42a03641-d648-813c-84ca-f4c8f3f1628f | head -35",
        "cd x && NOTION_ENV=prod ~/.local/bin/ntn -v pages get --json \\\"" ++ page_id ++ "\\\"",
        "echo hi\\nntn pages get " ++ page_id ++ "\\necho done",
        "ntn pages get 00000000000000000000000000000000; ntn pages edit " ++ page_id ++ " < a.md",
        "x=$(ntn api v1/pages/" ++ page_id ++ "/markdown)",
        "ntn api /v1/pages/" ++ page_id,
    }) |command| try expectPlace(.notion, page_id, "", .{ .tool = "Bash", .command = command });
    for ([_][]const u8{
        "ntn api v1/search query=x",
        "ntn api v1/blocks/" ++ page_id ++ "/children",
        "ntn pages get $id",
        "ntn pages trash " ++ page_id,
        "ntn pages; get " ++ page_id,
        "nntn pages get " ++ page_id,
        "cat " ++ page_id,
        "ntn",
        "\\",
        "",
    }) |command| try expectNothing(.{ .tool = "Bash", .command = command });
    // MCP 도구가 싣는 `command` 는 셸이 아니다.
    try expectNothing(.{ .tool = "mcp__x__run", .command = "ntn pages get " ++ page_id });
}

test "service view: 셸에서 Jira CLI 가 연 이슈 — twg · acli · jira-cli, 다른 회사를 고른 것과 목록·검색은 아니다" {
    for ([_][]const u8{
        "twg jira workitem get PAY-12",
        "twg jira workitem get PAY-12 PAY-13 -o json | jq .",
        "twg -o json -s acme jira workitem get PAY-12",
        "~/.local/bin/twg jira --site=acme.atlassian.net workitem get --full PAY-12",
        "twg -s 0b1c2d3e-0000-4000-8000-000000000000 jira workitem get PAY-12",
        "cd x && twg jira workitem get https://acme.atlassian.net/browse/PAY-12?focusedId=1",
        "twg jira workitem update --summary \\\"PAY-9 이어서\\\" --id PAY-12 --status Done",
        "twg jira workitem transition --id=PAY-12 --to Done",
        "twg jira -o json workitem --timeout-ms 5000 get PAY-12",
        "acli jira workitem view PAY-12 --json",
        "acli jira workitem edit --key \\\"PAY-12,PAY-13\\\" --summary x",
        "jira issue view PAY-12 --plain --comments 5",
        "jira issue edit PAY-12 -s \\\"PAY-9 이어서\\\" --no-input",
        "JIRA_CONFIG_FILE=a /opt/homebrew/bin/jira issue move PAY-12 \\\"In Progress\\\"",
        "jira open PAY-12",
        "twg jira workitem get PAY-1\\njira issue view PAY-12",
        "twg jira workitem get PAY-12; twg jira workitem get PAY-1 -s other",
    }) |command| try expectPlace(.jira, "PAY-12", "", .{ .tool = "Bash", .command = command });
    for ([_][]const u8{
        "twg -s other jira workitem get PAY-12",
        "twg jira workitem get PAY-12 --site other.atlassian.net",
        "twg jira workitem get https://other.atlassian.net/browse/PAY-12",
        "twg jira workitem query --jql \\\"key = PAY-12\\\"",
        "twg jira workitem delete PAY-12",
        "twg confluence page get PAY-12",
        "jira issue list -q PAY-12",
        "jira issue view; echo PAY-12",
        "jira issue view $KEY",
        "jira issue view pay-12",
        "myjira issue view PAY-12",
        "git commit -m PAY-12",
        "jira",
    }) |command| try expectNothing(.{ .tool = "Bash", .command = command });
    try expectNothing(.{ .tool = "mcp__x__run", .command = "twg jira workitem get PAY-12" });
}

test "service view: 셸에서 GitHub CLI 가 연 PR · 이슈 · 실행 기록 — 저장소를 모르는 번호와 목록 · 만들기는 아니다" {
    const pull = "acme/pay.app/pull/12";
    const run_page = "acme/pay.app/actions/runs/31";
    for ([_]struct { []const u8, []const u8 }{
        .{ pull, "gh pr view 12 -R acme/pay.app" },
        .{ pull, "cd /w && GH_TOKEN=$(gh auth token) gh pr checks 12 --repo=acme/pay.app | head -3" },
        .{ pull, "gh pr view 12 --json state,title --jq '.state | length' -R acme/pay.app" },
        .{ pull, "gh pr view 12 --jq \\\".a | .b\\\" --repo=\\\"acme/pay.app\\\"" },
        .{ pull, "gh pr merge --squash -R acme/pay.app 12 --delete-branch" },
        .{ pull, "gh pr comment --body \\\"fix 3 of 4\\\" 12 -R acme/pay.app" },
        .{ pull, "gh pr checks 9 -R a/b | tr '\\\\n' ' '; echo; gh pr view 12 -R acme/pay.app --jq '.a'" },
        .{ pull, "gh pr comment --body \\\"a \\\\\\\" 3\\\" 12 -R acme/pay.app" },
        .{ pull, "gh pr diff https://github.com/acme/pay.app/pull/12/files?w=1" },
        .{ pull, "gh -R acme/pay.app pr view 12 2>/dev/null" },
        .{ pull, "echo don't\\ngh pr view 12 -R acme/pay.app\\necho '1'" },
        .{ pull, "x=\\\"$(gh pr view 12 -R acme/pay.app)\\\"" },
        .{ pull, "gh pr view 9 -R acme/pay.app; gh pr view 12 -R acme/pay.app; gh pr list -R acme/pay.app" },
        .{ pull, "gh pr view 12 -R acme/pay.app && gh pr view 13" },
        .{ pull, "gh api -X PATCH /repos/acme/pay.app/pulls/12/files?per_page=9" },
        .{ "acme/pay.app/issues/7", "/opt/homebrew/bin/gh issue view 7 -R acme/pay.app --comments" },
        .{ "acme/pay.app/issues/7", "gh api --paginate repos/acme/pay.app/issues/7/comments" },
        .{ run_page, "gh run view --log-failed 31 -R acme/pay.app" },
        .{ run_page, "gh api repos/acme/pay.app/actions/runs/31/jobs" },
    }) |case| try expectPlace(.github, case[0], "", .{ .tool = "Bash", .command = case[1] });
    for ([_][]const u8{
        "gh pr view 12",
        "gh pr view -R acme/pay.app",
        "gh pr view -R acme/pay.app 2>/dev/null",
        "gh pr view fix-12 -R acme/pay.app",
        "gh pr list --limit 30 -R acme/pay.app",
        "gh pr create --title 12 -R acme/pay.app",
        "gh run view --job 31 -R acme/pay.app",
        "gh pr view 12 && grep -R acme/pay.app .",
        "gh pr view 12 -R ghe.test/acme/pay.app",
        "gh pr view 12 -R ../pay.app",
        "gh pr view 12 -R acme/..",
        "gh release view 12 -R acme/pay.app",
        "gh api repos/acme/pay.app/pulls/comments/12",
        "gh api repos/acme/pay.app/actions/jobs/12",
        "gh api repos/acme/pay.app/milestones/12",
        "gh api graphql -f q='repos/acme/pay.app/pulls/12'",
        "gh pr view https://evil.test/acme/pay.app/pull/12",
        "echo pr view 12 -R acme/pay.app",
    }) |command| try expectNothing(.{ .tool = "Bash", .command = command });
    // 가장 긴 이름도 담는다.
    const longest = long ++ "111111111111111/" ++ long ++ long ++ long ++ long ++ "1111";
    try expectPlace(.github, longest ++ "/actions/runs/11111111111111111111", "", .{ .tool = "Bash", .command = "gh run view 11111111111111111111 -R " ++ longest });
    try expectNothing(.{ .tool = "Bash", .command = "gh run view 1 -R 1" ++ longest });
}

test "service view: GitHub MCP 가 읽은 자리와, 이미 그 자리인지 — PR 과 이슈는 번호를 함께 쓴다" {
    const tool = "mcp__plugin_github_github__pull_request_read";
    try expectPlace(.github, "acme/pay/pull/12", "", .{ .tool = tool, .owner = "acme", .repo = "pay", .pull = "12" });
    try expectPlace(.github, "acme/pay/issues/7", "", .{ .tool = "mcp__claude_ai_GitHub__issue_read", .owner = "acme", .repo = "pay", .issue_number = "7" });
    try expectNothing(.{ .tool = tool, .owner = "acme", .repo = "pay" });
    try expectNothing(.{ .tool = tool, .owner = "../x", .repo = "pay", .pull = "12" });
    try expectNothing(.{ .tool = tool, .owner = "acme", .repo = "pay", .pull = "1.5" });
    try expectNothing(.{ .tool = "mcp__gitlab__read", .owner = "acme", .repo = "pay", .pull = "12" });

    var buf: [max_url]u8 = undefined;
    const issue = Place.of(.{ .tool = "Bash", .command = "gh issue view 12 -R acme/pay" }, acme).?;
    try testing.expectEqualStrings("https://github.com/acme/pay/issues/12", issue.url("", acme, &buf).?);
    for ([_][]const u8{ "https://github.com/acme/pay/pull/12", "https://github.com/Acme/pay/issues/12#c", "https://github.com/acme/pay/pull/12/files?w=1" }) |address| try testing.expect(issue.covers(address));
    for ([_][]const u8{ "https://github.com/acme/pay/pull/123", "https://github.com/acme/pay2/pull/12", "https://github.com/acme/pay/actions/runs/12", "https://github.com/acme/pay", "https://evil.test/acme/pay/pull/12" }) |address| try testing.expect(!issue.covers(address));
    try testing.expectEqualStrings("https://github.com", home(.github, "", &buf).?);
    // 로그인하는 동안에는 저절로 옮기지 않는다.
    try testing.expect(owns(.github, "https://github.com", "") and owns(.github, "https://github.com/loginov/x", ""));
    for ([_][]const u8{ "https://github.com/login?return_to=x", "https://github.com/sessions/two-factor/app", "https://gist.github.com/a/1", "http://github.com/a/b" }) |address| try testing.expect(!owns(.github, address, ""));
}

test "service view: 회사 Jira 주소 — 붙여 넣은 주소도 받고, 다른 호스트로는 새지 않는다" {
    try testing.expectEqualStrings(acme, jiraSite(acme).?);
    try testing.expectEqualStrings(acme, jiraSite(" https://acme.atlassian.net/jira/software ").?);
    for ([_][]const u8{ "", "acme", ".atlassian.net", "acme.atlassian.net.evil.test", "evil.test/acme.atlassian.net", "a.b.atlassian.net", "u@acme.atlassian.net", "http://acme.atlassian.net", long ++ long ++ long ++ ".atlassian.net" }) |bad| try testing.expect(jiraSite(bad) == null);
    var buf: [max_url]u8 = undefined;
    try testing.expectEqualStrings("https://acme.atlassian.net/jira", home(.jira, acme, &buf).?);
    try testing.expect(home(.jira, "", &buf) == null);
}

test "service view: 누른 링크는 페이지 · 이슈 · 대화일 때만 그 서비스의 것이다 — 같은 호스트의 다른 일은 아니다" {
    const Case = struct { ?Service, []const u8 };
    for ([_]Case{
        .{ .notion, "https://app.notion.com/p/acme/Title-" ++ page_id ++ "?pvs=4#" ++ page_id },
        .{ .notion, "https://www.notion.so/" ++ page_id ++ "?v=1" },
        .{ null, "https://app.notion.com/install-integration?client_id=" ++ page_id },
        .{ null, "https://www.notion.com/help" },
        .{ null, "https://evil.test/" ++ page_id },
        .{ null, page_id },
        .{ .jira, "https://acme.atlassian.net/browse/PAY-12?focusedCommentId=3" },
        .{ .jira, "https://ACME.atlassian.net/jira/software/projects/PAY/boards/1" },
        .{ .jira, "https://acme.atlassian.net/issues/?jql=x" },
        .{ .jira, "https://acme.atlassian.net/projects/PAY" },
        .{ null, "https://acme.atlassian.net" },
        .{ null, "https://acme.atlassian.net/wiki/spaces/A/pages/1" },
        .{ null, "https://acme.atlassian.net/secure/attachment/1/a.png" },
        .{ null, "https://other.atlassian.net/browse/PAY-12" },
        .{ null, "http://acme.atlassian.net/browse/PAY-12" },
        .{ .github, "https://github.com/acme/pay.app" },
        .{ .github, "https://github.com/appsmith/pay/" },
        .{ .github, "https://github.com/acme/pay/pull/12/files#r1" },
        .{ .github, "https://github.com/acme/pay/actions/runs/3?pr=1" },
        .{ .github, "https://github.com/acme/pay/blob/main/a/b.zig#L3" },
        .{ .github, "https://github.com/acme/pay/releases/tag/v1" },
        .{ null, "https://github.com/acme/pay/releases/download/v1/a.dmg" },
        .{ null, "https://github.com/acme/pay/archive/main.zip" },
        .{ null, "https://github.com/acme" },
        .{ null, "https://github.com/login/device" },
        .{ null, "https://github.com/settings/tokens" },
        .{ null, "https://github.com/apps/claude" },
        .{ null, "https://github.com/apps/claude/installations/new" },
        .{ null, "https://gist.github.com/acme/pay" },
        .{ .slack, slack_home ++ "/T1/C1" },
        .{ null, slack_home },
        .{ null, "https://acme.slack.com/archives/C1/p1" },
        .{ null, "" },
    }) |case| try testing.expectEqual(case[0], linkTo(case[1], acme));
    try testing.expect(linkTo("https://acme.atlassian.net/browse/PAY-12", "") == null);
}

test "service view: 화면은 마지막에 읽은 자리로 한 번만 간다 — 로그인 전이거나 사람이 쓰고 있으면 기다리고, 막 연 화면은 바로 간다" {
    var buf: [max_url]u8 = undefined;
    var pending: ?Place = Place.of(.{ .tool = thread_tool, .channel = "C1", .message_ts = "1.2" }, acme);
    var view: View = .{ .service = .slack, .entering = true };
    // Slack 이 워크스페이스로 옮기기 전에는 주소를 만들 수 없다. 그동안 잊지 않는다.
    for ([_][]const u8{ "", slack_home, "https://acme.slack.com/signin", "https://app.slack.com/client/x1/C1" }) |address| try testing.expect(view.step(&pending, address, acme, 0, true, &buf) == null);
    try testing.expect(pending != null and view.entering);
    try testing.expectEqualStrings(slack_home ++ "/T1/C1/thread/C1-1.2", view.step(&pending, slack_home ++ "/T1/C9", acme, 0, true, &buf).?);
    try testing.expect(pending == null and !view.entering);

    // 같은 스레드를 이어 읽는다 — Slack 은 주소에서 스레드를 지웠지만 다시 부르지 않는다. 같은 채널의 다른 스레드는 옮긴다.
    pending = Place.of(.{ .tool = thread_tool, .channel = "C1", .message_ts = "1.2" }, acme);
    try testing.expect(view.step(&pending, slack_home ++ "/T1/C1", acme, 9000, false, &buf) == null);
    try testing.expect(pending == null);
    pending = Place.of(.{ .tool = thread_tool, .channel = "C1", .message_ts = "3.4" }, acme);
    try testing.expect(view.step(&pending, slack_home ++ "/T1/C1", acme, 9000, true, &buf) == null); // 사람이 쓰고 있다
    try testing.expect(pending != null);
    try testing.expectEqualStrings(slack_home ++ "/T1/C1/thread/C1-3.4", view.step(&pending, slack_home ++ "/T1/C1", acme, 9000, false, &buf).?);
    // 몰아 읽으면 앞 이동이 뜰 틈을 준다.
    pending = Place.of(.{ .tool = thread_tool, .channel = "C5", .message_ts = "" }, acme);
    try testing.expect(view.step(&pending, slack_home ++ "/T1/C1", acme, 9000 + settle_ms - 1, false, &buf) == null);
    try testing.expectEqualStrings(slack_home ++ "/T1/C5", view.step(&pending, slack_home ++ "/T1/C1", acme, 9000 + settle_ms, false, &buf).?);

    // Notion 과 Jira 는 이미 그 자리면 가지 않는다.
    var page: View = .{ .service = .notion };
    pending = Place.of(.{ .tool = "Bash", .command = "ntn pages get " ++ page_id }, acme);
    try testing.expect(page.step(&pending, "https://app.notion.com/p/Title-" ++ page_id, acme, 0, false, &buf) == null);
    try testing.expect(pending == null);
    pending = Place.of(.{ .tool = "Bash", .command = "ntn pages get " ++ page_id }, acme);
    // 로그인하는 중에는 저절로 옮기지 않는다 — 사람이 아이콘을 누른 것이면 간다.
    for ([_][]const u8{ "https://app.notion.com/login", "https://accounts.example.test/oauth", "" }) |address| try testing.expect(page.step(&pending, address, acme, 0, false, &buf) == null);
    try testing.expect(pending != null);
    page.entering = true;
    try testing.expectEqualStrings("https://app.notion.com/p/" ++ page_id, page.step(&pending, "https://app.notion.com/login", acme, 0, true, &buf).?);
    var issue: View = .{ .service = .jira };
    for ([_][]const u8{ "https://acme.atlassian.net/jira", "https://acme.atlassian.net/browse/A-12" }) |address| {
        pending = Place.of(.{ .tool = "mcp__atlassian__getJiraIssue", .issue = "A-1", .site = acme }, acme);
        issue.moved_ms = null;
        try testing.expectEqualStrings("https://acme.atlassian.net/browse/A-1", issue.step(&pending, address, acme, 0, false, &buf).?);
    }
    pending = Place.of(.{ .tool = "mcp__atlassian__getJiraIssue", .issue = "A-1", .site = acme }, acme);
    try testing.expect(issue.step(&pending, "https://acme.atlassian.net/browse/A-1?focusedId=3", acme, 99_999, false, &buf) == null);
    try testing.expect(pending == null);
}
