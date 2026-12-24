//! sidecar 를 띄우기 전 준비 — 설치 검사, 실행 사본 만들기, 서명 확인을 **작업 스레드**에서 한다(사용자 결정 2026-12-24).
//!
//! 처음엔 메인 스레드의 tick 안에서 했다. 보통은 다 합쳐 수십 ms 라 티가 나지 않지만, Mac 이 아주 바빠 `codesign` 이 기한(그때 2 초)을 넘기면
//! 앱이 2.2~4.3 초 멈추고, 멀쩡한 설치를 거절해 다시 켤 때까지 Chromium 탭이 모두 비었다(실측 — 검증이 느린 큰 helper 로 재현). 아무도 기다리지
//! 않는 스레드에서는 기한을 길게 두고 다시 시도할 수 있다.
//!
//! - 메인은 `start` 로 맡기고 tick 마다 `take` 로 본다. 필요 없어지면(마지막 탭을 닫음·앱 종료) `abandon` — 도는 `codesign` 은 곧 죽고, 만든 사본은
//!   작업이나 메인 가운데 **나중에 손을 떼는 쪽**이 놓는다(`phase` 를 한 번만 바꿔 정한다 — 확인을 마치지 않은 사본은 지워지고, 마친 것은 남는다).
//! - 다시 시도하는 것은 「확인하지 못했다」(`signature_unverified`)뿐이다. 깨진 서명·권한·버전 같은 진짜 거절은 바로 끝낸다.
//! - 스레드는 이 모듈의 `Job` 만 만진다 — `web_osr` 의 상태는 메인 전용 그대로다.

const std = @import("std");
const builtin = @import("builtin");
const install = @import("web_osr_install.zig");

const gpa = std.heap.smp_allocator;

pub const Request = struct {
    /// 설치 자리(개발 판은 빌드 디렉터리).
    source: []const u8,
    /// 그 설치를 찾은 brew prefix(개발 판은 안 쓴다).
    prefix: []const u8,
    /// 실행 사본의 뿌리(정하지 못했으면 빈 글).
    cache_root: []const u8,
    /// `MARU_WEB_OSR_DIR` — 설치 검사를 건너뛰고, 사본을 못 만들면 그 자리에서 띄운다.
    dev: bool,
};

pub const Result = union(enum) {
    /// 띄워도 된다. 사본이 없으면(개발 판만) 설치 자리에서.
    ready: ?install.RunCopy,
    rejected: install.Problem,
    /// 실행 사본을 만들지 못했다(까닭은 기록에 남겼다).
    no_copy,
};

pub const Limits = struct {
    check: install.Check = .{},
    /// 서명을 확인하지 못했을 때 모두 몇 번 해 보는가.
    attempts: u32 = 3,
    /// 다시 해 보기 전에 쉬는 시간.
    gap_ms: u32 = 1_000,
};

/// 시험용 — 느린·실패하는 확인을 짧은 기한으로 만든다.
pub var test_limits: ?Limits = null;

const Phase = enum(u8) { working, done, abandoned };

fn Text(comptime max: usize) type {
    return struct {
        buf: [max]u8 = undefined,
        len: usize = 0,

        fn set(self: *@This(), text: []const u8) bool {
            if (text.len > max) return false;
            @memcpy(self.buf[0..text.len], text);
            self.len = text.len;
            return true;
        }

        fn slice(self: *const @This()) []const u8 {
            return self.buf[0..self.len];
        }
    };
}

const Path = Text(std.fs.max_path_bytes);

const Job = struct {
    source: Path = .{},
    prefix: Path = .{},
    cache_root: Path = .{},
    dev: bool,
    limits: Limits,
    cancel: std.atomic.Value(bool) = .init(false),
    phase: std.atomic.Value(Phase) = .init(.working),
    /// `phase` 가 `done` 이 되기 전에는 작업 스레드 것이다.
    result: Result = .no_copy,

    /// 결과를 쓰지 않는다 — 쥔 사본을 놓는다.
    fn discard(self: *Job) void {
        switch (self.result) {
            .ready => |*copy| if (copy.*) |*c| c.release(),
            else => {},
        }
        gpa.destroy(self);
    }
};

/// 떠 있는 작업 수(시험이 기다린다).
var running: std.atomic.Value(u32) = .init(0);

pub const Handle = struct {
    job: *Job,

    /// 끝났으면 결과(작업을 놓는다 — 이 handle 은 더 쓰지 않는다). 아직이면 null.
    pub fn take(self: Handle) ?Result {
        if (self.job.phase.load(.acquire) != .done) return null;
        const result = self.job.result;
        gpa.destroy(self.job);
        return result;
    }

    /// 그만둔다(이 handle 은 더 쓰지 않는다). `wait_ms` 까지는 작업이 멈추기를 기다린다 — 앱이 끝날 때 사본을 남기지 않게. 그 안에 멈추지 않으면
    /// 작업이 멈출 때 스스로 치운다(그 전에 앱이 끝나면 다음 실행이 옛 사본을 지운다 — `cloneForRun`).
    pub fn abandon(self: Handle, wait_ms: u32) void {
        const job = self.job;
        job.cancel.store(true, .release);
        var waited: u32 = 0;
        while (waited < wait_ms and job.phase.load(.acquire) == .working) : (waited += 5) install.sleepMs(5);
        if (job.phase.cmpxchgStrong(.working, .abandoned, .acq_rel, .acquire) == null) return;
        job.discard();
    }
};

/// 준비를 맡긴다. 메모리·스레드를 못 얻으면 null.
pub fn start(req: Request) ?Handle {
    const job = gpa.create(Job) catch return null;
    job.* = .{ .dev = req.dev, .limits = (if (builtin.is_test) test_limits else null) orelse .{} };
    if (!job.source.set(req.source) or !job.prefix.set(req.prefix) or !job.cache_root.set(req.cache_root)) {
        gpa.destroy(job);
        return null;
    }
    _ = running.fetchAdd(1, .acq_rel);
    const thread = std.Thread.spawn(.{}, worker, .{job}) catch {
        _ = running.fetchSub(1, .acq_rel);
        gpa.destroy(job);
        return null;
    };
    thread.detach();
    return .{ .job = job };
}

fn worker(job: *Job) void {
    defer _ = running.fetchSub(1, .acq_rel);
    job.result = prepare(job);
    // `done` 이 되는 순간 `job` 은 메인 것이다 — 이 뒤로 만지지 않는다.
    if (job.phase.cmpxchgStrong(.working, .done, .acq_rel, .acquire) != null) job.discard();
}

fn prepare(job: *Job) Result {
    const log = std.log.scoped(.web_osr);
    const source = job.source.slice();
    // W7a2: brew 설치는 그 prefix 의 keg 이고 믿을 만할 때만 — 검사한 keg 를 fd 로 쥐고 그 fd 에서 복제한다. 개발용 `MARU_WEB_OSR_DIR` 은 빌드
    // 디렉터리라 이 검사를 건너뛴다(릴리스 판에서는 그 환경변수 자체를 안 본다).
    const source_fd: c_int = if (job.dev) install.openDevSource(source) orelse return .{ .rejected = .unreadable } else switch (install.openBrewSource(source, job.prefix.slice())) {
        .ok => |fd| fd,
        .bad => |problem| return .{ .rejected = problem },
    };
    defer _ = std.c.close(source_fd);
    // 실행 사본 — 도는 동안 `brew upgrade` 가 설치를 지워도 새 렌더러가 뜨게. brew 설치는 복제가 안 되면 띄우지 않는다(설치에서 바로 띄우면 CEF 가
    // helper 를 경로로 다시 띄워 검사가 무력해진다). 개발 디렉터리는 그 자리에서.
    var copy = if (job.cache_root.len > 0) usable(install.copyForRun(source_fd, job.cache_root.slice())) else null;
    if (copy == null and !job.dev) return .no_copy;
    var check = job.limits.check;
    check.cancel = &job.cancel;
    var attempt: u32 = 1;
    while (install.verifyRunDir(if (copy) |*c| c.dir() else source, !job.dev, check)) |problem| : (attempt += 1) {
        const canceled = job.cancel.load(.acquire);
        // 남겨 둔 사본이 상했다 — 버리고 설치에서 새로 만들어 다시 본다(설치가 깨졌으면 그때 거절된다).
        if (copy) |*c| if (c.kept and problem != .signature_unverified and !canceled) {
            log.warn("the kept maru-chromium copy is no longer good ({s}) — copying it again", .{@tagName(problem)});
            c.discard();
            copy = usable(install.cloneForRun(source_fd, job.cache_root.slice()));
            if (copy == null and !job.dev) return .no_copy;
            continue;
        };
        if (problem != .signature_unverified or canceled or attempt >= job.limits.attempts) {
            if (copy) |*c| c.release();
            return .{ .rejected = problem };
        }
        log.warn("could not check the maru-chromium signature (attempt {d} of {d}) — trying again", .{ attempt, job.limits.attempts });
        var rested: u32 = 0;
        while (rested < job.limits.gap_ms and !job.cancel.load(.acquire)) : (rested += 20) install.sleepMs(20);
    }
    if (copy) |*c| c.keep(); // 확인을 마친 사본만 남긴다 — 다음 시작이 다시 쓴다
    return .{ .ready = copy };
}

fn usable(cloned: install.Cloned) ?install.RunCopy {
    switch (cloned) {
        .ok => |copy| return copy,
        .bad => |problem| {
            std.log.scoped(.web_osr).warn("could not make the maru-chromium run copy: {s}", .{@tagName(problem)});
            return null;
        },
    }
}

// ── 시험 ─────────────────────────────────────────────────────────────────────────────────────────────────────────

/// 시험용 — 버린 작업까지 모두 끝나기를 기다린다.
pub fn testQuiet() !void {
    if (!builtin.is_test) @compileError("test only");
    var waited: u32 = 0;
    while (running.load(.acquire) != 0) : (waited += 5) {
        if (waited > 20_000) return error.StillRunning;
        install.sleepMs(5);
    }
}

fn testTake(handle: Handle) !Result {
    var waited: u32 = 0;
    while (waited < 20_000) : (waited += 2) {
        if (handle.take()) |result| return result;
        install.sleepMs(2);
    }
    return error.TimedOut;
}

fn testCopies(cache: []const u8) !usize {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = std.c.opendir(try std.fmt.bufPrintSentinel(&buf, "{s}", .{cache}, 0)) orelse return 0;
    defer _ = std.c.closedir(dir);
    var n: usize = 0;
    while (std.c.readdir(dir)) |entry| {
        if (std.mem.startsWith(u8, std.mem.span(@as([*:0]const u8, @ptrCast(&entry.name))), "run-")) n += 1;
    }
    return n;
}

test "a checked install comes back with its run copy; a broken one is refused at once and leaves no copy" {
    var fake: install.Fake = .{};
    try fake.make(@import("maru").session.web_sidecar.wire.version);
    defer fake.cleanup();
    var opt_buf: [std.fs.max_path_bytes]u8 = undefined;
    var cache_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cache = try std.fmt.bufPrint(&cache_buf, "{s}/cache", .{fake.root});
    const req: Request = .{ .source = try fake.optLibexec(&opt_buf), .prefix = fake.root, .cache_root = cache, .dev = false };
    var good = try testTake(start(req).?);
    try std.testing.expect(good == .ready and good.ready != null);
    try std.testing.expect(std.mem.startsWith(u8, good.ready.?.dir(), cache));
    const kept = try std.testing.allocator.dupe(u8, good.ready.?.dir());
    defer std.testing.allocator.free(kept);
    good.ready.?.release();
    try std.testing.expectEqual(@as(usize, 0), try testCopies(cache));
    // 확인을 마친 사본은 남아 둘째 시작이 다시 쓴다. 고친 때까지 같게 상했으면(서명이 가른다) 버리고 새로 만들어 띄운다.
    var again = try testTake(start(req).?);
    try std.testing.expectEqualStrings(kept, again.ready.?.dir());
    again.ready.?.release();
    try fake.sh(&.{ "/bin/sh", "-c", "touch -r maru-web-host ../when && printf x | dd of=maru-web-host bs=1 seek=20000 conv=notrunc 2>/dev/null && touch -r ../when maru-web-host && rm ../when" }, kept);
    var healed = try testTake(start(req).?);
    try std.testing.expect(healed == .ready);
    try std.testing.expectEqual(@as(?install.Problem, null), install.verifyRunDir(healed.ready.?.dir(), true, .{}));
    healed.ready.?.release();
    // brew 설치는 사본 없이 띄우지 않는다. 개발 판은 그 자리에서 띄운다.
    var no_cache = req;
    no_cache.cache_root = "";
    try std.testing.expect(try testTake(start(no_cache).?) == .no_copy);
    no_cache.dev = true;
    no_cache.source = fake.libexec;
    const in_place = try testTake(start(no_cache).?);
    try std.testing.expect(in_place == .ready and in_place.ready == null);
    // 깨진 서명은 다시 해 보지 않는다 — 쉬는 시간(1 분)을 기다리지 않고 거절한다.
    test_limits = .{ .gap_ms = 60_000 };
    defer test_limits = null;
    try fake.sh(&.{ "/bin/sh", "-c", "printf x >> maru-web-host" }, fake.libexec);
    try std.testing.expectEqual(install.Problem.bad_signature, (try testTake(start(req).?)).rejected);
    try std.testing.expectEqual(@as(usize, 0), try testCopies(cache));
    try testQuiet();
}

test "a signature that cannot be checked in time is tried again, then given up as unverified — never as broken" {
    var fake: install.Fake = .{};
    try fake.make(@import("maru").session.web_sidecar.wire.version);
    defer fake.cleanup();
    var cache_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cache = try std.fmt.bufPrint(&cache_buf, "{s}/cache", .{fake.root});
    // 확인 도구 흉내 — 부를 때마다 한 줄을 적고, `slow` 가 있는 동안은 끝나지 않는다. 둘째 부름이 `slow` 를 치운다(`once` 가 있을 때만).
    try fake.sh(&.{ "/bin/sh", "-c", "cat > tool <<'X'\n#!/bin/sh\ncd \"$(dirname \"$0\")\"\necho x >> calls\nif [ -f once ] && [ \"$(wc -l < calls)\" -ge 2 ]; then rm -f slow; fi\n[ ! -f slow ] || exec sleep 30\nX\nchmod +x tool; touch slow once" }, fake.root);
    var tool_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tool = try std.fmt.bufPrintSentinel(&tool_buf, "{s}/tool", .{fake.root}, 0);
    test_limits = .{ .check = .{ .tool = tool, .timeout_ms = 1_500 }, .gap_ms = 20 };
    defer test_limits = null;
    const req: Request = .{ .source = fake.libexec, .prefix = "", .cache_root = cache, .dev = true };
    var second = try testTake(start(req).?);
    try std.testing.expect(second == .ready); // 첫 확인은 기한을 넘겼고, 다시 해 보니 됐다
    second.ready.?.release();
    try fake.sh(&.{ "/bin/sh", "-c", "[ \"$(wc -l < calls)\" -eq 3 ]" }, fake.root); // 늦은 host 한 번 + host·helper
    // 끝까지 확인하지 못했다 — 세 번 해 보고 「확인 못 함」, 사본은 남기지 않는다.
    try fake.sh(&.{ "/bin/sh", "-c", "rm -f once calls; touch slow" }, fake.root);
    test_limits.?.check.timeout_ms = 300;
    try std.testing.expectEqual(install.Problem.signature_unverified, (try testTake(start(req).?)).rejected);
    try fake.sh(&.{ "/bin/sh", "-c", "[ \"$(wc -l < calls)\" -le 3 ]" }, fake.root); // 바쁜 기계에서는 적기 전에 죽을 수 있다 — 넘지만 않으면 된다
    try std.testing.expectEqual(@as(usize, 0), try testCopies(cache));
    try testQuiet();
}

test "giving up while the check runs kills it and removes the copy, whether or not the caller waits" {
    var fake: install.Fake = .{};
    try fake.make(@import("maru").session.web_sidecar.wire.version);
    defer fake.cleanup();
    var cache_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cache = try std.fmt.bufPrint(&cache_buf, "{s}/cache", .{fake.root});
    try fake.sh(&.{ "/bin/sh", "-c", "printf '#!/bin/sh\\ntouch \"$(dirname \"$0\")/began\"\\nexec sleep 30\\n' > tool; chmod +x tool" }, fake.root);
    var tool_buf: [std.fs.max_path_bytes]u8 = undefined;
    test_limits = .{ .check = .{ .tool = try std.fmt.bufPrintSentinel(&tool_buf, "{s}/tool", .{fake.root}, 0) } };
    defer test_limits = null;
    const req: Request = .{ .source = fake.libexec, .prefix = "", .cache_root = cache, .dev = true };
    for ([_]u32{ 0, 10_000 }) |wait_ms| {
        const handle = start(req).?;
        var waited: u32 = 0;
        while (!fake.exists("began")) : (waited += 5) { // 확인이 도는 중까지 간다
            if (waited > 20_000) return error.TimedOut;
            install.sleepMs(5);
        }
        try std.testing.expect(try testCopies(cache) > 0 and handle.take() == null);
        handle.abandon(wait_ms);
        if (wait_ms > 0) try std.testing.expectEqual(@as(usize, 0), try testCopies(cache)); // 기다렸으면 돌아왔을 때 이미 없다
        try testQuiet(); // 30 초짜리 확인을 끝까지 기다리지 않는다
        try std.testing.expectEqual(@as(usize, 0), try testCopies(cache));
        try fake.sh(&.{ "/bin/rm", "-f", "began" }, fake.root);
    }
    // 이미 끝난 뒤에 버리면 확인을 마친 사본은 놓기만 한다 — 다음 시작이 쓴다.
    test_limits = null;
    const handle = start(req).?;
    var waited: u32 = 0;
    while (handle.job.phase.load(.acquire) == .working) : (waited += 5) {
        if (waited > 20_000) return error.TimedOut;
        install.sleepMs(5);
    }
    handle.abandon(0);
    try std.testing.expectEqual(@as(usize, 0), try testCopies(cache));
    var next = try testTake(start(req).?);
    try std.testing.expect(next.ready.?.kept);
    next.ready.?.discard(); // 아무도 쥐고 있지 않다 — 버릴 수 있다
    try fake.sh(&.{ "/bin/sh", "-c", "[ -z \"$(ls -A cache)\" ]" }, fake.root);
    try testQuiet();
}
