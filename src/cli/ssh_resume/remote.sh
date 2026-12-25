# 끊긴 «maru ssh» 가 원래 자리로 돌아가게 하는 원격 쪽 스크립트. 설계·한계: docs/ssh-integration.md §11.
#
# 부르는 법: sh -c <풀어 주는 한 줄> sh <이 파일> <모드> <토큰> [<pane 신원> <경과 초> <셸이 떴다고 믿어도 되나>]
#   claim   이 «maru ssh» 가 띄운 로그인 셸이 어느 프로세스인지 찾아 적는다.
#   watch   적어 둔 셸들이 지금 무엇을 하는지 몇 초마다 적는다. 연결이 닫히면 끝난다.
#   resume  적힌 자리로 돌아간다. 재접속한 ssh 가 새 셸 대신 이것을 띄운다.
#
# 이 파일은 상수다. 값은 모두 위치 인자로 받는다. 서버의 로그인 셸이 csh 여도 도착하게 실어 보낼 때
# 줄바꿈은 역따옴표로, 느낌표는 물결표로 바꾼다. 그래서 이 파일에는 역따옴표와 물결표를 쓰지 못한다
# (ssh_resume.zig 가 빌드에서 막는다). 작은따옴표는 인용이 네 글자로 불어나므로 꼭 필요한 곳에만 쓴다.
mode=$1; tok=$2; nonce=$3; since=$4; settled=$5
d=$HOME/.cache/maru/ssh-resume
wide=$HOME/.local/bin:$HOME/bin:/opt/homebrew/bin:/usr/local/bin:/usr/pkg/bin:$PATH

# 프로세스 표. tpgid 를 모르는 ps(busybox)면 빈 값이 되고, 그러면 이 기능은 조용히 빠진다.
# 인자로 «-t 터미널» 을 주면 그 터미널만 본다. 맥에서 전체를 읽으면 프로세스 천 개에 0.35초가 들고(터미널 이름을
# 찾는 값이다), 하나만 보면 0.01초가 안 든다. 몇 초마다 도는 watch 는 전체를 읽지 않는다.
table() { ps ${1:--ax} -o pid=,ppid=,pgid=,tpgid=,tty=,etime=,comm= 2>/dev/null; }

# 프로세스가 태어난 때. pid 는 재사용되므로 «그 프로세스» 라고 말하려면 둘을 함께 본다.
# 리눅스 ps 의 lstart 는 부를 때마다 1초씩 흔들려서 /proc 의 값을 쓴다.
born() {
  if [ -r "/proc/$1/stat" ]; then sed "s/.*) //" "/proc/$1/stat" 2>/dev/null | cut -d" " -f20
  else LC_ALL=C ps -o lstart= -p "$1" 2>/dev/null | tr -s " " "_"; fi
}

# 프로세스가 서 있는 폴더. lsof 는 C 로케일에서 한글 경로를 \x.. 로 바꿔 적으므로 로케일을 준다.
folder() {
  if [ -d /proc/self ]; then readlink "/proc/$1/cwd" 2>/dev/null
  else LC_ALL=en_US.UTF-8 PATH=$PATH:/usr/sbin lsof -a -d cwd -p "$1" -Fn 2>/dev/null | sed -n "s/^n//p" | head -1; fi
}

# 프로세스 환경변수 하나. 맥은 자기 셸(/bin/zsh)의 환경을 보여 주지 않는다. 그때는 빈 값이다.
envof() {
  if [ -d /proc/self ]; then tr "\000" "\n" 2>/dev/null <"/proc/$1/environ" | sed -n "s/^$2=//p" | head -1
  else ps -wwE -o command= -p "$1" 2>/dev/null | tr " " "\n" | sed -n "s/^$2=//p" | head -1; fi
}

tm() { PATH=$wide tmux "$@" 2>/dev/null; }

# 한 번에 바꿔 쓴다. 읽는 쪽이 반만 적힌 파일을 보지 않는다.
put() { (umask 077; printf "%s\n" "$2" >"$1.$$" && mv -f "$1.$$" "$1") 2>/dev/null; }

# 표의 이름 칸은 «/경로/tmux», «tmux: client», «-zsh», «sshd-session: 사용자» 처럼 온다. 앞 낱말의 끝만 남긴다.
names='function nm(l, i) { for (i = 1; i < 7; i++) sub(/^ *[^ ]+/, "", l); sub(/^ +/, "", l); sub(/[ :].*/, "", l); sub(/.*\//, "", l); sub(/^-/, "", l); return l }'

claimed() {
  p=; b=; read -r p b 2>/dev/null <"$1" || return 1
  [ -n "$b" ] && kill -0 "$p" 2>/dev/null && [ "$(born "$p")" = "$b" ]
}

claim() {
  (umask 077; mkdir -p "$d") 2>/dev/null; chmod 700 "$d" 2>/dev/null || { echo unsupported; return; }
  find "$d" -type f -mtime +30 -exec rm -f {} + 2>/dev/null
  claimed "$d/$tok.claim" && { echo claimed; return; }
  t=$(table); [ -n "$t" ] || { echo unsupported; return; }
  # 후보: sshd 가 띄웠고, 터미널이 있고, 이 «maru ssh» 가 시작한 뒤에 태어난 프로세스. 어느 ssh 연결의 것인지는
  # 가리지 않는다. 거의 같이 연 두 칸은 연결을 나눠 쓰지 못하고 따로 맺을 때가 있어서, 이 연결만 보면 옆 칸의 셸
  # 하나만 보이고 그것을 내 것으로 잘못 적는다(실측 2026-12-26).
  c=$(printf "%s\n" "$t" | awk -v max="$since" "$names"'
    function age(e, a, n, s) { s = 0; n = split(e, a, "-"); if (n == 2) { s = a[1] * 86400; e = a[2] } n = split(e, a, ":"); return n == 3 ? s + a[1] * 3600 + a[2] * 60 + a[3] : s + a[1] * 60 + a[2] }
    function srv(p) { return index(cm[p], "sshd") == 1 || cm[p] == "dropbear" }
    { pp[$1] = $2; tt[$1] = $5; ag[$1] = age($6); cm[$1] = nm($0) }
    END { for (p in pp) if (index(tt[p], "?") == 0 && tt[p] != "-" && srv(pp[p]) && srv(p) == 0 && ag[p] <= max + 1) print p }')
  # 서버가 pane 신원을 받아 줬으면 그것이 답이다. 안 받아 줬거나 볼 수 없으면(맥의 /bin/zsh) «아직 주인 없는 셸이
  # 하나뿐» 일 때만 믿는다. 내 셸이 아직 안 떴는데 옆 칸의 셸 하나가 보이면 그것을 내 것으로 잘못 적게 되므로,
  # 내 셸이 뜨고도 남을 시간이 지난 뒤(settled)에만 이 길을 쓴다.
  pick=; last=; n=0
  for q in $c; do
    v=$(envof "$q" LC_MARU_PANE)
    if [ -n "$v" ]; then [ "$v" = "$nonce" ] && { pick=$q; break; }; continue; fi
    owned=0
    for f in "$d"/*.claim; do claimed "$f" && [ "$p" = "$q" ] && { owned=1; break; }; done
    [ $owned = 1 ] || { n=$((n + 1)); last=$q; }
  done
  [ -z "$pick" ] && [ $n = 1 ] && { [ "$settled" = 1 ] || { echo wait; return; }; pick=$last; }
  [ -n "$pick" ] || { [ $n = 0 ] && echo wait || echo ambiguous; return; }
  put "$d/$tok.claim" "$pick $(born "$pick")" && echo claimed || echo unsupported
}

# 여기부터 «지금 무엇을 하고 있나». 결과는 kind·dir·a·b·c·e·h 전역이다.
#   tmux          a=소켓 b=세션 이름 c=«클라이언트 pid 터미널» e=1이면 로그인 셸 자리가 곧 tmux h=UTF-8 여부
#   claude codex  a=대화 번호(?=여럿이라 모름) c=«pid 태어난 때» h=설정 폴더(기본값이면 빈 값)
in_tmux() {
  s=$(ps -o args= -p "$1" 2>/dev/null | sed -n "s/.* -S *\([^ ]*\).*/\1/p")
  r=$(envof "$1" TMUX_TMPDIR); r=${r:-${TMUX_TMPDIR:-/tmp}}
  for x in "$s" "$r/tmux-$(id -u)"/*; do
    [ -S "$x" ] || continue
    l=$(tm -S "$x" list-clients -F "#{client_pid}|#{client_utf8}|#{client_control_mode}|#{client_tty}|#{session_name}" | grep "^$1|")
    [ -n "$l" ] || continue
    IFS="|" read -r x1 h x2 x3 b <<EOF
$l
EOF
    [ "$x2" = 1 ] && return 1
    a=$x; c="$1 $x3"; return 0
  done
  return 1
}

# 실행 인자에서 대화 번호를 찾는다. 다른 근거가 없을 때만 쓴다.
arg_id() { ps -ww -o args= -p "$1" 2>/dev/null | sed -n "s/.* \(resume\|--resume\|-r\|--session-id\)[ =]\([0-9a-f]\{8\}-[0-9a-f-]\{27\}\).*/\2/p"; }

in_claude() {
  h=$(envof "$1" CLAUDE_CONFIG_DIR); a=
  s=${h:-$HOME/.claude}/sessions/$1.json
  if [ -r "$s" ]; then
    grep -q "\"kind\":\"interactive\"" "$s" || return 1
    a=$(grep -o "\"sessionId\":\"[A-Za-z0-9._-]*\"" "$s" | head -1 | cut -d"\"" -f4)
  else
    case " $(ps -ww -o args= -p "$1" 2>/dev/null) " in *" -p "* | *" --print "*) return 1 ;; esac
    a=$(arg_id "$1")
  fi
  a=${a:-?}; c="$1 $(born "$1")"
}

# codex 는 대화를 데몬이 돌려서 화면 쪽 프로세스에 대화 번호가 없다. 그래서 (1) 열어 둔 기록 파일,
# (2) 이 codex 가 뜬 뒤에 자란, 같은 폴더의 기록 파일이 하나뿐이면 그것, (3) 실행 인자 순으로 찾는다.
# 같은 폴더에 codex 가 둘이면 어느 쪽 기록인지 알 수 없다. 추측하지 않고 «?» 로 적는다.
in_codex() {
  skip=1
  for w in $(ps -ww -o args= -p "$1" 2>/dev/null); do
    [ $skip = 1 ] && { skip=0; continue; }
    case $w in
      exec | e | review | login | logout | mcp | mcp-server | app-server | sandbox | debug | apply | cloud | update | completion) return 1 ;;
      -*) ;;
      *) break ;;
    esac
  done
  h=$(envof "$1" CODEX_HOME); s=${h:-$HOME/.codex}/sessions; c="$1 $(born "$1")"
  uuid="s/.*rollout-.*-\([0-9a-f]\{8\}-[0-9a-f-]\{27\}\)\.jsonl.*/\1/p"
  if [ -d /proc/self ]; then a=$(ls -l "/proc/$1/fd" 2>/dev/null | sed -n "$uuid" | sort -u)
  else a=$(PATH=$PATH:/usr/sbin lsof -p "$1" -Fn 2>/dev/null | sed -n "$uuid" | sort -u); fi
  case $a in ???*[[:space:]]*) a= ;; ?*) return 0 ;; esac
  # «뜬 뒤» 는 find -newer 로 가른다. 기준 파일의 시각을 codex 가 태어난 때로 맞춘다.
  if [ "$(cat "$d/$2.ref" 2>/dev/null)" != "$c" ]; then
    put "$d/$2.ref" "$c"
    touch -t "$(LC_ALL=C ps -o lstart= -p "$1" | awk '{ split($4, h, ":"); printf "%s%02d%02d%s%s.%s", $5, (index("JanFebMarAprMayJunJulAugSepOctNovDec", $2) + 2) / 3, $3, h[1], h[2], h[3] }')" "$d/$2.ref" 2>/dev/null
  fi
  w=$(folder "$1"); n=0
  while read -r r; do
    [ -n "$r" ] || continue
    l=$(head -1 "$r")
    case $l in *"\"cwd\":\"$w\""*) ;; *) continue ;; esac
    case $l in *"\"thread_source\":\"user\""*) ;; *"\"thread_source\":"* | *"\"subagent\":"* | *"\"source\":\"exec\""*) continue ;; esac
    n=$((n + 1)); a=$(printf "%s\n" "$r" | sed -n "$uuid")
  done <<EOF
$(find "$s" -type f -name "rollout-*.jsonl" -newer "$d/$2.ref" 2>/dev/null)
EOF
  [ $n = 0 ] && { a=$(arg_id "$1"); [ -n "$a" ]; return; }
  for x in $(ps -axo pid=,comm= 2>/dev/null | awk '{ l = $0; sub(/^ *[0-9]+ +/, "", l); sub(/[ :].*/, "", l); sub(/.*\//, "", l); if (l == "codex") print $1 }'); do
    read -r x1 x2 <<EOF
$(ps -o pgid=,tty= -p "$x" 2>/dev/null)
EOF
    case $x1:$x2 in :* | "$3":* | *"?"* | *:-) continue ;; esac
    [ "$(folder "$x")" = "$w" ] && n=2
  done
  [ $n = 1 ] || a="?"
}

look() {
  kind=shell; a=; b=; c=; e=; h=; here=$1; at=
  while read -r p up group name lead shell; do
    [ -n "$p" ] || continue
    a=; b=; c=; h=
    case $name in
      tmux) in_tmux "$p" && { kind=tmux; [ "$p" = "$1" ] && e=1; break; } ;;
      claude) in_claude "$p" && { kind=claude; at=$p; break; } ;;
      codex) in_codex "$p" "$2" "$group" && { kind=codex; at=$p; break; } ;;
    esac
    [ "$lead" = 1 ] && [ "$shell" -gt 0 ] && here=$shell
  done <<EOF
$(printf "%s\n" "$t" | awk -v r="$1" "$names"'
  function sh(p) { return match(cm[p], /^(zsh|bash|sh|dash|ksh|fish|tcsh|csh|nu|pwsh)$/) }
  { pp[$1] = $2; gp[$1] = $3; cm[$1] = nm($0); if ($1 == r) g = $4 }
  END { if (g > 0) for (p in gp) if (gp[p] == g) print p, pp[p], g, (cm[p] == "" ? "-" : cm[p]), (p == g), (sh(p) ? p : sh(pp[p]) ? pp[p] : 0) }')
EOF
  [ $kind = shell ] && { a=; b=; c=; h=; }
  dir=; [ -n "$at" ] && dir=$(folder "$at")
  [ -n "$dir" ] || dir=$(folder "$here"); [ -n "$dir" ] || dir=$(folder "$1")
  case $dir in /*) ;; *) dir= ;; esac
}

watch() {
  # 연결이 닫히면 표준 입력이 끝난다. 그때 바로 죽어야 한다. 남아 있으면 사용자가 exit 를 쳐도
  # 연결을 쥔 ssh 가 이 세션을 기다리느라 끝나지 않는다.
  me=$$; exec 3<&0; { cat <&3 >/dev/null; kill $me; } 2>/dev/null & exec 3<&- >/dev/null 2>&1
  settle=" "
  while :; do
    live=
    for f in "$d"/*.claim; do
      claimed "$f" || continue
      root=$p; live="$live $p"; id=${f##*/}; id=${id%.claim}
      t=$(table "-t $(ps -o tty= -p "$root" 2>/dev/null)")
      [ -n "$t" ] || continue
      look "$root" "$id"
      new=$(printf "%s\n" "$kind" "$dir" "$a" "$b" "$c" "$e" "$h")
      old=$(cat "$d/$id.state" 2>/dev/null)
      # 끊기는 순간에는 claude 가 먼저 죽고 셸이 잠깐 남을 수 있다. 그 틈의 «그냥 셸» 을 믿지 않도록
      # 셸로 내려가는 변화는 두 번 이어서 봤을 때만 적는다. 그 사이에 원래대로 돌아왔으면(Ctrl-Z 뒤 fg) 다시 센다.
      if [ $kind = shell ] && [ -n "$old" ] && [ "${old%%
*}" != shell ]; then
        case $settle in *" $id "*) ;; *) settle="$settle$id "; continue ;; esac
      fi
      case $settle in *" $id "*) settle="${settle%%" $id "*} ${settle#*" $id "}" ;; esac
      [ "$new" = "$old" ] || put "$d/$id.state" "$new"
    done
    [ -n "$live" ] || exit 0
    i=0
    while [ $i -lt 10 ]; do
      sleep 0.5 || sleep 1
      for p in $live; do kill -0 "$p" || exit 0; done
      i=$((i + 1))
    done
  done
}

login() {
  unset SHLVL
  case ${SHELL##*/} in
    zsh | bash | sh | dash | ksh | fish | tcsh | csh | nu) exec "$SHELL" -l ;;
    ?*) exec "$SHELL" ;;
  esac
  exec /bin/sh -l
}

# 옛 에이전트가 아직 살아 있으면(서버가 끊긴 줄 모르면) 먼저 끝낸다. 한 대화를 둘이 쓰면 기록이 엉킨다.
# 서버가 끊긴 것을 알아차렸을 때 보내는 것과 같은 신호(HUP)다.
retire() {
  for s in HUP HUP TERM; do
    [ -n "$2" ] && [ "$(born "$1")" = "$2" ] || return 0
    kill -$s "$1" 2>/dev/null
    i=0
    while [ $i -lt 15 ]; do kill -0 "$1" 2>/dev/null || return 0; sleep 0.2 || sleep 1; i=$((i + 1)); done
  done
  [ "$(born "$1")" != "$2" ]
}

# 기록 끝부분에서 마지막 값을 찾는다. 도구 출력이 길면 뒤로 밀리므로 1→4→16 MiB 로 넓힌다.
tail_find() {
  for k in 1 4 16; do
    r=$(tail -c "$((k * 1048576))" "$1" 2>/dev/null | grep "$2" | tail -1)
    [ -n "$r" ] && break
  done
  printf "%s" "$r"
}
field() { printf "%s" "$1" | grep -o "$2\"[A-Za-z0-9._-]*\"" | head -1 | sed "s/.*\"\([^\"]*\)\"$/\1/"; }

# 이어서 띄울 명령을 cmd 에 만든다. 들어가는 값은 모두 [A-Za-z0-9._-] 뿐이라 인용이 필요 없다.
# 권한 모드·모델을 기록대로 되살리는 규칙은 agent_session_archive.resumeArgvFor 와 같다.
claude_cmd() {
  cmd="command claude --resume"; [ "$a" = "?" ] && return 0
  f=; for x in "${h:-$HOME/.claude}"/projects/*/"$a.jsonl"; do [ -s "$x" ] && f=$x; done
  [ -n "$f" ] || return 1
  cmd="$cmd $a"
  m=$(field "$(tail_find "$f" "\"permissionMode\":\"")" "\"permissionMode\":")
  case $m in acceptEdits | auto | bypassPermissions | manual | dontAsk | plan) cmd="$cmd --permission-mode $m" ;; esac
  m=$(field "$(tail_find "$f" "\"message\":{\"model\":\"[A-Za-z0-9]")" "\"message\":{\"model\":")
  [ -n "$m" ] && [ ${#m} -le 64 ] && cmd="$cmd --model $m"
  return 0
}
codex_cmd() {
  cmd="command codex resume"; [ "$a" = "?" ] && return 0
  f=$(find "${h:-$HOME/.codex}/sessions" -type f -name "rollout-*-$a.jsonl" 2>/dev/null | head -1)
  [ -s "$f" ] || return 1
  cmd="$cmd $a"
  l=$(tail_find "$f" "\"type\":\"turn_context\"")
  m=$(field "$l" "\"approval_policy\":")
  case $m in untrusted | on-failure | on-request | never) cmd="$cmd --ask-for-approval $m" ;; esac
  m=$(field "$l" "\"sandbox_policy\":{\"type\":")
  case $m in read-only | workspace-write | danger-full-access) cmd="$cmd --sandbox $m" ;; esac
  m=$(field "$l" "\"model\":")
  [ -n "$m" ] && [ ${#m} -le 64 ] && cmd="$cmd --model $m"
  return 0
}

resume() {
  kind=; dir=; a=; b=; c=; e=; h=
  [ -r "$d/$tok.state" ] && { read -r kind; IFS= read -r dir; read -r a; IFS= read -r b; read -r c; read -r e; read -r h; } <"$d/$tok.state"
  put "$d/$tok.claim" "$$ $(born $$)"
  case $dir in /*) cd "$dir" 2>/dev/null ;; esac
  case $a in *[[:space:]]*) kind=shell ;; esac
  case $kind in
    tmux)
      if tm -S "$a" has-session -t "=$b"; then
        # 서버가 끊긴 줄 모르면 옛 화면이 아직 붙어 있다. 창 크기가 거기에 묶이지 않게 그것만 떼어 낸다.
        tm -S "$a" list-clients -F "#{client_pid} #{client_tty}" | grep -qxF "$c" && tm -S "$a" detach-client -t "${c#* }"
        u=-u; [ "$h" = 0 ] && u=
        [ "$e" = 1 ] && PATH=$wide exec tmux $u -S "$a" attach-session -t "=$b"
        PATH=$wide tmux $u -S "$a" attach-session -t "=$b"
      fi ;;
    claude | codex)
      case ${SHELL##*/} in
        zsh | bash | sh | dash | ksh | fish) flags="-l -i"; back="$SHELL -l -i" ;;
        tcsh | csh) flags=-i; back="$SHELL -l" ;;
        *) login ;;
      esac
      case $SHELL in *[!A-Za-z0-9/._+-]*) login ;; esac
      if retire $c && ${kind}_cmd; then
        # csh 에는 command 가 없다.
        [ "$flags" = -i ] && cmd=${cmd#command }
        [ -n "$h" ] && { [ $kind = claude ] && export CLAUDE_CONFIG_DIR="$h" || export CODEX_HOME="$h"; }
        unset SHLVL
        # 대화형 로그인 셸을 거친다. claude 가 있는 PATH 는 사용자의 셸 설정이 만들기 때문이다.
        exec "$SHELL" $flags -c "$cmd; exec $back"
      fi ;;
  esac
  login
}

case $mode in claim) claim ;; watch) watch ;; resume) resume ;; esac
