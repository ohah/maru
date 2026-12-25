//! 웹 OSR sidecar 빌드(W1b, docs/plans/web-osr-backend.md) — 두 갈래다.
//!
//! ① CEF 를 모르는 부분(명령 상자·명령 처리)의 시험은 **기본 `test`** 에 건다. SDK 없이 어느 호스트에서나 돈다.
//! ② `maru-web-host`·`maru-web-helper`·판정자는 `-Dcef-sdk=<경로>` 가 있을 때만 `web-sidecar` 스텝이 만든다.
//!    CEF 는 프로젝트 규칙 「의존성」 예외 ⑤ 이라 기본 빌드·`mise run check` 는 SDK 없이 돈다. SDK 는
//!    `tools/cef-sdk-fetch.sh` 가 해시를 확인해 캐시에 푼다(opt-in 받기 — 까닭은 그 스크립트 머리).

const std = @import("std");
const Translator = @import("translate_c").Translator;
const support = @import("support.zig");
const addProjectTest = support.addProjectTest;
const installPath = support.installPath;

pub const Context = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    test_step: *std.Build.Step,
    /// macOS CI 잡이 도는 `test-macos-only` — macOS 전용 시험은 여기에도 짝으로 붙인다(ubuntu `check` 는 못 만든다).
    macos_only_test_step: *std.Build.Step,
    /// macOS SDK 경로(build.zig 가 구한 것). host 는 `maru` 모듈을 안 받으므로 프레임워크 경로를 직접 붙인다.
    macos_sdk: ?[]const u8,
    /// maru 버전(`build.zig.zon`) — `maru-chromium` manifest 에 적는다.
    maru_version: []const u8,
};

/// ① 의 시험 수(inbox 2 + dispatch 8 + registry 3 + title_gate 2 + ring_receiver 9 + ring_producer 3 + input_map 2 + dialog_table 4 + unsandboxed_policy 4 + datalist_page 3 + devtools_table 15 + devtools_frames 3 + devtools_link 3 + shot_plan 11 + console_gate 16 + net_gate 23 + net_body_table 267 + net_body_sw 38 + out_queue 4 + net_block_table 14 + sw_share 3 + net_domain 27 + net_block_review_tests 27 + net_block_review_b4_tests 7 + net_block_review_a5_tests 10 + net_block_review_a6_tests 2 + net_block_review_a7_tests 1 + nav_exempt 4 + net_mock_table 14 + emu_plan 33 + geo_slot 4 + proc_share 11 + trace_plan 6 + events 1 + site_pattern 1(사이트 권한 창 — 2026-11-18) + 입구 파일의 `test {}` 블록 1 — W9e② 가 devtools_table 1·net_domain 5(옛 W9e② 의 넷 중 렌더러 죽음 시험 하나를 main 의 다시 맞추기 꼴로 바꾸고, 옮길 때 ByRule 의 먼저 적는 짝 하나를 더했다)·nav_exempt 2·emu_plan 5(옮길 때 하나 — 홉 기다림의 네트워크 조건)를 늘리고 proc_share 11·trace_plan 6 을 더했다; (g) 흉내 전용 세션이 emu_plan 7 을 더했다; 「막기도 넓히기」(2026-11-18)가 옛 D2 토큰·다툼·읽기 목록의 시험을 지웠다 — net_block_table 18→14·net_block_review_tests 38→27·a5 11→10·a6 4→2·a7 4→1; 실패한 이동의 주소(2026-11-18)가 dialog_table 1 을 더했다; iframe 업로드(2026-11-20)가 devtools_table 2 와 devtools_frames 3 을 더했다; DevTools(2026-12-23)가 devtools_link 3 을 더했다; 스크린샷 면 키우기(2026-12-25)가 shot_plan 10·emu_plan 2·devtools_table 1·registry 1 을 더했다). 시험을 더하거나 빼면 같이 고친다 —
/// 조용히 빠지는 것을 러너가 잡는다.
const pure_test_count = 582;

pub fn register(b: *std.Build, ctx: Context) void {
    const protocol_mod = b.createModule(.{
        .root_source_file = b.path("src/session/web_sidecar/root.zig"),
        .target = ctx.target,
        .optimize = ctx.optimize,
    });

    const pure_tests = addProjectTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/platform/macos/web_sidecar/pure_tests.zig"),
            .target = ctx.target,
            .optimize = ctx.optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "web_sidecar_protocol", .module = protocol_mod }},
        }),
    });
    // 링 시험(ring_receiver·ring_producer)은 실제 IOSurface 를 만든다.
    linkMacosFrameworks(b, ctx, pure_tests, &.{ "IOSurface", "CoreFoundation" });
    const run_pure_tests = b.addRunArtifact(pure_tests);
    run_pure_tests.addArg(b.fmt("--maru-expect-tests={d}", .{pure_test_count}));
    const pure_step = b.step("test-web-sidecar", "Run web OSR sidecar tests that need no CEF SDK");
    pure_step.dependOn(&run_pure_tests.step);
    // manifest 생성기는 빌드하는 기계에서 돈다(교차 빌드에서도) — 대상이 아니라 host 로 만든다.
    const host_protocol_mod = b.createModule(.{
        .root_source_file = b.path("src/session/web_sidecar/root.zig"),
        .target = b.graph.host,
        .optimize = .debug,
    });
    const manifest_mod = b.createModule(.{
        .root_source_file = b.path("tools/web_sidecar_manifest.zig"),
        .target = b.graph.host,
        .optimize = .debug,
        .imports = &.{.{ .name = "web_sidecar_protocol", .module = host_protocol_mod }},
    });
    const manifest_tests = addProjectTest(b, .{ .root_module = manifest_mod });
    const run_manifest_tests = b.addRunArtifact(manifest_tests);
    run_manifest_tests.addArg("--maru-expect-tests=1");
    pure_step.dependOn(&run_manifest_tests.step);
    // kqueue·mach·IOSurface 를 쓰는 macOS 전용 시험이다 — 다른 대상의 기본 test 에는 걸지 않는다. macOS CI 잡은
    // `test-macos-only` 만 돌리므로 거기에도 짝으로 붙인다(한 줄 `if` 로 두었을 때 CI 어디에서도 안 돌았다 — W7a1 적대 검증 8 차).
    if (ctx.target.result.os.tag == .macos) {
        ctx.test_step.dependOn(&run_pure_tests.step);
        ctx.macos_only_test_step.dependOn(&run_pure_tests.step);
    }
    ctx.test_step.dependOn(&run_manifest_tests.step); // manifest 생성기는 순수 Zig — 어느 대상에서나 돈다

    const sidecar_step = b.step("web-sidecar", "Build maru-web-host/helper and the W1b judge into zig-out/web-sidecar (needs -Dcef-sdk)");
    const sdk = b.option([]const u8, "cef-sdk", "CEF SDK directory for the web OSR sidecar (tools/cef-sdk-fetch.sh prints it)") orelse {
        sidecar_step.dependOn(&b.addFail("web-sidecar 는 -Dcef-sdk=<경로> 가 필요하다 — `mise run web-sidecar-sdk` 가 받아 경로를 알려 준다").step);
        return;
    };
    if (ctx.target.result.os.tag != .macos) {
        sidecar_step.dependOn(&b.addFail("web-sidecar 는 macOS 대상에서만 만든다").step);
        return;
    }

    const host = sidecarExe(b, ctx, sdk, protocol_mod, "maru-web-host", "src/platform/macos/web_sidecar/host_main.zig");
    // 픽셀 링(W2) — IOSurface 세 장을 만들고 mach 로 넘긴다. ApplicationServices 는 인쇄 대상(PMSession — `print_panel.zig`). helper 는 샌드박스 전 적재를 줄이려 붙이지 않는다.
    linkMacosFrameworks(b, ctx, host, &.{ "IOSurface", "CoreFoundation", "AppKit", "ApplicationServices" });
    // W6c: 우클릭 메뉴의 복사(링크·이미지 주소·이미지)를 클립보드에 쓴다 — Objective-C 런타임을 직접 부른다(`pasteboard.zig`).
    linkObjc(b, ctx, host);
    const helper = sidecarExe(b, ctx, sdk, protocol_mod, "maru-web-helper", "src/platform/macos/web_sidecar/helper_main.zig");
    const judge = b.addExecutable(.{
        .name = "maru-web-judge",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/web_sidecar_judge/main.zig"),
            .target = ctx.target,
            .optimize = ctx.optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "web_sidecar_protocol", .module = protocol_mod }},
        }),
    });
    support.attachArrayRepeatImports(b, judge.root_module);
    // 판정자는 host 의 창 수(CGWindowList)를 세고, maru 역할로 픽셀 링을 받는다(IOSurface).
    linkMacosFrameworks(b, ctx, judge, &.{ "CoreGraphics", "CoreFoundation", "IOSurface", "AppKit" });
    // W6c: host 가 판정자 전용 이름의 클립보드에 쓴 것을 읽는다(`MARU_WEB_TEST_PASTEBOARD`).
    linkObjc(b, ctx, judge);
    judge.root_module.addImport("web_sidecar_pasteboard", b.createModule(.{
        .root_source_file = b.path("src/platform/macos/web_sidecar/pasteboard.zig"),
        .target = ctx.target,
        .optimize = ctx.optimize,
        .link_libc = true,
    }));
    judge.root_module.addImport("web_sidecar_ring", b.createModule(.{
        .root_source_file = b.path("src/platform/macos/web_sidecar/ring.zig"),
        .target = ctx.target,
        .optimize = ctx.optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "web_sidecar_protocol", .module = protocol_mod }},
    }));

    // 2026-11-20 iframe·폴더 업로드: 앱이 보내는 격리 world 함수(`web_cdp_upload_js` — 아무것도 import 하지 않는 글 상수)를 판정자가 실제 CEF 에 댄다.
    judge.root_module.addImport("web_cdp_upload_js", b.createModule(.{
        .root_source_file = b.path("src/platform/macos/web_cdp_upload_js.zig"),
        .target = ctx.target,
        .optimize = ctx.optimize,
    }));
    // W9e②: 조건의 주인 판정(`control_self_origin` — 앱이 쓰는 그 함수)을 진짜 자식 프로세스에 댄다.
    judge.root_module.addImport("control_self_origin", b.createModule(.{
        .root_source_file = b.path("src/session/control_self_origin.zig"),
        .target = ctx.target,
        .optimize = ctx.optimize,
    }));
    // W9e②: maru 의 trace 거르기(`web_osr_trace.filter`)를 판정자가 받은 gzip 에 댄다 — 거르기는 와이어 정의를 상대 경로로 가져오므로
    // `web_sidecar_protocol` 모듈을 쓰는 판정자와 한 실행 파일에 둘 수 없다(한 파일은 한 모듈에만 — 보조 실행 파일).
    const trace_filter = b.addExecutable(.{
        .name = "maru-web-trace-filter",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/web_sidecar_judge/trace_filter_main.zig"),
            .target = ctx.target,
            .optimize = ctx.optimize,
            .link_libc = true,
        }),
    });
    trace_filter.root_module.addImport("web_osr_trace", b.createModule(.{
        .root_source_file = b.path("src/session/web_osr_trace.zig"),
        .target = ctx.target,
        .optimize = ctx.optimize,
        .link_libc = true,
    }));
    support.attachArrayRepeatImports(b, trace_filter.root_module);

    const dest: std.Build.InstallDir = .{ .custom = "web-sidecar" };
    for ([_]*std.Build.Step.Compile{ host, helper, judge, trace_filter }) |artifact| {
        sidecar_step.dependOn(&b.addInstallArtifact(artifact, .{ .dest_dir = .{ .override = dest } }).step);
    }
    sidecar_step.dependOn(copyFramework(b, sdk, dest));

    // W7a1: `maru-chromium` 설치물 — host·helper·프레임워크에 CEF·Chromium 라이선스와 manifest 를 더한다(판정자는 뺀다).
    // formula 는 이 디렉터리를 그대로 `libexec` 에 둔다(maru 는 `opt/maru-chromium/libexec/maru-web-host` 를 찾는다).
    // formula 는 기본 prefix 로 빌드해 `zig-out/maru-chromium/*` 를 `libexec` 로 옮기고 `-Doptimize=ReleaseFast` 를 준다
    // (`--prefix libexec` 면 `libexec/maru-chromium/` 이 되어 maru 가 못 찾는다 — W7a1 적대 검증).
    const dist_step = b.step("web-sidecar-dist", "Build the maru-chromium install tree into zig-out/maru-chromium (needs -Dcef-sdk; formulas add -Doptimize=ReleaseFast)");
    const dist: std.Build.InstallDir = .{ .custom = "maru-chromium" };
    // 옛 빌드가 남긴 파일(이름이 바뀐 것 등)이 설치물에 섞이지 않게 먼저 비운다 — 아래 설치는 모두 이 뒤에 온다.
    const clean_dist = b.addSystemCommand(&.{ "/bin/rm", "-rf" });
    clean_dist.addDirectoryArg2(installPath(b, dist, ""), .{ .make_absolute = true });
    var dist_installs: [5]*std.Build.Step = undefined;
    for ([_]*std.Build.Step.Compile{ host, helper }, 0..) |artifact, i| {
        dist_installs[i] = &b.addInstallArtifact(artifact, .{ .dest_dir = .{ .override = dist } }).step;
    }
    dist_installs[2] = copyFramework(b, sdk, dist);
    // CEF 는 BSD(LICENSE.txt), Chromium 과 그 제3자 라이선스 전부는 CREDITS.html 이다 — 둘 다 재배포 의무다.
    dist_installs[3] = &b.addInstallFileWithDir(.{ .cwd_relative = b.fmt("{s}/LICENSE.txt", .{sdk}) }, dist, "licenses/CEF-LICENSE.txt").step;
    dist_installs[4] = &b.addInstallFileWithDir(.{ .cwd_relative = b.fmt("{s}/CREDITS.html", .{sdk}) }, dist, "licenses/CHROMIUM-CREDITS.html").step;
    const manifest_exe = b.addExecutable(.{ .name = "web-sidecar-manifest", .root_module = manifest_mod });
    const make_manifest = b.addRunArtifact(manifest_exe);
    const manifest_file = make_manifest.addOutputFileArg("maru-chromium.json");
    make_manifest.addFileArg(.{ .cwd_relative = b.fmt("{s}/include/cef_version.h", .{sdk}) });
    make_manifest.addFileArg(.{ .cwd_relative = b.fmt("{s}/Release/Chromium Embedded Framework.framework/Chromium Embedded Framework", .{sdk}) });
    make_manifest.addArg(switch (ctx.target.result.cpu.arch) {
        .aarch64 => "arm64",
        .x86_64 => "x86_64",
        else => @panic("maru-chromium 은 arm64·x86_64 macOS 만 만든다"),
    });
    make_manifest.addArg(ctx.maru_version);
    const install_manifest = &b.addInstallFileWithDir(manifest_file, dist, "maru-chromium.json").step;
    // W7b: 다 깐 뒤 Mach-O 를 Homebrew 가 고칠 것이 없는 모양(dylib·프레임워크 ID 를 `@rpath/…`)으로 맞추고 재서명·확인한다
    // — Homebrew 의 소스 설치 relocation 이 CEF dylib 에서 중간에 실패해 프레임워크 서명을 깨뜨렸다(9 차 적대 검증 실측).
    const fix_macho = b.addSystemCommand(&.{ "/bin/sh", "tools/web-sidecar-dist-macho.sh" });
    fix_macho.setCwd(b.path("."));
    fix_macho.addDirectoryArg2(installPath(b, dist, ""), .{ .make_absolute = true });
    fix_macho.has_side_effects = true;
    for (dist_installs ++ [_]*std.Build.Step{install_manifest}) |install| {
        install.dependOn(&clean_dist.step);
        fix_macho.step.dependOn(install);
    }
    dist_step.dependOn(&fix_macho.step);
}

/// 프레임워크는 실행 파일 옆에 **실제 파일**로 둔다 — 샌드박스는 링크를 실제 경로로 풀어 그 밖을 못 읽는다(C1 실측).
/// APFS 복제(cp -c)라 323MB 라도 즉시 끝난다.
fn copyFramework(b: *std.Build, sdk: []const u8, dest: std.Build.InstallDir) *std.Build.Step {
    const framework_name = "Chromium Embedded Framework.framework";
    const copy_framework = b.addSystemCommand(&.{ "/bin/sh", "-c", "rm -rf \"$1\" && mkdir -p \"$(dirname \"$1\")\" && cp -Rc \"$2\" \"$1\"", "sh" });
    copy_framework.addDirectoryArg2(installPath(b, dest, framework_name), .{ .make_absolute = true });
    copy_framework.addArg(b.fmt("{s}/Release/{s}", .{ sdk, framework_name }));
    return &copy_framework.step;
}

fn sidecarExe(
    b: *std.Build,
    ctx: Context,
    sdk: []const u8,
    protocol_mod: *std.Build.Module,
    name: []const u8,
    root: []const u8,
) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(root),
            .target = ctx.target,
            .optimize = ctx.optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "web_sidecar_protocol", .module = protocol_mod }},
        }),
    });
    const cef_header = b.addWriteFiles().add("maru_cef_translate.h",
        \\#define CEF_API_VERSION 15600
        \\#include "include/cef_api_hash.h"
        \\#include "include/capi/cef_app_capi.h"
        \\#include "include/capi/cef_command_line_capi.h"
        \\#include "include/capi/cef_task_capi.h"
        \\#include "include/capi/cef_browser_capi.h"
        \\#include "include/capi/cef_client_capi.h"
        \\#include "include/capi/cef_life_span_handler_capi.h"
        \\#include "include/capi/cef_render_handler_capi.h"
        \\#include "include/capi/cef_display_handler_capi.h"
        \\#include "include/capi/cef_load_handler_capi.h"
        \\#include "include/capi/cef_request_handler_capi.h"
        \\#include "include/capi/cef_browser_process_handler_capi.h"
        \\#include "include/capi/cef_frame_capi.h"
        \\#include "include/capi/cef_context_menu_handler_capi.h"
        \\#include "include/capi/cef_parser_capi.h"
        \\#include "include/capi/cef_render_process_handler_capi.h"
        \\#include "include/capi/cef_v8_capi.h"
        \\#include "include/capi/cef_process_message_capi.h"
        \\#include "include/capi/cef_resource_request_handler_capi.h"
        \\#include "include/capi/cef_request_context_handler_capi.h"
        \\#include "include/capi/cef_request_context_capi.h"
        \\#include "include/internal/cef_string_multimap.h"
        \\
    );
    const target = exe.root_module.resolved_target.?;
    const cef_api = Translator.init(b.dependency("translate_c", .{}), .{
        .name = b.fmt("maru-cef-api-{s}-{s}-{s}", .{
            @tagName(target.result.cpu.arch),
            @tagName(target.result.os.tag),
            @tagName(ctx.optimize),
        }),
        .c_source_file = cef_header,
        .target = target,
        .optimize = ctx.optimize,
        .link_libc = true,
    });
    cef_api.addIncludePath(.{ .cwd_relative = sdk });
    cef_api.addIncludePath(b.path("src/platform/macos/web_sidecar/shim"));
    exe.root_module.addImport("cef_c", cef_api.mod);
    // Zig 0.17 의 호환 모듈(`array_repeat`·`type_info_fields`) — host·helper 의 파일도 쓴다(판정자와 같은 이유).
    support.attachArrayRepeatImports(b, exe.root_module);
    // 헤더만 쓴다 — 함수는 실행 중에 dlopen 한 프레임워크에서 찾으므로 프레임워크를 링크하지 않는다.
    exe.root_module.addIncludePath(.{ .cwd_relative = sdk });
    exe.root_module.addIncludePath(b.path("src/platform/macos/web_sidecar/shim"));
    // 머리(load command) 뒤에 여유를 둔다 — zig 는 x86_64 대상에 서명을 붙이지 않고 머리 여유도 8 바이트(ReleaseSmall 은 0)뿐이라, 설치물 단계
    // (`tools/web-sidecar-dist-macho.sh`)가 `codesign` 으로 서명을 붙이면 16 바이트 `LC_CODE_SIGNATURE` 가 `__text` 첫 바이트를
    // 덮어써 host 가 뜨자마자 죽었다(W7b 5 차 적대 검증 — Rosetta 로 실측).
    exe.headerpad_max_install_names = true;
    return exe;
}

/// Objective-C 런타임(`libobjc`). 경로는 SDK 절대경로(`<SDK>/usr/lib`)로 준다 — Zig 0.17 에는 sysroot 가 없어 `/usr/lib` 만
/// 주면 호스트 `/usr/lib` 에서 `libobjc` 를 찾다 실패한다(sidecar 대상은 macOS 11.0 이라 cross — build.zig 의 SDK 주석 (3)).
fn linkObjc(b: *std.Build, ctx: Context, artifact: *std.Build.Step.Compile) void {
    if (ctx.macos_sdk) |macos_sdk| artifact.root_module.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/usr/lib", .{macos_sdk}) });
    artifact.root_module.linkSystemLibrary("objc", .{});
}

fn linkMacosFrameworks(b: *std.Build, ctx: Context, artifact: *std.Build.Step.Compile, names: []const []const u8) void {
    if (ctx.macos_sdk) |macos_sdk| artifact.root_module.addSystemFrameworkPath(.{ .cwd_relative = b.fmt("{s}/System/Library/Frameworks", .{macos_sdk}) });
    for (names) |name| artifact.root_module.linkFramework(name, .{});
}
