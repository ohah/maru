//! W7a2 — `maru-chromium` 설치를 띄우기 전에 검증하고, **실행 사본**에서 띄운다(docs/plans/web-osr-backend.md 결정 표
//! 「sidecar 실행 전 검증」·「실행 사본」).
//!
//! - **어디를 믿나**: formula 설치는 ad-hoc 서명이라 서명이 만든 이를 증명하지 못한다. 그래서 막는 것은 **경로와 소유권**이다
//!   — 실제 경로가 `<prefix>/Cellar/maru-chromium/<버전>/libexec` 이고, keg(`<버전>`) 안의 모든 항목이 이 사용자나 root 소유에
//!   그룹·남이 쓸 수 없으며 일반 파일·디렉터리뿐이다(링크·FIFO 없음). 그 위 `Cellar`·rack 은 Homebrew 모델대로 admin 그룹이
//!   쓸 수 있다(실측) — 그래서 검사와 복제를 **같은 fd** 로 한다: prefix 부터 한 단계씩 열어 쥔 keg 를 검사하고 그 fd 에서
//!   복제한다(검사 뒤 admin 그룹의 다른 계정이 rack 을 바꿔치기해도 복제는 검사한 것에서 — W7a2 적대 검증 1 차).
//!   서명은 host·helper 만 `codesign --verify --strict` 로 본다(깨짐을 거른다) — CEF 프레임워크는 배포본 그대로면 strict 검증에
//!   실패했다(실측 — 사용자 결정 2026-09-29: 프레임워크는 경로·소유권으로만). W7b 부터 brew 설치물은 재서명돼 strict 를
//!   통과하지만(0.11 초) 이 결정은 그대로다.
//! - **릴리스 판**: hardened runtime 으로 도는 maru(서명된 dmg)는 `MARU_WEB_OSR_DIR`·`HOMEBREW_PREFIX`·`HOME` 을 무시한다 —
//!   환경변수로 고른 실행 파일을 띄우면 hardened runtime 의 `DYLD_*` 차단을 우회한다(W7 착수 전 공격). 판정은 빌드 플래그가
//!   아니라 실행 중인 이 프로세스의 서명 상태(`csops` 의 `CS_RUNTIME`)로 한다 — 빠뜨릴 수 없게. 같은 사용자 권한의 공격자에게는
//!   경계가 아니라 심층 방어다(keg 와 사본은 그 사용자가 쓸 수 있다).
//! - **실행 사본**: 검증한 설치를 `~/Library/Caches/maru/web-osr-run` 아래로 APFS 복제(`fclonefileat` — 333MB·461 항목에 첫 회 약 9ms·이후
//!   2~7ms, 원본 keg 가 남아 있는 동안 추가 용량 0 — 실측)해 거기서 띄운다. 도는 동안 `brew upgrade` 가 옛 keg 를 지워도 새 렌더러가 뜬다(W7
//!   착수 전 실측: 설치가 지워지면 새 사이트·새 탭이 영영 로딩). 사본마다 옆의 `.lock` 을 공유 잠금으로 **그 sidecar 가 끝날 때까지** 쥔다.
//! - **사본을 남긴다**(2026-12-24): macOS 는 새 파일을 처음 읽어 들일 때 한 번 검사한다 — CEF 프레임워크는 3.5~6 초, 둘째부터 0.02 초(실측). 처음엔
//!   띄울 때마다 새 사본을 만들어 첫 페이지가 매번 약 4 초 늦었다. 이제 확인을 마친 사본에 `keep-<설치의 지문>` 이름을 주고(`RunCopy.keep`) 다음
//!   시작이 다시 쓴다(`copyForRun`). 설치가 바뀌면 지문이 달라 새로 만들고, 사본이 설치와 달라졌으면(캐시를 비우는 앱·macOS 가 일부를 지움)
//!   버리고 새로 만든다. 확인을 마치지 못한 사본은 `run-<pid>-<무작위>` 이름 그대로이고 놓을 때 지운다.
//!   띄울 때 잠기지 않은 다른 사본을 지운다(다른 maru 인스턴스가 쓰는 사본은 잠겨 있어 남는다). WebKit 으로 정한 실행은 모두 지운다.
//!   brew 설치는 복제가 안 되면 띄우지 않는다(설치에서 바로 띄우면 CEF 가 helper 를 경로로 다시 띄워 검사가 무력해진다 — 사용자 확인
//!   2026-09-30). 개발 디렉터리(`MARU_WEB_OSR_DIR`)는 복제가 안 되면 그 자리에서 띄운다.

const std = @import("std");
const builtin = @import("builtin");
const maru = @import("maru");
const ws = maru.session.web_sidecar;

extern "c" fn csops(pid: std.c.pid_t, ops: c_uint, useraddr: ?*anyopaque, usersize: usize) c_int;
extern "c" fn fclonefileat(src_fd: c_int, dst_dir_fd: c_int, dst: [*:0]const u8, flags: u32) c_int;
extern "c" fn renameatx_np(from_fd: c_int, from: [*:0]const u8, to_fd: c_int, to: [*:0]const u8, flags: c_uint) c_int;
extern "c" fn arc4random_buf(buf: [*]u8, len: usize) void;
extern "c" fn nanosleep(rqtp: *const std.c.timespec, rmtp: ?*std.c.timespec) c_int;

const cs_ops_status: c_uint = 0;
const cs_runtime: u32 = 0x0001_0000;
const clone_nofollow: u32 = 0x0001;
/// 그 이름이 이미 있으면 실패한다(`RENAME_EXCL`).
const rename_excl: c_uint = 0x0004;
const lock_sh: c_int = 1;
const lock_ex: c_int = 2;
const lock_nb: c_int = 4;
const s_ifmt: u32 = 0o170000;
const s_ifdir: u32 = 0o040000;
const s_ifreg: u32 = 0o100000;
const s_iflnk: u32 = 0o120000;
/// codesign 한 번의 기한 — 보통 10~20ms. 넘으면 죽이고 「확인 못 함」. 작업 스레드(`web_osr_prepare`)에서 기다려 아무도 멈추지 않으므로 길게 둔다:
/// 메인 스레드에서 기다리던 때의 2 초는 아주 바쁜 Mac 에서 멀쩡한 설치를 거절했다(실측 2026-12-24).
const codesign_timeout_ms: u32 = 30_000;
/// 그만두라는 표시를 이 간격으로 본다(`Check.cancel`).
const cancel_poll_ms: u64 = 50;
/// SIGKILL 뒤 끝나기를 기다리는 기한 — 보통 즉시 끝난다(기한 초과 시험의 `sleep` 은 죽이고 1ms 안에 거둬졌다 — 실측).
const reap_after_kill_ms: u32 = 500;

/// 서명 확인을 어떻게 하는가. 도구와 기한은 시험만 바꾼다.
pub const Check = struct {
    tool: [*:0]const u8 = "/usr/bin/codesign",
    timeout_ms: u32 = codesign_timeout_ms,
    /// 서면 확인을 그만두고 「확인 못 함」으로 돌아간다(탭을 닫음·앱 종료).
    cancel: ?*const std.atomic.Value(bool) = null,

    fn canceled(self: Check) bool {
        const flag = self.cancel orelse return false;
        return flag.load(.acquire);
    }
};

/// 이 프로세스가 hardened runtime 으로 도는가(서명된 dmg 판). 알 수 없으면 도는 것으로 본다(닫혀 실패 — 환경변수를 안 믿는다).
pub fn hardenedRuntime() bool {
    var flags: u32 = 0;
    if (csops(std.c.getpid(), cs_ops_status, &flags, @sizeOf(u32)) != 0) return true;
    return flags & cs_runtime != 0;
}

pub const Problem = enum {
    not_in_keg,
    not_owned,
    writable_by_others,
    symlink,
    not_regular,
    too_large,
    bad_signature,
    no_manifest,
    bad_manifest,
    version_mismatch,
    unreadable,
    clone_failed,
    /// 서명을 확인하지 못했다(codesign 을 못 띄움·기한 초과·신호로 죽음) — 깨졌다는 뜻이 아니다.
    signature_unverified,
};

/// `real` 이 `<prefix_real>/Cellar/maru-chromium/<버전>/libexec` 이면 그 `<버전>`(순수 — 시험한다).
pub fn kegVersion(real: []const u8, prefix_real: []const u8) ?[]const u8 {
    const head = "/Cellar/maru-chromium/";
    if (!std.mem.startsWith(u8, real, prefix_real)) return null;
    const rest = real[prefix_real.len..];
    if (!std.mem.startsWith(u8, rest, head)) return null;
    const tail = rest[head.len..];
    const slash = std.mem.indexOfScalar(u8, tail, '/') orelse return null;
    const version = tail[0..slash];
    if (version.len == 0 or std.mem.eql(u8, version, ".") or std.mem.eql(u8, version, "..")) return null;
    if (!std.mem.eql(u8, tail[slash..], "/libexec")) return null;
    return version;
}

/// 한 항목의 소유·권한·종류(순수 — 시험한다). 이 사용자나 root 소유, 그룹·남이 쓸 수 없음, 일반 파일이나 디렉터리.
pub fn entryProblem(mode: u32, uid: u32, my_uid: u32) ?Problem {
    if (mode & s_ifmt == s_iflnk) return .symlink;
    if (uid != my_uid and uid != 0) return .not_owned;
    if (mode & 0o022 != 0) return .writable_by_others;
    if (mode & s_ifmt != s_ifreg and mode & s_ifmt != s_ifdir) return .not_regular;
    return null;
}

fn myUid() u32 {
    return @intCast(std.c.getuid());
}

fn statNoFollow(path: [*:0]const u8) ?std.c.Stat {
    var st: std.c.Stat = undefined;
    if (std.c.fstatat(std.c.AT.FDCWD, path, &st, std.c.AT.SYMLINK_NOFOLLOW) != 0) return null;
    return st;
}

fn fdStat(fd: c_int) ?std.c.Stat {
    var st: std.c.Stat = undefined;
    if (std.c.fstat(fd, &st) != 0) return null;
    return st;
}

/// `parent` 아래 `name` 디렉터리를 링크를 따라가지 않고 연다.
fn openDirAt(parent: c_int, name: [*:0]const u8) c_int {
    return std.c.openat(parent, name, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true });
}

fn closeFd(fd: c_int) void {
    _ = std.c.close(fd);
}

/// 연 디렉터리의 항목을 차례로 준다(`.`·`..` 는 건너뛴다). 그 디렉터리를 새로 열어 읽으므로(`dup` 은 읽은 자리를 나눠
/// 두 번째 순회가 빈 목록이 된다 — W7a2 적대 검증 2 차) 호출자의 fd 와 무관하다. 읽다 오류가 나면 `failed` 가 선다 —
/// 검사하는 쪽은 빈 목록을 통과로 보지 않는다.
const Entries = struct {
    dir: *std.c.DIR,
    failed: bool = false,

    fn open(fd: c_int) ?Entries {
        const own = openDirAt(fd, ".");
        if (own < 0) return null;
        const dir = std.c.fdopendir(own) orelse {
            closeFd(own);
            return null;
        };
        return .{ .dir = dir };
    }

    fn next(self: *Entries) ?[*:0]const u8 {
        while (true) {
            std.c._errno().* = 0;
            const entry = std.c.readdir(self.dir) orelse {
                if (std.c._errno().* != 0) self.failed = true;
                return null;
            };
            const name: [*:0]const u8 = @ptrCast(&entry.name);
            const s = std.mem.span(name);
            if (std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) continue;
            return name;
        }
    }

    fn close(self: *Entries) void {
        _ = std.c.closedir(self.dir);
    }
};

/// 설치물의 항목 수 상한(설치물은 461 항목 — 실측).
const max_entries: u32 = 5000;

/// 디렉터리 하나의 지문 — 남겨 둔 사본을 다시 써도 되는지 가른다. 내용은 읽지 않는다(띄울 때마다 330 MB 를 읽지 않게): 서명은 host·helper 만
/// 따로 확인하고, 같은 사용자가 고친 때까지 맞춰 바꾼 것은 가르지 못한다(그 사용자에게는 keg 도 사본도 경계가 아니다 — 위).
const Fingerprint = struct {
    /// 이름·종류·권한·크기·고친 때 — 복제가 그대로 옮기는 것. 사본이 설치와 같은지 본다.
    content: u128 = 0,
    /// 위에 inode 까지 — 같은 판을 다시 설치하면(bottle 은 고친 때가 늘 같을 수 있다) 달라진다. 사본의 이름이 된다.
    identity: u128 = 0,

    fn of(dir_fd: c_int) ?Fingerprint {
        var self: Fingerprint = .{};
        var budget = max_entries;
        return if (self.add(dir_fd, &@as([16]u8, @splat(0)), 0, &budget)) self else null;
    }

    /// 항목마다의 해시를 더한다 — 읽는 차례는 디렉터리마다 다르다.
    fn add(self: *Fingerprint, dir_fd: c_int, parent: *const [16]u8, depth: u32, budget: *u32) bool {
        if (depth > 16) return false;
        var entries = Entries.open(dir_fd) orelse return false;
        defer entries.close();
        while (entries.next()) |name| {
            if (budget.* == 0) return false;
            budget.* -= 1;
            var st: std.c.Stat = undefined;
            if (std.c.fstatat(dir_fd, name, &st, std.c.AT.SYMLINK_NOFOLLOW) != 0) return false;
            var hash = std.crypto.hash.Blake3.init(.{});
            hash.update(parent);
            hash.update(std.mem.span(name));
            var path: [16]u8 = undefined;
            hash.final(&path);
            hash.update(&.{0});
            hash.update(std.mem.asBytes(&@as(u32, st.mode)));
            if (st.mode & s_ifmt == s_ifreg) {
                const changed = st.mtime();
                hash.update(std.mem.asBytes(&[_]i64{ st.size, changed.sec, changed.nsec }));
            }
            var out: [16]u8 = undefined;
            hash.final(&out);
            self.content +%= std.mem.readInt(u128, &out, .little);
            hash.update(std.mem.asBytes(&@as(u64, st.ino)));
            hash.final(&out);
            self.identity +%= std.mem.readInt(u128, &out, .little);
            if (st.mode & s_ifmt != s_ifdir) continue;
            const child = openDirAt(dir_fd, name);
            if (child < 0) return false;
            defer closeFd(child);
            if (!self.add(child, &path, depth + 1, budget)) return false;
        }
        return !entries.failed;
    }
};

/// 연 디렉터리 아래 전체의 소유·권한·종류. 항목 수·깊이에 상한을 둔다(설치물은 461 항목·libexec 아래 깊이 4 — 실측). 하위 디렉터리는
/// 방금 본 그것인지(장치·inode) 확인하고 들어간다.
fn treeProblemAt(dir_fd: c_int, my_uid: u32, depth: u32, budget: *u32) ?Problem {
    if (depth > 16) return .too_large;
    var entries = Entries.open(dir_fd) orelse return .unreadable;
    defer entries.close();
    while (entries.next()) |name| {
        if (budget.* == 0) return .too_large;
        budget.* -= 1;
        var st: std.c.Stat = undefined;
        if (std.c.fstatat(dir_fd, name, &st, std.c.AT.SYMLINK_NOFOLLOW) != 0) return .unreadable;
        if (entryProblem(st.mode, st.uid, my_uid)) |p| return p;
        if (st.mode & s_ifmt != s_ifdir) continue;
        const child = openDirAt(dir_fd, name);
        if (child < 0) return .unreadable;
        defer closeFd(child);
        const opened = fdStat(child) orelse return .unreadable;
        if (opened.dev != st.dev or opened.ino != st.ino) return .unreadable;
        if (treeProblemAt(child, my_uid, depth + 1, budget)) |p| return p;
    }
    return if (entries.failed) .unreadable else null;
}

pub const Opened = union(enum) { ok: c_int, bad: Problem };

/// brew 설치(`findInstall` 이 찾은 `<prefix>/opt/maru-chromium/libexec`)를 검사하고 **검사한 libexec 의 fd** 를 준다(호출자가
/// 닫는다). 실제 경로가 그 prefix 의 keg 여야 하고, prefix 에서 keg 까지 한 단계씩 링크 없이 다시 열어 그 keg·libexec 와 그
/// 안 전체를 본다.
pub fn openBrewSource(dir: []const u8, prefix: []const u8) Opened {
    var dir_z_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_z = std.fmt.bufPrintSentinel(&dir_z_buf, "{s}", .{dir}, 0) catch return .{ .bad = .too_large };
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real = std.mem.span(std.c.realpath(dir_z, &real_buf) orelse return .{ .bad = .unreadable });
    var prefix_z_buf: [std.fs.max_path_bytes]u8 = undefined;
    const prefix_z = std.fmt.bufPrintSentinel(&prefix_z_buf, "{s}", .{prefix}, 0) catch return .{ .bad = .too_large };
    var prefix_real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const prefix_real = std.c.realpath(prefix_z, &prefix_real_buf) orelse return .{ .bad = .unreadable };
    const version = kegVersion(real, std.mem.span(prefix_real)) orelse return .{ .bad = .not_in_keg };
    var version_buf: [256]u8 = undefined;
    const version_z = std.fmt.bufPrintSentinel(&version_buf, "{s}", .{version}, 0) catch return .{ .bad = .too_large };

    const prefix_fd = std.c.open(prefix_real, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true });
    if (prefix_fd < 0) return .{ .bad = .unreadable };
    defer closeFd(prefix_fd);
    const cellar = openDirAt(prefix_fd, "Cellar");
    if (cellar < 0) return .{ .bad = .not_in_keg };
    defer closeFd(cellar);
    const rack = openDirAt(cellar, "maru-chromium");
    if (rack < 0) return .{ .bad = .not_in_keg };
    defer closeFd(rack);
    const keg = openDirAt(rack, version_z);
    if (keg < 0) return .{ .bad = .not_in_keg };
    defer closeFd(keg);
    const my_uid = myUid();
    // keg(`<버전>`)부터 — libexec 의 부모도 이 사용자·root 소유에 남이 쓸 수 없어야 한다(그 안에서 libexec 를 바꿔치지 못하게).
    const keg_st = fdStat(keg) orelse return .{ .bad = .unreadable };
    if (entryProblem(keg_st.mode, keg_st.uid, my_uid)) |p| return .{ .bad = p };
    const libexec = openDirAt(keg, "libexec");
    if (libexec < 0) return .{ .bad = .not_in_keg };
    const libexec_st = fdStat(libexec) orelse {
        closeFd(libexec);
        return .{ .bad = .unreadable };
    };
    if (entryProblem(libexec_st.mode, libexec_st.uid, my_uid)) |p| {
        closeFd(libexec);
        return .{ .bad = p };
    }
    var budget = max_entries;
    if (treeProblemAt(libexec, my_uid, 0, &budget)) |p| {
        closeFd(libexec);
        return .{ .bad = p };
    }
    return .{ .ok = libexec };
}

/// 개발 디렉터리(`MARU_WEB_OSR_DIR`)를 연다 — 검사하지 않는다(빌드 디렉터리다).
pub fn openDevSource(dir: []const u8) ?c_int {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{dir}, 0) catch return null;
    const fd = std.c.open(z, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true });
    return if (fd < 0) null else fd;
}

/// 띄울 디렉터리(실행 사본이나 개발 디렉터리)의 내용 — host·helper 가 일반 파일이고 서명이 온전한가, manifest 의 제어 채널
/// 버전이 이 maru 와 같은가(`require_manifest` 가 아니면 — 개발용 `MARU_WEB_OSR_DIR` — manifest 가 없어도 된다).
pub fn verifyRunDir(dir: []const u8, require_manifest: bool, check: Check) ?Problem {
    for ([_][]const u8{ "maru-web-host", "maru-web-helper" }) |name| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ dir, name }, 0) catch return .too_large;
        const st = statNoFollow(path) orelse return .unreadable;
        if (st.mode & s_ifmt != s_ifreg) return .not_regular;
        if (signatureProblem(signature(path, check))) |p| return p;
    }
    return manifestProblem(dir, require_manifest);
}

/// 그 설치가 이 maru 와 말이 통하는가(manifest 만 읽는다 — 서명·소유는 띄울 때 본다). 「자동」이 엔진을 정할 때 쓴다: 맞지 않는 설치로 정하면 웹 탭이 비었다.
pub fn fitsThisMaru(dir: []const u8) bool {
    return manifestProblem(dir, true) == null;
}

fn manifestProblem(dir: []const u8, require_manifest: bool) ?Problem {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/maru-chromium.json", .{dir}, 0) catch return .too_large;
    // FIFO 면 열기에서 멈추지 않게 NONBLOCK 으로 열고 일반 파일인지 본다(W7a2 적대 검증 1 차).
    const fd = std.c.open(path, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true });
    if (fd < 0) return if (require_manifest) .no_manifest else null;
    defer closeFd(fd);
    const st = fdStat(fd) orelse return .bad_manifest;
    if (st.mode & s_ifmt != s_ifreg) return .bad_manifest;
    var bytes: [4096]u8 = undefined;
    const n = std.c.read(fd, &bytes, bytes.len);
    if (n <= 0 or n == bytes.len) return .bad_manifest;
    return switch (manifestWireVersion(bytes[0..@intCast(n)])) {
        .ok => |v| if (v == ws.wire.version) null else .version_mismatch,
        .bad => .bad_manifest,
    };
}

/// manifest 의 `wire_version`(순수 — 시험한다).
pub fn manifestWireVersion(json: []const u8) union(enum) { ok: u16, bad } {
    var arena_buf: [16 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&arena_buf);
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, fba.allocator(), json, .{}) catch return .bad;
    if (parsed != .object) return .bad;
    const v = parsed.object.get("wire_version") orelse return .bad;
    if (v != .integer or v.integer < 0 or v.integer > std.math.maxInt(u16)) return .bad;
    return .{ .ok = @intCast(v.integer) };
}

const Signature = enum { valid, invalid, unknown };

/// `codesign --verify --strict <path>` — 서명이 내용과 맞는가(ad-hoc 이라 만든 이는 증명하지 않는다 — 깨짐·바꿔치기 뒤 재서명
/// 안 한 것을 거른다). maru 의 fd 를 물려주지 않고(stdio 는 /dev/null) 기한을 둔다. 띄우지 못하거나 기한을 넘기면 「모름」.
fn signature(path: [*:0]const u8, check: Check) Signature {
    if (check.canceled()) return .unknown;
    const argv = [_:null]?[*:0]const u8{ check.tool, "--verify", "--strict", path };
    const envp = [_:null]?[*:0]const u8{};
    const pid = maru.pty.macos_spawn.spawn(check.tool, &argv, &envp, .dev_null) catch return .unknown;
    const status = waitWithin(pid, check) orelse return .unknown;
    return signatureFromStatus(status);
}

/// 서명 판정 → 띄우기 전 거절 이유(순수 — 시험한다). 확인 못 함은 깨짐이 아니다.
fn signatureProblem(sig: Signature) ?Problem {
    return switch (sig) {
        .valid => null,
        .invalid => .bad_signature,
        .unknown => .signature_unverified,
    };
}

/// codesign 의 종료 상태 → 판정(순수 — 시험한다). 0 이면 온전, 1 이면 깨짐(서명 없음·변조·못 읽음이 모두 1 이라 더
/// 가를 수 없다 — 실측), 그 밖의 종료 코드(2 = 인자 오류 등)나 신호로 죽은 것(메모리 압박 등)은 「확인 못 함」 — 서명이
/// 멀쩡한데 「깨짐」으로 적지 않게(W7a2 후속 적대 검증).
fn signatureFromStatus(status: c_int) Signature {
    const s: u32 = @bitCast(status);
    if (s & 0x7f != 0) return .unknown; // 신호로 끝남
    return switch ((s >> 8) & 0xff) {
        0 => .valid,
        1 => .invalid,
        else => .unknown,
    };
}

/// 자식 `pid` 가 끝나기를 기한까지 기다려 거두고 종료 상태를 준다. 기한을 넘기거나 그만두라고 하면 죽이고(0.5 초 안에 끝나면
/// 거두고, 아니면 그대로 두고) null. 이미 남이
/// 거둔 pid(우리 자식이 아님)면 죽이지 않고 null — 종료 상태를 모르면 「확인 못 함」이다(0 을 돌려주면 서명 검사가 통과한다 —
/// W7a2 후속 적대 검증). 끝나는 즉시 깨어나게 kqueue 의 `EVFILT_PROC`/`NOTE_EXIT` 로 기다린다(폴링은 한 번에 최대 5ms 를
/// 더했다). 기한은 잠자는 동안 흐르지 않는 `CLOCK_UPTIME_RAW` 로 잰다 — kevent 가 시간이 다 됐다고 돌아와도 이 시계로 다시 본다.
fn waitWithin(pid: std.c.pid_t, check: Check) ?c_int {
    const deadline = uptimeMs() + check.timeout_ms;
    const state: ChildState = state: {
        const kq = std.c.kqueue();
        if (kq < 0) break :state pollChild(pid, deadline, check);
        defer closeFd(kq);
        var change: std.c.Kevent = .{ .ident = @intCast(pid), .filter = std.c.EVFILT.PROC, .flags = std.c.EV.ADD | std.c.EV.ONESHOT, .fflags = std.c.NOTE.EXIT, .data = 0, .udata = 0 };
        var registered = false;
        while (true) {
            const now = uptimeMs();
            if (now >= deadline or check.canceled()) break :state peekChild(pid);
            const left = if (check.cancel == null) deadline - now else @min(deadline - now, cancel_poll_ms);
            var ts: std.c.timespec = .{ .sec = @intCast(left / 1000), .nsec = @intCast((left % 1000) * std.time.ns_per_ms) };
            var event: std.c.Kevent = undefined;
            const changes: []const std.c.Kevent = if (registered) &.{} else (&change)[0..1];
            const n = std.c.kevent(kq, changes.ptr, @intCast(changes.len), @ptrCast(&event), 1, &ts);
            if (n < 0) {
                if (std.c._errno().* == @backingInt(std.c.E.INTR)) continue;
                break :state pollChild(pid, deadline, check);
            }
            registered = true;
            if (n == 0) continue; // 기한은 위에서 UPTIME_RAW 로 다시 본다
            if (event.flags & std.c.EV.ERROR != 0) {
                // 등록 전에 이미 끝난 자식(좀비)이면 ESRCH(실측) — 다만 남이 거둔 pid 도 ESRCH 라 엿봐서 가른다.
                if (event.data == @backingInt(std.c.E.SRCH)) break :state peekChild(pid);
                break :state pollChild(pid, deadline, check);
            }
            break :state .exited;
        }
    };
    switch (state) {
        .not_child => return null,
        .running => {
            if (!check.canceled()) std.log.scoped(.web_osr).warn("codesign did not finish within {d} ms — killed", .{check.timeout_ms});
            _ = std.c.kill(pid, .KILL);
            // 죽인 뒤 거두기도 기한 안에서만 — 끊을 수 없는 대기에 갇힌 자식이면 SIGKILL 이 안 먹어 막는 waitpid 가 부른
            // 스레드를 무한히 멈춘다(`src/pty/macos.zig` 가 겪은 22 분). 못 거두면 좀비로 두고 넘어간다.
            switch (pollChild(pid, uptimeMs() + reap_after_kill_ms, .{})) {
                .exited => _ = reap(pid),
                .running => std.log.scoped(.web_osr).warn("codesign did not exit after SIGKILL — left unreaped", .{}),
                .not_child => {},
            }
            return null;
        },
        .exited => return reap(pid),
    }
}

const ChildState = enum { exited, running, not_child };

/// 거두고 종료 상태를 준다 — 거둔 것이 이 pid 가 아니면(ECHILD 등) null.
fn reap(pid: std.c.pid_t) ?c_int {
    var status: c_int = 0;
    while (true) {
        const r = std.c.waitpid(pid, &status, 0);
        if (r == pid) return status;
        if (r == -1 and std.c._errno().* == @backingInt(std.c.E.INTR)) continue;
        return null;
    }
}

/// kqueue 를 못 쓸 때의 대비 — 5ms 마다 엿본다(거두지는 않는다). 기한은 부른 쪽의 것을 그대로 쓴다(새로 시작하지 않는다).
fn pollChild(pid: std.c.pid_t, deadline: u64, check: Check) ChildState {
    while (true) {
        const state = peekChild(pid);
        if (state != .running or uptimeMs() >= deadline or check.canceled()) return state;
        sleepMs(5);
    }
}

/// 거두지 않고 엿본다(`waitid(P_PID, WEXITED|WNOHANG|WNOWAIT)`) — 끝났나, 아직 도나, 우리 자식이 아닌가(ECHILD). `WEXITED` 만 물어도 macOS 는
/// **멈춘**(SIGSTOP) 자식의 pid 를 준다(실측) — 까닭(`code`)이 끝남일 때만 끝난 것이다. 아니면 거두기가 멈춘 자식을 끝없이 기다린다.
fn peekChild(pid: std.c.pid_t) ChildState {
    while (true) {
        var info = std.mem.zeroes(std.c.siginfo_t);
        const rc = waitid(waitid_pid, @intCast(pid), &info, waitid_exited | waitid_nohang | waitid_nowait);
        if (rc == 0) return if (info.pid == pid and info.code >= cld_exited and info.code <= cld_dumped) .exited else .running;
        if (std.c._errno().* == @backingInt(std.c.E.INTR)) continue;
        return .not_child;
    }
}

extern "c" fn waitid(idtype: c_int, id: c_uint, info: *std.c.siginfo_t, options: c_int) c_int;
const waitid_pid: c_int = 1;
const waitid_nohang: c_int = 0x01;
const waitid_exited: c_int = 0x04;
const waitid_nowait: c_int = 0x20;
const cld_exited: c_int = 1;
const cld_dumped: c_int = 3; // 2 는 신호로 죽음

fn uptimeMs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.UPTIME_RAW, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / std.time.ns_per_ms;
}

pub fn sleepMs(ms: u32) void {
    const ts: std.c.timespec = .{ .sec = 0, .nsec = @intCast(@as(u64, ms) * std.time.ns_per_ms) };
    _ = nanosleep(&ts, null);
}

// ── 실행 사본 ──────────────────────────────────────────────────────────────────────────────────────────────────────

/// sidecar 가 쓰는 홈(실행 사본·프로필의 뿌리). 릴리스 판은 `HOME` 대신 계정 정보의 홈이다(환경변수로 자리를 고르지 못하게 —
/// W7a2). 개발 판은 `HOME` — 시험이 임시 홈으로 가른다. 절대 경로가 아니면 null.
pub fn homeDir(buf: []u8, hardened: bool) ?[]const u8 {
    var pw_buf: [4096]u8 = undefined;
    var pw: std.c.passwd = undefined;
    var found: ?*std.c.passwd = null;
    const home: [*:0]const u8 = if (hardened) blk: {
        if (std.c.getpwuid_r(std.c.getuid(), &pw, &pw_buf, pw_buf.len, &found) != 0) return null;
        const entry = found orelse return null;
        break :blk entry.dir orelse return null;
    } else std.c.getenv("HOME") orelse return null;
    const s = std.mem.span(home);
    if (s.len == 0 or s[0] != '/' or s.len > buf.len) return null;
    @memcpy(buf[0..s.len], s);
    return buf[0..s.len];
}

/// 실행 사본을 두는 자리(`~/Library/Caches` — 백업에서 빠지고 지워도 되는 곳).
pub fn runCacheRoot(buf: []u8, hardened: bool) ?[]const u8 {
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = homeDir(&home_buf, hardened) orelse return null;
    return std.fmt.bufPrint(buf, "{s}/Library/Caches/maru/web-osr-run", .{home}) catch null;
}

/// 지금 쓰는 실행 사본 — 그 sidecar 가 끝날 때까지 쥐고(공유 잠금), 거둔 뒤 `release` 로 놓는다.
pub const RunCopy = struct {
    lock_fd: c_int,
    path_buf: [std.fs.max_path_bytes]u8 = undefined,
    path_len: usize = 0,
    /// 경로에서 이름(`run-…`·`keep-…`)이 시작하는 곳.
    name_at: usize = 0,
    /// 확인을 마쳐 남겨 둔 것(`keep`) — 놓아도 지우지 않는다.
    kept: bool = false,
    /// 복제한 설치의 지문(읽지 못했으면 null — 남기지 않는다).
    source: ?Fingerprint = null,

    const NameBuf = [80]u8;

    fn named(cache_root: []const u8, comptime fmt: []const u8, args: anytype) ?RunCopy {
        var self: RunCopy = .{ .lock_fd = -1, .name_at = cache_root.len + 1 };
        const path = std.fmt.bufPrint(&self.path_buf, "{s}/" ++ fmt, .{cache_root} ++ args) catch return null;
        self.path_len = path.len;
        return if (path.len - self.name_at + ".lock".len < @sizeOf(NameBuf)) self else null;
    }

    pub fn dir(self: *const RunCopy) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    fn name(self: *const RunCopy) []const u8 {
        return self.path_buf[self.name_at..self.path_len];
    }

    fn nameZ(self: *const RunCopy, buf: *NameBuf) [:0]const u8 {
        return std.fmt.bufPrintSentinel(buf, "{s}", .{self.name()}, 0) catch unreachable; // `named` 이 길이를 봤다
    }

    fn lockZ(self: *const RunCopy, buf: *NameBuf) [:0]const u8 {
        return std.fmt.bufPrintSentinel(buf, "{s}.lock", .{self.name()}, 0) catch unreachable;
    }

    fn openRoot(self: *const RunCopy) c_int {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = std.fmt.bufPrintSentinel(&buf, "{s}", .{self.path_buf[0 .. self.name_at - 1]}, 0) catch return -1;
        return std.c.open(root, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true });
    }

    /// 잠금을 놓는다. 남겨 둔 것이 아니면 사본도 지운다.
    pub fn release(self: *RunCopy) void {
        if (self.kept) return self.unlock();
        self.remove();
    }

    /// 남겨 둔 것이어도 지운다 — 사본을 믿을 수 없을 때. 다른 sidecar(물러나는 것·다른 maru)가 쥐고 있으면 그대로 둔다.
    pub fn discard(self: *RunCopy) void {
        if (self.kept and std.c.flock(self.lock_fd, lock_ex | lock_nb) != 0) return self.unlock();
        self.remove();
    }

    /// 사본과 잠금 파일을 지우고 잠금을 놓는다.
    fn remove(self: *RunCopy) void {
        const root_fd = self.openRoot();
        if (root_fd >= 0) {
            defer closeFd(root_fd);
            var buf: NameBuf = undefined;
            removeTreeAt(root_fd, self.nameZ(&buf), 0);
            _ = std.c.unlinkat(root_fd, self.lockZ(&buf), 0);
        }
        self.unlock();
    }

    /// 확인을 마친 사본을 남긴다 — 다음 시작이 다시 쓴다. 남기지 못하면(다른 maru 가 먼저 남겼다·복제하는 사이 설치가 바뀌었다) 이번만 쓰고 놓을 때
    /// 지운다. 잠금은 새 이름의 것을 **먼저** 쥔 뒤에 옮긴다 — 어느 순간에도 다른 maru 의 청소가 잠기지 않은 사본으로 보지 않게.
    pub fn keep(self: *RunCopy) void {
        const source = self.source orelse return;
        if (self.kept) return;
        const root_fd = self.openRoot();
        if (root_fd < 0) return;
        defer closeFd(root_fd);
        var from_buf: NameBuf = undefined;
        if (!sameContent(root_fd, self.nameZ(&from_buf), source)) return;
        var to = keptName(self.path_buf[0 .. self.name_at - 1], source) orelse return;
        var buf: NameBuf = undefined;
        const to_lock = to.lockZ(&buf);
        to.lock_fd = std.c.openat(root_fd, to_lock, .{ .ACCMODE = .RDWR, .CREAT = true, .NOFOLLOW = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o600));
        if (to.lock_fd < 0) return;
        if (std.c.flock(to.lock_fd, lock_sh | lock_nb) != 0 or !lockStillNamed(root_fd, to_lock, to.lock_fd)) return to.unlock();
        if (renameatx_np(root_fd, self.nameZ(&from_buf), root_fd, to.nameZ(&buf), rename_excl) != 0) return to.unlock();
        _ = std.c.unlinkat(root_fd, self.lockZ(&buf), 0);
        self.unlock();
        self.* = to;
    }

    fn unlock(self: *RunCopy) void {
        if (self.lock_fd >= 0) closeFd(self.lock_fd);
        self.lock_fd = -1;
    }
};

pub const Cloned = union(enum) { ok: RunCopy, bad: Problem };

fn keptName(cache_root: []const u8, source: Fingerprint) ?RunCopy {
    var copy = RunCopy.named(cache_root, "keep-{x:0>32}", .{source.identity}) orelse return null;
    copy.kept = true;
    copy.source = source;
    return copy;
}

/// 뿌리 아래 그 사본이 설치와 같은가(빠지거나 더해지거나 바뀐 항목이 없다).
fn sameContent(root_fd: c_int, name: [*:0]const u8, source: Fingerprint) bool {
    const fd = openDirAt(root_fd, name);
    if (fd < 0) return false;
    defer closeFd(fd);
    const copy = Fingerprint.of(fd) orelse return false;
    return copy.content == source.content;
}

/// 지금 설치로 만들어 남겨 둔 사본을 쥔다. 없거나 다른 maru 가 지우는 중이면 null. 설치와 달라졌거나 남이 손댈 수 있게 됐으면 버리고 null.
fn takeKept(root_fd: c_int, cache_root: []const u8, source: Fingerprint) ?RunCopy {
    var copy = keptName(cache_root, source) orelse return null;
    var buf: RunCopy.NameBuf = undefined;
    const lock = copy.lockZ(&buf);
    copy.lock_fd = std.c.openat(root_fd, lock, .{ .ACCMODE = .RDWR, .NOFOLLOW = true, .CLOEXEC = true });
    if (copy.lock_fd < 0) return null;
    if (std.c.flock(copy.lock_fd, lock_sh | lock_nb) != 0 or !lockStillNamed(root_fd, lock, copy.lock_fd)) {
        copy.unlock();
        return null;
    }
    const good = good: {
        const fd = openDirAt(root_fd, copy.nameZ(&buf));
        if (fd < 0) break :good false;
        defer closeFd(fd);
        const st = fdStat(fd) orelse break :good false;
        var budget = max_entries;
        if (entryProblem(st.mode, st.uid, myUid()) != null or treeProblemAt(fd, myUid(), 0, &budget) != null) break :good false;
        const now = Fingerprint.of(fd) orelse break :good false;
        break :good now.content == source.content;
    };
    if (good) return copy;
    copy.discard();
    return null;
}

/// 연 설치(`source`)의 실행 사본을 쥔다 — 지금 설치로 만들어 남겨 둔 것이 있으면 그것, 없으면 새로 복제한 것.
pub fn copyForRun(source: c_int, cache_root: []const u8) Cloned {
    if (Fingerprint.of(source)) |fp| if (openCacheRoot(cache_root)) |root_fd| {
        defer closeFd(root_fd);
        if (takeKept(root_fd, cache_root, fp)) |copy| {
            sweepAt(root_fd, copy.name());
            return .{ .ok = copy };
        }
    } else |_| {}; // 뿌리가 나쁘면 아래가 그 까닭을 준다
    return cloneForRun(source, cache_root);
}

/// 연 설치(`source`)를 `<cache_root>/run-<pid>-<무작위>` 로 복제하고 그 잠금을 쥔다. 먼저 잠기지 않은 다른 사본을 지운다.
/// 캐시 뿌리는 이 사용자 소유에 남이 못 들어오는(0700) 디렉터리여야 한다.
pub fn cloneForRun(source: c_int, cache_root: []const u8) Cloned {
    const root_fd = openCacheRoot(cache_root) catch |e| return .{ .bad = switch (e) {
        error.unreadable => .unreadable,
        error.not_owned => .not_owned,
        error.writable_by_others => .writable_by_others,
        error.too_large => .too_large,
    } };
    defer closeFd(root_fd);
    sweepAt(root_fd, null);
    const fingerprint = Fingerprint.of(source);
    var attempt: u32 = 0;
    while (attempt < 3) : (attempt += 1) {
        var rand: [8]u8 = undefined;
        arc4random_buf(&rand, rand.len);
        const name_hex = std.fmt.bytesToHex(rand, .lower);
        var copy = RunCopy.named(cache_root, "run-{d}-{s}", .{ std.c.getpid(), &name_hex }) orelse return .{ .bad = .too_large };
        copy.source = fingerprint;
        var name_buf: RunCopy.NameBuf = undefined;
        const name = copy.nameZ(&name_buf);
        var lock_buf: RunCopy.NameBuf = undefined;
        const lock = copy.lockZ(&lock_buf);
        // 잠금을 **먼저** 만들고 쥔다 — 다른 maru 의 청소가 복제 중인 사본을 지우지 않게.
        copy.lock_fd = std.c.openat(root_fd, lock, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true, .SHLOCK = true }, @as(std.c.mode_t, 0o600));
        if (copy.lock_fd < 0) return .{ .bad = .clone_failed };
        if (builtin.is_test) if (test_after_lock_create) |hook| hook(root_fd, lock);
        // `O_SHLOCK` 은 만들기와 원자적이지 않다(실측 — 만든 직후를 노린 배타 잠금이 11~16 % 잡혔다): 그 틈에 다른 maru 의
        // 청소가 이 잠금 파일을 「사본 없는 잠금」으로 지웠으면 이름이 가리키는 것이 이 fd 가 아니다 — 새 이름으로 다시.
        if (!lockStillNamed(root_fd, lock, copy.lock_fd)) {
            copy.unlock();
            continue;
        }
        if (fclonefileat(source, root_fd, name, clone_nofollow) != 0) {
            std.log.scoped(.web_osr).warn("run copy: fclonefileat failed (errno {d})", .{std.c._errno().*});
            _ = std.c.unlinkat(root_fd, lock, 0);
            copy.unlock();
            return .{ .bad = .clone_failed };
        }
        return .{ .ok = copy };
    }
    return .{ .bad = .clone_failed };
}

/// 시험용 — 잠금을 만든 직후 끼어든다(다른 maru 의 청소가 그 틈에 지우는 경우를 만든다).
var test_after_lock_create: ?*const fn (root_fd: c_int, lock: [*:0]const u8) void = null;

/// 잠금 fd 가 아직 그 이름에 걸린 파일인가(지워지지도, 다른 파일로 바뀌지도 않았다).
fn lockStillNamed(root_fd: c_int, lock: [*:0]const u8, fd: c_int) bool {
    const held = fdStat(fd) orelse return false;
    if (held.nlink == 0) return false;
    var named: std.c.Stat = undefined;
    if (std.c.fstatat(root_fd, lock, &named, std.c.AT.SYMLINK_NOFOLLOW) != 0) return false;
    return named.dev == held.dev and named.ino == held.ino;
}

/// 캐시 뿌리를 만들고 연다 — 이 사용자 소유의 0700 디렉터리여야 한다(링크 아님).
fn openCacheRoot(cache_root: []const u8) error{ unreadable, not_owned, writable_by_others, too_large }!c_int {
    if (!mkdirs(cache_root)) return error.unreadable;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{cache_root}, 0) catch return error.too_large;
    const fd = std.c.open(z, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true });
    if (fd < 0) return error.unreadable;
    errdefer closeFd(fd);
    const st = fdStat(fd) orelse return error.unreadable;
    if (st.uid != myUid()) return error.not_owned;
    if (st.mode & 0o077 != 0) return error.writable_by_others;
    return fd;
}

/// WebKit 으로 정했을 때 — 이 실행은 사본을 쓰지 않는다: 잠기지 않은 것을 남겨 둔 것까지 모두 지운다. 캐시 뿌리가 없으면 무동작.
pub fn sweepRunCopies(cache_root: []const u8) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{cache_root}, 0) catch return;
    const st = statNoFollow(z) orelse return;
    if (st.mode & s_ifmt != s_ifdir) return;
    const fd = openCacheRoot(cache_root) catch return;
    defer closeFd(fd);
    sweepAt(fd, null);
}

/// 잠기지 않은 사본과 그 잠금 파일을 지운다(`spare` — 지금 쓸 사본의 이름 — 는 남긴다). 잠금 파일이 없는 `run-*` 디렉터리(잠금보다 먼저 죽은 것)와 사본 없이 남은
/// 잠금 파일(복제 전에 죽은 것)도 지운다.
fn sweepAt(root_fd: c_int, spare: ?[]const u8) void {
    var entries = Entries.open(root_fd) orelse return;
    defer entries.close();
    while (entries.next()) |name_z| {
        const name = std.mem.span(name_z);
        if (!std.mem.startsWith(u8, name, "run-") and !std.mem.startsWith(u8, name, "keep-")) continue;
        if (spare) |keep| if (std.mem.startsWith(u8, name, keep)) continue; // 그 사본과 그 잠금 파일
        if (std.mem.endsWith(u8, name, ".lock")) {
            var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
            const dir_name = std.fmt.bufPrintSentinel(&dir_buf, "{s}", .{name[0 .. name.len - ".lock".len]}, 0) catch continue;
            var st: std.c.Stat = undefined;
            if (std.c.fstatat(root_fd, dir_name, &st, std.c.AT.SYMLINK_NOFOLLOW) == 0) continue; // 사본 쪽에서 다룬다
            const fd = std.c.openat(root_fd, name_z, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true });
            if (fd < 0) continue;
            defer closeFd(fd);
            if (std.c.flock(fd, lock_ex | lock_nb) == 0) _ = std.c.unlinkat(root_fd, name_z, 0);
            continue;
        }
        var lock_buf: [std.fs.max_path_bytes]u8 = undefined;
        const lock = std.fmt.bufPrintSentinel(&lock_buf, "{s}.lock", .{name}, 0) catch continue;
        const fd = std.c.openat(root_fd, lock, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true });
        if (fd >= 0) {
            defer closeFd(fd);
            // 누가 쓰고 있으면(공유 잠금) 배타 잠금이 안 잡힌다 — 남긴다.
            if (std.c.flock(fd, lock_ex | lock_nb) != 0) continue;
            removeTreeAt(root_fd, name_z, 0);
            _ = std.c.unlinkat(root_fd, lock, 0);
        } else if (std.c._errno().* == @backingInt(std.c.E.NOENT)) {
            removeTreeAt(root_fd, name_z, 0); // 잠금이 정말 없을 때만(fd 가 바닥나 못 연 것이면 남의 사본일 수 있다)
        }
    }
}

/// `parent` 아래 `name` 을 통째로 지운다 — 링크는 따라가지 않는다(fd 기준이라 도중에 링크로 바꿔도 밖을 지우지 않는다).
fn removeTreeAt(parent: c_int, name: [*:0]const u8, depth: u32) void {
    if (depth > 32) return;
    const fd = openDirAt(parent, name);
    if (fd < 0) {
        _ = std.c.unlinkat(parent, name, 0); // 파일·링크
        return;
    }
    {
        defer closeFd(fd);
        // 주인이 쓸 수 없는 디렉터리(0555)는 비우지 못한다 — 먼저 열어 준다(복제는 모드를 그대로 가져온다).
        if (fdStat(fd)) |st| if (st.mode & 0o700 != 0o700) {
            _ = std.c.fchmod(fd, @intCast((st.mode & 0o7777) | 0o700));
        };
        var entries = Entries.open(fd) orelse return;
        defer entries.close();
        while (entries.next()) |child| removeTreeAt(fd, child, depth + 1);
    }
    _ = std.c.unlinkat(parent, name, std.c.AT.REMOVEDIR);
}

/// 경로로 지운다(시험·청소용 — 부모를 열고 fd 기준으로).
fn removeTreePath(path: []const u8) void {
    const parent = std.fs.path.dirname(path) orelse return;
    var parent_buf: [std.fs.max_path_bytes]u8 = undefined;
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    const parent_z = std.fmt.bufPrintSentinel(&parent_buf, "{s}", .{parent}, 0) catch return;
    const name_z = std.fmt.bufPrintSentinel(&name_buf, "{s}", .{std.fs.path.basename(path)}, 0) catch return;
    const fd = std.c.open(parent_z, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true });
    if (fd < 0) return;
    defer closeFd(fd);
    removeTreeAt(fd, name_z, 0);
}

fn mkdirs(path: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len >= buf.len) return false;
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i != path.len and path[i] != '/') continue;
        @memcpy(buf[0..i], path[0..i]);
        buf[i] = 0;
        const z: [*:0]const u8 = @ptrCast(&buf);
        if (std.c.mkdir(z, 0o700) != 0 and std.c._errno().* != @backingInt(std.c.E.EXIST)) return false;
    }
    return true;
}

// ── 시험 ─────────────────────────────────────────────────────────────────────────────────────────────────────────

test "only <prefix>/Cellar/maru-chromium/<version>/libexec is an install" {
    try std.testing.expectEqualStrings("1.2", kegVersion("/opt/homebrew/Cellar/maru-chromium/1.2/libexec", "/opt/homebrew").?);
    try std.testing.expect(kegVersion("/opt/homebrew/Cellar/maru-chromium/1.2/libexec/x", "/opt/homebrew") == null);
    try std.testing.expect(kegVersion("/opt/homebrew/Cellar/maru-chromium/libexec", "/opt/homebrew") == null);
    try std.testing.expect(kegVersion("/opt/homebrew/Cellar/maru-chromium/../libexec", "/opt/homebrew") == null);
    try std.testing.expect(kegVersion("/opt/homebrew/Cellar/other/1.2/libexec", "/opt/homebrew") == null);
    try std.testing.expect(kegVersion("/tmp/x/Cellar/maru-chromium/1.2/libexec", "/opt/homebrew") == null); // 다른 prefix
    try std.testing.expect(kegVersion("/opt/homebrew2/Cellar/maru-chromium/1.2/libexec", "/opt/homebrew") == null);
    try std.testing.expect(kegVersion("/Users/me/dev/maru/zig-out/maru-chromium", "/opt/homebrew") == null);
}

test "entries must be ours or root's, not group/other writable, plain files or directories, never links" {
    try std.testing.expectEqual(@as(?Problem, null), entryProblem(0o100755, 501, 501));
    try std.testing.expectEqual(@as(?Problem, null), entryProblem(0o040755, 0, 501)); // root 소유
    try std.testing.expectEqual(@as(?Problem, .not_owned), entryProblem(0o100755, 502, 501));
    try std.testing.expectEqual(@as(?Problem, .writable_by_others), entryProblem(0o100775, 501, 501));
    try std.testing.expectEqual(@as(?Problem, .writable_by_others), entryProblem(0o040757, 501, 501));
    try std.testing.expectEqual(@as(?Problem, .symlink), entryProblem(0o120755, 501, 501));
    try std.testing.expectEqual(@as(?Problem, .not_regular), entryProblem(0o010644, 501, 501)); // FIFO
    try std.testing.expectEqual(@as(?Problem, .not_regular), entryProblem(0o140755, 501, 501)); // 소켓
}

test "the manifest's control-channel version is read strictly" {
    try std.testing.expectEqual(@as(u16, 2), manifestWireVersion("{\"format\":1,\"wire_version\":2}").ok);
    try std.testing.expect(manifestWireVersion("{\"wire_version\":\"2\"}") == .bad);
    try std.testing.expect(manifestWireVersion("{\"wire_version\":70000}") == .bad);
    try std.testing.expect(manifestWireVersion("[2]") == .bad);
    try std.testing.expect(manifestWireVersion("not json") == .bad);
}

test "waiting for a child: its exit status as soon as it ends, killed and reaped past the deadline, never a guess for a pid we do not own" {
    const argv_false = [_:null]?[*:0]const u8{"/usr/bin/false"};
    const argv_sleep = [_:null]?[*:0]const u8{ "/bin/sleep", "5" };
    const envp = [_:null]?[*:0]const u8{};
    // 곧 끝나는 자식 — 종료 상태를 그대로 준다(`false` 는 1).
    var pid: std.c.pid_t = 0;
    pid = try maru.pty.macos_spawn.spawn("/usr/bin/false", &argv_false, &envp, .dev_null);
    const status = waitWithin(pid, .{ .timeout_ms = 2_000 }) orelse return error.TimedOut;
    try std.testing.expectEqual(@as(u32, 1), (@as(u32, @bitCast(status)) >> 8) & 0xff);
    // 기다리기 전에 이미 끝난 자식(좀비) — kqueue 등록이 ESRCH 여도 끝난 것이고 종료 상태를 준다.
    pid = try maru.pty.macos_spawn.spawn("/usr/bin/false", &argv_false, &envp, .dev_null);
    const peek_deadline = uptimeMs() + 2_000;
    while (peekChild(pid) != .exited and uptimeMs() < peek_deadline) sleepMs(1);
    try std.testing.expectEqual(ChildState.exited, peekChild(pid));
    try std.testing.expectEqual(ChildState.exited, peekChild(pid)); // 엿보기는 거두지 않는다
    const zombie_status = waitWithin(pid, .{ .timeout_ms = 2_000 }) orelse return error.TimedOut;
    try std.testing.expectEqual(@as(u32, 1), (@as(u32, @bitCast(zombie_status)) >> 8) & 0xff);
    // 남이 이미 거둔 pid — 종료 상태를 모르니 null(0 이면 서명 검사가 통과한다).
    pid = try maru.pty.macos_spawn.spawn("/usr/bin/false", &argv_false, &envp, .dev_null);
    var taken: c_int = 0;
    try std.testing.expectEqual(pid, std.c.waitpid(pid, &taken, 0));
    try std.testing.expectEqual(ChildState.not_child, peekChild(pid));
    try std.testing.expect(waitWithin(pid, .{ .timeout_ms = 2_000 }) == null);
    try std.testing.expect(reap(pid) == null); // 거두기도 추측하지 않는다(두 겹 방어의 다른 쪽)
    // 기한을 넘는 자식 — 기한 안에 돌아오고, 죽여 거둔다(좀비를 남기지 않는다).
    pid = try maru.pty.macos_spawn.spawn("/bin/sleep", &argv_sleep, &envp, .dev_null);
    try std.testing.expectEqual(ChildState.running, peekChild(pid));
    const started = uptimeMs();
    try std.testing.expect(waitWithin(pid, .{ .timeout_ms = 150 }) == null);
    const took = uptimeMs() - started;
    try std.testing.expect(took >= 150 and took < 1_500);
    try std.testing.expectEqual(ChildState.not_child, peekChild(pid));
    // kqueue 가 없을 때의 대비 — 도는 자식은 기한에 `running`, 끝나면 `exited`(거두지 않는다).
    pid = try maru.pty.macos_spawn.spawn("/bin/sleep", &argv_sleep, &envp, .dev_null);
    const poll_started = uptimeMs();
    try std.testing.expectEqual(ChildState.running, pollChild(pid, uptimeMs() + 60, .{}));
    try std.testing.expect(uptimeMs() - poll_started >= 60);
    _ = std.c.kill(pid, .KILL);
    try std.testing.expectEqual(ChildState.exited, pollChild(pid, uptimeMs() + 2_000, .{}));
    try std.testing.expect(reap(pid) != null);
}

test "a stopped child is still running, not ended — it is killed at the deadline instead of waited for without end" {
    const argv = [_:null]?[*:0]const u8{ "/bin/sleep", "30" };
    const envp = [_:null]?[*:0]const u8{};
    const pid = try maru.pty.macos_spawn.spawn("/bin/sleep", &argv, &envp, .dev_null);
    _ = std.c.kill(pid, .STOP);
    // 멈춤이 먹을 때까지 — 멈춘 뒤에도 「끝났다」고 하면 안 된다.
    const until = uptimeMs() + 300;
    while (uptimeMs() < until) : (sleepMs(5)) try std.testing.expectEqual(ChildState.running, peekChild(pid));
    const started = uptimeMs();
    try std.testing.expect(waitWithin(pid, .{ .timeout_ms = 100 }) == null);
    try std.testing.expect(uptimeMs() - started < 5_000);
    try std.testing.expectEqual(ChildState.not_child, peekChild(pid));
}

test "a check that is called off ends soon, without waiting for its deadline" {
    const argv = [_:null]?[*:0]const u8{ "/bin/sleep", "30" };
    const envp = [_:null]?[*:0]const u8{};
    var cancel: std.atomic.Value(bool) = .init(false);
    const pid = try maru.pty.macos_spawn.spawn("/bin/sleep", &argv, &envp, .dev_null);
    const thread = try std.Thread.spawn(.{}, struct {
        fn run(flag: *std.atomic.Value(bool)) void {
            sleepMs(100);
            flag.store(true, .release);
        }
    }.run, .{&cancel});
    defer thread.join();
    const started = uptimeMs();
    try std.testing.expect(waitWithin(pid, .{ .cancel = &cancel }) == null);
    try std.testing.expect(uptimeMs() - started < 5_000); // 기한은 30 초
    try std.testing.expectEqual(ChildState.not_child, peekChild(pid));
}

test "a signature that could not be checked is its own rejection, not a broken signature" {
    try std.testing.expectEqual(@as(?Problem, null), signatureProblem(.valid));
    try std.testing.expectEqual(@as(?Problem, .bad_signature), signatureProblem(.invalid));
    try std.testing.expectEqual(@as(?Problem, .signature_unverified), signatureProblem(.unknown));
}

test "a codesign exit status maps to intact, broken, or could not tell — never broken for a crash" {
    try std.testing.expectEqual(Signature.valid, signatureFromStatus(0));
    try std.testing.expectEqual(Signature.invalid, signatureFromStatus(1 << 8));
    try std.testing.expectEqual(Signature.unknown, signatureFromStatus(2 << 8)); // 인자 오류
    try std.testing.expectEqual(Signature.unknown, signatureFromStatus(11)); // SIGSEGV
    try std.testing.expectEqual(Signature.unknown, signatureFromStatus(9)); // SIGKILL
    try std.testing.expectEqual(Signature.unknown, signatureFromStatus(11 | 0x80)); // 코어 덤프
    // 신호로 죽은 실제 종료 상태 — 자식이 **스스로** SIGTERM 으로 죽은 값(SEGV 면 코어 파일이 생길 수 있다).
    //
    // 예전에는 `sleep 5` 를 띄우고 부모가 곧바로 TERM 을 보낸 뒤 2 초를 기다렸다. 무거운 부하(8 중 병렬 + 바쁜 루프 16)에서
    // 120 번 중 2~5 번은 TERM 이 먹지 않고 5.8 초 뒤에야 끝나 `TimedOut` 이었다(CI #4449 도 같은 실패) — 자식이 아직 exec 중일
    // 때 도착한 신호가 늦게 처리된 것으로 본다. 자식이 exec 를 마친 뒤 자기에게 보내면 그 경쟁이 없다. 예산도 실제 자식을
    // 띄우는 판정자의 실측(부하에서 ~3 초)에 맞춰 넉넉히 둔다 — 이 테스트의 주제는 시간이 아니라 종료 상태 분류다.
    const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", "kill -TERM $$" };
    const envp = [_:null]?[*:0]const u8{};
    var pid: std.c.pid_t = 0;
    pid = try maru.pty.macos_spawn.spawn("/bin/sh", &argv, &envp, .dev_null);
    const status = waitWithin(pid, .{ .timeout_ms = 10_000 }) orelse return error.TimedOut;
    try std.testing.expect(std.c.W.IFSIGNALED(@bitCast(status))); // 판별력: 정말 신호로 죽은 상태다
    try std.testing.expectEqual(std.c.SIG.TERM, std.c.W.TERMSIG(@bitCast(status)));
    try std.testing.expectEqual(Signature.unknown, signatureFromStatus(status));
}

test "this test binary is not a hardened-runtime build (development env overrides stay allowed)" {
    try std.testing.expect(!hardenedRuntime());
}

test "the run cache follows HOME only in development builds" {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = std.mem.span(std.c.getenv("HOME") orelse return error.SkipZigTest);
    const dev = runCacheRoot(&buf, false) orelse return error.NoCache;
    try std.testing.expect(std.mem.startsWith(u8, dev, home));
    try std.testing.expect(std.mem.endsWith(u8, dev, "/Library/Caches/maru/web-osr-run"));
    var pw_buf: [std.fs.max_path_bytes]u8 = undefined;
    const release = runCacheRoot(&pw_buf, true) orelse return error.NoCache;
    try std.testing.expect(std.mem.endsWith(u8, release, "/Library/Caches/maru/web-osr-run"));
    // 계정 정보의 홈 — HOME 을 바꿔도 따라가지 않는다.
    const saved = try std.testing.allocator.dupeSentinel(u8, home, 0);
    defer std.testing.allocator.free(saved);
    defer _ = setenv("HOME", saved, 1);
    try std.testing.expectEqual(@as(c_int, 0), setenv("HOME", "/tmp/maru-not-home", 1));
    try std.testing.expectEqualStrings(release, runCacheRoot(&buf, true).?);
    try std.testing.expect(std.mem.startsWith(u8, runCacheRoot(&buf, false).?, "/tmp/maru-not-home/"));
    try std.testing.expectEqual(@as(c_int, 0), setenv("HOME", "relative", 1));
    try std.testing.expect(runCacheRoot(&buf, false) == null);
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;
extern "c" fn umask(mask: std.c.mode_t) std.c.mode_t;

/// 시험용 가짜 prefix — `<root>/Cellar/maru-chromium/9.9/libexec`(host·helper 는 `/usr/bin/true` 사본, 프레임워크 자리 하나,
/// manifest)와 `<root>/opt/maru-chromium` 링크. 권한은 umask 와 무관하게 `go-w` 로 맞춘다.
pub const Fake = struct {
    root: []const u8 = "",
    libexec: []const u8 = "",
    root_buf: [std.fs.max_path_bytes]u8 = undefined,
    libexec_buf: [std.fs.max_path_bytes]u8 = undefined,

    pub fn make(self: *Fake, wire: u16) !void {
        const tmp = if (std.c.getenv("TMPDIR")) |t| std.mem.trimEnd(u8, std.mem.span(t), "/") else "/tmp";
        var template_buf: [std.fs.max_path_bytes]u8 = undefined;
        const template = try std.fmt.bufPrintSentinel(&template_buf, "{s}/maru-install-{d}-XXXXXX", .{ if (tmp.len > 0 and tmp[0] == '/') tmp else "/tmp", std.c.getpid() }, 0);
        const made = mkdtemp(template.ptr) orelse return error.NoTemp;
        const real = std.c.realpath(made, &self.root_buf) orelse {
            removeTreePath(std.mem.span(made));
            return error.NoTemp;
        };
        self.root = std.mem.span(real);
        errdefer self.cleanup();
        self.libexec = try std.fmt.bufPrint(&self.libexec_buf, "{s}/Cellar/maru-chromium/9.9/libexec", .{self.root});
        try std.testing.expect(mkdirs(self.libexec));
        try self.sh(&.{ "/bin/mkdir", "-p", "fw/Chromium Embedded Framework.framework" }, self.libexec);
        try self.sh(&.{ "/bin/cp", "/usr/bin/true", "maru-web-host" }, self.libexec);
        try self.sh(&.{ "/bin/cp", "/usr/bin/true", "maru-web-helper" }, self.libexec);
        var json_buf: [128]u8 = undefined;
        const json = try std.fmt.bufPrint(&json_buf, "{{\"format\":1,\"wire_version\":{d}}}\n", .{wire});
        var manifest_buf: [std.fs.max_path_bytes]u8 = undefined;
        const manifest = try std.fmt.bufPrintSentinel(&manifest_buf, "{s}/maru-chromium.json", .{self.libexec}, 0);
        const fd = std.c.open(manifest, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
        try std.testing.expect(fd >= 0);
        _ = std.c.write(fd, json.ptr, json.len);
        _ = std.c.close(fd);
        var opt_buf: [std.fs.max_path_bytes]u8 = undefined;
        const opt = try std.fmt.bufPrint(&opt_buf, "{s}/opt", .{self.root});
        try std.testing.expect(mkdirs(opt));
        try self.sh(&.{ "/bin/ln", "-s", "../Cellar/maru-chromium/9.9", "maru-chromium" }, opt);
        try self.sh(&.{ "/bin/chmod", "-R", "go-w", "Cellar/maru-chromium/9.9" }, self.root);
    }

    pub fn optLibexec(self: *const Fake, buf: []u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "{s}/opt/maru-chromium/libexec", .{self.root});
    }

    pub fn sh(self: *const Fake, argv: []const []const u8, cwd: []const u8) !void {
        _ = self;
        var store: [8][:0]u8 = undefined;
        var c_argv: [9:null]?[*:0]const u8 = @splat(null);
        for (argv, 0..) |a, i| {
            store[i] = try std.testing.allocator.dupeSentinel(u8, a, 0);
            c_argv[i] = store[i].ptr;
        }
        defer for (store[0..argv.len]) |a| std.testing.allocator.free(a);
        const cwd_z = try std.testing.allocator.dupeSentinel(u8, cwd, 0);
        defer std.testing.allocator.free(cwd_z);
        const pid = std.c.fork();
        if (pid == 0) {
            if (std.c.chdir(cwd_z) != 0) std.c._exit(126);
            _ = std.c.execve(c_argv[0].?, &c_argv, @ptrCast(std.c.environ));
            std.c._exit(127);
        }
        var status: c_int = 0;
        _ = std.c.waitpid(pid, &status, 0);
        const s: u32 = @bitCast(status);
        if (s != 0) return error.CommandFailed;
    }

    pub fn exists(self: *const Fake, rel: []const u8) bool {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ self.root, rel }, 0) catch return false;
        return statNoFollow(z) != null;
    }

    pub fn cleanup(self: *const Fake) void {
        removeTreePath(self.root);
    }
};

fn expectBad(want: Problem, got: Opened) !void {
    switch (got) {
        .ok => |fd| {
            closeFd(fd);
            return error.TestExpectedBad;
        },
        .bad => |p| try std.testing.expectEqual(want, p),
    }
}

test "a brew install is accepted only as a real, private keg with a matching manifest" {
    var fake: Fake = .{};
    try fake.make(ws.wire.version);
    defer fake.cleanup();
    var opt_buf: [std.fs.max_path_bytes]u8 = undefined;
    const opt = try fake.optLibexec(&opt_buf);
    const opened = openBrewSource(opt, fake.root);
    try std.testing.expect(opened == .ok);
    closeFd(opened.ok);
    try std.testing.expectEqual(@as(?Problem, null), verifyRunDir(fake.libexec, true, .{}));
    // prefix 는 실제 경로로 비교한다 — 링크로 가리킨 prefix 도 같은 설치다.
    try fake.sh(&.{ "/bin/ln", "-s", fake.root, "prefix-link" }, fake.root);
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    const link = try std.fmt.bufPrint(&link_buf, "{s}/prefix-link", .{fake.root});
    const via_link = openBrewSource(opt, link);
    try std.testing.expect(via_link == .ok);
    closeFd(via_link.ok);
    // 다른 prefix 의 설치로 들이밀면 안 된다.
    try expectBad(.not_in_keg, openBrewSource(opt, "/opt/homebrew"));
    // 안에 링크가 하나라도 있으면 안 된다.
    try fake.sh(&.{ "/bin/ln", "-s", "/etc/hosts", "fw/sneaky" }, fake.libexec);
    try expectBad(.symlink, openBrewSource(opt, fake.root));
    try fake.sh(&.{ "/bin/rm", "fw/sneaky" }, fake.libexec);
    // FIFO 도 안 된다(열면 멈춘다).
    try fake.sh(&.{ "/usr/bin/mkfifo", "-m", "644", "fw/pipe" }, fake.libexec);
    try expectBad(.not_regular, openBrewSource(opt, fake.root));
    try fake.sh(&.{ "/bin/rm", "fw/pipe" }, fake.libexec);
    // 그룹이 쓸 수 있으면 안 된다 — 안의 파일도, keg 자체도(keg 에서 libexec 를 바꿔치지 못하게).
    try fake.sh(&.{ "/bin/chmod", "g+w", "maru-web-helper" }, fake.libexec);
    try expectBad(.writable_by_others, openBrewSource(opt, fake.root));
    try fake.sh(&.{ "/bin/chmod", "g-w", "maru-web-helper" }, fake.libexec);
    var cellar_buf: [std.fs.max_path_bytes]u8 = undefined;
    const rack = try std.fmt.bufPrint(&cellar_buf, "{s}/Cellar/maru-chromium", .{fake.root});
    try fake.sh(&.{ "/bin/chmod", "g+w", "9.9" }, rack);
    try expectBad(.writable_by_others, openBrewSource(opt, fake.root));
    try fake.sh(&.{ "/bin/chmod", "g-w", "9.9" }, rack);
    try fake.sh(&.{ "/bin/chmod", "g+w", "libexec" }, fake.libexec[0 .. fake.libexec.len - "/libexec".len]);
    try expectBad(.writable_by_others, openBrewSource(opt, fake.root));
    try fake.sh(&.{ "/bin/chmod", "g-w", "libexec" }, fake.libexec[0 .. fake.libexec.len - "/libexec".len]);
    // 서명이 내용과 안 맞으면(바꿔치기 뒤 재서명 안 함) 안 된다.
    try fake.sh(&.{ "/bin/sh", "-c", "printf x >> maru-web-host" }, fake.libexec);
    try std.testing.expectEqual(@as(?Problem, .bad_signature), verifyRunDir(fake.libexec, true, .{}));
    try fake.sh(&.{ "/bin/cp", "/usr/bin/true", "maru-web-host" }, fake.libexec);
    // manifest: 없으면 brew 설치는 안 되고(개발 디렉터리는 된다), 제어 채널 버전이 다르면 버전 불일치, FIFO 면 멈추지 않고 거절.
    try fake.sh(&.{ "/bin/mv", "maru-chromium.json", "saved.json" }, fake.libexec);
    try std.testing.expectEqual(@as(?Problem, .no_manifest), verifyRunDir(fake.libexec, true, .{}));
    try std.testing.expectEqual(@as(?Problem, null), verifyRunDir(fake.libexec, false, .{}));
    try fake.sh(&.{ "/usr/bin/mkfifo", "maru-chromium.json" }, fake.libexec);
    try std.testing.expectEqual(@as(?Problem, .bad_manifest), verifyRunDir(fake.libexec, false, .{}));
    try fake.sh(&.{ "/bin/rm", "maru-chromium.json" }, fake.libexec);
    try fake.sh(&.{ "/bin/sh", "-c", "printf '{\"wire_version\":999}' > maru-chromium.json" }, fake.libexec);
    try std.testing.expectEqual(@as(?Problem, .version_mismatch), verifyRunDir(fake.libexec, true, .{}));
}

test "a tree deeper or larger than any real install is refused" {
    var fake: Fake = .{};
    try fake.make(ws.wire.version);
    defer fake.cleanup();
    var opt_buf: [std.fs.max_path_bytes]u8 = undefined;
    const opt = try fake.optLibexec(&opt_buf);
    // 깊이: libexec 아래 16 단계까지는 되고 17 단계는 안 된다(경계에서 — 상한을 늦추면 걸린다).
    try fake.sh(&.{ "/bin/mkdir", "-p", "d/d/d/d/d/d/d/d/d/d/d/d/d/d/d/d" }, fake.libexec);
    try fake.sh(&.{ "/bin/chmod", "-R", "go-w", "d" }, fake.libexec);
    const deep_ok = openBrewSource(opt, fake.root);
    try std.testing.expect(deep_ok == .ok);
    closeFd(deep_ok.ok);
    try fake.sh(&.{ "/bin/mkdir", "-p", "d/d/d/d/d/d/d/d/d/d/d/d/d/d/d/d/d" }, fake.libexec);
    try fake.sh(&.{ "/bin/chmod", "-R", "go-w", "d" }, fake.libexec);
    try expectBad(.too_large, openBrewSource(opt, fake.root));
    try fake.sh(&.{ "/bin/rm", "-r", "d" }, fake.libexec);
    // 항목 수: 모두 5000 개면 되고 5001 개면 안 된다.
    try fake.sh(&.{ "/bin/sh", "-c", "n=$(find . -mindepth 1 | wc -l); mkdir wide && cd wide && i=$((n+1)); while [ $i -lt 5000 ]; do : > f$i; i=$((i+1)); done; chmod -R go-w ." }, fake.libexec);
    const wide_ok = openBrewSource(opt, fake.root);
    try std.testing.expect(wide_ok == .ok);
    closeFd(wide_ok.ok);
    try fake.sh(&.{ "/usr/bin/touch", "wide/one-more" }, fake.libexec);
    try expectBad(.too_large, openBrewSource(opt, fake.root));
    try fake.sh(&.{ "/bin/rm", "-r", "wide" }, fake.libexec);
    const ok = openBrewSource(opt, fake.root);
    try std.testing.expect(ok == .ok);
    closeFd(ok.ok);
}

test "the clone comes from the keg that was checked, even if the rack is swapped after the check" {
    var fake: Fake = .{};
    try fake.make(ws.wire.version);
    defer fake.cleanup();
    var opt_buf: [std.fs.max_path_bytes]u8 = undefined;
    const opt = try fake.optLibexec(&opt_buf);
    const opened = openBrewSource(opt, fake.root);
    try std.testing.expect(opened == .ok);
    defer closeFd(opened.ok);
    // 검사 뒤 — admin 그룹의 다른 계정 흉내: rack 을 치우고 같은 이름에 다른 트리를 둔다.
    try fake.sh(&.{ "/bin/mv", "Cellar/maru-chromium", "Cellar/moved" }, fake.root);
    try fake.sh(&.{ "/bin/mkdir", "-p", "Cellar/maru-chromium/9.9/libexec" }, fake.root);
    try fake.sh(&.{ "/usr/bin/touch", "Cellar/maru-chromium/9.9/libexec/evil" }, fake.root);
    var cache_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cache = try std.fmt.bufPrint(&cache_buf, "{s}/cache", .{fake.root});
    var copy = switch (cloneForRun(opened.ok, cache)) {
        .ok => |c| c,
        .bad => return error.CloneFailed,
    };
    defer copy.release();
    try std.testing.expectEqual(@as(?Problem, null), verifyRunDir(copy.dir(), true, .{}));
    var evil_buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expect(statNoFollow(try std.fmt.bufPrintSentinel(&evil_buf, "{s}/evil", .{copy.dir()}, 0)) == null);
}

test "each start runs from a fresh clone held until release; unlocked leftovers are swept, another maru's clone is kept" {
    var fake: Fake = .{};
    try fake.make(ws.wire.version);
    defer fake.cleanup();
    const source = openDevSource(fake.libexec) orelse return error.NoSource;
    defer closeFd(source);
    var cache_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cache = try std.fmt.bufPrint(&cache_buf, "{s}/cache", .{fake.root});
    var first = switch (cloneForRun(source, cache)) {
        .ok => |c| c,
        .bad => return error.CloneFailed,
    };
    var first_released = false;
    defer if (!first_released) first.release();
    try std.testing.expectEqual(@as(?Problem, null), verifyRunDir(first.dir(), true, .{}));
    // 다른 maru 인스턴스가 쥔 사본 흉내 — 잠금을 따로 쥔다(flock 은 열린 파일마다라 같은 프로세스여도 겹친다).
    try fake.sh(&.{ "/bin/mkdir", "-p", "run-1-other" }, cache);
    try fake.sh(&.{ "/usr/bin/touch", "run-1-other.lock" }, cache);
    var other_lock_buf: [std.fs.max_path_bytes]u8 = undefined;
    const other_lock = try std.fmt.bufPrintSentinel(&other_lock_buf, "{s}/run-1-other.lock", .{cache}, 0);
    const other_fd = std.c.open(other_lock, .{ .ACCMODE = .RDONLY, .SHLOCK = true });
    try std.testing.expect(other_fd >= 0);
    defer closeFd(other_fd);
    // 잠금 없이 남은 옛 사본(잠금보다 먼저 죽은 것 — 주인이 쓸 수 없는 디렉터리도)과 사본 없이 남은 잠금(복제 전에 죽은 것).
    try fake.sh(&.{ "/bin/mkdir", "-p", "run-2-orphan/sub/ro" }, cache);
    try fake.sh(&.{ "/usr/bin/touch", "run-2-orphan/sub/ro/f" }, cache);
    try fake.sh(&.{ "/bin/chmod", "555", "run-2-orphan/sub/ro" }, cache);
    try fake.sh(&.{ "/usr/bin/touch", "run-3-lockonly.lock" }, cache);
    // 다른 maru 가 방금 잠금을 만들고 아직 복제하지 않은 것(쥐고 있다) — 지우면 안 된다.
    try fake.sh(&.{ "/usr/bin/touch", "run-5-cloning.lock" }, cache);
    var cloning_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cloning_fd = std.c.open(try std.fmt.bufPrintSentinel(&cloning_buf, "{s}/run-5-cloning.lock", .{cache}, 0), .{ .ACCMODE = .RDONLY, .SHLOCK = true });
    try std.testing.expect(cloning_fd >= 0);
    defer closeFd(cloning_fd);
    // 잠금을 열 수 없는 사본(권한 — fd 가 바닥난 것과 같이 「잠금 없음」이 아니다)은 남긴다.
    try fake.sh(&.{ "/bin/mkdir", "-p", "run-6-unreadable" }, cache);
    try fake.sh(&.{ "/usr/bin/touch", "run-6-unreadable.lock" }, cache);
    try fake.sh(&.{ "/bin/chmod", "000", "run-6-unreadable.lock" }, cache);
    // 두 번째 사본 — 첫 사본은 아직 쥐고 있으니(물러나는 sidecar) 남는다.
    var second = switch (cloneForRun(source, cache)) {
        .ok => |c| c,
        .bad => return error.CloneFailed,
    };
    defer second.release();
    try std.testing.expect(!std.mem.eql(u8, first.dir(), second.dir()));
    try std.testing.expect(fake.exists("cache/run-1-other"));
    try std.testing.expect(!fake.exists("cache/run-2-orphan"));
    try std.testing.expect(!fake.exists("cache/run-3-lockonly.lock"));
    try std.testing.expect(fake.exists("cache/run-5-cloning.lock"));
    try std.testing.expect(fake.exists("cache/run-6-unreadable"));
    var z_buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expect(statNoFollow(try std.fmt.bufPrintSentinel(&z_buf, "{s}", .{first.dir()}, 0)) != null);
    // 놓으면 사본과 잠금이 지워진다.
    first.release();
    first_released = true;
    try std.testing.expect(statNoFollow(try std.fmt.bufPrintSentinel(&z_buf, "{s}", .{first.dir()}, 0)) == null);
    try std.testing.expect(statNoFollow(try std.fmt.bufPrintSentinel(&z_buf, "{s}.lock", .{first.dir()}, 0)) == null);
    try std.testing.expect(statNoFollow(try std.fmt.bufPrintSentinel(&z_buf, "{s}", .{second.dir()}, 0)) != null);
    // 엔진을 정할 때의 청소도 남의 사본은 남긴다.
    try fake.sh(&.{ "/bin/mkdir", "-p", "run-4-orphan" }, cache);
    sweepRunCopies(cache);
    try std.testing.expect(!fake.exists("cache/run-4-orphan"));
    try std.testing.expect(fake.exists("cache/run-1-other"));
    try std.testing.expect(statNoFollow(try std.fmt.bufPrintSentinel(&z_buf, "{s}", .{second.dir()}, 0)) != null);
}

test "a lock file removed or replaced between create and lock is noticed" {
    var fake: Fake = .{};
    try fake.make(ws.wire.version);
    defer fake.cleanup();
    const root_fd = openDevSource(fake.root) orelse return error.NoRoot;
    defer closeFd(root_fd);
    const fd = std.c.openat(root_fd, "x.lock", .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true }, @as(std.c.mode_t, 0o600));
    try std.testing.expect(fd >= 0);
    defer closeFd(fd);
    try std.testing.expect(lockStillNamed(root_fd, "x.lock", fd));
    _ = std.c.unlinkat(root_fd, "x.lock", 0);
    try std.testing.expect(!lockStillNamed(root_fd, "x.lock", fd));
    const other = std.c.openat(root_fd, "x.lock", .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true }, @as(std.c.mode_t, 0o600));
    try std.testing.expect(other >= 0);
    closeFd(other);
    try std.testing.expect(!lockStillNamed(root_fd, "x.lock", fd)); // 같은 이름의 다른 파일
    // 잠근 파일이 다른 이름으로도 살아 있어(nlink > 0) 이름만 다른 파일로 바뀐 경우 — inode 로 가른다.
    _ = std.c.unlinkat(root_fd, "x.lock", 0);
    const kept = std.c.openat(root_fd, "y.lock", .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true }, @as(std.c.mode_t, 0o600));
    try std.testing.expect(kept >= 0);
    defer closeFd(kept);
    try std.testing.expectEqual(@as(c_int, 0), linkat(root_fd, "y.lock", root_fd, "z.lock", 0));
    try std.testing.expectEqual(@as(c_int, 0), std.c.unlinkat(root_fd, "y.lock", 0));
    const again = std.c.openat(root_fd, "y.lock", .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true }, @as(std.c.mode_t, 0o600));
    try std.testing.expect(again >= 0);
    closeFd(again);
    try std.testing.expect(!lockStillNamed(root_fd, "y.lock", kept));
}

extern "c" fn linkat(fd1: c_int, name1: [*:0]const u8, fd2: c_int, name2: [*:0]const u8, flag: c_int) c_int;

test "a lock taken away between create and lock makes the clone retry under a new name" {
    var fake: Fake = .{};
    try fake.make(ws.wire.version);
    defer fake.cleanup();
    const source = openDevSource(fake.libexec) orelse return error.NoSource;
    defer closeFd(source);
    var cache_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cache = try std.fmt.bufPrint(&cache_buf, "{s}/cache", .{fake.root});
    const Hook = struct {
        var calls: u32 = 0;
        fn stealFirst(root_fd: c_int, lock: [*:0]const u8) void {
            calls += 1;
            if (calls == 1) _ = std.c.unlinkat(root_fd, lock, 0); // 다른 maru 의 청소가 막 만든 잠금을 지웠다
        }
    };
    Hook.calls = 0;
    test_after_lock_create = Hook.stealFirst;
    defer test_after_lock_create = null;
    var copy = switch (cloneForRun(source, cache)) {
        .ok => |c| c,
        .bad => return error.CloneFailed,
    };
    defer copy.release();
    try std.testing.expectEqual(@as(u32, 2), Hook.calls);
    var lock_buf: [std.fs.max_path_bytes]u8 = undefined;
    const lock = try std.fmt.bufPrintSentinel(&lock_buf, "{s}.lock", .{copy.dir()}, 0);
    try std.testing.expect(lockStillNamed(std.c.AT.FDCWD, lock, copy.lock_fd));
}

test "the run cache must be a private directory of this user" {
    var fake: Fake = .{};
    try fake.make(ws.wire.version);
    defer fake.cleanup();
    const source = openDevSource(fake.libexec) orelse return error.NoSource;
    defer closeFd(source);
    var cache_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cache = try std.fmt.bufPrint(&cache_buf, "{s}/cache", .{fake.root});
    try std.testing.expect(mkdirs(cache));
    try fake.sh(&.{ "/bin/chmod", "755", "cache" }, fake.root);
    try std.testing.expectEqual(Problem.writable_by_others, cloneForRun(source, cache).bad);
    try fake.sh(&.{ "/bin/chmod", "700", "cache" }, fake.root);
    try fake.sh(&.{ "/bin/mv", "cache", "real-cache" }, fake.root);
    try fake.sh(&.{ "/bin/ln", "-s", "real-cache", "cache" }, fake.root);
    try std.testing.expectEqual(Problem.unreadable, cloneForRun(source, cache).bad);
    // 만들 때는 umask 와 무관하게 0700.
    const old = umask(0o002);
    defer _ = umask(old);
    var fresh_buf: [std.fs.max_path_bytes]u8 = undefined;
    const fresh = try std.fmt.bufPrint(&fresh_buf, "{s}/fresh/cache", .{fake.root});
    var copy = switch (cloneForRun(source, fresh)) {
        .ok => |c| c,
        .bad => return error.CloneFailed,
    };
    copy.release();
}

test "a checked copy is kept and used again until the install changes; one that is no longer whole is replaced" {
    var fake: Fake = .{};
    try fake.make(ws.wire.version);
    defer fake.cleanup();
    const source = openDevSource(fake.libexec) orelse return error.NoSource;
    defer closeFd(source);
    var cache_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cache = try std.fmt.bufPrint(&cache_buf, "{s}/cache", .{fake.root});
    // 확인을 마치기 전에는 이번만의 사본이다. 남기면 이름이 바뀌고, 놓아도 남는다 — 둘째 시작은 같은 파일(inode)을 쓴다.
    var first = copyForRun(source, cache).ok;
    try std.testing.expect(!first.kept and std.mem.startsWith(u8, first.name(), "run-"));
    first.keep();
    try std.testing.expect(first.kept and std.mem.startsWith(u8, first.name(), "keep-"));
    var kept_buf: [std.fs.max_path_bytes]u8 = undefined;
    const kept = try std.fmt.bufPrint(&kept_buf, "{s}", .{first.dir()});
    var host_buf: [std.fs.max_path_bytes]u8 = undefined;
    const host = try std.fmt.bufPrintSentinel(&host_buf, "{s}/maru-web-host", .{kept}, 0);
    const ino = statNoFollow(host).?.ino;
    try fake.sh(&.{ "/bin/sh", "-c", "[ \"$(ls -A cache | wc -l)\" -eq 2 ]" }, fake.root); // 사본과 그 잠금뿐
    // 도는 동안 다른 maru 의 청소는 지우지 못하고, 함께 쥘 수 있다.
    sweepRunCopies(cache);
    var shared = copyForRun(source, cache).ok;
    try std.testing.expect(shared.kept and std.mem.eql(u8, shared.dir(), kept));
    shared.discard(); // 남이 쥐고 있다 — 지우지 않는다
    try std.testing.expect(statNoFollow(host) != null);
    first.release();
    var second = copyForRun(source, cache).ok;
    try std.testing.expect(second.kept and std.mem.eql(u8, second.dir(), kept) and statNoFollow(host).?.ino == ino);
    second.release();
    // 사본의 일부가 사라졌다·더해졌다·바뀌었다·남이 쓸 수 있게 됐다 — 버리고 새로 만든다.
    for ([_][]const u8{ "rm maru-web-helper", "touch extra", "printf x >> maru-web-host", "chmod g+w fw" }) |damage| {
        try fake.sh(&.{ "/bin/sh", "-c", damage }, kept);
        var fresh = copyForRun(source, cache).ok;
        try std.testing.expect(!fresh.kept and statNoFollow(host) == null);
        fresh.keep();
        try std.testing.expect(fresh.kept and std.mem.eql(u8, fresh.dir(), kept));
        fresh.release();
    }
    // 같은 내용·같은 고친 때로 다시 설치했다 — 다른 사본을 만들고 옛것은 지운다.
    try fake.sh(&.{ "/bin/sh", "-c", "cp -p maru-web-host new && mv new maru-web-host" }, fake.libexec);
    var reinstalled = copyForRun(source, cache).ok;
    try std.testing.expect(!reinstalled.kept and statNoFollow(host) == null);
    reinstalled.keep();
    try std.testing.expect(reinstalled.kept and !std.mem.eql(u8, reinstalled.dir(), kept));
    // 믿을 수 없는 사본은 남겨 둔 것이어도 버린다.
    reinstalled.discard();
    try fake.sh(&.{ "/bin/sh", "-c", "[ -z \"$(ls -A cache)\" ]" }, fake.root);
    // WebKit 으로 정한 실행은 남겨 둔 것도 지운다.
    var last = copyForRun(source, cache).ok;
    last.keep();
    last.release();
    try fake.sh(&.{ "/bin/sh", "-c", "ls cache | grep -q '^keep-'" }, fake.root);
    sweepRunCopies(cache);
    try fake.sh(&.{ "/bin/sh", "-c", "[ -z \"$(ls -A cache)\" ]" }, fake.root);
}

test "two starts that copy at once keep one, and an install that changed while it was copied is not kept" {
    var fake: Fake = .{};
    try fake.make(ws.wire.version);
    defer fake.cleanup();
    const source = openDevSource(fake.libexec) orelse return error.NoSource;
    defer closeFd(source);
    var cache_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cache = try std.fmt.bufPrint(&cache_buf, "{s}/cache", .{fake.root});
    var one = copyForRun(source, cache).ok;
    var two = copyForRun(source, cache).ok;
    one.keep();
    two.keep();
    try std.testing.expect(one.kept and !two.kept);
    var two_buf: [std.fs.max_path_bytes]u8 = undefined;
    const two_dir = try std.fmt.bufPrintSentinel(&two_buf, "{s}", .{two.dir()}, 0);
    try std.testing.expect(statNoFollow(two_dir) != null); // 이번에는 제 사본으로 돈다
    two.release();
    try std.testing.expect(statNoFollow(two_dir) == null);
    one.discard();
    // 지문을 잰 뒤에 설치가 바뀌었다 — 사본이 그 지문과 다르다.
    var mixed = cloneForRun(source, cache).ok;
    try fake.sh(&.{ "/usr/bin/touch", "late" }, mixed.dir());
    mixed.keep();
    try std.testing.expect(!mixed.kept);
    mixed.release();
    try fake.sh(&.{ "/bin/sh", "-c", "[ -z \"$(ls -A cache)\" ]" }, fake.root);
}
