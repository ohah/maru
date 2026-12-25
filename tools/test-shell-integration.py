#!/usr/bin/env python3
"""셸 통합(zsh·bash·fish)을 진짜 셸에서 끝까지 돌린다 — 격리한 HOME 과 PTY, 네트워크 없음.

    python3 -I tools/test-shell-integration.py [zsh·bash·fish 실행 파일 ...]

인자가 없으면 이 기계에 있는 것(`/bin/bash`, PATH 의 zsh·bash·fish)을 돌리고, 없는 셸은 없다고 말한다. 새 셸에 주는 환경은
`EnvStorage`(src/pty/macos.zig)가 주는 것과 같다 — 그쪽 단위 시험이 값을 고정한다.
"""
import fcntl, os, pty, re, select, shutil, signal, struct, subprocess, sys, tempfile, termios, time, traceback
from urllib.parse import unquote

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ASSETS = ROOT + "/src/platform/macos/shell_integration/"


def literal(path, name):
    """Zig 의 여러 줄 문자열 상수."""
    block = re.search(rf"^(?:pub )?const {name} =\n((?: *\\\\.*\n)+);", open(ROOT + path, encoding="utf-8").read(), re.M)
    return "\n".join(re.sub(r"^ *\\\\", "", line) for line in block.group(1).splitlines()) + "\n"


ZSHENV = literal("/src/platform/macos/shell_integration.zig", "zsh_zshenv")
RENEW = literal("/src/agent_shell/integration.zig", "renew")
LOAD = '[ ! -r "$MARU_SHELL_INTEGRATION" ] || . "$MARU_SHELL_INTEGRATION"; eval "${_maru_top-}"'
MARK = re.compile(rb"\x1b\]133;([ABCD])(?:;([^\x07\x1b]*))?(?:\x07|\x1b\\)|\x1b\]7;file://([^\x07\x1b]*)\x1b\\")


class Shell:
    opened = []

    def __init__(self, exe, rc="", extra=None, args=("-l", "-i")):
        Shell.opened.append(self)
        self.home = os.path.realpath(tempfile.mkdtemp(prefix="maru-shell-"))
        self.fish = os.path.basename(exe) == "fish"
        env = {"HOME": self.home, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TERM": "xterm-256color", "LANG": "en_US.UTF-8",
               "TERM_PROGRAM": "maru", "BASH_SILENCE_DEPRECATION_WARNING": "1", **(extra or {})}
        if self.fish:
            dirs = self.home + "/maru dir/fish"
            os.makedirs(dirs + "/fish/vendor_conf.d")
            shutil.copy(ASSETS + "maru.fish", dirs + "/fish/vendor_conf.d/maru.fish")
            os.makedirs(self.home + "/.config/fish")
            open(self.home + "/.config/fish/config.fish", "w").write("set -g fish_greeting\n" + rc)
            old = env.get("XDG_DATA_DIRS")
            env.update(MARU_SHELL_INTEGRATION=dirs, XDG_DATA_DIRS=dirs + ":" + (old or "/usr/local/share:/usr/share"))
            if not old:
                env["MARU_XDG_DATA_DIRS_UNSET"] = "1"
        elif os.path.basename(exe) == "zsh":
            os.makedirs(self.home + "/maru dir/zsh")
            open(self.home + "/maru dir/zsh/.zshenv", "w").write(ZSHENV)
            open(self.home + "/.zshrc", "w").write("PS1='P> '\nunsetopt PROMPT_SP\n" + rc)
            env.update(ZDOTDIR=self.home + "/maru dir/zsh")
        else:
            os.makedirs(self.home + "/maru dir")
            shutil.copy(ASSETS + "maru.bash", self.home + "/maru dir/maru.bash")
            open(self.home + "/.bash_profile", "w").write("PS1='P> '\n" + rc)
            old = env.get("PROMPT_COMMAND")
            env.update(MARU_SHELL_INTEGRATION=self.home + "/maru dir/maru.bash", PROMPT_COMMAND=(old + "\n" if old else "") + LOAD)
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.chdir(self.home)
            os.execve(exe, [os.path.basename(exe), *args], env)
        fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 100, 0, 0))
        self.out = b""
        self.at = 0

    def pump(self, seconds):
        end = time.monotonic() + seconds
        while (left := end - time.monotonic()) > 0:
            if not select.select([self.fd], [], [], left)[0]:
                break
            try:
                data = os.read(self.fd, 65536)
            except OSError:
                break
            if not data:
                break
            # fish 4 는 터미널에 묻고 답을 기다린다 — 답하지 않으면 2 초를 쉰다.
            for ask, answer in ((b"\x1b[c", b"\x1b[?62;22c"), (b"\x1b[0c", b"\x1b[?62;22c"), (b"\x1b[6n", b"\x1b[1;1R")):
                if ask in data:
                    os.write(self.fd, answer)
            self.out += data

    def marks(self):
        """지난번 뒤로 나온 표시. 'A'·'B'·'C'·'D0' 과 ('7', 폴더)."""
        found = []
        for m in MARK.finditer(self.out, self.at):
            if m.group(1):
                kind = m.group(1).decode()
                found.append(kind + (m.group(2) or b"").decode().split(";")[0] if kind == "D" else kind)
            else:
                found.append(("7", unquote(m.group(3).decode())))
            self.at = m.end()
        return found

    def ready(self, limit=8):
        """다음 프롬프트가 입력을 받을 때까지. 그 사이의 표시를 낸다."""
        seen = []
        end = time.monotonic() + limit
        while time.monotonic() < end:
            self.pump(0.05)
            seen += self.marks()
            if "B" in seen:
                self.pump(0.12)
                return seen + self.marks()
        raise AssertionError(f"프롬프트의 끝(B)이 없다: {seen}\n{self.out[-1500:]!r}")

    def run(self, line, limit=8):
        self.at = len(self.out)
        os.write(self.fd, line.encode() + b"\r")
        return self.ready(limit)

    def text(self, line):
        start = len(self.out)
        marks = self.run(line)
        body = re.sub(rb"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b\[[0-9;?<>=]*[a-zA-Z]|\x1b[()][B0]|\x1b[=>]", b"", self.out[start:])
        return marks, body.decode(errors="replace")

    def close(self):
        for step in (lambda: os.kill(self.pid, signal.SIGKILL), lambda: os.close(self.fd), lambda: os.waitpid(self.pid, 0)):
            try:
                step()
            except OSError:
                pass
        shutil.rmtree(self.home, ignore_errors=True)


def order(marks):
    return [m for m in marks if not isinstance(m, tuple)]


def squeeze(marks):
    """겹친 같은 표시는 하나로 — 같은 자리에 두 번 나와도 뜻이 같다(fish 는 프롬프트를 다시 그릴 때마다 B 를 낸다)."""
    out = []
    for m in order(marks):
        if not out or out[-1] != m:
            out.append(m)
    return out


def check(got, want, what):
    assert got == want, f"{what}: {got} != {want}"


def common(sh, where="", subshell=True, late=False):
    """어느 셸이든 지켜야 하는 것. `late` 면 첫 프롬프트는 입력을 기다린다고 말하지 않고(첫 명령의 시작을 못 본다) 둘째부터다."""
    if late:
        sh.pump(1.2)
        assert "B" not in sh.marks(), where + "첫 명령의 시작을 못 보는데 입력을 기다린다고 했다"
        first = sh.run("true")
        first = first[[i for i, m in enumerate(first) if m == "A"][-1]:]
    else:
        first = sh.ready()
    check([m for m in squeeze(first) if m in "ABC"], ["A", "B"], where + "첫 프롬프트")
    assert ("7", sh.home) in first, (where, first)
    check(squeeze(sh.run("echo hi"))[-4:], ["C", "D0", "A", "B"], where + "명령")
    check(squeeze(sh.run("false"))[-4:], ["C", "D1", "A", "B"], where + "실패한 명령")
    if subshell:
        check(squeeze(sh.run("sh -c 'exit 7'; true; sh -c 'exit 3'"))[-4:], ["C", "D3", "A", "B"], where + "여러 명령")
    odd = sh.home + "/빈 칸 %41 x"
    os.mkdir(odd)
    marks = sh.run("cd '" + odd + "'")
    check([m for m in marks if isinstance(m, tuple)][-1], ("7", odd), where + "폴더")
    # 도는 동안에는 프롬프트가 아니다.
    os.write(sh.fd, b"sleep 1\r")
    sh.at = len(sh.out)
    sh.pump(0.5)
    check(order(sh.marks())[-1:], ["C"], where + "도는 중")
    sh.ready()


def trouble(sh):
    return re.findall(r"(?:command not found|syntax error|No such file|unbound variable|bad substitution)[^\r\n]*", sh.out.decode(errors="replace"))


def bash_cases(exe, version):
    """(이름, 하는 일)들. 서로 기대지 않는다."""

    def plain(name, rc, late=False):
        def run():
            sh = Shell(exe, rc)
            common(sh, late=late and version < (4, 4))
            if "[$?]" in rc or "[$st]" in rc:
                _, text = sh.text("sh -c 'exit 5'")
                assert "[5]" in text, ("사용자의 프롬프트가 종료 코드를 못 본다", text)
            assert not trouble(sh), trouble(sh)
        return name, run

    yield plain("설정 없음", "")
    yield plain("앞에 붙임", 'PROMPT_COMMAND="history -a; $PROMPT_COMMAND"\n')
    yield plain("뒤에 붙임", 'PROMPT_COMMAND="$PROMPT_COMMAND; history -a;"\n', late=True)
    yield plain("set -u", "set -u\n")
    yield plain("여러 줄 프롬프트", "PS1='one\\ntwo> '\n")
    # PS1 을 매번 다시 만드는 것 — 우리 앞, 우리 뒤, 우리를 품은 함수(starship 꼴). 4.4 부터는 셋 다 첫 프롬프트부터 안다.
    remake = "make_ps1() { PS1=\"[$?] Q> \"; }\n"
    yield plain("앞에서 PS1", remake + 'PROMPT_COMMAND="make_ps1; $PROMPT_COMMAND"\n')
    yield plain("뒤에서 PS1", remake + 'PROMPT_COMMAND="$PROMPT_COMMAND; make_ps1"\n', late=True)
    yield plain("starship 꼴", 'star() { local st=$?; eval "$KEPT"; PS1="[$st] S> "; }\nKEPT=$PROMPT_COMMAND\nPROMPT_COMMAND=star\n', late=True)
    if version >= (5, 1):
        yield plain("배열", 'PROMPT_COMMAND=("$PROMPT_COMMAND" "history -a")\n')

    def overwritten():  # 통째로 덮어쓰면 통합이 없을 뿐, 셸은 멀쩡하다.
        sh = Shell(exe, "PROMPT_COMMAND='true'\n")
        sh.pump(0.8)
        os.write(sh.fd, b"echo fine-$((1+1))\r")
        sh.pump(0.6)
        assert b"fine-2" in sh.out and not sh.marks() and not trouble(sh), sh.out
    yield "덮어씀", overwritten

    def leaks():  # 자식 셸·환경에 새지 않는다. 사용자의 ssh 함수를 가리지 않는다.
        sh = Shell(exe, "ssh() { echo mine; }\n", {"TERM": "xterm-maru"})
        sh.ready()
        _, text = sh.text("env | grep -cE '^(PROMPT_COMMAND|MARU_SHELL_INTEGRATION)='")
        assert re.search(r"^0\r?$", text, re.M), text
        _, text = sh.text("ssh; " + exe + " --norc --noprofile -i -c 'echo child ok' 2>&1")
        assert "mine" in text and "child ok" in text and not trouble(sh), text
    yield "새지 않음", leaks

    def ssh_term():
        sh = Shell(exe, "", {"TERM": "xterm-maru"})
        sh.ready()
        _, text = sh.text("type ssh")
        assert "TERM=xterm-256color" in text, text
    yield "ssh", ssh_term

    def kept():  # 물려받은 PROMPT_COMMAND 도 돈다. `$_` 와 사용자의 DEBUG trap 은 그대로다.
        sh = Shell(exe, "trap 'last=\"$_\"' DEBUG\n", {"PROMPT_COMMAND": "inherited=1"})
        sh.ready()
        sh.run("echo one two")
        marks, text = sh.text('echo "got=$last inherited=$inherited"')
        check(squeeze(marks)[-4:], ["C", "D0", "A", "B"], "사용자의 trap 과 함께")
        assert "got=two" in text and "inherited=1" in text, text
    yield "사용자의 trap", kept

    def vi():  # ⌘← 뒤에 친 글이 줄 맨 앞에 선다.
        sh = Shell(exe, "set -o vi\n")
        sh.ready()
        _, text = sh.text("cho vi-$((40+2))\x01e")
        assert "vi-42" in text, text
    yield "vi 모드", vi

    def after_agent():  # `-c` 로 AI 를 띄운 뒤 끝에 새 셸로 바뀌는 길(src/agent_shell/plan.zig)에서도 읽힌다.
        common(Shell(exe, "", args=("-l", "-i", "-c", f'echo agent\n{RENEW}exec "{exe}" -l -i')))
        # 바깥 셸의 설정이 PROMPT_COMMAND 를 제 것으로 바꿔 넘겨도(starship 꼴).
        star = 'star() { local st=$?; eval "${KEPT-}"; PS1="[$st] S> "; }\ncase $PROMPT_COMMAND in *star*) ;; *) KEPT=$PROMPT_COMMAND ;; esac\nPROMPT_COMMAND=star\n'
        common(Shell(exe, star, args=("-l", "-i", "-c", f'echo agent\n{RENEW}exec "{exe}" -l -i')), late=version < (4, 4))
    yield "AI 가 끝난 뒤", after_agent

    def subshell():
        sh = Shell(exe)
        sh.ready()
        check(squeeze(sh.run("(sh -c 'exit 4')"))[-4:], ["C", "D4", "A", "B"], "괄호로 시작")
    if version >= (4, 4):
        yield "괄호로 시작", subshell


def fish_cases(exe, version):
    def plain():
        sh = Shell(exe)
        common(sh)
        _, text = sh.text("set -q XDG_DATA_DIRS; and echo kept; or echo gone; env | grep -c MARU_")
        assert "gone" in text and re.search(r"^0\s*$", text, re.M), text
    yield "설정 없음", plain

    def prompt():
        sh = Shell(exe, "function fish_prompt; echo -n \"[$status] Q> \"; end\n", {"XDG_DATA_DIRS": "/opt/x:/usr/share", "TERM": "xterm-maru"})
        common(sh)
        _, text = sh.text("sh -c 'exit 5'")
        assert "[5]" in text, text
        _, text = sh.text("env | grep XDG_DATA_DIRS; type ssh | tail -3")
        assert "XDG_DATA_DIRS=/opt/x:/usr/share" in text and "maru dir/fish:" not in text and "xterm-256color" in text, text
        sh.run("function fish_prompt; echo -n 'R> '; end")  # 도중에 다시 만들어도 남는다
        check(squeeze(sh.run("false"))[-4:], ["C", "D1", "A", "B"], "바꾼 프롬프트")
    yield "프롬프트 함수", prompt

    def ssh():
        sh = Shell(exe, "function ssh; echo mine; end\n", {"TERM": "xterm-maru"})
        sh.ready()
        _, text = sh.text("ssh")
        assert "mine" in text, text
    yield "사용자의 ssh", ssh

    def after_agent():
        common(Shell(exe, args=("-l", "-i", "-c", f'echo agent; exec "{exe}" -l -i')))
    yield "AI 가 끝난 뒤", after_agent


def zsh_cases(exe, version):
    yield "설정 없음", lambda: common(Shell(exe))
    yield "PS1 을 매번 다시", lambda: common(Shell(exe, "make_ps1() { PS1='Q> ' }\nautoload -Uz add-zsh-hook; add-zsh-hook precmd make_ps1\n"))
    yield "사용자의 줄 시작 위젯", lambda: common(Shell(exe, "make_ps1() { PS1='Q> ' }\nprecmd_functions+=(make_ps1)\nzle-line-init() { typeset -g seen=1 }\nzle -N zle-line-init\n"))

    def after_agent():
        sh = Shell(exe, args=("-l", "-i", "-c", f'echo agent\n{RENEW}exec "{exe}" -l -i'))
        common(sh)
        _, text = sh.text("env | grep -cE '^(ZDOTDIR|MARU_)'")
        assert re.search(r"^0\s*$", text, re.M), text
    yield "AI 가 끝난 뒤", after_agent


def run_all(cases):
    """경우마다 프로세스 하나. 실패한 것들의 (이름, 까닭)."""
    failed, live = [], {}
    cases = list(cases)
    while cases or live:
        while cases and len(live) < 6:
            name, job = cases.pop(0)
            log = tempfile.TemporaryFile("w+")
            sys.stdout.flush()
            pid = os.fork()
            if pid == 0:
                code = 0
                try:
                    job()
                except BaseException:
                    traceback.print_exc(file=log)
                    log.flush()
                    code = 1
                for sh in Shell.opened:
                    sh.close()
                os._exit(code)
            live[pid] = name, log
        pid, status = os.wait()
        name, log = live.pop(pid)
        if status:
            log.seek(0)
            failed.append((name, log.read()[-1800:]))
    return failed


def main():
    given = [os.path.abspath(p) for p in sys.argv[1:]] or [p for p in dict.fromkeys([shutil.which("zsh"), "/bin/bash", shutil.which("bash"), shutil.which("fish")]) if p and os.path.exists(p)]
    bad = 0
    kinds = set()
    for exe in given:
        name = os.path.basename(exe)
        kinds.add(name)
        started = time.monotonic()
        if name in ("fish", "zsh"):
            words = subprocess.run([exe, "--version"], capture_output=True, text=True).stdout.split()
            said, make = (words[-1], fish_cases) if name == "fish" else (words[1], zsh_cases)
        else:
            said, make = subprocess.run([exe, "-c", 'echo "$BASH_VERSION"'], capture_output=True, text=True).stdout.strip(), bash_cases
        cases = list(make(exe, tuple(map(int, said.split(".")[:2]))))
        failed = run_all(cases)
        for case, why in failed:
            print(f"FAIL {name} {said} [{case}]\n{why}")
        bad += len(failed)
        print(f"{'ok' if not failed else 'FAIL'} {name} {said} — {len(cases) - len(failed)}/{len(cases)} ({time.monotonic() - started:.1f}s)", flush=True)
    for missing in {"zsh", "bash", "fish"} - kinds:
        print(f"안 봄: {missing} 가 없다")
    sys.exit(1 if bad else 0)


main()
