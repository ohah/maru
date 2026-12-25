# Maru shell integration (bash). maru 가 새 셸에 준 PROMPT_COMMAND 가 첫 프롬프트 직전에 한 번 읽는다 — 사용자의 설정 파일이 모두 끝난
# 뒤이고, 로그인 셸 그대로다(`--rcfile` 은 로그인 셸에서 무시된다). 손으로 source 하지 않는다.
#
# 하는 일은 zsh 통합과 같다: OSC 133(프롬프트 A · 입력 B · 실행 C · 끝 D), OSC 7(지금 폴더), 남은 입력 모드 끄기, ssh 의 TERM.
# macOS 의 /bin/bash(3.2)부터 돈다. 사용자가 PROMPT_COMMAND 를 통째로 덮어쓰면 읽히지 않는다 — 통합 없는 평범한 셸이다.
# clean-room: bash 매뉴얼(PROMPT_COMMAND·PS0·DEBUG trap)과 semantic-prompts 명세에서 직접 썼다.

if [[ $- == *i* && -z ${_maru_on-} ]]; then
  _maru_on=1
  # 자식 셸이 우리 함수 이름이 든 PROMPT_COMMAND 를 물려받으면 프롬프트마다 「command not found」가 난다.
  export -n PROMPT_COMMAND MARU_SHELL_INTEGRATION

  # 맨 앞 — 직전 종료 코드를 가장 먼저 잡고, 뒤에 도는 사용자의 명령도 그대로 보게 돌려준다.
  _maru_prompt_start() {
    _maru_status=$?
    [[ -z ${_maru_started-} ]] || printf '\e]133;D;%s\a' "$_maru_status"
    _maru_started=1
    printf '\e]133;A\a'
    return "$_maru_status"
  }
  # 사용자의 PROMPT_COMMAND 안에서 우리를 읽던 자리에 남는다 — 종료 코드를 바꾸지 않는 빈 명령.
  _maru_keep() { return "$_maru_status"; }

  # 맨 뒤 — 사용자의 명령이 PS1 을 다시 만든 뒤라야 B 가 살아남는다.
  _maru_prompt_end() {
    local st=$?
    [[ -z $_maru_b || ${PS1-} == *'133;B'* ]] || PS1=${PS1-}'\[\e]133;B\a\]'
    if [[ -n $_maru_ps0 ]]; then
      [[ ${PS0-} == *'133;C'* ]] || PS0='\e]133;C\a'${PS0-}
    elif [[ -z ${_maru_loading-} ]]; then
      _maru_ready=1
    fi
    _maru_osc7
    # 비정상 종료한 TUI 가 남긴 포커스·마우스·kitty 키보드 모드를 끈다(zsh 통합과 같은 목록).
    printf '\e[?1004l\e[?1000l\e[?1002l\e[?1003l\e[<16u'
    _maru_order
    return "$st"
  }

  # 지금 폴더. host 는 비운다 — maru 가 띄운 로컬 셸이다(zsh 통합의 같은 자리에 까닭이 있다. 원격 rc 에 복사하지 말 것).
  _maru_osc7() {
    if [[ $PWD != "${_maru_pwd-}" ]]; then
      local LC_ALL=C i c n hex url=
      for ((i = 0; i < ${#PWD}; i++)); do
        c=${PWD:i:1}
        case $c in
          [A-Za-z0-9/._~-]) url+=$c ;;
          *) printf -v n %d "'$c"; printf -v hex %02X "$((n & 255))"; url+=%$hex ;;
        esac
      done
      _maru_pwd=$PWD _maru_url=$url
    fi
    printf '\e]7;file://%s\e\\' "$_maru_url"
  }

  # 다음 프롬프트부터 우리 것이 맨 앞과 맨 뒤에 서게 한다. 줄바꿈으로 잇는다 — 사용자의 글이 `;` 로 끝나도 문법이 깨지지 않는다.
  # bash-preexec 의 `__bp_interactive_mode` 는 맨 끝에 둔다: 그 뒤의 명령을 사용자가 친 것으로 센다.
  _maru_order() {
    local i text last=
    local -a mine
    mine=()
    if [[ $_maru_version -ge 501 && ${!PROMPT_COMMAND[*]} == *' '* ]]; then
      for i in "${!PROMPT_COMMAND[@]}"; do
        text=${PROMPT_COMMAND[i]}
        if [[ $text == __bp_interactive_mode ]]; then last=$text; continue; fi
        _maru_strip
        [[ -z $text ]] || mine+=("$text")
      done
      PROMPT_COMMAND=(_maru_prompt_start "${mine[@]}" _maru_prompt_end)
      [[ -z $last ]] || PROMPT_COMMAND+=("$last")
      return
    fi
    text=${PROMPT_COMMAND-}
    if [[ $text == *$'\n__bp_interactive_mode' ]]; then
      last=$'\n__bp_interactive_mode' text=${text%"$last"}
    fi
    _maru_strip
    [[ -z ${_maru_top-} ]] || text=$'eval "$_maru_top"\n'$text
    PROMPT_COMMAND=$'_maru_prompt_start\n'${text:-:}$'\n_maru_prompt_end'$last
  }
  # `text` 에서 우리 줄을 걷는다. 사용자의 글 사이에 낀 것은 빈 명령으로 바꾼다.
  _maru_strip() {
    text=$'\n'$text$'\n'
    text=${text//$'\n_maru_prompt_start\n'/$'\n'}
    text=${text//$'\n_maru_prompt_end\n'/$'\n'}
    text=${text//$'\neval "$_maru_top"\n'/$'\n'}
    text=${text//"$_maru_load"/_maru_keep}
    text=${text#$'\n'} text=${text%$'\n'}
  }

  # 실행 시작(C). 4.4 부터는 PS0 가 정확히 그 순간에 나온다. 그 전에는 DEBUG trap 뿐이다 — 프롬프트 뒤에 사용자가 친 첫 명령에서 한 번만 낸다.
  # 함수 안의 명령은 친 것이 아니다. `( … )` 로 시작하는 줄은 trap 이 돌지 않아 C 가 없다.
  _maru_debug() {
    [[ -n ${FUNCNAME[1]-} || -n ${COMP_LINE-} || -n ${READLINE_LINE+x} ]] || _maru_run
  }
  _maru_run() {
    [[ -n ${_maru_ready-} ]] || return 0
    _maru_ready=
    printf '\e]133;C\a'
  }

  # DEBUG trap 은 PROMPT_COMMAND 의 맨 바깥에서 걸어야 한다 — 읽는 파일이나 함수 안에서는 bash 가 사용자의 trap 을 숨겼다가 되돌린다. 이미 있는 trap 은 뒤에
  # 잇고, `$_` 는 그대로 넘긴다.
  _maru_compose() {
    local old=$1
    if [[ -n $old ]]; then
      old=${old#trap -- } old=${old% DEBUG}
      eval "old=$old"
    fi
    _maru_trap='_maru_debug "$_"'${old:+$'\n'"$old"}
    _maru_top=
  }

  _maru_load='[ ! -r "$MARU_SHELL_INTEGRATION" ] || . "$MARU_SHELL_INTEGRATION"; eval "${_maru_top-}"' # maru 가 PROMPT_COMMAND 에 준 글 그대로
  _maru_version=$((BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1]))
  _maru_ps0=""
  _maru_loading=1
  if ((_maru_version >= 404)); then
    _maru_ps0=1
  elif [[ -n ${bash_preexec_imported-}${__bp_imported-} ]]; then
    preexec_functions+=(_maru_run)
  else
    _maru_top='[ -n "${FUNCNAME-}" ] || { _maru_compose "$(trap -p DEBUG)"; trap "$_maru_trap" DEBUG; _maru_ready=$_maru_first; }'
  fi

  # vi 모드여도 maru 가 보내는 ⌘← · ⌘→ · ⌘⌫ 는 줄 단위로 움직인다. emacs 모드에서는 원래 그렇다.
  if [[ -o vi ]]; then
    bind -m vi-insert '"\C-a": beginning-of-line' 2>/dev/null
    bind -m vi-insert '"\C-e": end-of-line' 2>/dev/null
    bind -m vi-insert '"\C-u": backward-kill-line' 2>/dev/null
  fi

  # ssh 의 TERM(zsh 통합과 같은 두 갈래). 사용자가 만든 ssh 함수·alias 는 가리지 않는다.
  if [[ $(type -t ssh) == file ]]; then
    if [[ -n ${MARU_SSH_INTEGRATION+x} && -n ${MARU_BIN-} && -x ${MARU_BIN-} ]]; then
      function ssh { "$MARU_BIN" ssh "$@"; }
    elif [[ ${TERM-} == xterm-maru ]]; then
      function ssh { TERM=xterm-256color command ssh "$@"; }
    fi
  fi

  # 지금은 첫 PROMPT_COMMAND 를 도는 중이다. 뒤에 남은 사용자의 명령(또는 우리를 부른 함수 — starship)이 PS1 을 다시 만들면 이번 프롬프트에만 B 가
  # 없다. PS0 가 있으면 셸이 입력을 받기 시작한 것(tty 가 줄 모드에서 나온다)을 보고 바깥에서 한 번 낸다. 없으면 첫 명령의 시작도 볼 수 없으므로 이번
  # 프롬프트는 입력을 기다린다고 말하지 않는다 — 도는 프로그램에 글을 넣는 것보다 낫다.
  _maru_rest=${PROMPT_COMMAND-}
  if [[ $_maru_rest == *"$_maru_load"* ]]; then _maru_rest=${_maru_rest##*"$_maru_load"}; else _maru_rest=x; fi
  if [[ ${!PROMPT_COMMAND[*]} == *' '* || -n ${FUNCNAME[1]-} || $_maru_rest == *[!\ $'\t\n;']* ]]; then _maru_rest=1; else _maru_rest=; fi
  _maru_first=1
  [[ -n $_maru_ps0 || (-z $_maru_rest && -n ${_maru_top-}) ]] || _maru_first=
  _maru_b=$_maru_first
  _maru_prompt_start
  _maru_prompt_end
  if [[ -n $_maru_ps0 && -n $_maru_rest ]]; then
    (
      (
        for ((i = 0; i < 100; i++)); do
          case $(command stty -a 2>/dev/null </dev/tty) in *-icanon*) command sleep 0.05; printf '\e]133;B\a'; break ;; esac
          command sleep 0.05
        done
      ) &
    )
  fi
  _maru_b=1
  unset _maru_rest _maru_loading
fi
