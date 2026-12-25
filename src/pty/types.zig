const std = @import("std");
const terminal = @import("../terminal.zig");
const os_env = @import("../os_env.zig"); // 환경변수를 UTF-8 로 읽는다 — Windows 의 ANSI getenv 회피

/// Windows에서 기본으로 띄울 셸의 종류(config `shell.windows-shell`). 값의 뜻은
/// `config/theme.zig`의 `WindowsShell`이 소유한다 — 여기서는 티어를 고르는 스위치로만 쓴다.
/// 중립 pty 레이어가 config 모듈을 import하지 않도록 같은 모양을 따로 둔다(값 전달은 호출자 몫).
pub const WindowsShellKind = enum {
    /// PowerShell 7(`pwsh.exe`)을 **먼저** 본다. 없으면 5.1 로 내려간다.
    pwsh,
    /// Windows PowerShell 5.1 을 **먼저** 본다. 없으면 pwsh 7 로 올라간다.
    powershell,
    /// `cmd.exe` 로 곧장 간다.
    cmd,
};

/// Windows 기본 셸 후보의 **정적 경로**. 실제 기기 경로가 여기서 벗어나면(비표준 `%SystemRoot%` 등) 아래
/// `%COMSPEC%` 폴백과 `shell.command` 명시 지정이 받아 준다 — 그 두 개가 있어 정적 목록으로 충분하다.
const win_pwsh7 = "C:\\Program Files\\PowerShell\\7\\pwsh.exe";
const win_powershell51 = "C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe";
const win_cmd = "C:\\Windows\\System32\\cmd.exe";

/// 후보 버퍼에 필요한 칸 수. 지금 최대는 Windows+powershell의 4(pwsh7·5.1·`%COMSPEC%`·정적 cmd)로 **정확히
/// 가득 찬다.** 버퍼 타입이 `*[max_shell_candidates]`라 티어를 하나 더 넣으면 조용히 넘치는 대신 그 자리에서
/// 경계 검사에 걸린다 — 크기를 상수로 묶어 둔 이유다(호출부가 제각기 `[4]`를 적으면 한 곳만 늘리게 된다).
pub const max_shell_candidates = 4;

/// `%COMSPEC%` 값을 셸 후보로 **믿을 수 있는가**. 순수 — 문자열만 본다.
///
/// - **절대경로가 아니면 버린다.** 상대 COMSPEC(`cmd.exe`)을 그대로 두면 존재 검사가 maru의 **작업 디렉터리**
///   기준으로 풀려, 사용자가 방금 연 워크스페이스에 놓인 `cmd.exe`가 System32보다 먼저 선택된다.
/// - **앞뒤 공백이 섞였으면 버린다.** trailing newline이 경로에 섞여 spawn이 실패하는 것을 막는 것이 이
///   파일의 trim 규약인데, 여기서는 다듬으면 sentinel(`[:0]`)을 잃는다. 정적 cmd 폴백이 받아 주므로 버리는
///   편이 낫다.
fn isUsableComspec(value: [:0]const u8) bool {
    if (value.len == 0) return false;
    if (value.len != std.mem.trim(u8, value, " \t\r\n").len) return false;
    return std.fs.path.isAbsoluteWindows(value);
}

/// `os_tag`와 사용자 선택으로 **후보를 우선순위 순으로** 낸다. 순수 함수다 — 파일시스템도 환경도 보지 않고
/// (`comspec`은 인자로 받는다), 그래서 테스트가 **두 OS 갈래를 모두** 돈다. OS를 컴파일 타임 분기로 두면
/// Windows 갈래가 ubuntu·macOS만 도는 CI에서 공허참이 된다(W1.5·W2에서 두 번 밟은 함정).
///
/// 계약 §3.1a의 해석 순서 중 이 함수가 맡는 부분은 **뒤쪽 티어**다. 앞쪽(`MARU_INTERACTIVE_SHELL` →
/// `shell.command`)은 각각 `resolveInteractiveShell`과 호출자(config 소비자)가 처리한다.
pub fn interactiveShellCandidates(
    os_tag: std.Target.Os.Tag,
    kind: WindowsShellKind,
    comspec: ?[:0]const u8,
    buf: *[max_shell_candidates][:0]const u8,
) []const [:0]const u8 {
    if (os_tag != .windows) {
        buf[0] = "/bin/sh";
        return buf[0..1];
    }
    var n: usize = 0;
    // **PowerShell 두 갈래는 별개 프로그램이다.** 같은 셸의 버전 차이가 아니라 매개변수 집합이 다르다 —
    // 실측: `-i` 를 5.1 은 `-InputFormat` 축약으로 읽고 값을 요구해 **안 뜨고**, pwsh 7 은 통과한다.
    // 그래서 사용자가 이름으로 고를 수 있어야 하고(계약 §3.1a), 그래도 **없는 것을 고르면 다른 쪽으로
    // 내려간다** — 고정이 아니라 선호다. 고정하고 싶으면 `shell.command` 로 경로를 못 박는다.
    switch (kind) {
        .pwsh => {
            buf[n] = win_pwsh7;
            n += 1;
            buf[n] = win_powershell51;
            n += 1;
        },
        .powershell => {
            buf[n] = win_powershell51;
            n += 1;
            buf[n] = win_pwsh7;
            n += 1;
        },
        .cmd => {},
    }
    // `%COMSPEC%`을 정적 cmd 경로보다 **먼저** 본다 — 비표준 설치에서 정확한 값을 아는 유일한 출처다.
    // 자격 검사는 **여기 순수 함수 안에서** 한다. 한때 호출자에서만 걸렀더니 순수 함수는 상대 경로를 그대로
    // 후보에 넣어, 이 함수만 보는 테스트가 "걸러진다"고 착각하게 만들었다(적대적 검증에서 실측).
    if (comspec) |c| if (isUsableComspec(c)) {
        buf[n] = c;
        n += 1;
    };
    buf[n] = win_cmd;
    n += 1;
    return buf[0..n];
}

extern "kernel32" fn GetFileAttributesW(name: [*:0]const u16) callconv(.winapi) u32;
const invalid_file_attributes: u32 = 0xFFFF_FFFF;
const file_attribute_directory: u32 = 0x10;

/// 셸로 쓸 수 있는 **파일**이 그 경로에 있는가.
///
/// Windows에서 `std.c.access`를 쓰지 않는다. 그것은 narrow CRT(ANSI 코드페이지) 함수라 **UTF-8 경로의
/// 비-ASCII 문자를 못 읽는다** — 이 머신에서 실측했다(시스템 ACP 949): 실재하는 `…\테스트폴더\셸.exe`를
/// `access`는 없다고 하고 `GetFileAttributesW`는 있다고 한다. 사용자 프로필 이름에 한글이 들어간 기기가
/// 드물지 않고, 하필 `%COMSPEC%` 폴백이 노리는 "비표준 설치"가 그런 경로일 가능성이 높다.
///
/// **디렉터리도 거른다.** `access(F_OK)`는 디렉터리를 통과시키는데 셸 후보로는 무의미하다 — 저장소의 다른 두
/// 술어(`app_session.isExecutablePath`·`git_backend.isExecutableFile`)도 같은 이유로 디렉터리를 걸러 낸다.
fn shellPathExists(path: [:0]const u8) bool {
    if (@import("builtin").os.tag != .windows)
        return std.c.access(path.ptr, std.posix.F_OK) == 0;

    // 셸 실행 파일 경로에 넉넉하고 **스택에 둘 수 있는** 크기다. `std.fs.max_path_bytes`는 Windows에서
    // 98,302이라 u16 배열로 만들면 ~196KB — 스택에 올릴 값이 아니다(같은 실수를 이 저장소에서 한 번 했다).
    // 이보다 긴 경로는 후보에서 빠지고 다음 티어가 받는다.
    var wide: [1024]u16 = undefined;
    if (path.len == 0 or path.len >= wide.len) return false;
    const n = std.unicode.utf8ToUtf16Le(wide[0 .. wide.len - 1], path) catch return false;
    wide[n] = 0;
    const attrs = GetFileAttributesW(@ptrCast(&wide));
    if (attrs == invalid_file_attributes) return false;
    return attrs & file_attribute_directory == 0;
}

/// 프로세스 수명 동안 유효한 **NUL 종단** 환경변수 사본. spawn 인자로 가는 값이라 `[:0]const u8` 이어야
/// 하고 해제 시점이 없다 — 그래서 소유 슬라이스가 아니라 정적 버퍼에 한 번 담아 빌려준다.
///
/// **`std.c.getenv` 를 쓰지 않는 이유**는 `os_env` 의 doc 그대로다: Windows 의 ANSI 환경은 비-ASCII
/// 사용자명에서 ACP 바이트를 준다. 셸 경로가 그런 디렉터리 아래에 있으면 spawn 이 실패한다.
///
/// **락이 없다 — 호출자가 전부 메인 스레드다**(진입점·app_session 의 UI 스레드). 두 스레드가 동시에
/// 처음 부르면 같은 값을 두 번 쓸 뿐이라 결과는 같지만, `resolved` 가 원자적이지 않아 형식상 경합이다.
/// 워커 스레드에서 부르는 호출자가 생기면 여기에 락을 세워야 한다(`pty/windows.zig` 의 `SRWLOCK` 처럼).
const ShellEnvCache = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,
    resolved: bool = false,
};

var shell_override_cache: ShellEnvCache = .{};
var comspec_cache: ShellEnvCache = .{};

fn cachedShellEnv(cache: *ShellEnvCache, key: [:0]const u8) ?[:0]const u8 {
    if (!cache.resolved) {
        cache.resolved = true;
        const gpa = std.heap.smp_allocator;
        if (os_env.allocValue(gpa, key)) |value| {
            defer gpa.free(value);
            // 넘치면 **자르지 않고 없는 것으로 본다** — 잘린 셸 경로는 다른 파일을 가리킨다.
            if (value.len > 0 and value.len < cache.buf.len) {
                @memcpy(cache.buf[0..value.len], value);
                cache.buf[value.len] = 0;
                cache.len = value.len;
            }
        }
    }
    if (cache.len == 0) return null;
    return cache.buf[0..cache.len :0];
}

/// 대화형 shell 경로를 한 곳에서 결정한다. 진입점(main, app session, metal smoke)마다
/// 복사하면 fallback이나 trim 정책이 갈라진다(실제로 `/bin/sh` vs `/bin/zsh`, trim 유무로
/// 어긋나 있었다). 환경값은 앞뒤 공백을 제거해 trailing newline이 경로에 섞여 spawn이
/// 실패하는 것을 막는다. 반환 slice는 process environ 또는 정적 리터럴을 가리키므로 caller가
/// 소유/해제하지 않는다.
///
/// 우선순위는 OS로 갈린다(docs/windows-platform.md §3.1a):
///
/// ```text
/// POSIX    MARU_INTERACTIVE_SHELL -> SHELL -> /bin/sh
/// Windows  MARU_INTERACTIVE_SHELL -> pwsh 7 -> PowerShell 5.1 -> %COMSPEC% -> cmd.exe
/// ```
///
/// **config `shell.command`는 이 함수보다 앞이다** — 호출자(`resolveConfiguredShell`)가 그 값이 실행 가능하면
/// 여기 오지 않는다. 즉 아래 목록은 "config가 비었을 때의 기본값" 규칙이다.
///
/// `MARU_INTERACTIVE_SHELL`은 maru 자체 변수라 OS 무관하게 1순위다. `SHELL`은 **POSIX에서만** 본다 —
/// Windows에 그 변수가 있으면 git-bash 같은 POSIX 에뮬레이션이 심어 둔 `/usr/bin/bash`라, 네이티브
/// Windows 세션의 기본으로 삼으면 사용자가 기대한 셸이 아니다.
///
/// `kind`는 config `shell.windows-shell`에서 온다. 기본값(`.powershell`)은 계약 §3.1a의 사용자 확정이다 —
/// cmd는 `OSC 133 D`를 원리적으로 못 내(§3.4) 기본이 되면 ADE가 반쯤 꺼진 채 시작한다.
pub fn resolveInteractiveShellFor(kind: WindowsShellKind) []const u8 {
    if (cachedShellEnv(&shell_override_cache, "MARU_INTERACTIVE_SHELL")) |raw| {
        const value = std.mem.trim(u8, raw, " \t\r\n");
        if (value.len > 0) return value;
    }
    if (@import("builtin").os.tag != .windows) {
        if (std.c.getenv("SHELL")) |raw| {
            const value = std.mem.trim(u8, std.mem.span(raw), " \t\r\n");
            if (value.len > 0) return value;
        }
        return "/bin/sh";
    }

    // 자격 검사(절대경로·공백)는 `interactiveShellCandidates`가 한다 — 규칙을 한 곳에 둔다.
    const comspec: ?[:0]const u8 = cachedShellEnv(&comspec_cache, "COMSPEC");
    var buf: [max_shell_candidates][:0]const u8 = undefined;
    const candidates = interactiveShellCandidates(.windows, kind, comspec, &buf);
    for (candidates) |c| if (shellPathExists(c)) return c;
    // 하나도 없으면 마지막 후보를 그대로 돌려준다 — spawn이 실패하며 진짜 원인을 말하는 편이,
    // 여기서 빈 문자열을 내 호출자가 엉뚱하게 처리하는 것보다 낫다.
    return candidates[candidates.len - 1];
}

/// `resolveInteractiveShellFor`를 config 기본값(`.powershell`)으로 부르는 얇은 래퍼. config를 아직 읽지 않는
/// 진입점(main smoke 등)이 쓴다 — config를 읽는 호출자는 `resolveInteractiveShellFor`에 사용자 선택을 넘긴다.
pub fn resolveInteractiveShell() []const u8 {
    return resolveInteractiveShellFor(.powershell);
}

/// config `shell.command` 값이 **형식상** 셸 후보로 쓸 수 있는가. 순수 — 문자열과 `os_tag`만 본다.
/// 다듬은 슬라이스를 돌려주고, 못 쓰면 null.
///
/// `isUsableComspec`과 규칙이 **일부러 다르다.** 저쪽은 sentinel(`[:0]`)을 잃으면 안 돼서 공백이 섞이면
/// 통째로 버리는데, 여기 값은 config arena 소유 슬라이스라 다듬어도 된다 — 사용자가 config 파일에 적다가
/// 남긴 공백 하나로 설정이 조용히 무시되면 원인을 알 수 없다.
///
/// **절대경로만 받는다.** 상대 경로를 그대로 두면 존재 검사가 maru의 **작업 디렉터리** 기준으로 풀려,
/// 사용자가 방금 연 워크스페이스에 놓인 동명 실행 파일이 먼저 잡힌다(`isUsableComspec`과 같은 근거).
/// 로더도 같은 것을 `Meta.abs_path`로 거르지만 여기서 다시 본다 — 이 함수만 보는 호출자(config를 파일이
/// 아닌 다른 경로로 채운 테스트·GUI)가 그 가드를 우회할 수 있다.
pub fn configuredShellCandidate(os_tag: std.Target.Os.Tag, configured: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, configured, " \t\r\n");
    if (trimmed.len == 0) return null; // 미설정(기본) — 티어가 받는다
    const absolute = if (os_tag == .windows)
        std.fs.path.isAbsoluteWindows(trimmed)
    else
        std.fs.path.isAbsolutePosix(trimmed);
    return if (absolute) trimmed else null;
}

/// **계약 §3.1a의 1순위 티어** — config `shell.command`가 있으면 그것을, 아니면 `resolveInteractiveShellFor`의
/// 기본 티어를 쓴다. Windows 진입점이 사용자 설정을 실제로 존중하는 자리다.
///
/// 이 함수가 없던 동안 `shell.command`·`shell.windows-shell`은 **파싱·검증만 되고 spawn까지 가지 않았다**
/// (실측: config가 `cmd`를 지정했는데 띄워진 자식은 `pwsh.exe`였다). 로더가 값을 받아 두는 것과 그 값이
/// 쓰이는 것은 별개라, 소비자가 없으면 설정은 조용히 없는 것과 같다.
///
/// 존재 검사(`shellPathExists`)를 통과 못 하면 티어로 내려간다 — 사용자가 지운 셸을 가리키는 낡은 config
/// 하나로 터미널이 안 열리는 것보다, 기본 셸로 열리는 편이 낫다. 형식 오류(상대경로·빈 값)는 로더가 이미
/// 진단을 냈으므로 여기서 조용히 폴백해도 사용자는 원인을 본다.
///
/// **반환 슬라이스의 출처가 둘이다 — 수명이 짧은 쪽에 맞춰야 한다.** config가 이기면 `configured`의 부분
/// 슬라이스이고(그 소유자는 호출자의 config arena), 티어로 내려가면 정적 리터럴이거나 프로세스 수명
/// 정적 버퍼다(`resolveInteractiveShellFor`). 즉 **`configured`가 살아 있는 동안만 유효하다.** 호출자가
/// 임시 버퍼를 넘기고 그것을 놓아 버리면 댕글링이다 — config를 읽는 진입점은 `loaded`를 스폰 이후까지
/// 살려 두므로 지금 호출자들은 안전하다.
///
/// **구분자는 정규화된 채로 나간다.** 되돌리는 자리는 spawn 경계 하나다
/// (`pty/windows.zig` — `path_shape.toNativeSeparatorsFor`). 여기서 되돌리면 되돌림이 두 자리가 되고,
/// 표시용으로 이 값을 쓰는 자리(`surfaces[].command`)까지 native가 되어 중립 레이어 규약과 어긋난다.
pub fn resolveShell(configured: []const u8, kind: WindowsShellKind) []const u8 {
    if (configuredShellCandidate(@import("builtin").os.tag, configured)) |c| {
        // `shellPathExists`가 `[:0]`를 요구한다 — config 값에는 sentinel이 없으므로 스택 버퍼에 담아 본다.
        // 넘치면 **자르지 않고 티어로 내려간다.** 잘린 경로는 다른 파일을 가리키므로 존재 검사가
        // "있다"고 답할 수도 있다 — 그러면 사용자가 지정하지 않은 실행 파일이 셸로 뜬다.
        // 크기 근거는 `shellPathExists`의 wide 버퍼와 같다(그쪽 doc: `max_path_bytes`는 스택에 못 올린다).
        var buf: [1024]u8 = undefined;
        if (c.len < buf.len) {
            @memcpy(buf[0..c.len], c);
            buf[c.len] = 0;
            if (shellPathExists(buf[0..c.len :0])) return c;
        }
    }
    return resolveInteractiveShellFor(kind);
}

test "configuredShellCandidate: 두 OS 갈래가 모든 타깃에서 돈다" {
    const win = std.Target.Os.Tag.windows;
    const posix = std.Target.Os.Tag.linux;

    // 미설정·공백뿐 — 티어로 내려간다
    try std.testing.expect(configuredShellCandidate(win, "") == null);
    try std.testing.expect(configuredShellCandidate(posix, "   ") == null);

    // 앞뒤 공백은 **다듬어 받는다**(`isUsableComspec`과 다른 자리 — doc 참고)
    try std.testing.expectEqualStrings(
        "C:\\pwsh.exe",
        configuredShellCandidate(win, "  C:\\pwsh.exe \r\n").?,
    );
    try std.testing.expectEqualStrings("/bin/zsh", configuredShellCandidate(posix, " /bin/zsh\n").?);

    // 상대경로는 버린다 — 작업 디렉터리에 놓인 동명 파일이 잡히면 안 된다
    try std.testing.expect(configuredShellCandidate(win, "pwsh.exe") == null);
    try std.testing.expect(configuredShellCandidate(posix, "zsh") == null);
    try std.testing.expect(configuredShellCandidate(posix, "~/bin/zsh") == null); // `~`는 확장 전이라 상대다

    // **OS가 판정을 가른다** — 이 두 줄이 없으면 갈래 하나가 공허참으로 남는다.
    try std.testing.expect(configuredShellCandidate(posix, "C:\\pwsh.exe") == null); // POSIX에 드라이브 절대는 없다
    try std.testing.expect(configuredShellCandidate(win, "/bin/zsh") != null); // Windows는 루트-상대도 절대로 본다
}

test "resolveShell: 없는 경로를 가리키는 config 는 티어로 내려간다" {
    // 존재하지 않는 절대경로 — 형식은 통과하지만 존재 검사에서 걸린다.
    const absent = if (@import("builtin").os.tag == .windows)
        "C:\\maru-no-such-shell-xyz.exe"
    else
        "/maru-no-such-shell-xyz";
    try std.testing.expectEqualStrings(resolveInteractiveShellFor(.powershell), resolveShell(absent, .powershell));
    // 미설정도 같다.
    try std.testing.expectEqualStrings(resolveInteractiveShellFor(.cmd), resolveShell("", .cmd));
}

pub const Backend = enum {
    macos_openpty,
    windows_conpty,
    remote_websocket,
};

/// 자식 프로세스 식별자 — **중립 레이어가 쓰는 이름**이다.
///
/// **왜 `std.c.pid_t`가 아닌가**(계약 §4의 선행 정리): 그 별칭은 Windows에서 `HANDLE`(`*anyopaque`)로
/// 풀리는데 ConPTY 백엔드가 내는 것은 `DWORD`(프로세스 id, `u32`)다. 그래서 `app/live_pty.zig`처럼 중립
/// 레이어에 있는 코드가 `std.c.pid_t`를 쓰면 Windows에서 **컴파일이 깨진다**(실측:
/// `expected '*anyopaque', found 'u32'`). POSIX 타입 이름이 중립 레이어로 샌 자리였다.
///
/// **POSIX에서는 글자 그대로 `std.c.pid_t`다** — 그래서 macOS 소비자(`session_host/**`의 `child_pid`
/// 필드 등)는 타입이 하나도 안 바뀐다. 회귀 0이 이 별칭의 첫 계약이다.
///
/// **소비자가 부호를 쓴다 — 폭을 함부로 바꾸면 안 된다.** 처음에는 "비교와 저장에만 쓰니 폭이 달라도
/// 무방하다"고 적었는데 거짓이었다(코드 리뷰가 잡았다). 실제로는 `session_host`가 `-1`을 **모호함
/// 센티널**로 쓰고(`live_child_pid = -1`), handoff wire가 `i32`로 실어 `<= 0`을 거부하며, macOS 백엔드는
/// 그 값을 `std.c.kill`·`waitid`에 그대로 넘긴다. `u32`였다면 `-1`이 표현 불가고 모든 `<= 0` 가드가
/// `== 0`으로 무너진다.
///
/// 지금 안전한 이유는 **POSIX 갈래가 글자 그대로 `std.c.pid_t`**여서다(그 소비자들은 전부 POSIX 전용이다).
/// Windows 갈래의 `u32`를 쓰는 코드는 아직 그 관례가 없다 — 세션 호스트를 Windows로 옮길 때 부호 규약을
/// **함께** 정해야 한다.
pub const ChildPid = if (@import("builtin").os.tag == .windows) u32 else std.c.pid_t;

pub const ExitStatus = union(enum) {
    exited: u8,
    signaled: u8,
    unknown: i32,
};

// PtyEvent는 PTY backend가 SurfaceRuntime으로 올리는 최소 domain event다.
// escape parsing은 TerminalCore 책임이므로 output은 해석하지 않은 bytes로 유지한다.
pub const PtyEvent = union(enum) {
    output: []u8,
    exited: ExitStatus,

    pub fn deinit(self: PtyEvent, allocator: @import("std").mem.Allocator) void {
        switch (self) {
            .output => |bytes| allocator.free(bytes),
            .exited => {},
        }
    }
};

pub const PtyHandle = struct {
    backend: Backend,
    size: terminal.Size,
};

/// 포그라운드 process group 구성원 한 명의 식별용 이름이다. PTY backend는 OS 프로세스 열거와
/// comm/argv 해소까지만 맡고, 이 이름이 claude/codex인지 같은 제품 정책은 app 계층이 판정한다.
/// 고정 버퍼라 주기적 observer poll에서 allocator와 raw argv 로그를 만들지 않는다.
pub const ForegroundProcessName = struct {
    pid: i32 = 0,
    len: u8 = 0,
    bytes: [128]u8 = undefined,

    pub fn slice(self: *const ForegroundProcessName) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// 셸(또는 통제된 자식)을 띄우라는 **의도**다. 이 구조체는 OS 형식을 모른다 — 그것을 실제 호출로 바꾸는 것은
/// 백엔드의 일이다(macOS는 `execve`의 `argv[]`, Windows는 `CreateProcessW`의 `lpCommandLine` 문자열).
/// 그래서 `command`+`args`가 **토큰 배열로 남는다**: 문자열로 바꾸면 Windows의 인코딩 디테일(argv quoting의
/// 백슬래시-따옴표 규칙)이 중립 레이어로 샌다(docs/windows-platform.md §4.2).
///
/// **필드 이름이 wire tag가 아니다.** 이 구조체는 `RuntimeSpawnParams`를 거쳐 세션 호스트 RPC를 건너가는데,
/// 그 JSON 키는 손으로 적은 문자열이라 Zig 필드 이름과 독립이다(docs/session-host-upgrade.md — 영속 호스트라
/// 새 앱이 **옛 호스트**와 대화한다). 그래서 여기 이름을 바꿔도 wire는 그대로다.
/// 셸 통합을 심는 **메커니즘의 축**. 자세한 근거는 `SpawnRequest.shell_integration`과 계약 §4.2a.
pub const ShellIntegration = union(enum) {
    /// 통합 자산 파일이 놓인 디렉터리. 셸이 시작하며 그 파일을 읽는다 — 어떻게 읽게 하는지는 디렉터리의 이름(`AssetsFamily`)이 정한다.
    /// **WSL·git-bash도 여기다** — Windows 호스트이지만 경로는 게스트 네임스페이스다.
    assets_dir: []const u8,
    /// 파일 없이 심는다 — 메커니즘은 백엔드가 고른다(PowerShell 인라인 `-Command`, cmd `PROMPT`).
    inline_injection,

    /// 통합 디렉터리의 마지막 이름 = 셸. 이름을 따로 나르지 않으므로 세션 호스트의 wire(`"zdotdir"`)가 그대로다.
    pub const AssetsFamily = enum { zsh, bash, fish };
    pub fn assetsFamily(dir: []const u8) AssetsFamily {
        return std.meta.stringToEnum(AssetsFamily, std.fs.path.basename(dir)) orelse .zsh;
    }

    /// 파일 갈래일 때의 디렉터리, 아니면 null. 파일 기반 백엔드가 이 한 줄로 예전과 같은 값을 얻는다.
    pub fn assetsDir(self: ShellIntegration) ?[]const u8 {
        return switch (self) {
            .assets_dir => |dir| dir,
            .inline_injection => null,
        };
    }
};

pub const SpawnRequest = struct {
    // command는 shell을 거치지 않고 execve에 직접 넘길 실행 파일 경로다.
    // 이렇게 두면 테스트에서 shell quoting과 process spawning 책임을 분리할 수 있다.
    command: []const u8,
    args: []const []const u8 = &.{},
    cwd: ?[]const u8 = null,
    /// **의도**: 사용자의 대화형 로그인 세션인가(vs 통제된 자식 프로세스). 이름이 `login(1)`을 가리키지만
    /// 그 메커니즘은 **백엔드가 정한다** — macOS는 `login(1)`으로 감싸 전체 로그인 세션(getlogin·SHELL·utmp·
    /// hushlogin)을 셋업한 뒤 셸을 login shell로 exec하고(Terminal.app·Ghostty와 동일), Windows에는 대응
    /// 메커니즘이 없어 무동작이다(docs/windows-platform.md §4.2).
    ///
    /// macOS에서 이것이 왜 중요한가: PATH·EDITOR·키바인딩(예: `bindkey -e`)과 $TERM_PROGRAM 의존 셸 설정까지
    /// 잡힌다. non-login이면 .zshrc만 읽어 키맵이 달라질 수 있다(예: $EDITOR=nvim → vi-keymap → Ctrl+A·E
    /// self-insert → Cmd+←/→가 줄 시작/끝으로 안 감).
    ///
    /// **지우면 안 된다**: 호출자가 정하는 정책이고(`agent.zig`가 비대화형에 false, 대화형에 true) 세션 호스트
    /// RPC를 건너간다. 지우면 백엔드가 "사용자의 대화형 셸"과 "통제된 자식"을 구별할 수 없다.
    login: bool = false,
    env: []const []const u8 = &.{},
    // env가 비었을 때 상속할 부모 환경 snapshot. null이면 현재 프로세스 environ(일반 in-process spawn), non-null이면
    // 그 snapshot을 부모로 삼는다(session host가 GUI 재실행 시점 환경을 보존하는 transport seam).
    parent_env: ?[]const []const u8 = null,
    // 사용자 config `env.<KEY> = value`로 주입할 환경변수(각 "KEY=VALUE"). 부모 상속 env(또는 명시 env)와
    // maru override(TERM 등) **위에** upsert한다 — 같은 KEY가 있으면 덮어쓰고, 없으면 추가한다("부모 + 사용자"
    // 정책). env(전체 명시)와 달리 부모 상속을 끊지 않는다. 비어 있으면(기본) 무동작. EnvStorage.init이 적용.
    env_overrides: []const []const u8 = &.{},
    /// env가 빈(부모 상속) 경로에서 셸에 줄 TERM 값. 사용자 config(`term =`)로 바꿀 수 있다 —
    /// 일부 셸 설정/통합이 $TERM에 따라 키바인딩을 다르게 잡기 때문이다(예: Ctrl+A 줄-시작).
    /// env를 명시로 넘기면(테스트) 이 값은 무시된다.
    ///
    /// **의미는 백엔드가 정한다.** POSIX 셸에는 terminfo 항목 이름이지만 네이티브 Windows 셸(cmd·PowerShell)은
    /// terminfo를 안 쓴다 — 거기서는 WSL·msys로 들어가는 프로그램에만 뜻이 있다(계약 §4.2).
    term: []const u8 = "xterm-256color",
    /// 자식에게 줄 `TERM_PROGRAM` 값. 기본 `maru` — **자기 이름을 말한다.**
    ///
    /// **왜 바꿀 수 있게 두는가**(2026-09-26). 여러 TUI 가 기능을 이 값의 **화이트리스트**로 켠다:
    /// node `supports-hyperlinks` 가 OSC 8 을(`iTerm.app`·`WezTerm`·`vscode`·`ghostty`·`zed`·`Orca`,
    /// 나머지는 전부 `false`), Claude Code·Codex 가 데스크톱 알림을(`kitty`/`ghostty`/`wezterm`).
    /// `maru` 는 어느 명단에도 없어 그 기능들이 조용히 꺼진다.
    ///
    /// **기본값을 위장으로 두지 않는 이유**는 실측된 대가다 — 한때 `ghostty` 로 위장했더니
    /// `terminal-browser` 가 그것을 보고 **AppleScript 로 진짜 Ghostty 앱을 조작하려 들었다**
    /// (2026-09-08). 화이트리스트를 「능력」으로 쓰는 앱과 「신원」으로 쓰는 앱이 섞여 있고, 어느
    /// 쪽인지 미리 알 수 없다. 그래서 **기본은 참말**이고, 대가를 아는 사용자만 바꾼다.
    ///
    /// 하이퍼링크만 필요하면 이 값을 안 바꿔도 된다 — `FORCE_HYPERLINK` 로 **능력만** 알린다.
    term_program: []const u8 = "maru",
    /// **셸 통합을 어떻게 심을 것인가.** null이면 통합 없이 띄운다.
    ///
    /// **갈리는 축은 OS가 아니라 메커니즘이다**(계약 §4.2a). 한때 이 필드는 `?[]const u8`(자산 디렉터리)
    /// 였는데, Windows 네이티브 두 셸은 **파일을 만들지 않아** 가리킬 디렉터리가 없다. 그렇다고 "Windows는
    /// 이 필드를 안 쓴다"로 가를 수도 없다 — **WSL·git-bash의 bash/zsh는 Windows 호스트인데 파일 기반**이다.
    ///
    /// | 갈래 | 쓰는 셸 | 백엔드가 고르는 메커니즘 |
    /// |---|---|---|
    /// | `assets_dir` | zsh·bash·fish (macOS, 그리고 Windows의 WSL·git-bash) | zsh `ZDOTDIR`(기존 값은 `MARU_ZDOTDIR_PREV`) · bash `PROMPT_COMMAND` · fish `XDG_DATA_DIRS` — 셋 다 스크립트가 첫 프롬프트에 원래대로 돌려놓는다 |
    /// | `inline_injection` | PowerShell·cmd | pwsh는 인라인 `-Command`(+`-NoExit`), cmd는 `PROMPT` 환경변수. **스크립트 파일이 아니다** — `ExecutionPolicy`가 막는다(계약 §3.3) |
    ///
    /// **wire tag는 여전히 `"zdotdir"`이고 파일 갈래만 그것을 쓴다** — 필드 이름과 독립이다(위 struct doc).
    /// `inline_injection`은 아직 wire를 건너가지 않는다: 그 값을 생산하는 것은 Windows 호스트(W7)뿐이고,
    /// 세션 호스트는 오늘 macOS 전용이라 `assets_dir`만 낸다. 그래서 이 전환이 wire를 깨지 않는다.
    ///
    /// env를 명시로 넘기면(테스트) 무시된다.
    shell_integration: ?ShellIntegration = null,
    // 셸 통합 ssh 라우팅(opt-in)이 켜졌을 때 현재 maru 실행 파일 경로. 설정되면 셸에 MARU_BIN=<이 값>과
    // MARU_SSH_INTEGRATION=1을 주입한다 — 통합 .zshenv가 이 둘을 보고 `ssh`를 `maru ssh`로 라우팅하는
    // 함수를 정의한다(없으면 평범한 ssh 그대로). 이 단일 optional이 "기능 on + 바이너리 경로"를 함께
    // 인코딩한다(null이면 주입 안 함). env를 명시로 넘기면(테스트) 무시된다.
    ssh_integration_bin: ?[]const u8 = null,
    // 컨트롤 플레인 self selector인 surface.id. 셸에 MARU_PANE_ID=<surface.id>로 주입한다.
    pane_id: ?u64 = null,
    /// 훅 로그 경로의 **인스턴스 칸**. 셸에 `MARU_HOOK_INSTANCE=<이 값>` 으로 주입하고, 에이전트 훅이
    /// 로그 경로의 첫 칸으로 쓴다(docs/agent-hooks.md §4).
    ///
    /// **왜 pane 칸만으로는 부족한가**: 훅 로그 디렉터리는 사용자 캐시 하나뿐인데 `surface.id` 는
    /// **프로세스마다 1 부터** 발급된다(`SurfaceIdAllocator`). 그래서 maru 를 두 개 띄우면 두 인스턴스의 첫
    /// pane 이 같은 파일 이름을 갖고, 서로의 이벤트를 읽거나 시작 시 정리가 남의 살아 있는 로그를 지운다.
    ///
    /// **이미 포맷된 토큰을 받는다** — 만드는 곳은 `session.agent_hook_command`(계약 SSOT)의
    /// `formatGuiInstance`(GUI 소유 = 그 프로세스 pid) 또는 `formatHostInstance`(host 소유 = `host_<hex>`)다.
    /// 여기서 다시 숫자로 조립하지 않는 이유: 소유자가 둘이고 모양이 다른데 그 규칙을 두 곳에 적으면
    /// «훅이 받는 이름 ≠ maru 가 읽는 이름» 이 조용히 성립한다.
    ///
    /// null 이면 주입하지 않는다 — 그러면 훅은 조용히 나가고 로그를 안 남긴다(fail-closed).
    /// 호출자 소유 슬라이스이며 spawn 이 끝날 때까지만 살아 있으면 된다(env 는 spawn 시점에 굳는다).
    hook_instance: ?[]const u8 = null,
    /// 훅 로그 경로의 **pane 칸**(`MARU_HOOK_PANE`). `formatSurfacePane`(GUI 소유 = process-local surface id)
    /// 또는 `formatRuntimePane`(host 소유 = 32 hex `runtime_id`)이 만든다.
    ///
    /// **`pane_id` 와 갈라 둔 이유**: `MARU_PANE_ID` 는 control-plane `auth.self` selector 이고 GUI
    /// process-local 이라 host 가 띄운 자식에 실을 수 없다. 한 변수가 두 일을 하면 «훅 신원을 host 소유
    /// 값으로 바꾸는 것» 이 곧 «selector 를 거짓말하게 만드는 것» 이 된다(계약 §4).
    hook_pane: ?[]const u8 = null,
    /// Selected by the runtime owner before fork; never inherited from user env.
    hook_log_profile: @import("../agent_log_format.zig").Profile = .v1,
    size: terminal.Size = terminal.Size.default,
    /// 셀 픽셀 크기 — PTY winsize의 `ws_xpixel`/`ws_ypixel`을 spawn 시점부터 채운다. 0(기본)이면 "모른다"로
    /// 두고, 이후 `PtySession.setCellPixels`가 채운다. 시작하자마자 크기를 읽는 앱(이미지 TUI)이 첫 프레임을
    /// 맞게 그리려면 spawn 시점 값이 필요하다.
    cell_width_px: u32 = 0,
    cell_height_px: u32 = 0,
};

/// 토큰 하나를 POSIX 셸의 작은따옴표로 감싸 `buf`에 붙인다. 안의 `'`는 `'\''`로 끊어 잇는다.
///
/// 셸 문자열에 사용자 데이터(경로·세션 id)를 넣는 곳이 둘 이상이라(login(1) 래핑, 아카이브 resume)
/// **메커니즘을 한 곳에 둔다**. 백슬래시 이스케이프(`shellEscapeJoin`)와 달리 따옴표 안에서는 셸이
/// 어떤 확장도 하지 않으므로, 명령 문자열을 조립할 때는 이 형태를 쓴다.
pub fn appendSingleQuoted(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), token: []const u8) !void {
    try buf.append(allocator, '\'');
    for (token) |c| {
        if (c == '\'') {
            try buf.appendSlice(allocator, "'\\''");
        } else {
            try buf.append(allocator, c);
        }
    }
    try buf.append(allocator, '\'');
}

/// 프로세스 하나의 자원 표본(상태바 리소스 항목 — docs/status-bar.md §6).
/// 값의 뜻은 플랫폼 어댑터가 정한다: macOS는 `ri_phys_footprint`와 user+system CPU 누적 나노초다.
/// 계산(합산·차분·포맷)은 이 타입을 받는 `session.resource_usage`가 순수하게 한다.
pub const ProcessResourceSample = struct {
    pid: i32,
    footprint_bytes: u64,
    cpu_ns: u64,
};

pub fn plannedBackendForMacOS() Backend {
    return .macos_openpty;
}

test "macOS backend is openpty" {
    try @import("std").testing.expectEqual(Backend.macos_openpty, plannedBackendForMacOS());
}

// 후보 목록은 순수라 **두 OS 갈래를 모두** 여기서 돈다 — 컴파일 타임 분기로 두면 Windows 갈래가
// ubuntu·macOS만 도는 CI에서 공허참이 된다(W1.5·W2에서 두 번 밟은 함정).
test "interactiveShellCandidates: POSIX는 /bin/sh 하나, Windows는 티어 순서" {
    const t = std.testing;
    var buf: [max_shell_candidates][:0]const u8 = undefined;

    // 비-Windows는 종류와 무관하게 하나다 — `SHELL`·`MARU_INTERACTIVE_SHELL`은 호출자가 먼저 본다.
    for ([_]std.Target.Os.Tag{ .macos, .linux }) |os| {
        for ([_]WindowsShellKind{ .powershell, .cmd }) |kind| {
            const c = interactiveShellCandidates(os, kind, "C:\\ignored.exe", &buf);
            try t.expectEqual(@as(usize, 1), c.len);
            try t.expectEqualStrings("/bin/sh", c[0]);
        }
    }

    // Windows + pwsh: pwsh 7 → 5.1 → %COMSPEC% → cmd.exe (계약 §3.1a, 기본값).
    {
        const c = interactiveShellCandidates(.windows, .pwsh, "D:\\alt\\cmd.exe", &buf);
        try t.expectEqual(@as(usize, 4), c.len);
        try t.expectEqualStrings(win_pwsh7, c[0]);
        try t.expectEqualStrings(win_powershell51, c[1]);
        try t.expectEqualStrings("D:\\alt\\cmd.exe", c[2]); // 비표준 설치를 아는 유일한 출처라 정적 경로보다 먼저
        try t.expectEqualStrings(win_cmd, c[3]);
    }

    // Windows + powershell: **5.1 이 먼저**다. 두 PowerShell 은 매개변수 집합이 다른 별개 프로그램이라
    // 사용자가 이름으로 고를 수 있어야 한다 — 다만 **없으면 다른 쪽으로 내려간다**(고정이 아니라 선호).
    {
        const c = interactiveShellCandidates(.windows, .powershell, "D:\\alt\\cmd.exe", &buf);
        try t.expectEqual(@as(usize, 4), c.len);
        try t.expectEqualStrings(win_powershell51, c[0]);
        try t.expectEqualStrings(win_pwsh7, c[1]);
        try t.expectEqualStrings("D:\\alt\\cmd.exe", c[2]);
        try t.expectEqualStrings(win_cmd, c[3]);
    }

    // Windows + cmd: PowerShell 티어를 통째로 건너뛴다(사용자가 명시적으로 고른 것이다).
    {
        const c = interactiveShellCandidates(.windows, .cmd, "D:\\alt\\cmd.exe", &buf);
        try t.expectEqual(@as(usize, 2), c.len);
        try t.expectEqualStrings("D:\\alt\\cmd.exe", c[0]);
        try t.expectEqualStrings(win_cmd, c[1]);
    }

    // 믿을 수 없는 %COMSPEC%은 그 칸만 빠지고 나머지는 그대로 — 후보가 0이 되는 일은 없다.
    // **상대 경로**(`cmd.exe`)는 존재 검사가 작업 디렉터리 기준으로 풀려 워크스페이스에 놓인 파일이
    // System32보다 먼저 뽑히므로 반드시 빠져야 한다. 공백이 섞인 값도 마찬가지다(sentinel을 잃지 않고
    // 다듬을 수 없어 버린다).
    for ([_]?[:0]const u8{ null, "", "cmd.exe", "..\\cmd.exe", "C:\\x\\cmd.exe \n", " C:\\x\\cmd.exe", "C:" }) |comspec| {
        const ps = interactiveShellCandidates(.windows, .powershell, comspec, &buf);
        try t.expectEqual(@as(usize, 3), ps.len);
        try t.expectEqualStrings(win_cmd, ps[ps.len - 1]);
        const cmd = interactiveShellCandidates(.windows, .cmd, comspec, &buf);
        try t.expectEqual(@as(usize, 1), cmd.len);
        try t.expectEqualStrings(win_cmd, cmd[0]);
    }
}

// 후보는 모두 **절대경로**여야 한다. 상대경로가 섞이면 spawn이 프로세스 cwd에 따라 다른 것을 실행한다.
test "interactiveShellCandidates: 모든 후보가 절대경로다" {
    var buf: [max_shell_candidates][:0]const u8 = undefined;
    for ([_]std.Target.Os.Tag{ .windows, .macos, .linux }) |os| {
        for ([_]WindowsShellKind{ .powershell, .cmd }) |kind| {
            for (interactiveShellCandidates(os, kind, "C:\\x\\cmd.exe", &buf)) |c| {
                try std.testing.expect(c.len > 0);
                const abs = if (os == .windows) std.fs.path.isAbsoluteWindows(c) else std.fs.path.isAbsolutePosix(c);
                try std.testing.expect(abs);
            }
        }
    }
}
