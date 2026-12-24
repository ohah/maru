//! IME 조합 확정 규칙의 **모달리티 목록**을 소스로 고정한다.
//!
//! 규칙은 하나다: "조합(marked text) 중에 텍스트 입력이 아닌 사용자 상호작용이 오면 먼저 조합을 확정한다."
//! 안 하면 AppKit 입력기 세션(`hasMarkedText`)과 Zig `Surface.preedit`가 살아남아 조합 글자가 화면에
//! 잔상으로 남고, 그 뒤 입력이 stale한 조합에 이어 붙는다.
//!
//! **왜 소스 스캔인가**: 이 규칙은 chokepoint 하나로 닫히지 않는다 — AppKit 입력기 세션 종료
//! (`inputContext.discardMarkedText`)는 NSView만 할 수 있어서 Zig 쪽 전환 지점이 아니라 **Swift 입력
//! 경계마다** 합류시켜야 하는 **열린 목록**이다. 그래서 모달리티를 하나 더할 때 빠뜨리면 그 경로에서만
//! 조합 잔상이 남는다. 실제로 그렇게 두 번 드러났다: 탭 전환(2026-07 사용자 보고)과 **드롭**(2026-08-17
//! 사용자 보고 — "이미지 드래그해서 업로드할 때 IME 상태면 잔상이 남는다").
//!
//! Swift 는 이 저장소에 단위 테스트 하니스가 없다(타입 체크와 제품 링크만 있다). 그래서 이 게이트가
//! "네 모달리티가 모두 그 함수를 부른다"는 사실을 **문자열로** 든다 — 새 입력 경계를 추가하면서 이
//! 목록을 갱신하지 않으면 여기서 걸린다.

const std = @import("std");
const max_source_bytes = 16 * 1024 * 1024;

test "IME 조합 확정은 키보드·포인터·메뉴·드롭·외부 URL 경계와 Chromium 탭 네 갈래가 공유한다" {
    const allocator = std.testing.allocator;
    const swift = try readSource(allocator, "src/platform/macos/MaruAppHost.swift");
    defer allocator.free(swift);

    // 선언 1 + 호출 11(keyEquivalent의 두 직접 dispatch, 외부 URL, Chromium 탭 네 갈래 포함). 늘거나 줄면 목록이 바뀐 것이고, 그때 아래
    // 문맥 단언도 함께 갱신해야 한다.
    try std.testing.expectEqual(@as(usize, 1), count(swift, "func commitMarkedTextIfComposing()"));
    try std.testing.expectEqual(@as(usize, 11), count(swift, "commitMarkedTextIfComposing()") - 1);
    // URL's actual host body is also executed against scoped admission stubs by
    // tools/test-editor-app-url-host.py; this inventory is not its effect oracle.
    try std.testing.expect(callsWithin(swift, "private func drainEditorURLs()", "maru_macos_editor_url_drain("));

    // 네 모달리티 각각이 **자기 함수 안에서** 부르는지 본다. 총 개수만 세면 한 경로에서 두 번 부르고
    // 다른 경로가 빠진 상태도 통과한다.
    //
    // ① 드롭(performDragOperation) — 2026-08-17에 합류. 삽입 **전**에 확정해야 조합 글자가 드롭 내용보다
    //    앞에 온다.
    try std.testing.expect(callsWithin(swift, "override func performDragOperation(", "controller?.handleDrop("));
    // ② 키보드(keyDown) — 단축키·특수키가 조합을 지나쳐 가는 경로.
    try std.testing.expect(callsWithin(swift, "override func keyDown(", "handleKeyDown("));
    // ③ 포인터: 더블/트리플 클릭도 확정 실패 뒤 선택을 움직이면 안 된다.
    try std.testing.expect(count(swift, "if [1, 4, 5].contains(kind), let terminalView") == 1);
    try std.testing.expect(callsWithin(swift, "func handleMouse(", "maru_macos_app_session_mouse("));
    // ④ 메뉴: 호출뿐 아니라 승인 실패 시 dispatch 중단이 필요하다.
    try std.testing.expect(count(swift, "if let terminalView = activeSurface?.view, !terminalView.commitMarkedTextIfComposing() { return }") == 1);
    try std.testing.expect(count(swift, "guard commitMarkedTextIfComposing() else { return true }") == 2);
    try std.testing.expect(count(swift, "guard commitMarkedTextIfComposing() else { return false }") == 1);
    try std.testing.expect(count(swift, "if bypassesIME && !commitMarkedTextIfComposing() { return }") == 1);
    // ⑤ Chromium(OSR) 탭 키 — ⌘·⌃ chord·기능키가 입력기를 거치지 않고 페이지로 가기 **전**(W4c). 키보드 갈래와 같은
    //    이유지만 터미널 우회 갈래보다 앞에 따로 있다. 확정이 거절되면 키를 보내지 않는다.
    try std.testing.expect(count(swift, "                guard commitMarkedTextIfComposing() else { return }\n                _ = controller?.osrKey(event, phase: 0)") == 1);
    // ⑥ Chromium 탭 key equivalent 가 소비하는 갈래(탐색·DevTools 화면의 키·앱 액션·삼킴) — 조합 중 ⌘T·⌘⇧P 로 대상이 바뀌면 입력기 세션에
    //    남은 조합이 다음 자모와 이어져 새 대상에 글자가 겹친다(W4c 적대 검증). 거절되면 탐색·앱 액션을 하지 않는다.
    try std.testing.expect(count(swift, "commitComposition: { self.commitMarkedTextIfComposing() }") == 1);
    try std.testing.expect(count(swift, "guard commitComposition() else { return true }") == 3);
    //    DevTools 화면의 키(메뉴 막대보다 먼저 화면으로 — ABI 270)도 확정한 뒤에 보낸다.
    try std.testing.expect(count(swift, "            guard commitComposition() else { return true }\n            _ = osrKey(event, phase: 0)\n            return true\n") == 1);
    // ⑦ Chromium 탭 메뉴 편집 명령(잘라내기·복사·붙여넣기·전체 선택) — 붙여넣기가 페이지 조합을 끝내면 입력기 세션의
    //    조합이 남아 글자가 겹친다(W4c 적대 검증). 거절되면 명령을 보내지 않는다.
    try std.testing.expect(count(swift, "        guard metalTerminalView?.commitMarkedTextIfComposing() != false else { return true }\n        return maru_macos_app_session_osr_edit(") == 1);
    // ⑧ Chromium 탭에 팝업 위젯(`<select>` 목록)이 열려 있을 때의 키 — 입력기를 거치지 않고 페이지로 가기 **전**(W6a②).
    //    목록은 편집할 수 없어 조합이 갈 곳이 없고, 조합이 남으면 그 뒤 Esc 가 「조합 취소」로 먹혔다. 거절되면 키를 보내지 않는다.
    try std.testing.expect(count(swift, "                guard commitMarkedTextIfComposing() else { return }\n                _ = controller?.osrKey(event, phase: 3)") == 1);

    // 확정은 **커밋 + AppKit 세션 종료 + 로컬 상태 비우기** 셋이 함께여야 한다. 하나라도 빠지면 잔상의
    // 출처가 그쪽으로 옮겨 간다(Zig만 비우면 AppKit marked 세션이 살아 다음 입력이 조합에 이어 붙는다).
    const body = between(swift, "func commitMarkedTextIfComposing()", "\n    }") orelse
        return error.TestUnexpectedResult;
    try std.testing.expect(count(body, "controller?.imeCommit()") == 1);
    try std.testing.expect(count(body, "discardAdmittedMarkedText()") == 1);
    try std.testing.expect(count(body, "markedTextBuffer = \"\"") == 1);
    // Arrival/admission diagnostics may precede the return; the rejection must still
    // stop before owner invalidation or any marked-state cleanup.
    const admission = std.mem.indexOf(u8, body, "guard controller?.imeCommit() == true else {") orelse return error.TestUnexpectedResult;
    const rejected = between(body[admission..], "else {", "}") orelse return error.TestUnexpectedResult;
    try std.testing.expect(count(rejected, "return false") == 1);
    const clear = std.mem.indexOf(u8, body, "markedTextBuffer =") orelse return error.TestUnexpectedResult;
    const discard = std.mem.indexOf(u8, body, "discardAdmittedMarkedText()") orelse return error.TestUnexpectedResult;
    const no_marked = std.mem.indexOf(u8, body, "guard hadMarkedText else { return true }") orelse return error.TestUnexpectedResult;
    const invalidate = std.mem.indexOf(u8, body, "invalidateIMECallbacks()") orelse return error.TestUnexpectedResult;
    try std.testing.expect(admission < invalidate and invalidate < no_marked and admission < clear and clear < discard);
    const discard_body = between(swift, "private func discardAdmittedMarkedText()", "\n    }") orelse return error.TestUnexpectedResult;
    const suppress = std.mem.indexOf(u8, discard_body, "discardingIMECallbacks = true") orelse return error.TestUnexpectedResult;
    const discard_call = std.mem.indexOf(u8, discard_body, "inputContext?.discardMarkedText()") orelse return error.TestUnexpectedResult;
    try std.testing.expect(suppress < discard_call);
    try std.testing.expect(count(discard_body, "defer { discardingIMECallbacks = previous }") == 1);
    try std.testing.expect(count(swift, "guard commitComposition() else { return false }") == 1);
}

/// `open` 으로 시작하는 함수 본문에서 `marker` 보다 **앞서** 확정 호출이 있는지. 드롭·키보드처럼 "삽입
/// 전에 확정" 순서가 계약인 경로를 위한 판정이다.
fn callsWithin(source: []const u8, open: []const u8, marker: []const u8) bool {
    const start = std.mem.indexOf(u8, source, open) orelse return false;
    const marker_at = std.mem.indexOfPos(u8, source, start, marker) orelse return false;
    const call_at = std.mem.indexOfPos(u8, source, start, "commitMarkedTextIfComposing()") orelse return false;
    return call_at < marker_at;
}

fn between(source: []const u8, start: []const u8, end: []const u8) ?[]const u8 {
    const from = std.mem.indexOf(u8, source, start) orelse return null;
    const to = std.mem.indexOfPos(u8, source, from, end) orelse return null;
    return source[from..to];
}

fn count(haystack: []const u8, needle: []const u8) usize {
    var total: usize = 0;
    var offset: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, offset, needle)) |at| {
        total += 1;
        offset = at + needle.len;
    }
    return total;
}

fn readSource(allocator: std.mem.Allocator, path: []const u8) ![:0]u8 {
    return std.Io.Dir.cwd().readFileAllocOptions(
        std.testing.io,
        path,
        allocator,
        .limited(max_source_bytes),
        .of(u8),
        0,
    );
}
