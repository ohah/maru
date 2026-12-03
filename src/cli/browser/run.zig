//! `maru browser <cmd>` **러너** — 파싱된 명령을 컨트롤 소켓에 왕복시키고 결과를 사람에게 낸다(§9.6 CLI-2).
//!
//! **왜 `browser.zig`가 아니라 여기인가.** 그 파일은 "L2 순수: std + control_plane만, 소켓/OS 0"을 계약으로
//! 선언한다 — 파싱·요청 조립·응답 렌더·stream validator가 테스트 가능한 이유가 그 순수성이다. 러너는 fd에서
//! 읽고 파일을 쓰므로 그 계약을 깬다. 그래서 순수 절반은 `browser.zig`에 두고, impure 절반만 이 파일이 가진다
//! (`session_host.zig` + `session_host/`, `app_session.zig` + `app_session/`와 같은 facade+폴더 관용구).
//!
//! **연결 수립은 여기서 하지 않는다** — 소켓 발견·connect·`auth.self`·요청 전송은
//! [`control_client`](../control_client.zig)가 한 곳에서 하고, 이 파일은 그것이 돌려준 fd를 받아 쓴다.
//! 다만 **수신 쪽 `read`와 `close`는 이 파일이 직접 한다**(`std.c.read`·`std.c.close`) — 프레임을 얼마나
//! 더 읽을지는 validator의 상태가 정하므로 그 루프를 연결 계층으로 올리면 수신 상태 기계가 둘로 갈린다.
//! 즉 이 파일의 책임은 **응답 수신 상태 기계**다: 프레임을 validator에 먹이고, chunk를 재조립하고,
//! 검증이 끝난 뒤에만 stdout이나 `--out` 파일로 공개한다.
//!
//! 그래서 이 파일은 `cli/`의 순수 규칙에서 면제된 두 파일 중 하나다. 그 예외 목록은 산문이 아니라
//! [`tests/boundary/cli_purity.zig`](../../../tests/boundary/cli_purity.zig)가 기계로 고정한다.
//!
//! **grant 대기**: browser 요청은 세션 cap이 없어 needs_grant→서버 held→확인 모달이다. 아래 read들이 사용자가
//! 모달을 클릭할 때까지 블록한다(§9.2 Model B) — 짧은 타임아웃을 걸면 안 된다.
const array_repeat = @import("array_repeat");

const std = @import("std");
const builtin = @import("builtin");
const browser = @import("../browser.zig");
const control_client = @import("../control_client.zig");
const out_path = @import("../out_path.zig");
const control_browser = @import("../../session/control_browser.zig");
const cp = @import("../../session/control_plane.zig");

/// 결과 바이트가 어디로 가나 — `process` 는 이 프로세스의 stdout(사람의 터미널이나 에이전트의 파이프), `capture` 는 부른 쪽이 받아
/// 다른 꼴로 싣는다(`maru mcp` — screenshot 바이트를 이미지 결과로). `process` 만 `browser.cliOutputRefusal` 을 지킨다(M5).
pub const Sink = enum { process, capture };

/// `maru browser <cmd>` 진입점. `runSessionCli` 동형 — 인자 수집 → `browser.parse` → help/요청 분기.
pub fn run(
    io: std.Io,
    allocator: std.mem.Allocator,
    args: anytype,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    sink: Sink,
) !void {
    var collected: std.ArrayList([]const u8) = .empty;
    defer {
        for (collected.items) |s| allocator.free(s);
        collected.deinit(allocator);
    }
    while (args.next()) |a| try collected.append(allocator, try allocator.dupe(u8, a));

    var diag: browser.Diag = .{};
    const parsed = browser.parseDiag(collected.items, &diag) catch |err| {
        try writeUsage(stderr, err, diag);
        return error.UnknownCommand;
    };
    // 앱에 닿기 전에(`--out` 판정과 같은 자리) — 확인 창도 뜨지 않는다.
    if (sink == .process) if (browser.cliOutputRefusal(parsed)) |why| {
        try writeCommandHead(stderr, diag.command);
        try stderr.print("{s}\n", .{why});
        try stderr.flush();
        return error.UnknownCommand;
    };
    switch (parsed) {
        .help => |topic| {
            try writeHelp(stdout, topic);
            try stdout.flush();
        },
        .request => |req| try runRequest(io, allocator, req, stdout, stderr),
        .screenshot => |shot| try runScreenshot(io, allocator, shot, stdout, stderr),
        .trace => |t| try runTrace(io, allocator, t, stdout, stderr), // W9e②
        // 컨트롤 소켓이 없는 빌드(Windows) — 줄을 읽기 전에 끝낸다. comptime 이라 repl(`std.c.read` 에 HANDLE 을 넘기던 읽기)이 그 빌드에서
        // 분석되지 않는다(W9f 적대 리뷰 5 회차).
        .repl => |r| if (control_client.gate) |reason| return control_client.noInstance(stderr, reason) else runRepl(io, allocator, r.surface, null, stdout, stderr) catch |e| switch (e) {
            error.WriteFailed => {}, // 출력을 받는 쪽이 닫았다(`| head` 등) — 조용히 끝낸다(W9f 적대 리뷰 1 회차)
            else => return e,
        },
    }
}

/// 파싱 실패의 이유 한 줄(`writeUsage`·`maru mcp` 가 쓴다 — MCP 도구 결과에는 도움말 전체 대신 이것만).
pub fn usageReason(err: browser.ParseError) []const u8 {
    return switch (err) {
        error.MissingSubcommand => "a subcommand is required",
        error.UnknownSubcommand => "unknown subcommand",
        error.DuplicateSurface => "--surface may only be specified once",
        error.MissingSurface => "--surface <id> is required",
        error.InvalidSurface => "the surface id must be a non-negative integer",
        error.MissingSurfaceValue => "--surface needs a value",
        error.MissingUrl => "navigate needs a url",
        error.MissingScript => "exec needs a script",
        error.MissingArgsValue => "exec --args needs a JSON array value",
        error.InvalidArgs => "exec --args must be a valid JSON array",
        error.ArgsTooDeep => "exec --args nests deeper than 128 levels inside the array",
        error.MissingMaxResultBytesValue => "exec --max-result-bytes needs a value",
        error.InvalidMaxResultBytes => "exec --max-result-bytes must be an integer in 1..16777216",
        error.MissingOutValue => "--out needs a value", // screenshot·exec·network-request 가 함께 쓴다(W9d② 20 회 검증 N3 — 전에는 늘 screenshot 이라 했다)
        error.MissingRectValue => "screenshot --rect needs a value",
        error.MissingScaleValue => "screenshot --scale needs a value",
        error.InvalidRect => "--rect must be x,y,w,h (four numbers, w/h > 0)",
        error.InvalidScale => "--scale must be positive",
        error.MissingName => "--name is required",
        error.MissingKey => "--key is required",
        error.MissingSelector => "--selector is required",
        error.MissingLocator => "click/type/scroll/hover needs one of --selector, --ref, --role, --by-text or --by-label",
        error.ConflictingLocator => "give only one target: --selector, --ref (not for wait), --role, --by-text or --by-label",
        error.MissingWaitCondition => "wait needs --selector, --load, --role, --by-text or --by-label",
        error.ConflictingWaitCondition => "wait takes only one of --selector and --load (--load does not go with --visible or a locator)",
        error.InvalidDownloadKey => "--key must be a download key from maru browser downloads (an integer in 1..2^53-1)",
        error.InvalidDownloadAction => "download needs exactly one of --save, --discard, --cancel or --resume (--path goes only with --save)",
        error.MissingTimeoutValue => "--timeout needs a value",
        error.InvalidTimeout => "--timeout must be an integer in 1..25000 (ms)",
        error.MissingText => "type needs --text",
        error.LocatorOptionWithoutRole => "--name and --level go with --role; --exact and --nth go with --role, --by-text or --by-label",
        error.ExactWithoutName => "--exact needs --name",
        error.InvalidLocatorNumber => "--level must be 1..100 and --nth 0..1000000",
        error.MissingPressKey => "press needs --key (for example Enter, Shift+Tab or Meta+a)",
        error.MissingValue => "--value is required",
        error.MissingOptionValue => "the option needs a value",
        error.MissingMaxDepthValue => "snapshot --max-depth needs a value",
        error.InvalidMaxDepth => "--max-depth must be a non-negative integer",
        error.UnknownOption => "unknown option",
        error.UnexpectedArgument => "too many arguments",
        error.MissingAnswer => "handle-dialog needs --accept or --dismiss",
        error.ConflictingAnswer => "give only one of --accept and --dismiss",
        error.InvalidDialogToken => "--dialog must be a dialog token from `maru browser dialog` (a positive integer)",
        error.MissingPermissionAnswer => "permission needs --allow, --block or --dismiss",
        error.ConflictingPermissionAnswer => "give exactly one of --allow, --block and --dismiss",
        error.InvalidPermissionRequest => "--request must be a request number from `maru browser permissions` (a positive integer)",
        error.MissingFiles => "upload needs at least one file",
        error.TooManyFiles => "upload takes at most 10 files per call (a folder goes with --folder <dir>)",
        error.FolderWithFiles => "give either --folder <dir> or files, not both",
        error.TooManyFrames => "upload takes at most 4 --frame selectors (outermost iframe first)",
        error.FrameNeedsSelector => "inside a frame give the file input with --selector, or no locator for the frame's only file input",
        error.InvalidNetworkType => "--type takes request types separated by commas (document, iframe, stylesheet, script, image, font, xhr, media, worker, ...; at most 20)",
        error.InvalidMethod => "--method must be an HTTP method name like GET or POST",
        error.InvalidStatus => "--status must be a status code (100-599) or a class like 4xx",
        error.InvalidPage => "--page must be 0-10000 and --page-size 1-200",
        error.InvalidUrlFilter => "--url-contains must be 1-2048 bytes",
        error.MissingRequestId => "network-request needs --req <n> (a req number from maru browser network)",
        error.InvalidRequestId => "--req must be a req number from maru browser network (a positive integer)",
        error.InvalidBeforeReq => "--before-req must be the next_before_req of the previous page (a positive integer)",
        error.MissingRecordSwitch => "network-record needs exactly one of --on or --off",
        error.InvalidBodyBytes => "--max-bytes must be 1-65536",
        error.InvalidBodyOffset => "--offset must be 0-1048576 (a byte offset into the body)",
        error.OutWithOffset => "--out writes the whole body to the file — drop --offset (use --offset without --out to print one piece)",
        error.InvalidBlockAction => "network-block needs exactly one of --add <pattern>, --remove <pattern>, --rule <n>, --clear, --list or --strict on|off",
        error.InvalidBlockArgs => "network-block: --add/--remove take a pattern (scheme://host[:port]/path, * wildcards), --rule a rule number, --type goes with --add, --strict takes on or off; at most 32 patterns or rules",
        error.InvalidMockAction => "network-mock needs exactly one of --add <pattern>, --remove <pattern>, --rule <n>, --clear, --list or --strict on|off",
        error.InvalidTraceArgs => "trace: start takes --reload, --duration <1s-30s> and --no-screenshots; stop takes --out <file> and --json; status and abort take only --surface; give each once",
        error.InvalidEmulateArgs => "emulate: give each setting once (a value or --no-<setting>, not both); --platform and --client-hints go with --user-agent; --viewport is WxH[@dpr][,mobile][,touch][,landscape], --geolocation lat,lon[,acc] or unavailable; --clear and --get take no settings, and set needs at least one",
        error.InvalidMockArgs => "network-mock: --add/--remove take one pattern, --rule a rule number, --status a number, --header 'Name: value' (up to 32), one of --body/--body-file/--body-base64; response options and --type/--method go with --add, --strict takes on or off",
    };
}

/// 파싱 실패의 이유(줄바꿈 없이) — 모르는 옵션·남는 인자·모르는 명령이면 그 낱말까지(M8: 전에는 「unknown option」 만 말해 어느 것이
/// 틀렸는지 몰랐다), 값 없는 옵션이면 그 옵션 이름까지(`option '--x' needs a value` — 전에는 「the option needs a value」). 첫 낱말(`unknown option`·`unknown subcommand`·`too many arguments`)은 그대로 둔다 — 이미 설치된 스킬이 그 글로 줄을 찾는다.
/// 한 번짜리 CLI(`writeUsage`)·repl·`maru mcp` 가 모두 이것을 쓴다.
pub fn writeParseReason(w: *std.Io.Writer, err: browser.ParseError, diag: browser.Diag) std.Io.Writer.Error!void {
    switch (err) {
        error.UnknownOption => if (diag.token) |t| {
            try w.writeAll("unknown option ");
            return browser.writeArgToken(w, t);
        },
        error.UnexpectedArgument => if (diag.token) |t| {
            try w.writeAll("too many arguments: ");
            try browser.writeArgToken(w, t);
            return w.writeAll(" was not expected");
        },
        error.UnknownSubcommand => if (diag.command) |c| {
            try w.writeAll("unknown subcommand ");
            return browser.writeArgToken(w, c);
        },
        error.MissingOptionValue => if (diag.token) |t| {
            try w.writeAll("option ");
            try browser.writeArgToken(w, t);
            return w.writeAll(" needs a value");
        },
        else => {},
    }
    try w.writeAll(usageReason(err));
}

/// 오류 머리 `maru browser <명령>: ` — 명령을 알 때만 이름을 붙인다(`--out` 판정의 `maru browser screenshot:` 과 같은 꼴).
fn writeParseErrorHead(w: *std.Io.Writer, err: browser.ParseError, diag: browser.Diag) std.Io.Writer.Error!void {
    return writeCommandHead(w, if (err == error.MissingSubcommand or err == error.UnknownSubcommand) null else diag.command);
}

fn writeCommandHead(w: *std.Io.Writer, command: ?[]const u8) std.Io.Writer.Error!void {
    const c = command orelse return w.writeAll("maru browser: ");
    var buf: [64]u8 = undefined;
    try w.print("maru browser {s}: ", .{buf[0..displaySafeName(c, &buf)]});
}

/// 명령 이름(알려진 명령만 오므로 ASCII 소문자·`-`)을 그대로 — 그 밖의 글자는 뺀다(방어).
fn displaySafeName(name: []const u8, out: []u8) usize {
    var n: usize = 0;
    for (name) |ch| {
        if (n == out.len) break;
        if (std.ascii.isLower(ch) or ch == '-') {
            out[n] = ch;
            n += 1;
        }
    }
    return n;
}

/// `--help` 의 글 — 주제가 없으면 전역 help, `repl` 이면 repl 의 명령(use·exit·help)부터 전역 help 까지(W9f 적대 리뷰 4 회차 — 안에서
/// help 를 쳐야만 보였다; repl 안에서 모든 명령을 쓰므로 전역 목록이 필요하다), 그 밖은 그 명령의 help(M4).
fn writeHelp(w: *std.Io.Writer, topic: ?[]const u8) std.Io.Writer.Error!void {
    if (topic) |t| {
        if (!std.mem.eql(u8, t, "repl")) {
            if (try browser.writeCommandHelp(w, t)) return;
        } else try w.writeAll(repl_help);
    }
    try w.writeAll(browser.browser_help);
}

/// 파싱 실패의 이유 줄 뒤에 붙는 안내 — 모르는 명령이면 명령 목록 한 줄, 명령을 알면 그 명령의 help 몇 줄(사용자 결정 D2: 전에는 전역
/// help 9.4 KB 를 통째로 냈다 — 오타 하나에 에이전트 맥락이 그만큼 찼다). 명령이 없으면(`maru browser` 맨몸) 아무것도 — 부른 쪽이 정한다.
fn writeParseFollowUp(w: *std.Io.Writer, err: browser.ParseError, diag: browser.Diag) std.Io.Writer.Error!void {
    switch (err) {
        error.MissingSubcommand => {},
        error.UnknownSubcommand => try browser.writeCommandList(w),
        else => if (diag.command) |c| {
            _ = try browser.writeCommandHelp(w, c);
        },
    }
}

/// `maru browser` 파싱 실패 시 사유 + 안내를 stderr에 낸다(`writeSessionCliUsage` 동형). 명령 없이 부르면(`maru browser`) 전역 help.
pub fn writeUsage(stderr: *std.Io.Writer, err: browser.ParseError, diag: browser.Diag) !void {
    try writeParseErrorHead(stderr, err, diag);
    try writeParseReason(stderr, err, diag);
    try stderr.writeAll("\n");
    if (err == error.MissingSubcommand) {
        try stderr.writeAll("\n");
        try stderr.writeAll(browser.browser_help);
    } else try writeParseFollowUp(stderr, err, diag);
    try stderr.flush();
}

/// `maru browser navigate/get-url/exec/get-cookies`를 컨트롤 소켓에 왕복한다(§9.6 CLI-2). sessions와 **동형**(같은
/// `control_client.fetchResponse` 소켓 흐름 공유) — 요청 조립·응답 렌더만 `browser.zig`.
/// W9e②: 이 프로세스가 오래 사는 세션(`maru mcp`·`maru browser repl`)이다 — 흉내의 CPU·네트워크 조건에 `holder:true` 를 싣는다(그 프로세스가
/// 끝나면 — MCP 연결이 끊기면 — 조건이 풀린다, 사용자 결정 7). 한 번짜리 CLI 는 거짓(부른 에이전트 프로세스가 주인).
pub var session_holder: bool = false;

fn runRequest(
    io: std.Io,
    allocator: std.mem.Allocator,
    req: browser.Request,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    if (req == .exec) return runExecuteScript(io, allocator, req.exec, stdout, stderr);
    if (req == .emulate and session_holder and !req.emulate.holder) {
        var e = req.emulate;
        e.holder = true;
        return runPlainRequest(io, allocator, .{ .emulate = e }, stdout, stderr);
    }
    // §9.5.10 통일: inline이 method-특화 wrapper인 메서드(snapshot·console)는 bounded transfer라 chunk 재조립 러너로 간다.
    if (req == .snapshot) return runWrappedResult(io, allocator, req, cp.browser_snapshot_chunk_method, "snapshot", .snapshot, stdout, stderr);
    if (req == .console) return runWrappedResult(io, allocator, req, cp.browser_console_chunk_method, "console", .console, stdout, stderr);
    // W9c③: 상대 경로는 이 프로세스의 현재 폴더로 붙인다(앱은 절대 경로만 받는다 — 상대 경로는 Chromium 이 렌더러를 죽였다).
    // 다운로드의 저장 자리: 상대 경로는 이 프로세스의 현재 폴더로 붙인다(앱은 절대 경로만 받는다 — 앱의 현재 폴더는 이 프로세스의 것과 다르다).
    if (req == .download and req.download.path != null and req.download.path.?[0] != '/') {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd: []const u8 = if (std.process.currentPath(io, &cwd_buf)) |n| cwd_buf[0..n] else |_| {
            try stderr.writeAll("error: cannot read the current directory to resolve a relative --path\n");
            try stderr.flush();
            return error.UnknownCommand;
        };
        const abs = if (cwd.len > 0 and cwd[cwd.len - 1] == '/') try std.fmt.allocPrint(allocator, "{s}{s}", .{ cwd, req.download.path.? }) else try std.fmt.allocPrint(allocator, "{s}/{s}", .{ cwd, req.download.path.? });
        defer allocator.free(abs);
        var d = req.download;
        d.path = abs;
        return runPlainRequest(io, allocator, .{ .download = d }, stdout, stderr);
    }
    if (req == .upload) {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd: []const u8 = if (std.process.currentPath(io, &cwd_buf)) |n| cwd_buf[0..n] else |_| {
            try stderr.writeAll("error: cannot read the current directory to resolve relative paths\n");
            try stderr.flush();
            return error.UnknownCommand;
        };
        const abs = try browser.absolutizeUpload(allocator, req.upload, cwd);
        defer browser.freeUpload(allocator, abs);
        return runPlainRequest(io, allocator, .{ .upload = abs }, stdout, stderr);
    }
    // W9d④: `--body-file` 은 이 CLI 가 읽어 인라인으로 싣는다(경로는 보내지 않는다 — 같은 uid 의 다른 프로세스가 바꿀 수 있고, 앱의 현재 폴더는
    // 이 프로세스의 것과 다르다). UTF-8 글이면 `body`, 아니면 `body_base64`.
    if (req == .network_mock and req.network_mock.body_file != null) {
        var cmd = req.network_mock;
        const path = cmd.body_file.?;
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(browser.max_mock_body_bytes + 1)) catch |e| {
            try stderr.print("error: cannot read --body-file {s}: {s}\n", .{ path, if (e == error.StreamTooLong) "larger than 512 KiB" else @errorName(e) });
            try stderr.flush();
            return error.UnknownCommand;
        };
        defer allocator.free(bytes);
        var b64: ?[]u8 = null;
        defer if (b64) |b| allocator.free(b);
        cmd.body_file = null;
        if (std.unicode.utf8ValidateSlice(bytes)) cmd.body = bytes else {
            const out = try allocator.alloc(u8, std.base64.standard.Encoder.calcSize(bytes.len));
            b64 = out;
            cmd.body_base64 = std.base64.standard.Encoder.encode(out, bytes);
        }
        return runPlainRequest(io, allocator, .{ .network_mock = cmd }, stdout, stderr);
    }
    // W9d②: 본문 전부를 파일로 — 조각(64 KiB)을 이어 받아 다 모은 뒤 0600 으로 원자적으로 쓴다(바이너리 본문은 이 길로만).
    if (req == .network_request and req.network_request.out != null) return runNetworkBodyOut(io, allocator, req.network_request, stdout, stderr);
    return runPlainRequest(io, allocator, req, stdout, stderr);
}

// ── W9e②: trace ───────────────────────────────────────────────────────────────────────────────────────────

/// 한 번에(`trace --surface N`)의 시작 뒤 기다림의 여유 — sidecar 가 시간이 되면 스스로 멈춘다.
const trace_run_slack_ms: u64 = 300;
/// 받는 gzip 의 상한(서버의 상한과 같다 — 16 MiB).
const trace_file_max: usize = 16 * 1024 * 1024;

fn traceError(stderr: *std.Io.Writer, msg: []const u8) error{UnknownCommand} {
    stderr.print("maru browser trace: {s}\n", .{msg}) catch {};
    stderr.flush() catch {};
    return error.UnknownCommand;
}

fn runTrace(io: std.Io, allocator: std.mem.Allocator, cmd: browser.TraceCmd, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    switch (cmd.action) {
        .start, .status, .abort => return runPlainRequest(io, allocator, .{ .trace = cmd }, stdout, stderr),
        .stop => {
            // `--out` 은 멈추기 전에 판정한다 — 멈춘 뒤에 「쓸 수 없다」 면 녹화가 사라진다.
            var out = try openOut(io, allocator, cmd.out, stderr, "trace", .cwd_or_temp);
            defer if (out) |*o| o.close(io);
            return traceStop(io, allocator, cmd, if (out) |*o| o else null, stdout, stderr);
        },
        .read => unreachable,
        .run => {
            // 파일 자리가 안 되면 기다리기 전에 실패한다(덮지 않는다 — 사용자 결정 1, 자리 — 2026-11-15).
            var out = try openOut(io, allocator, cmd.out, stderr, "trace", .cwd_or_temp);
            defer if (out) |*o| o.close(io);
            var start = cmd;
            start.action = .start;
            try runPlainRequest(io, allocator, .{ .trace = start }, stdout, stderr);
            const wait_ms: u64 = @as(u64, cmd.duration_ms orelse 5000) + trace_run_slack_ms;
            io.sleep(.fromMilliseconds(@intCast(wait_ms)), .awake) catch {};
            var stop = cmd;
            stop.action = .stop;
            return traceStop(io, allocator, stop, if (out) |*o| o else null, stdout, stderr);
        },
    }
}

/// `trace stop [--out f] [--json]` — 멈추고(결과를 기다린다) 요약을 내고, `--out` 이면 거른 gzip 을 256 KiB 씩 당겨(요청마다 인가를 다시 본다)
/// sha256 을 맞춘 뒤 `out`(앞서 판정한 자리)에 **새 파일로만** 쓴다(`writeOut`).
fn traceStop(io: std.Io, allocator: std.mem.Allocator, cmd: browser.TraceCmd, out: ?*const OutTarget, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    const request_bytes = try browser.buildTraceRequest(allocator, cmd, .{ .number = 1 });
    defer allocator.free(request_bytes);
    const resp = try control_client.fetchResponse(io, allocator, request_bytes, stderr);
    defer allocator.free(resp);
    var pm = cp.parseMessage(allocator, resp) catch return traceError(stderr, "the server returned a malformed answer");
    defer pm.deinit();
    const result = switch (pm.message) {
        .response => |r| r.result orelse {
            _ = browser.renderResponse(allocator, resp, .trace, stderr) catch false;
            stderr.flush() catch {};
            return error.UnknownCommand;
        },
        else => return traceError(stderr, "the server returned a malformed answer"),
    };
    if (result != .object) return traceError(stderr, "the server returned a malformed answer");
    const done = std.mem.eql(u8, if (result.object.get("state")) |v| (if (v == .string) v.string else "") else "", "done");
    if (cmd.json) {
        var aw: std.Io.Writer.Allocating = .init(allocator);
        defer aw.deinit();
        std.json.Stringify.value(result, .{}, &aw.writer) catch return error.OutOfMemory;
        try stdout.writeAll(aw.written());
        try stdout.writeAll("\n");
        try stdout.flush();
    } else {
        const ok = try browser.renderTrace(allocator, result.object, stdout);
        try stdout.flush();
        if (!ok) return error.UnknownCommand;
    }
    if (!done) return if (cmd.json) error.UnknownCommand else {};
    const target = out orelse return;
    const path = cmd.out.?;
    const file = result.object.get("file") orelse return traceError(stderr, "the trace has no file");
    if (file != .object) return traceError(stderr, "the trace has no file");
    const total: usize = @intCast(@max(0, (if (file.object.get("gz_bytes")) |v| (if (v == .integer) v.integer else -1) else -1)));
    const want_sha = if (file.object.get("sha256")) |v| (if (v == .string) v.string else "") else "";
    if (total == 0 or total > trace_file_max or want_sha.len != 64) return traceError(stderr, "the trace file size or digest is missing");
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(allocator);
    var rounds: usize = 0;
    while (bytes.items.len < total) : (rounds += 1) {
        if (rounds > total / (64 * 1024) + 8) return traceError(stderr, "the trace file did not arrive");
        var read_cmd = cmd;
        read_cmd.action = .read;
        read_cmd.offset = @intCast(bytes.items.len);
        const rb = try browser.buildTraceRequest(allocator, read_cmd, .{ .number = 1 });
        defer allocator.free(rb);
        const rr = try control_client.fetchResponse(io, allocator, rb, stderr);
        defer allocator.free(rr);
        var rpm = cp.parseMessage(allocator, rr) catch return traceError(stderr, "the server returned a malformed answer");
        defer rpm.deinit();
        const piece = switch (rpm.message) {
            .response => |r| r.result orelse {
                _ = browser.renderResponse(allocator, rr, .trace, stderr) catch false;
                stderr.flush() catch {};
                return error.UnknownCommand;
            },
            else => return traceError(stderr, "the server returned a malformed answer"),
        };
        if (piece != .object) return traceError(stderr, "the server returned a malformed answer");
        const off = if (piece.object.get("offset")) |v| (if (v == .integer) v.integer else -1) else -1;
        const ptotal = if (piece.object.get("total")) |v| (if (v == .integer) v.integer else -1) else -1;
        const data = if (piece.object.get("data")) |v| (if (v == .string) v.string else "") else "";
        if (off != bytes.items.len or ptotal != total) return traceError(stderr, "the trace file changed while reading it — stop again");
        const dec = std.base64.standard.Decoder;
        const n = dec.calcSizeForSlice(data) catch return traceError(stderr, "the server returned a malformed piece");
        if (n == 0 or bytes.items.len + n > total) return traceError(stderr, "the server returned a malformed piece");
        const old = bytes.items.len;
        try bytes.resize(allocator, old + n);
        dec.decode(bytes.items[old..], data) catch return traceError(stderr, "the server returned a malformed piece");
    }
    var sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes.items, &sha, .{});
    const hex = std.fmt.bytesToHex(sha, .lower);
    if (!std.mem.eql(u8, &hex, want_sha)) return traceError(stderr, "the trace file digest does not match — not written");
    writeOut(target, io, bytes.items) catch |e| return traceError(stderr, out_path.errorText(e));
    try stdout.print("wrote {s} ({d} bytes, gzip JSON — open it in Chrome DevTools' Performance panel)\n", .{ path, bytes.items.len });
    try stdout.flush();
}

// ── `--out` — 새 파일만, 자리 제한(사용자 결정 2026-11-15) ────────────────────────────────────────────────────
//
// 판정의 순수 절반(경로 모양·뿌리·숨은 이름·글)은 `out_path.zig` 가 갖고, 여기는 파일 시스템에 묻는 일만 한다:
// 부모 폴더를 **먼저 열고** 그 fd 의 정규 경로(`F_GETPATH`·`/proc/self/fd`)로 판정한 뒤, **같은 fd** 에 임시 파일을 만들어
// 다 쓰고 `link`(있으면 실패 — 대상 링크를 따라가지 않는다)로 이름을 붙인다. 판정한 폴더와 쓰는 폴더가 같은 inode 라
// 확인과 쓰기 사이에 경로를 바꿔치는 길이 없다. 판정은 앱에 닿기 **전에** 한다(`openOut`) — 거절이 앱 실행 여부와
// 무관하고, 승인 모달·trace 기다림 뒤에야 「쓸 수 없다」 가 나오지 않게.

/// 판정을 마친 `--out` — 부모 폴더 fd 와 끝 이름(`path` 의 조각). 쓰기까지 들고 간다.
const OutTarget = struct {
    dir: std.Io.Dir,
    leaf: []const u8,

    fn close(self: *OutTarget, io: std.Io) void {
        self.dir.close(io);
    }
};

/// 뿌리(현재 폴더·`$TMPDIR`·`/tmp`)와 홈의 정규 경로 — 이 프로세스의 cwd·환경에서 모은다. 열 수 없는 것은 빠진다(그 뿌리
/// 아래에는 못 쓴다 — 거절 쪽).
const OutPlaces = struct {
    cwd: ?[]u8 = null,
    temps: [2]?[]u8 = .{ null, null },
    home: ?[]u8 = null,
    view: [2][]const u8 = undefined,

    fn collect(io: std.Io, allocator: std.mem.Allocator) OutPlaces {
        var r: OutPlaces = .{};
        const cwd = std.Io.Dir.cwd();
        r.cwd = canonicalDir(io, allocator, cwd, ".");
        if (envAbsolute("TMPDIR")) |t| r.temps[0] = canonicalDir(io, allocator, cwd, t);
        r.temps[1] = canonicalDir(io, allocator, cwd, "/tmp");
        if (envAbsolute("HOME")) |h| r.home = canonicalDir(io, allocator, cwd, h);
        return r;
    }

    fn places(self: *OutPlaces) out_path.Places {
        var n: usize = 0;
        for (self.temps) |o| if (o) |p| {
            self.view[n] = p;
            n += 1;
        };
        return .{ .cwd = self.cwd, .temps = self.view[0..n], .home = self.home };
    }

    fn deinit(self: *OutPlaces, allocator: std.mem.Allocator) void {
        if (self.cwd) |p| allocator.free(p);
        for (self.temps) |o| if (o) |p| allocator.free(p);
        if (self.home) |h| allocator.free(h);
    }
};

/// 절대 경로인 환경 변수 값(비었거나 상대 경로면 없는 것으로 — 상대 `$TMPDIR` 가 cwd 를 뜻하게 두지 않는다).
fn envAbsolute(name: [*:0]const u8) ?[]const u8 {
    return absoluteOrNull(std.mem.span(std.c.getenv(name) orelse return null));
}

fn absoluteOrNull(v: []const u8) ?[]const u8 {
    return if (v.len > 0 and v[0] == '/') v else null;
}

/// 폴더를 열어 그 fd 의 정규 경로(링크·`..`·대소문자가 풀린 철자). 못 열면 null.
fn canonicalDir(io: std.Io, allocator: std.mem.Allocator, base: std.Io.Dir, path: []const u8) ?[]u8 {
    var dir = base.openDir(io, path, .{}) catch return null;
    defer dir.close(io);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = dir.realPath(io, &buf) catch return null;
    return allocator.dupe(u8, buf[0..n]) catch null;
}

/// `--out <path>` 을 판정한다(쓰기 전, 앱에 닿기 전). 통과하면 부모 폴더를 연 채 돌려준다. `base` 는 상대 경로의 기준(제품은 cwd),
/// `places` 는 정규 경로들.
fn prepareOutIn(base: std.Io.Dir, io: std.Io, path: []const u8, places: out_path.Places) !OutTarget {
    const parts = out_path.split(path) catch |e| switch (e) {
        // 폴더를 뜻하는 꼴: 있는 폴더면 「폴더다」, 아니면 「폴더를 뜻한다」(W9d② 재검증 3 차 N-h1·N-h3 의 글 그대로).
        error.DirectoryPath => {
            var directory = base.openDir(io, path, .{}) catch return error.DirectoryPath;
            directory.close(io);
            return error.IsDir;
        },
        else => |other| return other,
    };
    // 부모 폴더는 이미 있어야 한다(만들지 않는다). 가운데 조각의 링크는 따른다 — 판정은 따라간 끝의 정규 경로로 한다.
    var dir = try base.openDir(io, if (parts.dir.len == 0) "." else parts.dir, .{});
    errdefer dir.close(io);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try dir.realPath(io, &buf);
    try out_path.judge(buf[0..n], parts.leaf, places);
    // 그 이름에 무엇이 있으면(파일·폴더·FIFO·장치·끊긴 링크) 쓰지 않는다. `readLink` 로 묻는다 — 따라가지 않고, FIFO 를 열지
    // 않으며, Zig 0.17 Linux `statFile` 의 긴 조각 panic 길도 없다(끝 이름은 `split` 이 255 바이트로 막았다).
    var link_probe: [1]u8 = undefined;
    if (dir.readLink(io, parts.leaf, &link_probe)) |_| {
        // 링크: 폴더를 가리키면 폴더처럼, 그 밖(파일·없는 대상)은 「링크다」(재검증 4 차 뒤 B10-1 의 글).
        var directory = dir.openDir(io, parts.leaf, .{}) catch return error.OutputIsSymLink;
        directory.close(io);
        return error.IsDir;
    } else |err| switch (err) {
        error.FileNotFound => {},
        error.NotLink => {
            var directory = dir.openDir(io, parts.leaf, .{}) catch return error.OutputExists;
            directory.close(io);
            return error.IsDir;
        },
        else => return err,
    }
    return .{ .dir = dir, .leaf = parts.leaf };
}

/// `--out` 이 쓸 수 있는 자리 — 현재 폴더와 임시 폴더(exec·screenshot·trace), 또는 임시 폴더만(network-request — 본문은 서버가 정한
/// 바이트 그대로라 프로젝트에 도구가 읽는 파일(`conftest.py`·`Makefile`·`CLAUDE.md`)을 만들 수 있다; 사용자 결정 2026-11-15).
const OutWhere = enum { cwd_or_temp, temp_only };

/// `--out` 이 있으면 이 프로세스의 cwd·`$TMPDIR`·`/tmp`·`$HOME` 으로 판정한다. 거절이면 `maru browser <label>: <까닭>` 한 줄과 exit 1.
fn openOut(io: std.Io, allocator: std.mem.Allocator, path: ?[]const u8, stderr: *std.Io.Writer, label: []const u8, where: OutWhere) !?OutTarget {
    const p = path orelse return null;
    // 컨트롤 소켓이 없는 빌드(Windows)는 전처럼 「인스턴스 없음」 — comptime 이라 아래 POSIX 본문이 그 빌드에서 분석되지 않는다.
    if (control_client.gate) |reason| return control_client.noInstance(stderr, reason);
    var found: OutPlaces = .collect(io, allocator);
    defer found.deinit(allocator);
    var places = found.places();
    places.temp_only = where == .temp_only;
    return prepareOutIn(std.Io.Dir.cwd(), io, p, places) catch |e| {
        if (e == error.OutOfMemory) return e;
        stderr.print("maru browser {s}: {s}\n", .{ label, out_path.errorText(e) }) catch {};
        stderr.flush() catch {};
        return error.UnknownCommand;
    };
}

/// 판정한 자리에 **새 파일로만** 쓴다 — 같은 폴더의 임시 파일(0600)에 다 쓰고 `sync` 한 뒤 `link` 로 이름을 붙인다: 그 사이 누가 그 이름을
/// 만들었으면(링크라도 — 따라가지 않는다) `OutputExists`, 끝까지 못 쓰면 이름이 생기지 않는다(부분 파일 없음).
/// 0600 인 까닭: exec 결과·네트워크 본문·스크린샷에 쿠키·로그인한 페이지 내용이 들 수 있다(trace 와 같은 모드).
fn writeOut(target: *const OutTarget, io: std.Io, bytes: []const u8) !void {
    try control_client.checkCallCancellation();
    // **Windows에서는 도달할 수 없고, 도달해서도 안 된다** — `openOut` 이 컨트롤 소켓 게이트에서 먼저 끝난다. POSIX 의 0600 에
    // 해당하는 것이 Windows 에는 없고(`Permissions` 가 ACL 을 나르는 enum 이라 `fromMode` 가 없다) 무엇으로 대체할지가 미결정이다
    // (docs/windows-platform.md §8 "`publishBrowserResult`의 파일 권한"). 조용히 넓은 권한으로 쓰지 않고 여기서 시끄럽게 실패한다.
    if (builtin.os.tag == .windows) return error.UnsupportedOnWindows;
    var af = try target.dir.createFileAtomic(io, target.leaf, .{ .permissions = std.Io.File.Permissions.fromMode(0o600) });
    defer af.deinit(io);
    try af.file.writeStreamingAll(io, bytes);
    try af.file.sync(io);
    try control_client.checkCallCancellation();
    af.link(io) catch |e| return if (e == error.PathAlreadyExists) error.OutputExists else e;
}

/// W9d②: `network-request --body --out <file>` — `browser.networkRequest` 를 `body_offset` 을 옮기며 되풀이해 본문을 모은다(글은 UTF-8 그대로,
/// 바이너리는 base64 를 푼다). 다 모은 뒤에만 `writeOut`(새 파일만·0600·원자적)으로 쓴다 — 중간에 실패하면 파일을 만들지 않는다. 받는 동안
/// 본문이 바뀌면(크기가 다르다) 실패로 친다. 파일 자리는 첫 조각을 묻기 전에 판정한다(`openOut`).
fn runNetworkBodyOut(io: std.Io, allocator: std.mem.Allocator, cmd: browser.NetworkRequestCmd, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    var out = (try openOut(io, allocator, cmd.out, stderr, "network-request", .temp_only)).?;
    defer out.close(io);
    var acc: BodyOut = .{ .marks = .init(allocator) };
    defer acc.deinit(allocator);
    var rounds: usize = 0;
    while (true) : (rounds += 1) {
        if (rounds > body_out_max_rounds) return bodyOutError(stderr, "the body did not end");
        const piece = bodyOutPiece(cmd, acc.offset);
        const request_bytes = try browser.buildRequestBytes(allocator, .{ .network_request = piece }, .{ .number = 1 });
        defer allocator.free(request_bytes);
        const resp = try control_client.fetchResponse(io, allocator, request_bytes, stderr);
        defer allocator.free(resp);
        var pm = cp.parseMessage(allocator, resp) catch return bodyOutError(stderr, "the server returned a malformed answer");
        defer pm.deinit();
        const result = switch (pm.message) {
            .response => |r| r.result orelse {
                // 서버의 오류(모르는 번호·권한) — 그 글 그대로.
                _ = browser.renderResponse(allocator, resp, .network_request, stderr) catch false;
                stderr.flush() catch {};
                return error.UnknownCommand;
            },
            else => return bodyOutError(stderr, "the server returned a malformed answer"),
        };
        if (result != .object) return bodyOutError(stderr, "the server returned a malformed answer");
        const o = result.object;
        const state = if (o.get("body_state")) |v| (if (v == .string) v.string else "") else "";
        // W9d④: 가짜의 본문(maru 의 원본 — 그 규칙을 둔 pane 에게만 크기가 온다)도 같은 조각으로 받는다.
        const mocked_body = std.mem.eql(u8, state, "mocked") and o.get("body_size") != null;
        if (!std.mem.eql(u8, state, "captured") and !mocked_body) {
            // 잡지 않았거나 보이지 않는다 — 자세히를 그대로 보여 까닭을 알린다(파일은 만들지 않는다).
            _ = browser.renderResponse(allocator, resp, .network_request, stderr) catch false;
            stderr.flush() catch {};
            return error.UnknownCommand;
        }
        switch (try acc.add(allocator, o)) {
            .more => {},
            .done => break,
            .fail => |m| return bodyOutError(stderr, m),
        }
    }
    const path = cmd.out.?;
    writeOut(&out, io, acc.body.items) catch |e| return bodyOutError(stderr, out_path.errorText(e));
    try stdout.print("body: {d} bytes{s}{s} → {s}\n", .{ acc.body.items.len, if (acc.binary) " (binary)" else "", acc.marks.written(), path });
    try stdout.flush();
}

/// `--out` 의 조각 크기·바퀴 상한(W9d② 적대 리뷰 1 회차): 파일로 쓸 때는 조각을 가장 크게(64 KiB) 읽는다 — `--max-bytes` 는 터미널에 찍을 조각의
/// 크기라 여기서는 쓰지 않는다(작은 `--max-bytes` 로는 1 MiB 본문이 바퀴 상한(1028) 안에 끝나지 않아 「the body did not end」 였다 — MCP 의
/// `body_max_bytes`+`out` 도). 한 바퀴는 조각의 절반 넘게 나아간다(UTF-8 글자 경계로 조금 덜 줄 뿐) — 상한은 그것의 두 배로 넉넉히.
const body_out_piece_bytes: u32 = browser.max_network_body_read;
const body_out_max_rounds: usize = browser.max_network_body_bytes / (body_out_piece_bytes / 2) + 4;

/// `--out` 이 모으는 본문 — 조각(`captured` 인 결과) 하나씩 더한다(소켓 없는 순수 판 — 시험이 본다).
const BodyOut = struct {
    body: std.ArrayList(u8) = .empty,
    /// 다음 조각의 오프셋(`--out` 은 본문 전부 — `--offset` 과 함께면 파서가 거절한다).
    offset: u32 = 0,
    size: ?i64 = null,
    binary: bool = false,
    /// 표시(되돌린 글·Chromium 이 푼 그대로·자격 증명 — W9d② 적대 리뷰 3 회차: 요약 줄이 빠뜨렸다) — 첫 조각의 것(조각마다 같다).
    marks: std.Io.Writer.Allocating,

    const Step = union(enum) { more, done, fail: []const u8 };

    fn deinit(self: *BodyOut, allocator: std.mem.Allocator) void {
        self.body.deinit(allocator);
        self.marks.deinit();
    }

    fn add(self: *BodyOut, allocator: std.mem.Allocator, o: std.json.ObjectMap) std.mem.Allocator.Error!Step {
        // W9d② 최종 재검증 N-b: 크기가 있는데 정수가 아니거나 음수면 견줄 수 없다 — 서버의 잘못으로 보고 쓰지 않는다(전에는 −5 를 「모른다」 로
        // 쳐 짧은 본문을 끝으로 받았다). 없으면 −1(견줄 것이 없다 — maru 의 서버는 늘 싣는다).
        const total: i64 = if (o.get("body_size")) |v| (if (v == .integer and v.integer >= 0) v.integer else return .{ .fail = "the server returned a malformed body piece" }) else -1;
        if (self.size) |prev| if (prev != total) return .{ .fail = "the body changed while it was read" };
        const binary = if (o.get("body_encoding")) |v| v == .string and std.mem.eql(u8, v.string, "base64") else false;
        // W9d② 20 회 검증 N4: 조각 사이에 글·바이너리가 바뀌면 한 본문이 아니다(글 조각과 푼 바이트를 이어 붙이게 된다) — maru 의 서버는
        // 본문마다 하나의 인코딩만 준다.
        if (self.size != null and binary != self.binary) return .{ .fail = "the body changed while it was read" };
        if (self.size == null) browser.writeBodyMarks(&self.marks.writer, o) catch return error.OutOfMemory;
        self.size = total;
        self.binary = binary;
        const text = if (o.get("body")) |v| (if (v == .string) v.string else "") else "";
        if (self.binary) {
            const dec = std.base64.standard.Decoder;
            const n = dec.calcSizeForSlice(text) catch return .{ .fail = "the server returned a malformed body piece" };
            const start = self.body.items.len;
            try self.body.resize(allocator, start + n);
            dec.decode(self.body.items[start..], text) catch return .{ .fail = "the server returned a malformed body piece" };
        } else try self.body.appendSlice(allocator, text);
        const next = if (o.get("body_next_offset")) |v| (if (v == .integer) v.integer else -1) else -1;
        if (next < 0) {
            // W9d② 20 회 검증 N4: 다음 오프셋이 없는데 서버가 알린 크기만큼 모으지 못했다 — 잘린 본문을 다 받은 것처럼 쓰지 않는다(파일을 만들지
            // 않는다). 크기를 모르면(-1 — 서버가 싣지 않았다) 견줄 것이 없다.
            if (total >= 0 and self.body.items.len != @as(u64, @intCast(total))) return .{ .fail = "the body ended before its size was reached" };
            return .done;
        }
        if (next <= self.offset) return .{ .fail = "the body did not advance" };
        // W9d② 적대 리뷰 3 회차: 본문은 1 MiB 까지다 — 그보다 먼 다음 오프셋은 서버의 잘못이다(전에는 u32 를 넘으면 `@intCast` 가 죽었다).
        if (next > browser.max_network_body_bytes) return .{ .fail = "the server returned a body offset out of range" };
        // W9d② 최종 재검증 N-b: 다음 오프셋은 지금까지 모은 바이트 수여야 한다 — 다르면 조각 사이에 틈이나 겹침이 있다(크기의 합이 맞아도 다른
        // 본문이다). 전에는 `abc`+다음 4 와 `def`(크기 6)를 `abcdef` 로 다 받은 것처럼 썼다.
        if (next != self.body.items.len) return .{ .fail = "the body pieces did not line up" };
        self.offset = @intCast(next);
        return .more;
    }
};

test "W9d② 적대 리뷰 3 회차: --out 은 u32 를 넘는 다음 오프셋에 죽지 않고 실패를 알리며, 요약에 본문의 표시(되돌린 글·Chromium 이 푼 그대로·자격 증명)를 싣는다" {
    const ta = std.testing.allocator;
    var acc: BodyOut = .{ .marks = .init(ta) };
    defer acc.deinit(ta);
    const first = try std.json.parseFromSlice(std.json.Value, ta, "{\"body_state\":\"captured\",\"body_size\":4,\"body_encoding\":\"utf-8\",\"body_redecoded\":\"windows-1252\",\"body_chromium_decoded\":true,\"body_credentialed\":true,\"body\":\"ab\",\"body_next_offset\":2}", .{});
    defer first.deinit();
    try std.testing.expect(try acc.add(ta, first.value.object) == .more);
    try std.testing.expectEqualStrings(" · re-decoded from the browser's windows-1252 reading · as the browser decoded it — may differ from the bytes received and from what the page read · sent with cookies or login", acc.marks.written());
    for ([_][]const u8{ "4294967297", "1048577" }) |n| {
        var b: [256]u8 = undefined;
        const json = try std.fmt.bufPrint(&b, "{{\"body_state\":\"captured\",\"body_size\":4,\"body_encoding\":\"utf-8\",\"body\":\"cd\",\"body_next_offset\":{s}}}", .{n});
        const big = try std.json.parseFromSlice(std.json.Value, ta, json, .{});
        defer big.deinit();
        var probe: BodyOut = .{ .marks = .init(ta), .offset = 2, .size = 4 };
        defer probe.deinit(ta);
        switch (try probe.add(ta, big.value.object)) {
            .fail => |m| try std.testing.expectEqualStrings("the server returned a body offset out of range", m),
            else => return error.ExpectedFail,
        }
    }
    const last = try std.json.parseFromSlice(std.json.Value, ta, "{\"body_state\":\"captured\",\"body_size\":4,\"body_encoding\":\"utf-8\",\"body\":\"cd\"}", .{});
    defer last.deinit();
    try std.testing.expect(try acc.add(ta, last.value.object) == .done);
    try std.testing.expectEqualStrings("abcd", acc.body.items);
}

// W9d② 적대 리뷰 5 회차 변이 생존 M25(덮는 시험이 없었다): 조각 사이에 본문 크기가 바뀌면(기록을 지우고 같은 번호에 새 본문 — 다른 본문의 앞뒤를
// 이어 붙이게 된다) 실패를 알린다.
test "W9d② 적대 리뷰 5 회차: --out 은 조각 사이에 본문 크기가 바뀌면 이어 붙이지 않고 실패를 알린다" {
    const ta = std.testing.allocator;
    var acc: BodyOut = .{ .marks = .init(ta) };
    defer acc.deinit(ta);
    const first = try std.json.parseFromSlice(std.json.Value, ta, "{\"body_state\":\"captured\",\"body_size\":4,\"body_encoding\":\"utf-8\",\"body\":\"ab\",\"body_next_offset\":2}", .{});
    defer first.deinit();
    try std.testing.expect(try acc.add(ta, first.value.object) == .more);
    const changed = try std.json.parseFromSlice(std.json.Value, ta, "{\"body_state\":\"captured\",\"body_size\":5,\"body_encoding\":\"utf-8\",\"body\":\"cde\"}", .{});
    defer changed.deinit();
    switch (try acc.add(ta, changed.value.object)) {
        .fail => |m| try std.testing.expectEqualStrings("the body changed while it was read", m),
        else => return error.ExpectedFail,
    }
    try std.testing.expectEqualStrings("ab", acc.body.items);
}

/// `--out` 이 보내는 조각 하나의 요청 — 그 오프셋부터 가장 큰 조각, 파일 칸은 빼고.
fn bodyOutPiece(cmd: browser.NetworkRequestCmd, offset: u32) browser.NetworkRequestCmd {
    var piece = cmd;
    piece.offset = offset;
    piece.out = null;
    piece.max_bytes = body_out_piece_bytes;
    return piece;
}

test "W9d② 적대 리뷰 1 회차: --out 은 --max-bytes 와 무관하게 64 KiB 조각으로 읽고, 바퀴 상한은 1 MiB 본문을 다 읽는다" {
    const p = bodyOutPiece(.{ .surface_id = 3, .req = 7, .body = true, .max_bytes = 100, .out = "b.json" }, 4096);
    try std.testing.expectEqual(@as(?u32, browser.max_network_body_read), p.max_bytes);
    try std.testing.expectEqual(@as(?u32, 4096), p.offset);
    try std.testing.expect(p.out == null and p.body);
    try std.testing.expect(body_out_max_rounds * (body_out_piece_bytes / 2) >= browser.max_network_body_bytes);
}

fn bodyOutError(stderr: *std.Io.Writer, msg: []const u8) error{UnknownCommand} {
    stderr.print("maru browser network-request: {s}\n", .{msg}) catch {};
    stderr.flush() catch {};
    return error.UnknownCommand;
}

fn runPlainRequest(
    io: std.Io,
    allocator: std.mem.Allocator,
    req: browser.Request,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    const kind = req.kind();
    const request_bytes = try browser.buildRequestBytes(allocator, req, .{ .number = 1 });
    defer allocator.free(request_bytes);
    const resp = try control_client.fetchResponse(io, allocator, request_bytes, stderr);
    defer allocator.free(resp);
    // 2026-11-20 「더하기」: get-url 이 오류 페이지면 안내 한 줄을 stderr 에(주소 한 줄은 stdout 그대로).
    if (!try browser.renderPlainResponse(allocator, resp, kind, stdout, stderr)) return error.UnknownCommand;
    try stdout.flush();
    stderr.flush() catch {}; // 주소 다음에(안내를 못 써도 결과는 그대로)
}

fn runExecuteScript(
    io: std.Io,
    allocator: std.mem.Allocator,
    exec_cmd: browser.ExecCmd,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    const request_id: cp.Id = .{ .number = 1 };
    const request_bytes = browser.buildRequestBytes(allocator, .{ .exec = exec_cmd }, request_id) catch |err| switch (err) {
        error.InvalidArgs => return executeError(stderr, "--args must be a valid JSON array"),
        else => return err,
    };
    defer allocator.free(request_bytes);
    // `--out` 은 앱에 닿기 전에 판정한다 — 승인 모달·스크립트 실행 뒤에야 「쓸 수 없다」 가 나오지 않게.
    var out = try openOut(io, allocator, exec_cmd.out, stderr, "exec", .cwd_or_temp);
    defer if (out) |*o| o.close(io);
    const fd = try control_client.connectSend(io, allocator, request_bytes, stderr);
    defer control_client.closeConnection(fd);

    var validator = browser.ExecuteScriptStreamValidator.init(allocator, request_id, exec_cmd.max_result_bytes);
    defer validator.deinit();
    // 결과를 메모리에 누적한다(validator가 ≤max_result_bytes로 상한). 이전엔 write-only atomic spool에 스트리밍한 뒤
    // 되읽어 검증/출력했으나, macOS는 `createFileAtomic` 핸들이 O_WRONLY(O_TMPFILE는 Linux 전용)라 pread가 EBADF로
    // 실패해 exec가 항상 에러였다. 버퍼링으로 read-back을 없앤다 — 공개는 검증 후 원자적 write로.
    var result: std.ArrayList(u8) = .empty;
    defer result.deinit(allocator);
    var framer: cp.Framer = .{};
    defer framer.deinit(allocator);
    var decode_scratch: [512 * 1024]u8 = undefined;
    done: while (true) {
        while (framer.next() catch null) |line| {
            switch (try validator.feed(line, &decode_scratch)) {
                .need_more => {},
                .chunk => |bytes| {
                    result.appendSlice(allocator, bytes) catch return error.OutOfMemory;
                },
                .inline_result => |bytes| {
                    result.appendSlice(allocator, bytes) catch return error.OutOfMemory;
                    break :done;
                },
                .done => break :done,
                .error_response => {
                    // 서버가 정상 JSON-RPC error(script_error·result_too_large·timeout·unauthorized 등) 반환 — 일반 "잘못된
                    // stream" 대신 실제 code/message를 stderr에 내고 exit 1(부분 result는 안 쓴다). renderResponse는 error
                    // 응답에서 kind를 안 쓴다(.exec는 표식일 뿐). 성공 결과만 stdout으로 나간다(계약 유지).
                    _ = browser.renderResponse(allocator, line, .exec, stderr) catch false;
                    stderr.flush() catch {};
                    return error.UnknownCommand;
                },
                .failed => return executeError(stderr, "the server returned a malformed executeScript stream"),
            }
        }
        var read_buf: [4096]u8 = undefined;
        const n = std.c.read(fd, &read_buf, read_buf.len);
        if (n <= 0) return control_client.noAnswer(stderr); // 답 없이 끊겼다(모달 무응답·시한 — W9f 적대 리뷰 4 회차: 「끝내지 않았다」 로 고장처럼 보였다)
        framer.push(allocator, read_buf[0..@intCast(n)]) catch return error.OutOfMemory;
    }
    if (!validateJsonSlice(allocator, result.items))
        return executeError(stderr, "the executeScript result is not strict JSON");

    if (exec_cmd.out) |path| {
        writeOut(&out.?, io, result.items) catch |e|
            return executeError(stderr, out_path.errorText(e));
        try stdout.print("executeScript: {d} bytes → {s}\n", .{ result.items.len, path });
    } else {
        try browser.writeDisplaySafeJsonText(stdout, result.items); // 터미널에 보이지 않는 글자를 내지 않는다(W9a③ 9 회차)
        try stdout.writeAll("\n");
    }
    try stdout.flush();
}

/// §9.5.10 통일: inline이 method-특화 wrapper(`{result:{<wrap_field>:value}}`)인 browser 메서드(snapshot·console)의 응답을
/// 스트리밍으로 받는다. 결과가 512 KiB 이하면 inline 단일 응답이라 그대로 renderResponse하고, 초과면 `chunk_method`
/// notification×N을 base64 재조립해 raw 값을 복원한 뒤 synthetic 응답 `{result:{<wrap_field>:value}}`로 감싸 렌더한다(대형
/// 결과가 프레임 상한을 넘던 결함 해소 — executeScript와 같은 transfer). 검증·재조립은 `WrappedResultStreamValidator`(L2 순수,
/// executeScript와 동형 bounded 검증). error 응답도 그대로 렌더. GUI 손 테스트로 대형 왕복 확인. `wrap_field`는 서버 잘못된
/// 스트림 에러 메시지 라벨도 겸한다.
fn runWrappedResult(
    io: std.Io,
    allocator: std.mem.Allocator,
    req: browser.Request,
    chunk_method: []const u8,
    wrap_field: []const u8,
    kind: browser.ResponseKind,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    const max_bytes = switch (req) {
        .snapshot => control_browser.snapshot_max_result_bytes,
        .console => control_browser.console_max_result_bytes,
        else => unreachable, // 라우터가 snapshot·console만 이리로 보냄
    };
    const request_id: cp.Id = .{ .number = 1 };
    const request_bytes = try browser.buildRequestBytes(allocator, req, request_id);
    defer allocator.free(request_bytes);
    const fd = try control_client.connectSend(io, allocator, request_bytes, stderr);
    defer control_client.closeConnection(fd);

    var validator = browser.WrappedResultStreamValidator.init(allocator, request_id, chunk_method, max_bytes);
    var reassembled: std.ArrayList(u8) = .empty; // chunked면 재조립한 raw 값(트리/배열) JSON 바이트
    defer reassembled.deinit(allocator);
    var terminal_line: ?[]u8 = null; // inline/error 응답 그대로 렌더용(chunked면 null → synthetic)
    defer if (terminal_line) |l| allocator.free(l);
    var chunked = false;
    var framer: cp.Framer = .{};
    defer framer.deinit(allocator);
    var decode_scratch: [512 * 1024]u8 = undefined;

    done: while (true) {
        while (framer.next() catch null) |line| {
            switch (validator.feed(line, &decode_scratch)) {
                .need_more => {},
                .chunk => |bytes| reassembled.appendSlice(allocator, bytes) catch return error.OutOfMemory,
                .inline_terminal => {
                    terminal_line = try allocator.dupe(u8, line); // inline `{<wrap_field>}` 또는 에러 — 그대로 렌더
                    break :done;
                },
                .done => {
                    chunked = true;
                    break :done;
                },
                .failed => return wrappedStreamError(stderr, wrap_field),
            }
        }
        var read_buf: [4096]u8 = undefined;
        const n = std.c.read(fd, &read_buf, read_buf.len);
        if (n <= 0) return control_client.noAnswer(stderr); // 「깨진 스트림」 이 아니다 — 답 없이 끊겼다(W9f 적대 리뷰 4 회차)
        framer.push(allocator, read_buf[0..@intCast(n)]) catch return error.OutOfMemory;
    }

    if (chunked) {
        // 재조립한 raw 값을 synthetic 응답 `{result:{<wrap_field>:value}}`로 감싸 기존 렌더러 재사용(inline과 같은 렌더 경로).
        var synth: std.ArrayList(u8) = .empty;
        defer synth.deinit(allocator);
        synth.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"") catch return error.OutOfMemory;
        synth.appendSlice(allocator, wrap_field) catch return error.OutOfMemory;
        synth.appendSlice(allocator, "\":") catch return error.OutOfMemory;
        synth.appendSlice(allocator, reassembled.items) catch return error.OutOfMemory;
        synth.appendSlice(allocator, "}}") catch return error.OutOfMemory;
        if (!try browser.renderResponse(allocator, synth.items, kind, stdout)) return error.UnknownCommand;
    } else if (terminal_line) |line| {
        if (!try browser.renderResponse(allocator, line, kind, stdout)) return error.UnknownCommand;
    } else {
        return wrappedStreamError(stderr, wrap_field);
    }
    try stdout.flush();
}

/// `maru browser screenshot`을 컨트롤 소켓에 왕복한다(§9.6·§9.5.7). 단일 응답이 아니라 **chunk 스트림**이라
/// `control_client.fetchResponse`(첫 응답만)와 달리 `connectSend`로 열고 프레임을 고정 scratch로 검증·decode해 메모리에
/// 누적한다. 최종 metadata와 PNG header까지 검증한 뒤에만 `writeOut`(새 파일만·원자적 `--out`) 또는 stdout으로 공개한다.
fn runScreenshot(
    io: std.Io,
    allocator: std.mem.Allocator,
    shot: browser.ScreenshotCmd,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    const c = std.c;
    const request_bytes = try browser.buildScreenshotRequestBytes(allocator, shot, .{ .number = 1 });
    defer allocator.free(request_bytes);
    var out = try openOut(io, allocator, shot.out, stderr, "screenshot", .cwd_or_temp); // 앱에 닿기 전에(exec 와 같다)
    defer if (out) |*o| o.close(io);
    const fd = try control_client.connectSend(io, allocator, request_bytes, stderr);
    defer control_client.closeConnection(fd);

    const request_id: cp.Id = .{ .number = 1 };
    var validator = browser.ScreenshotStreamValidator.init(request_id);
    // PNG를 메모리에 누적(validator가 chunk 상한 강제). write-only spool read-back 회피(exec와 동일 이유).
    var result: std.ArrayList(u8) = .empty;
    defer result.deinit(allocator);
    var framer: cp.Framer = .{};
    defer framer.deinit(allocator);
    var decode_scratch: [512 * 1024]u8 = undefined;
    done: while (true) {
        while (framer.next() catch null) |line| {
            switch (validator.feed(allocator, line, &decode_scratch) catch return error.OutOfMemory) {
                .need_more => {},
                .chunk => |bytes| {
                    result.appendSlice(allocator, bytes) catch return error.OutOfMemory;
                },
                .done => break :done,
                .error_response => {
                    // 서버가 정상 JSON-RPC error(unauthorized·surface 없음 등) 반환 — 일반 "잘못된 stream" 대신 실제
                    // code/message를 stderr에 내고 exit 1. renderResponse는 error 응답에서 kind를 안 쓴다(.ok는 표식일 뿐).
                    _ = browser.renderResponse(allocator, line, .ok, stderr) catch false;
                    stderr.flush() catch {};
                    return error.UnknownCommand;
                },
                .failed => return screenshotError(stderr, "the server returned a malformed screenshot stream"),
            }
        }
        var buf: [4096]u8 = undefined;
        const n = c.read(fd, &buf, buf.len); // grant held면 사용자 클릭까지 블록(§9.6)
        if (n <= 0) return control_client.noAnswer(stderr);
        framer.push(allocator, buf[0..@intCast(n)]) catch return error.OutOfMemory;
    }

    if (shot.out) |path| {
        writeOut(&out.?, io, result.items) catch |e|
            return screenshotError(stderr, out_path.errorText(e));
        try stdout.print("screenshot: {d}x{d} PNG, {d} bytes → {s}\n", .{ validator.width, validator.height, result.items.len, path });
        try stdout.flush();
    } else {
        try stdout.writeAll(result.items);
        try stdout.flush();
    }
}

/// 결과 바이트가 완결 strict JSON인지 **메모리 슬라이스로** 검증한다(write-only spool read-back 회피).
/// 깊이 128 상한(중첩 폭발 DoS 방어). 빈 입력은 유효 JSON이 아니므로 false.
fn validateJsonSlice(allocator: std.mem.Allocator, bytes: []const u8) bool {
    if (bytes.len == 0) return false;
    var scanner = std.json.Scanner.initCompleteInput(allocator, bytes);
    defer scanner.deinit();
    while (true) {
        const token = scanner.next() catch return false;
        if (scanner.stackHeight() > 128) return false;
        if (token == .end_of_document) return true;
    }
}

fn wrappedStreamError(stderr: *std.Io.Writer, cmd_label: []const u8) error{UnknownCommand} {
    stderr.print("maru browser {s}: the server returned a malformed {s} stream\n", .{ cmd_label, cmd_label }) catch {};
    stderr.flush() catch {};
    return error.UnknownCommand;
}

fn executeError(stderr: *std.Io.Writer, message: []const u8) error{UnknownCommand} {
    stderr.print("maru browser exec: {s}\n", .{message}) catch {};
    stderr.flush() catch {};
    return error.UnknownCommand;
}

/// screenshot 실패(재조립 오류·서버 에러·불완전 스트림)를 stderr에 내고 graceful exit 1 sentinel을 돌려준다
/// (`control_client.noInstance` 동형).
fn screenshotError(stderr: *std.Io.Writer, msg: []const u8) error{UnknownCommand} {
    stderr.print("maru browser screenshot: {s}\n", .{msg}) catch {};
    stderr.flush() catch {};
    return error.UnknownCommand;
}

// ── `--out` 가장자리 시험(2026-11-15) ────────────────────────────────────────────────────────────────────────────
// 증명하는 것: 실제 파일 시스템에서 ① 있는 이름(파일·끊긴 링크·FIFO·판정 뒤에 생긴 것)은 덮지 않고 내용이 그대로다, ② 뿌리 밖(형제 폴더·
// `..`·뿌리 밖을 가리키는 링크 폴더)과 숨은 자리(`.git`·숨은 폴더를 가리키는 링크·홈의 `Library`)는 아무것도 만들지 않는다, ③ 통과한 쓰기는
// 0600 이고 임시 파일을 남기지 않는다. 에이전트가 묻지 않고 부르는 `--out` 이 셸 설정을 바꾸지 못하게 하는 마지막 관문이라 중요하다.
//
// 시험 폴더는 `std.testing.tmpDir`(`.zig-cache/tmp/…` — **점 조각이 있어** 모든 쓰기가 「숨은 자리」 가 된다) 대신 `/tmp` 아래에 만든다.

/// `/tmp/maru-out-test-<임의>` — 점 없는 정규 경로의 시험 뿌리.
const OutTestRoot = struct {
    dir: std.Io.Dir,
    name_buf: [64]u8 = undefined,
    name_len: usize = 0,
    canon_buf: [std.fs.max_path_bytes]u8 = undefined,
    canon_len: usize = 0,

    fn init(io: std.Io) !OutTestRoot {
        var r: OutTestRoot = .{ .dir = undefined };
        var rnd: [8]u8 = undefined;
        io.random(&rnd);
        const name = try std.fmt.bufPrint(&r.name_buf, "/tmp/maru-out-test-{x}", .{std.mem.readInt(u64, &rnd, .little)});
        r.name_len = name.len;
        try std.Io.Dir.cwd().createDir(io, name, .default_dir);
        r.dir = try std.Io.Dir.cwd().openDir(io, name, .{ .iterate = true });
        r.canon_len = try r.dir.realPath(io, &r.canon_buf);
        return r;
    }

    fn canon(self: *const OutTestRoot) []const u8 {
        return self.canon_buf[0..self.canon_len];
    }

    fn deinit(self: *OutTestRoot, io: std.Io) void {
        self.dir.close(io);
        std.Io.Dir.cwd().deleteTree(io, self.name_buf[0..self.name_len]) catch {};
    }
};

/// 시험용: `root` 를 유일한 뿌리로(홈은 `home`) 판정하고 쓴다 — 제품의 `openOut` + `writeOut` 과 같은 길.
fn publishInto(root: *const OutTestRoot, io: std.Io, path: []const u8, bytes: []const u8) !void {
    var t = try prepareOutIn(root.dir, io, path, .{ .cwd = root.canon() });
    defer t.close(io);
    try writeOut(&t, io, bytes);
}

fn expectNames(dir: std.Io.Dir, io: std.Io, want: []const []const u8) !void {
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(io)) |e| {
        errdefer std.debug.print("unexpected entry: {s}\n", .{e.name});
        for (want) |w| {
            if (std.mem.eql(u8, w, e.name)) break;
        } else return error.UnexpectedEntry;
        n += 1;
    }
    try std.testing.expectEqual(want.len, n);
}

// 이 시험은 **POSIX 파일 모드가 있는 호스트**의 것이다(Windows 에는 0600 에 해당하는 것이 없다 — `writeOut` 의 주석).
// OS 이름이 아니라 없는 전제 그 자체로 건너뛴다(`toMode` 가 생기는 날 저절로 깨어난다 — docs/layering-and-portability.md §4.1).
test "--out: 새 파일만 0600 — 같은 이름은 덮지 않고(내용 그대로) 「already exists」, 임시 파일도 남기지 않는다" {
    if (!@hasDecl(std.Io.File.Permissions, "toMode")) return error.SkipZigTest;
    const io = std.testing.io;
    var root = try OutTestRoot.init(io);
    defer root.deinit(io);
    try publishInto(&root, io, "result.bin", "first");
    const st = try root.dir.statFile(io, "result.bin", .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), st.permissions.toMode() & 0o777);
    const again = if (publishInto(&root, io, "result.bin", "second")) |_| return error.TestUnexpectedResult else |e| e;
    try std.testing.expectEqual(error.OutputExists, again);
    try std.testing.expect(std.mem.indexOf(u8, out_path.errorText(again), "never overwrites") != null);
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("first", try root.dir.readFile(io, "result.bin", &buf));
    try expectNames(root.dir, io, &.{"result.bin"});
}

test "--out: 판정 뒤 쓰기 전에 그 이름이 생기면(경쟁) link 가 막는다 — 생긴 파일 그대로, 임시 파일 없음" {
    if (!@hasDecl(std.Io.File.Permissions, "toMode")) return error.SkipZigTest;
    const io = std.testing.io;
    var root = try OutTestRoot.init(io);
    defer root.deinit(io);
    var t = try prepareOutIn(root.dir, io, "late.json", .{ .cwd = root.canon() });
    defer t.close(io);
    try root.dir.writeFile(io, .{ .sub_path = "late.json", .data = "RACER" });
    try std.testing.expectError(error.OutputExists, writeOut(&t, io, "MINE"));
    // 판정 뒤 끊긴 링크로 바꿔치기해도 같다 — link 는 대상 링크를 따라가지 않는다(가리키는 자리에 아무것도 생기지 않는다).
    var t2 = try prepareOutIn(root.dir, io, "late2.json", .{ .cwd = root.canon() });
    defer t2.close(io);
    try root.dir.symLink(io, "victim", "late2.json", .{});
    try std.testing.expectError(error.OutputExists, writeOut(&t2, io, "MINE"));
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("RACER", try root.dir.readFile(io, "late.json", &buf));
    try std.testing.expectError(error.FileNotFound, root.dir.statFile(io, "victim", .{}));
    try expectNames(root.dir, io, &.{ "late.json", "late2.json" });
}

test "--out: 있는 이름은 무엇이든 거절 — 파일·끊긴 링크·FIFO(열지 않는다 — 멈추지 않는다)" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest else {
        const io = std.testing.io;
        var root = try OutTestRoot.init(io);
        defer root.deinit(io);
        try root.dir.writeFile(io, .{ .sub_path = "f", .data = "KEEP" });
        try root.dir.symLink(io, "nowhere", "dead", .{});
        const c = struct {
            extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
        };
        var fifo_buf: [std.fs.max_path_bytes]u8 = undefined;
        const fifo = try std.fmt.bufPrintSentinel(&fifo_buf, "{s}/pipe", .{root.canon()}, 0);
        try std.testing.expectEqual(@as(c_int, 0), c.mkfifo(fifo, 0o600));
        try std.testing.expectError(error.OutputExists, publishInto(&root, io, "f", "X"));
        try std.testing.expectError(error.OutputIsSymLink, publishInto(&root, io, "dead", "X"));
        try std.testing.expectError(error.OutputExists, publishInto(&root, io, "pipe", "X"));
        try std.testing.expectError(error.FileNotFound, root.dir.statFile(io, "nowhere", .{}));
        try expectNames(root.dir, io, &.{ "f", "dead", "pipe" });
    }
}

test "--out: 뿌리 밖 — 형제 폴더(절대 경로)·`..`·뿌리 밖을 가리키는 링크 폴더는 아무것도 만들지 않는다; 뿌리 안 링크 폴더는 된다" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest else {
        const io = std.testing.io;
        var root = try OutTestRoot.init(io);
        defer root.deinit(io);
        try root.dir.createDir(io, "proj", .default_dir);
        try root.dir.createDir(io, "other", .default_dir);
        try root.dir.createDir(io, "proj/sub", .default_dir);
        var proj = try root.dir.openDir(io, "proj", .{});
        defer proj.close(io);
        var proj_canon: [std.fs.max_path_bytes]u8 = undefined;
        const pc = proj_canon[0..try proj.realPath(io, &proj_canon)];
        var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
        const other_abs = try std.fmt.bufPrint(&abs_buf, "{s}/other/x.png", .{root.canon()});
        try proj.symLink(io, "../other", "lout", .{ .is_directory = true });
        try proj.symLink(io, "sub", "lin", .{ .is_directory = true });
        for ([_][]const u8{ other_abs, "../other/x.png", "../x.png", "lout/x.png", "sub/../../x.png" }) |p| {
            errdefer std.debug.print("outside: {s}\n", .{p});
            try std.testing.expectError(error.OutsideAllowed, prepareOutIn(proj, io, p, .{ .cwd = pc }));
        }
        var other = try root.dir.openDir(io, "other", .{ .iterate = true });
        defer other.close(io);
        try expectNames(other, io, &.{});
        var t = try prepareOutIn(proj, io, "lin/y.png", .{ .cwd = pc });
        defer t.close(io);
        try writeOut(&t, io, "Y");
        var buf: [4]u8 = undefined;
        try std.testing.expectEqualStrings("Y", try proj.readFile(io, "sub/y.png", &buf));
        // 쓸 수 없는 뿌리(`/`)만 있으면 어디도 안 된다.
        try std.testing.expectError(error.OutsideAllowed, prepareOutIn(proj, io, "z.png", .{ .cwd = "/" }));
    }
}

// 사용자 결정 2026-11-15: network-request 의 `--out` 은 임시 폴더만. 시험 뿌리를 **임시 폴더에서 빼고** 현재 폴더로만 주어 cwd 가 임시
// 뿌리 뒤에 숨지 않게 한다(실제 `/tmp` 아래라도 여기서는 임시 뿌리가 아니다).
test "--out: temp_only(network-request) — 현재 폴더에는 아무것도 만들지 않고, 임시 뿌리 아래에는 0600 새 파일" {
    if (!@hasDecl(std.Io.File.Permissions, "toMode")) return error.SkipZigTest;
    const io = std.testing.io;
    var root = try OutTestRoot.init(io);
    defer root.deinit(io);
    try root.dir.createDir(io, "sub", .default_dir);
    for ([_][]const u8{ "body.json", "sub/conftest.py", "Makefile" }) |p| {
        errdefer std.debug.print("temp_only cwd: {s}\n", .{p});
        try std.testing.expectError(error.TempOnly, prepareOutIn(root.dir, io, p, .{ .cwd = root.canon(), .temp_only = true }));
    }
    var sub = try root.dir.openDir(io, "sub", .{ .iterate = true });
    defer sub.close(io);
    try expectNames(sub, io, &.{});
    try std.testing.expect(std.mem.indexOf(u8, out_path.errorText(error.TempOnly), "$TMPDIR") != null);
    var t = try prepareOutIn(root.dir, io, "body.json", .{ .temps = &.{root.canon()}, .temp_only = true });
    defer t.close(io);
    try writeOut(&t, io, "BODY");
    const st = try root.dir.statFile(io, "body.json", .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), st.permissions.toMode() & 0o777);
}

// 적대 검증 R14(변이 E5~E8 생존): 위 시험들은 뿌리를 **주입**하므로, 이 프로세스의 cwd·`/tmp`·`$HOME` 을 모으는 길이 깨져도(뿌리가 빠지면
// 현재 폴더에 못 쓴다 — 기능 회귀) 아무 시험도 몰랐다. 실제 바이너리 시험은 전부 `/tmp` 아래에서 돌아 임시 뿌리가 cwd 뿌리를 가렸다.
test "--out: OutPlaces.collect 는 이 프로세스의 현재 폴더·/tmp·$HOME 을 정규 경로로 모으고, 상대·빈 환경 값은 뿌리로 받지 않는다" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest else {
        const io = std.testing.io;
        const ta = std.testing.allocator;
        var found: OutPlaces = .collect(io, ta);
        defer found.deinit(ta);
        const want_cwd = canonicalDir(io, ta, std.Io.Dir.cwd(), ".").?;
        defer ta.free(want_cwd);
        try std.testing.expectEqualStrings(want_cwd, found.cwd.?);
        const want_tmp = canonicalDir(io, ta, std.Io.Dir.cwd(), "/tmp").?;
        defer ta.free(want_tmp);
        const places = found.places();
        var has_tmp = false;
        for (places.temps) |t| has_tmp = has_tmp or std.mem.eql(u8, t, want_tmp);
        try std.testing.expect(has_tmp);
        if (envAbsolute("HOME")) |h| {
            const want_home = canonicalDir(io, ta, std.Io.Dir.cwd(), h) orelse return;
            defer ta.free(want_home);
            try std.testing.expectEqualStrings(want_home, places.home.?);
        }
        try std.testing.expectEqual(@as(?[]const u8, null), absoluteOrNull(""));
        try std.testing.expectEqual(@as(?[]const u8, null), absoluteOrNull("."));
        try std.testing.expectEqual(@as(?[]const u8, null), absoluteOrNull("relative/dir"));
        try std.testing.expectEqualStrings("/x", absoluteOrNull("/x").?);
    }
}

test "--out: 숨은 자리 — 끝 이름·`.git`·숨은 폴더를 가리키는 링크·홈의 Library(대소문자 무시)·cwd 자체가 숨은 폴더" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest else {
        const io = std.testing.io;
        var root = try OutTestRoot.init(io);
        defer root.deinit(io);
        try root.dir.createDir(io, ".git", .default_dir);
        try root.dir.createDir(io, ".claude", .default_dir);
        // 대소문자를 가르는 파일 시스템(Linux CI)에서는 `LIBRARY`·`library` 가 따로 없으면 부모 없음(FileNotFound)으로
        // 먼저 거절되어 숨은 자리 판정까지 가지 않는다 — 셋 다 만든다(APFS 에서는 같은 폴더라 이미 있다).
        for ([_][]const u8{ "Library", "Library/LaunchAgents", "LIBRARY", "LIBRARY/LaunchAgents", "library" }) |d| {
            root.dir.createDir(io, d, .default_dir) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => return err,
            };
        }
        try root.dir.symLink(io, ".git", "visible", .{ .is_directory = true });
        const home = root.canon(); // 이 뿌리를 홈으로 — cwd=$HOME 인 경우
        for ([_][]const u8{ ".zshrc", ".git/hooks-x", "visible/x", "Library/LaunchAgents/x.plist", "LIBRARY/LaunchAgents/x.plist", "library/x" }) |p| {
            errdefer std.debug.print("hidden: {s}\n", .{p});
            try std.testing.expectError(error.HiddenPath, prepareOutIn(root.dir, io, p, .{ .cwd = root.canon(), .home = home }));
        }
        // `cd .claude` 뒤 — 뿌리 자체가 숨은 폴더 아래.
        var dot = try root.dir.openDir(io, ".claude", .{});
        defer dot.close(io);
        var dot_canon: [std.fs.max_path_bytes]u8 = undefined;
        const dc = dot_canon[0..try dot.realPath(io, &dot_canon)];
        try std.testing.expectError(error.HiddenPath, prepareOutIn(dot, io, "settings.local.json", .{ .cwd = dc, .home = home }));
        // 아무것도 생기지 않았다.
        for ([_][]const u8{ ".git", ".claude", "Library/LaunchAgents" }) |d| {
            var sub = try root.dir.openDir(io, d, .{ .iterate = true });
            defer sub.close(io);
            try expectNames(sub, io, &.{});
        }
        // 대조: 홈 바로 밑의 보이는 이름은 된다.
        var t = try prepareOutIn(root.dir, io, "shot.png", .{ .cwd = root.canon(), .home = home });
        defer t.close(io);
        try writeOut(&t, io, "P");
    }
}

test "validateJsonSlice: 완결 strict JSON만 통과하고 빈 입력·깊은 중첩은 막는다" {
    const a = std.testing.allocator;
    try std.testing.expect(validateJsonSlice(a, "{\"k\":[1,2,null]}"));
    try std.testing.expect(validateJsonSlice(a, "\"bare string\""));
    try std.testing.expect(!validateJsonSlice(a, "")); // 빈 결과를 성공으로 공개하지 않는다
    try std.testing.expect(!validateJsonSlice(a, "{\"k\":1")); // 잘린 프레임
    try std.testing.expect(!validateJsonSlice(a, "{} trailing")); // 완결 뒤 잔여물

    // 깊이 상한: 129겹은 거부, 그 아래는 통과한다(중첩 폭발 DoS 방어가 실제로 서 있는지).
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(a);
    for (0..129) |_| try deep.append(a, '[');
    for (0..129) |_| try deep.append(a, ']');
    try std.testing.expect(!validateJsonSlice(a, deep.items));
}

// ── W9f: repl ─────────────────────────────────────────────────────────────────────────────────────────────

/// fd 에서 줄을 하나씩 읽는다(`maru browser repl`·`maru mcp` 가 함께 쓴다). 상한을 넘는 줄은 `.too_long` 한 번으로 알리고 그 줄의
/// 나머지는 버린다(끝없는 입력에 메모리를 쓰지 않게). 끝의 `\n` 없는 마지막 줄도 돌려준다.
pub const LineReader = struct {
    /// null 이면 표준 입력.
    fd: ?std.c.fd_t = null,
    /// Optional owned wake pipe. The caller keeps both ends alive through the reader lifetime.
    wake_fd: ?std.c.fd_t = null,
    max: usize,
    pending: std.ArrayList(u8) = .empty,
    /// 앞서 돌려준 줄의 바이트(다음 호출 때 버린다 — 돌려준 줄은 그때까지 유효).
    consumed: usize = 0,
    dropping: bool = false,
    eof: bool = false,

    pub const Item = union(enum) { line: []const u8, too_long };

    pub fn deinit(self: *LineReader, gpa: std.mem.Allocator) void {
        self.pending.deinit(gpa);
    }

    pub fn next(self: *LineReader, gpa: std.mem.Allocator) !?Item {
        self.pending.replaceRangeAssumeCapacity(0, self.consumed, &.{});
        self.consumed = 0;
        while (true) {
            if (std.mem.indexOfScalar(u8, self.pending.items, '\n')) |nl| {
                const was_dropping = self.dropping;
                self.dropping = false;
                if (was_dropping or nl > self.max) {
                    self.pending.replaceRangeAssumeCapacity(0, nl + 1, &.{});
                    if (was_dropping) continue;
                    return .too_long;
                }
                self.consumed = nl + 1;
                return .{ .line = self.pending.items[0..nl] };
            }
            if (self.pending.items.len > self.max) {
                self.pending.clearRetainingCapacity();
                if (!self.dropping) {
                    self.dropping = true;
                    return .too_long;
                }
            }
            if (self.eof) {
                if (self.dropping or self.pending.items.len == 0) return null;
                self.consumed = self.pending.items.len;
                return .{ .line = self.pending.items };
            }
            var buf: [16 * 1024]u8 = undefined;
            const fd = self.fd orelse std.Io.File.stdin().handle;
            if (comptime builtin.os.tag != .windows) {
                if (self.wake_fd) |wake| {
                    var fds = [_]std.c.pollfd{
                        .{ .fd = fd, .events = std.c.POLL.IN, .revents = 0 },
                        .{ .fd = wake, .events = std.c.POLL.IN, .revents = 0 },
                    };
                    while (true) {
                        const rc = std.c.poll(&fds, fds.len, -1);
                        if (rc >= 0) break;
                        if (std.posix.errno(rc) != .INTR) return error.ReadFailed;
                    }
                    if (fds[1].revents != 0) return error.ReadInterrupted;
                }
            }
            const n = std.c.read(fd, &buf, buf.len);
            if (n < 0) {
                switch (std.posix.errno(n)) {
                    .INTR => continue,
                    // non-blocking 입력 — 아직 없다: 읽을 수 있을 때까지 기다린다(W9f 적대 리뷰 1 회차 — 끝으로 보아 MCP 서버가 곧 끝났다).
                    .AGAIN => {
                        if (comptime builtin.os.tag == .windows) {
                            self.eof = true;
                        } else {
                            var pfd = [_]std.c.pollfd{.{ .fd = fd, .events = std.c.POLL.IN, .revents = 0 }};
                            _ = std.c.poll(&pfd, 1, -1);
                        }
                        continue;
                    },
                    else => {
                        self.eof = true;
                        continue;
                    },
                }
            }
            if (n == 0) {
                self.eof = true;
                continue;
            }
            try self.pending.appendSlice(gpa, buf[0..@intCast(n)]);
        }
    }
};

/// repl 한 줄 상한 — type 의 글·exec 의 식이 가장 크다(`maru mcp` 와 같다).
pub const repl_max_line_bytes: usize = 4 * 1024 * 1024;

const repl_help =
    \\repl: one `maru browser` command per line, without the `maru browser` prefix (quote with '…' or "…").
    \\  use <id>     pick the tab; later commands may leave out --surface (`open` picks the tab it opened)
    \\  help         show this help and the commands below
    \\  exit, quit   leave (also end of input); the exit status is 1 if any command failed
    \\
;

/// `maru browser repl` — 줄마다 하위 명령 하나를 돌린다. 한 명령이 실패해도 다음 줄로 간다(실패는 끝의 종료 상태로).
/// 표준 입력이 터미널이면 표준 오류에 프롬프트(`maru browser[7]> `)를 낸다 — 표준 출력은 명령 출력만(파이프로 넘겨도 섞이지 않게).
fn runRepl(io: std.Io, allocator: std.mem.Allocator, first: ?u64, fd: ?std.c.fd_t, stdout: *std.Io.Writer, stderr_raw: *std.Io.Writer) !void {
    session_holder = true; // W9e②: repl 은 오래 사는 세션 — 이 프로세스가 끝나면 조건이 풀린다
    var current = first;
    var any_failed = false;
    const interactive = std.c.isatty(fd orelse std.Io.File.stdin().handle) == 1;
    var reader: LineReader = .{ .fd = fd, .max = repl_max_line_bytes };
    defer reader.deinit(allocator);
    // 표준 오류를 못 써도(닫혔다) 명령은 계속 돈다 — 오류 줄 하나에 repl 이 끝나 뒤 명령이 「성공」 으로 사라졌다(W9f 적대 리뷰 2 회차).
    // 그래서 아래에서 나는 WriteFailed 는 표준 출력의 것이다: 끝내되 앞선 실패는 종료 상태로 남긴다.
    var lenient_buf: [256]u8 = undefined;
    var lenient: LenientWriter = .init(stderr_raw, &lenient_buf);
    const stderr = &lenient.interface;
    replLoop(io, allocator, &reader, interactive, &current, &any_failed, stdout, stderr) catch |e| switch (e) {
        error.WriteFailed => {},
        else => return e,
    };
    // 버퍼에 남은 글(Ctrl-D 뒤 줄바꿈 등)을 내보낸다 — 비우지 않아 셸 프롬프트가 repl 프롬프트 뒤에 붙었다(W9f 적대 리뷰 5 회차).
    stderr.flush() catch {};
    if (any_failed) return error.UnknownCommand;
}

/// 쓰기 실패를 삼키는 writer(repl 의 표준 오류).
const LenientWriter = struct {
    inner: *std.Io.Writer,
    interface: std.Io.Writer,

    fn init(inner: *std.Io.Writer, buffer: []u8) LenientWriter {
        return .{ .inner = inner, .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer } };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *LenientWriter = @alignCast(@fieldParentPtr("interface", w));
        self.inner.writeAll(w.buffered()) catch {};
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            self.inner.writeAll(d) catch {};
            n += d.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| self.inner.writeAll(last) catch {};
        n += last.len * splat;
        self.inner.flush() catch {};
        return n;
    }
};

fn replLoop(io: std.Io, allocator: std.mem.Allocator, reader: *LineReader, interactive: bool, current_ptr: *?u64, any_failed: *bool, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    var current = current_ptr.*;
    defer current_ptr.* = current;
    while (true) {
        if (interactive) {
            if (current) |id| try stderr.print("maru browser[{d}]> ", .{id}) else try stderr.writeAll("maru browser> ");
            try stderr.flush();
        }
        const item = (try reader.next(allocator)) orelse {
            if (interactive) stderr.writeAll("\n") catch {}; // Ctrl-D — 셸 프롬프트가 repl 프롬프트 뒤에 붙지 않게
            break;
        };
        const line = switch (item) {
            .too_long => {
                try stderr.writeAll("error: line too long\n");
                try stderr.flush();
                any_failed.* = true;
                continue;
            },
            .line => |l| l,
        };
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        switch (try browser.replLine(arena_state.allocator(), line, current)) {
            .empty => {},
            .exit => break,
            .help => {
                try stdout.writeAll(repl_help);
                try stdout.writeAll(browser.browser_help);
                try stdout.flush();
            },
            .use => |id| current = id,
            .bad_use => {
                try stderr.writeAll("error: use needs one tab id (see `list`)\n");
                try stderr.flush();
                any_failed.* = true;
            },
            .unterminated_quote => {
                try stderr.writeAll("error: unterminated quote\n");
                try stderr.flush();
                any_failed.* = true;
            },
            .command => |argv| if (!try replCommand(io, allocator, argv, &current, stdout, stderr)) {
                any_failed.* = true;
            },
        }
    }
}

/// repl 명령 하나 — 성공이면 true. 파싱 실패는 도움말 전체 대신 이유 한 줄. `open` 은 출력을 받아 그대로 내고 연 탭을 고른다.
fn replCommand(io: std.Io, allocator: std.mem.Allocator, argv: []const []const u8, current: *?u64, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !bool {
    var diag: browser.Diag = .{};
    const parsed = browser.parseDiag(argv, &diag) catch |e| {
        try stderr.writeAll("error: ");
        try writeParseReason(stderr, e, diag);
        try stderr.writeAll("\n");
        // 고른 탭이 없다 — 고르는 법을 알린다(W9f 적대 리뷰 4 회차).
        if (e == error.MissingSurface) try stderr.writeAll("hint: pick a tab with `use <id>` (ids are in `list`), or open one with `open`\n");
        try writeParseFollowUp(stderr, e, diag);
        try stderr.flush();
        return false;
    };
    switch (parsed) {
        .help => |topic| {
            // 안에서 `click --help` 는 그 명령, 맨 `--help` 는 repl 의 명령부터 전역 help 까지(이 repl 안이므로).
            try writeHelp(stdout, topic orelse "repl");
            try stdout.flush();
            return true;
        },
        .repl => {
            try stderr.writeAll("error: already in repl\n");
            try stderr.flush();
            return false;
        },
        .request => |req| if (req == .open) {
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            const ok = if (runRequest(io, allocator, req, &out.writer, stderr)) true else |e| try replFailure(e);
            try stdout.writeAll(out.written());
            try stdout.flush();
            if (ok) if (browser.openedId(out.written())) |id| {
                current.* = id;
            };
            return ok;
        } else {
            runRequest(io, allocator, req, stdout, stderr) catch |e| return replFailure(e);
            // 고른 탭을 닫았다 — 닫힌 id 로 다음 명령이 엉뚱한 안내와 실패하지 않게 비운다(W9f 적대 리뷰 4 회차).
            if (req == .close and current.* == req.close.surface_id) {
                current.* = null;
                try stderr.writeAll("(the picked tab was closed — pick another with `use <id>`)\n");
                try stderr.flush();
            }
            return true;
        },
        .trace => |t| {
            runTrace(io, allocator, t, stdout, stderr) catch |e| return replFailure(e);
            return true;
        },
        .screenshot => |shot| {
            // PNG 바이트를 내지 않는다 — 한 번짜리 CLI 와 같은 규칙(M5: 전에는 터미널일 때만 거절했다, W9f 적대 리뷰 4 회차).
            if (browser.cliOutputRefusal(parsed)) |why| {
                try stderr.print("error: {s}\n", .{why});
                try stderr.flush();
                return false;
            }
            runScreenshot(io, allocator, shot, stdout, stderr) catch |e| return replFailure(e);
            return true;
        },
    }
}

/// 명령 하나의 실패 — 출력이 닫히는 것은 repl 을 끝내고(쓸 곳이 없다), 그 밖은 오류 줄만 남기고 다음 줄로 간다.
fn replFailure(e: anyerror) !bool {
    if (e == error.WriteFailed or e == error.OutOfMemory) return e;
    return false;
}

test "W9f LineReader: 줄·줄바꿈으로 끝나지 않는 마지막 줄·상한 넘는 줄은 한 번만 알리고 나머지를 버린다" {
    var fds: [2]std.c.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    const big = array_repeat.repeat("x", 40);
    const input = "a b\n\n" ++ big ++ big ++ "\nafter\n" ++ big ++ "\nlast";
    try std.testing.expectEqual(@as(isize, input.len), std.c.write(fds[1], input, input.len));
    _ = std.c.close(fds[1]);
    var r: LineReader = .{ .fd = fds[0], .max = 64 };
    defer r.deinit(std.testing.allocator);
    const gpa = std.testing.allocator;
    try std.testing.expectEqualStrings("a b", (try r.next(gpa)).?.line);
    try std.testing.expectEqualStrings("", (try r.next(gpa)).?.line);
    try std.testing.expect((try r.next(gpa)).? == .too_long);
    try std.testing.expectEqualStrings("after", (try r.next(gpa)).?.line);
    try std.testing.expectEqualStrings(big, (try r.next(gpa)).?.line);
    try std.testing.expectEqualStrings("last", (try r.next(gpa)).?.line);
    try std.testing.expect((try r.next(gpa)) == null);
}

test "W9f LineReader: 읽기 조각을 넘어 상한을 넘는 줄 — 알림 한 번, 그 줄 끝까지 버린다" {
    var fds: [2]std.c.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    const gpa = std.testing.allocator;
    const long = try gpa.alloc(u8, 40 * 1024);
    defer gpa.free(long);
    @memset(long, 'y');
    // 파이프 버퍼(64 KiB 안)에 한 번에 — 읽기는 16 KiB 조각이라 상한(20 KiB)을 조각 사이에서 넘는다.
    try std.testing.expectEqual(@as(isize, @intCast(long.len)), std.c.write(fds[1], long.ptr, long.len));
    try std.testing.expectEqual(@as(isize, 3), std.c.write(fds[1], "\nok", 3));
    _ = std.c.close(fds[1]);
    var r: LineReader = .{ .fd = fds[0], .max = 20 * 1024 };
    defer r.deinit(gpa);
    try std.testing.expect((try r.next(gpa)).? == .too_long);
    try std.testing.expectEqualStrings("ok", (try r.next(gpa)).?.line);
    try std.testing.expect((try r.next(gpa)) == null);
}

test "W9f repl: 한 줄이라도 실패하면 종료 상태 1, exit 뒤 줄은 읽지 않는다, 오류 뒤에도 다음 줄로 간다" {
    const gpa = std.testing.allocator;
    const Case = struct { input: []const u8, fails: bool, out_has: ?[]const u8 = null, err_has: ?[]const u8 = null };
    for ([_]Case{
        .{ .input = "use x\nhelp\n", .fails = true, .out_has = "use <id>", .err_has = "use needs one tab id" },
        .{ .input = "help\nexit\nuse x\n", .fails = false, .out_has = "use <id>" },
        .{ .input = "use 5\n# c\n\n", .fails = false },
        .{ .input = "click --name 'x\n", .fails = true, .err_has = "unterminated quote" },
        .{ .input = "click --bogus\nrepl\n", .fails = true, .err_has = "already in repl" },
        .{ .input = "click --selector a\n", .fails = true, .err_has = "pick a tab with `use <id>`" }, // 고른 탭이 없다 — 고르는 법(W9f 적대 리뷰 4 회차)
    }) |c| {
        var fds: [2]std.c.fd_t = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
        defer _ = std.c.close(fds[0]);
        try std.testing.expectEqual(@as(isize, @intCast(c.input.len)), std.c.write(fds[1], c.input.ptr, c.input.len));
        _ = std.c.close(fds[1]);
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err: std.Io.Writer.Allocating = .init(gpa);
        defer err.deinit();
        const r = runRepl(std.testing.io, gpa, null, fds[0], &out.writer, &err.writer);
        if (c.fails) try std.testing.expectError(error.UnknownCommand, r) else try r;
        if (c.out_has) |h| try std.testing.expect(std.mem.indexOf(u8, out.written(), h) != null);
        if (c.err_has) |h| try std.testing.expect(std.mem.indexOf(u8, err.written(), h) != null);
    }
}

test "W9f 적대 리뷰 1 회차: 정확히 상한 길이의 줄은 받는다(넘는 줄만 알린다)" {
    var fds: [2]std.c.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    const exact = array_repeat.repeat("z", 64);
    const input = exact ++ "\n" ++ exact ++ "z\n";
    try std.testing.expectEqual(@as(isize, input.len), std.c.write(fds[1], input, input.len));
    _ = std.c.close(fds[1]);
    var r: LineReader = .{ .fd = fds[0], .max = 64 };
    defer r.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(exact, (try r.next(std.testing.allocator)).?.line);
    try std.testing.expect((try r.next(std.testing.allocator)).? == .too_long);
    try std.testing.expect((try r.next(std.testing.allocator)) == null);
}

test "W9f 적대 리뷰 1 회차: non-blocking 입력에서 아직 읽을 것이 없으면(EAGAIN) 끝이 아니라 기다린다" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest else {
        var fds: [2]std.c.fd_t = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
        defer _ = std.c.close(fds[0]);
        const fl = std.c.fcntl(fds[0], std.c.F.GETFL);
        var flags: std.c.O = @bitCast(@as(u32, @intCast(fl)));
        flags.NONBLOCK = true;
        _ = std.c.fcntl(fds[0], std.c.F.SETFL, @as(c_int, @bitCast(flags)));
        const Writer = struct {
            fn run(fd: std.c.fd_t) void {
                var ts: std.c.timespec = .{ .sec = 0, .nsec = 50 * std.time.ns_per_ms };
                _ = std.c.nanosleep(&ts, null);
                _ = std.c.write(fd, "late\n", 5);
                _ = std.c.close(fd);
            }
        };
        const t = try std.Thread.spawn(.{}, Writer.run, .{fds[1]});
        defer t.join();
        var r: LineReader = .{ .fd = fds[0], .max = 64 };
        defer r.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("late", (try r.next(std.testing.allocator)).?.line);
        try std.testing.expect((try r.next(std.testing.allocator)) == null);
    }
}

test "W9f 적대 리뷰 2 회차: CLI 의 exec args 깊이 상한은 서버 계약과 같다" {
    try std.testing.expectEqual(control_browser.execute_script_args_max_depth, browser.max_args_depth);
}

test "W9f 적대 리뷰 2 회차: repl — 표준 오류를 못 써도 다음 줄로 가고, 표준 출력이 닫혀 끝나도 앞선 실패는 종료 1" {
    const gpa = std.testing.allocator;
    for ([_]bool{ true, false }) |stderr_fails| {
        var fds: [2]std.c.fd_t = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
        defer _ = std.c.close(fds[0]);
        const input = "click\nhelp\n";
        try std.testing.expectEqual(@as(isize, input.len), std.c.write(fds[1], input, input.len));
        _ = std.c.close(fds[1]);
        var ok_out: std.Io.Writer.Allocating = .init(gpa);
        defer ok_out.deinit();
        var dead = std.Io.Writer.failing;
        const out = if (stderr_fails) &ok_out.writer else &dead;
        const err = if (stderr_fails) &dead else &ok_out.writer;
        try std.testing.expectError(error.UnknownCommand, runRepl(std.testing.io, gpa, null, fds[0], out, err));
        if (stderr_fails) try std.testing.expect(std.mem.indexOf(u8, ok_out.written(), "use <id>") != null); // help 는 돌았다
    }
}

test "W9f 적대 리뷰 3 회차: 실패를 삼키는 표준 오류도 쓴 것은 그대로 보낸다(splat·버퍼보다 긴 글)" {
    var inner: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer inner.deinit();
    var buf: [4]u8 = undefined;
    var lw: LenientWriter = .init(&inner.writer, &buf);
    try lw.interface.writeAll("abcdefgh");
    try lw.interface.splatByteAll('z', 5);
    var parts = [_][]const u8{ "x", "yz" };
    try lw.interface.writeSplatAll(&parts, 3);
    try lw.interface.flush();
    try std.testing.expectEqualStrings("abcdefghzzzzzxyzyzyz", inner.written());
}

test "W9f 적대 리뷰 3 회차: repl 의 use 로 고른 탭이 뒤 명령의 대상이 된다(서버 없이 — 「--surface 가 필요」 가 나오지 않는다)" {
    const gpa = std.testing.allocator;
    var fds: [2]std.c.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    const input = "use 5\nclick --selector a\n";
    try std.testing.expectEqual(@as(isize, input.len), std.c.write(fds[1], input, input.len));
    _ = std.c.close(fds[1]);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(gpa);
    defer err.deinit();
    runRepl(std.testing.io, gpa, null, fds[0], &out.writer, &err.writer) catch {};
    try std.testing.expect(std.mem.indexOf(u8, err.written(), "is required") == null);
}

test "W9f 적대 리뷰 5 회차: 터미널에서 Ctrl-D 로 끝내면 프롬프트 줄을 줄바꿈으로 닫는다(셸 프롬프트가 뒤에 붙지 않게)" {
    if (comptime builtin.os.tag == .macos) {
        const pty = struct {
            extern "c" fn openpty(amaster: *c_int, aslave: *c_int, name: ?[*]u8, termp: ?*anyopaque, winp: ?*anyopaque) c_int;
        };
        var master: c_int = undefined;
        var slave: c_int = undefined;
        if (pty.openpty(&master, &slave, null, null, null) != 0) return error.SkipZigTest;
        defer _ = std.c.close(slave);
        _ = std.c.close(master); // 입력 끝 — 터미널의 Ctrl-D 와 같다(읽기가 0 또는 EIO)
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer err.deinit();
        try runRepl(std.testing.io, std.testing.allocator, null, slave, &out.writer, &err.writer);
        try std.testing.expectEqualStrings("maru browser> \n", err.written());
    } else return error.SkipZigTest;
}

// ── W9d② v20 A R10(적대 검증 — --out): 모든 파싱 오류 안내는 영어이고 그 명령을 말한다, --out 은 1 MiB 본문(글자 경계에서 잘린 64 KiB 조각)을
// 그대로 모으고 바이너리 조각(패딩 포함)을 푼다, 서버가 알린 크기보다 덜 모은 채 끝나거나 조각 사이에 글·바이너리가 바뀌면 파일을 쓰지 않는다,
// 파일은 0600 이고 대상이 심볼릭 링크면 쓰지 않는다(재검증 4 차 뒤 B10-1).

test "W9d② v20 A R10: 파싱 오류 안내는 모두 영어다(한글이 없다)" {
    const names = comptime @typeInfo(browser.ParseError).error_set.error_names.?;
    try std.testing.expect(names.len > 40);
    inline for (names) |name| {
        const reason = usageReason(@field(browser.ParseError, name));
        var i: usize = 0;
        while (i < reason.len) : (i += 1) if (reason[i] >= 0xEA and reason[i] <= 0xED) {
            std.debug.print("R10: non-English usage reason for {s}: {s}\n", .{ name, reason });
            return error.NotEnglish;
        };
    }
}

test "W9d② v20 A R10: network-request --out= (빈 값)의 안내는 network-request 의 것이다 — screenshot 을 말하지 않는다" {
    const err = if (browser.parse(&.{ "network-request", "--surface", "3", "--req", "7", "--out=" })) |_| return error.ExpectedError else |e| e;
    try std.testing.expectEqual(browser.ParseError.MissingOutValue, err);
    const reason = usageReason(err);
    errdefer std.debug.print("R10: --out= reason for network-request: {s}\n", .{reason});
    try std.testing.expect(std.mem.indexOf(u8, reason, "screenshot") == null);
}

test "W9d② v20 A R10: --out 은 1 MiB 글 본문을 글자 경계의 64 KiB 조각으로 그대로 모으고, 바이너리 조각(패딩)을 푼다" {
    const ta = std.testing.allocator;
    // 3 바이트 글자(가)와 ASCII 를 섞은 꼭 1 MiB.
    const total: usize = browser.max_network_body_bytes;
    const text = try ta.alloc(u8, total);
    defer ta.free(text);
    var i: usize = 0;
    while (i < total) {
        if (i + 3 <= total and (i / 7) % 2 == 0) {
            @memcpy(text[i..][0..3], "가");
            i += 3;
        } else {
            text[i] = 'q';
            i += 1;
        }
    }
    var acc: BodyOut = .{ .marks = .init(ta) };
    defer acc.deinit(ta);
    var off: usize = 0;
    var rounds: usize = 0;
    while (true) : (rounds += 1) {
        try std.testing.expect(rounds <= body_out_max_rounds);
        try std.testing.expectEqual(@as(u32, @intCast(off)), acc.offset);
        // 서버(링의 writeBody)처럼: 끝은 다음 글자의 처음으로.
        var end = @min(off + body_out_piece_bytes, total);
        while (end < total and (text[end] & 0xC0) == 0x80) end -= 1;
        var o: std.json.ObjectMap = .empty;
        defer o.deinit(ta);
        try o.put(ta, "body_state", .{ .string = "captured" });
        try o.put(ta, "body_size", .{ .integer = @intCast(total) });
        try o.put(ta, "body_encoding", .{ .string = "utf-8" });
        try o.put(ta, "body", .{ .string = text[off..end] });
        if (end < total) try o.put(ta, "body_next_offset", .{ .integer = @intCast(end) });
        const step = try acc.add(ta, o);
        if (step == .done) break;
        try std.testing.expect(step == .more);
        off = end;
    }
    try std.testing.expectEqualSlices(u8, text, acc.body.items);
    // 바이너리 — 조각마다 따로 base64(가운데 조각의 패딩).
    var bin: BodyOut = .{ .marks = .init(ta) };
    defer bin.deinit(ta);
    const raw = [_]u8{ 0x1b, 0x5b, 0x32, 0x4a, 0x00, 0xff, 0x9b };
    const pieces = [_][]const u8{ raw[0..4], raw[4..] };
    var at: usize = 0;
    for (pieces, 0..) |p, k| {
        var enc: [16]u8 = undefined;
        var o: std.json.ObjectMap = .empty;
        defer o.deinit(ta);
        try o.put(ta, "body_state", .{ .string = "captured" });
        try o.put(ta, "body_size", .{ .integer = raw.len });
        try o.put(ta, "body_encoding", .{ .string = "base64" });
        try o.put(ta, "body", .{ .string = std.base64.standard.Encoder.encode(&enc, p) });
        at += p.len;
        if (k == 0) try o.put(ta, "body_next_offset", .{ .integer = @intCast(at) });
        _ = try bin.add(ta, o);
    }
    try std.testing.expectEqualSlices(u8, &raw, bin.body.items);
    try std.testing.expect(bin.binary);
}

test "W9d② v20 A R10: --out 은 서버가 알린 크기보다 덜 모은 채 끝나면 실패로 친다(파일을 쓰지 않는다)" {
    const ta = std.testing.allocator;
    {
        var acc: BodyOut = .{ .marks = .init(ta) };
        defer acc.deinit(ta);
        const first = try std.json.parseFromSlice(std.json.Value, ta, "{\"body_state\":\"captured\",\"body_size\":6,\"body_encoding\":\"utf-8\",\"body\":\"ab\",\"body_next_offset\":2}", .{});
        defer first.deinit();
        try std.testing.expect(try acc.add(ta, first.value.object) == .more);
        const short = try std.json.parseFromSlice(std.json.Value, ta, "{\"body_state\":\"captured\",\"body_size\":6,\"body_encoding\":\"utf-8\",\"body\":\"cd\"}", .{});
        defer short.deinit();
        const step = try acc.add(ta, short.value.object);
        errdefer std.debug.print("R10: short body ended as {s} with {d}/6 bytes\n", .{ @tagName(step), acc.body.items.len });
        try std.testing.expect(step == .fail);
    }
}

test "W9d② v20 A R10: --out 은 조각 사이에 글·바이너리가 바뀌면 실패로 친다" {
    const ta = std.testing.allocator;
    {
        var acc: BodyOut = .{ .marks = .init(ta) };
        defer acc.deinit(ta);
        const first = try std.json.parseFromSlice(std.json.Value, ta, "{\"body_state\":\"captured\",\"body_size\":4,\"body_encoding\":\"utf-8\",\"body\":\"ab\",\"body_next_offset\":2}", .{});
        defer first.deinit();
        try std.testing.expect(try acc.add(ta, first.value.object) == .more);
        const flip = try std.json.parseFromSlice(std.json.Value, ta, "{\"body_state\":\"captured\",\"body_size\":4,\"body_encoding\":\"base64\",\"body\":\"Y2Q=\"}", .{});
        defer flip.deinit();
        const step = try acc.add(ta, flip.value.object);
        errdefer std.debug.print("R10: encoding flip ended as {s}\n", .{@tagName(step)});
        try std.testing.expect(step == .fail);
    }
}

test "W9d② v20 A R10(재검증 4 차 뒤 B10-1 로 바꿈): --out 의 공개는 0600 이고, 대상이 심볼릭 링크면 쓰지 않는다 — 링크도 가리키던 파일도 그대로" {
    if (!@hasDecl(std.Io.File.Permissions, "toMode")) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = try OutTestRoot.init(io);
    defer tmp.deinit(io);
    try tmp.dir.writeFile(io, .{ .sub_path = "victim", .data = "KEEP" });
    try tmp.dir.symLink(io, "victim", "link", .{});
    try std.testing.expectError(error.OutputIsSymLink, publishInto(&tmp, io, "link", "BODY"));
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("KEEP", try tmp.dir.readFile(io, "victim", &buf));
    const st = try tmp.dir.statFile(io, "link", .{ .follow_symlinks = false });
    try std.testing.expectEqual(std.Io.File.Kind.sym_link, st.kind);
    try publishInto(&tmp, io, "plain", "BODY");
    const sp = try tmp.dir.statFile(io, "plain", .{ .follow_symlinks = false });
    try std.testing.expectEqual(std.Io.File.Kind.file, sp.kind);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), sp.permissions.toMode() & 0o777);
}

test "W9d② 재검증 N-g2: --out 이 없는 폴더·폴더인 대상이면 그 까닭을 말한다(아무것도 쓰지 않는다), 그 밖의 실패는 전의 글" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = try OutTestRoot.init(io);
    defer tmp.deinit(io);
    const missing = if (publishInto(&tmp, io, "no-such-dir/body.bin", "BODY")) |_| return error.TestUnexpectedResult else |e| e;
    try std.testing.expectEqualStrings("cannot write the output file: its directory does not exist — create it first or write under $TMPDIR", out_path.errorText(missing));
    try tmp.dir.createDir(io, "target", .default_dir);
    const dir_target = if (publishInto(&tmp, io, "target", "BODY")) |_| return error.TestUnexpectedResult else |e| e;
    try std.testing.expectEqualStrings("cannot write the output file: the path is a directory", out_path.errorText(dir_target));
    var it = (try tmp.dir.openDir(io, "target", .{ .iterate = true })).iterate();
    try std.testing.expect((try it.next(io)) == null);
    try std.testing.expectEqualStrings("cannot write the output file: permission denied", out_path.errorText(error.AccessDenied));
    try std.testing.expectEqualStrings("cannot publish the output file atomically", out_path.errorText(error.NoSpaceLeft));
}

test "W9d② 재검증 3 차 N-h1·N-h3: --out 이 `<폴더>/.`·`.`·`..`·`/`·`<폴더>/` 면 「폴더다」, 없는 `<새이름>/`·`<파일>/` 이면 「폴더를 뜻한다」 — 멈추지 않고 아무것도 남기지 않는다" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = try OutTestRoot.init(io);
    defer tmp.deinit(io);
    try tmp.dir.createDir(io, "adir", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "afile", .data = "KEEP" });
    const is_dir = "cannot write the output file: the path is a directory";
    const names_dir = "cannot write the output file: the path names a directory (it ends with /, . or ..)";
    for ([_]struct { path: []const u8, text: []const u8 }{
        .{ .path = "adir/.", .text = is_dir },
        .{ .path = ".", .text = is_dir },
        .{ .path = "..", .text = is_dir },
        .{ .path = "adir/..", .text = is_dir },
        .{ .path = "adir/", .text = is_dir },
        .{ .path = "/", .text = is_dir },
        .{ .path = "newname/", .text = names_dir },
        .{ .path = "adir/newname/", .text = names_dir },
        .{ .path = "afile/", .text = names_dir },
        .{ .path = "no-such-dir/.", .text = names_dir },
    }) |case| {
        const err = if (publishInto(&tmp, io, case.path, "BODY")) |_| {
            std.debug.print("N-h1/N-h3: {s} was written\n", .{case.path});
            return error.TestUnexpectedResult;
        } else |e| e;
        errdefer std.debug.print("N-h1/N-h3: {s} -> {s}\n", .{ case.path, @errorName(err) });
        try std.testing.expectEqualStrings(case.text, out_path.errorText(err));
    }
    // 아무것도 남기지 않았다 — 임시 파일도, `newname` 파일도.
    var names: usize = 0;
    var it = (try tmp.dir.openDir(io, ".", .{ .iterate = true })).iterate();
    while (try it.next(io)) |e| {
        errdefer std.debug.print("left: {s}\n", .{e.name});
        try std.testing.expect(std.mem.eql(u8, e.name, "adir") or std.mem.eql(u8, e.name, "afile"));
        names += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), names);
    var sub = (try tmp.dir.openDir(io, "adir", .{ .iterate = true })).iterate();
    try std.testing.expect((try sub.next(io)) == null);
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("KEEP", try tmp.dir.readFile(io, "afile", &buf));
    // 폴더를 뜻하지 않는 꼴은 쓴다(가운데의 `.` 조각). 점으로 시작하는 이름은 2026-11-15 부터 숨은 이름이라 거절한다(전에는 썼다).
    try std.testing.expectError(error.HiddenPath, publishInto(&tmp, io, ".hidden", "B1"));
    try publishInto(&tmp, io, "adir/./x.json", "B2");
    try std.testing.expectEqualStrings("B2", try tmp.dir.readFile(io, "adir/x.json", &buf));
}

// ── W9d② 최종 재검증(검증자 v20f A R10·B 16 의 재현을 회귀 시험으로) ────────────────────────────────────────────────

/// 조각을 차례로 `add` 에 넣고 마지막 걸음(`more`·`done`·실패 글)과 모은 바이트.
fn v20fRun(pieces: []const []const u8) !struct { step: []const u8, body: []u8 } {
    const ta = std.testing.allocator;
    var acc: BodyOut = .{ .marks = .init(ta) };
    defer acc.deinit(ta);
    var last: []const u8 = "more";
    for (pieces) |p| {
        const v = try std.json.parseFromSlice(std.json.Value, ta, p, .{});
        defer v.deinit();
        const step = try acc.add(ta, v.value.object);
        last = switch (step) {
            .more => "more",
            .done => "done",
            .fail => |m| m,
        };
        if (step != .more) break;
    }
    return .{ .step = last, .body = try ta.dupe(u8, acc.body.items) };
}

test "W9d② 최종 재검증 N-b(v20f A R10-1): --out — 다음 오프셋이 모은 길이와 다르면(틈·겹침) 크기 합이 맞아도, 크기가 음수면 실패(파일 없음); 대조: 크기 0·바이너리→글 바뀜·크기가 뒤에 생김·꼭 맞는 두 조각" {
    const ta = std.testing.allocator;
    const Case = struct { name: []const u8, pieces: []const []const u8, want: []const u8 };
    const cases = [_]Case{
        // 틈: 0..3 을 받고 다음은 4 부터 — 3 이 빠진 채 크기 6 이 찬다.
        .{ .name = "gap", .pieces = &.{ "{\"body_state\":\"captured\",\"body_size\":6,\"body_encoding\":\"utf-8\",\"body\":\"abc\",\"body_next_offset\":4}", "{\"body_state\":\"captured\",\"body_size\":6,\"body_encoding\":\"utf-8\",\"body\":\"def\"}" }, .want = "the body pieces did not line up" },
        // 겹침: 0..4 를 받고 다음은 2 부터.
        .{ .name = "overlap", .pieces = &.{ "{\"body_state\":\"captured\",\"body_size\":6,\"body_encoding\":\"utf-8\",\"body\":\"abcd\",\"body_next_offset\":2}", "{\"body_state\":\"captured\",\"body_size\":6,\"body_encoding\":\"utf-8\",\"body\":\"ef\"}" }, .want = "the body pieces did not line up" },
        // 바이너리 조각의 틈(푼 바이트 2 개 뒤 다음은 3).
        .{ .name = "binary gap", .pieces = &.{ "{\"body_state\":\"captured\",\"body_size\":4,\"body_encoding\":\"base64\",\"body\":\"AAE=\",\"body_next_offset\":3}", "{\"body_state\":\"captured\",\"body_size\":4,\"body_encoding\":\"base64\",\"body\":\"AgM=\"}" }, .want = "the body pieces did not line up" },
        // 크기가 음수·정수가 아니다(서버 잘못) — 견줄 수 없다.
        .{ .name = "negative size", .pieces = &.{"{\"body_state\":\"captured\",\"body_size\":-5,\"body_encoding\":\"utf-8\",\"body\":\"ab\"}"}, .want = "the server returned a malformed body piece" },
        .{ .name = "string size", .pieces = &.{"{\"body_state\":\"captured\",\"body_size\":\"2\",\"body_encoding\":\"utf-8\",\"body\":\"ab\"}"}, .want = "the server returned a malformed body piece" },
        // 대조.
        .{ .name = "empty", .pieces = &.{"{\"body_state\":\"captured\",\"body_size\":0,\"body_encoding\":\"utf-8\",\"body\":\"\"}"}, .want = "done" },
        .{ .name = "base64 then utf-8", .pieces = &.{ "{\"body_state\":\"captured\",\"body_size\":4,\"body_encoding\":\"base64\",\"body\":\"YWI=\",\"body_next_offset\":2}", "{\"body_state\":\"captured\",\"body_size\":4,\"body_encoding\":\"utf-8\",\"body\":\"cd\"}" }, .want = "the body changed while it was read" },
        .{ .name = "size appears later", .pieces = &.{ "{\"body_state\":\"captured\",\"body_encoding\":\"utf-8\",\"body\":\"ab\",\"body_next_offset\":2}", "{\"body_state\":\"captured\",\"body_size\":4,\"body_encoding\":\"utf-8\",\"body\":\"cd\"}" }, .want = "the body changed while it was read" },
        .{ .name = "exact two pieces", .pieces = &.{ "{\"body_state\":\"captured\",\"body_size\":4,\"body_encoding\":\"utf-8\",\"body\":\"ab\",\"body_next_offset\":2}", "{\"body_state\":\"captured\",\"body_size\":4,\"body_encoding\":\"utf-8\",\"body\":\"cd\"}" }, .want = "done" },
    };
    for (cases) |c| {
        const r = try v20fRun(c.pieces);
        defer ta.free(r.body);
        errdefer std.debug.print("N-b {s}: {s} body '{s}'\n", .{ c.name, r.step, r.body });
        try std.testing.expectEqualStrings(c.want, r.step);
    }
}

// ── 검증자 v20f B 16(N4 의 경계) ──────────────────────────────────────────────────────────────────────────────

fn v20fPieces(pieces: []const []const u8) !union(enum) { done: []u8, fail: []const u8 } {
    const ta = std.testing.allocator;
    var acc: BodyOut = .{ .marks = .init(ta) };
    defer acc.deinit(ta);
    for (pieces, 0..) |p, k| {
        const v = try std.json.parseFromSlice(std.json.Value, ta, p, .{});
        defer v.deinit();
        switch (try acc.add(ta, v.value.object)) {
            .more => if (k + 1 == pieces.len) return error.NotEnded,
            .done => return .{ .done = try ta.dupe(u8, acc.body.items) },
            .fail => |m| return .{ .fail = m },
        }
    }
    return error.NotEnded;
}

test "W9d② v20f 16: --out boundaries (N4) — exact sizes end, short and long ends fail, a body without a size is taken as is, binary pieces decode and are checked, flips either way fail, a piece that does not advance fails" {
    const ta = std.testing.allocator;
    const Exp = union(enum) { done: []const u8, fail: []const u8 };
    const cases = [_]struct { pieces: []const []const u8, want: Exp }{
        .{ .pieces = &.{"{\"body_state\":\"captured\",\"body_size\":1,\"body_encoding\":\"utf-8\",\"body\":\"a\"}"}, .want = .{ .done = "a" } },
        .{ .pieces = &.{"{\"body_state\":\"captured\",\"body_size\":3,\"body_encoding\":\"utf-8\",\"body\":\"ab\"}"}, .want = .{ .fail = "the body ended before its size was reached" } },
        .{ .pieces = &.{"{\"body_state\":\"captured\",\"body_size\":2,\"body_encoding\":\"utf-8\",\"body\":\"abc\"}"}, .want = .{ .fail = "the body ended before its size was reached" } },
        .{ .pieces = &.{"{\"body_state\":\"captured\",\"body_encoding\":\"utf-8\",\"body\":\"ab\"}"}, .want = .{ .done = "ab" } }, // no size: nothing to compare (documented)
        .{ .pieces = &.{"{\"body_state\":\"captured\",\"body_size\":3,\"body_encoding\":\"base64\",\"body\":\"AAEC\"}"}, .want = .{ .done = "\x00\x01\x02" } },
        .{ .pieces = &.{"{\"body_state\":\"captured\",\"body_size\":4,\"body_encoding\":\"base64\",\"body\":\"AAEC\"}"}, .want = .{ .fail = "the body ended before its size was reached" } },
        .{ .pieces = &.{"{\"body_state\":\"captured\",\"body_size\":1,\"body_encoding\":\"base64\",\"body\":\"A\"}"}, .want = .{ .fail = "the server returned a malformed body piece" } },
        .{ .pieces = &.{ "{\"body_state\":\"captured\",\"body_size\":5,\"body_encoding\":\"utf-8\",\"body\":\"ab\",\"body_next_offset\":2}", "{\"body_state\":\"captured\",\"body_size\":5,\"body_encoding\":\"utf-8\",\"body\":\"cd\",\"body_next_offset\":4}", "{\"body_state\":\"captured\",\"body_size\":5,\"body_encoding\":\"utf-8\",\"body\":\"e\"}" }, .want = .{ .done = "abcde" } },
        .{ .pieces = &.{ "{\"body_state\":\"captured\",\"body_size\":4,\"body_encoding\":\"base64\",\"body\":\"AAE=\",\"body_next_offset\":2}", "{\"body_state\":\"captured\",\"body_size\":4,\"body_encoding\":\"utf-8\",\"body\":\"cd\"}" }, .want = .{ .fail = "the body changed while it was read" } },
        .{ .pieces = &.{ "{\"body_state\":\"captured\",\"body_size\":4,\"body_encoding\":\"base64\",\"body\":\"AAE=\",\"body_next_offset\":2}", "{\"body_state\":\"captured\",\"body_size\":4,\"body_encoding\":\"base64\",\"body\":\"AgM=\"}" }, .want = .{ .done = "\x00\x01\x02\x03" } },
        .{ .pieces = &.{ "{\"body_state\":\"captured\",\"body_size\":4,\"body_encoding\":\"utf-8\",\"body\":\"ab\",\"body_next_offset\":2}", "{\"body_state\":\"captured\",\"body_size\":4,\"body_encoding\":\"utf-8\",\"body\":\"cd\",\"body_next_offset\":2}" }, .want = .{ .fail = "the body did not advance" } },
        .{ .pieces = &.{ "{\"body_state\":\"captured\",\"body_size\":4,\"body_encoding\":\"utf-8\",\"body\":\"ab\",\"body_next_offset\":2}", "{\"body_state\":\"captured\",\"body_encoding\":\"utf-8\",\"body\":\"cd\"}" }, .want = .{ .fail = "the body changed while it was read" } },
        .{ .pieces = &.{"{\"body_state\":\"captured\",\"body_size\":0,\"body_encoding\":\"utf-8\",\"body\":\"\"}"}, .want = .{ .done = "" } },
    };
    for (cases, 0..) |c, i| {
        const got = try v20fPieces(c.pieces);
        errdefer std.debug.print("v20f 16 case {d}: got {s}\n", .{ i, @tagName(got) });
        switch (c.want) {
            .done => |w| {
                try std.testing.expect(got == .done);
                defer ta.free(got.done);
                try std.testing.expectEqualSlices(u8, w, got.done);
            },
            .fail => |w| {
                try std.testing.expect(got == .fail);
                try std.testing.expectEqualStrings(w, got.fail);
            },
        }
    }
}

// 재검증 4 차 뒤 B10-1·B10-2(검증자 B R10 의 관찰 시험을 단언으로): screenshot·exec·network-request·trace 의 `--out` 은 모두 `openOut`·`writeOut` 을 거친다
// (`run.zig` 의 세 부름) — 셋이 같은 규칙이다.
test "W9d② 재검증 4 차 뒤 B10-1·B10-2: --out 이 심볼릭 링크(폴더·파일·끊긴 것)면 쓰지 않고 그 까닭을, 파일 밑·NUL 경로도 그 까닭을 — 아무것도 바꾸지 않는다" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = try OutTestRoot.init(io);
    defer tmp.deinit(io);
    try tmp.dir.createDir(io, "adir", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "afile", .data = "KEEP" });
    try tmp.dir.symLink(io, "adir", "ldir", .{ .is_directory = true });
    try tmp.dir.symLink(io, "afile", "lfile", .{});
    try tmp.dir.symLink(io, "missing", "ldead", .{});
    try tmp.dir.symLink(io, "ldir", "lldir", .{ .is_directory = true });
    const is_dir = "cannot write the output file: the path is a directory";
    const is_link = "cannot write the output file: the path is a symbolic link";
    for ([_]struct { path: []const u8, text: []const u8 }{
        .{ .path = "ldir", .text = is_dir },
        .{ .path = "lldir", .text = is_dir },
        .{ .path = "ldir/", .text = is_dir },
        .{ .path = "lfile", .text = is_link },
        .{ .path = "ldead", .text = is_link },
        .{ .path = "afile/x", .text = "cannot write the output file: a part of its directory path is not a directory" },
        .{ .path = "a\x00b", .text = "cannot write the output file: the path is not a valid file name" },
    }) |case| {
        const err = if (publishInto(&tmp, io, case.path, "BODY")) |_| {
            std.debug.print("B10: {s} was written\n", .{case.path});
            return error.TestUnexpectedResult;
        } else |e| e;
        errdefer std.debug.print("B10: {s} -> {s}\n", .{ case.path, @errorName(err) });
        try std.testing.expectEqualStrings(case.text, out_path.errorText(err));
    }
    // 아무것도 바뀌지 않았다 — 링크는 링크, 폴더는 비었고, 파일은 그대로, 다른 이름은 없다.
    for ([_][]const u8{ "ldir", "lfile", "ldead", "lldir" }) |l| {
        const st = try tmp.dir.statFile(io, l, .{ .follow_symlinks = false });
        try std.testing.expectEqual(std.Io.File.Kind.sym_link, st.kind);
    }
    var sub = (try tmp.dir.openDir(io, "adir", .{ .iterate = true })).iterate();
    try std.testing.expect((try sub.next(io)) == null);
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("KEEP", try tmp.dir.readFile(io, "afile", &buf));
    var names: usize = 0;
    var it = (try tmp.dir.openDir(io, ".", .{ .iterate = true })).iterate();
    while (try it.next(io)) |_| names += 1;
    try std.testing.expectEqual(@as(usize, 6), names);
    // 가운데 조각의 링크는 따른다 — 링크된 폴더 안에는 쓴다.
    try publishInto(&tmp, io, "ldir/x.json", "B");
    try std.testing.expectEqualStrings("B", try tmp.dir.readFile(io, "adir/x.json", &buf));
}

test "W9d② 재검증 5 차 R10(v20k): --out 공격 — 링크 고리·긴 이름·링크된 폴더 밑의 링크·끊긴 가운데 링크·폴더 링크 뒤 /. — 저마다 까닭의 글, 가리키는 파일은 그대로" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = try OutTestRoot.init(io);
    defer tmp.deinit(io);
    try tmp.dir.createDir(io, "adir", .default_dir);
    try tmp.dir.symLink(io, "loop", "loop", .{});
    try tmp.dir.symLink(io, "adir", "ldir", .{ .is_directory = true });
    try tmp.dir.writeFile(io, .{ .sub_path = "adir/f", .data = "KEEP" });
    try tmp.dir.symLink(io, "f", "adir/lf", .{});
    try tmp.dir.symLink(io, "nowhere", "ldead", .{});
    var long: [300]u8 = undefined;
    @memset(&long, 'a');
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "loop", "cannot write the output file: the path is a symbolic link" },
        .{ "ldir/lf", "cannot write the output file: the path is a symbolic link" },
        .{ "ldead/x", "cannot write the output file: its directory does not exist — create it first or write under $TMPDIR" },
        .{ "ldir/.", "cannot write the output file: the path is a directory" },
        .{ "ldir/..", "cannot write the output file: the path is a directory" },
        .{ "ldir/./lf", "cannot write the output file: the path is a symbolic link" },
        // 재검증 5 차 R10: 긴 이름은 그 까닭(전에는 「atomically」).
        .{ long[0..], "cannot write the output file: a name in the path is too long" },
        .{ "adir/f/", "cannot write the output file: the path names a directory (it ends with /, . or ..)" },
    };
    for (cases) |c| {
        const e = if (publishInto(&tmp, io, c[0], "BODY")) |_| return error.TestUnexpectedResult else |e| e;
        try std.testing.expectEqualStrings(c[1], out_path.errorText(e));
    }
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("KEEP", try tmp.dir.readFile(io, "adir/f", &buf));
}

test "--out: 긴 조각과 링크 확장도 panic 없이 거절하고 255바이트 이름은 보존한다" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = try OutTestRoot.init(io);
    defer tmp.deinit(io);
    var long: [300]u8 = undefined;
    @memset(&long, 'a');
    try std.testing.expectError(error.NameTooLong, publishInto(&tmp, io, &long, "BODY"));
    // 최종 링크는 원래 계약대로 링크 오류이며, 중간 링크의 긴 대상은 이름 오류다.
    try tmp.dir.symLink(io, &long, "long-target", .{});
    try std.testing.expectError(error.OutputIsSymLink, publishInto(&tmp, io, "long-target", "BODY"));
    try std.testing.expectError(error.NameTooLong, publishInto(&tmp, io, "long-target/result", "BODY"));
    var suffix: [304]u8 = undefined;
    @memcpy(suffix[0..300], &long);
    @memcpy(suffix[300..], "/out");
    try std.testing.expectError(error.NameTooLong, publishInto(&tmp, io, &suffix, "BODY"));
    @memcpy(suffix[300..], "/../");
    try std.testing.expectError(error.DirectoryPath, publishInto(&tmp, io, &suffix, "BODY"));
    try std.testing.expectError(error.NameTooLong, publishInto(&tmp, io, long[0..256], "BODY"));
    try publishInto(&tmp, io, long[0..255], "KEEP");
    var bytes: [8]u8 = undefined;
    try std.testing.expectEqualStrings("KEEP", try tmp.dir.readFile(io, long[0..255], &bytes));
    var target: [300]u8 = undefined;
    const count = try tmp.dir.readLink(io, "long-target", &target);
    try std.testing.expectEqualSlices(u8, &long, target[0..count]);
}

// ── M8: 파싱 오류 글이 틀린 낱말을 말한다(한 번짜리 CLI·repl 이 같은 `writeParseReason` 을 쓴다) ─────────────────────────────

fn usageFor(args: []const []const u8, buf: []u8) ![]const u8 {
    var diag: browser.Diag = .{};
    const err = if (browser.parseDiag(args, &diag)) |_| return error.TestExpectedError else |e| e;
    var w = std.Io.Writer.fixed(buf);
    try writeUsage(&w, err, diag);
    return w.buffered();
}

test "M8: 모르는 옵션·남는 인자·모르는 명령은 그 낱말을 말하고, 명령을 알면 머리에 그 이름을 붙인다" {
    var buf: [16 * 1024]u8 = undefined;
    try std.testing.expect(std.mem.startsWith(u8, try usageFor(&.{ "click", "--surface", "1", "--selector", "a", "--valeu", "x" }, &buf), "maru browser click: unknown option '--valeu'\n"));
    try std.testing.expect(std.mem.startsWith(u8, try usageFor(&.{ "list", "--surface", "1" }, &buf), "maru browser list: unknown option '--surface'\n"));
    try std.testing.expect(std.mem.startsWith(u8, try usageFor(&.{ "snapshot", "--surface", "1", "--interactive", "yes" }, &buf), "maru browser snapshot: too many arguments: 'yes' was not expected\n"));
    try std.testing.expect(std.mem.startsWith(u8, try usageFor(&.{"nosuchcmd"}, &buf), "maru browser: unknown subcommand 'nosuchcmd'\n"));
    // 이름이 없는 이유는 지금 글 그대로(머리만 명령 이름).
    try std.testing.expect(std.mem.startsWith(u8, try usageFor(&.{"get-url"}, &buf), "maru browser get-url: --surface <id> is required\n"));
    try std.testing.expect(std.mem.startsWith(u8, try usageFor(&.{}, &buf), "maru browser: a subcommand is required\n"));
    // 값 없는 옵션도 그 이름을(전에는 「the option needs a value」 — 옵션이 여럿인 줄에서 어느 것인지 몰랐다).
    try std.testing.expect(std.mem.startsWith(u8, try usageFor(&.{ "click", "--surface", "1", "--selector" }, &buf), "maru browser click: option '--selector' needs a value\n  click "));
    try std.testing.expect(std.mem.startsWith(u8, try usageFor(&.{ "click", "--surface" }, &buf), "maru browser click: option '--surface' needs a value\n"));
}

test "M8: 되비추는 낱말 — 옵션의 `=` 뒤 값은 싣지 않고, 보이지 않는 글자는 `<U+XXXX>` 로 보이고, 64 바이트에서 자른다" {
    var buf: [16 * 1024]u8 = undefined;
    const secret = try usageFor(&.{ "emulate", "--surface", "1", "--zoom-json=hunter2" }, &buf);
    try std.testing.expect(std.mem.startsWith(u8, secret, "maru browser emulate: unknown option '--zoom-json'\n"));
    try std.testing.expect(std.mem.indexOf(u8, secret, "hunter2") == null);
    // 보이지 않는 글자는 빼지 않고 **보이게** 쓴다 — 빼면 틀린 낱말이 맞는 옵션처럼 보인다(`--sel<ZWSP>ector` → 「unknown option '--selector'」).
    // 쓰는 꼴은 편집기가 숨은 글자를 보이는 꼴과 같다(`hazard.displayText`). ASCII 라 화면을 흔들지 못한다.
    const esc = try usageFor(&.{ "get-url", "--surface", "1", "--\x1b[2J\u{202e}x" }, &buf);
    const first = esc[0..std.mem.indexOfScalar(u8, esc, '\n').?];
    try std.testing.expectEqualStrings("maru browser get-url: unknown option '--<U+001B>[2J<U+202E>x'", first);
    const Hidden = struct { in: []const u8, shown: []const u8 };
    for ([_]Hidden{
        .{ .in = "--sel\u{200B}ector", .shown = "'--sel<U+200B>ector'" }, // ZWSP — #4729 적대 3 회차
        .{ .in = "--sel\u{FEFF}ector", .shown = "'--sel<U+FEFF>ector'" }, // BOM
        .{ .in = "--sel\u{2060}ector", .shown = "'--sel<U+2060>ector'" }, // word joiner
        .{ .in = "--sel\u{00AD}ector", .shown = "'--sel<U+00AD>ector'" }, // soft hyphen
        .{ .in = "--sel\u{200D}ector", .shown = "'--sel<U+200D>ector'" }, // ZWJ
        .{ .in = "--sel\u{FE0F}ector", .shown = "'--sel<U+FE0F>ector'" }, // 변이 선택자
        .{ .in = "--sel\u{3164}ector", .shown = "'--sel<U+3164>ector'" }, // 한글 채움(빈 칸으로 그려진다)
        .{ .in = "--sel\u{E0041}ector", .shown = "'--sel<U+E0041>ector'" }, // 태그 글자
        .{ .in = "--sel\u{2028}ector", .shown = "'--sel<U+2028>ector'" }, // 줄 구분
        .{ .in = "--sel\x7fector", .shown = "'--sel<U+007F>ector'" }, // DEL
        // 깨진 UTF-8 — 시작 바이트가 아닌 바이트(0xA0·0xFF)·홀로 선 C1 바이트(0x9B — CSI 의 8 비트 꼴)·surrogate 는 모두 `<U+FFFD>`(날 바이트도,
        // 가짜 `<U+009B>` 도 아니다).
        .{ .in = "--a\xa0b", .shown = "'--a<U+FFFD>b'" },
        .{ .in = "--a\xffb", .shown = "'--a<U+FFFD>b'" },
        .{ .in = "--a\x9bb", .shown = "'--a<U+FFFD>b'" },
        .{ .in = "--a\xed\xa0\x80b", .shown = "'--a<U+FFFD><U+FFFD><U+FFFD>b'" },
        .{ .in = "--a\xe2\x80", .shown = "'--a<U+FFFD><U+FFFD>'" }, // 끝에서 잘린 시퀀스
        .{ .in = "--s\u{00A0}x", .shown = "'--s\u{00A0}x'" }, // 대조: NBSP 는 보이는 빈칸이라 그대로
        .{ .in = "--한글", .shown = "'--한글'" }, // 대조: 보통 글자
    }) |h| {
        const u = try usageFor(&.{ "get-url", "--surface", "1", h.in }, &buf);
        try std.testing.expect(std.mem.startsWith(u8, u, "maru browser get-url: unknown option "));
        const line = u[0..std.mem.indexOfScalar(u8, u, '\n').?];
        errdefer std.debug.print("되비춤: {s}\n", .{line});
        try std.testing.expectEqualStrings(h.shown, line["maru browser get-url: unknown option ".len..]);
    }
    // 남는 인자·모르는 명령도 같은 함수다.
    const extra = try usageFor(&.{ "get-url", "--surface", "1", "ex\u{200B}tra" }, &buf);
    try std.testing.expect(std.mem.startsWith(u8, extra, "maru browser get-url: too many arguments: 'ex<U+200B>tra' was not expected\n"));
    const sub = try usageFor(&.{"cl\u{200B}ick"}, &buf);
    try std.testing.expect(std.mem.startsWith(u8, sub, "maru browser: unknown subcommand 'cl<U+200B>ick'\n"));
    // 자르기는 **입력** 64 바이트에서(보이게 쓴 꼴이 길어져도 한 줄 — ZWSP 30 개 = 90 바이트 → 21 개 + 「…」).
    const zw = try usageFor(&.{ "get-url", "--surface", "1", array_repeat.repeat("\u{200B}", 30) }, &buf);
    try std.testing.expect(std.mem.startsWith(u8, zw, "maru browser get-url: too many arguments: '" ++ array_repeat.repeat("<U+200B>", 21) ++ "'… was not expected\n"));
    const long = array_repeat.repeat("x", 200);
    const l = try usageFor(&.{ "get-url", "--surface", "1", long }, &buf);
    try std.testing.expect(std.mem.startsWith(u8, l, "maru browser get-url: too many arguments: '" ++ array_repeat.repeat("x", 64) ++ "'… was not expected\n"));
    // 글자 경계에서 자른다(3 바이트 글자가 64 바이트에 걸쳐도 깨진 바이트를 내지 않는다).
    const ko = array_repeat.repeat("가", 30); // 90 바이트
    const k = try usageFor(&.{ "get-url", "--surface", "1", ko }, &buf);
    try std.testing.expect(std.mem.startsWith(u8, k, "maru browser get-url: too many arguments: '" ++ array_repeat.repeat("가", 21) ++ "'…"));
}

test "M8: repl 의 파싱 오류도 낱말을 말한다" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();
    var current: ?u64 = 3;
    try std.testing.expect(!try replCommand(std.testing.io, std.testing.allocator, &.{ "click", "--valeu", "x" }, &current, &out.writer, &err.writer));
    // D2: 이유 한 줄 뒤에 그 명령의 help 몇 줄(전역 help 전체가 아니다).
    try std.testing.expect(std.mem.startsWith(u8, err.written(), "error: unknown option '--valeu'\n  click "));
    try std.testing.expect(std.mem.endsWith(u8, err.written(), browser.help_footer));
    try std.testing.expect(std.mem.indexOf(u8, err.written(), "  navigate ") == null);
    err.clearRetainingCapacity();
    try std.testing.expect(!try replCommand(std.testing.io, std.testing.allocator, &.{ "set-cookie", "--name" }, &current, &out.writer, &err.writer));
    try std.testing.expect(std.mem.startsWith(u8, err.written(), "error: option '--name' needs a value\n  set-cookie "));
}

test "M4·D2: 파싱 오류 뒤에는 그 명령의 help 만, 모르는 명령은 명령 목록 한 줄, 맨 `maru browser` 만 전역 help" {
    var buf: [16 * 1024]u8 = undefined;
    const typo = try usageFor(&.{ "click", "--surface", "1", "--selector", "a", "--valeu", "x" }, &buf);
    try std.testing.expect(std.mem.startsWith(u8, typo, "maru browser click: unknown option '--valeu'\n  click "));
    try std.testing.expect(std.mem.endsWith(u8, typo, browser.help_footer));
    try std.testing.expect(typo.len < 1024); // 전에는 9.4 KB
    const unknown = try usageFor(&.{"nosuchcmd"}, &buf);
    try std.testing.expect(std.mem.startsWith(u8, unknown, "maru browser: unknown subcommand 'nosuchcmd'\ncommands (maru browser <command> --help shows one): list "));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, unknown, "\n"));
    const bare = try usageFor(&.{}, &buf);
    try std.testing.expect(std.mem.endsWith(u8, bare, browser.browser_help));
    // `nosuchcmd --help` 도 모르는 명령이다(rc 1 — 전에는 전역 help 를 rc 0 으로 냈다).
    const unknown_help = try usageFor(&.{ "nosuchcmd", "--help" }, &buf);
    try std.testing.expect(std.mem.startsWith(u8, unknown_help, "maru browser: unknown subcommand 'nosuchcmd'\n"));
}

test "M4: --help 의 글 — 명령이면 그 명령, 없으면 전역, repl 이면 repl 의 명령부터 전역까지" {
    var buf: [16 * 1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeHelp(&w, "open");
    try std.testing.expect(std.mem.startsWith(u8, w.buffered(), "  open "));
    try std.testing.expect(w.buffered().len < 512);
    w = std.Io.Writer.fixed(&buf);
    try writeHelp(&w, null);
    try std.testing.expectEqualStrings(browser.browser_help, w.buffered());
    w = std.Io.Writer.fixed(&buf);
    try writeHelp(&w, "repl");
    try std.testing.expect(std.mem.startsWith(u8, w.buffered(), repl_help));
    try std.testing.expect(std.mem.endsWith(u8, w.buffered(), browser.browser_help));
}

test "M5: 한 번짜리 CLI 는 --out 없는 screenshot 을 앱에 닿기 전에 거절한다(Sink.process)" {
    // 거절은 소켓을 찾기 전이라 이 시험은 어떤 maru 에도 연결하지 않는다(capture 갈래는 연결하므로 여기서 돌리지 않는다 — 실제 바이너리
    // 하네스가 가짜 끝점으로 MCP 이미지를 본다).
    const Args = struct {
        items: []const []const u8,
        i: usize = 0,
        fn next(self: *@This()) ?[]const u8 {
            if (self.i == self.items.len) return null;
            defer self.i += 1;
            return self.items[self.i];
        }
    };
    var args: Args = .{ .items = &.{ "screenshot", "--surface", "3" } };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();
    try std.testing.expectError(error.UnknownCommand, run(std.testing.io, std.testing.allocator, &args, &out.writer, &err.writer, .process));
    try std.testing.expectEqualStrings("", out.written());
    try std.testing.expect(std.mem.startsWith(u8, err.written(), "maru browser screenshot: needs --out <file> — maru does not print PNG bytes;"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, err.written(), "\n"));
}

test "M5: repl 도 --out 없는 screenshot 을 늘 거절한다(출력이 터미널이 아니어도)" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();
    var current: ?u64 = 3;
    try std.testing.expect(!try replCommand(std.testing.io, std.testing.allocator, &.{ "screenshot", "--surface", "3" }, &current, &out.writer, &err.writer));
    try std.testing.expect(std.mem.startsWith(u8, err.written(), "error: needs --out <file>"));
    try std.testing.expectEqualStrings("", out.written());
}

test "MCP lifecycle output publication guard: canceled result never creates its output file" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest else {
        const io = std.testing.io;
        var root = try OutTestRoot.init(io);
        defer root.deinit(io);
        var target = try prepareOutIn(root.dir, io, "cancelled.json", .{ .cwd = root.canon() });
        defer target.close(io);
        var token: control_client.CallCancellation = .{};
        defer token.deinit();
        control_client.setCallCancellation(&token);
        defer control_client.setCallCancellation(null);
        token.cancel();
        try std.testing.expectError(error.CallCancelled, writeOut(&target, io, "MUST NOT APPEAR"));
        try expectNames(root.dir, io, &.{});
    }
}
