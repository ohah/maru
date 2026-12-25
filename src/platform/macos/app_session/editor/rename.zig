//! 심볼 이름 바꾸기(docs/editor-surface-tooling.md §8.2f) — `F2`·팔레트로 caret 아래 **낱말**을 씨앗으로 인라인 rename 상자(기존
//! `RenameTarget`·`rename_input` 모달)를 낱말 첫 글자 아래 팝업으로 띄우고, `Enter` 면 `textDocument/rename` 을 보낸다. 응답의
//! `WorkspaceEdit` 는 `editor_workspace_edit.apply` 가 §8.2f 규칙으로 적용한다(전부 검증 뒤 적용·저장 정책·기록).
//!
//! 요청은 `5e8+seq` — 응답은 지금 기다리는 seq 일 때만 쓰고 낡은 것은 버린다. 서버가 없거나 `renameProvider` 가 없으면 상자를
//! 열지 않는다(무동작). `prepareRename` 은 하지 않는다 — 못 바꾸는 자리는 서버의 오류 응답을 알림으로 낸다.

const std = @import("std");
const maru = @import("maru");
const chrome = maru.chrome;
const app_session_mod = @import("../../app_session.zig");
const AppSession = app_session_mod.AppSession;
const Term = app_session_mod.Term;
const editor_ops = @import("mod.zig");
const editor_lsp = @import("lsp.zig");
const editor_wse = @import("workspace_edit.zig");
const pane_ops = @import("../pane.zig");
const settings_ops = @import("../settings.zig");
const term_ops = @import("../term.zig");
const lsp = maru.session.editor.lsp;
const response_owner = maru.session.editor.lsp_response_owner;

/// 인라인 rename 의 심볼 대상 — 어느 문서의 어느 자리(낱말 시작)인가, 그리고 열 때의 revision(모달이라 바뀔 일은 없지만 대조한다).
pub const Target = struct {
    surface_id: u64,
    /// 낱말의 [start, end) byte.
    start: usize,
    end: usize,
    version: u64,
};

pub const State = struct {
    waiting: bool = false,
    waiting_seq: u32 = 0,
    owner: ?response_owner.Owner = null,
    /// 요청 시점의 열린 문서 revision 들(§8.2f 검증) — 응답 때 대조한다. 상한 넘는 문서는 「없음」으로 남아 편집 전일 때만 통과.
    snaps: [64]editor_wse.VersionSnap = undefined,
    snaps_len: usize = 0,
    /// 판정자 관측.
    opened_count: u64 = 0,
    sent_count: u64 = 0,
    notified_error: u64 = 0,
    notified_done: u64 = 0,
    /// 상자가 붙은 문서가 화면에서 사라져 취소한 수(`closeIfDocHidden`).
    closed_doc_hidden: u64 = 0,
    /// 확정했지만 상자가 열린 동안 문서가 바뀌어 보내지 않고 알린 수(`commit`).
    refused_stale_at_commit: u64 = 0,
    /// 확정했지만 서버가 준비되지 않아 보내지 못하고 알린 수(`commit`).
    refused_no_server: u64 = 0,
    /// 상자 안을 눌러 caret 을 옮긴 수(`placeCaretAt`).
    caret_placed_by_click: u64 = 0,
};

/// `rename_symbol` 명령·`F2`. 상자를 열었으면 true.
pub fn startAtCaret(self: *AppSession) bool {
    const term = pane_ops.activePane(self).activeTerm();
    if (term.kind != .editor or term.rt.editor_diff != null) return false;
    const doc = term.rt.editorDocument().opened orelse return false;
    if (doc.file.read_only) return false;
    if (!editor_lsp.renameSupportedFor(self, term)) return false; // 서버가 없거나 rename 을 못 하면 상자도 없다
    const sel = term.rt.editor_selection orelse return false;
    const word = wordAt(doc.file.content, @min(sel.focus, doc.file.content.len)) orelse return false;
    const target: Target = .{ .surface_id = term.surface.id, .start = word.start, .end = word.end, .version = term.rt.editorDocument().notifications.lsp_version };
    settings_ops.startRename(self, .{ .symbol = target }); // 씨앗은 startRename 이 `seedFor` 로 읽는다
    self.editor_rename.opened_count += 1;
    return true;
}

/// `startRename` 의 씨앗 — 낱말 그대로.
pub fn seedFor(self: *AppSession, t: Target) ?[]const u8 {
    const term = termFor(self, t.surface_id) orelse return null;
    const doc = term.rt.editorDocument().opened orelse return null;
    if (t.end > doc.file.content.len or t.start > t.end) return null;
    return doc.file.content[t.start..t.end];
}

/// `Enter` — `commitRename` 이 부른다. 비었거나 같은 이름이면 요청 없이 닫는다; 아니면 요청을 보낸다. 상자는 어느 쪽이든 닫힌다.
pub fn commit(self: *AppSession, t: Target, new_name: []const u8) void {
    const st = &self.editor_rename;
    defer settings_ops.closeRename(self);
    if (new_name.len == 0) return;
    const term = termFor(self, t.surface_id) orelse return;
    const doc = term.rt.editorDocument().opened orelse return;
    if (term.rt.editorDocument().notifications.lsp_version != t.version) {
        // 상자가 열린 동안 문서가 바뀌었다 — 그 자리는 그 낱말이 아니라 보내지 않는다(B17). 길은 둘이다: 메뉴바 `⌘Z`(이 상자에 막히지
        // 않는다)와, 앱이 포커스를 잃은 동안의 외부 편집(그때 상자는 **그대로 남는다** — `AppSession.trySetFocused`). **조용히 닫지 않는다** —
        // 예전에는 Enter 뒤 상자만 사라져 사용자는 이름이 바뀐 줄 알았다(2026-10-08 적대적 검증).
        st.refused_stale_at_commit += 1;
        self.showNoticeKey(.rn_stale);
        return;
    }
    const old = seedFor(self, t) orelse return;
    if (std.mem.eql(u8, old, new_name)) return;
    if (doc.file.read_only) return;
    const seq = editor_lsp.requestRename(self, term, t.start, new_name) orelse {
        // **보내지 못했다** — 상자가 열린 동안 서버가 죽었거나 다시 뜨는 중이다(앱을 떠난 동안 상자가 남게 되면서 그사이 일이
        // 생길 수 있다 — `AppSession.trySetFocused`). 예전에는 상자만 조용히 닫혀 이름이 바뀐 줄 알았다(2026-10-08).
        st.refused_no_server += 1;
        self.showNoticeKey(.rn_no_server);
        return;
    };
    st.waiting = true;
    st.waiting_seq = seq;
    st.owner = ownerFor(term);
    st.sent_count += 1;
    snapshotVersions(self);
}

fn ownerFor(term: *Term) ?response_owner.Owner {
    if (term.kind != .editor or term.rt.editorDocument().opened == null) return null;
    const doc = term.rt.editorDocument();
    return .{ .surface = term.surface.id, .document = @intFromPtr(doc), .target_epoch = doc.save_target_epoch };
}

/// rename 응답(`editor_lsp` 가 부른다). 낡은 seq 는 버린다. 오류 응답은 알림(서버 message).
pub fn onResponse(self: *AppSession, origin: *editor_lsp.Client, seq: u32, result: ?std.json.Value, is_error: bool, error_message: ?[]const u8) void {
    const enc = origin.encoding;
    const st = &self.editor_rename;
    const term = if (st.owner) |owner| termFor(self, owner.surface) else null;
    const current = if (term) |t| ownerFor(t) else null;
    const same_client = if (term) |t| editor_lsp.readyClientFor(self, t) == origin else false;
    switch (response_owner.decide(st.waiting, st.waiting_seq, seq, st.owner, current, same_client)) {
        .ignore => return,
        .cancel => {
            st.waiting = false;
            st.owner = null;
            return;
        },
        .accept => {},
    }
    st.waiting = false;
    st.owner = null;
    if (is_error) {
        st.notified_error += 1;
        self.showResponseNotice(.rn_error, &.{.{ .s = error_message orelse "" }});
        return;
    }
    var parsed = lsp.workspace_edit.parse(self.allocator, result) catch |err| switch (err) {
        error.Unsupported, error.Malformed => {
            self.editor_workspace_edit.refused_rejected += 1;
            self.showResponseNotice(.rn_rejected, &.{.{ .s = if (err == error.Unsupported) "file operation" else "malformed" }});
            return;
        },
        error.OutOfMemory => return,
    };
    defer parsed.deinit(self.allocator);
    switch (editor_wse.apply(self, parsed, enc, st.snaps[0..st.snaps_len])) {
        .applied => |n| {
            st.notified_done += 1;
            self.showResponseNotice(.rn_done, &.{.{ .d = @intCast(n) }});
        },
        .refused => |r| notifyRefusal(self, r),
    }
}

/// `undo_workspace_edit` 명령(§8.2f).
pub fn undoLast(self: *AppSession) void {
    switch (editor_wse.undoLast(self)) {
        .undone => |n| self.showNoticeFmt(.rn_undone, &.{.{ .d = @intCast(n) }}),
        .nothing => self.showNoticeKey(.rn_nothing_to_undo),
        .changed => |p| self.showNoticeFmt(.rn_undo_changed, &.{.{ .s = p }}),
        .failed => |p| self.showNoticeFmt(.rn_rejected, &.{.{ .s = p }}),
        .out_of_memory => {},
    }
}

/// 이름 바꾸기 응답의 거부 알림 — 늦게 온 응답이라 `showResponseNotice` 로(사용자가 그사이 연 오버레이를 닫지 않는다).
fn notifyRefusal(self: *AppSession, r: editor_wse.Refusal) void {
    switch (r) {
        .outside_root => |p| self.showResponseNotice(.rn_outside_root, &.{.{ .s = p }}),
        .stale => self.showResponseNotice(.rn_stale, &.{}),
        .rejected => |p| self.showResponseNotice(.rn_rejected, &.{.{ .s = p }}),
        .out_of_memory => {},
    }
}

/// 상자에 보일 글 — 조합 중 글자는 **caret 자리**에 끼운다(조합은 caret 에서 일어난다). 오버레이 프레임이 부른다.
pub fn boxText(self: *AppSession, arena: std.mem.Allocator) ![]const u8 {
    if (self.rename_input.preedit.items.len == 0) return self.rename_input.text.items;
    return chrome.components.inline_edit.composeLine(arena, &self.rename_input, ""); // caret 은 상자가 따로 그린다
}

/// **포인터가 팝업 이름 상자 안인가**(보이는 테두리까지 — `rename_box.visibleRect`, 그리는 quad 와 같은 사각형).
/// 심볼·이름 없는 문서 저장 상자가 열려 그려져 있을 때만 참이다. 마우스가 상자 안의 누름을 클릭-어웨이로 읽지 않게 묻는다.
pub fn boxContains(self: *AppSession, x_px: f64, y_px: f64) bool {
    const rt = self.rename orelse return false;
    switch (rt) {
        .symbol, .untitled_save, .task => {},
        .workspace, .pane, .term, .group, .file_tree => return false,
    }
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    const text = boxText(self, arena_state.allocator()) catch return false;
    const p = self.buildChromeProps();
    const shown = chrome.components.rename_box.visibleRect(&self.chrome_host.rename_box, text, p) orelse return false;
    return shown.containsPx(x_px, y_px);
}

/// **상자 안을 누른 자리로 caret 을 옮긴다**(줄 안에서 고치는 이름은 두 줄일 수 있다). 위치는 그리는 쪽의 역함수
/// (`rename_box.caretOffsetAt`)가 정한다 — 길어서 앞이 잘린 이름도 보이는 글자 그대로다. 선택은 지운다(상자는 선택을
/// 그리지 않는다). **조합 중이면 옮기지 않는다** — 조합은 caret 자리에 끼워 그려지고 입력기는 그 자리를 들고 있어,
/// 여기서 caret 만 옮기면 확정이 어디에 들어갈지 입력기와 갈린다.
pub fn placeCaretAt(self: *AppSession, x_px: f64, y_px: f64) void {
    if (self.rename_input.preedit.items.len != 0) return;
    const off = chrome.components.rename_box.caretOffsetAt(&self.chrome_host.rename_box, self.rename_input.text.items, x_px, y_px, self.buildChromeProps()) orelse return;
    self.rename_input.selection = null;
    self.rename_input.caret = @min(off, self.rename_input.text.items.len);
    self.editor_rename.caret_placed_by_click += 1;
    self.resetCursorBlink(); // 옮긴 caret 이 바로 보이게(키 입력과 같은 규율)
    self.metal_dirty = true;
}

/// 상자 안 caret 칸 — caret 앞 글 + 조합 중 글자의 표시폭(상자는 코드포인트 폭 모델로 그린다 — `rename_box`).
pub fn boxCaretCols(self: *const AppSession) u32 {
    const q = self.rename_input.text.items;
    const at = @min(self.rename_input.caret, q.len);
    return chrome.components.overlay_input.displayCols(q[0..at]) + chrome.components.overlay_input.displayCols(self.rename_input.preedit.items);
}

/// 상자의 앵커(낱말 첫 글자 셀) — 프레임마다 다시 잰다(스크롤·랩이 바뀌면 자리가 바뀐다). 그 문서가 그려져 있지 않으면 false(상자는 그 프레임에 없다).
pub fn refreshAnchor(self: *AppSession, t: Target) bool {
    const term = termFor(self, t.surface_id) orelse return false;
    if (anchorAt(term, t.start)) |a| {
        self.chrome_host.rename_box.show(a.x, a.y, a.h);
        return true;
    }
    // ⚠️ **낱말이 화면 밖이면 상자만 사라지고 모달이 남는다** — 휠은 이 상자에 막히지 않아(인라인 rename 은 chrome 모달이
    // 아니다) 낱말을 굴려 보내면 상자가 사라진 채 키는 계속 상자로 갔다(2026-10-08 재현: 화면 맨 위 줄 261, 친 글자가
    // 보이지 않는 상자에 쌓였다). 이름 없는 문서 저장 상자(`refreshCaretAnchor`)와 같은 결함이고 같은 고침이다 —
    // **낱말을 화면 안으로 되돌린다.** 「그 낱말을 보면서 새 이름을 정한다」가 이 상자의 뜻이다(사용자 결정 2026-10-08).
    editor_ops.revealOffsetForRenameBox(self, term, t.start);
    if (anchorAt(term, t.start)) |a| {
        self.chrome_host.rename_box.show(a.x, a.y, a.h);
        return true;
    }
    return false; // 되돌림은 스크롤을 바꾸고 앵커는 그려진 행에서 나온다 — 상자는 다음 프레임에 돌아온다
}

/// **caret 에 상자를 붙인다**(U2 — 이름 없는 문서 저장). 심볼 쪽은 낱말 첫 글자에 붙는데 이쪽은
/// 가리킬 낱말이 없다 — 사용자가 보고 있는 자리가 caret 이다. 앵커를 프레임마다 다시 재는 이유는
/// `refreshAnchor` 와 같다(스크롤·랩이 자리를 옮긴다).
pub fn refreshCaretAnchor(self: *AppSession, surface_id: u64) bool {
    const term = termFor(self, surface_id) orelse return false;
    const sel = term.rt.editor_selection orelse return false;
    if (anchorAt(term, sel.focus)) |a| {
        self.chrome_host.rename_box.show(a.x, a.y, a.h);
        return true;
    }
    // ⚠️ **caret 이 화면 밖이면 상자만 사라지고 모달이 남는다** — 사용자는 타이핑이 아무 데도 닿지
    // 않는 것을 본다(teardown 과 같은 증상, 다른 원인: 휠로 굴렸다). 상자는 caret 에 붙어 있으므로
    // **caret 을 화면 안으로 되돌린다** — 「그 문서를 보면서 이름을 정한다」가 이 상자의 뜻이고,
    // 스크롤을 막거나 상자를 닫는 것보다 그 뜻에 맞다(적대적 20회차).
    editor_ops.revealCaretForRenameBox(self, term);
    if (anchorAt(term, sel.focus)) |a| {
        self.chrome_host.rename_box.show(a.x, a.y, a.h);
        return true;
    }
    return false;
}

pub const Anchor = struct { x: i32, y: i32, h: u32 };

/// 문서 offset 의 셀(좌상단·높이) — 그려진 행 배열에서 잰다(§10 `caretRect` 와 같은 출처 `bodyAnchor`). 그 문서가 안 그려졌으면 null.
pub fn anchorAt(term: *Term, offset: usize) ?Anchor {
    const rows_len = term.rt.editor_hit_rows_len;
    if (rows_len == 0) return null;
    const doc = term.rt.editorDocument().opened orelse return null;
    const geom = term.rt.editor_hit_geom;
    const off = @min(offset, doc.file.content.len);
    const line_idx = doc.file.lines.lineAt(off);
    const line = doc.file.lines.line(line_idx) orelse return null;
    const a = chrome.components.editor_view.hit.bodyAnchorWith(
        .{
            .body_x = geom.body_x,
            .body_y = geom.body_y,
            .content_left_px = geom.content_left_px,
            .content_width = geom.content_width,
            .cell_w_px = geom.cell_w_px,
            .cell_h_px = geom.cell_h_px,
            .tab_width = geom.tab_width,
        },
        term.rt.editor_hit_rows[0..rows_len],
        term.rt.editor_hit_lines[0..rows_len],
        term.rt.editor_lines,
        line_idx,
        off -| line.start,
        editor_ops.inlay_client.inlaysForLine(term, line_idx, geom.content_width), // 힌트 뒤(글리프 열)에 띄운다(§4.1h)
    ) orelse return null;
    return .{ .x = a.x_px, .y = a.y_px, .h = geom.cell_h_px };
}

/// 모든 탭의 편집기 문서 revision 을 적는다 — 요청과 응답 사이에 바뀐 문서를 응답 때 가려내기 위해.
fn snapshotVersions(self: *AppSession) void {
    const st = &self.editor_rename;
    st.snaps_len = 0;
    for (self.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |t| {
        if (t.kind != .editor or t.rt.editorDocument().opened == null) continue;
        if (st.snaps_len >= st.snaps.len) return;
        st.snaps[st.snaps_len] = .{ .surface_id = t.surface.id, .version = t.rt.editorDocument().notifications.lsp_version };
        st.snaps_len += 1;
    };
}

/// **상자가 붙은 문서가 화면에서 사라졌으면 상자를 취소한다**(tick 이 오버레이를 짓기 전에 부른다). 심볼·이름 없는 문서 저장
/// 상자는 그 문서의 셀에 앵커를 두는데, 메뉴바 `⌘T`·`⌘⇧]` 는 이 상자에 막히지 않는다(`runAction` 의 `anyOverlayOpen` 에 인라인
/// rename 이 없다 — 메뉴바 `⌘Z` 의 B17 과 같은 축). 탭을 옮기면 숨은 문서의 **지난 프레임 행**에서 앵커가 서서 상자가 **다른 탭
/// 위**에 그려졌고, 친 글자는 보이지 않는 문서의 상자로 갔다 — Enter 면 그 문서에서 이름 바꾸기가 확정된다(2026-10-08 재현:
/// `active_tab=1` · 상자 열림 · 「addQ」). 취소는 클릭-어웨이와 같다(확정이 아니다 — 사용자는 다른 것을 보고 있다).
/// 탭·pane 안 Term 전환·닫기 어느 길이든 「보이는 자리에 있나」 하나로 묻는다(`visibleEditorTerm` 들과 같은 조건).
pub fn closeIfDocHidden(self: *AppSession) void {
    const rt = self.rename orelse return;
    const surface_id = switch (rt) {
        .symbol => |t| t.surface_id,
        .untitled_save => |id| id,
        .workspace, .pane, .term, .group, .file_tree, .task => return, // 작업 줄은 `task_list.pump` 이 본다
    };
    if (visibleTerm(self, surface_id) != null) return;
    self.editor_rename.closed_doc_hidden += 1;
    settings_ops.closeRename(self);
}

/// 그 surface 의 편집기 Term — **보이는 자리에 있을 때만**(활성 탭·그 pane 의 앞 Term).
fn visibleTerm(self: *AppSession, surface_id: u64) ?*Term {
    const loc = term_ops.findTermWhere(self, surface_id, struct {
        fn pred(want: u64, t: *Term) bool {
            return t.kind == .editor and t.surface.id == want;
        }
    }.pred) orelse return null;
    if (loc.tab_index != self.app_window.active_tab) return null;
    const term = loc.pane.terms.items[loc.term_index];
    if (loc.pane.activeTerm() != term) return null;
    return term;
}

fn termFor(self: *AppSession, surface_id: u64) ?*Term {
    const loc = term_ops.findTermWhere(self, surface_id, struct {
        fn pred(want: u64, t: *Term) bool {
            return t.kind == .editor and t.surface.id == want;
        }
    }.pred) orelse return null;
    return loc.pane.terms.items[loc.term_index];
}

pub const Word = struct { start: usize, end: usize };

/// caret 아래(또는 바로 앞) 식별자 — 글자·숫자·`_`·비ASCII. 없으면 null.
pub fn wordAt(content: []const u8, off: usize) ?Word {
    var start = off;
    var end = off;
    while (start > 0 and isIdent(content[start - 1])) start -= 1;
    while (end < content.len and isIdent(content[end])) end += 1;
    if (start == end) return null;
    return .{ .start = start, .end = end };
}

fn isIdent(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_' or b >= 0x80;
}

test "RNM0 wordAt — 낱말 안·끝·앞, 비ASCII, 없음 (§8.2f)" {
    const c = "int add2(한글x, b);";
    try std.testing.expectEqual(Word{ .start = 4, .end = 8 }, wordAt(c, 5).?);
    try std.testing.expectEqual(Word{ .start = 4, .end = 8 }, wordAt(c, 8).?); // 낱말 끝(뒤 caret)
    try std.testing.expectEqual(Word{ .start = 4, .end = 8 }, wordAt(c, 4).?); // 낱말 앞
    try std.testing.expectEqual(Word{ .start = 9, .end = 16 }, wordAt(c, 12).?); // 한글x
    try std.testing.expectEqual(Word{ .start = 0, .end = 3 }, wordAt(c, 3).?); // 'int' 바로 뒤
    try std.testing.expect(wordAt("a (b)", 2) == null);
}
