//! 바뀐 파일의 비교를 **대화를 덮지 않고** 연다(docs/task-list.md 「결과와 합치기」).
//!
//! AI 의 대화가 있는 탭에서는 그 칸을 갈라 비교를 위에(아주 넓으면 오른쪽에) 두고, 키보드는 대화에 남긴다 — 비교를 보면서 바로 고칠 점을
//! 말하기 위해서다. 다음 파일은 같은 자리를 바꿔 쓴다(`Entry.peek`). 대화가 없는 탭은 지금까지대로 탭 하나씩이다.

const std = @import("std");
const maru = @import("maru");
const app_session_mod = @import("../app_session.zig");
const layout_math = app_session_mod.layout_math;
const pane_ops = @import("pane.zig");
const tab_ops = @import("tab.zig");
const term_ops = @import("term.zig");
const task_merge = @import("task_merge.zig");
const editor_ops = @import("editor/mod.zig");
const git_ops = @import("git.zig");
const agent_selection = maru.session.agent_selection;
const context_menu = maru.chrome.components.context_menu;

const AppSession = app_session_mod.AppSession;
const Pane = app_session_mod.Pane;
const Tab = app_session_mod.Tab;
const Term = app_session_mod.Term;
const Opened = AppSession.FileOpenResult;

/// 좌우 비교는 폭을 많이 쓴다 — 나눈 뒤에도 한쪽이 이만큼은 되어야 옆에 둔다.
const beside_cols = 170;
/// 위아래로 나눌 만한 줄 수. 모자라면 나누지 않고 탭으로 연다.
const stacked_rows = 30;

pub fn zoneFor(cols: u32, rows: u32) ?layout_math.PaneDropZone {
    if (cols >= beside_cols) return .right;
    return if (rows >= stacked_rows) .top else null;
}

const Place = struct { pane: *Pane, index: usize };

fn placeOf(tab: *Tab, term: *const Term) ?Place {
    for (tab.panes.items) |pane| for (pane.terms.items, 0..) |t, index| if (t == term) return .{ .pane = pane, .index = index };
    return null;
}

fn hasTalk(tab: *Tab) bool {
    for (tab.panes.items) |pane| for (pane.terms.items) |term| if (task_merge.hasAgent(term)) return true;
    return false;
}

/// 다음 비교가 대신 쓸 자리. 저장하지 않은 것이 있으면 건드리지 않는다.
fn peekIn(tab: *Tab) ?*Term {
    for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        const entry = term.file_entry orelse continue;
        if (entry.kind == .diff and entry.peek and !entry.dirty and !entry.dirty_sync_pending) return term;
    };
    return null;
}

/// 새 비교를 연다.
pub fn open(self: *AppSession, path: []const u8) !Opened {
    if (self.tabs.items.len == 0 or !hasTalk(tab_ops.activeTab(self))) return pane_ops.openFileTermInActivePane(self, path, .diff);
    const tab = tab_ops.activeTab(self);
    const from = tab.activePane();
    const talk = from.activeTerm();
    if (peekIn(tab)) |old| {
        const spot = placeOf(tab, old).?;
        if (spot.pane == from or pane_ops.focusPaneByPtr(self, spot.pane)) {
            defer if (spot.pane != from) {
                _ = pane_ops.focusPaneByPtr(self, from);
            };
            const opened = try pane_ops.openFileTermInActivePane(self, path, .diff);
            keepPeek(opened.term);
            // 새 것이 선 뒤에 옛 것을 닫는다 — 여는 데 실패하면 보던 것이 남고, 칸도 비었다가 다시 생기지 않는다.
            if (placeOf(tab, old)) |at| term_ops.closeTermAt(self, self.app_window.active_tab, at.pane, at.index);
            return opened;
        }
    }
    const zone = if (task_merge.hasAgent(talk)) zoneOf(self, from) else null;
    const opened = try pane_ops.openFileTermInActivePane(self, path, .diff);
    keepPeek(opened.term);
    const at = placeOf(tab, opened.term) orelse return opened;
    pane_ops.moveTermToNewSplit(self, at.pane, at.index, from, zone orelse return opened);
    if (placeOf(tab, talk)) |back| back.pane.active_term = back.index;
    _ = pane_ops.focusPaneByPtr(self, from);
    self.workspaceChanged(.topology);
    return opened;
}

/// 이미 열린 비교를 보인다. 지금 대화와 나란히 서 있으면 키보드는 대화에 둔다 — 같은 파일을 두 번 눌렀다고 자리가 옮겨 가지 않는다.
pub fn show(self: *AppSession, term: *Term) void {
    const tab = tab_ops.activeTab(self);
    const from = tab.activePane();
    _ = self.activateExistingFileTerm(term);
    const spot = placeOf(tab, term) orelse return;
    if (tab_ops.activeTab(self) == tab and spot.pane != from and task_merge.hasAgent(from.activeTerm())) _ = pane_ops.focusPaneByPtr(self, from);
}

/// 그 터미널을 닫으면 곁의 비교만 남는가 — 그러면 비교부터 거둔다. 주인 없는 비교 칸이 워크스페이스로 남지 않게.
pub fn closeWith(self: *AppSession, tab_index: usize, closing: ?*const Term) void {
    const tab = self.tabs.items[tab_index];
    for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        if (term == closing) continue;
        const entry = term.file_entry orelse return;
        if (entry.kind != .diff or !entry.peek or entry.dirty or entry.dirty_sync_pending) return;
    };
    drop(self, tab_index);
}

// 비교 화면은 임시 편집기다. 파일 내용과 diff 표면을 직렬화하지 않고,
// 작업 터미널과 같은 worktree 에 속한 비교의 기준점과 파일 이름만 저장한다.
const Saved = struct {
    repo: []const u8,
    rel: []const u8,
    orig: []const u8,
    oid: []const u8,

    fn valid(v: Saved) bool {
        if (!std.fs.path.isAbsolute(v.repo) or !maru.session.repo_path.isSafeRelative(v.rel)) return false;
        if (v.orig.len > 0 and !maru.session.repo_path.isSafeRelative(v.orig)) return false;
        if (v.oid.len != 40 and v.oid.len != 64) return false;
        for (v.oid) |c| if (!std.ascii.isHex(c)) return false;
        return true;
    }
};

pub fn capture(self: *AppSession, a: std.mem.Allocator, tab: *Tab, term: *Term) ![]const u8 {
    if (term.rt.pending_review.len > 0) return a.dupe(u8, term.rt.pending_review);
    if (!task_merge.hasAgent(term) or app_session_mod.termCwdIsRemote(term)) return "";
    const entry = (peekIn(tab) orelse return "").file_entry.?;
    if (entry.diff_base != .task or entry.diff_remote_dest.len != 0) return "";
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const repo = @import("task_launch.zig").taskFolder(self, term, &buf) orelse return "";
    if (!std.mem.eql(u8, repo, entry.diff_repo)) return "";
    const v = Saved{ .repo = repo, .rel = entry.diff_rel_path, .orig = entry.diff_orig_rel_path, .oid = entry.diff_commit_oid };
    if (!v.valid()) return "";
    return std.json.Stringify.valueAlloc(a, v, .{});
}

/// 가려진 워크스페이스를 억지로 활성화하지 않는다. 사용자가 그 탭으로 돌아왔을 때 한 번만 읽는다.
pub fn restore(self: *AppSession) void {
    if (!self.surface_initialized or self.tabs.items.len == 0 or self.tabsBlocked()) return;
    const tab = tab_ops.activeTab(self);
    const term = tab.activeTerm();
    if (term.rt.pending_review.len == 0 or !task_merge.hasAgent(term) or app_session_mod.termCwdIsRemote(term)) return;
    if (app_session_mod.monotonicMs() < term.rt.review_check_ms) return;
    term.rt.review_check_ms = app_session_mod.monotonicMs() + 1000;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const repo = @import("task_launch.zig").taskFolder(self, term, &buf) orelse return;
    const text = term.rt.pending_review;
    term.rt.pending_review = "";
    defer self.allocator.free(text);
    if (peekIn(tab) != null) return;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = std.json.parseFromSliceLeaky(Saved, a, text, .{}) catch return;
    if (!v.valid() or !std.mem.eql(u8, v.repo, repo)) return;
    const abs = std.fmt.allocPrint(a, "{s}/{s}", .{ repo, v.rel }) catch return;
    if (git_ops.diffTermForCommit(self, abs, .task, v.oid) != null) return;
    git_ops.openRevDiffTerm(self, .task, repo, abs, v.rel, if (v.orig.len > 0) v.orig else null, v.oid);
}

/// tick 이 부른다. 셸이 스스로 끝나면(`exit`) 닫기를 거치지 않아 비교만 남는다 — 그것도 거둔다. 마지막 탭이면 두는 까닭은 창이 함께 닫혀서다.
pub fn pump(self: *AppSession) void {
    var i = self.tabs.items.len;
    while (i > 0) {
        i -= 1;
        if (i < self.tabs.items.len and !@import("service_view.zig").lastWorkspace(self, i)) closeWith(self, i, null);
    }
    restore(self);
    pumpOffer(self);
}

fn drop(self: *AppSession, tab_index: usize) void {
    const tab = self.tabs.items[tab_index];
    var left: usize = 0;
    for (tab.panes.items) |pane| left += pane.terms.items.len;
    while (peekIn(tab)) |peek| : (left -= 1) {
        const at = placeOf(tab, peek).?;
        term_ops.closeTermAt(self, tab_index, at.pane, at.index);
        if (left == 1) return; // 마지막 것이었다 — 탭도 사라졌다
    }
}

fn keepPeek(term: *Term) void {
    if (term.file_entry) |entry| entry.peek = true;
}

fn zoneOf(self: *AppSession, pane: *Pane) ?layout_math.PaneDropZone {
    var rects: std.ArrayList(app_session_mod.PaneTree.LeafRect) = .empty;
    defer rects.deinit(self.allocator);
    tab_ops.activeTabLeafRects(self, self.allocator, self.termRect(), &rects) catch return null;
    for (rects.items) |leaf| {
        if (leaf.leaf != pane) continue;
        const rect = pane_ops.paneTermRect(self, leaf.rect);
        const grid = layout_math.gridFromRectPx(self.cell_width_px, self.cell_height_px, rect.w, rect.h);
        return zoneFor(grid.cols, grid.rows);
    }
    return null;
}

// ── 고른 줄을 대화에 넣기 ──
//
// 비교에서 줄을 고르면 그 아래에 「대화에 넣기」 상자가 뜬다. 상자는 편집기의 보내기 상자(`send_helper`)를 빌리고, 무엇을 어디로 보내는지만
// 여기서 정한다(docs/send-selection-to-agent.md 「비교 뷰」). 보내기만 하고 Enter 는 사용자가 친다.

/// 마지막으로 본 선택. 바뀔 때만 상자를 새로 띄운다 — 내린 상자가 다시 뜨지 않게.
pub const Offer = struct { surface: u64 = 0, side: editor_ops.DiffSide = .right, from: usize = 0, to: usize = 0 };

const Picked = struct {
    offer: Offer,
    term: *Term,
    talk: *Term,
    first_line: u32,
    last_line: u32,
};

/// 보낼 수 있는 선택 — 지금 누르고 있는 비교에서 고른 줄이 있고, 같은 탭의 AI 가 글을 받을 수 있다.
fn picked(self: *AppSession) ?Picked {
    if (self.tabs.items.len == 0) return null;
    const tab = tab_ops.activeTab(self);
    const term = tab.activePane().activeTerm();
    if (term.kind != .editor) return null;
    const st = term.rt.editor_diff orelse return null;
    const sel = term.rt.editor_diff_selection orelse return null;
    if (st.view != .compare or sel.sel.isEmpty()) return null;
    // 승인을 기다리는 AI 에게 넣으면 글자가 그 답이 된다.
    const talk = outer: for (tab.panes.items) |pane| {
        for (pane.terms.items) |other| if (other.agent_kind != .none and other.agent_state != .blocked) break :outer other;
    } else return null;
    const lo = sel.sel.start();
    const hi = sel.sel.end();
    // 줄 끝까지 끌면 다음 줄 맨 앞에 선다 — 그 줄은 고른 것이 아니다.
    const to = if (hi.byte == 0 and hi.row > lo.row) hi.row - 1 else hi.row;
    const numbers = if (sel.side == .right) st.right_numbers else st.left_numbers;
    if (to >= numbers.len) return null;
    var first: ?u32 = null;
    var last: u32 = 0;
    for (numbers[lo.row .. to + 1]) |number| if (number) |n| { // 짝을 맞추려고 넣은 빈 줄은 번호가 없다
        if (first == null) first = n;
        last = n;
    };
    return .{
        .offer = .{ .surface = term.surface.id, .side = sel.side, .from = lo.row, .to = to },
        .term = term,
        .talk = talk,
        .first_line = first orelse return null,
        .last_line = last,
    };
}

/// tick 이 부른다. 고르기를 마치면 상자를 띄운다(끄는 동안에는 기다린다).
pub fn pumpOffer(self: *AppSession) void {
    if (self.pointerGestureIs(.editor_diff_selection_drag)) return;
    const found = picked(self);
    const now: Offer = if (found) |p| p.offer else .{};
    if (std.meta.eql(now, self.review_offer)) return;
    self.review_offer = now;
    if (owns(self)) editor_ops.hideSendHelper(self);
    const pick = found orelse return;
    const spot = anchorOf(self, pick) orelse return;
    self.send_helper_items[0] = maru.i18n.t(.task_review_add);
    self.send_helper_source = pick.term.surface.id;
    self.chrome_host.send_helper.show(spot.x, spot.y, 1);
    self.metal_dirty = true;
}

/// 비교의 **줄 번호 칸**을 누르면 그 줄을 통째로 고르고, 끌면 줄 단위로 늘린다. 편집기의 선택은 글자 자리에서만 시작하므로, 여기서는 그 줄의 처음과
/// 끝 자리를 대신 짚어 준다 — 선택과 끌기는 편집기의 것 그대로다.
pub fn beginLines(self: *AppSession, pane: *Pane, x: f64, y: f64) bool {
    self.review_lines = null;
    const term = pane.activeTerm();
    if (term.kind != .editor or term.rt.editor_diff == null or !std.math.isFinite(x)) return false;
    const g = term.rt.editor_diff_hit_geom;
    if (g.content_left_px == 0 or y < @as(f64, @floatFromInt(g.body_y))) return false;
    const side: editor_ops.DiffSide = if (x >= @as(f64, @floatFromInt(g.right_x))) .right else .left;
    const column = if (side == .right) g.right_x else g.left_x;
    const text_x: f64 = @floatFromInt(column + @as(i32, @intCast(g.content_left_px)));
    if (x < @as(f64, @floatFromInt(column)) or x >= text_x) return false; // 번호 칸이 아니다
    const count = if (side == .right) term.rt.editor_diff_hit_len_right else term.rt.editor_diff_hit_len_left;
    if (y >= @as(f64, @floatFromInt(g.body_y)) + @as(f64, @floatFromInt(count * g.cell_h_px))) return false; // 마지막 줄 아래
    if (!editor_ops.beginDiffBodySelection(self, pane, text_x, y)) return false;
    self.review_lines = .{ .from_y = y, .start_x = text_x, .end_x = text_x + @as(f64, @floatFromInt(@as(u32, g.content_width) * g.cell_w_px)) };
    _ = editor_ops.dragDiffBodySelection(self, 2, self.review_lines.?.end_x, y); // 한 줄은 누르기만 해도 골라진다
    return true;
}

pub const Lines = struct { from_y: f64, start_x: f64, end_x: f64 };

/// 끌고 있는 자리를 줄의 끝으로 바꾼다. 위로 끌면 그 줄의 처음이다(시작한 줄은 놓친다 — 아래 `anchor` 가 되살린다).
pub fn lineDragX(self: *AppSession, x: f64, y: f64) f64 {
    const lines = self.review_lines orelse return x;
    const term = switch (self.pointer_gesture_owner) {
        .editor_diff_selection_drag => |g| g.term,
        else => {
            self.review_lines = null;
            return x;
        },
    };
    const cell: f64 = @floatFromInt(@max(term.rt.editor_diff_hit_geom.cell_h_px, 1));
    const top: f64 = @floatFromInt(term.rt.editor_diff_hit_geom.body_y);
    const up = @floor((y - top) / cell) < @floor((lines.from_y - top) / cell);
    // 시작한 줄도 통째로 남게 붙들린 쪽을 옮긴다: 내려가면 줄의 처음, 올라가면 줄의 끝.
    if (term.rt.editor_diff_selection) |*picked_lines| {
        const st = term.rt.editor_diff orelse return x;
        const texts = if (picked_lines.side == .right) st.right_texts else st.left_texts;
        const row = picked_lines.sel.anchor_start.row;
        const byte = if (up and row < texts.len) texts[row].len else 0;
        picked_lines.sel.anchor_start.byte = byte;
        picked_lines.sel.anchor_end = picked_lines.sel.anchor_start;
    }
    return if (up) lines.start_x else lines.end_x;
}

/// 지금 떠 있는 상자가 비교의 것인가. 아니면 편집기가 돌본다.
pub fn owns(self: *AppSession) bool {
    if (!self.chrome_host.send_helper.open) return false;
    const term = term_ops.termBySurfaceId(self, self.send_helper_source) orelse return false;
    return term.kind == .editor and term.rt.editor_diff != null;
}

/// 프레임마다 다시 묻는다 — 그 선택이 아직 있고 그 줄이 아직 보이나. 아니면 내린다.
pub fn refreshOffer(self: *AppSession) bool {
    const spot = if (picked(self)) |pick| (if (std.meta.eql(pick.offer, self.review_offer)) anchorOf(self, pick) else null) else null;
    const at = spot orelse {
        editor_ops.hideSendHelper(self);
        return false;
    };
    self.chrome_host.send_helper.anchor_x = at.x;
    self.chrome_host.send_helper.anchor_y = at.y;
    return true;
}

/// 상자 위의 누름이면 보내고 true. 밖이면 상자를 내리고 false — 그 누름은 하려던 일을 그대로 한다.
pub fn clickOffer(self: *AppSession, x: f64, y: f64) bool {
    if (!owns(self)) return false;
    const items = self.send_helper_items[0..1];
    const props = self.buildChromeProps();
    const shown = self.editorHelperTakesPointer(.send_helper);
    if (shown and context_menu.itemAt(&self.chrome_host.send_helper, items, props, x, y) != null) {
        send(self);
        return true;
    }
    if (shown and context_menu.contains(&self.chrome_host.send_helper, items, props, x, y)) return true; // 보이는 테두리도 상자의 것이다
    editor_ops.hideSendHelper(self);
    return false;
}

/// 고른 마지막 줄 바로 아래. 그 줄이 화면에 없으면 null.
fn anchorOf(self: *AppSession, pick: Picked) ?struct { x: i32, y: i32 } {
    const rt = &pick.term.rt;
    const right = pick.offer.side == .right;
    const g = rt.editor_diff_hit_geom;
    const rows = if (right) rt.editor_diff_hit_rows_right[0..rt.editor_diff_hit_len_right] else rt.editor_diff_hit_rows_left[0..rt.editor_diff_hit_len_left];
    var at: ?usize = null;
    for (rows, 0..) |row, i| if (row.line + g.first_line == pick.offer.to) {
        at = i;
    };
    const below: i32 = @intCast(((at orelse return null) + 1) * g.cell_h_px);
    return .{
        .x = (if (right) g.right_x else g.left_x) + @as(i32, @intCast(g.content_left_px)),
        .y = g.body_y + below + @as(i32, @intCast(self.buildChromeProps().shape.modal_padding_px)),
    };
}

/// 보낼 글 — `@경로:줄` 과 그 줄들.
fn quote(self: *AppSession, pick: Picked, bracketed: bool, buf: []u8) ?[]const u8 {
    const entry = pick.term.file_entry orelse return null;
    const st = pick.term.rt.editor_diff.?;
    const right = pick.offer.side == .right;
    const texts = if (right) st.right_texts else st.left_texts;
    const numbers = if (right) st.right_numbers else st.left_numbers;
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(self.allocator);
    for (texts[pick.offer.from .. pick.offer.to + 1], numbers[pick.offer.from .. pick.offer.to + 1]) |line, number| {
        if (number == null) continue;
        if (number.? != pick.first_line) lines.append(self.allocator, '\n') catch return null;
        lines.appendSlice(self.allocator, line) catch return null;
    }
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = git_ops.termCwdForDisplay(self, pick.talk, &cwd_buf) orelse "";
    const made = agent_selection.build(.{
        .path = agent_selection.relativePath(cwd, entry.path),
        .start_line = pick.first_line,
        .end_line = pick.last_line,
        .text = lines.items,
        .before = !right,
    }, .{ .bracketed_paste = bracketed }, buf[0 .. buf.len - 1]) orelse return null;
    // 이어서 칠 말이 인용의 마지막 줄에 붙지 않게 줄을 바꾼다. 감싸서 붙여 넣는 AI 에게만 — 그때의 줄바꿈은 보내기가 아니다.
    if (!bracketed) return made;
    buf[made.len] = '\n';
    return buf[0 .. made.len + 1];
}

fn send(self: *AppSession) void {
    editor_ops.hideSendHelper(self);
    const pick = picked(self) orelse return;
    const key = pick.talk.surface.id;
    const bracketed = term_ops.bracketedPasteFor(self, key) orelse return;
    var buf: [agent_selection.max_quote_bytes + 1024]u8 = undefined;
    const text = quote(self, pick, bracketed, &buf) orelse return;
    term_ops.submitPasteShaped(self, text, false, key, bracketed);
    _ = self.activateSurfaceById(key); // 바로 이어서 말하게
}

/// 시험이 보낼 글을 읽는다.
pub fn quoteForTest(self: *AppSession, buf: []u8) ?[]const u8 {
    comptime std.debug.assert(@import("builtin").is_test);
    return quote(self, picked(self) orelse return null, true, buf);
}
