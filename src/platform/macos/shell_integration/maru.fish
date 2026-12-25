# Maru shell integration (fish). maru 가 XDG_DATA_DIRS 앞에 넣은 폴더에서 fish 가 스스로 읽는다(`fish/vendor_conf.d`). 손으로 source 하지 않는다.
#
# 하는 일은 zsh 통합과 같다: OSC 133(프롬프트 A · 입력 B · 실행 C · 끝 D), OSC 7(지금 폴더), 남은 입력 모드 끄기, ssh 의 TERM.
# fish 4 는 A·C·D 를 스스로 내므로 B 만 더한다. clean-room: fish 문서(vendor_conf.d·이벤트)와 semantic-prompts 명세에서 직접 썼다.

if status is-interactive; and not set -q __maru_on
    set -g __maru_on 1
    set -g __maru_marks (string match -qr '^[0-3]\.' -- $version; and echo 1; or echo 0)

    function __maru_prompt --on-event fish_prompt
        if set -q MARU_SHELL_INTEGRATION
            # 빌려 쓴 자리를 돌려놓는다. 첫 프롬프트까지 두는 까닭: AI 를 띄우는 셸(`fish -c`)이 끝에 새 fish 로 바뀔 때 그 fish 도 읽어야 한다.
            set -l dirs (string split : -- $XDG_DATA_DIRS | string match -v -- $MARU_SHELL_INTEGRATION | string join :)
            if set -q MARU_XDG_DATA_DIRS_UNSET; and test "$dirs" = /usr/local/share:/usr/share
                set -e XDG_DATA_DIRS
            else
                set -gx XDG_DATA_DIRS $dirs
            end
            set -e MARU_XDG_DATA_DIRS_UNSET
            set -e MARU_SHELL_INTEGRATION
        end
        # 테마가 fish_prompt 를 다시 만들어도 B 가 남게 매번 본다.
        if not functions fish_prompt | string match -q '*133;B*'
            functions -e __maru_fish_prompt
            functions -c fish_prompt __maru_fish_prompt
            function fish_prompt
                __maru_fish_prompt $argv
                printf '\e]133;B\a'
            end
        end
        test $__maru_marks = 0; or printf '\e]133;A\a'
        # host 는 비운다 — maru 가 띄운 로컬 셸이다(zsh 통합의 같은 자리에 까닭이 있다). fish 가 스스로 낸 것은 host 가 실려 뒤에 다시 낸다.
        printf '\e]7;file://%s\e\\' (string escape --style=url -- $PWD)
        # 비정상 종료한 TUI 가 남긴 포커스·마우스 모드를 끈다. kitty 키보드 모드는 fish 가 스스로 쓴다.
        printf '\e[?1004l\e[?1000l\e[?1002l\e[?1003l'
    end

    if test $__maru_marks = 1
        function __maru_preexec --on-event fish_preexec
            printf '\e]133;C\a'
        end
        function __maru_postexec --on-event fish_postexec
            printf '\e]133;D;%s\a' $status
        end
    end

    # ssh 의 TERM(zsh 통합과 같은 두 갈래). 사용자가 만든 ssh 함수는 가리지 않는다 — config.fish 가 뒤에 만들면 그것이 이긴다.
    if not functions -q ssh
        if set -q MARU_SSH_INTEGRATION; and test -x "$MARU_BIN"
            function ssh --wraps ssh
                $MARU_BIN ssh $argv
            end
        else if test "$TERM" = xterm-maru
            function ssh --wraps ssh
                TERM=xterm-256color command ssh $argv
            end
        end
    end
end
