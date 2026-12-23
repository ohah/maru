//! 제품 설정(W1c) — 프로필 설정 중 sidecar 가 늘 정하는 값. `cef_initialize` 뒤, 브라우저를 만들기 전에 UI 스레드에서
//! 한 번 넣는다.
//!
//! **인쇄(`printing.enabled`)**: 창 없는 브라우저라도 `window.print()` 의 기본 동작은 네이티브 인쇄 창이고, 그 창이 뜬 host 는 종료
//! 요청에도 끝나지 않았다(적대 검증 — 사용자 제스처 없이 페이지가 스스로 연다). 그래서 그 창을 대신 답하는 길(`print.zig`)이 섰을
//! 때만 켠다. 서지 못했으면 끈다 — `window.print()` 는 아무 일도 하지 않고 돌아온다.
//!
//! **다운로드를 받아 둘 곳(W10b)**: maru 가 경로를 정하기 전(`download_decide` 전)에도 Chromium 은 받기 시작해 기본 다운로드 폴더에
//! 숨은 임시 파일(`..XXXXXX`)을 만들어 쌓는다 — 실측(판정 `dl-ask-wait`, 2026-10-08): 기본값은 사용자의 `~/Downloads` 라 「매번
//! 묻기」의 저장 창이 떠 있는 동안 그 폴더에서 파일이 자라고(64 MiB 를 10 초 안에 다 받아 둔다), 판정자도 개발자의 폴더를 건드렸다.
//! 프로필 안의 0700 폴더(`download-staging`)로 돌린다 — 결정 뒤 Chromium 이 maru 가 정한 경로로 옮긴다.

const std = @import("std");
const c = @import("cef.zig").c;
const object = @import("object.zig");
const library = @import("library.zig");

/// 넣지 못한 설정의 수를 돌려준다(호출자가 알린다 — 설정 하나 때문에 브라우저를 막지는 않는다). `staging_dir` 는 결정 전 다운로드를
/// 받아 둘 폴더(없으면 넣지 않는다), `printing` 은 인쇄 길이 섰는가.
pub fn apply(api: *const library.Api, staging_dir: ?[]const u8, printing: bool) usize {
    const context = api.request_context_get_global_context();
    if (context == null) return 1;
    const manager: *c.cef_preference_manager_t = &context.*.base;
    // request context 의 참조 카운트는 두 겹 아래(preference manager → base)에 있다.
    defer _ = manager.base.release.?(&manager.base);
    var failed: usize = 0;
    if (!setBool(api, manager, "printing.enabled", printing)) failed += 1;
    if (staging_dir) |dir| {
        if (!setString(api, manager, "download.default_directory", dir)) failed += 1;
    }
    return failed;
}

fn setBool(api: *const library.Api, manager: *c.cef_preference_manager_t, pref_name: []const u8, on: bool) bool {
    const value = api.value_create();
    if (value == null) return false;
    _ = value.*.set_bool.?(value, @intFromBool(on));
    return set(api, manager, pref_name, value);
}

fn setString(api: *const library.Api, manager: *c.cef_preference_manager_t, pref_name: []const u8, text: []const u8) bool {
    const value = api.value_create();
    if (value == null) return false;
    var str = std.mem.zeroes(c.cef_string_t);
    library.setString(api, &str, text);
    defer api.string_utf16_clear(&str);
    _ = value.*.set_string.?(value, &str);
    return set(api, manager, pref_name, value);
}

fn set(api: *const library.Api, manager: *c.cef_preference_manager_t, pref_name: []const u8, value: [*c]c.cef_value_t) bool {
    var name = std.mem.zeroes(c.cef_string_t);
    library.setString(api, &name, pref_name);
    defer api.string_utf16_clear(&name);
    var err = std.mem.zeroes(c.cef_string_t);
    defer api.string_utf16_clear(&err);
    // 넘긴 값의 참조는 CEF 로 옮겨 간다(object.zig) — 넘긴 뒤 풀지 않는다.
    if (manager.set_preference.?(manager, &name, value, &err) != 0) return true;
    var buf: [256]u8 = undefined;
    std.debug.print("maru-web-host: cannot set {s}: {s}\n", .{ pref_name, library.readString(api, &err, &buf) });
    return false;
}
