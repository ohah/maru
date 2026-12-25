//! 셸 통합을 셸에 넘기는 글(순수). 스크립트는 `platform/macos/shell_integration.zig`, 새 셸의 환경은 `pty/macos.zig` 의 `EnvStorage` 가 갖는다.

/// bash 가 첫 프롬프트 직전에 돌릴 글(`PROMPT_COMMAND`). 로그인 셸은 `--rcfile` 을 무시하고 사용자의 `~/.bash_profile` 만 읽는데, 이 변수는 그 설정이
/// 끝난 뒤에 돈다. 스크립트(`maru.bash`)가 이 글을 그대로 찾아 걷어 낸다.
pub const bash_load = "[ ! -r \"$MARU_SHELL_INTEGRATION\" ] || . \"$MARU_SHELL_INTEGRATION\"; eval \"${_maru_top-}\"";

/// AI 를 띄우던 셸이 사용자의 새 셸로 바뀌기(`exec`) 직전에 도는 POSIX 글. 바깥 셸이 이미 설정 파일을 읽어 통합의 자리를 되돌리거나 덮어 놓았다 — zsh 는
/// `ZDOTDIR` 를 사용자 것으로, starship 은 `PROMPT_COMMAND` 를 제 것으로. 다시 걸지 않으면 OSC 133 이 없는 셸이 남아 「이어서 켜기」가 명령을 못 넣는다
/// (프롬프트인지 모른다). fish 는 첫 프롬프트까지 자리를 지키므로 할 일이 없다.
pub const renew =
    \\case ${MARU_SHELL_INTEGRATION-} in
    \\  */zsh)
    \\    [ -z "${ZDOTDIR+x}" ] || { MARU_ZDOTDIR_PREV=$ZDOTDIR; export MARU_ZDOTDIR_PREV; }
    \\    ZDOTDIR=$MARU_SHELL_INTEGRATION; export ZDOTDIR; unset MARU_SHELL_INTEGRATION ;;
    \\  */maru.bash)
    \\    PROMPT_COMMAND='[ ! -r "$MARU_SHELL_INTEGRATION" ] || . "$MARU_SHELL_INTEGRATION"; eval "${_maru_top-}"'; export PROMPT_COMMAND ;;
    \\esac
    \\
;
comptime {
    @setEvalBranchQuota(10_000);
    if (@import("std").mem.indexOf(u8, renew, "PROMPT_COMMAND='" ++ bash_load ++ "'") == null) @compileError("bash integration text drifted");
}
