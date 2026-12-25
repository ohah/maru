//! 멀티라인 텍스트 상자의 **세로 축** — 커밋 메시지 입력(docs/text-field-editor.md §12).
//!
//! **새 편집 모델이 아니다.** §12.1이 정한 조합의 얇은 층이다:
//!
//! ```
//! TextArea (이 파일 — 세로 축만)
//!  ├ 편집 상태 ─→ text_field.TextField          (그대로 재사용 — caret/selection이 바이트 오프셋이라 개행 무관)
//!  ├ 랩       ─→ ui/visual_map.pieces           (그대로 재사용 — CJK 정확)
//!  └ 행 배치   ─→ text_field.fieldLayout        (시각 행마다 호출 — 호출자가 한다)
//! ```
//!
//! 여기가 소유하는 것은 **"오프셋 ↔ 시각 행"** 하나다. 그 매핑이 없으면 ↑↓도, 상자 높이도, 세로
//! 스크롤바도 계산할 수 없다.
//!
//! ## §12.3이 남긴 제약 — 이 파일이 지키는 몫
//!
//! - **① 텍스트 역할은 13pt(`.control`/`.body`)다.** 랩을 셀 열 단위로 계산하는 것이 성립하는 유일한
//!   이유가 "chrome 글자가 등폭이라 셀 = 실제 advance"이기 때문이다. `.supporting`(12pt)으로 낮추면
//!   랩 지점이 그려지는 글자와 어긋나고, 자르기와 달리 **글자가 상자 밖으로 넘치는 형태로 드러난다.**
//!   그래서 이 층은 열수를 받기만 하고 스스로 pt를 고르지 않는다 — 호출자가 13pt 역할로 잰 열수를 준다.
//! - **② 이 설계는 등폭 폰트 규칙에 묶여 있다**(①의 귀결). face를 바꾸는 논의를 하면 §12를 함께 본다.
//! - **③ 탭을 전개하지 않는다.** `visual_map`은 "이미 전개된 텍스트"를 요구하지만, 커밋 메시지는
//!   전개하면 **저장되는 내용과 보이는 것이 달라진다.** 탭은 한 칸으로 세고 그대로 둔다.
//! - **④ `\n`을 단어 구분자로 넘긴다** — `separators`는 주입 인자다. 안 넘기면 ⌥←/→가 줄 끝과 다음 줄
//!   첫 단어를 **한 단어로 붙인다**(`isSeparator`가 공백·탭만 항상 구분자로 본다).
//! - **⑤ Home/End를 시각 행 단위로 다시 정의한다** — `TextField`의 것은 한 줄 전제다(`text_area_keys`).
//! - **⑥ 세로 스크롤바는 논리 줄이 아니라 시각 행으로 센다.** 랩이 켜지면 논리 줄 하나가 여러 시각
//!   행이라, 논리 줄로 세면 막대가 실제보다 위에 선다. **스크롤이 붙기 전에는 그 값이 늘 0이라 아무도
//!   못 보다가 붙이는 순간 드러난다**(편집기 N1.5에서 실제로 겪은 함정).
//!
//! **할당하지 않는다.** 시각 행 목록은 호출자가 준 버퍼에 채운다.

const std = @import("std");
const text_field = @import("text_field.zig");
const visual_map = @import("../ui/visual_map.zig");
const text_layout = @import("../text_layout.zig"); // cluster 분절 — 랩과 **같은** 출처
const display_width = @import("../../display_width.zig"); // 표시 폭 — 랩과 **같은** 출처

/// 커밋 메시지의 단어 구분자. 주소창의 `/ . ? & # =`와 다르다 — 여기서는 **개행이 핵심**이다(제약 ④).
/// 공백·탭은 `isSeparator`가 항상 구분자로 보므로 여기 없어도 된다.
pub const word_separators = "\n";

/// 시각 행 하나: 원문의 어느 구간이 화면 몇 번째 줄에 오는가.
pub const VisualLine = struct {
    /// 원문 바이트 구간 [start, end). **개행은 포함하지 않는다** — 그 줄에 그릴 글자만 가리킨다.
    start: usize,
    end: usize,
    /// 몇 번째 논리 줄인가(0-based).
    logical: u32,
    /// 그 논리 줄 안에서 몇 번째 조각인가(0-based). 0이면 줄의 시작이다.
    piece: u32,
};

/// 랩 결과. `lines`는 호출자 버퍼의 앞부분이고, `truncated`는 버퍼가 모자라 **끊겼다**는 사실이다.
///
/// 끊김을 조용히 삼키지 않는 이유: 상자 높이와 스크롤 범위가 이 개수에서 나오므로, 모자란 채로 진행하면
/// 화면이 "메시지가 짧다"고 거짓말한다.
pub const Wrapped = struct {
    lines: []const VisualLine,
    truncated: bool,

    /// 시각 행 수. **상자 높이와 스크롤바가 이 값을 쓴다**(제약 ⑥ — 논리 줄 수가 아니다).
    pub fn count(self: Wrapped) usize {
        return self.lines.len;
    }
};

/// 원문을 시각 행으로 나눈다.
///
/// `view_cols`는 **13pt 역할로 잰 열수**다(제약 ①). `wrap`이 false면 논리 줄 하나가 시각 행 하나다.
///
/// **빈 줄도 한 행이다.** 개행만 있는 줄을 건너뛰면 그 자리에 caret을 놓을 수 없고, 사용자가 Enter를
/// 눌렀는데 상자가 안 자라는 것으로 보인다(커밋 메시지는 제목과 본문 사이 빈 줄이 관례다).
pub fn wrap(text: []const u8, view_cols: u16, do_wrap: bool, out: []VisualLine) Wrapped {
    var n: usize = 0;
    var logical: u32 = 0;
    var line_start: usize = 0;

    while (true) {
        const nl = std.mem.indexOfScalarPos(u8, text, line_start, '\n');
        const line_end = nl orelse text.len;
        const line = text[line_start..line_end];

        var piece_index: u32 = 0;
        var it = visual_map.pieces(line, view_cols, do_wrap);
        var any = false;
        while (it.next()) |piece| {
            if (n == out.len) return .{ .lines = out[0..n], .truncated = true };
            out[n] = .{
                .start = line_start + piece.start,
                .end = line_start + piece.end,
                .logical = logical,
                .piece = piece_index,
            };
            n += 1;
            piece_index += 1;
            any = true;
        }
        // 빈 줄은 조각이 하나도 안 나온다 — 그래도 **한 행을 낸다**(위 doc).
        if (!any) {
            if (n == out.len) return .{ .lines = out[0..n], .truncated = true };
            out[n] = .{ .start = line_start, .end = line_start, .logical = logical, .piece = 0 };
            n += 1;
        }

        if (nl == null) break;
        line_start = line_end + 1;
        logical += 1;
    }
    return .{ .lines = out[0..n], .truncated = false };
}

/// 바이트 오프셋이 몇 번째 시각 행에 있나. 없으면 마지막 행(끝에 붙은 caret).
///
/// **`end`를 포함으로 본다** — caret은 글자 *사이*에 서므로 줄 끝 오프셋도 그 줄의 것이다. 배타로 보면
/// 줄 끝에서 caret이 다음 줄 머리로 튄다.
pub fn lineAt(w: Wrapped, offset: usize) usize {
    if (w.lines.len == 0) return 0;
    for (w.lines, 0..) |line, index| {
        if (offset >= line.start and offset <= line.end) return index;
    }
    return w.lines.len - 1;
}

/// `lineAt` 에 **접힌 자리의 붙음**을 더한 것. 긴 줄이 접힌 자리는 앞 행의 끝과 다음 행의 처음이 같은 오프셋이라, 커서가 어느 쪽에
/// 서 있는지는 오프셋만으로 모른다. `upstream` 이면 앞 행의 끝(`End` 를 눌렀다), 아니면 다음 행의 처음이다.
pub fn lineOf(w: Wrapped, offset: usize, upstream: bool) usize {
    const at = lineAt(w, offset);
    return if (!upstream and foldedAt(w, at, offset)) at + 1 else at;
}

/// `offset` 이 `row` 행의 끝이면서 접혀 이어지는 다음 행의 처음인가(진짜 줄바꿈이면 사이에 개행 한 바이트가 있어 아니다).
fn foldedAt(w: Wrapped, row: usize, offset: usize) bool {
    return row + 1 < w.lines.len and offset == w.lines[row].end and w.lines[row + 1].start == offset;
}

/// 시각 행 하나를 `text_field.fieldLayout`에 넘길 View로 만든다.
///
/// **가로 축은 그쪽이 소유한다**(§12.1) — caret 열·선택 span·가로 스크롤 창을 여기서 다시 풀면 "그려진
/// caret == 클릭 caret" 불변식이 두 벌이 된다.
pub fn viewForLine(field: text_field.View, w: Wrapped, index: usize) text_field.View {
    if (index >= w.lines.len) return .{ .text = "", .caret = 0 };
    const line = w.lines[index];
    const slice = field.text[line.start..line.end];
    // caret이 이 줄에 있으면 줄-상대 오프셋으로 옮기고, 아니면 이 줄에는 caret이 없다(0으로 두되
    // 호출자가 `lineAt`으로 어느 줄인지 이미 안다).
    const caret: usize = if (field.caret >= line.start and field.caret <= line.end)
        field.caret - line.start
    else
        0;
    return .{ .text = slice, .caret = caret, .selection = null };
}

// ── 세로 이동(제약 ⑤) ───────────────────────────────────────────────────────────

/// 줄 안 바이트 오프셋 → **표시 열**. 랩과 **같은 규칙**(cluster 분절 + `clusterCols`)을 쓴다 — 두 계산이
/// 갈리면 caret이 랩 지점과 다른 자리를 가리킨다.
pub fn columnAt(text: []const u8, line: VisualLine, offset: usize) u32 {
    var col: u32 = 0;
    var i = line.start;
    while (i < offset and i < line.end) {
        const base = text_layout.decodeCodepoint(text, i);
        const end = @min(text_layout.clusterEndAfter(text, i, base.advance), line.end);
        const n = @max(1, end - i);
        col += @intCast(display_width.clusterCols(text, i, i + n));
        i += n;
    }
    return col;
}

/// **표시 열 → 줄 안 바이트 오프셋.** 열 경계에 딱 안 맞으면 그 cluster의 **시작**으로 붙인다 —
/// cluster 중간 오프셋은 caret 자리가 아니다(글자가 쪼개진다).
pub fn offsetAtColumn(text: []const u8, line: VisualLine, want: u32) usize {
    var col: u32 = 0;
    var i = line.start;
    while (i < line.end) {
        const base = text_layout.decodeCodepoint(text, i);
        const end = @min(text_layout.clusterEndAfter(text, i, base.advance), line.end);
        const n = @max(1, end - i);
        const w = @as(u32, @intCast(display_width.clusterCols(text, i, i + n)));
        if (col + w > want) return i; // 이 cluster 안이면 그 시작으로
        col += w;
        i += n;
    }
    return line.end;
}

/// ↑/↓ — **시각 행 단위**로 움직인다. 논리 줄 단위면 접힌 줄 안에서 caret이 건너뛴다.
///
/// **열은 바이트가 아니라 표시 열이다.** 바이트로 세면 한글·이모지 줄에서 caret이 엉뚱한 자리로 가고,
/// 더 나쁘게는 **cluster 한가운데** 오프셋이 나와 글자가 쪼개진다(ASCII만 넣은 테스트는 이걸 통과시킨다 —
/// 편집기 세션이 같은 함정을 §3.8 문자 없는 대조 테스트에서 겪었다).
///
/// `row` 행의 `want` 열에서 위아래로 `delta` 행. 닿은 자리가 접힌 행의 끝이면 `upstream`(그 행 끝에 서야 한다).
pub fn step(text: []const u8, w: Wrapped, row: usize, want: u32, delta: i32) struct { offset: usize, upstream: bool } {
    const target_i64 = @as(i64, @intCast(row)) + delta;
    if (target_i64 < 0) return .{ .offset = w.lines[0].start, .upstream = false }; // 맨 위에서 더 올라가면 문서 처음
    const target: usize = @intCast(target_i64);
    if (target >= w.lines.len) return .{ .offset = w.lines[w.lines.len - 1].end, .upstream = false }; // 맨 아래에서 더 내려가면 문서 끝
    const offset = offsetAtColumn(text, w.lines[target], want);
    return .{ .offset = offset, .upstream = foldedAt(w, target, offset) };
}

// ── 상자 높이·스크롤(제약 ⑥) ────────────────────────────────────────────────────

/// 상자가 보여 줄 시각 행 수. 내용을 따라 자라되 `max_rows`에서 멈춘다(그 뒤는 세로 스크롤).
///
/// **최소 한 행이다.** 빈 메시지에서 높이 0이면 상자가 사라져 어디를 눌러야 할지 알 수 없다.
pub fn visibleRows(w: Wrapped, max_rows: usize) usize {
    return std.math.clamp(w.count(), 1, @max(max_rows, 1));
}

/// caret이 보이도록 맞춘 첫 행(스크롤 offset). **시각 행으로 센다**(제약 ⑥).
pub fn scrollToCaret(w: Wrapped, first_row: usize, visible: usize, caret_offset: usize) usize {
    return scrollToRow(first_row, visible, lineAt(w, caret_offset));
}

/// 행 `at` 이 보이도록 맞춘 첫 행.
pub fn scrollToRow(first_row: usize, visible: usize, at: usize) usize {
    if (visible == 0) return first_row;
    if (at < first_row) return at; // 위로 벗어남
    if (at >= first_row + visible) return at + 1 - visible; // 아래로 벗어남
    return first_row;
}

// ── 테스트 ──────────────────────────────────────────────────────────────────────

const testing = std.testing;

fn moveVertical(text: []const u8, w: Wrapped, offset: usize, delta: i32) usize {
    const row = lineAt(w, offset);
    return step(text, w, row, columnAt(text, w.lines[row], offset), delta).offset;
}

fn wrapFixture(text: []const u8, cols: u16, do_wrap: bool, buf: []VisualLine) Wrapped {
    return wrap(text, cols, do_wrap, buf);
}

test "논리 줄이 시각 행이 된다 — 빈 줄도 한 행이다" {
    // 커밋 메시지는 제목과 본문 사이에 빈 줄을 두는 것이 관례다. 그 줄을 건너뛰면 caret을 거기 놓을 수
    // 없고, Enter를 눌렀는데 상자가 안 자라는 것으로 보인다.
    var buf: [16]VisualLine = undefined;
    const w = wrapFixture("subject\n\nbody", 40, true, &buf);
    try testing.expectEqual(@as(usize, 3), w.count());
    try testing.expectEqualStrings("subject", "subject\n\nbody"[w.lines[0].start..w.lines[0].end]);
    try testing.expectEqual(w.lines[1].start, w.lines[1].end); // 빈 줄
    try testing.expectEqual(@as(u32, 2), w.lines[2].logical);
}

test "랩: 한 논리 줄이 여러 시각 행으로 갈리고 조각 번호가 붙는다" {
    var buf: [16]VisualLine = undefined;
    const text = "aaaabbbbcccc";
    const w = wrapFixture(text, 4, true, &buf);
    try testing.expectEqual(@as(usize, 3), w.count());
    for (w.lines, 0..) |line, index| {
        try testing.expectEqual(@as(u32, 0), line.logical); // 전부 같은 논리 줄
        try testing.expectEqual(@as(u32, @intCast(index)), line.piece);
    }
    try testing.expectEqualStrings("aaaa", text[w.lines[0].start..w.lines[0].end]);
    try testing.expectEqualStrings("cccc", text[w.lines[2].start..w.lines[2].end]);
}

test "랩을 끄면 논리 줄 하나가 시각 행 하나다" {
    var buf: [16]VisualLine = undefined;
    const w = wrapFixture("aaaabbbbcccc\nsecond", 4, false, &buf);
    try testing.expectEqual(@as(usize, 2), w.count());
}

test "CJK: `ceil(폭/열수)`로 세면 틀린다 — cluster를 쪼개지 않는다" {
    // `visual_map` 헤더가 기록한 함정이다: 한글 5자·뷰 5열이면 식은 2행인데 실제는 3행이다(행 끝에 한
    // 칸이 남고 그 낭비가 누적된다). 이 층이 그 계산을 **복제하지 않는** 것이 요점이라 여기서 고정한다.
    var buf: [16]VisualLine = undefined;
    const w = wrapFixture("한글한글한", 5, true, &buf);
    try testing.expectEqual(@as(usize, 3), w.count());
}

test "버퍼가 모자라면 끊겼다고 말한다(조용히 삼키지 않는다)" {
    // 상자 높이와 스크롤 범위가 이 개수에서 나온다 — 모자란 채로 진행하면 화면이 "메시지가 짧다"고
    // 거짓말한다.
    var buf: [2]VisualLine = undefined;
    const w = wrapFixture("a\nb\nc\nd", 40, true, &buf);
    try testing.expect(w.truncated);
    try testing.expectEqual(@as(usize, 2), w.count());
}

test "제약 ⑤: ↑↓는 시각 행 단위로 움직이고 짧은 줄에서는 끝으로 붙는다" {
    var buf: [16]VisualLine = undefined;
    const text = "aaaa\nbb\ncccc";
    const w = wrapFixture(text, 40, true, &buf);
    // 첫 줄 3열 → 아래로: 두 번째 줄은 2글자뿐이라 끝(offset 7)으로 붙는다.
    try testing.expectEqual(@as(usize, 7), moveVertical(text, w, 3, 1));
    // 맨 위에서 더 올라가면 문서 처음, 맨 아래에서 더 내려가면 문서 끝.
    try testing.expectEqual(@as(usize, 0), moveVertical(text, w, 2, -1));
    try testing.expectEqual(text.len, moveVertical(text, w, 9, 1));
}

test "caret은 줄 끝 오프셋에서 다음 줄로 튀지 않는다" {
    // `end`를 배타로 보면 줄 끝에 선 caret이 다음 줄 머리로 옮겨 보인다.
    var buf: [16]VisualLine = undefined;
    const w = wrapFixture("aaaabbbb", 4, true, &buf);
    try testing.expectEqual(@as(usize, 0), lineAt(w, 4)); // 첫 행의 끝
}

test "제약 ⑥: 높이와 스크롤은 **시각 행**으로 센다" {
    var buf: [16]VisualLine = undefined;
    // 논리 줄은 하나인데 시각 행은 셋이다 — 논리 줄로 세면 상자가 한 줄로 남고 스크롤바가 안 뜬다.
    const w = wrapFixture("aaaabbbbcccc", 4, true, &buf);
    try testing.expectEqual(@as(usize, 3), w.count());
    try testing.expectEqual(@as(usize, 2), visibleRows(w, 2)); // 상한에서 멈춘다
    try testing.expectEqual(@as(usize, 3), visibleRows(w, 8)); // 내용을 따라 자란다

    // 빈 메시지도 한 행은 있다(상자가 사라지면 어디를 눌러야 할지 모른다).
    var empty_buf: [4]VisualLine = undefined;
    try testing.expectEqual(@as(usize, 1), visibleRows(wrapFixture("", 40, true, &empty_buf), 8));
}

test "스크롤: caret이 창 밖으로 나가면 그만큼만 따라간다" {
    var buf: [16]VisualLine = undefined;
    const w = wrapFixture("a\nb\nc\nd\ne", 40, true, &buf);
    // 창이 두 행이고 caret이 5번째 행(offset 8)이면 first_row는 3이 된다.
    try testing.expectEqual(@as(usize, 3), scrollToCaret(w, 0, 2, 8));
    // 창 안이면 움직이지 않는다.
    try testing.expectEqual(@as(usize, 3), scrollToCaret(w, 3, 2, 6));
    // 위로 벗어나면 그 행으로.
    try testing.expectEqual(@as(usize, 0), scrollToCaret(w, 3, 2, 0));
}

test "가로 축은 text_field가 소유한다 — 줄 슬라이스와 줄-상대 caret을 넘긴다" {
    // 여기서 caret 열을 다시 풀면 "그려진 caret == 클릭 caret" 불변식이 두 벌이 된다(§12.1).
    var buf: [16]VisualLine = undefined;
    const text = "aaaabbbb";
    const w = wrapFixture(text, 4, true, &buf);
    const field: text_field.View = .{ .text = text, .caret = 6 };
    const line_view = viewForLine(field, w, 1);
    try testing.expectEqualStrings("bbbb", line_view.text);
    try testing.expectEqual(@as(usize, 2), line_view.caret); // 줄-상대
}

test "제약 ④: 개행이 단어 구분자에 들어 있다" {
    // 안 넘기면 ⌥←/→가 줄 끝과 다음 줄 첫 단어를 한 단어로 붙인다.
    try testing.expect(std.mem.indexOfScalar(u8, word_separators, '\n') != null);
}

test "↑↓는 **표시 열**로 움직인다 — 한글 줄에서 ASCII 줄로 내려가도 자리가 맞는다" {
    // 바이트로 세면 `한글`(6바이트) 뒤 caret이 아래 줄의 6번째 **글자**로 가서 두 배 오른쪽에 선다.
    var buf: [16]VisualLine = undefined;
    const text = "한글\nabcdefgh";
    const w = wrapFixture(text, 40, true, &buf);
    // `한글` 끝(바이트 6, 표시 열 4) → 아래 줄의 표시 열 4 = 바이트 4(`e` 앞).
    try testing.expectEqual(@as(usize, 7 + 4), moveVertical(text, w, 6, 1));
}

test "↑↓가 cluster 한가운데로 떨어지지 않는다(글자가 쪼개지지 않는다)" {
    // 이모지 ZWJ 시퀀스는 여러 codepoint가 **한 글자**다. 열이 그 중간을 가리키면 cluster 시작으로 붙어야
    // 하고, 아니면 caret이 글자 속으로 들어가 다음 입력이 그 글자를 깨뜨린다.
    var buf: [16]VisualLine = undefined;
    const family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F466}"; // 👨‍👩‍👦 — 한 cluster
    const text = "abcd\n" ++ family ++ "x";
    const w = wrapFixture(text, 40, true, &buf);

    // 이모지는 **0~1열**을 차지한다. 위 줄 1열에서 내려오면 그 열이 cluster 한가운데이므로, cluster
    // **시작**(바이트 5)이 나와야 한다 — 중간 오프셋이 나오면 다음 입력이 그 글자를 깨뜨린다.
    const landed = moveVertical(text, w, 1, 1);
    try testing.expectEqual(@as(usize, 5), landed);
    // 그 자리에서 시작하는 cluster가 실제로 그 이모지 전체다 — 중간이 아니다.
    const base = text_layout.decodeCodepoint(text, landed);
    const end = text_layout.clusterEndAfter(text, landed, base.advance);
    try testing.expectEqual(@as(usize, 5 + family.len), end);
}

test "적대적 문자(BiDi override·soft hyphen)가 섞여도 열 계산이 랩과 같은 규칙을 쓴다" {
    // 편집기 세션이 §3.8 문자를 **한 번도 주지 않는** 대조 테스트로 결함 둘을 놓쳤다. 여기서는 그
    // 문자들을 넣고, 열 계산이 랩과 같은 출처(`clusterCols`)를 쓰는지 왕복으로 본다.
    var buf: [32]VisualLine = undefined;
    const text = "a\u{202E}b\u{00AD}c\nplain";
    const w = wrapFixture(text, 40, true, &buf);
    const line = w.lines[0];

    // 줄 안 모든 cluster 경계에서 열 ↔ 오프셋 왕복이 제자리로 돌아온다.
    var i = line.start;
    while (i <= line.end) {
        const col = columnAt(text, line, i);
        const back = offsetAtColumn(text, line, col);
        try testing.expect(back <= i); // 폭 0 cluster는 같은 열을 공유하므로 앞으로만 붙는다
        if (i == line.end) break;
        const base = text_layout.decodeCodepoint(text, i);
        i = @min(text_layout.clusterEndAfter(text, i, base.advance), line.end);
    }
}

test "열이 줄 끝을 넘으면 줄 끝으로 붙는다(짧은 줄)" {
    var buf: [16]VisualLine = undefined;
    const text = "한글한글한글\n짧";
    const w = wrapFixture(text, 40, true, &buf);
    // 위 줄 끝(표시 열 12) → 아래 줄은 2열뿐이라 그 끝으로.
    const down = moveVertical(text, w, 18, 1);
    try testing.expectEqual(text.len, down);
}

test "접힌 자리: 붙음에 따라 앞 행 끝과 다음 행 처음을 가른다 — 진짜 줄바꿈은 한 자리뿐이다" {
    var buf: [16]VisualLine = undefined;
    const text = "aaaabbbb\ncc";
    const w = wrapFixture(text, 4, true, &buf);
    try testing.expectEqual(@as(usize, 0), lineOf(w, 4, true));
    try testing.expectEqual(@as(usize, 1), lineOf(w, 4, false));
    try testing.expectEqual(@as(usize, 1), lineOf(w, 8, false)); // 개행 앞은 그 행의 끝이다
    try testing.expectEqual(@as(usize, 2), lineOf(w, 9, false));
    // 접힌 행의 끝에 닿으면 그 행에 붙는다 — 안 그러면 ↓ 한 번에 두 행을 내려간 것처럼 보인다.
    const down = step(text, w, 2, 9, -2);
    try testing.expectEqual(@as(usize, 4), down.offset);
    try testing.expect(down.upstream);
}
