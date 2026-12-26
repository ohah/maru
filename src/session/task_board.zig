//! 「작업」 목록의 판단 규칙 — 무엇이 나를 기다리나, 무슨 이름으로 부르나, 어떤 순서로 놓나(순수 — IO 없음).
//!
//! 그리기는 `chrome/components/task_list.zig`, 앱 상태를 모으는 일은 `platform/macos/app_session/task_list.zig` 가 한다.
//! 계약의 단일 출처: docs/task-list.md.
const std = @import("std");
const testing = std.testing;
const Draft = @import("agent_draft.zig").Draft;

/// 질문 한 줄의 저장 상한. 사이드바에서 두 줄 남짓이면 충분하다.
pub const max_ask_bytes = 192;
pub const max_title_bytes = 120;

pub const State = enum { running, blocked, idle, unknown };

/// 이 작업이 사용자에게 바라는 것 — 큰 쪽이 먼저다.
pub const Need = enum(u8) {
    none = 0,
    /// 끝났거나 멈췄는데 아직 안 봤다.
    unread = 1,
    /// 글로 물었다(선택 창이 아니라 마지막 문장이 질문).
    asked = 2,
    /// 승인·선택을 기다린다(에이전트가 멈춰 있다).
    blocked = 3,

    /// 「답 필요」 묶음에 드는가. 안 본 결과는 그 아래 「새 결과」 묶음이다.
    pub fn answers(self: Need) bool {
        return self == .asked or self == .blocked;
    }
};

pub const Wrap = enum { none, merge, pull_request, close };

/// 「새 작업」이 띄운 AI.
pub const Runner = enum { none, claude, codex };

/// 터미널 하나가 들고 다니는 작업 표식. 창을 옮겨도 따라가게 Term 에 둔다(고정 크기 — 해제할 것이 없다).
pub const Meta = struct {
    /// 끝났는데 아직 안 봤다.
    unread: bool = false,
    /// 일을 시작한 뒤 아직 멈춘 것을 못 봤다. 화면으로만 읽을 때는 멈추기 전에 「모름」을 거치므로 바로 앞 상태만 보면 놓친다.
    busy: bool = false,
    /// 사용자가 치워 둔 작업. 다시 움직이면 저절로 돌아온다.
    settled: bool = false,
    /// 「새 작업」으로 띄웠다 — 에이전트가 뜨기 전(폴더 만드는 중)과 끝난 뒤에도 목록에 남는다.
    launched: bool = false,
    /// 아래 넷은 「다시 시작」이 쓴다(새 작업으로 띄운 것만). 무엇을 띄웠고 할 일을 적었나, AI 가 뜬 적이 있나, 일을 시작했나.
    provider: Runner = .none,
    prompted: bool = false,
    ran: bool = false,
    worked: bool = false,
    /// 이번 일을 시작한 때와, 마지막으로 멈춘 때(벽시계 ms, 0 = 모름). 「마지막 출력」으로 재면 도는 동안 늘 「방금」이고, 끝난 것도
    /// 화면이 다시 그려질 때마다 「방금」으로 돌아간다(사용자 제보 2026-12-25).
    turn_ms: i64 = 0,
    stop_ms: i64 = 0,
    /// 이 프로젝트의 총괄 대화다(docs/task-chief.md).
    chief: bool = false,
    /// 총괄이 말을 전했다 — 보고 있었더라도 끝나면 총괄에게 알린다.
    errand: bool = false,
    /// 멈춘 것을 총괄에게 아직 알리지 않았다.
    tell: bool = false,
    /// 사용자가 입력창에 쓰던 글.
    draft: Draft = .{},
    /// 총괄에게 맡긴 마무리 — 이 작업이 멈추면 한다(앱을 끄면 잊는다).
    wrap: Wrap = .none,
    /// 합친 뒤 닫는다.
    wrap_close: bool = false,
    /// 하는 중이다 — 결과가 나올 때까지 멈췄다는 소식도 미룬다.
    wrap_busy: bool = false,
    title_buf: [max_title_bytes]u8 = undefined,
    title_len: u8 = 0,

    pub fn title(self: *const Meta) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    /// 줄에 보일 시간의 시작점(모르면 0): 도는 중이면 시작한 때, 아니면 멈춘 때.
    pub fn since(self: *const Meta, running: bool) i64 {
        return if (running) self.turn_ms else self.stop_ms;
    }

    /// 파일에 남길 것(없으면 null). `busy` 를 함께 남기는 것이 요점이다 — 앱을 꺼 둔 사이에 끝난 일은 다시 켰을 때
    /// 「일하던 중 → 멈춤」으로 읽혀 안 본 결과가 된다.
    pub fn saved(self: *const Meta) ?Saved {
        if (!self.unread and !self.busy and !self.settled and !self.launched and !self.tell and !self.errand and self.draft.empty()) return null;
        return .{
            .unread = self.unread,
            .busy = self.busy,
            .settled = self.settled,
            .launched = self.launched,
            .provider = self.provider,
            .prompted = self.prompted,
            .ran = self.ran,
            .worked = self.worked,
            .chief = self.chief,
            .errand = self.errand,
            .tell = self.tell,
            .draft = !self.draft.empty(),
            .since_ms = self.since(self.busy),
            .title = self.title(),
        };
    }
    pub fn restore(self: *Meta, from: Saved) void {
        self.unread = from.unread;
        self.busy = from.busy;
        self.settled = from.settled;
        self.launched = from.launched;
        self.provider = from.provider;
        self.prompted = from.prompted;
        self.ran = from.ran;
        self.worked = from.worked;
        self.chief = from.chief;
        self.errand = from.errand;
        self.tell = from.tell;
        self.draft = .{ .odd = from.draft };
        if (from.busy) self.turn_ms = from.since_ms else self.stop_ms = from.since_ms;
        if (std.unicode.utf8ValidateSlice(from.title)) self.setTitle(from.title);
    }
    /// 뜻 있는 지시만 제목으로 남긴다 — 「네 계속 진행해주세요」 가 제목을 덮지 않는다.
    pub fn notePrompt(self: *Meta, prompt: []const u8) void {
        if (isFiller(prompt)) return;
        self.setTitle(prompt);
    }
    pub fn setTitle(self: *Meta, text: []const u8) void {
        const n = clampLen(text, max_title_bytes);
        std.mem.copyForwards(u8, self.title_buf[0..n], text[0..n]);
        self.title_len = @intCast(n);
    }

    /// 상태가 바뀔 때 한 번. `watching` = 그 터미널이 지금 앞 창에서 보이는가.
    pub fn onTransition(self: *Meta, before: State, after: State, watching: bool, now_ms: i64) void {
        if (before == after) return;
        if (after == .running) self.worked = true;
        switch (after) {
            // 승인을 받고 이어 가는 것은 같은 일이다 — 처음 시작한 때부터 센다.
            .running => {
                if (!self.busy) self.turn_ms = now_ms;
                // 일이 시작됐다(또는 승인했다) — 그 앞에 친 것은 그 일로 갔다. `모름 → 도는 중` 은 앱을 켜서 안 것일 뿐이다.
                if (!self.busy or before == .blocked) self.draft = .{};
            },
            .blocked => self.stop_ms = now_ms,
            .idle => if (self.busy) {
                self.stop_ms = now_ms;
            },
            .unknown => {},
        }
        switch (after) {
            .running, .blocked => {
                self.settled = false;
                self.unread = false;
                self.busy = true;
                self.tell = after == .blocked and !watching;
            },
            // 일하다 멈춘 때만이다 — 앱을 켜서 처음 상태를 알게 된 것(unknown → idle)은 새 소식이 아니다.
            .idle => {
                if (self.busy and !watching) {
                    self.unread = true;
                    self.settled = false;
                }
                if (self.busy) self.tell = !watching or self.errand;
                self.busy = false;
            },
            .unknown => {},
        }
    }
};

/// workspace 파일의 `task="<글자들>:<제목>"`. 모르는 글자는 건너뛴다(뒤에 더해도 옛 판이 읽는다).
pub const Saved = struct {
    unread: bool = false,
    busy: bool = false,
    settled: bool = false,
    launched: bool = false,
    provider: Runner = .none,
    prompted: bool = false,
    ran: bool = false,
    worked: bool = false,
    chief: bool = false,
    errand: bool = false,
    tell: bool = false,
    draft: bool = false,
    since_ms: i64 = 0,
    title: []const u8 = "",

    const letters = "ubslcxprwhetd";
    pub const Flags = [letters.len + 1 + 20]u8;
    pub fn flags(self: Saved, buf: *Flags) []const u8 {
        var n: usize = 0;
        const on_list = [letters.len]bool{ self.unread, self.busy, self.settled, self.launched, self.provider == .claude, self.provider == .codex, self.prompted, self.ran, self.worked, self.chief, self.errand, self.tell, self.draft };
        for (on_list, letters) |on, c| if (on) {
            buf[n] = c;
            n += 1;
        };
        // `@<때>` — 글자들 뒤에 붙인다. 옛 판은 모르는 글자로 보고 건너뛴다.
        if (self.since_ms > 0) if (std.fmt.bufPrint(buf[n..], "@{d}", .{self.since_ms})) |stamp| {
            n += stamp.len;
        } else |_| {};
        return buf[0..n];
    }
    pub fn parse(value: []const u8) ?Saved {
        const colon = std.mem.indexOfScalar(u8, value, ':') orelse return null;
        const has = struct {
            fn f(set: []const u8, c: u8) bool {
                return std.mem.indexOfScalar(u8, set, c) != null;
            }
        }.f;
        const at = std.mem.indexOfScalar(u8, value[0..colon], '@') orelse colon;
        const set = value[0..at];
        const stamp = if (at < colon) std.fmt.parseInt(i64, value[at + 1 .. colon], 10) catch 0 else 0;
        return .{ .unread = has(set, 'u'), .busy = has(set, 'b'), .settled = has(set, 's'), .launched = has(set, 'l'), .provider = if (has(set, 'c')) .claude else if (has(set, 'x')) .codex else .none, .prompted = has(set, 'p'), .ran = has(set, 'r'), .worked = has(set, 'w'), .chief = has(set, 'h'), .errand = has(set, 'e'), .tell = has(set, 't'), .draft = has(set, 'd'), .since_ms = @max(stamp, 0), .title = value[colon + 1 ..] };
    }
};

pub fn need(state: State, asks: bool, meta: *const Meta) Need {
    if (state == .blocked) return .blocked;
    if (meta.settled) return .none;
    if (state == .idle and asks) return .asked;
    if (meta.unread) return .unread;
    return .none;
}

/// UTF-8 한가운데서 자르지 않는 길이.
pub fn clampLen(text: []const u8, max: usize) usize {
    if (text.len <= max) return text.len;
    var n = max;
    while (n > 0 and (text[n] & 0xC0) == 0x80) n -= 1;
    return n;
}

const filler_words = [_][]const u8{
    "네",
    "넵",
    "넹",
    "예",
    "응",
    "어",
    "ㅇㅇ",
    "좋아요",
    "좋습니다",
    "계속",
    "진행",
    "진행해주세요",
    "계속진행해주세요",
    "진행해주시죠",
    "진행해줘",
    "계속해줘",
    "계속해주세요",
    "해주세요",
    "그렇게해주세요",
    "그대로진행해주세요",
    "아뇨",
    "아니요",
    "끝나면올리고진행해주세요",
    "ok",
    "okay",
    "yes",
    "y",
    "no",
    "n",
    "continue",
    "goon",
    "goahead",
    "proceed",
    "sure",
};

/// 지시라기보다 맞장구인가. 제목으로 쓰면 목록이 모두 「네 계속 진행해주세요」 가 된다.
pub fn isFiller(prompt: []const u8) bool {
    const text = std.mem.trim(u8, prompt, " \t\r\n.!~?,");
    if (text.len == 0) return true;
    if (text[0] == '/' or text[0] == '<') return true; // 슬래시 명령·자동 입력
    if (text.len > 72) return false;
    // 빈칸·기호를 뺀 글이 맞장구 낱말들로만 이루어졌나.
    var buf: [72]u8 = undefined;
    var n: usize = 0;
    for (text) |c| switch (c) {
        ' ', '\t', '.', ',', '!', '~', '\n', '\r', '\'' => {},
        else => {
            buf[n] = std.ascii.toLower(c);
            n += 1;
        },
    };
    var rest: []const u8 = buf[0..n];
    outer: while (rest.len > 0) {
        var best: usize = 0;
        for (filler_words) |w| {
            if (w.len > best and std.mem.startsWith(u8, rest, w)) best = w.len;
        }
        if (best == 0) return false;
        rest = rest[best..];
        continue :outer;
    }
    return true;
}

fn stripMarkup(line: []const u8) []const u8 {
    return std.mem.trim(u8, line, " \t\r*_`#>");
}

fn isListItem(line: []const u8) bool {
    const t = std.mem.trimStart(u8, line, " \t");
    if (t.len == 0) return false;
    if ((t[0] == '-' or t[0] == '*' or t[0] == '+' or t[0] == '|') and t.len > 1 and (t[1] == ' ' or t[0] == '|')) return true;
    if (std.mem.startsWith(u8, t, "•")) return true;
    var i: usize = 0;
    while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
    return i > 0 and i < t.len and (t[i] == '.' or t[i] == ')');
}

fn endsWithQuestion(line: []const u8) bool {
    const t = std.mem.trimEnd(u8, line, " \t\r*_`\"')]」』”’");
    if (t.len == 0) return false;
    if (std.mem.endsWith(u8, t, "?") or std.mem.endsWith(u8, t, "？")) return true;
    const bare = std.mem.trimEnd(u8, t, ".…");
    for ([_][]const u8{ "까요", "을까", "볼까", "할까", "인가요", "나요" }) |tail| {
        if (std.mem.endsWith(u8, bare, tail)) return true;
    }
    return false;
}

/// 답의 **마지막 문장이 사용자에게 묻는 것**이면 그 줄(호출자 버퍼), 아니면 "".
///
/// 끝에서부터 빈 줄·목록·코드 울타리를 건너뛰고 처음 만나는 글줄이 정한다 — 「A 로 할까요?」 뒤에 고를 것들을 목록으로
/// 적거나 출처 목록을 붙이는 답이 흔하다. 글줄이 질문이 아니면 그 위의 질문은 보지 않는다(이미 스스로 답했거나 지나간 말이다).
pub fn askLine(text: []const u8, buf: []u8) []const u8 {
    var it = std.mem.splitBackwardsScalar(u8, text, '\n');
    var seen: usize = 0;
    var fenced = false;
    while (it.next()) |raw| {
        seen += 1;
        if (seen > 60) return "";
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "```")) {
            fenced = !fenced;
            continue;
        }
        if (fenced or line.len == 0) continue;
        if (isListItem(line)) {
            // 목록 줄 자체가 질문이면(「- A 로 갈까요?」) 그것이 묻는 말이다.
            if (endsWithQuestion(line) and seen <= 3) return copyAsk(line, buf);
            continue;
        }
        const bare = stripMarkup(line);
        if (std.mem.endsWith(u8, bare, ":")) continue; // 「출처:」 같은 목록 머리
        return if (endsWithQuestion(line)) copyAsk(line, buf) else "";
    }
    return "";
}

/// 표시할 질문만 남긴다: 꾸밈 기호를 걷고, 길면 **마지막 문장**을 남긴다(앞이 아니라 묻는 말이 뒤에 있다).
fn copyAsk(line: []const u8, buf: []u8) []const u8 {
    var t = stripMarkup(line);
    if (isListItem(t)) t = std.mem.trim(u8, t[if (std.mem.indexOfScalar(u8, t, ' ')) |i| i else 0..], " ");
    if (t.len > buf.len) {
        const from = t.len - buf.len;
        var cut = from;
        while (cut < t.len and (t[cut] & 0xC0) == 0x80) cut += 1;
        // 문장 경계가 있으면 거기부터.
        if (std.mem.indexOfAny(u8, t[cut..], ".?!")) |i| {
            if (i + 1 < t.len - cut - 1) cut += i + 1;
        }
        t = std.mem.trim(u8, t[cut..], " ");
    }
    var n: usize = 0;
    for (t) |c| {
        if (c == '`' or c == '*') continue;
        if (n >= buf.len) break;
        buf[n] = c;
        n += 1;
    }
    return buf[0..n];
}

/// 목록에 놓을 작업 하나. 순서는 호출자가 준 그대로가 기본 자리다.
pub const Item = struct {
    /// 터미널 id — 「답 필요」 묶음을 붙들 때의 열쇠.
    key: u64,
    /// 묶음 이름(프로젝트). 같은 글이면 같은 묶음이다.
    project: []const u8,
    need: Need = .none,
    settled: bool = false,
    /// 이 프로젝트의 총괄 대화 — 상태가 어떻든 묶음의 맨 위에 붙박인다.
    chief: bool = false,
    /// 멈춘 때(ms). 「새 결과」는 최근 것이 위다.
    since: i64 = 0,
};

/// 포인터가 목록 위에 있는 동안 붙드는 두 묶음의 열쇠들 — 보이던 차례 그대로.
pub const Held = struct { answers: []const u64 = &.{}, fresh: []const u64 = &.{} };

pub const Line = union(enum) {
    /// 「답 필요 N」
    answers: usize,
    /// 「새 결과 N」
    fresh: usize,
    /// 프로젝트 머리.
    project: []const u8,
    /// 「치운 작업 N」
    settled: usize,
    /// 입력 배열의 자리.
    task: usize,
};

/// 줄 순서를 정한다.
///
/// - 「답 필요」와 「새 결과」(안 본 사이에 끝난 것, 최근 것부터)만 위로 올린다. 나머지는 **받은 순서**(탭·pane·터미널 순)라 상태가 바뀌어도
///   자리를 옮기지 않는다 — 누르려던 줄이 도망가지 않게(사이드바 목록의 옛 결정 그대로).
/// - 총괄 대화는 위로 올리지도 치우지도 않는다 — 그 프로젝트의 첫 줄이 제자리다. 소식이 있을 때마다 위로 가면 같은 일이 두 번 뜬다.
/// - `held` 가 있으면 두 묶음을 그대로 둔다(포인터가 목록 위에 있다). 열어 본 결과도 포인터가 떠날 때까지 제자리에 남는다.
pub fn arrange(a: std.mem.Allocator, items: []const Item, held: ?Held, show_settled: bool) ![]Line {
    var out: std.ArrayList(Line) = .empty;
    const up = try a.alloc(bool, items.len);
    @memset(up, false);
    var answers: std.ArrayList(usize) = .empty;
    var fresh: std.ArrayList(usize) = .empty;
    if (held) |kept| {
        for ([_][]const u64{ kept.answers, kept.fresh }, [_]*std.ArrayList(usize){ &answers, &fresh }) |keys, list| for (keys) |key| {
            for (items, 0..) |item, i| if (item.key == key) try list.append(a, i);
        };
    } else {
        for (items, 0..) |item, i| if (item.chief) continue else if (item.need.answers()) try answers.append(a, i) else if (item.need == .unread) try fresh.append(a, i);
        std.mem.sort(usize, fresh.items, items, struct {
            fn newer(all: []const Item, x: usize, y: usize) bool {
                return all[x].since > all[y].since; // 같은 때면 받은 순서(안정 정렬)
            }
        }.newer);
    }
    for ([_][]const usize{ answers.items, fresh.items }) |list| for (list) |i| {
        up[i] = true;
    };
    if (answers.items.len > 0) try out.append(a, .{ .answers = answers.items.len });
    for (answers.items) |i| try out.append(a, .{ .task = i });
    if (fresh.items.len > 0) try out.append(a, .{ .fresh = fresh.items.len });
    for (fresh.items) |i| try out.append(a, .{ .task = i });
    var settled: usize = 0;
    for (items, up) |item, risen| settled += @intFromBool(item.settled and !risen and !item.chief);
    for (items, 0..) |item, i| {
        if (up[i] or (item.settled and !item.chief)) continue;
        // 이 프로젝트를 이미 냈으면 건너뛴다(처음 나온 자리에 한 묶음으로).
        const first = for (items[0..i], 0..) |prev, j| {
            if (!up[j] and (!prev.settled or prev.chief) and std.mem.eql(u8, prev.project, item.project)) break false;
        } else true;
        if (!first) continue;
        try out.append(a, .{ .project = item.project });
        for ([_]bool{ true, false }) |chief| for (items[i..], i..) |other, k| {
            if (other.chief == chief and !up[k] and (!other.settled or chief) and std.mem.eql(u8, other.project, item.project)) try out.append(a, .{ .task = k });
        };
    }
    if (settled > 0) {
        try out.append(a, .{ .settled = settled });
        if (show_settled) for (items, 0..) |item, i| {
            if (item.settled and !up[i] and !item.chief) try out.append(a, .{ .task = i });
        };
    }
    return out.toOwnedSlice(a);
}

/// 「다음 답할 작업」 — `current` 다음부터 한 바퀴. 답 필요가 하나라도 있으면 그중에서(총괄은 맨 나중 — 그 질문은 대개 작업의 것을 옮긴
/// 말이다), 없으면 안 본 결과 가운데 가장 최근 것이다.
pub fn nextWaiting(items: []const Item, current: ?u64) ?usize {
    if (items.len == 0) return null;
    const start = for (items, 0..) |item, i| {
        if (current != null and item.key == current.?) break i;
    } else items.len - 1;
    var newest: ?usize = null;
    for ([_]enum { task, chief, unread }{ .task, .chief, .unread }) |pass| {
        const answers = pass != .unread;
        for (1..items.len + 1) |step| {
            const i = (start + step) % items.len;
            const wanted = if (answers) items[i].need.answers() and items[i].chief == (pass == .chief) else items[i].need == .unread;
            // 지금 보고 있는 것만 남았으면 옮길 곳이 없다.
            if (!wanted or (current != null and items[i].key == current.?)) continue;
            if (answers) return i;
            if (newest == null or items[i].since > items[newest.?].since) newest = i;
        }
    }
    return newest;
}

test "task board: 마지막 글이 질문이면 그 줄을, 아니면 빈 글을 낸다" {
    var buf: [max_ask_bytes]u8 = undefined;
    try testing.expectEqualStrings("A로 할까요?", askLine("고쳤습니다.\n\nA로 할까요?", &buf));
    try testing.expectEqualStrings("어느 쪽으로 할까요?", askLine("**어느 쪽으로 할까요?**\n\n- 첫째\n- 둘째\n", &buf));
    try testing.expectEqualStrings("진행할까요?", askLine("진행할까요?\n\nSources:\n- [a](b)\n", &buf));
    try testing.expectEqualStrings("Should I push it?", askLine("Done.\nShould I push it?", &buf));
    try testing.expectEqualStrings("이대로 갈까요", askLine("이대로 갈까요.", &buf)[0.."이대로 갈까요".len]);
    try testing.expectEqualStrings("", askLine("왜 그럴까요? 원인은 캐시입니다.\n고쳐서 올렸습니다.", &buf));
    try testing.expectEqualStrings("", askLine("", &buf));
    try testing.expectEqualStrings("", askLine("끝났습니다.\n```\nwhat?\n```", &buf));
    // 긴 줄은 묻는 뒤쪽이 남고 글자가 깨지지 않는다.
    var long: [200 * 3 + 64]u8 = undefined;
    for (0..200) |i| @memcpy(long[i * 3 ..][0..3], "가");
    const tail = ". 그래서 이렇게 할까요?";
    @memcpy(long[600..][0..tail.len], tail);
    const got = askLine(long[0 .. 600 + tail.len], &buf);
    try testing.expect(std.unicode.utf8ValidateSlice(got) and std.mem.endsWith(u8, got, "이렇게 할까요?"));
}

test "task board: 맞장구는 제목이 되지 않는다" {
    for ([_][]const u8{ "네 계속 진행해주세요", "넵 끝나면 올리고 진행해주세요", "네", "ok", "Yes, go ahead.", "/clear", "" }) |t| try testing.expect(isFiller(t));
    for ([_][]const u8{ "로그인 오류 고쳐줘", "네 그런데 버튼 색을 바꿔주세요", "예약 화면 만들기", "notes 정리" }) |t| try testing.expect(!isFiller(t));
    var meta: Meta = .{};
    meta.notePrompt("로그인 오류 고쳐줘");
    meta.notePrompt("네 계속 진행해주세요");
    try testing.expectEqualStrings("로그인 오류 고쳐줘", meta.title());
    var wide: [300]u8 = undefined;
    for (0..100) |i| @memcpy(wide[i * 3 ..][0..3], "가");
    meta.setTitle(&wide);
    try testing.expect(std.unicode.utf8ValidateSlice(meta.title()));
}

test "task board: 안 본 결과와 치움은 상태가 바뀔 때만 움직인다" {
    var m: Meta = .{};
    m.onTransition(.unknown, .idle, false, 1000);
    try testing.expect(!m.unread); // 앱을 켰을 뿐이다
    m.onTransition(.idle, .running, false, 1000);
    m.onTransition(.running, .idle, true, 1000);
    try testing.expect(!m.unread); // 보고 있었다
    m.onTransition(.idle, .running, false, 1000);
    m.onTransition(.running, .unknown, false, 1000);
    m.onTransition(.unknown, .idle, false, 1000); // 멈추기 전에 「모름」을 거쳐도 놓치지 않는다
    try testing.expect(m.unread and need(.idle, false, &m) == .unread and need(.idle, true, &m) == .asked);
    m.settled = true;
    try testing.expectEqual(Need.none, need(.idle, true, &m));
    try testing.expectEqual(Need.blocked, need(.blocked, false, &m)); // 치웠어도 멈춰서 기다리면 보인다
    m.onTransition(.idle, .running, false, 1000);
    try testing.expect(!m.settled and !m.unread);
}

test "task board: 시간은 시작한 때와 멈춘 때부터 센다" {
    var m: Meta = .{};
    m.onTransition(.idle, .running, true, 1000);
    m.onTransition(.running, .blocked, true, 5000);
    try testing.expectEqual(@as(i64, 5000), m.since(false)); // 얼마나 기다렸나
    m.onTransition(.blocked, .running, true, 6000);
    m.onTransition(.running, .unknown, true, 7000);
    m.onTransition(.unknown, .running, true, 8000);
    try testing.expectEqual(@as(i64, 1000), m.since(true)); // 승인을 받고 이어 가도 같은 일이다
    m.onTransition(.running, .idle, true, 9000);
    m.onTransition(.idle, .unknown, true, 9500);
    m.onTransition(.unknown, .idle, true, 20_000); // 화면을 다시 읽은 것은 새로 멈춘 것이 아니다
    try testing.expectEqual(@as(i64, 9000), m.since(false));
    m.onTransition(.idle, .running, true, 30_000);
    try testing.expectEqual(@as(i64, 30_000), m.since(true));
}

test "task board: 앱을 꺼 둔 사이에 끝난 일은 다시 켰을 때 안 본 결과가 된다" {
    var before: Meta = .{ .launched = true, .provider = .codex, .prompted = true, .ran = true };
    before.setTitle("로그인: 고치기");
    before.onTransition(.unknown, .running, false, 1000);
    var buf: Saved.Flags = undefined;
    const kept = before.saved().?;
    try testing.expectEqualStrings("blxprw@1000", kept.flags(&buf));
    var line: [64]u8 = undefined;
    const back = Saved.parse(try std.fmt.bufPrint(&line, "{s}:{s}", .{ kept.flags(&buf), kept.title })).?;
    var after: Meta = .{};
    after.restore(back);
    try testing.expectEqualStrings("로그인: 고치기", after.title());
    try testing.expectEqual(@as(i64, 1000), after.since(true)); // 시작한 때도 이어진다
    after.onTransition(.unknown, .idle, false, 9000); // 다시 켜서 처음 읽은 상태
    try testing.expect(after.unread and after.launched and !after.busy);
    try testing.expect(after.provider == .codex and after.prompted and after.ran and after.worked);
    try testing.expect((Meta{}).saved() == null and Saved.parse("bl") == null and Saved.parse("zu:").?.unread);
}

test "task board: 답 필요와 새 결과만 위로 오고 나머지는 자리를 지킨다" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var items = [_]Item{
        .{ .key = 1, .project = "maru" },
        .{ .key = 2, .project = "shop", .need = .unread, .since = 10 },
        .{ .key = 3, .project = "maru", .need = .asked },
        .{ .key = 4, .project = "maru", .settled = true },
        .{ .key = 5, .project = "maru" },
        .{ .key = 6, .project = "maru", .need = .unread, .since = 20 },
        .{ .key = 7, .project = "shop" },
    };
    const lines = try arrange(a, &items, null, false);
    // 새 결과는 최근에 끝난 것부터다.
    const want = [_]Line{ .{ .answers = 1 }, .{ .task = 2 }, .{ .fresh = 2 }, .{ .task = 5 }, .{ .task = 1 }, .{ .project = "maru" }, .{ .task = 0 }, .{ .task = 4 }, .{ .project = "shop" }, .{ .task = 6 }, .{ .settled = 1 } };
    try testing.expectEqual(want.len, lines.len);
    for (want, lines) |w, l| try testing.expectEqualDeep(w, l);
    // 목록 위에 포인터가 있는 동안에는 새로 기다리는 작업이 생겨도, 결과를 열어 봐도 줄이 움직이지 않는다.
    items[0].need = .blocked;
    items[5].need = .none;
    const held = try arrange(a, &items, .{ .answers = &.{3}, .fresh = &.{ 6, 2 } }, true);
    for (want[0..5], held[0..5]) |w, l| try testing.expectEqualDeep(w, l);
    try testing.expectEqual(@as(usize, 3), held[held.len - 1].task);
}

test "task board: 다음 작업은 답 필요가 먼저이고 한 바퀴 돈다" {
    const items = [_]Item{
        .{ .key = 1, .project = "p", .need = .unread },
        .{ .key = 2, .project = "p", .need = .asked },
        .{ .key = 3, .project = "p" },
        .{ .key = 4, .project = "p", .need = .blocked },
    };
    try testing.expectEqual(@as(?usize, 3), nextWaiting(&items, 2));
    try testing.expectEqual(@as(?usize, 1), nextWaiting(&items, 4));
    try testing.expectEqual(@as(?usize, 0), nextWaiting(items[0..1], null));
    try testing.expectEqual(@as(?usize, 0), nextWaiting(&.{ items[0], items[2] }, 3));
    try testing.expectEqual(@as(?usize, null), nextWaiting(items[1..2], 2));
    // 안 본 결과뿐이면 가장 최근에 끝난 것이다.
    const done = [_]Item{ .{ .key = 1, .project = "p", .need = .unread, .since = 5 }, .{ .key = 2, .project = "p", .need = .unread, .since = 9 }, .{ .key = 3, .project = "p", .need = .unread, .since = 7 } };
    try testing.expectEqual(@as(?usize, 1), nextWaiting(&done, null));
    try testing.expectEqual(@as(?usize, 2), nextWaiting(&done, 2));
    try testing.expectEqual(@as(?usize, null), nextWaiting(&.{}, null));
}

test "task board: 총괄은 묶음의 첫 줄에 붙박이고, 답할 것은 작업부터 간다" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const items = [_]Item{
        .{ .key = 1, .project = "shop" },
        .{ .key = 2, .project = "shop", .need = .asked },
        .{ .key = 3, .project = "shop", .need = .asked, .chief = true, .settled = true },
        .{ .key = 4, .project = "maru", .need = .unread, .chief = true },
    };
    const lines = try arrange(a, &items, null, true);
    const want = [_]Line{ .{ .answers = 1 }, .{ .task = 1 }, .{ .project = "shop" }, .{ .task = 2 }, .{ .task = 0 }, .{ .project = "maru" }, .{ .task = 3 } };
    try testing.expectEqualDeep(@as([]const Line, &want), lines);
    try testing.expectEqual(@as(?usize, 1), nextWaiting(&items, 1));
    try testing.expectEqual(@as(?usize, 2), nextWaiting(&items, 2)); // 작업의 질문을 보고 있으면 총괄의 것
    try testing.expectEqual(@as(?usize, 3), nextWaiting(&.{ items[0], items[3] }, null).? + 2);
}

test "task board: 안 보는 사이에 멈춘 것만 총괄에게 알리고, 총괄이 시킨 일은 보고 있었어도 알린다" {
    var m: Meta = .{};
    m.onTransition(.idle, .running, false, 1);
    m.draft.typed("다음 말");
    m.onTransition(.running, .idle, true, 2);
    try testing.expect(!m.tell and !m.draft.empty()); // 도는 동안 쓴 글은 남아 있다
    m.onTransition(.idle, .running, true, 3);
    try testing.expect(m.draft.empty());
    m.onTransition(.running, .blocked, false, 4);
    try testing.expect(m.tell);
    m.onTransition(.blocked, .running, false, 5);
    try testing.expect(!m.tell);
    m.errand = true;
    m.onTransition(.running, .idle, true, 6);
    try testing.expect(m.tell and !m.unread);

    var buf: Saved.Flags = undefined;
    var line: [64]u8 = undefined;
    m.chief = true;
    m.draft.typed("쓰던 글");
    const text = try std.fmt.bufPrint(&line, "{s}:제목", .{m.saved().?.flags(&buf)});
    var back: Meta = .{};
    back.restore(Saved.parse(text).?);
    try testing.expect(back.chief and back.errand and back.tell and !back.draft.empty());
    back.onTransition(.unknown, .idle, false, 7);
    try testing.expect(!back.draft.empty()); // 앱을 켜서 안 것은 새 일이 아니다
}
