#!/bin/sh
# W4d② 앱 안 시험기(CI 밖 — CEF SDK 가 필요하다): Chromium 탭 입력을 AppKit 쪽에서 넣고 페이지가 받은 DOM 이벤트로
# 판정한다. W4b·W4c 스모크는 대본이 ABI 를 곧바로 불렀다 — 여기서는 그 위의 Swift 한 겹을 탄다:
#   - 키: 진짜 키 이벤트를 앱 자기 프로세스에만 보낸다(`post` — 창 서버 → NSApp.sendEvent → keyDown·interpretKeyEvents).
#     다른 앱으로 새지 않고 앱이 비활성이어도 닿는다. **비활성 앱에는 키 창이 없어 ⌘ 조합은 view 의 performKeyEquivalent 를
#     건너뛰고 메뉴로 간다**(실측) — ⌘A·⌘D·⌘⌥← 는 메뉴 key equivalent 로, view 가 먼저 받는 ⌘Z·⌘⇧P 는 AppKit 순서를 대본이
#     밟는 `key` 로 넣는다. 진짜 performKeyEquivalent 경로는 `--live` 가 본다.
#   - 마우스: 터미널 view 의 마우스 메서드를 NSEvent 로 부른다(view → Swift 좌표·버튼·클릭 수 변환 → ABI). 창 hitTest 한
#     겹만 건너뛴다 — 비활성 앱의 창에 클릭을 보내면 창 활성화가 먹거나 앱이 앞으로 올라와 포커스를 빼앗는다.
#   - 커서·후보창 자리·오버레이는 앱 안에서 잰다(`cursor`·`imerect`·`overlay`). 조합은 입력기 콜백을 직접 부른다(진짜
#     입력기는 비활성 앱에서 조합하지 않는다 — `--live`).
# 사용자 작업을 방해하지 않는다: 앱을 앞으로 올리지 않고, 시스템 입력 소스·클립보드·포인터를 건드리지 않는다.
# 좌표 배율 판정(두 클릭 100 pt → 100 CSS px)은 2배 화면에서만 판별력이 있다 — 1배 화면에서는 배율을 무시해도 같다.
#
# `--live`(자리 비움 모드): 진짜 macOS 한글 입력기는 maru 가 맨 앞 앱이고 키가 HID 로 들어올 때만 조합한다. 이 모드는
# maru 를 앞으로 올리고 시스템 입력 소스를 한글 2벌식으로 바꾸고 진짜 키·포인터·클립보드(⌘C·⌘V)를 쓴다 — **자리를 비웠을
# 때만** 돌린다. 끝나면(앱이 죽어도) 입력 소스·클립보드·앞 앱을 되돌린다 — 사용자가 그 사이 바꾼 것은 덮지 않는다.
set -eu
# 시험 앱이 격리 HOME 밖에 쓰지 않게 — 이 변수들은 HOME 보다 먼저 읽힌다(에이전트 훅 설치 자리 `CLAUDE_CONFIG_DIR`·`CODEX_HOME`, 컨트롤
# 소켓·캐시 `XDG_CACHE_HOME`, 설정 `MARU_CONFIG`). 필요한 단계는 제 값을 따로 준다.
unset CLAUDE_CONFIG_DIR CODEX_HOME XDG_CACHE_HOME XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME MARU_CONFIG MARU_PANE_ID

live=0
[ "${1:-}" = "--live" ] && live=1

sidecar_dir="$PWD/zig-out/web-sidecar"
app=./zig-out/bin/maru-macos-app
bundle="$PWD/zig-out/Maru.app"
test -x "$sidecar_dir/maru-web-host" || { echo "web-osr tester: build the sidecar first (mise run web-sidecar)" >&2; exit 2; }
test -x "$app" || { echo "web-osr tester: build the app first (zig build macos-app-build)" >&2; exit 2; }
if [ "$live" = 1 ]; then
    test -d "$bundle" || { echo "web-osr tester: build the app first (zig build macos-app-build)" >&2; exit 2; }
fi
keep=${MARU_WEB_OSR_TESTER_KEEP:-}
[ -z "$keep" ] || [ ! -e "$keep" ] || { echo "web-osr tester: MARU_WEB_OSR_TESTER_KEEP=$keep already exists" >&2; exit 2; }

# 이 셸이 무엇이든 띄우기 전부터 있던 자식 — 부른 쪽이 `&` 로 띄운 작업(zsh 가 `-c` 의 마지막 명령을 exec 하면 그 작업이 이
# 대본의 자식이 된다 — 실측)은 이 실행의 것이 아니니 정리에서 뺀다.
inherited=" $(ps -ax -o pid=,ppid= | awk -v p=$$ '$2==p {printf "%s ", $1}')"
root=$(mktemp -d "/tmp/maru-web-osr-tester.XXXXXX")
server_pid=""
app_pid=""
watchdog_pid=""
clip_saved=0
restore_exe="$root/input-source-restore"
# 어떤 프로세스의 자손 pid 들(정리가 쓴다 — 이름으로 찾지 않는다; 같은 기계의 다른 실행·다른 maru 를 건드리지 않게).
descendants() { for k in $(ps -ax -o pid=,ppid= | awk -v p="$1" '$2==p {print $1}'); do echo "$k"; descendants "$k"; done; }
# 이 대본이 띄운 것과 그 자손(물려받은 자식과 그 아래는 뺀다).
own_descendants() { for k in $(ps -ax -o pid=,ppid= | awk -v p=$$ '$2==p {print $1}'); do case "$inherited" in *" $k "*) continue ;; esac; echo "$k"; descendants "$k"; done; }
# 이 실행의 session host(인자로 준 owner.lock 을 쥔 pid — 앱에서 떨어져 launchd 아래로 간다)와 그 자손(pane 셸).
# 인자가 없으면 아무것도 내지 않는다(`lsof -t` 는 이름 없이 부르면 기계의 모든 pid 를 낸다).
session_hosts() { [ $# -gt 0 ] || return 0; for h in $(lsof -t "$@" 2>/dev/null); do echo "$h"; descendants "$h"; done; }
# argv[0](`ps comm` — 마지막 열이어야 잘리지 않는다)이 $1 폴더 안 경로인 프로세스(launchd 아래로 넘어간 것도 — 이름이 아니라 위치).
# `/tmp` 는 `/private/tmp` 로도 뜬다. $2 가 있으면 argv[0] 이 그것으로 끝나는 것만.
procs_under() {
    [ -n "$1" ] || return 0
    ps -ax -o pid=,comm= | awk -v a="$1/" -v b="/private$1/" -v s="${2:-}" '{p = $1; sub(/^ *[0-9]+ /, "");
        if ((index($0, a) == 1 || index($0, b) == 1) && (s == "" || substr($0, length($0) - length(s) + 1) == s)) print p}'
}
cleanup() {
    trap '' INT HUP TERM # 정리 도중 또 온 시그널이 정리를 끊지 않게(EXIT trap 안의 exit 는 정리를 다시 돌리지 않는다)
    [ -n "${root:-}" ] || return 0
    # 이 실행이 띄운 것만 끈다: 이 대본의 자손, 이 실행의 session host 와 그 자손, argv[0] 이 이 실행의 폴더 안인 것(앱보다 오래
    # 남아 launchd 아래로 넘어간 sidecar 실행 사본·CEF helper). `--live` 의 앱은 `open` 으로 떠 자손이 아니다 —
    # 전처럼 `app_pid` 에 TERM 만 보낸다(TERM 도 앱의 복원을 부르지 않는다 — 아래 복원 도구·pbcopy 가 되돌린다).
    kids="$(own_descendants) $(session_hosts "$root"/session-host/session-host/hosts/*/owner.lock)"
    [ -n "$watchdog_pid" ] && kill "$watchdog_pid" 2>/dev/null || true
    [ -n "$app_pid" ] && kill "$app_pid" 2>/dev/null || true
    [ -n "$server_pid" ] && kill "$server_pid" 2>/dev/null || true
    sleep 2
    # 그 2 초 사이에 새로 뜬 것(다시 띄운 sidecar·막 뜬 session host)도
    kids="$kids $(own_descendants) $(session_hosts "$root"/session-host/session-host/hosts/*/owner.lock)"
    for k in $kids; do kill -KILL "$k" 2>/dev/null || true; done
    for k in $(procs_under "$root"); do kill -KILL "$k" 2>/dev/null || true; done # 그 KILL 뒤에 남은 것을 본다
    if [ "$live" = 1 ]; then
        # 앱이 되돌리지 못하고 죽었으면(SIGTERM·SIGKILL 은 applicationWillTerminate 를 안 부른다) 입력 소스(우리가 고른
        # 소스일 때만 — 복원 도구의 규칙)를 되돌린다. 클립보드 글은 앱이 ⌘C 를 보냈는데(`live clipboard-touched`) 되돌렸다는
        # 보고가 없고, 시작 전 클립보드가 글이었을 때만 — 글이 아닌 클립보드(그림·파일)는 pbcopy 로 되살릴 수 없어 비우지
        # 않는다.
        [ -f "$root/input-source-restore.json" ] && [ -x "$restore_exe" ] && "$restore_exe" "$root/input-source-restore.json" || true
        if [ "$clip_saved" = 1 ] && [ -s "$root/clip.txt" ] && grep -q '^live clipboard-touched' "$root/report" 2>/dev/null &&
            ! grep -q '^live restored' "$root/report"; then
            pbcopy < "$root/clip.txt" || true
        fi
    fi
    # 실패를 들여다볼 때: MARU_WEB_OSR_TESTER_KEEP=<없는 디렉터리> 면 로그를 거기 남긴다.
    [ -n "$keep" ] && cp -R "$root" "$keep" || true
    rm -rf "$root" || true # 정리 안에서도 set -e 가 걸린다 — 지우기 실패가 통과한 실행을 1 로 바꾸지 않게
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

port=$((20000 + $$ % 20000))
cat > "$root/server.py" <<'PY'
import http.server, sys
log = open(sys.argv[2], 'a', buffering=1)
# 위 절반은 textarea(키·조합·포커스), 아래 절반은 링크(손가락 커서·클릭하면 #b 로 — 뒤로 버튼 판정)이자 스크롤 칸이다.
# 페이지마다 인스턴스 id(p)를 실어 창이 둘일 때 어느 페이지가 받았는지 가르고, 순번(s)을 실어 요청이 병렬 연결로 뒤바뀌어
# 도착해도 페이지가 보낸 순서로 판정한다.
PAGE = ("<!doctype html><title>tester</title><style>html,body{margin:0;height:100%}"
    "textarea{display:block;width:100%;height:50%;box-sizing:border-box;margin:0;font:24px sans-serif}"
    "#l{display:block;height:50%;overflow:auto;background:#dde}#l div{height:3000px}</style>"
    "<body><textarea id=t></textarea><a id=l href='#b'><div></div></a><script>"
    "var P=Math.random().toString(36).slice(2,8),S=0,t=document.getElementById('t'),l=document.getElementById('l');"
    "function ping(q){new Image().src='/ev?p='+P+'&s='+(++S)+'&'+q+'&t='+Date.now()}"
    "t.addEventListener('keydown',function(e){ping('e=kd&k='+encodeURIComponent(e.key)+'&c='+(e.ctrlKey?1:0)+'&m='+(e.metaKey?1:0))});"
    "t.addEventListener('input',function(e){ping('e=val&v='+encodeURIComponent(t.value)+'&comp='+(e.isComposing?1:0))});"
    "t.addEventListener('compositionend',function(e){ping('e=cend&d='+encodeURIComponent(e.data))});"
    "t.addEventListener('focus',function(){ping('e=focus')});t.addEventListener('blur',function(){ping('e=blur')});"
    "addEventListener('mousedown',function(e){ping('e=down&x='+e.clientX+'&y='+e.clientY+'&b='+e.button)});"
    "addEventListener('click',function(e){ping('e=click&x='+e.clientX+'&y='+e.clientY+'&d='+e.detail)});"
    "addEventListener('dblclick',function(e){ping('e=dblclick&d='+e.detail)});"
    "addEventListener('contextmenu',function(e){e.preventDefault();ping('e=contextmenu')});"
    "addEventListener('auxclick',function(e){if(e.button==1)ping('e=aux')});"
    "var out=false,held=false,mv=0;addEventListener('mousemove',function(e){if(!(e.buttons&1)){held=false;if(Date.now()-mv>300){mv=Date.now();ping('e=mv')}return}"
    "if(!held){held=true;ping('e=bmove&x='+e.clientX+'&y='+e.clientY)}if(e.clientX<0&&!out){out=true;ping('e=dragout&x='+e.clientX)}});"
    "addEventListener('hashchange',function(){ping('e=hash&h='+encodeURIComponent(location.hash))});"
    "requestAnimationFrame(function(){requestAnimationFrame(function(){ping('e=ready')})});"
    "</script>").encode()
# W5a: 대화상자·파일 선택 — 위쪽 단추 일곱(본문 좌표 x 0·100·…·600, 폭 100·높이 80): 대화상자 셋 차례로 · 파일 하나(.txt) ·
# 여러 개 · 폴더 · 3 초 뒤 alert · 떠나기 확인 걸기(사용자 동작 뒤에 건 확인만 Chromium 이 묻는다) · alert 넷 이어서(억제).
DIALOGS = ("<!doctype html><title>dialogs</title><style>html,body{margin:0;height:100%}.b{position:absolute;top:0;width:100px;height:80px}</style>"
    "<button class=b id=a style='left:0'>chain</button><input class=b id=f1 type=file accept='.txt' style='left:100px'>"
    "<input class=b id=f2 type=file multiple style='left:200px'><input class=b id=f3 type=file webkitdirectory style='left:300px'>"
    "<button class=b id=l style='left:400px'>later</button><button class=b id=u style='left:500px'>arm</button>"
    "<button class=b id=o style='left:600px'>loop</button><script>"
    "var P=Math.random().toString(36).slice(2,8),S=0;function ping(q){new Image().src='/ev?p='+P+'&s='+(++S)+'&'+q+'&t='+Date.now()}"
    "document.getElementById('a').onclick=function(){alert('첫 줄\\n둘째 줄');ping('e=alert-done');var c=confirm('확인할까요');ping('e=confirm&r='+c);"
    "var p=prompt('이름','기본값');ping('e=prompt&r='+encodeURIComponent(String(p)))};"
    "function files(id,tag){var el=document.getElementById(id);el.addEventListener('change',function(){var fs=Array.from(el.files);"
    "var n=fs.map(function(x){return x.name}).sort();Promise.all(fs.map(function(x){return x.arrayBuffer()})).then(function(bs){var t=0;"
    "bs.forEach(function(b){t+=b.byteLength});ping('e=files&w='+tag+'&n='+fs.length+'&names='+encodeURIComponent(n.join(','))+'&len='+t)})})}"
    "files('f1','one');files('f2','many');files('f3','folder');"
    "document.getElementById('l').onclick=function(){setTimeout(function(){navigator.sendBeacon('/ev?p='+P+'&s='+(++S)+'&e=later-fired&t='+Date.now());alert('later');ping('e=later-done')},3000)};"
    "document.getElementById('o').onclick=function(){for(var i=0;i<4;i++)alert('loop '+i);ping('e=loop-done')};"
    "document.getElementById('u').onclick=function(){window.onbeforeunload=function(e){e.preventDefault();e.returnValue='x';return 'x'};ping('e=armed')};"
    "requestAnimationFrame(function(){requestAnimationFrame(function(){ping('e=ready')})});"
    "</script>").encode()
# W5b: 권한 — 위쪽 단추 일곱(본문 x 0·100·…·600): 알림 · MIDI sysex · 로컬 글꼴 · 화면 공유 · 창 관리 뒤 스스로 새로고침(묻는 동안
# 페이지가 떠나면 sheet 가 닫히는지) · 화면 공유 뒤 0.3 초에 창 관리(macOS 안내 뒤에 줄 선 요청) · 위치(W5b2).
PERMS = ("<!doctype html><title>perms</title><style>html,body{margin:0;height:100%}.b{position:absolute;top:0;width:100px;height:80px}</style>"
    "<button class=b id=n style='left:0'>notif</button><button class=b id=m style='left:100px'>midi</button>"
    "<button class=b id=f style='left:200px'>fonts</button><button class=b id=d style='left:300px'>display</button>"
    "<button class=b id=w style='left:400px'>leave</button><button class=b id=c style='left:500px'>chain</button>"
    "<button class=b id=g style='left:600px'>geo</button><button class=b id=k style='left:700px'>notify</button><script>"
    "var P=Math.random().toString(36).slice(2,8),S=0;function ping(q){new Image().src='/ev?p='+P+'&s='+(++S)+'&'+q+'&t='+Date.now()}"
    "function on(id,f){document.getElementById(id).onclick=f}function E(k){return function(e){ping('e='+k+'&r=err-'+e.name)}}"
    "on('n',function(){Notification.requestPermission().then(function(r){ping('e=notif&r='+r)})});"
    "on('m',function(){navigator.requestMIDIAccess({sysex:true}).then(function(){ping('e=midi&r=ok')},E('midi'))});"
    "on('f',function(){queryLocalFonts().then(function(f){ping('e=fonts&n='+f.length)},E('fonts'))});"
    "on('d',function(){navigator.mediaDevices.getDisplayMedia({video:true}).then(function(){ping('e=display&r=ok')},E('display'))});"
    "on('w',function(){getScreenDetails().then(function(){ping('e=screens&r=ok')},E('screens'));setTimeout(function(){location.reload()},1500)});"
    "on('c',function(){navigator.mediaDevices.getDisplayMedia({video:true}).then(function(){ping('e=display&r=ok')},E('display'));"
    "setTimeout(function(){getScreenDetails().then(function(){ping('e=screens&r=ok')},E('screens'))},300)});"
    "on('k',function(){Notification.requestPermission().then(function(r){var n=new Notification('새 소식',{body:'첫 줄\\n둘째 줄'});"
    "n.onclick=function(){ping('e=nclick')};ping('e=notified&r='+r)})});"
    "on('g',function(){navigator.geolocation.getCurrentPosition(function(p){ping('e=geo&r=at'+p.coords.latitude.toFixed(3)+','+p.coords.longitude.toFixed(3))},"
    "function(e){ping('e=geo&r=err'+e.code)},{timeout:8000})});"
    "requestAnimationFrame(function(){requestAnimationFrame(function(){ping('e=ready')})});"
    "</script>").encode()
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        log.write(self.path + "\n")
        body = PAGE if self.path == "/tester" else DIALOGS if self.path == "/dialogs" else PERMS if self.path == "/perms" else b""
        self.send_response(200); self.send_header('Content-Type', 'text/html; charset=utf-8'); self.send_header('Content-Length', str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_POST(self):
        # sendBeacon — alert 가 렌더러를 막기 전에 브라우저로 넘어가는 신호.
        log.write(self.path + "\n")
        self.rfile.read(int(self.headers.get('Content-Length') or 0))
        self.send_response(204); self.end_headers()
http.server.HTTPServer(('127.0.0.1', int(sys.argv[1])), H).serve_forever()
PY
python3 "$root/server.py" "$port" "$root/requests.log" &
server_pid=$!
sleep 1

fail() { echo "web-osr tester failed: $1" >&2; exit 1; }

# 앱이 멈춰 스모크 시간에 끝나지 않으면(메인 스레드 정지 등) 죽인다 — 자리 비움 모드에서 maru 가 입력 소스를 쥔 채 맨 앞에
# 남지 않게.
watchdog() { # $1=실행 ms
    [ -n "$app_pid" ] || return 0
    (sleep $(($1 / 1000 + 30)); kill "$app_pid" 2>/dev/null) &
    watchdog_pid=$!
}

run_app() { # $1=대본 $2=실행 ms, 나머지는 추가 환경(NAME=값)
    script=$1; ms=$2; shift 2
    rm -rf "$root/home" && mkdir -p "$root/home"
    : > "$root/requests.log"
    : > "$root/report"
    printf 'browser.engine = chromium\n' > "$root/config"
    set -- HOME="$root/home" CFFIXED_USER_HOME="$root/home" MARU_SESSION_HOST_ROOT="$root/session-host" MARU_CONFIG="$root/config" \
        MARU_WEB_PANEL=1 MARU_WEB_OSR_DIR="$sidecar_dir" MARU_WEB_OSR_TEST_URL="http://127.0.0.1:$port${page_path:-/tester}" \
        MARU_MACOS_APP_SMOKE_MS="$ms" MARU_WEB_OSR_TEST_INPUT="$script" MARU_WEB_OSR_TEST_REPORT="$root/report" \
        MARU_WEB_OSR_TEST_CONTEXT_MENU=cancel "$@"
    if [ "$live" = 1 ]; then
        # 셸에서 띄운 실행 파일은 맨 앞 앱이 되지 못한다 — LaunchServices 로 번들을 띄운다(CR6d 와 같은 길). 앱 pid 는 번들
        # 실행 파일 경로로 찾아 cleanup 이 죽인다(`open` 의 argv 에는 앱 pid 가 없다).
        count=$#
        for kv in "$@"; do set -- "$@" --env "$kv"; done
        shift "$count"
        before=$(pgrep -f "$bundle/Contents/MacOS/maru-macos-app" || true)
        /usr/bin/open -n -W --stdout "$root/app.out.log" --stderr "$root/app.log" "$@" "$bundle" &
        open_pid=$!
        for _ in $(seq 1 100); do
            for pid in $(pgrep -f "$bundle/Contents/MacOS/maru-macos-app" || true); do
                case " $before " in *" $pid "*) ;; *) app_pid=$pid ;; esac
            done
            [ -n "$app_pid" ] && break
            sleep 0.1
        done
        watchdog "$ms"
        wait "$open_pid" || true
        app_pid=""
    else
        env "$@" "$app" > "$root/app.log" 2>&1 &
        app_pid=$!
        watchdog "$ms"
        wait "$app_pid" || true
        app_pid=""
    fi
}

# 판정기: 페이지 이벤트를 `mark` 시각으로 단계에 나눈다(보고의 시각과 페이지의 Date.now() 는 같은 시계다).
cat > "$root/judge.py" <<'PY'
import sys, urllib.parse
req, report = sys.argv[1], sys.argv[2]
evs = []
for line in open(req):
    line = line.strip()
    if line.startswith('/ev?'):
        evs.append(dict(urllib.parse.parse_qsl(line[4:], keep_blank_values=True)))
# 도착 순서가 아니라 페이지가 보낸 순서(같은 ms 안은 순번).
evs.sort(key=lambda e: (int(e.get('t', 0)), int(e.get('s', 0))))
marks, lines = [], []
for line in open(report):
    parts = line.split()
    if parts and parts[0] == 'mark':
        marks.append((parts[1], int(parts[2])))
    lines.append(line.strip())
def phase(name):
    """그 mark 부터 다음 mark 까지의 페이지 이벤트."""
    names = [m[0] for m in marks]
    if name not in names:
        return []
    i = names.index(name)
    lo = marks[i][1]
    hi = marks[i + 1][1] if i + 1 < len(marks) else 1 << 62
    return [e for e in evs if lo <= int(e.get('t', 0)) < hi]
def after(name):
    """그 mark 에 이어진 보고 줄."""
    out, on = [], False
    for line in lines:
        if line.startswith('mark '):
            on = line.split()[1] == name
        elif on:
            out.append(line)
    return out
def kinds(es): return [e.get('e') for e in es]
def at(es, kind): return [e for e in es if e.get('e') == kind]
ok = True
def check(cond, what):
    global ok
    print(('PASS ' if cond else 'FAIL ') + what)
    ok = ok and cond
PY

if [ "$live" = 0 ]; then
# ── 자동(방해 없음) ────────────────────────────────────────────────────────────────────────────────────────────
# 좌표는 창 내용 view 의 (fx×폭 + dx, fy×높이 + dy) pt. 본문은 오른쪽 아래에 있고 fy 0.3 은 textarea, 0.8 은 링크, 0.147 은
# 본문 위의 주소창이다(Zig 가 받는 크롬 — 맨 위 28 pt 는 창 끌기 영역이라 AppKit 이 누름을 가져가고, 탭 줄의 탭을 끌면 탭이
# 옮겨지거나 분할돼 뒤 단계가 흔들린다). 키 번호: a=0 b=11 c=8 e=14 x=7 y=16 z=6 d=2 p=35 Enter=36 Backspace=51 Esc=53 ←=123, 수식자 shift=4
# ctrl=16 cmd=32 alt=8.
cat > "$root/auto.txt" <<'SCRIPT'
sleep 7000
mark keys
view down 0.6 0.3 0 0 0 1
view up 0.6 0.3 0 0 0 1
sleep 400
post 0
post 11
post 36
post 8
post 51
sleep 300
post 14 16
sleep 200
post 0 32
post 51
sleep 300
key 6 U+7A U+7A 32
sleep 400
mark ime
post 7
post 16
post 6
sleep 300
ime 2 m:U+3147
sleep 300
imerect
ime 36 i:U+3147 c:insertNewline:
sleep 300
mark clicks
view down 0.6 0.8 -60 0 0 1
view up 0.6 0.8 -60 0 0 1
view down 0.6 0.8 -60 0 0 2
view up 0.6 0.8 -60 0 0 2
sleep 300
view down 0.6 0.8 40 0 0 1
view up 0.6 0.8 40 0 0 1
sleep 300
mark right
view down 0.6 0.3 0 0 1 1
view up 0.6 0.3 0 0 1 1
sleep 300
mark middle
view down 0.6 0.3 0 0 2 1
view up 0.6 0.3 0 0 2 1
sleep 300
mark back
view down 0.6 0.8 0 0 3 1
view up 0.6 0.8 0 0 3 1
sleep 600
mark drag
view down 0.6 0.3 0 0 0 1
view drag 0.4 0.3 0 0 0 1
view drag 0.05 0.3 0 0 0 1
view up 0.05 0.3 0 0 0 1
sleep 300
mark cursor-link
view move 0.6 0.8 0 0 0 0
sleep 400
view move 0.6 0.8 1 0 0 0
sleep 100
cursor
mark cursor-text
view move 0.6 0.3 0 0 0 0
sleep 400
view move 0.6 0.3 1 0 0 0
sleep 100
cursor
mark cursor-out
view move 0.05 0.5 0 0 0 0
sleep 100
cursor
mark palette
key 35 U+50 U+50 36
sleep 600
view down 0.6 0.3 0 0 0 1
view up 0.6 0.3 0 0 0 1
post 0
sleep 300
mark palette-closed
post 53
sleep 600
post 11
sleep 400
mark toast
config browser.engine = webkit
menu Reload Config
sleep 800
overlay
view down 0.6 0.3 -50 0 0 1
view up 0.6 0.3 -50 0 0 1
sleep 400
overlay
view down 0.6 0.3 50 0 0 1
view up 0.6 0.3 50 0 0 1
sleep 400
mark lostup
view down 0.6 0.3 -50 0 0 1
view down 0.6 0.147 0 0 0 1
view up 0.6 0.147 0 0 0 1
sleep 300
view down 0.6 0.3 50 0 0 1
view up 0.6 0.3 50 0 0 1
sleep 400
mark outdrag
view down 0.6 0.147 0 0 0 1
view drag 0.6 0.3 0 0 0 1
view drag 0.6 0.5 0 0 0 1
view up 0.6 0.5 0 0 0 1
sleep 400
mark refocus
view down 0.6 0.3 0 0 0 1
view up 0.6 0.3 0 0 0 1
sleep 400
mark split
post 2 32
sleep 1000
post 0
sleep 400
mark split-back
post 123 40
sleep 600
post 11
sleep 400
mark newwindow
newwindow
sleep 3000
view down 0.6 0.3 0 0 0 1
view up 0.6 0.3 0 0 0 1
sleep 300
key 0 U+61
sleep 600
mark end
SCRIPT
run_app "$root/auto.txt" 40000
cat "$root/report"
python3 - "$root/requests.log" "$root/report" "$root/judge.py" <<'PY' || fail "the Chromium tab did not get the AppKit input as expected"
import sys
exec(open(sys.argv[3]).read())
names = [m[0] for m in marks]
t_new = marks[names.index('newwindow')][1] if 'newwindow' in names else 1 << 62
first = {e['p'] for e in evs if int(e['t']) < t_new}
check(len(first) == 1, f'one page instance until the new window (no reload in between: {sorted(first)})')
readies = [e['p'] for e in evs if e.get('e') == 'ready']
check(len(readies) == 2 and len(set(readies)) == 2, f'exactly two page loads — the first window and the new window ({readies})')
P0 = next(iter(first)) if first else None
def mine(name): return [e for e in phase(name) if e.get('p') == P0]

k = mine('keys')
downs = at(k, 'down')
check(bool(downs) and 'focus' in kinds(k), 'a click through the view mouseDown focuses the textarea')
X0, Y0 = (int(downs[0]['x']), int(downs[0]['y'])) if downs else (0, 0)
press = [l.split() for l in after('keys') if l.startswith('view down')]
OX, OY = (int(press[0][2]) - X0, int(press[0][3]) - Y0) if press else (0, 0)
kd = [e['k'] for e in at(k, 'kd')]
vals = [e['v'] for e in at(k, 'val')]
check(kd[:5] == ['a', 'b', 'Enter', 'c', 'Backspace'], f'real key events reach the page in order (window server → keyDown → interpretKeyEvents: {kd[:5]})')
check('ab\nc' in vals and vals[vals.index('ab\nc') + 1:][:1] == ['ab\n'], 'typing, Enter (newline) and Backspace edit the textarea')
check(any(e['k'] == 'e' and e['c'] == '1' for e in at(k, 'kd')), '⌃E arrives as key e with ctrlKey')
empty = vals.index('') if '' in vals else -1
check(empty >= 0, '⌘A (menu key equivalent → select all) then Backspace empties the textarea')
check(empty >= 0 and 'ab\n' in vals[empty + 1:], '⌘Z (AppKit order: view performKeyEquivalent → page undo) restores the text')
check(not any(e['m'] == '1' for e in at(k, 'kd')), 'the ⌘ chords maru handles send no page keydown')

i = mine('ime')
rect = [l.split() for l in after('ime') if l.startswith('imerect')]
rx, ry, rw, rh = map(int, rect[0][1:5]) if rect else (-1, -1, 0, 0)
# 조합은 글자 몇 개 뒤다 — 사각형이 없을 때의 폴백(페이지 원점)과 갈리게 원점에서 오른쪽으로 떨어져 있어야 한다.
check(OX + 25 <= rx <= OX + 200 and OY <= ry <= OY + 120 and rh > 0,
      f'the input method places candidates at the composition, not at the page origin (rect {rx},{ry} {rw}x{rh}, page origin {OX},{OY})')
check(any(e['d'] == 'ㅇ' for e in at(i, 'cend')), 'the composition commits into the page')

c = mine('clicks')
check(any(e['d'] == '2' for e in at(c, 'dblclick')), 'a double click (NSEvent clickCount 2) reaches as dblclick detail 2')
xs = sorted({int(e['x']) for e in at(c, 'click')})
check(len(xs) == 2 and abs(xs[1] - xs[0] - 100) <= 1, f'two clicks 100 pt apart land 100 CSS px apart (view pt → backing px → DIP: {xs})')
r, m = mine('right'), mine('middle')
check('contextmenu' in kinds(r) and 'aux' not in kinds(r), f'a right click (rightMouseDown) reaches as contextmenu ({kinds(r)})')
check('aux' in kinds(m) and 'contextmenu' not in kinds(m), f'a middle click (otherMouseDown button 2) reaches as auxclick ({kinds(m)})')
check(any(e['h'] == '#b' for e in at(c, 'hash')), 'clicking the link navigates (#b)')
check(any(e['h'] == '' for e in at(mine('back'), 'hash')), 'the back mouse button (otherMouseDown button 3) takes the tab back')
check(any(int(e['x']) < 0 for e in at(mine('drag'), 'dragout')), 'a drag from the page past its left edge keeps going to the page (clientX < 0)')

# 앞 단계가 기억시킨 커서와 다른 것을 바라게 차례를 짰다(글 → 링크 → 글 → 밖).
for name, want in (('cursor-link', 'hand'), ('cursor-text', 'ibeam'), ('cursor-out', 'arrow')):
    got = [l.split()[1] for l in after(name) if l.startswith('cursor ')]
    check(got[-1:] == [want], f'hover cursor over {name[7:]} is {want} ({got})')

pal = mine('palette')
check('blur' in kinds(pal) and not any(x in kinds(pal) for x in ('down', 'click', 'kd')),
      f'⌘⇧P (AppKit order: view performKeyEquivalent → web key route → app action) opens the palette: the page blurs and gets no click or key ({kinds(pal)})')
closed = mine('palette-closed')
check('focus' in kinds(closed) and any(e['k'] == 'b' for e in at(closed, 'kd')), 'Esc closes it: the page gets focus and keys back')

ov = [l.split()[1] for l in after('toast') if l.startswith('overlay ')]
t = at(mine('toast'), 'down')
check(ov == ['true', 'false'], f'Reload Config with a changed engine shows the notice toast and the first click closes it ({ov})')
check(len(t) == 1 and abs(int(t[0]['x']) - (X0 + 50)) <= 1, f'that first click does not reach the page, the second does ({[e["x"] for e in t]})')
lu = mine('lostup')
check([int(e['x']) for e in at(lu, 'down')] == [X0 - 50, X0 + 50] and [int(e['x']) for e in at(lu, 'click')] == [X0 + 50],
      f'a press on the page whose release was lost: a press outside (address bar) starts a new gesture there, not a page drag ({[(e["e"], e.get("x"), e.get("y")) for e in lu]})')
td = mine('outdrag')
check(not any(x in kinds(td) for x in ('down', 'click', 'bmove', 'mv', 'dragout')), f'a drag that starts outside the page (address bar) and crosses it sends the page nothing ({kinds(td)})')
check('focus' in kinds(mine('refocus')), 'clicking the page again gives it focus back')
sp = mine('split')
check('blur' in kinds(sp) and 'kd' not in kinds(sp), f'⌘D (menu) splits to a terminal pane: the page blurs and typing does not reach it ({kinds(sp)})')
back = mine('split-back')
check('focus' in kinds(back) and any(e['k'] == 'b' for e in at(back, 'kd')), '⌘⌥← (menu) back to the web pane: focus and keys return')
nw = phase('newwindow')
old = [e for e in nw if e.get('p') == P0]
ready1 = [e for e in nw if e.get('e') == 'ready' and e.get('p') != P0]
P1 = ready1[0]['p'] if ready1 else None
new = [e for e in nw if e.get('p') == P1]
new_down = at(new, 'down')
check(set(kinds(old)) <= {'blur'}, f'a click and a key in a new window at the same place do not reach the first window page ({kinds(old)})')
check(P1 is not None and bool(new_down) and int(ready1[0]['t']) <= int(new_down[0]['t']) and any(e['k'] == 'a' for e in at(new, 'kd')),
      f'they reach the new window own Chromium tab, loaded before the click ({kinds(new)})')
check(not any(l.startswith(('menu-missing', 'post-refused')) for l in lines), 'every scripted step ran')
sys.exit(0 if ok else 1)
PY

# ── W5a: Chromium 탭의 JS 대화상자·파일 선택이 maru 창에 붙는 sheet 로 ─────────────────────────────────────────────
# 대본이 sheet 를 읽고(`sheet`) 단추를 누른다(`sheet-answer` — 입력칸을 채우고 performClick). 비활성 앱의 열기 창은 대본이 고를
# 수 없어 `file-answer` 가 열기 창만 건너뛰고 같은 길(ABI·Zig·sidecar·폴더 펼치기)로 답한다. 본문 원점은 창 내용 view 의
# (188,112) pt — 단추 중심은 본문 (50+100k, 40).
mkdir -p "$root/pick/folder/sub"
printf 'hello' > "$root/pick/a.txt"
printf 'maru!!' > "$root/pick/b.txt"
printf '1' > "$root/pick/folder/x.txt"
printf '22' > "$root/pick/folder/sub/y.txt"
printf 'zzz' > "$root/pick/folder/.hidden"
mkdir -p "$root/outside"
printf 'secret' > "$root/outside/secret.txt"
# 폴더 밖을 가리키는 심볼릭 링크(파일·폴더) — 올라가면 안 된다.
ln -s "$root/outside/secret.txt" "$root/pick/folder/link.txt"
ln -s "$root/outside" "$root/pick/folder/linkdir"
cat > "$root/dialogs.txt" <<SCRIPT
sleep 7000
mark chain-ok
view down 0 0 238 152 0 1
view up 0 0 238 152 0 1
sleep 400
sheet-answer 0
sleep 600
sheet
sheet-answer 0
sleep 1000
sheet
sheet-answer 0
sleep 1000
sheet
sheet-answer 0 U+B9C8,U+B8E8
sleep 900
mark chain-cancel
view down 0 0 238 152 0 1
view up 0 0 238 152 0 1
sleep 900
sheet-answer 0
sleep 1000
sheet-answer 1
sleep 1000
sheet-answer 1 U+C5C6
sleep 900
mark file-one
file-answer $root/pick/a.txt
view down 0 0 338 152 0 1
view up 0 0 338 152 0 1
sleep 1500
mark file-many
file-answer $root/pick/a.txt $root/pick/b.txt
view down 0 0 438 152 0 1
view up 0 0 438 152 0 1
sleep 1500
mark file-folder
file-answer $root/pick/folder
view down 0 0 538 152 0 1
view up 0 0 538 152 0 1
sleep 900
sheet
sheet-answer 0
sleep 1500
mark folder-decline
file-answer $root/pick/folder
view down 0 0 538 152 0 1
view up 0 0 538 152 0 1
sleep 900
sheet-answer 1
sleep 1500
mark panel-open
view down 0 0 338 152 0 1
view up 0 0 338 152 0 1
sleep 1200
sheet
sheet-cancel
sleep 1000
mark panel-folder
view down 0 0 538 152 0 1
view up 0 0 538 152 0 1
sleep 1200
sheet
sheet-cancel
sleep 1000
mark accept
accept-types image/*,.png
accept-types .txt
accept-types font/*
accept-types application/x-foo-bar
mark file-cancel
file-answer
view down 0 0 338 152 0 1
view up 0 0 338 152 0 1
sleep 1500
mark unload-stay
view down 0 0 738 152 0 1
view up 0 0 738 152 0 1
sleep 500
key 15 U+72 U+72 32
sleep 1000
sheet
sheet-answer 1
sleep 800
view down 0 0 738 152 0 1
view up 0 0 738 152 0 1
sleep 1200
mark unload-leave
key 15 U+72 U+72 32
sleep 1000
sheet
sheet-answer 0
sleep 3500
mark suppress
view down 0 0 838 152 0 1
view up 0 0 838 152 0 1
sleep 900
sheet
sheet-answer 0
sleep 1000
sheet
sheet-suppress
sheet-answer 0
sleep 1500
sheet
mark suppress-reset
key 15 U+72 U+72 32
sleep 3500
mark later-hidden
view down 0 0 638 152 0 1
view up 0 0 638 152 0 1
sleep 300
action new_tab
sleep 4500
mark later-check
sheet
mark later-shown
action previous_tab
sleep 1200
sheet
sheet-answer 0
sleep 800
mark focus-wait
view down 0 0 638 152 0 1
view up 0 0 638 152 0 1
sleep 300
post 2 32
sleep 4500
mark focus-check
sheet
mark focus-back
post 123 40
sleep 1500
sheet
mark crash
sleep 5000
sheet
mark end
SCRIPT
: > "$root/report"
# sidecar 를 죽여 떠 있던 sheet 가 답 없이 닫히는지 본다(`mark crash` 를 보고 죽인다). sidecar 는 임시 홈 아래 실행 사본에서
# 돈다(W7a2 — `~/Library/Caches/maru/web-osr-run/keep-*`).
( while ! grep -q '^mark crash' "$root/report" 2>/dev/null; do sleep 0.2; done
  for k in $(procs_under "$root/home/Library/Caches/maru/web-osr-run" /maru-web-host); do kill -KILL "$k" 2>/dev/null || true; done ) &
crash_pid=$!
page_path=/dialogs run_app "$root/dialogs.txt" 100000
kill "$crash_pid" 2>/dev/null || true
cat "$root/report"
python3 - "$root/requests.log" "$root/report" "$root/judge.py" <<'PY' || fail "Chromium tab dialogs or file choosers did not work through the maru sheet"
import sys
exec(open(sys.argv[3]).read())
ready = [e for e in evs if e.get('e') == 'ready']
P0 = ready[0]['p'] if ready else None
def mine(name): return [e for e in phase(name) if e.get('p') == P0]
def sheets(name): return [l[len('sheet '):] for l in after(name) if l.startswith('sheet ')]
ok_sheets = sheets('chain-ok')
def says(line, text):
    head = line.split('|')[0]
    return head.startswith('alert ') and ('의 메시지' in head or ' says' in head) and 'http://127.0.0.1:' in head and ('|' + text + '|') in line and line.endswith('attached=true')
check(len(ok_sheets) == 3 and says(ok_sheets[0], '첫 줄\\n둘째 줄') and ok_sheets[0].count(',') == 0,
      f'alert shows as a sheet on the maru window: the site origin in the title, the page text with its line break, one button ({ok_sheets[:1]})')
check(len(ok_sheets) == 3 and says(ok_sheets[1], '확인할까요') and ok_sheets[1].split('|')[2].count(',') == 1, f'confirm has two buttons ({ok_sheets[1:2]})')
check(len(ok_sheets) == 3 and says(ok_sheets[2], '이름') and ok_sheets[2].split('|')[3] == '기본값', f'prompt has a text field with the page default ({ok_sheets[2:3]})')
c = mine('chain-ok')
check('alert-done' in kinds(c) and any(e['r'] == 'true' for e in at(c, 'confirm')) and any(e['r'] == '마루' for e in at(c, 'prompt')),
      f'the answers reach the page: alert returns, confirm true, prompt 마루 ({kinds(c)})')
x = mine('chain-cancel')
check(any(e['r'] == 'false' for e in at(x, 'confirm')) and any(e['r'] == 'null' for e in at(x, 'prompt')), 'Cancel: confirm false, prompt null (the typed text is dropped)')
def files(name): return at(mine(name), 'files')
one, many, folder = files('file-one'), files('file-many'), files('file-folder')
check(any(e['n'] == '1' and e['names'] == 'a.txt' and e['len'] == '5' for e in one), f'a picked file reaches the page and the sandboxed renderer reads it ({one})')
check(any(e['n'] == '2' and e['names'] == 'a.txt,b.txt' and e['len'] == '11' for e in many), f'several files ({many})')
folder_sheet = sheets('file-folder')
check(folder_sheet[-1:] and ('2개' in folder_sheet[-1].split('|')[0] or ' 2 files' in folder_sheet[-1].split('|')[0]),
      f'a folder asks first how many files will be uploaded (Chrome does too) ({folder_sheet})')
check(any(e['n'] == '2' and e['names'] == 'x.txt,y.txt' and e['len'] == '3' for e in folder),
      f'the folder goes as the files inside it — subfolders included, hidden files and symbolic links out of the folder skipped ({folder})')
check(not files('folder-decline') and any('kind=12' in l for l in after('folder-decline')), 'declining the folder upload sends the page nothing')
cancel_taken = [l for l in after('file-cancel') if l.startswith('dialog-taken')]
check(not files('file-cancel') and any('kind=10' in l for l in cancel_taken), f'cancelling the file chooser sends the page nothing (the request did arrive: {cancel_taken})')
panel = [l for l in after('panel-open') if l.startswith('sheet ')]
check(panel[:1] and panel[0].startswith('sheet panel dirs=false files=true multi=false types=public.plain-text') and panel[0].endswith('attached=true'),
      f'without a scripted answer the real open panel is attached to the maru window, limited to .txt ({panel[:1]})')
check(not files('panel-open') and len([l for l in after('panel-open') if l.startswith('sheet panel')]) == 1, 'cancelling the real panel sends the page nothing')
pfolder = [l for l in after('panel-folder') if l.startswith('sheet ')]
check(pfolder[:1] and pfolder[0].startswith('sheet panel dirs=true files=false'), f'a folder request opens a folder-only panel ({pfolder[:1]})')
acc = [l.split() for l in after('accept') if l.startswith('accept-types')]
check([a[2] for a in acc] == ['public.image,public.png', 'public.plain-text', 'none', 'none'],
      f'accept filters map to content types; unknown wildcards and unknown MIME types (macOS gives a dynamic type) do not restrict ({acc})')
sup_sheets = sheets('suppress')
sup_page = phase('suppress')
check(len(sup_sheets) == 3 and 'suppress=false' in sup_sheets[0] and 'suppress=true' in sup_sheets[1] and sup_sheets[2].startswith('none')
      and 'loop-done' in kinds(sup_page), f'from the second dialog the sheet offers to stop more dialogs; choosing it lets the page finish without more sheets ({sup_sheets})')
# 억제는 그 페이지에만 — 새로고침한 페이지의 alert 는 다시 묻는다(아래 later-shown).
stay = mine('unload-stay')
stay_sheet = sheets('unload-stay')
def leave_sheet(line): return line.startswith('alert ') and ('나가시겠습니까' in line or 'Leave site?' in line) and line.split('|')[2].count(',') == 1
check('armed' in kinds(stay) and stay_sheet[-1:] and leave_sheet(stay_sheet[-1]) and 'ready' not in kinds(phase('unload-stay'))
      and kinds(stay).count('armed') == 2, f'⌘R on a page with a leave confirmation asks with maru wording (not the page text), Cancel keeps the page and it still responds ({stay_sheet})')
leave_sheet_lines = sheets('unload-leave')
reloaded = [e for e in at(phase('unload-leave'), 'ready') if e.get('p') != P0]
check(leave_sheet_lines[-1:] and leave_sheet(leave_sheet_lines[-1]) and bool(reloaded), f'⌘R again and Leave reloads the page ({leave_sheet_lines})')
hidden = sheets('later-hidden')
shown = sheets('later-shown')
# 페이지가 alert 를 부른 시각 < 탭으로 돌아간 시각. 신호는 sendBeacon 이다 — 이미지 요청은 alert 가 렌더러를 막아 나가지
# 못한다(실측 — 끝내 안 나갔다).
fired = [int(e['t']) for e in evs if e.get('e') == 'later-fired']
checked_at = dict(marks).get('later-check', 0)
hidden = sheets('later-check')
check(hidden[-1:] and hidden[-1].startswith('none') and fired[:1] and fired[0] < checked_at,
      f'an alert from a tab that is not visible waits — the page called alert while hidden, no sheet while another tab is in front ({hidden})')
check(shown[-1:] and says(shown[-1], 'later'), f'switching back to that tab shows it ({shown})')
crash = sheets('crash')
check(crash[-1:] and crash[-1] == 'none|attached=false', f'when the sidecar dies the open sheet closes without an answer ({crash})')
# 뜨자마자(0.4 초) 누른 답은 먹지 않는다 — 그 뒤 처음 보고된 sheet 가 여전히 첫 alert 다(먹었다면 confirm 이 떠 있다).
check(ok_sheets[:1] and says(ok_sheets[0], '첫 줄\\n둘째 줄'),
      'an answer in the first half second after the sheet appears is ignored (input protection) — the same alert is still up')
fc = sheets('focus-check')
fb = sheets('focus-back')
fired2 = [int(e['t']) for e in evs if e.get('e') == 'later-fired' and int(e['t']) > dict(marks).get('focus-wait', 0)]
check(fc[-1:] and fc[-1].startswith('none') and fb[-1:] and says(fb[-1], 'later') and fired2[:1] and fired2[0] < dict(marks).get('focus-check', 0),
      f'with a split and the terminal pane focused, the web pane dialog waits; moving focus to the web pane shows it ({fc} → {fb})')
check(not any(l.startswith('sheet-answer-missing') for l in lines), 'every sheet the script answered was there')
sys.exit(0 if ok else 1)
PY

# ── W5b: 권한 요청이 maru 창에 붙는 sheet 로 ───────────────────────────────────────────────────────────────────────
# 단추 셋: 허용(0)·차단(1)·닫기(2 — Esc). 허용·차단은 Chromium 이 그 사이트에 기억하고(다시 청해도 sheet 없이 같은 답), 닫기는
# 기억하지 않는다. 화면 공유는 macOS 권한(화면 녹화)을 먼저 본다 — 비활성 앱에서 TCC 를 다룰 수 없어 `macos-access` 가 대신 정한다.
cat > "$root/perms.txt" <<'SCRIPT'
sleep 7000
mark perm-allow
view down 0 0 238 152 0 1
view up 0 0 238 152 0 1
sleep 400
sheet-answer 0
sleep 600
sheet
sheet-answer 0
sleep 1500
mark perm-remembered
view down 0 0 238 152 0 1
view up 0 0 238 152 0 1
sleep 1500
sheet
mark perm-block
view down 0 0 338 152 0 1
view up 0 0 338 152 0 1
sleep 900
sheet
sheet-answer 1
sleep 1500
mark perm-block-remembered
view down 0 0 338 152 0 1
view up 0 0 338 152 0 1
sleep 1500
sheet
mark perm-close
view down 0 0 438 152 0 1
view up 0 0 438 152 0 1
sleep 900
sheet-answer 2
sleep 1500
mark perm-close-again
view down 0 0 438 152 0 1
view up 0 0 438 152 0 1
sleep 900
sheet
sheet-answer 0
sleep 2000
mark perm-macos
macos-access screen denied
view down 0 0 538 152 0 1
view up 0 0 538 152 0 1
sleep 900
sheet
sheet-answer 0
sleep 1200
sheet-blocked
sleep 1000
mark perm-queued
view down 0 0 738 152 0 1
view up 0 0 738 152 0 1
sleep 900
sheet
sheet-answer 0
sleep 1500
sheet
sheet-blocked
sleep 1200
sheet
sheet-answer 2
sleep 1200
mark geo-denied
macos-location denied
view down 0 0 838 152 0 1
view up 0 0 838 152 0 1
sleep 900
sheet
sheet-answer 0
sleep 1200
sheet-blocked
sleep 1000
mark geo-allow
macos-location granted 37.5665 126.978 25
view down 0 0 838 152 0 1
view up 0 0 838 152 0 1
sleep 900
sheet
sheet-answer 0
sleep 1500
mark geo-same-doc
macos-location granted 35.1796 129.0756 40
view down 0 0 838 152 0 1
view up 0 0 838 152 0 1
sleep 1500
sheet
key 15 U+72 U+72 32
sleep 3500
mark geo-remembered
view down 0 0 838 152 0 1
view up 0 0 838 152 0 1
sleep 1500
sheet
macos-location denied
key 15 U+72 U+72 32
sleep 3500
mark geo-remembered-blocked
view down 0 0 838 152 0 1
view up 0 0 838 152 0 1
sleep 1500
sheet
mark notif-show
view down 0 0 938 152 0 1
view up 0 0 938 152 0 1
sleep 1500
mark notif-click
notification-click
sleep 1500
mark notif-off
config browser.engine = chromium ;; notifications.web = false
menu Reload Config
sleep 1500
view down 0 0 938 152 0 1
view up 0 0 938 152 0 1
sleep 1500
mark perm-leave
view down 0 0 638 152 0 1
view up 0 0 638 152 0 1
sleep 900
sheet
sleep 3000
sheet
mark end
SCRIPT
page_path=/perms run_app "$root/perms.txt" 90000
cat "$root/report"
python3 - "$root/requests.log" "$root/report" "$root/judge.py" <<'PY' || fail "Chromium tab permission requests did not work through the maru sheet"
import sys
exec(open(sys.argv[3]).read())
def sheets(name): return [l[len('sheet '):] for l in after(name) if l.startswith('sheet ')]
def replies(name): return [l.split()[1] for l in after(name) if l.startswith('permission-reply ') and l.endswith('answered=true')]
def page(name, kind): return at(phase(name), kind)
allow = sheets('perm-allow')
def asks(line, name):
    head = line.split('|')[0]
    return (head.startswith('alert ') and ('권한을 요청합니다' in head or ' wants to' in head) and 'http://127.0.0.1:' in head
            and name in line.split('|')[1] and line.endswith('attached=true'))
remembered_note = lambda line: '기억됩니다' in line or 'remembered' in line
check(allow[:1] and asks(allow[0], '알림') or allow[:1] and asks(allow[0], 'notifications'),
      f'a notification request opens a maru sheet titled with the origin, listing what is asked ({allow[:1]})')
check(allow[:1] and allow[0].split('|')[2].count(',') == 2 and remembered_note(allow[0]),
      f'three buttons (allow, block, close) and a note that the answer is remembered ({allow[:1]})')
# 비활성 앱의 sheet 는 키 창이 되지 않아 실제 초점은 창 자신에 머문다(실측) — 키 창이 될 때 받을 첫 초점을 본다.
check(allow[:1] and ('|first=닫기|' in allow[0] or '|first=Close|' in allow[0]),
      f'the first focus is set to Close, not Allow or Block (Space with full keyboard access) ({allow[:1]})')
check(replies('perm-allow') == ['0'] and any(e['r'] == 'granted' for e in page('perm-allow', 'notif')),
      f'an answer in the first half second is ignored, then Allow reaches the page as granted ({replies("perm-allow")})')
rem = sheets('perm-remembered')
check(rem[-1:] and rem[-1].startswith('none') and any(e['r'] == 'granted' for e in page('perm-remembered', 'notif')),
      f'asking again gets the remembered answer without a sheet ({rem})')
check(replies('perm-block') == ['1'] and any(e['r'] == 'err-NotAllowedError' for e in page('perm-block', 'midi')),
      f'Block reaches the page as NotAllowedError ({replies("perm-block")})')
brem = sheets('perm-block-remembered')
check(brem[-1:] and brem[-1].startswith('none') and any(e['r'] == 'err-NotAllowedError' for e in page('perm-block-remembered', 'midi')),
      f'a blocked site is refused again without a sheet ({brem})')
check(replies('perm-close') == ['2'] and any(e['n'] == '0' for e in page('perm-close', 'fonts')),
      f'Close (Esc) answers dismiss — the page gets no fonts ({replies("perm-close")})')
again = sheets('perm-close-again')
check(again[:1] and asks(again[0], '글꼴') or again[:1] and asks(again[0], 'fonts'), f'closing is not remembered: asking again shows the sheet again ({again[:1]})')
check(any(int(e['n']) > 0 for e in page('perm-close-again', 'fonts')), 'allowing then gives the page the installed fonts')
mac = sheets('perm-macos')
blocked = [l for l in after('perm-macos') if l.startswith('sheet-blocked ')]
check(mac[:1] and (asks(mac[0], '화면 전체 공유') or asks(mac[0], 'Share your entire screen')) and not remembered_note(mac[0]),
      f'screen sharing asks without the remembered note (media answers are not remembered) ({mac[:1]})')
check(replies('perm-macos') == ['3'] and blocked[:1] and ('macOS' in blocked[0]) and ('다시 시작' in blocked[0] or 'restart' in blocked[0])
      and blocked[0].split('|')[1].count(',') == 1 and any(e['r'] == 'err-NotAllowedError' for e in page('perm-macos', 'display')),
      f'when macOS has not given Maru screen recording, Allow answers "could not ask" (no remembered block, no dismiss embargo) and points to System Settings and a restart ({blocked})')
queued = sheets('perm-queued')
qblocked = [l for l in after('perm-queued') if l.startswith('sheet-blocked ')]
check(len(queued) == 3 and (asks(queued[0], '화면 전체') or asks(queued[0], 'entire screen')) and queued[1].startswith('none|attached=true')
      and qblocked[:1] and qblocked[0] != 'sheet-blocked none' and (asks(queued[2], '창 관리') or asks(queued[2], 'windows')),
      f'a request that arrives while the macOS guidance sheet is up waits until it is closed — its input protection starts when it shows ({queued})')
check(replies('perm-queued') == ['3', '2'], f'then it is answered on its own (close) ({replies("perm-queued")})')
def locs(name): return [l.split()[1] for l in after(name) if l.startswith('location-reply ') and l.endswith('answered=true')]
def geo(name): return [e.get('r') for e in page(name, 'geo')]
gd = sheets('geo-denied')
gblocked = [l for l in after('geo-denied') if l.startswith('sheet-blocked ')]
check(gd[:1] and (asks(gd[0], '위치 확인') or asks(gd[0], 'location')) and '허용하거나 차단하면' not in gd[0] and 'If you allow or block' not in gd[0]
      and ('다시 시작할 때까지 이 탭' in gd[0] or 'until Maru restarts' in gd[0]),
      f'a location request asks with a sheet that says an allow lasts for this tab until Maru restarts ({gd[:1]})')
check(locs('geo-denied') == ['2'] and gblocked[:1] and ('위치 서비스' in gblocked[0] or 'Location Services' in gblocked[0]) and geo('geo-denied') == ['err1'],
      f'if macOS has not given Maru location, Allow answers "could not ask" and points to Location Services ({gblocked} {geo("geo-denied")})')
ga = sheets('geo-allow')
check(ga[:1] and ga[0].startswith('alert ') and locs('geo-allow') == ['0'] and geo('geo-allow') == ['at37.566,126.978'],
      f'Allow gives the page the Maru location, set before the allow (no error first) ({geo("geo-allow")})')
gs = sheets('geo-same-doc')
check(gs[-1:] and gs[-1].startswith('none') and not locs('geo-same-doc') and geo('geo-same-doc') == ['at37.566,126.978'],
      f'the same page asking again gets its position right away without a sheet (one position per page — the shim fills maximumAge) ({geo("geo-same-doc")})')
gr = sheets('geo-remembered')
check(gr[-1:] and gr[-1].startswith('none') and any(l == 'location-taken' for l in after('geo-remembered')) and locs('geo-remembered') == ['0']
      and geo('geo-remembered') == ['at35.180,129.076'], f'an allowed site asking again gets a fresh location without a sheet ({gr} {geo("geo-remembered")})')
gb = sheets('geo-remembered-blocked')
check(gb[-1:] and gb[-1].startswith('none') and locs('geo-remembered-blocked') == ['2'] and geo('geo-remembered-blocked') == ['err2']
      and not [l for l in after('geo-remembered-blocked') if l.startswith('macos-blocked')],
      f'if macOS blocks it later, the allowed site gets "position unavailable" without a sheet or guidance ({geo("geo-remembered-blocked")})')
leave = sheets('perm-leave')
check(len(leave) == 2 and asks(leave[0], '창') or len(leave) == 2 and asks(leave[0], 'windows'), f'a window-management request shows a sheet ({leave[:1]})')
check(len(leave) == 2 and leave[1].startswith('none') and not replies('perm-leave'),
      f'when the page leaves while asking, the sheet closes without an answer ({leave})')
notes = [l for l in after('notif-show') if l.startswith('notification ')]
check(any(e.get('r') == 'granted' for e in page('notif-show', 'notified')) and len(notes) == 1 and ' · 새 소식|첫 줄\\n둘째 줄|' in notes[0]
      and 'http://127.0.0.1:' in notes[0].split('|')[0] and notes[0].endswith('web=true'),
      f'a web notification from an allowed site becomes a maru notification titled with the site origin ({notes})')
check(page('notif-click', 'nclick') and not [l for l in after('notif-click') if l == 'notification-missing'],
      'clicking the maru notification goes to the tab and calls the page onclick')
off = [l for l in after('notif-off') if l.startswith('notification ')]
check(any(e.get('r') == 'granted' for e in page('notif-off', 'notified')) and not off,
      f'with notifications.web = false the page still shows its notification but maru does not relay it ({off})')
check(not any(l.startswith('sheet-answer-missing') for l in lines), 'every sheet the script answered was there')
sys.exit(0 if ok else 1)
PY
fi

if [ "$live" = 1 ]; then
# ── 자리 비움 모드 ─────────────────────────────────────────────────────────────────────────────────────────────
# maru 가 맨 앞에서 진짜 입력기(한글 2벌식)·진짜 포인터·진짜 클립보드로 받는다. 2벌식 자판: d=ㅇ(2) k=ㅏ(40) s=ㄴ(1).
# 조합 앞에 줄바꿈과 공백을 넣어 후보창 사각형이 페이지 원점(사각형이 없을 때의 폴백)과 갈리게 한다.
echo "web-osr tester --live: maru comes to the front, switches the input source to Korean 2-Set and moves the pointer."
echo "  Do not touch the keyboard or mouse. Everything is restored at the end. Ctrl-C now to cancel."
sleep 5
# 입력 소스 복원 도구(CR6d 와 같은 두 소스 — `macos-app-build` 는 만들지 않는다)를 먼저 만든다. 없으면 입력 소스를 바꾸지 않는다.
xcrun swiftc -parse-as-library src/platform/macos/SessionHostInputSourcePolicy.swift src/platform/macos/SessionHostInputSourceRestore.swift \
    -o "$restore_exe" > "$root/restore-build.log" 2>&1 || fail "could not build the input-source restore tool ($root/restore-build.log)"
# LaunchServices 로 띄운 앱은 제 TCC 책임자다 — 문서 폴더 아래의 sidecar 를 읽다 권한 창이 뜨지 않게 임시 뿌리로 복제한다.
cp -cR "$sidecar_dir" "$root/web-sidecar" 2>/dev/null || cp -R "$sidecar_dir" "$root/web-sidecar"
sidecar_dir="$root/web-sidecar"
front=$(osascript -e 'id of application (path to frontmost application as text)' 2>/dev/null || true)
pbpaste > "$root/clip.txt" 2>/dev/null && clip_saved=1 || true
cat > "$root/live.txt" <<'SCRIPT'
sleep 7000
live begin
sleep 1500
live source
sleep 300
live check
mark live-click
live click 0.6 0.3 0 0
sleep 500
mark live-hangul
live key 36
live key 49
live key 49
live key 49
live key 49
live key 2
live key 40
live key 1
sleep 300
imerect
live key 49
sleep 400
mark live-backspace
live key 2
live key 40
live key 51
live key 51
sleep 400
mark live-enter
live key 2
live key 40
live key 36
sleep 400
mark live-copy
live key 0 32
live key 8 32
sleep 300
live key 124
sleep 200
live key 9 32
sleep 500
live settle
mark live-undo
live key 6 32
sleep 500
mark live-palette
live key 35 36
sleep 600
mark live-palette-closed
live key 53
sleep 600
mark live-cursor
live move 0.6 0.8 0 0
sleep 600
live move 0.6 0.8 1 0
sleep 400
cursor
mark live-end
live end
sleep 500
SCRIPT
run_app "$root/live.txt" 26000 MARU_WEB_OSR_TEST_LIVE="$root/input-source-restore.json" MARU_WEB_OSR_TEST_LIVE_FRONT="${front:-none}"
cat "$root/report"
python3 - "$root/requests.log" "$root/report" "$root/judge.py" <<'PY' || fail "the real input method, pointer or clipboard did not reach the Chromium tab as expected"
import sys
exec(open(sys.argv[3]).read())
def vals(name): return [e['v'] for e in at(phase(name), 'val')]
state = [l for l in lines if l.startswith('live owns=')]
check(bool(state) and 'owns=true' in state[0] and 'Korean.2SetKorean' in state[0], f'maru is frontmost with Korean 2-Set selected ({state})')
check(not any(l.startswith(('live-not-front', 'live-refused', 'live-source-failed', 'live-covered', 'live-no-window', 'live-no-post-access')) for l in lines),
      'every real key and pointer event was sent (maru stayed in front and uncovered)')
c = phase('live-click')
downs = at(c, 'down')
check(bool(downs) and 'focus' in kinds(c), 'a real click (window server → hitTest → view) focuses the textarea')
X0, Y0 = (int(downs[0]['x']), int(downs[0]['y'])) if downs else (0, 0)
press = [l.split() for l in lines if l.startswith('live click')]
OX, OY = (int(press[0][2]) - X0, int(press[0][3]) - Y0) if press else (0, 0)
pre = '\n    '
h = phase('live-hangul')
check(any(e['v'] == pre + '안' and e['comp'] == '1' for e in at(h, 'val')), f'the real input method composes ㅇ → 아 → 안 in the page ({vals("live-hangul")})')
check(any(e['d'] in ('안', '안 ') for e in at(h, 'cend')) and vals('live-hangul')[-1:] == [pre + '안 '], 'Space commits 안 and types the space')
rect = [l.split() for l in lines if l.startswith('imerect')]
rx, ry = (int(rect[0][1]), int(rect[0][2])) if rect else (-1, -1)
check(OX + 20 <= rx <= OX + 200 and OY + 20 <= ry <= OY + 120, f'the candidate window sits at the real composition (rect {rx},{ry}, page origin {OX},{OY})')
b = phase('live-backspace')
check(vals('live-backspace')[-1:] == [pre + '안 '] and not any(e['d'] for e in at(b, 'cend')),
      f'Backspace on the last jamo cancels the composition without committing it ({vals("live-backspace")})')
before = pre + '안 아\n'
check(vals('live-enter')[-1:] == [before], f'Enter commits 아 and inserts a newline ({vals("live-enter")})')
check(vals('live-copy')[-1:] == [before + before], f'⌘A ⌘C → ⌘V pastes the page selection through the real clipboard ({vals("live-copy")[-1:]})')
check(vals('live-undo')[-1:] == [before], f'⌘Z undoes the paste ({vals("live-undo")[-1:]})')
p = phase('live-palette')
check('blur' in kinds(p) and 'kd' not in kinds(p), f'⌘⇧P through the real key window opens the palette ({kinds(p)})')
check('focus' in kinds(phase('live-palette-closed')), 'Esc closes it and the page gets focus back')
cur = [l.split()[1] for l in lines if l.startswith('cursor ')]
check(cur[-1:] == ['hand'], f'hovering the link with the real pointer shows the hand cursor ({cur})')
check(any(l.startswith('live restored source=true clipboard=true') for l in lines), 'the input source and clipboard were restored')
sys.exit(0 if ok else 1)
PY
fi

echo "web-osr tester passed"
