//! `maru ssh` 서브커맨드의 순수 로직 — 인자 파싱, 셸 스크립트, exec argv 조립.
//!
//! 무엇을 하나: `maru ssh <ssh args...>`는 원격에 maru terminfo(`xterm-maru`)를 먼저 심은 뒤
//! 평범한 `ssh`로 넘어간다(exec). 그러면 원격 tmux/vim이 maru 캡(특히 동기화 출력 Sync)을 인식해
//! tmux+SSH 레이아웃 플리커가 사라진다. 사용자의 평소 `ssh`는 건드리지 않는다 — `maru ssh`라고
//! 명시할 때만 동작하는 opt-in 래퍼다.
//!
//! 왜 이 형태인가(clean-room): 원격 전파의 요구사항은 단순하다 — "원격에 terminfo가 없으면 깨지니,
//! 세션 전에 원격에 설치하고, 못 하면 안전 폴백한다". 그 요구에서 직접 유도한 구성이다(아래
//! `remote_install` 주석에 세 단계 유도 근거). Ghostty `ghostty +ssh`(MIT)도 같은 문제를 비슷하게
//! 푸는 것을 동작 비교로 확인했지만, 셸 구절·idiom(`if/then/fi`·`$HOME`·`tic -o`·`env TERM=`)은 maru가
//! 독립 작성했다 — 레퍼런스 코드 표현 미복사(docs/project-rules.md, docs/references.md clean-room).
//!
//! 이 모듈은 std만 의존하는 순수 로직이라 단위 테스트로 동작을 못박는다. 실제 프로세스 exec(I/O)는
//! main.zig가 맡고, 원격 연결 검증은 opt-in `ssh localhost` smoke가 맡는다.
//!
//! 의도적으로 뺀 것(후속): 캐시 관리 서브커맨드(Ghostty `+ssh-cache` list/clear 대응 — 지금은 캐시
//! 파일을 지워 비운다). 호스트 설치 캐시·terminfo 소스 embed(자기완결)·단일 연결(ControlMaster)·원격
//! command 안전 처리(bootstrapEligible)는 했다.

const array_repeat = @import("array_repeat");

const std = @import("std");
const remote_shell = @import("../session/remote_shell.zig");
const ssh_resume = @import("ssh_resume.zig");
const builtin = @import("builtin");

extern "c" fn execv(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;

/// 원격에서 도는 terminfo 부트스트랩. `ssh`에 작은따옴표로 그대로 넘긴다(내부에 작은따옴표 없음).
/// 요구사항에서 직접 유도한 세 단계다: (1) `xterm-maru`가 이미 해석되면 더 할 일 없음(즉시 성공),
/// (2) 원격에 `tic`이 없으면 설치 불가이므로 실패시켜 호출 측이 안전 폴백하게 하고, (3) 아니면 로컬에서
/// 파이프된 terminfo 소스를 원격 사용자 디렉터리에 컴파일한다. `tic -o`는 대상 디렉터리를 알아서
/// 만들어 주므로 별도 `mkdir`가 필요 없다(실측 확인). `~` 대신 `$HOME`을 써 셸 의존을 줄인다. 베이스:
/// terminfo `tic`(공개 도구) 동작. Ghostty `ghostty +ssh`는 같은 목적의 동작 비교 참고일 뿐, 위 구절은
/// 요구사항에서 독립적으로 구성했다(코드 미복사 — docs/project-rules.md clean-room).
pub const remote_install =
    "if infocmp xterm-maru >/dev/null 2>&1; then exit 0; fi; " ++
    "command -v tic >/dev/null 2>&1 || exit 1; " ++
    "tic -x -o \"$HOME/.terminfo\" - 2>/dev/null";

/// xterm-maru terminfo 소스를 바이너리에 embed한다. 이게 핵심 — `maru ssh`가 **자기완결적**이 된다:
/// 예전엔 로컬 `infocmp -x xterm-maru`로 소스를 떠서(= `mise run install-terminfo`를 먼저 해야 함)
/// 원격에 파이프했지만, 이제 embed한 소스를 그대로 흘린다. 로컬 설치 없이도 원격 전파가 되고,
/// 로컬/원격 terminfo 버전이 항상 일치한다. 베이스: terminfo 소스 파일(공개 포맷). 단일 신원 출처는
/// `terminfo/maru.terminfo` 하나다(중복 없음).
pub const embedded_terminfo = @embedFile("maru_terminfo");

// 인라인 안전 가드: embed 소스를 `printf '%s' '<소스>'`로 single-quoted 셸 리터럴에 그대로 넣으므로,
// 소스에 작은따옴표가 생기면 셸 인용이 깨진다. 그때 빌드를 실패시켜(escape 추가하거나 따옴표 제거하라고)
// 런타임에 조용히 깨지는 걸 막는다.
comptime {
    @setEvalBranchQuota(embedded_terminfo.len + 100); // 소스 바이트 수만큼 comptime 루프 분기가 필요
    for (embedded_terminfo) |c| {
        // 이 문장은 **개발자에게 하는 말**이라 한국어로 둔다 — 계약 §7.1 이 영어로 고정한 것은
        // 사용자가 보는 CLI 출력이고, `@compileError` 는 빌드가 멈출 때 기여자가 읽는다.
        if (c == '\'') @compileError("terminfo/maru.terminfo에 작은따옴표(')가 생겼다 — maru ssh의 single-quoted 인라인이 깨진다. 따옴표를 빼거나 escape 로직을 추가하라.");
    }
}

/// embed한 terminfo 소스를 stdout으로 내보내는 셸 구절. `infocmp -x xterm-maru`(로컬 설치 의존)를 대체한다.
/// `printf '%s'`는 인자의 `%`·`\`를 해석하지 않아(format이 아니라 data) 소스의 `\E`·`%p1` 등이 그대로
/// 나간다. 소스를 single-quote로 감싸 셸 확장도 막는다(위 comptime 가드가 작은따옴표 부재를 보장).
const emit_terminfo = "printf '%s' '" ++ embedded_terminfo ++ "'";

/// ssh 값 옵션 letter set — 이 옵션 바로 다음 토큰은 옵션의 값이지 목적지가 아니다(ssh(1) 기준).
/// bootstrapEligible이 목적지(첫 비옵션 토큰)를 찾을 때 값 토큰을 건너뛰는 데 쓴다.
const ssh_value_opts = "bcDEeFIiJLlmOopQRSWw";

/// 설치 캐시 파일 경로 구절. 목적지(한 줄에 하나)를 기록해, 같은 목적지 재접속 시 설치를 건너뛴다.
/// `$XDG_CACHE_HOME` 우선, 없으면 `~/.cache`. 비우려면 이 파일을 지운다(아래 docs). 셸이 읽고 쓴다.
const cache_path = "${XDG_CACHE_HOME:-$HOME/.cache}/maru/ssh-terminfo-hosts";

/// notify 이후 foreground ssh가 정상 종료하거나 HUP/INT/TERM으로 끊겨도 `ssh-end`를 정확히 한 번 보내는 shell lifecycle.
/// signal trap과 EXIT trap이 경합하지 않도록 cleanup이 먼저 모든 trap을 해제한다. 정상 ssh exit code와 관례적 signal code를
/// 보존한다. 함수는 wrapper의 `notify`/`clear_notify` 정의 뒤에 붙는다.
///
/// **`end_notify`가 `cleanup_notify`에서 분리된 이유**: 재접속 루프(§`session_loop`)는 세션이 죽을 때마다
/// 통지를 걷어야 하는데, 그때는 **셸이 끝나면 안 된다**. 예전에는 걷는 일과 끝내는 일이 한 함수에 붙어
/// 있어서 루프에서 쓸 수 없었다 — 걷는 쪽만 떼어 두 호출자(루프·trap)가 같은 "정확히 한 번" 규율을 공유한다.
const notify_lifecycle =
    "remote_active=0; " ++
    "end_notify() { if [ \"$remote_active\" = 1 ]; then remote_active=0; clear_notify; fi; }; " ++
    "cleanup_notify() { rc=\"$1\"; trap - EXIT HUP INT TERM; end_notify; [ -z \"$rtok\" ] || { forget_place; unwatch_place; }; exit \"$rc\"; }; " ++
    "begin_notify() { remote_active=1; trap 'cleanup_notify $?' EXIT; trap 'cleanup_notify 129' HUP; trap 'cleanup_notify 130' INT; trap 'cleanup_notify 143' TERM; notify; }; ";

/// 세션 하나를 돌리고, **끊기면 다시 붙는** 루프. 전략 근거는 docs/ssh-integration.md §10.
///
/// 호출 규약: ssh 인자를 `"$@"`로 받고, 나머지는 스크립트 전역이 정한다 — `tv`(원격에 실을 TERM),
/// `nf`(1이면 OSC 통지), `cmode`(1=ControlMaster+Path, 2=Path만, 0=control socket 없음), `ka`(keepalive
/// `-o` 구절), `rcon`(1이면 재접속). **POSIX sh에 배열이 없어** ssh 인자만 위치 인자로 남기고 나머지를
/// 전역으로 뺐다 — 전역에 담으면 `-o ControlPath=$ctl`의 인용이 깨져(HOME에 공백이 있는 macOS 계정에서
/// 실제로 깨진다) 세 갈래를 `case`로 펼쳐 각 자리에서 `"$ctl"`을 인용한다.
///
/// **재시도 판정은 exit 255 하나다.** ssh(1)가 자기 오류(연결 실패·끊김)에 쓰는 코드이고, 원격 프로그램의
/// 종료 코드는 그대로 흘려보내야 한다 — 원격 셸의 `exit 3`을 끊김으로 읽으면 사용자가 끝낸 세션이 되살아난다.
///
/// **접속 자체가 안 되는 것과 끊긴 것을 시간으로 가른다.** 호스트 오타·방화벽이면 ssh가 곧바로 255로
/// 죽는데, 그것을 끊김으로 보면 **영원히 재시도한다**. 2초를 못 넘긴 세션이 3번 연속이면 포기한다
/// (`date +%s`가 없는 환경에서는 t0이 0이라 이 판정을 건너뛴다 — 그때는 사용자가 Ctrl-C로 끊는다).
/// **한 번이라도 2초를 넘긴 접속(`lived`)은 포기하지 않는다.** 주소가 맞는 것은 이미 증명됐고, 노트북을 열고 Wi-Fi가
/// 붙기까지 ssh는 「Network is unreachable」로 곧바로 죽는다. 그것까지 세면 1+2+4초 만에 끝난다(사용자 실측 2026-12-26).
/// 2초도 안 돼 끊긴 접속은 시간으로는 오타와 못 가른다. 그래서 감시 프로세스가 인증이 끝난 순간 남기는 표식(`was_up`)도 본다.
///
/// **시각은 숫자인지 검사하고 쓴다.** `date`가 숫자가 아닌 것을 내면(`+%s`를 모르는 구현이 인자를 그대로
/// 되돌리는 경우) `$((t1 - t0))`이 **문법 오류로 셸을 그 자리에서 죽인다** — 적대적 검증에서 실제로 그렇게
/// 죽었고, 증상은 "끊긴 직후 재접속도 못 하고 이상한 오류만 남는다"였다. `date`는 사용자 PATH에서 오므로
/// 그 출력은 우리가 정하는 값이 아니다. 숫자가 아니면 0으로 접어 시간 판정만 건너뛴다(재시도는 계속된다).
///
/// 백오프는 1→2→4→8→16→30초로 늘고 30초에서 멈춘다. 세션이 2초 넘게 살았으면 1초로 되돌린다 —
/// 자리를 옮기며 여러 번 끊기는 이동 중에 대기가 계속 길어지지 않게 한다.
const native_probe =
    "native_probe() { [ \"$nf\" = 1 ] && [ \"$elig\" = 1 ] && [ -n \"$lcp\" ] && [ -n \"$maru_self\" ] && [ -n \"$ctl\" ] || return 0; " ++
    "prep_dir=$(umask 077; mktemp -d \"${TMPDIR:-/tmp}/hook-remote-ready.XXXXXXXX\") || return 0; " ++
    "mkfifo \"$prep_dir/in\" || { rm -rf \"$prep_dir\"; return 0; }; " ++
    "env LC_MARU_PANE=\"$lcp\" LC_MARU_LOG_FORMAT=2 ssh $ka $lce -o ControlMaster=auto -o ControlPath=\"$ctl\" \"$@\" \"$prepare_cmd\" >\"$prep_dir/in\" 2>/dev/null & prep_pid=$!; " ++
    "cleanup_probe() { kill \"$prep_pid\" 2>/dev/null || :; wait \"$prep_pid\" 2>/dev/null || :; rm -rf \"$prep_dir\"; }; " ++
    "trap 'cleanup_probe; exit 129' HUP; trap 'cleanup_probe; exit 130' INT; trap 'cleanup_probe; exit 143' TERM; " ++
    "reply=$(\"$maru_self\" agent-hooks check-native <\"$prep_dir/in\" 2>/dev/null); rc=$?; " ++
    "cleanup_probe; trap - HUP INT TERM; [ \"$rc\" = 0 ] && [ \"$reply\" = native-ready ] && lcf=2; return 0; }; ";

/// 끊기기 전 자리로 돌아가기(docs/ssh-integration.md §11, 규칙은 ssh_resume.zig).
///
/// 전역: `rtok`=이 실행의 토큰(빈 값이면 기능 꺼짐), `rself`=maru 실행 파일, `rcmd`=재접속할 때 띄울 원격 명령.
///
/// - `watch_place` 는 세션마다 감시 프로세스를 뒤에 띄운다. 표준 입출력을 모두 끊어 사용자의 터미널을 건드리지 않는다.
/// - `has_place` 는 «서버에 자리를 적기 시작했다» 는 표식이 있을 때만 참이다. 표식이 없으면(기능을 못 쓰는 서버·
///   첫 접속이 안 된 호스트) 재접속은 이 기능이 생기기 전과 **똑같은 ssh** 다. 사용자의 ssh 설정에 RemoteCommand 가
///   있으면 명령을 덧붙일 수 없어(ssh 가 255 로 거절하고, 그러면 영영 못 붙는다) 그때도 원래대로 붙는다.
const resume_hooks =
    "wpid=; " ++
    "watch_place() { wpid=; [ -n \"$rtok\" ] && [ \"$rcon\" = 1 ] && [ \"$cmode\" != 0 ] && [ -t 0 ] || return 0; " ++
    "\"$rself\" " ++ ssh_resume.subcommand ++ " \"$ctl\" \"$dest\" \"$rtok\" \"$lcp\" </dev/null >/dev/null 2>&1 & wpid=$!; }; " ++
    "unwatch_place() { [ -n \"$wpid\" ] || return 0; kill \"$wpid\" 2>/dev/null; wait \"$wpid\" 2>/dev/null; wpid=; }; " ++
    "has_place() { [ -n \"$rtok\" ] && [ -e \"${ctl%/*}/" ++ ssh_resume.marker_prefix ++ "$rtok\" ] || return 1; " ++
    "ssh -G \"$@\" 2>/dev/null | grep -i '^remotecommand ' | grep -qvi ' none$' && return 1; return 0; }; " ++
    "was_up() { [ -n \"$rtok\" ] && [ -e \"${ctl%/*}/" ++ ssh_resume.marker_prefix ++ "$rtok" ++ ssh_resume.attached_suffix ++ "\" ]; }; " ++
    "forget_place() { [ -z \"$rtok\" ] || rm -f \"${ctl%/*}/" ++ ssh_resume.marker_prefix ++ "$rtok\" \"${ctl%/*}/" ++ ssh_resume.marker_prefix ++ "$rtok" ++ ssh_resume.attached_suffix ++ "\"; }; ";

const session_loop =
    // 대기: bash(= macOS의 `/bin/sh`)이고 stdin이 tty면 `read -t`로 기다려 **Enter로 즉시 건너뛸 수 있게**
    // 한다. dash 등 `read -t`가 없는 셸에서는 `sleep`으로 같은 시간을 기다린다(기능 축소일 뿐 동작은 같다).
    // tty가 아니면(파이프) `read`가 즉시 EOF로 돌아와 대기가 사라지므로 그 경우도 `sleep`으로 보낸다.
    "wait_retry() { if [ -n \"$BASH_VERSION\" ] && [ -t 0 ]; then read -t \"$1\" -r _skip 2>/dev/null || :; else sleep \"$1\"; fi; }; " ++
    native_probe ++
    resume_hooks ++
    // ssh 한 번. 평소에는 `once "$@"`, 자리로 돌아갈 때는 앞에 `-t`, 뒤에 원격 명령을 붙여 부른다.
    "once() { case \"$cmode\" in " ++
    "1) env TERM=\"$tv\" COLORTERM=truecolor LC_MARU_PANE=\"$lcp\" LC_MARU_LOG_FORMAT=\"$lcf\" ssh $ka -o SendEnv=COLORTERM $lce -o ControlMaster=auto -o ControlPath=\"$ctl\" \"$@\" ;; " ++
    "2) env TERM=\"$tv\" COLORTERM=truecolor LC_MARU_PANE=\"$lcp\" LC_MARU_LOG_FORMAT=\"$lcf\" ssh $ka -o SendEnv=COLORTERM $lce -o ControlPath=\"$ctl\" \"$@\" ;; " ++
    "*) env TERM=\"$tv\" COLORTERM=truecolor LC_MARU_PANE=\"$lcp\" LC_MARU_LOG_FORMAT=\"$lcf\" ssh $ka -o SendEnv=COLORTERM $lce \"$@\" ;; " ++
    "esac; }; " ++
    "run() { native_probe \"$@\"; attempt=1; delay=1; short=0; lived=0; while :; do " ++
    "[ \"$nf\" = 1 ] && begin_notify; " ++
    "t0=$(date +%s 2>/dev/null || printf 0); case \"$t0\" in ''|*[!0-9]*) t0=0 ;; esac; " ++
    "watch_place; " ++
    "if [ \"$attempt\" -gt 1 ] && has_place \"$@\"; then once -t \"$@\" \"$rcmd\"; else once \"$@\"; fi; " ++
    "rc=$?; unwatch_place; end_notify; " ++
    "[ \"$rc\" = 255 ] && [ \"$rcon\" = 1 ] || forget_place; " ++
    "[ \"$rcon\" = 1 ] || return \"$rc\"; " ++
    "[ \"$rc\" = 255 ] || return \"$rc\"; " ++
    // **끊긴 자리에서 입력 모드를 되돌린다.** 여기까지 왔다는 것은 링크가 비정상으로 죽었다는 뜻이고
    // (255), 그러면 원격 TUI(claude/codex/vim/tmux)는 자기가 켠 모드를 **끄는 시퀀스를 못 보낸 채**
    // 사라진다. 로컬 터미널은 그 모드를 그대로 들고 있으므로, 이어서 붙는 새 셸에 마우스 리포트가
    // **입력으로** 쏟아진다 — 사용자 실측: `ESC[<0;126;59M` 의 `ESC[<` 를 zle 이 삼키고 `0;126;59M`
    // 만 글자로 남았는데, 셸에서 `;` 가 명령 구분자라 `zsh: command not found: 0` `126` `59M0` …
    // 가 줄줄이 실행됐다.
    //
    // **셸 통합의 `_maru_reset_input_modes` 로는 못 막는다.** 그 훅은 매 프롬프트에서 같은 일을
    // 하지만 **maru 의 셸 통합이 깔린 셸에서만** 돌고, `maru ssh` 가 원격에 설치하는 것은
    // **terminfo 하나뿐**이다(`remote_install`). TUI 가 죽는 자리는 정확히 그 원격이다 — 완화
    // 장치가 있는 곳과 필요한 곳이 어긋나 있었다.
    //
    // 그래서 **래퍼가 직접 보낸다.** 원격에 무엇이 깔렸는지와 무관해지고, 안내 문구도 정리된
    // 터미널 위에 찍힌다. 포기 경로(`short >= 3`)보다 **앞**에 두어 되살리기를 포기하고 로컬
    // 셸로 돌아갈 때도 모드가 남지 않게 한다.
    //
    // 끄는 것: focus(1004) · mouse(1000/1002/1003) · SGR 인코딩(1006) · 붙여넣기 래핑(2004) ·
    // app cursor(1) · kitty keyboard 스택(16 회 pop — 빈 스택 pop 은 no-op).
    // 훅은 2004·1 을 **일부러 뺐다**("zle 이 매 줄 직접 켜고 끈다"). 그 보장은 maru 통합이 있는
    // 셸의 이야기이고, 여기서 이어 주는 것은 **그 보장이 없는 원격 셸**이라 함께 끈다(사용자 결정).
    //
    // **화면은 안 건드린다.** alternate screen 종료·DECSTBM 리셋은 커서를 옮기고 보이던 내용을
    // 바꾼다 — 그 결정은 이 절과 별개다(docs/ssh-integration.md §10.7).
    "printf '\\033[?1004l\\033[?1000l\\033[?1002l\\033[?1003l\\033[?1006l\\033[?2004l\\033[?1l\\033[<16u'; " ++
    "t1=$(date +%s 2>/dev/null || printf 0); case \"$t1\" in ''|*[!0-9]*) t1=0 ;; esac; " ++
    "if [ \"$t0\" != 0 ] && [ \"$t1\" != 0 ] && [ $((t1 - t0)) -lt 2 ]; then short=$((short + 1)); else short=0; delay=1; lived=1; fi; " ++
    "if [ \"$lived\" = 0 ] && [ \"$short\" -ge 3 ] && ! was_up; then printf 'maru ssh: cannot reach %s -- giving up after %s attempts\\n' \"$dest\" \"$attempt\" >&2; forget_place; return \"$rc\"; fi; " ++
    "printf 'maru ssh: connection to %s lost (ssh exit 255)\\n' \"$dest\" >&2; " ++
    "printf 'maru ssh: reconnecting in %ss (attempt %s) -- Enter: now, Ctrl-C: cancel\\n' \"$delay\" \"$attempt\" >&2; " ++
    "wait_retry \"$delay\"; " ++
    "delay=$((delay * 2)); [ \"$delay\" -gt 30 ] && delay=30; " ++
    "attempt=$((attempt + 1)); " ++
    "done; }; ";

/// 전체 래퍼 스크립트(`/bin/sh -c <script> sh <elig> <dest> <ctl> <ssh args...>`로 실행). `$1`=bootstrap
/// 적격 플래그("1"/"0"), `$2`=목적지(캐시 키), `$3`=control socket 경로(빈 문자열이면 미사용), 나머지
/// `"$@"`=ssh 인자. `$ctl`이 있으면 디렉터리를 만들고(`mkdir -p`) ssh `ControlPath`로 쓴다 — 드롭 파일
/// 업로드가 이 socket으로 가는 사이드채널(docs/ssh-integration.md §4)의 토대다.
///
/// 또한 control socket이 살아있는 maru 경로(캐시 hit·부트스트랩 성공) 직전에 `notify`가 OSC 5379
/// `ssh;<dest>`를 emit해(tmux 안이면 `$TMUX` 감지 후 DCS passthrough로 감쌈) Maru에 "이 세션은 maru ssh
/// 원격, 목적지=dest"임을 알린다 — Maru가 dest로 control socket 경로를 계산해 드롭 업로드 대상으로 쓴다
/// (docs/ssh-integration.md §4, 2단계). ssh가 끝나면 `clear_notify`가 `ssh-end`를 emit하고 원래 exit code를
/// 보존해 로컬 shell의 drop이 끝난 원격 destination을 재사용하지 않게 한다. ctl 없는 폴백 경로는 socket이 없어 통지하지 않는다.
///
/// **캐시 hit**(이 목적지에 이미 설치 기록 있음): bootstrap을 통째로 건너뛰되, `$ctl`이 있으면
/// `ControlMaster=auto`로 **control socket을 유지하며** `TERM=xterm-maru`로 exec한다(이전엔 캐시 hit
/// 경로에 socket이 없어 재접속 세션엔 사이드채널이 없었다). 매 접속 설치 round-trip은 그대로 없앤다
/// (Ghostty `+ssh-cache`식). 캐시는 셸이 grep으로 읽는다.
///
/// 캐시 miss + 적격("$1"=1: 원격 command 없는 순수 세션): **ControlMaster 단일 연결** 안에서 embed한
/// terminfo 소스를 원격에 심고 같은 연결로 세션을 exec한다 — 부트스트랩 ssh가 master가 되고 세션 ssh가
/// 그 소켓을 재사용해 **인증이 한 번**만 일어난다(리뷰 #3). 설치 **성공 시 목적지를 캐시에 기록**하고
/// `TERM=xterm-maru`, 실패 시 `xterm-256color` 폴백.
///
/// 부적격("$1"=0: 원격 command가 붙었거나 파싱 불확실)이면 bootstrap을 건너뛰고 `xterm-256color`로
/// 그냥 exec한다 — 사용자 command가 두 번 실행되는 위험(리뷰 #2)을 피한다.
///
/// TERM은 `env`로 실어 보낸다 — `-o SetEnv`는 OpenSSH 7.8+ 전용 회귀(리뷰 #4)라 안 쓴다.
///
/// **COLORTERM 은 `-o SendEnv=COLORTERM` 으로 보낸다.** ssh 가 원격에 전달하는 환경변수는 `TERM` 뿐이라
/// `env` 로 세운 값은 로컬 ssh 프로세스에만 남는다. 그래서 terminfo 를 읽지 않고 `TERM` 문자열 패턴과
/// `COLORTERM` 만 보는 앱(Node 계열 다수)이 `xterm-maru` 를 모르는 이름으로 취급해 **16색으로 떨어졌다**.
/// tmux 안에서는 tmux 가 자기 `screen-256color` 를 세워 256색으로 승격되므로 "tmux 밖에서만 색이 죽는"
/// 증상이었다(사용자 보고 2026-08-18).
///
/// **왜 SetEnv 가 아니라 SendEnv 인가**(적대적 검증 2026-08-18, `ssh -G` 실측):
///  - `SetEnv` 는 first-wins 다. 커맨드라인에 하나 주면 사용자 `~/.ssh/config` 의 `SetEnv` 가 **통째로
///    사라진다**(`SetEnv FOO=bar` + `-o SetEnv=COLORTERM=truecolor` → `setenv COLORTERM` 만 남았다).
///    `-o SetEnv` 를 두 번 줘도 첫 것만 산다.
///  - `SendEnv` 는 목록에 **누적**되고(`sendenv COLORTERM` + 사용자 `sendenv LANG` 공존) 사용자 `SetEnv` 도
///    건드리지 않는다. 게다가 OpenSSH 3.9 부터 있어 **버전 프리플라이트가 불필요**하다(SetEnv 는 7.8+ 라
///    구버전에서 연결이 깨져 `-V` 선검증이 필요했다).
///  - 보낼 값은 `env COLORTERM=truecolor` 로 명시한다 — SendEnv 는 *로컬 환경의 값*을 보내므로, 로컬에
///    그 값이 있다고 가정하지 않는다.
///
/// **서버 협조에 달린 보조 수단이다.** sshd 가 `AcceptEnv` 로 허용하지 않으면 조용히 버려진다(배포판
/// 기본값은 대개 `LANG LC_*`). 허용하는 호스트에서는 원격 셸 실행 방식을 건드리지 않고 색이 돌아오고,
/// 아닌 호스트에서는 지금과 같다.
pub const wrapper_script =
    "elig=\"$1\"; dest=\"$2\"; ctl=\"$3\"; alive=\"$4\"; amax=\"$5\"; rcon=\"$6\"; lcp=\"$7\"; maru_self=\"$8\"; prepare_cmd=\"$9\"; rtok=\"${10}\"; rself=\"${11}\"; rcmd=\"${12}\"; lcf=1; shift 12; cache=\"" ++ cache_path ++ "\"; " ++
    // 원격 pane 신원(계획 RA2). **조립은 Zig 가 했다** — 셸에서 이어 붙이면 «훅이 쓰는 이름 ≠ maru 가
    // 읽는 이름» 이 조용히 성립한다(계약 §4). 값이 없으면 옵션을 **아예 안 붙인다**: 항상 붙이면
    // 사용자 `~/.ssh/config` 의 `SendEnv` 목록에 빈 이름이 끼어 든다(keepalive 가 0 일 때와 같은 규율).
    // ⚠️ **nonce 가 없어도 `SendEnv` 는 항상 붙인다.** 예전에는 값이 있을 때만 붙였는데, 그러면
    // **ControlMaster 를 만든 첫 호출**이 그 옵션 없이 뜨는 경우가 생긴다(maru 밖 터미널에서 친
    // `maru ssh`). 그 마스터는 `ControlPersist` 동안 살아 있고, 그 뒤에 열린 **maru pane 이 그것을
    // 재사용하면 자기 값을 조용히 잃는다** — 훅은 빈 nonce 를 보고 그냥 나가므로 이벤트가 0 이고,
    // 화면에도 로그에도 아무것도 안 남는다(2026-08-30 실서버 실측으로 재현했다: 마스터를 SendEnv
    // 없이 띄우면 이후 세션의 값이 빈 채로 도착한다).
    //
    // 빈 값을 보내는 것은 무해하다 — 원격 훅의 첫 가드가 빈 nonce 를 거른다. 서버가 `LC_*` 를 안
    // 받으면 그때도 무해하다(그 옵션은 그냥 무시된다).
    "lce=\"-o SendEnv=LC_MARU_PANE -o SendEnv=LC_MARU_LOG_FORMAT\"; " ++
    "[ -n \"$ctl\" ] && mkdir -p \"${ctl%/*}\" 2>/dev/null; " ++
    // keepalive는 **값이 0이면 아예 안 붙인다**. ssh는 커맨드라인 `-o`가 설정 파일보다 우선이라, 항상
    // 붙이면 사용자가 `~/.ssh/config`에 적어 둔 ServerAlive* 를 말없이 덮는다(`ssh -G` 실측 규칙과 같은 결).
    // `$ka`만 인용 없이 확장하는 것은 의도다 — 두 `-o` 쌍으로 **단어 분리**되어야 하고, 값은 config가
    // 정수 범위로 검증해 넣으므로 분리로 깨질 글자가 들어올 수 없다.
    "ka=\"\"; [ \"$alive\" != 0 ] && ka=\"-o ServerAliveInterval=$alive -o ServerAliveCountMax=$amax\"; " ++
    // 원격 command가 붙은 호출(`maru ssh host ls`)은 **재접속 대상이 아니다**. 그 명령을 자동으로 다시
    // 실행하면 부작용 있는 명령이 두 번 도는데, 사용자가 요청한 것은 한 번이다. 대화형 세션만 다시 붙는다.
    "[ \"$elig\" = 1 ] || rcon=0; [ \"$rcon\" = 1 ] || rtok=; " ++
    // notify: maru exec 직전 OSC 5379(ssh;<dest>)로 원격 세션을 Maru에 알린다. tmux 안($TMUX)이면 DCS
    // passthrough(ESC P tmux; <inner의 ESC를 doubled> ESC \\)로 감싸 tmux를 통과시킨다. raw inner는
    // ESC ] 5379 ; ssh ; <dest> BEL. dest는 printf '%s'라 format 해석 없이 그대로 들어간다.
    "notify() { if [ -n \"$TMUX\" ]; then printf '\\033Ptmux;\\033\\033]5379;ssh;%s\\007\\033\\\\' \"$dest\"; else printf '\\033]5379;ssh;%s\\007' \"$dest\"; fi; }; " ++
    "clear_notify() { if [ -n \"$TMUX\" ]; then printf '\\033Ptmux;\\033\\033]5379;ssh-end\\007\\033\\\\'; else printf '\\033]5379;ssh-end\\007'; fi; }; " ++
    notify_lifecycle ++
    session_loop ++
    "if [ -n \"$dest\" ] && grep -qxF \"$dest\" \"$cache\" 2>/dev/null; then " ++
    "tv=xterm-maru; if [ -n \"$ctl\" ]; then nf=1; cmode=1; else nf=0; cmode=0; fi; run \"$@\"; exit $?; fi; " ++
    "if [ \"$elig\" = 1 ] && [ -n \"$ctl\" ]; then " ++
    "if " ++ emit_terminfo ++ " | ssh -o ControlMaster=auto -o ControlPath=\"$ctl\" -o ControlPersist=10 \"$@\" '" ++ remote_install ++ "' >/dev/null 2>&1; then " ++
    "[ -n \"$dest\" ] && { mkdir -p \"${cache%/*}\" 2>/dev/null; printf '%s\\n' \"$dest\" >> \"$cache\" 2>/dev/null; }; " ++
    "tv=xterm-maru; nf=1; cmode=1; run \"$@\"; exit $?; " ++
    "else tv=xterm-256color; nf=0; cmode=2; run \"$@\"; exit $?; fi; " ++
    "fi; " ++
    "tv=xterm-256color; nf=0; cmode=0; run \"$@\"; exit $?";

/// 설치만 하고 세션은 띄우지 않는 안전 primitive(= 문서의 수동 한 줄을 자동화). `ssh localhost` smoke의
/// 대상이자, ssh 가로채기 싫은 사용자의 강제 설치 경로다 — wrapper와 달리 **캐시를 읽지 않고 항상
/// 설치**한다(스테일 캐시 복구용). `$1`=적격 플래그(원격 command 붙으면 에러), `$2`=목적지. 설치 성공 시
/// 목적지를 캐시에 기록한다(중복 없이).
pub const terminfo_only_script =
    // ctl($3)·keepalive($4·$5)·재접속($6)은 안 쓰지만(설치만 하고 세션을 안 띄움) buildArgv가 항상
    // 같은 자리에 넣으므로 자리를 맞춰 shift 12 한다(RA2 가 $7 = 원격 pane 신원을, §11 이 $10~$12 를 더했다).
    "elig=\"$1\"; dest=\"$2\"; shift 12; cache=\"" ++ cache_path ++ "\"; " ++
    "[ \"$elig\" = 1 ] || { echo 'maru ssh --terminfo-only: specify only the destination (no remote command)' >&2; exit 2; }; " ++
    emit_terminfo ++ " | ssh \"$@\" '" ++ remote_install ++ "'; rc=$?; " ++
    "[ \"$rc\" = 0 ] && [ -n \"$dest\" ] && { grep -qxF \"$dest\" \"$cache\" 2>/dev/null || { mkdir -p \"${cache%/*}\" 2>/dev/null; printf '%s\\n' \"$dest\" >> \"$cache\" 2>/dev/null; }; }; " ++
    "exit \"$rc\"";

/// 결정론적 control socket 경로. `maru ssh`(이 모듈)와 로컬 Maru 앱(후속 "원격 인식" 단계)이 **같은
/// 규약으로 같은 경로를 도출**해야 OSC 통지 없이도 Maru가 socket을 찾을 수 있다. 그래서 순수 함수로
/// 두고 양쪽이 공유한다. 경로 = `<home>/.cache/maru/ctl-<dest 해시 hex>`. 설계 근거는
/// docs/ssh-integration.md §4(접속 방식 maru ssh 전용·결정론적 해시 경로, 사용자 결정 2026-06-21).
///
/// 해시는 dest 문자열의 Wyhash다 — 암호 용도가 아니라 **목적지별 유일 경로**가 목적이고(같은 host
/// 재접속은 같은 master를 공유), control socket은 세션 동안만 사는 일시 파일이라 빌드 간 영구 안정성은
/// 필요 없다(maru ssh와 Maru 앱은 같은 빌드의 같은 함수를 쓰므로 한 세션 안에서는 항상 일치한다).
/// unix domain socket 경로는 `sun_path` 길이 제한(macOS 104바이트, NUL 포함)이 있어 103자를 넘으면
/// `error.ControlPathTooLong`을 돌려준다 — 호출 측은 그때 control socket 없이 폴백한다.
pub const ControlPathError = error{ControlPathTooLong} || std.mem.Allocator.Error;

pub fn controlSocketPath(allocator: std.mem.Allocator, home: []const u8, dest: []const u8) ControlPathError![]u8 {
    // home 끝의 '/'는 떼어 `//` 중복을 막는다("/"가 home이면 base가 빈 문자열이 되어 `/.cache/...`가 됨).
    const base = std.mem.trimEnd(u8, home, "/");
    const hash = std.hash.Wyhash.hash(0, dest);
    const path = try std.fmt.allocPrint(allocator, "{s}/.cache/maru/ctl-{x}", .{ base, hash });
    if (path.len > 103) {
        allocator.free(path);
        return error.ControlPathTooLong;
    }
    return path;
}

/// 드롭 업로드 파일 크기 상한(사용자 결정 2026-06-21: 16MB, OSC 52 클립보드와 동일). 넘으면 업로드하지
/// 않는다 — 느린 ssh 링크에서 거대 파일 전송으로 세션이 멎는 걸 막는다. 실제 크기 검사는 실행 측(3b).
pub const max_upload_bytes: usize = 16 * 1024 * 1024;

/// 드롭된 로컬 파일 경로에서 원격에 쓸 안전한 파일명을 만든다(호출자 소유). basename만 취하고(경로
/// 구분자 제거), 영숫자·`.`·`-`·`_`만 남기고 나머지는 `_`로 바꾼다 — 셸 구절(uploadShellCommand)의
/// 큰따옴표 안에 그대로 들어가도 안전하고(`$`·백틱·공백·`;` 등 차단) 원격에서 예측 가능한 이름이 된다.
/// 선두 '.'(숨김 파일·`..` 경로 탈출)도 '_'로 바꾼다. 정제 후 비면 "drop"을 쓴다(충돌 회피 접두는 3b).
pub fn sanitizeDropFilename(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const base = std.fs.path.basename(path);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (base) |c| {
        const safe = std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == '_';
        try out.append(allocator, if (safe) c else '_');
    }
    if (out.items.len > 0 and out.items[0] == '.') out.items[0] = '_'; // 선두 '.' = 숨김/'..' 탈출 차단
    if (out.items.len == 0) {
        out.deinit(allocator);
        return allocator.dupe(u8, "drop");
    }
    return out.toOwnedSlice(allocator);
}

/// 원격에서 드롭 파일을 받는 셸 구절(호출자 소유). `ssh -S <ctl> <dest> '<이 구절>'`로 실행하고 파일
/// 바이트를 stdin으로 흘리면, 원격이 저장 디렉터리를 만들고 stdin을 그 파일로 받은 뒤 **원격 절대경로를
/// stdout으로 돌려준다** — 로컬은 그 절대경로를 받아 메인 PTY로 paste한다(원격 $HOME을 로컬이 모르므로
/// 원격이 알려준다). `remote_name`은 sanitizeDropFilename으로 정제돼 큰따옴표 안에서 안전하다.
///
/// 업로드 전에 7일 지난 파일을 정리한다(`find -mtime +7 -delete`) — 저장 디렉터리가 paste/drop마다 무한
/// 누적되는 걸 막는 보존 정책(사용자 결정 2026-06-21, 7일). maru가 만든 dropped/만 건드리고, 진행 중
/// 파일(7일 이내)은 남기며, find 실패는 무시한다(업로드 자체는 계속). dropped/는 디렉터리당 1회 mkdir.
/// 드롭 수신 **스크립트**(상수). `$1` = 정규화한 파일명(`sanitizeDropFilename`).
///
/// ⚠️ **작은따옴표를 쓰지 않는다.** 이 문자열 전체가 다시 작은따옴표로 감싸이므로(아래), 안에 `'` 가
/// 있으면 토큰마다 `'\''` 가 붙어 읽을 수 없게 된다. `printf "%s"` 로 충분하다.
///
/// **PATH 처방은 안 붙인다** — `mkdir`·`find`·`cat`·`printf` 는 어느 원격에서나 기본 PATH 에 있다.
/// 처방은 「사용자가 깐 실행 파일을 찾아야 하는」 자리(원격 git·원격 maru)만의 것이다.
const upload_script =
    "d=\"$HOME/.cache/maru/dropped\"; mkdir -p \"$d\" && find \"$d\" -type f -mtime +7 -delete 2>/dev/null; " ++
    "cat > \"$d/$1\" && printf \"%s\" \"$d/$1\"";

/// ⚠️ **원격 로그인 셸이 POSIX 셸이라는 보장이 없다.** 예전에는 위 스크립트를 그대로 넘겼는데,
/// csh/tcsh 는 `d="…"` 를 **명령으로** 읽어 `Command not found` 를 내고 뒤이어 `$d` 가 정의되지 않아
/// 업로드가 통째로 실패했다(실측 2026-09-01). 껍데기·인용 규율은
/// [session/remote_shell.zig](../session/remote_shell.zig) 하나가 소유한다.
pub fn uploadShellCommand(allocator: std.mem.Allocator, remote_name: []const u8) ![]u8 {
    return remote_shell.wrapAlloc(allocator, upload_script, &.{remote_name});
}

pub const ParseError = error{MissingDestination};

pub const Parsed = struct {
    /// `--terminfo-only`가 주어지면 설치만 하고 세션을 안 띄운다.
    terminfo_only: bool,
    /// ssh에 verbatim으로 넘길 인자들(목적지 포함). 비면 안 된다.
    ssh_args: []const []const u8,
};

/// `maru ssh` 뒤의 인자들을 파싱한다. 첫 인자가 `--terminfo-only`면 소비하고 플래그를 켠다. 남은
/// 인자가 없으면(목적지 없음) error. ssh 옵션 자체는 파싱하지 않는다 — 전부 ssh에 그대로 넘긴다.
pub fn parse(args: []const []const u8) ParseError!Parsed {
    var rest = args;
    var terminfo_only = false;
    if (rest.len > 0 and std.mem.eql(u8, rest[0], "--terminfo-only")) {
        terminfo_only = true;
        rest = rest[1..];
    }
    if (rest.len == 0) return error.MissingDestination;
    return .{ .terminfo_only = terminfo_only, .ssh_args = rest };
}

/// 모드에 맞는 셸 스크립트를 고른다.
pub fn scriptFor(terminfo_only: bool) []const u8 {
    return if (terminfo_only) terminfo_only_script else wrapper_script;
}

/// ssh 인자에 **원격 command가 없는지**(= bootstrap을 붙여도 안전한지) 판정한다. `maru ssh host`처럼
/// 순수 세션이면 true. `maru ssh host ls`처럼 command가 있으면 false — 그 경우 bootstrap 스크립트를
/// `"$@"`에 덧붙이면 ssh가 사용자 command 뒤에 설치 스크립트를 이어 붙여 (1) 설치가 안 되고 (2) 사용자
/// command가 부트스트랩과 세션에서 두 번 실행되는 위험이 있다(리뷰 #2). 그래서 command가 있으면
/// bootstrap을 건너뛴다. 파싱이 불확실하면(목적지를 못 찾으면) 보수적으로 false → 건너뜀(안전). 판정:
/// 목적지 = 첫 비옵션 토큰, 값 받는 옵션(ssh_value_opts)의 값 토큰은 건너뛴다; 목적지가 마지막이면
/// command 없음. 베이스: ssh(1) 옵션 문법. 틀려도 실패 모드는 "bootstrap skip → 평범한 ssh"라 안전하다.
pub fn bootstrapEligible(ssh_args: []const []const u8) bool {
    const di = destinationIndex(ssh_args) orelse return false; // 목적지 못 찾으면 보수적 skip
    return di == ssh_args.len - 1; // 목적지가 마지막 토큰 = 뒤에 원격 command 없음
}

/// ssh 인자에서 목적지(첫 비옵션 토큰)의 인덱스를 찾는다. 값 받는 옵션(ssh_value_opts)의 값 토큰은
/// 건너뛴다. 옵션만 있고 목적지가 없으면 null. bootstrapEligible과 destination이 공유하는 파서다.
pub fn destinationIndex(ssh_args: []const []const u8) ?usize {
    var i: usize = 0;
    while (i < ssh_args.len) {
        const arg = ssh_args[i];
        if (arg.len >= 2 and arg[0] == '-') {
            if (arg.len == 2 and std.mem.indexOfScalar(u8, ssh_value_opts, arg[1]) != null) {
                i += 2; // 값 받는 옵션(예: `-p 2222`) → 다음 토큰은 값
            } else {
                i += 1; // 부울 플래그·붙은 값(`-p2222`)·결합 플래그(`-tt`)는 한 토큰으로
            }
        } else {
            return i; // 첫 비옵션 토큰 = 목적지
        }
    }
    return null; // 목적지 없음(옵션만)
}

/// ssh 목적지 문자열(예: `user@host`, `host`). 설치 캐시의 **키**로 쓴다 — 이 목적지에 terminfo를
/// 설치했으면 다음 접속에서 bootstrap을 건너뛴다. 못 찾으면 null(그땐 캐시 안 함).
pub fn destination(ssh_args: []const []const u8) ?[]const u8 {
    return if (destinationIndex(ssh_args)) |i| ssh_args[i] else null;
}

/// 세션 수명 정책 — config `ssh.*`(theme.SshConfig)에서 온다. 기본값은 **그 스키마의 기본값과 같아야
/// 한다**: config를 못 읽는 경로(로드 실패)도 같은 동작을 내야 "설정을 안 건드렸는데 왜 다르지"가 안 생긴다.
/// The GUI version is a capability, not a snapshot of mutable user settings.
pub fn canPrepareNative(gui_version: ?[]const u8, nonce: ?[]const u8, hooks_enabled: bool) bool {
    const version = gui_version orelse return false;
    const pane = nonce orelse return false;
    return hooks_enabled and pane.len != 0 and std.mem.eql(u8, version, "3");
}

pub const SessionOpts = struct {
    /// `ServerAliveInterval` 초. **0이면 `-o`를 아예 안 붙인다**(사용자 `~/.ssh/config` 존중).
    server_alive_interval: u32 = 15,
    /// `ServerAliveCountMax`. interval이 0이면 안 쓰인다.
    server_alive_count_max: u32 = 3,
    /// 끊겼을 때(ssh exit 255) 자동으로 다시 붙을지.
    reconnect: bool = true,
    /// 원격에 실어 보낼 pane 신원(`LC_MARU_PANE`). **`agent_hook_command.formatRemotePaneNonce` 가
    /// 만든 값만 넣는다** — 조립을 두 곳에 두지 않는다(계약 §4). `null`이면 `SendEnv` 옵션을 아예
    /// 안 붙인다(계획 RA2).
    remote_pane_nonce: ?[]const u8 = null,
    /// Only a new GUI runtime that can consume mixed wire supplies this CLI.
    remote_native_cli: ?[]const u8 = null,
    /// 재접속할 때 끊기기 전 자리로 돌아갈 재료(§11). null 이면 새 셸로 다시 붙는다.
    place: ?Place = null,
};

/// 셋이 함께 있거나 함께 없다. 하나만 비면 래퍼가 반쯤 켜진 상태로 돌기 때문에 한 값으로 묶는다.
pub const Place = struct {
    token: []const u8,
    /// 감시를 띄울 maru 실행 파일의 절대 경로.
    self_path: []const u8,
    /// `ssh_resume.commandAlloc(.resume)` 이 만든 원격 명령.
    command: []const u8,
};

/// `buildArgv`가 숫자 옵션을 십진 문자열로 찍는 자리. **호출자가 소유**한다 — 반환 argv가 이 버퍼를
/// 빌려 가리키므로 `execve`까지 살아 있어야 한다. allocator로 찍지 않는 이유는 반환 slice의 다른 요소가
/// 전부 빌린 것이라(스크립트 상수·리터럴·`ssh_args`), 소유가 하나만 섞이면 free 규약이 갈리기 때문이다.
pub const ArgvScratch = struct {
    alive: [12]u8 = undefined,
    amax: [12]u8 = undefined,
};

/// `/bin/sh -c <script> sh <elig> <dest> <ctl> <alive> <amax> <rcon> <ssh args...>` 형태의 argv를 만든다.
/// `sh`는 `$0`, `$1`=bootstrap 적격 플래그("1"/"0"), `$2`=목적지(캐시 키, 없으면 빈 문자열), `$3`=control
/// socket 경로(빈 문자열이면 미사용 → 스크립트가 control socket 없이 폴백), `$4`=`ServerAliveInterval`
/// ("0"이면 keepalive 미사용), `$5`=`ServerAliveCountMax`, `$6`=재접속 플래그("1"/"0"), 그 뒤 ssh_args가
/// `"$@"`로 들어간다. `ctl`·`scratch`는 caller가 소유·수명 관리하고 여기선 빌려 가리킨다(반환 slice의 다른
/// 요소도 script 상수·리터럴·ssh_args를 빌린다 — 복사 아님). 반환 slice는 caller가 free한다.
pub fn buildArgv(
    allocator: std.mem.Allocator,
    parsed: Parsed,
    ctl: []const u8,
    opts: SessionOpts,
    scratch: *ArgvScratch,
) ![]const []const u8 {
    // u32의 십진 표현은 최대 10자리라 12바이트 버퍼를 넘길 수 없다 — 넘치면 그것은 버퍼 크기를 잘못
    // 잡은 프로그래밍 오류이지 런타임 조건이 아니다.
    const alive = std.fmt.bufPrint(&scratch.alive, "{d}", .{opts.server_alive_interval}) catch unreachable;
    const amax = std.fmt.bufPrint(&scratch.amax, "{d}", .{opts.server_alive_count_max}) catch unreachable;
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(allocator);
    try list.append(allocator, "/bin/sh");
    try list.append(allocator, "-c");
    try list.append(allocator, scriptFor(parsed.terminfo_only));
    try list.append(allocator, "sh"); // $0
    try list.append(allocator, if (bootstrapEligible(parsed.ssh_args)) "1" else "0"); // $1 = bootstrap 적격
    try list.append(allocator, destination(parsed.ssh_args) orelse ""); // $2 = 목적지(캐시 키)
    try list.append(allocator, ctl); // $3 = control socket 경로(빈 문자열이면 미사용)
    try list.append(allocator, alive); // $4 = ServerAliveInterval("0"=미사용)
    try list.append(allocator, amax); // $5 = ServerAliveCountMax
    try list.append(allocator, if (opts.reconnect) "1" else "0"); // $6 = 재접속 플래그
    // $7 = 원격 pane 신원(빈 문자열이면 `SendEnv` 를 안 붙인다 — keepalive 0 과 같은 규율).
    try list.append(allocator, opts.remote_pane_nonce orelse "");
    try list.append(allocator, opts.remote_native_cli orelse "");
    try list.append(allocator, @import("agent_hooks.zig").native_prepare_command);
    // $10~$12 = 자리로 돌아가기(§11). 기능이 꺼졌거나 control socket 이 없으면 모두 빈 값이다. 감시가 그 소켓으로 간다.
    const place: Place = if (ctl.len > 0) opts.place orelse .{ .token = "", .self_path = "", .command = "" } else .{ .token = "", .self_path = "", .command = "" };
    for ([_][]const u8{ place.token, place.self_path, place.command }) |value| try list.append(allocator, value);
    for (parsed.ssh_args) |a| try list.append(allocator, a);
    return list.toOwnedSlice(allocator);
}

test "parse: 플래그 없으면 terminfo_only=false, 전부 ssh 인자" {
    const p = try parse(&.{"user@host"});
    try std.testing.expect(!p.terminfo_only);
    try std.testing.expectEqual(@as(usize, 1), p.ssh_args.len);
    try std.testing.expectEqualStrings("user@host", p.ssh_args[0]);
}

test "parse: --terminfo-only는 소비되고 나머지가 ssh 인자" {
    const p = try parse(&.{ "--terminfo-only", "-p", "2222", "host" });
    try std.testing.expect(p.terminfo_only);
    try std.testing.expectEqual(@as(usize, 3), p.ssh_args.len);
    try std.testing.expectEqualStrings("-p", p.ssh_args[0]);
    try std.testing.expectEqualStrings("host", p.ssh_args[2]);
}

test "parse: 인자 없음 → MissingDestination" {
    try std.testing.expectError(error.MissingDestination, parse(&.{}));
}

test "parse: --terminfo-only만 있고 목적지 없음 → MissingDestination" {
    try std.testing.expectError(error.MissingDestination, parse(&.{"--terminfo-only"}));
}

test "wrapper 스크립트: 결정론적 ctl·캐시 hit 유지·ControlMaster·embed·안전 폴백 불변식" {
    const s = scriptFor(false);
    // 핵심 동작을 바이트로 고정한다("추측 말고 캡처").
    // ctl은 $3로 받고(buildArgv/controlSocketPath가 결정론적 경로를 만든다) 디렉터리를 준비한다.
    try std.testing.expect(std.mem.indexOf(u8, s, "ctl=\"$3\"; alive=\"$4\"; amax=\"$5\"; rcon=\"$6\"; lcp=\"$7\"; maru_self=\"$8\"; prepare_cmd=\"$9\"; rtok=\"${10}\"; rself=\"${11}\"; rcmd=\"${12}\"; lcf=1; shift 12") != null); // ctl($3)·keepalive($4·$5)·재접속($6)·pane 신원($7)·자리($10~$12) 수신
    try std.testing.expect(std.mem.indexOf(u8, s, "[ -n \"$ctl\" ] && mkdir -p \"${ctl%/*}\"") != null); // socket 디렉터리 준비
    // ControlPath stays deterministic; the bounded readiness FIFO is private and temporary.
    // 부트스트랩=master, 세션=슬레이브(같은 $ctl 재사용 → 인증 1회).
    try std.testing.expect(std.mem.indexOf(u8, s, "ssh -o ControlMaster=auto -o ControlPath=\"$ctl\" -o ControlPersist=10 \"$@\"") != null); // 부트스트랩=master
    try std.testing.expect(std.mem.indexOf(u8, s, "tic -x -o \"$HOME/.terminfo\" -") != null); // 원격 설치
    // 세션 실행은 전부 `run`(재접속 루프)을 통과한다 — 경로가 정하는 것은 TERM(tv)·통지(nf)·control
    // socket 모드(cmode) 셋뿐이다. exec는 남지 않는다: 프로세스를 교체하면 ssh가 죽었을 때 다시 붙을
    // 셸이 없어 재접속 자체가 불가능하다.
    try std.testing.expect(std.mem.indexOf(u8, s, "tv=xterm-maru; nf=1; cmode=1; run \"$@\"; exit $?") != null); // 설치 성공 → maru TERM·통지·master 유지
    try std.testing.expect(std.mem.indexOf(u8, s, "else tv=xterm-256color; nf=0; cmode=2; run \"$@\"; exit $?") != null); // 설치 실패 → 안전 폴백(통지 없음, ControlPath만)
    try std.testing.expect(std.mem.indexOf(u8, s, "tv=xterm-256color; nf=0; cmode=0; run \"$@\"; exit $?") != null); // 부적격/ctl 없음 폴백
    try std.testing.expect(std.mem.indexOf(u8, s, "exec env") == null); // 재접속 루프가 exec를 대체했다
    try std.testing.expect(std.mem.indexOf(u8, s, "[ \"$elig\" = 1 ] && [ -n \"$ctl\" ]") != null); // 적격 게이트(부트스트랩은 ctl이 있어야)
    // COLORTERM: ssh 는 TERM 만 전달하므로 따로 요청해야 한다. **`SendEnv` 를 쓴다** — 실측(2026-08-18)에서
    // `SetEnv` 는 first-wins 라 커맨드라인에 하나 주면 **사용자 `~/.ssh/config` 의 SetEnv 가 통째로
    // 사라졌다**(`ssh -G` 로 확인). `SendEnv` 는 목록에 **누적**되고 사용자 SetEnv 도 건드리지 않으며,
    // OpenSSH 3.9 부터 있어 버전 프리플라이트도 필요 없다.
    try std.testing.expect(std.mem.indexOf(u8, s, "-o SendEnv=COLORTERM") != null); // 원격에 전달 요청
    try std.testing.expect(std.mem.indexOf(u8, s, "COLORTERM=truecolor LC_MARU_PANE=") != null); // 보낼 값은 env 로 명시(로컬 환경에 의존하지 않는다 — RA2 가 pane 신원을 그 옆에 붙였다)
    // 부트스트랩(원격 tic 실행)에는 붙이지 않는다 — 색과 무관하고, 그 연결은 명령 실행 전용이다.
    try std.testing.expect(std.mem.indexOf(u8, s, "COLORTERM=truecolor ssh -o SendEnv=COLORTERM -o ControlMaster=auto -o ControlPath=\"$ctl\" -o ControlPersist=10") == null);
    // 캐시: hit이면 bootstrap 건너뛰되 ctl 있으면 control socket을 유지하며 maru로 exec, 설치 성공 시 목적지 기록.
    try std.testing.expect(std.mem.indexOf(u8, s, "grep -qxF \"$dest\" \"$cache\"") != null); // 캐시 read
    try std.testing.expect(std.mem.indexOf(u8, s, "ssh-terminfo-hosts") != null); // 캐시 파일
    try std.testing.expect(std.mem.indexOf(u8, s, ">> \"$cache\"") != null); // 캐시 write
    try std.testing.expect(std.mem.indexOf(u8, s, "tv=xterm-maru; if [ -n \"$ctl\" ]; then nf=1; cmode=1; else nf=0; cmode=0; fi; run \"$@\"; exit $?") != null); // 캐시 hit: ctl 있으면 socket 유지+통지, 없으면 그냥 세션
    // embed 회귀 가드: 로컬 infocmp 의존 없이(printf로 embed 소스 emit) 자기완결적이다.
    try std.testing.expect(std.mem.indexOf(u8, s, "printf '%s' '") != null); // embed 소스 emit
    try std.testing.expect(std.mem.indexOf(u8, s, "Sync=") != null); // embed된 terminfo가 스크립트에 들어있다
    try std.testing.expect(std.mem.indexOf(u8, s, "infocmp -x") == null); // 로컬 infocmp 의존 없음
    try std.testing.expect(std.mem.indexOf(u8, s, "command -v infocmp") == null); // 로컬 게이트 없음
    // 2단계: maru exec 직전 OSC 5379로 원격 세션을 Maru에 통지(tmux면 DCS passthrough).
    try std.testing.expect(std.mem.indexOf(u8, s, "notify() {") != null); // 통지 함수 정의
    try std.testing.expect(std.mem.indexOf(u8, s, "]5379;ssh;%s") != null); // OSC 5379 payload(ssh;<dest>)
    try std.testing.expect(std.mem.indexOf(u8, s, "clear_notify() {") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "]5379;ssh-end") != null); // ssh 종료 뒤 local shell로 복귀
    try std.testing.expect(std.mem.indexOf(u8, s, "Ptmux;") != null); // tmux passthrough 래핑
    try std.testing.expect(std.mem.indexOf(u8, s, "[ \"$nf\" = 1 ] && begin_notify") != null); // 통지는 nf가 정한다(폴백 경로는 nf=0)
    // 회귀 가드: SetEnv(OpenSSH 7.8+ 전용) 미사용 — 리뷰 #4 원안 그대로다. COLORTERM 도 SetEnv 가 아니라
    // SendEnv 로 보내므로 이 가드를 좁힐 필요가 없었다(적대적 검증 2026-08-18: SetEnv 는 사용자 config 의
    // SetEnv 를 덮는다는 실측이 나와 SendEnv 로 갈았다).
    try std.testing.expect(std.mem.indexOf(u8, s, "SetEnv") == null);
}

/// 셸 스크립트를 `/bin/sh -c`로 띄우고 (자식 pid, 읽기 fd)를 돌려준다. 못 띄우면 null.
///
/// **두 테스트 헬퍼가 이것을 공유한다.** 각자 fork/pipe/exec를 들면 같은 syscall이 두 벌이 되고,
/// `cli/` 순수성 게이트가 세는 impure 토큰도 두 배가 된다(`tests/boundary/cli_purity.zig`의 재고가
/// 그 수를 고정한다 — 이 파일의 제품 경로는 순수하고 예외는 테스트 헬퍼뿐이라는 것이 그 항목의 뜻이다).
/// 게이트가 아니어도 fork 절차를 두 벌 두는 것은 그 자체로 나쁘다.
const SpawnedShell = struct { pid: std.c.pid_t, fd: c_int };

/// 셸 하네스가 자식을 거두기까지 허용하는 시간. 정상 경로는 수 ms 이므로 넉넉하다 — 이 값은
/// "빠른가"를 재는 것이 아니라 **영원히 멈추지 않게** 하는 상한이다.
const shell_wait_timeout_ms: u32 = 10_000;
/// 데드라인을 쪼개는 잠 단위.
const shell_wait_slice_ms: c_int = 10;

/// `fork` 는 부모의 signal disposition 을 자식에게 그대로 물려준다. 그런데 **셸은 진입 시점에 이미
/// 무시(`SIG_IGN`) 상태이던 시그널을 `trap` 으로 다시 잡지 못한다** — POSIX Shell Command Language
/// §2.11 이 "Signals that were ignored on entry to a non-interactive shell cannot be trapped or reset"
/// 이라고 못박는다. 그래서 부모가 SIGINT 를 무시하고 있으면 자식 셸의 `trap 'cleanup_notify 130' INT`
/// 가 통째로 무력화되고, 셸은 신호를 받아도 죽지 않는다 — 하네스의 `while :; do :; done` 이 코어
/// 하나를 태우며 남고 부모의 `waitpid` 는 영영 안 끝난다.
///
/// **실측(2026-08-26)**: 이 트리에 그렇게 멈춘 test 바이너리가 5 개(최고 16 시간 30 분) 있었고, 그
/// 자식 스핀 셸 26 개가 CPU 약 1,020% 를 태우고 있었다. `zig build test` 가 "20분+ 출력 0바이트로
/// 완주하지 못한다"(docs/development-commands.md)던 증상의 정체가 이것이다.
///
/// 되돌리는 자리가 `spawnShell` 인 이유는 두 하네스(`expectNotifyLifecycle`·`runSessionLoop`)가 같은
/// 셸 수명을 공유하기 때문이다 — 한쪽만 고치면 다른 쪽이 같은 방식으로 멈춘다.
fn restoreDefaultSignals() void {
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    // 하네스가 실제로 trap 하는 셋에, 백그라운드 잡에서 관례적으로 무시되는 QUIT 을 더한다.
    for ([_]std.posix.SIG{ .INT, .HUP, .TERM, .QUIT }) |sig| std.posix.sigaction(sig, &act, null);
}

/// 자식을 데드라인 안에서 거둔다. 거뒀으면 `true`.
///
/// `waitpid(…, 0)` 은 자식이 끝나지 않으면 **영영 돌아오지 않는다**. 그러면 테스트는 실패조차 못 하고
/// `zig build test` 가 통째로 멈춰 선다 — 위 `restoreDefaultSignals` 의 실측이 정확히 그 상태였다.
/// 루트커즈를 고쳤어도 이 안전망은 남긴다: **원인이 무엇이든 테스트는 끝나야** 무엇이 틀렸는지 본다.
///
/// 잠은 `poll(빈 배열, 0, ms)` 로 잔다. Zig 0.16 std 에는 프로세스용 sleep 이 없고(그 자리는 `std.Io`
/// 로 옮겨져 Io 인스턴스를 요구한다), 이 파일이 이미 부르는 libc 표면 안에서 끝내는 편이 `cli/`
/// 순수성 재고를 덜 흔든다.
fn waitpidWithin(child: std.c.pid_t, status: *c_int, timeout_ms: u32) bool {
    var waited: u32 = 0;
    while (true) {
        if (std.c.waitpid(child, status, std.c.W.NOHANG) == child) return true;
        if (waited >= timeout_ms) return false;
        var idle: [0]std.c.pollfd = .{};
        _ = std.c.poll(&idle, 0, shell_wait_slice_ms);
        waited += @intCast(shell_wait_slice_ms);
    }
}

/// 데드라인을 넘긴 자식을 확실히 걷어낸다. 남기면 스핀 셸이 고아로 남아 코어를 계속 태운다 —
/// 위 실측에서 고아 26 개가 쌓인 경로가 이것이다(부모가 죽어도 자식은 안 죽는다).
fn reapRunaway(child: std.c.pid_t) void {
    _ = std.c.kill(child, std.posix.SIG.KILL);
    var discarded: c_int = 0;
    _ = std.c.waitpid(child, &discarded, 0);
}

fn spawnShell(script_z: [:0]const u8, capture_stderr: bool) ?SpawnedShell {
    var pipe_fds: [2]c_int = undefined;
    if (std.c.pipe(&pipe_fds) != 0) return null;
    const child = std.c.fork();
    if (child < 0) {
        _ = std.c.close(pipe_fds[0]);
        _ = std.c.close(pipe_fds[1]);
        return null;
    }
    if (child == 0) {
        _ = std.c.close(pipe_fds[0]);
        _ = std.c.dup2(pipe_fds[1], 1);
        // 재접속 루프의 안내는 stderr로 나가므로(CLI 진단 관례) 그쪽 테스트만 stderr까지 모은다.
        if (capture_stderr) _ = std.c.dup2(pipe_fds[1], 2);
        _ = std.c.close(pipe_fds[1]);
        // exec 직전에 되돌린다 — 이유는 `restoreDefaultSignals` 의 주석에 있다.
        restoreDefaultSignals();
        const sh: [:0]const u8 = "/bin/sh";
        const arg0: [:0]const u8 = "sh";
        const arg1: [:0]const u8 = "-c";
        var argv = [_:null]?[*:0]const u8{ arg0.ptr, arg1.ptr, script_z.ptr, null };
        _ = execv(sh.ptr, &argv);
        std.c._exit(127);
    }
    _ = std.c.close(pipe_fds[1]);
    return .{ .pid = child, .fd = pipe_fds[0] };
}

/// `out`이 차거나 EOF까지 마저 읽는다. `used`는 이미 읽은 길이(이어서 채운다).
fn drainShell(fd: c_int, out: []u8, used: *usize) void {
    while (used.* < out.len) {
        const n = std.c.read(fd, out[used.*..].ptr, out.len - used.*);
        if (n <= 0) break;
        used.* += @intCast(n);
    }
}

fn expectNotifyLifecycle(body: []const u8, signal: ?std.c.SIG, expected_exit: u32) !void {
    const allocator = std.testing.allocator;
    const script = try std.fmt.allocPrint(
        allocator,
        "notify() {{ printf 'notify\\n'; }}; clear_notify() {{ printf 'clear\\n'; }}; {s}{s}",
        .{ notify_lifecycle, body },
    );
    defer allocator.free(script);
    const script_z = try allocator.dupeSentinel(u8, script, 0);
    defer allocator.free(script_z);
    const spawned = spawnShell(script_z, false) orelse return error.SkipZigTest;
    const child = spawned.pid;
    defer _ = std.c.close(spawned.fd);
    // 어떤 경로로 빠져나가도 자식을 거둔다. 아래 `expect` 들이 실패하면 그 자리에서 반환하는데, 그러면
    // 자식이 고아로 남아 부모 없이 계속 돈다(2026-08-28 실측: 며칠 된 고아가 load average 를 89 까지
    // 끌어올렸다). 정상 종료 경로가 이미 거뒀으면 `reaped` 로 표시해 두 번 기다리지 않는다.
    var reaped = false;
    defer if (!reaped) {
        _ = std.c.kill(child, std.posix.SIG.KILL);
        var orphan_status: c_int = 0;
        _ = std.c.waitpid(child, &orphan_status, 0);
    };

    var output: [64]u8 = undefined;
    // 첫 조각은 **신호를 보내기 전에** 읽어야 한다 — `notify`가 나온 뒤라야 trap이 걸린 상태다.
    const first = std.c.read(spawned.fd, &output, output.len);
    if (first <= 0) return error.TestUnexpectedResult; // 위 defer 가 거둔다
    var used: usize = @intCast(first);
    try std.testing.expect(std.mem.indexOf(u8, output[0..used], "notify\n") != null);
    if (signal) |sig| try std.testing.expectEqual(@as(c_int, 0), std.c.kill(child, sig));

    var status: c_int = 0;
    // **무한 `waitpid` 를 쓰지 않는다.** 위 `defer` 는 이 줄을 **지나간 뒤**에야 도는데, 여기서 영원히
    // 멈추면 그 자리에 닿지 못한다 — 자식을 거두는 장치가 있어도 부모가 먼저 걸려 버리는 것이다.
    // 데드라인을 걸고, 넘기면 죽여서 거둔 뒤 **실패로 보고한다**(멈춰 서면 실패조차 못 한다).
    if (!waitpidWithin(child, &status, shell_wait_timeout_ms)) {
        reapRunaway(child);
        reaped = true; // `reapRunaway` 가 이미 거뒀다 — defer 가 재사용된 pid 를 건드리지 않게 한다.
        return error.TestUnexpectedResult;
    }
    reaped = true;
    drainShell(spawned.fd, &output, &used);
    try std.testing.expectEqualStrings("notify\nclear\n", output[0..used]);
    const unsigned_status: u32 = @bitCast(status);
    try std.testing.expect(std.c.W.IFEXITED(unsigned_status));
    try std.testing.expectEqual(expected_exit, std.c.W.EXITSTATUS(unsigned_status));
}

test "notify lifecycle: normal exit and HUP INT TERM emit ssh-end exactly once with preserved status" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    // 대기 body 는 **CPU 를 태우지 않고, 고아가 되어도 스스로 사라져야 한다.**
    //
    // 예전에는 `while :; do :; done` 이었다. signal 을 기다리는 동안 코어 하나를 100% 로 돌리고, 테스트가
    // 도중에 죽으면(타임아웃 kill 등) 자식이 고아로 남아 **며칠씩** 그 상태로 돈다. 2026-08-28 실측:
    // 3~4 일 된 고아 3 개가 살아 있어 load average 가 89/145/133 까지 올랐고 맥 전체가 느려졌다.
    // 정리 후 32 로 떨어졌다.
    //
    // `sleep` 은 그 사이에도 signal 을 받아 trap 이 그대로 돌므로 검증 대상은 바뀌지 않는다. 유한 루프라
    // 고아가 되어도 수명이 60 초로 끝난다 — 테스트는 그 전에 signal 을 보내므로 여유가 넉넉하다.
    const wait_body = "begin_notify; i=0; while [ $i -lt 60 ]; do sleep 1; i=$((i+1)); done";
    try expectNotifyLifecycle("begin_notify; exit 17", null, 17);
    try expectNotifyLifecycle(wait_body, std.posix.SIG.HUP, 129);
    try expectNotifyLifecycle(wait_body, std.posix.SIG.INT, 130);
    try expectNotifyLifecycle(wait_body, std.posix.SIG.TERM, 143);
}

test "notify lifecycle: 부모가 SIGINT를 무시해도 자식 셸의 trap 은 살아 있다" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    // **이 테스트가 잡는 회귀**: `fork` 는 disposition 을 물려주고, 셸은 진입 시 무시 상태이던 시그널을
    // `trap` 하지 못한다(POSIX §2.11). 그래서 `spawnShell` 이 exec 직전에 기본 처리로 되돌리지 않으면
    // 자식이 신호를 받고도 안 죽고, 하네스는 `waitpid` 에서 **영영 멈춘다** — 실측으로 16 시간 넘게
    // 멈춘 test 바이너리가 있었다. 위의 lifecycle 테스트는 부모가 기본 처리일 때만 돌아 이것을 못 잡는다.
    //
    // 러너 전체의 disposition 을 잠깐 바꾸므로 반드시 되돌린다.
    const ignore: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var previous: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.INT, &ignore, &previous);
    defer std.posix.sigaction(std.posix.SIG.INT, &previous, null);

    try expectNotifyLifecycle("begin_notify; while :; do :; done", std.posix.SIG.INT, 130);
}

test "embed: 바이너리에 terminfo 소스가 들어있고 emit 구절이 그걸 흘린다" {
    // 자기완결성: 로컬 설치 없이도 원격 전파가 되려면 소스가 바이너리 안에 있어야 한다.
    try std.testing.expect(std.mem.indexOf(u8, embedded_terminfo, "xterm-maru|maru") != null); // 항목 헤더
    try std.testing.expect(std.mem.indexOf(u8, embedded_terminfo, "Sync=") != null); // 핵심 캡
    try std.testing.expect(std.mem.startsWith(u8, emit_terminfo, "printf '%s' '"));
    try std.testing.expectEqual(@as(u8, '\''), emit_terminfo[emit_terminfo.len - 1]); // 닫는 따옴표
}

test "terminfo-only 스크립트: 캐시 무시 강제 설치, 성공 시 기록, 세션 exec 없음" {
    const s = scriptFor(true);
    try std.testing.expect(std.mem.indexOf(u8, s, "tic -x -o \"$HOME/.terminfo\" -") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "[ \"$elig\" = 1 ]") != null); // 적격 게이트(원격 command 오용 차단)
    try std.testing.expect(std.mem.indexOf(u8, s, ">> \"$cache\"") != null); // 성공 시 캐시 기록
    try std.testing.expect(std.mem.indexOf(u8, s, "grep -qxF \"$dest\" \"$cache\"") != null); // 중복 없이(기록 전 확인)
    try std.testing.expect(std.mem.indexOf(u8, s, "exec ") == null); // 세션을 띄우지 않는다
    try std.testing.expect(std.mem.indexOf(u8, s, "shift 12") != null); // 열두 자리 소비(buildArgv argv 일관 — RA2 가 $7 을, §11 이 $10~$12 를 더했다)
}

test "bootstrapEligible: 순수 세션은 적격, 원격 command가 있으면 부적격" {
    try std.testing.expect(bootstrapEligible(&.{"host"}));
    try std.testing.expect(bootstrapEligible(&.{"user@host"}));
    try std.testing.expect(bootstrapEligible(&.{ "-p", "2222", "host" })); // 값 옵션 + dest
    try std.testing.expect(bootstrapEligible(&.{ "-i", "key", "-4", "host" })); // 값 옵션 + 부울 + dest
    // 원격 command가 붙으면 부적격(이중 실행 방지).
    try std.testing.expect(!bootstrapEligible(&.{ "host", "ls" }));
    try std.testing.expect(!bootstrapEligible(&.{ "-p", "2222", "host", "uptime" }));
    // 목적지 없음(옵션만/빈) → 보수적으로 부적격.
    try std.testing.expect(!bootstrapEligible(&.{}));
    try std.testing.expect(!bootstrapEligible(&.{ "-p", "2222" }));
}

test "destination: 첫 비옵션 토큰을 캐시 키로 뽑는다" {
    try std.testing.expectEqualStrings("host", destination(&.{"host"}).?);
    try std.testing.expectEqualStrings("user@host", destination(&.{"user@host"}).?);
    try std.testing.expectEqualStrings("host", destination(&.{ "-p", "2222", "host" }).?); // 값 옵션 건너뜀
    try std.testing.expectEqualStrings("host", destination(&.{ "host", "ls" }).?); // command 앞 목적지
    try std.testing.expect(destination(&.{}) == null);
    try std.testing.expect(destination(&.{ "-p", "2222" }) == null); // 옵션만 → 없음
}

test "buildArgv: /bin/sh -c <script> sh <elig> <dest> <ctl> <alive> <amax> <rcon> <ssh 인자>" {
    const a = std.testing.allocator;
    const p = try parse(&.{"user@host"});
    var scratch: ArgvScratch = .{};
    const argv = try buildArgv(a, p, "/tmp/ctl-x", .{}, &scratch);
    defer a.free(argv);
    try std.testing.expectEqual(@as(usize, 17), argv.len); // $7(원격 pane 신원)과 $10~$12(자리)가 늘었다
    try std.testing.expectEqualStrings("/bin/sh", argv[0]);
    try std.testing.expectEqualStrings("-c", argv[1]);
    try std.testing.expectEqualStrings(scriptFor(false), argv[2]);
    try std.testing.expectEqualStrings("sh", argv[3]);
    try std.testing.expectEqualStrings("1", argv[4]); // host 단독 → 적격
    try std.testing.expectEqualStrings("user@host", argv[5]); // $2 = 목적지(캐시 키)
    try std.testing.expectEqualStrings("/tmp/ctl-x", argv[6]); // $3 = control socket 경로
    try std.testing.expectEqualStrings("", argv[10]); // $7 = 원격 pane 신원(기본 없음)
    try std.testing.expectEqualStrings("user@host", argv[16]); // $12 뒤부터 ssh 인자
}

test "buildArgv: 원격 pane 신원이 있으면 $7 에 실리고 스크립트가 SendEnv 를 붙인다" {
    const a = std.testing.allocator;
    const p = try parse(&.{"user@host"});
    var scratch: ArgvScratch = .{};
    const argv = try buildArgv(a, p, "/tmp/ctl-x", .{ .remote_pane_nonce = "4331_7" }, &scratch);
    defer a.free(argv);
    try std.testing.expectEqualStrings("4331_7", argv[10]);

    // 스크립트는 값이 있을 때만 옵션을 붙인다 — 없으면 사용자 `~/.ssh/config` 의 SendEnv 목록을
    // 빈 이름으로 어지럽힌다(keepalive 가 0 일 때 `-o` 를 아예 안 붙이는 것과 같은 규율).
    const s2 = scriptFor(false);
    // **조건 없이 붙는다** — 마스터를 만든 첫 호출에 이 옵션이 없으면 그 마스터를 재사용하는
    // 이후 pane 들이 자기 값을 조용히 잃는다(실서버 실측).
    try std.testing.expect(std.mem.indexOf(u8, s2, "lce=\"-o SendEnv=LC_MARU_PANE -o SendEnv=LC_MARU_LOG_FORMAT\";") != null);
    try std.testing.expect(std.mem.indexOf(u8, s2, "[ -n \"$lcp\" ] && lce=") == null);
    // 세 갈래 모두 그 값을 env 로 싣고 옵션 자리를 갖는다.
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, s2, "LC_MARU_PANE=\"$lcp\" LC_MARU_LOG_FORMAT=\"$lcf\" ssh $ka -o SendEnv=COLORTERM $lce"));
}

test "buildArgv: 신원이 없으면 $7 은 빈 문자열이다 — 자리는 늘 있어야 shift 12 가 맞는다" {
    const a = std.testing.allocator;
    const p = try parse(&.{ "host", "ls" }); // 원격 command 가 있는 경우도 자리는 같다
    var scratch: ArgvScratch = .{};
    const argv = try buildArgv(a, p, "", .{}, &scratch);
    defer a.free(argv);
    try std.testing.expectEqualStrings("", argv[10]);
    try std.testing.expect(argv.len >= 11);
}

test "buildArgv: 원격 command가 있으면 적격 플래그 0" {
    const a = std.testing.allocator;
    const p = try parse(&.{ "host", "ls" });
    var scratch: ArgvScratch = .{};
    const argv = try buildArgv(a, p, "", .{}, &scratch);
    defer a.free(argv);
    try std.testing.expectEqualStrings("0", argv[4]); // host + command → 부적격
}

test "controlSocketPath: 결정론적이고 dest별로 다르다" {
    const a = std.testing.allocator;
    const p1 = try controlSocketPath(a, "/Users/me", "user@host");
    defer a.free(p1);
    const p2 = try controlSocketPath(a, "/Users/me", "user@host");
    defer a.free(p2);
    try std.testing.expectEqualStrings(p1, p2); // 같은 (home,dest) → 같은 경로(결정론 — Maru가 OSC 통지 없이 계산)
    try std.testing.expect(std.mem.startsWith(u8, p1, "/Users/me/.cache/maru/ctl-"));
    const p3 = try controlSocketPath(a, "/Users/me", "other@host");
    defer a.free(p3);
    try std.testing.expect(!std.mem.eql(u8, p1, p3)); // 다른 dest → 다른 경로(목적지별 유일)
}

test "controlSocketPath: 모양이 곧 계약이다 — 캡처 하니스가 그 규칙을 한 벌 더 갖고 있다" {
    // ⚠️ **이 경로는 앱이 스스로 만든다.** 그래서 원격 SCM 화면을 찍는 하니스
    // (`tools/remote-scm/capture.sh`)는 control socket 을 **앱이 찾을 자리**에 놓아야 하고, 그러려면
    // 같은 규칙을 한 벌 더 갖고 있어야 한다(`tools/remote-scm/ctl_path.zig`).
    //
    // 사본은 낡는다 — 그래서 **모양을 여기서 못박는다**. 이 판정자가 죽으면 그 파일도 같이 고친다.
    // 안 그러면 하니스는 엉뚱한 자리에 소켓을 놓고, 캡처는 「저장소를 확인할 수 없습니다」가 된다.
    const a = std.testing.allocator;
    const p = try controlSocketPath(a, "/tmp/cap", "127.0.0.1");
    defer a.free(p);
    var expect_buf: [128]u8 = undefined;
    const expect = try std.fmt.bufPrint(
        &expect_buf,
        "/tmp/cap/.cache/maru/ctl-{x}",
        .{std.hash.Wyhash.hash(0, "127.0.0.1")},
    );
    try std.testing.expectEqualStrings(expect, p);
}

test "controlSocketPath: home 끝 슬래시를 정규화한다" {
    const a = std.testing.allocator;
    const p = try controlSocketPath(a, "/Users/me/", "host");
    defer a.free(p);
    try std.testing.expect(std.mem.indexOf(u8, p, "//") == null); // `//` 중복 없음
    try std.testing.expect(std.mem.startsWith(u8, p, "/Users/me/.cache/maru/ctl-"));
}

test "controlSocketPath: sun_path 한도를 넘으면 ControlPathTooLong" {
    const a = std.testing.allocator;
    const long_home = "/" ++ (array_repeat.repeat("x", 120)); // 경로가 sun_path(104B)를 넘는다
    try std.testing.expectError(error.ControlPathTooLong, controlSocketPath(a, long_home, "host"));
}

test "sanitizeDropFilename: basename + 안전 문자만(셸 메타·경로탈출 차단)" {
    const a = std.testing.allocator;
    const p1 = try sanitizeDropFilename(a, "/Users/me/Screen Shot.png");
    defer a.free(p1);
    try std.testing.expectEqualStrings("Screen_Shot.png", p1); // basename + 공백→_
    const p2 = try sanitizeDropFilename(a, "/tmp/a$b`c;d.txt");
    defer a.free(p2);
    try std.testing.expectEqualStrings("a_b_c_d.txt", p2); // 셸 메타문자→_
    const p3 = try sanitizeDropFilename(a, "/x/..");
    defer a.free(p3);
    try std.testing.expectEqualStrings("_.", p3); // 선두 '.'→_ ('..' 경로 탈출 차단)
    const p4 = try sanitizeDropFilename(a, "");
    defer a.free(p4);
    try std.testing.expectEqualStrings("drop", p4); // basename 비면 기본명
}

test "uploadShellCommand: mkdir + cat + 원격 절대경로 echo" {
    const a = std.testing.allocator;
    const cmd = try uploadShellCommand(a, "img.png");
    defer a.free(cmd);
    // **로그인 셸에는 인용된 토큰만 간다** — csh/tcsh 는 `d="…"` 를 명령으로 읽는다(실측).
    try std.testing.expect(std.mem.startsWith(u8, cmd, "'sh' '-c' '"));
    try std.testing.expect(std.mem.endsWith(u8, cmd, " 'img.png'")); // 파일명은 `$1` 로 간다
    try std.testing.expect(std.mem.indexOf(u8, cmd, "mkdir -p \"$d\"") != null); // 저장 디렉터리 생성
    try std.testing.expect(std.mem.indexOf(u8, cmd, "cat > \"$d/$1\"") != null); // stdin→파일
    try std.testing.expect(std.mem.indexOf(u8, cmd, "printf \"%s\" \"$d/$1\"") != null); // 원격 절대경로 반환
    try std.testing.expect(std.mem.indexOf(u8, cmd, ".cache/maru/dropped") != null); // 저장 위치
    try std.testing.expect(std.mem.indexOf(u8, cmd, "find \"$d\" -type f -mtime +7 -delete") != null); // 7일 보존 정리
    // 작은따옴표가 스크립트 안에 있으면 껍데기 인용이 겹쳐 읽을 수 없게 된다.
    try std.testing.expect(std.mem.indexOf(u8, upload_script, "'") == null);
}

test "wrapper 스크립트: keepalive는 0이면 안 붙고, 세션 세 갈래 모두 싣는다" {
    const s = scriptFor(false);
    // 조립 자리: 0이면 `$ka`가 빈 문자열이라 `-o`가 **아예 안 나간다**(사용자 `~/.ssh/config` 존중).
    try std.testing.expect(std.mem.indexOf(u8, s, "ka=\"\"; [ \"$alive\" != 0 ] && ka=\"-o ServerAliveInterval=$alive -o ServerAliveCountMax=$amax\"") != null);
    // 세 갈래 전부에 실린다 — 한 갈래만 빠지면 그 경로에서만 감지가 늦어 원인을 짚기 어렵다.
    try std.testing.expect(std.mem.indexOf(u8, s, "1) env TERM=\"$tv\" COLORTERM=truecolor LC_MARU_PANE=\"$lcp\" LC_MARU_LOG_FORMAT=\"$lcf\" ssh $ka -o SendEnv=COLORTERM $lce -o ControlMaster=auto -o ControlPath=\"$ctl\" \"$@\" ;;") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "2) env TERM=\"$tv\" COLORTERM=truecolor LC_MARU_PANE=\"$lcp\" LC_MARU_LOG_FORMAT=\"$lcf\" ssh $ka -o SendEnv=COLORTERM $lce -o ControlPath=\"$ctl\" \"$@\" ;;") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "*) env TERM=\"$tv\" COLORTERM=truecolor LC_MARU_PANE=\"$lcp\" LC_MARU_LOG_FORMAT=\"$lcf\" ssh $ka -o SendEnv=COLORTERM $lce \"$@\" ;;") != null);
    // 부트스트랩(원격 tic 실행)에는 안 붙인다 — 짧은 명령이라 keepalive가 할 일이 없다.
    try std.testing.expect(std.mem.indexOf(u8, s, "ControlPersist=10 \"$@\" $ka") == null);
    try std.testing.expect(std.mem.indexOf(u8, s, "$ka -o ControlMaster=auto -o ControlPath=\"$ctl\" -o ControlPersist=10") == null);
}

test "wrapper 스크립트: 재접속은 255에만·원격 command엔 안 걸고·안 붙는 호스트는 포기한다" {
    const s = scriptFor(false);
    try std.testing.expect(std.mem.indexOf(u8, s, "[ \"$rcon\" = 1 ] || return \"$rc\"") != null); // 정책 off면 그대로 반환
    try std.testing.expect(std.mem.indexOf(u8, s, "[ \"$rc\" = 255 ] || return \"$rc\"") != null); // 원격 종료 코드는 흘려보낸다
    try std.testing.expect(std.mem.indexOf(u8, s, "[ \"$elig\" = 1 ] || rcon=0") != null); // `maru ssh host cmd`는 재실행하지 않는다
    try std.testing.expect(std.mem.indexOf(u8, s, "if [ \"$lived\" = 0 ] && [ \"$short\" -ge 3 ]") != null); // 한 번도 못 붙었으면 포기
    try std.testing.expect(std.mem.indexOf(u8, s, "delay=$((delay * 2)); [ \"$delay\" -gt 30 ] && delay=30") != null); // 백오프와 상한
    try std.testing.expect(std.mem.indexOf(u8, s, "wait_retry() { if [ -n \"$BASH_VERSION\" ] && [ -t 0 ]; then read -t") != null); // Enter로 건너뛰기(bash·tty)

    // **입력 모드 리셋은 두 `return` 가드 뒤에 온다.** 앞에 두면 재접속 대상이 아닌 종료
    // (`maru ssh host ls` 의 파이프 출력 등)에까지 시퀀스를 흘려 바이트를 오염시킨다. 순서가
    // 계약이라 자리까지 못박는다 — 문자열이 있는지만 보면 위로 옮겨도 통과한다.
    const guard = "[ \"$rc\" = 255 ] || return \"$rc\"; ";
    const reset = "printf '\\033[?1004l\\033[?1000l\\033[?1002l\\033[?1003l\\033[?1006l\\033[?2004l\\033[?1l\\033[<16u'; ";
    const guard_at = std.mem.indexOf(u8, s, guard) orelse return error.TestExpectedGuard;
    const reset_at = std.mem.indexOf(u8, s, reset) orelse return error.TestExpectedReset;
    try std.testing.expect(reset_at > guard_at);
    // 포기 경로(`short >= 3`)보다 **앞**이어야 한다 — 되살리기를 포기하고 로컬 셸로 돌아갈 때도
    // 모드가 남으면 안 된다.
    const giveup_at = std.mem.indexOf(u8, s, "[ \"$short\" -ge 3 ]") orelse return error.TestExpectedGiveUp;
    try std.testing.expect(reset_at < giveup_at);
}

test "buildArgv: keepalive·재접속이 $4~$6 자리에 십진으로 들어간다" {
    const a = std.testing.allocator;
    const p = try parse(&.{"user@host"});
    var scratch: ArgvScratch = .{};
    const argv = try buildArgv(a, p, "/tmp/ctl", .{}, &scratch);
    defer a.free(argv);
    try std.testing.expectEqualStrings("1", argv[4]); // $1 bootstrap 적격
    try std.testing.expectEqualStrings("user@host", argv[5]); // $2 목적지
    try std.testing.expectEqualStrings("/tmp/ctl", argv[6]); // $3 control socket
    try std.testing.expectEqualStrings("15", argv[7]); // $4 ServerAliveInterval 기본
    try std.testing.expectEqualStrings("3", argv[8]); // $5 ServerAliveCountMax 기본
    try std.testing.expectEqualStrings("1", argv[9]); // $6 재접속 기본 on
    try std.testing.expectEqualStrings("", argv[10]); // $7 원격 pane 신원 — 기본은 없음(SendEnv 미부착)
    try std.testing.expectEqualStrings("user@host", argv[16]); // 그 뒤부터 ssh 인자

    var scratch_off: ArgvScratch = .{};
    const argv_off = try buildArgv(a, p, "", .{ .server_alive_interval = 0, .reconnect = false }, &scratch_off);
    defer a.free(argv_off);
    try std.testing.expectEqualStrings("0", argv_off[7]); // 0 = keepalive 미사용
    try std.testing.expectEqualStrings("0", argv_off[9]); // 0 = 재접속 안 함
}

test "buildArgv: SessionOpts 기본값은 config 스키마 기본값과 같다" {
    // 갈리면 "설정을 안 건드렸는데 CLI와 앱이 다르게 군다"가 된다. 한쪽만 고치는 것을 막는 자리다.
    const cfg: @import("../config/theme.zig").SshConfig = .{};
    const opts: SessionOpts = .{};
    try std.testing.expectEqual(cfg.server_alive_interval, opts.server_alive_interval);
    try std.testing.expectEqual(cfg.server_alive_count_max, opts.server_alive_count_max);
    try std.testing.expect(cfg.reconnect_resume); // 설정을 못 읽는 경로(main.zig 의 resume_place)도 켜진 채로 간다
    try std.testing.expectEqual(cfg.reconnect, opts.reconnect);
}

/// `session_loop`를 **실제 `/bin/sh`로** 돌리고 출력을 모아 돌려준다(`out`에 쓴다). 문자열 검사는 "스크립트에
/// 그 구절이 있다"까지만 말하는데, 재접속은 **몇 번 도는가·언제 멈추는가**가 전부라 그 층에서는 판정이 안 된다.
///
/// `ssh`뿐 아니라 `env`도 셸 함수로 갈아 끼운다 — 스크립트가 `env TERM=… ssh …`로 부르므로 `env`가 그 자리에서
/// 실제 바이너리를 찾고, `ssh` 함수만 정의하면 **안 탄다**(그러면 테스트가 진짜 ssh를 부른다).
fn runSessionLoop(allocator: std.mem.Allocator, setup: []const u8, out: []u8) ![]u8 {
    const script = try std.fmt.allocPrint(
        allocator,
        "n=0; " ++
            "env() {{ while [ $# -gt 0 ]; do case \"$1\" in *=*) shift ;; *) break ;; esac; done; \"$@\"; }}; " ++
            "date() {{ printf 100; }}; " ++ // 시간 고정 = 모든 세션이 "짧은 세션"(접속 실패 판정을 태운다)
            "notify() {{ printf 'notify\\n'; }}; clear_notify() {{ printf 'clear\\n'; }}; " ++
            "{s}{s}" ++
            "wait_retry() {{ :; }}; " ++ // 대기 없이(정책은 바이트 테스트가 본다)
            "tv=x; nf=1; cmode=0; ka=''; ctl=''; dest=box; " ++
            "{s} run host; printf 'rc=%s\\n' \"$?\"",
        .{ notify_lifecycle, session_loop, setup },
    );
    defer allocator.free(script);
    const script_z = try allocator.dupeSentinel(u8, script, 0);
    defer allocator.free(script_z);

    // stderr까지 모은다 — 재접속 안내는 CLI 진단 관례대로 stderr로 나가고, 그 문구가 판정 대상이다.
    const spawned = spawnShell(script_z, true) orelse return error.SkipZigTest;
    defer _ = std.c.close(spawned.fd);
    var used: usize = 0;
    drainShell(spawned.fd, out, &used);
    var status: c_int = 0;
    if (!waitpidWithin(spawned.pid, &status, shell_wait_timeout_ms)) {
        reapRunaway(spawned.pid);
        return error.TestUnexpectedResult;
    }
    return out[0..used];
}

test "재접속 루프(실행): 끊기면 다시 붙고, 통지는 세션마다 정확히 한 쌍이다" {
    // POSIX 전용 하네스다(fork/pipe). **이 가드는 런타임 skip 이 아니라 comptime 가지치기다** —
    // `builtin.os.tag` 가 comptime 상수라 다른 타깃에서는 본문이 통째로 사라지고, 그래야
    // `std.c.pipe` 의 fd 타입이 타깃마다 다른 것(Windows 는 `*anyopaque`)이 크로스 컴파일을 깨지 않는다.
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    var buf: [4096]u8 = undefined;
    // 첫 세션은 255(끊김), 두 번째는 0(정상 종료) — 두 번째에서 루프가 멈춰야 한다.
    const text = try runSessionLoop(a, "rcon=1; ssh() { n=$((n+1)); printf 'try%s\\n' \"$n\"; [ \"$n\" -ge 2 ] && return 0; return 255; };", &buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "try2") != null); // 다시 붙었다
    try std.testing.expect(std.mem.indexOf(u8, text, "try3") == null); // 성공했으면 멈춘다
    try std.testing.expect(std.mem.indexOf(u8, text, "rc=0") != null); // 마지막 세션의 코드를 그대로 낸다
    try std.testing.expect(std.mem.indexOf(u8, text, "connection to box lost") != null); // 사용자에게 이유를 말한다
    // 통지는 세션마다 열고 닫힌다 — 안 닫으면 Maru가 끊긴 목적지를 계속 원격으로 표시한다.
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "notify\n"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "clear\n"));
}

test "재접속 루프(실행): 끊긴 자리에서 입력 모드를 되돌린다" {
    // 이 테스트가 증명하는 것(터미널에서 왜 중요한가): 링크가 비정상으로 죽으면 원격 TUI 는 자기가 켠
    // 모드를 **끄지 못하고** 사라진다. 그 상태로 새 셸을 이어 주면 마우스 리포트가 **입력으로** 쏟아져
    // `zsh: command not found: 0` `126` `59M0` … 가 줄줄이 실행된다(사용자 실측). 눈으로는 "이상한 글자"
    // 로만 보여 원인을 못 찾는 종류라, 바이트가 실제로 나가는지 실행 경로에서 못박는다.
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    var buf: [4096]u8 = undefined;
    // 첫 세션 255(끊김) → 재접속, 두 번째 0(정상 종료) → 멈춤. 리셋은 **끊긴 그 한 번만** 나가야 한다.
    const text = try runSessionLoop(a, "rcon=1; ssh() { n=$((n+1)); printf 'try%s\\n' \"$n\"; [ \"$n\" -ge 2 ] && return 0; return 255; };", &buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "try2") != null); // 전제: 실제로 끊기고 다시 붙었다

    // 마우스 추적 세 모드가 전부 꺼진다 — 하나라도 남으면 그 모드의 리포트가 계속 흘러나온다.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "\x1b[?1000l"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "\x1b[?1002l"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "\x1b[?1003l"));
    // SGR 인코딩(1006)·포커스(1004)·kitty 스택도 함께. 인코딩이 남으면 다음에 누가 추적만 켰을 때
    // 좌표 형식이 예상과 달라진다.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "\x1b[?1006l"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "\x1b[?1004l"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "\x1b[<16u"));
    // 2004·1 은 셸 통합 훅이 **일부러 뺀** 둘이다(zle 이 매 줄 다시 세우므로). 원격 셸에는 그 보장이
    // 없어 여기서는 함께 끈다 — 남으면 붙여넣기 래핑과 방향키 인코딩이 이상해진다.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "\x1b[?2004l"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "\x1b[?1l"));
}

test "재접속 루프(실행): 재접속하지 않는 종료에서는 입력 모드를 건드리지 않는다" {
    // 리셋은 **끊긴 자리**의 처방이다. 사용자가 정상적으로 끝낸 세션(또는 정책이 꺼진 세션)에서까지
    // 시퀀스를 흘리면, `maru ssh host ls` 처럼 출력을 파이프로 받는 호출의 **바이트를 오염시킨다**.
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    var buf: [4096]u8 = undefined;

    // 원격이 3 으로 끝났다 — 255 가 아니므로 재접속 대상이 아니다.
    const clean = try runSessionLoop(a, "rcon=1; ssh() { n=$((n+1)); printf 'try%s\\n' \"$n\"; return 3; };", &buf);
    try std.testing.expect(std.mem.indexOf(u8, clean, "rc=3") != null); // 전제
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, clean, "\x1b[?1002l"));

    var buf2: [4096]u8 = undefined;
    // 255 이지만 재접속 정책이 꺼져 있다 — 우리가 셸을 이어 주지 않으므로 손대지 않는다.
    const off = try runSessionLoop(a, "rcon=0; ssh() { n=$((n+1)); printf 'try%s\\n' \"$n\"; return 255; };", &buf2);
    try std.testing.expect(std.mem.indexOf(u8, off, "rc=255") != null); // 전제
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, off, "\x1b[?1002l"));
}

test "재접속 루프(실행): 255가 아니면 재시도하지 않는다" {
    // POSIX 전용 하네스다(fork/pipe). **이 가드는 런타임 skip 이 아니라 comptime 가지치기다** —
    // `builtin.os.tag` 가 comptime 상수라 다른 타깃에서는 본문이 통째로 사라지고, 그래야
    // `std.c.pipe` 의 fd 타입이 타깃마다 다른 것(Windows 는 `*anyopaque`)이 크로스 컴파일을 깨지 않는다.
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    var buf: [4096]u8 = undefined;
    // 원격 셸이 `exit 3`으로 끝난 것 — 사용자가 끝낸 세션을 되살리면 안 된다.
    const text = try runSessionLoop(a, "rcon=1; ssh() { n=$((n+1)); printf 'try%s\\n' \"$n\"; return 3; };", &buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "try2") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "rc=3") != null); // 원격 코드를 그대로 흘린다
}

test "재접속 루프(실행): 정책이 꺼져 있으면 255여도 그대로 끝낸다" {
    // POSIX 전용 하네스다(fork/pipe). **이 가드는 런타임 skip 이 아니라 comptime 가지치기다** —
    // `builtin.os.tag` 가 comptime 상수라 다른 타깃에서는 본문이 통째로 사라지고, 그래야
    // `std.c.pipe` 의 fd 타입이 타깃마다 다른 것(Windows 는 `*anyopaque`)이 크로스 컴파일을 깨지 않는다.
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    var buf: [4096]u8 = undefined;
    const text = try runSessionLoop(a, "rcon=0; ssh() { n=$((n+1)); printf 'try%s\\n' \"$n\"; return 255; };", &buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "try2") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "rc=255") != null);
}

test "재접속 루프(실행): 안 붙는 호스트는 3번 만에 포기한다" {
    // POSIX 전용 하네스다(fork/pipe). **이 가드는 런타임 skip 이 아니라 comptime 가지치기다** —
    // `builtin.os.tag` 가 comptime 상수라 다른 타깃에서는 본문이 통째로 사라지고, 그래야
    // `std.c.pipe` 의 fd 타입이 타깃마다 다른 것(Windows 는 `*anyopaque`)이 크로스 컴파일을 깨지 않는다.
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    var buf: [4096]u8 = undefined;
    // `date`가 고정이라 모든 세션이 2초 미만 = 접속 자체가 안 되는 모양. 이 판정이 없으면 호스트 오타에
    // **영원히 재시도한다**(사용자가 Ctrl-C를 칠 때까지 화면이 재접속 메시지로 덮인다).
    const text = try runSessionLoop(a, "rcon=1; ssh() { n=$((n+1)); printf 'try%s\\n' \"$n\"; return 255; };", &buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "try3") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "try4") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "giving up") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "rc=255") != null);
}

test "재접속 루프(실행): 한 번 붙었던 접속은 네트워크가 없는 동안 바로바로 실패해도 포기하지 않는다" {
    // 노트북을 열면 Wi-Fi 가 붙기까지 몇 초 동안 ssh 는 「Network is unreachable」 로 그 자리에서 죽는다. 그것을 호스트
    // 오타와 똑같이 세면 1+2+4초 만에 포기한다. 몇 시간을 붙어 있던 접속이 그렇게 끝났다(사용자 실측 2026-12-26).
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    var buf: [8192]u8 = undefined;
    // 첫 세션만 100초를 살고 나머지는 0초다. `date` 는 `$( )` 안에서 불리지만 ssh 가 센 `n` 은 거기서도 보인다.
    const text = try runSessionLoop(a, "rcon=1; date() { [ \"$n\" -ge 1 ] && printf 200 || printf 100; }; wait_retry() { printf 'wait%s\n' \"$1\"; }; " ++
        "ssh() { n=$((n+1)); printf 'try%s\n' \"$n\"; [ \"$n\" -ge 8 ] && return 0; return 255; };", &buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "giving up") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "try8") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "rc=0") != null);
    // 그동안에도 간격은 늘어 30초에서 멈춘다. 네트워크가 없는 내내 1초마다 두드리지 않는다.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "wait1\n"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "wait30\n"));
}

/// ssh 가 받은 인자를 «call N: …» 로 찍고 두 번째에 정상 종료하는 준비 구절. 표식 파일은 진짜로 만든다.
/// `ssh -G` 는 설정을 묻는 호출이라 세지 않는다.
const place_setup =
    "rcon=1; cmode=1; T=$(mktemp -d); ctl=\"$T/ctl\"; rtok=tok; rcmd='go back'; " ++
    "ssh() { [ \"$1\" = -G ] && { printf '%s\\n' \"$remote_command\"; return 0; }; n=$((n+1)); " ++
    "while [ \"$1\" = -o ]; do shift 2; done; printf 'call%s:' \"$n\"; printf '<%s>' \"$@\"; printf '\\n'; [ \"$n\" -ge 2 ] && return 0; return 255; }; ";

test "재접속 루프(실행): 2초 안에 끊겼어도 인증까지 간 접속은 포기하지 않는다" {
    // `date` 가 고정이라 모든 세션이 2초 미만이다. 시간만 보면 호스트 오타와 똑같다. 가르는 것은 감시가 남긴 표식 하나다.
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    const setup = "rcon=1; cmode=1; T=$(mktemp -d); ctl=\"$T/ctl\"; rtok=tok; trap 'ls \"$T\"; rm -rf \"$T\"; echo swept' EXIT; begin_notify() { :; }; ";
    const fails = "ssh() { [ \"$1\" = -G ] && return 0; n=$((n+1)); printf 'try%s\n' \"$n\"; [ \"$n\" -ge 6 ] && return 0; return 255; }; ";
    var buf: [8192]u8 = undefined;
    const up = try runSessionLoop(a, setup ++ ": >\"$T/ssh-resume-tok.up\"; " ++ fails, &buf);
    try std.testing.expect(std.mem.indexOf(u8, up, "giving up") == null);
    try std.testing.expect(std.mem.indexOf(u8, up, "try6") != null);
    try std.testing.expect(std.mem.indexOf(u8, up, "rc=0") != null);
    try std.testing.expect(std.mem.indexOf(u8, up, "ssh-resume-tok") == null); // 끝나면 표식도 치운다
    // 표식이 없으면(한 번도 인증까지 못 갔다) 예전 그대로 3번 만에 그만둔다.
    var buf2: [8192]u8 = undefined;
    const never = try runSessionLoop(a, setup ++ fails, &buf2);
    try std.testing.expect(std.mem.indexOf(u8, never, "giving up") != null);
    try std.testing.expect(std.mem.indexOf(u8, never, "try4") == null);
}

test "재접속 루프(실행): 자리를 적어 둔 세션만 다시 붙을 때 돌아가는 명령을 싣는다" {
    // 첫 접속은 평소와 같은 ssh 여야 한다 — 명령을 붙이면 서버가 인사말(motd)을 안 보여 주고 ForceCommand 서버에서는
    // 뜻이 달라진다. 돌아가는 명령은 끊긴 뒤, 그것도 서버에 자리가 적혔다는 표식이 있을 때만 붙는다.
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    var buf: [4096]u8 = undefined;
    const back = try runSessionLoop(a, place_setup ++ ": >\"$T/ssh-resume-tok\"; ", &buf);
    try std.testing.expect(std.mem.indexOf(u8, back, "call1:<host>\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, back, "call2:<-t><host><go back>\n") != null);

    var buf2: [4096]u8 = undefined;
    const unmarked = try runSessionLoop(a, place_setup, &buf2);
    try std.testing.expect(std.mem.indexOf(u8, unmarked, "call2:<host>\n") != null);
}

test "재접속 루프(실행): 설정에 RemoteCommand 가 있으면 원래대로 붙는다" {
    // ssh 는 설정의 RemoteCommand 와 명령줄의 명령이 함께 있으면 255 로 거절한다. 그 255 는 «끊김» 으로 읽히므로
    // 여기서 가르지 않으면 재접속이 영영 실패한다.
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    var buf: [4096]u8 = undefined;
    const text = try runSessionLoop(a, place_setup ++ ": >\"$T/ssh-resume-tok\"; remote_command='remotecommand tmux attach'; ", &buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "call2:<host>\n") != null);
    var buf2: [4096]u8 = undefined;
    const none = try runSessionLoop(a, place_setup ++ ": >\"$T/ssh-resume-tok\"; remote_command='remotecommand none'; ", &buf2);
    try std.testing.expect(std.mem.indexOf(u8, none, "call2:<-t><host><go back>\n") != null);
}

test "재접속 루프(실행): 끝난 세션은 표식을 남기지 않는다" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    var buf: [4096]u8 = undefined;
    const text = try runSessionLoop(a, place_setup ++ ": >\"$T/ssh-resume-tok\"; trap 'ls \"$T\"; rm -rf \"$T\"; echo swept' EXIT; begin_notify() { :; }; ", &buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "swept") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ssh-resume-tok") == null);
}

test "buildArgv: 자리로 돌아가기는 control socket 이 있을 때만 $10~$12 에 실린다" {
    const a = std.testing.allocator;
    const p = try parse(&.{"host"});
    const place: Place = .{ .token = "tok", .self_path = "/bin/maru", .command = "cmd" };
    var scratch: ArgvScratch = .{};
    const on = try buildArgv(a, p, "/h/ctl", .{ .place = place }, &scratch);
    defer a.free(on);
    // argv[3] 이 $0 이라 $N 은 argv[N + 3] 이다.
    try std.testing.expectEqualStrings("tok", on[13]);
    try std.testing.expectEqualStrings("/bin/maru", on[14]);
    try std.testing.expectEqualStrings("cmd", on[15]);
    try std.testing.expectEqualStrings("host", on[16]);
    var scratch_off: ArgvScratch = .{};
    const off = try buildArgv(a, p, "", .{ .place = place }, &scratch_off);
    defer a.free(off);
    for (off[13..16]) |value| try std.testing.expectEqualStrings("", value);
}

test "native SSH preparation requires GUI capability, pane and current hook setting" {
    const t = std.testing;
    try t.expect(canPrepareNative("3", "4331_7", true));
    try t.expect(!canPrepareNative("3", "4331_7", false));
    try t.expect(!canPrepareNative("3", null, true));
    try t.expect(!canPrepareNative(null, "4331_7", true));
    for ([_][]const u8{ "", "2", "03", " 3" }) |version| try t.expect(!canPrepareNative(version, "4331_7", true));
}
