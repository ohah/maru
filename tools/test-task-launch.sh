#!/bin/sh
# 「새 작업」이 터미널 안에서 돌리는 스크립트(src/session/task_launch.zig 의 `script`)를 진짜 git · 가짜 AI · 진짜 PTY 로 끝까지 돌린다.
# 새 폴더의 준비(task_setup.zig)와 남은 폴더 훑기(task_leftover.zig)의 스크립트도 여기서 함께 본다. 무늬를 git attributes 로 바꾸는 규칙은
# task_setup.zig 의 시험이 보므로, 여기서는 그 시험과 같은 모양의 글을 손으로 준다.
# 모델은 부르지 않는다. 임시 폴더는 TMPDIR 아래에 만들고 스스로 지운다.
#
#   sh tools/test-task-launch.sh
set -eu
cd "$(dirname "$0")/.."
exec python3 -I - "$PWD/src/session" <<'PY'
import os, pty, re, select, signal, subprocess, sys, tempfile, time, urllib.parse

def embedded(file, name="script"):
    source = open(f"{sys.argv[1]}/{file}", encoding="utf-8").read()
    block = re.search(rf"^pub const {name} =\n((?:(?: *\\\\.*|\+\+ agent_shell\.integration\.renew \+\+)\n)+);", source, re.M)
    assert block, f"{file} 에서 {name} 을 못 찾았다"
    lines = [embedded("../agent_shell/integration.zig", "renew") if line.startswith("++") else re.sub(r"^ *\\\\", "", line) for line in block.group(1).splitlines()]
    return "\n".join(lines)


FORGET = embedded("task_launch.zig", "forget_script")
SCRIPT, PREPARE, CHECK, SCAN = embedded("task_launch.zig"), embedded("task_setup.zig"), embedded("task_setup.zig", "check_script"), embedded("task_leftover.zig")
assert "worktree add" in SCRIPT and 'exec "$shell"' in SCRIPT

root = tempfile.TemporaryDirectory(prefix="maru-task-")
base = os.path.realpath(root.name)
env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
env.update(GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1", LC_ALL="C", OUT=base + "/out")
git_id = ["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
os.mkdir(base + "/out")
os.mkdir(base + "/bin")


def executable(path, body):
    with open(path, "w", encoding="utf-8") as f:
        f.write(body)
    os.chmod(path, 0o755)


# 받은 인자를 NUL 로 나눠 적고, 선 폴더를 적는다. STOP 이면 ⌃Z 처럼 스스로 멈췄다가 이어지는지 본다.
executable(base + "/bin/claude", """#!/bin/sh
printf '%s\\0' "$@" > "$OUT/args"
pwd > "$OUT/ai-cwd"
printf '%s' "${MARU_TASK_PROMPT-(없음)}" > "$OUT/ai-prompt"
[ -z "${STOP:-}" ] || kill -STOP 0
[ -z "${HANG:-}" ] || { echo up > "$OUT/hanging"; sleep 30; }
echo done > "$OUT/ai-done"
exit "${AI_EXIT:-0}"
""")
shell = base + "/bin/zsh"
executable(shell, """#!/bin/sh
printf '%s\\0' "$@" > "$OUT/shell-args"
pwd > "$OUT/shell-cwd"
printf '%s' "${MARU_TASK_PROMPT-(없음)}" > "$OUT/shell-prompt"
printf '%s|%s|%s' "${ZDOTDIR-(없음)}" "${MARU_ZDOTDIR_PREV-(없음)}" "${MARU_SHELL_INTEGRATION-(없음)}" > "$OUT/shell-zdot"
""")
env["PATH"] = base + "/bin:" + env["PATH"]


def git(repo, *args, ok=True):
    p = subprocess.run(["git", "-C", repo, *git_id, *args], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    assert not ok or p.returncode == 0, p.stderr
    return p


def new_repo(name):
    repo = f"{base}/{name}"
    os.mkdir(repo)
    git(repo, "init", "-q", "-b", "main")
    with open(repo + "/.gitignore", "w") as f:
        f.write("build/\n")
    git(repo, "add", ".")
    git(repo, "commit", "-qm", "first")
    return repo


def out(name):
    path = f"{base}/out/{name}"
    return open(path, encoding="utf-8").read() if os.path.exists(path) else None


def launch(repo, folder, branch, flags, prompt, interrupt_at=None, setup=("",) * 5, prepare=PREPARE, **extra):
    """세션 우두머리 + 제어 터미널에서 — 앱의 PTY 와 같은 자리. `interrupt_at` 파일이 생기면 ⌃C 를 친다."""
    for name in os.listdir(base + "/out"):
        os.unlink(f"{base}/out/{name}")
    url = "file://" + urllib.parse.quote(folder)
    argv = ["/bin/sh", "-i", "-c", SCRIPT, "maru-task", repo, folder, branch, url, shell, "-l", "-i", "FAILED-TEXT",
            prepare, *setup, "COPYING", "OUTSIDE", "SETUP-FAILED", "claude", *flags]
    if prompt:
        argv += ["--", prompt]
    pid, fd = pty.fork()
    if pid == 0:
        os.chdir(base)
        os.execve(argv[0], argv, {**env, **extra})
    seen, end = b"", time.time() + 15
    status = None
    while time.time() < end:
        if select.select([fd], [], [], 0.05)[0]:
            try:
                chunk = os.read(fd, 65536)
            except OSError:
                chunk = b""
            seen += chunk
        if interrupt_at and out(interrupt_at):
            time.sleep(0.2)
            os.write(fd, b"\x03")
            interrupt_at = None
        if status is None:
            done, st = os.waitpid(pid, os.WNOHANG)
            if done:
                status = st
        elif not select.select([fd], [], [], 0)[0] or not chunk:
            break
    if status is None:
        os.kill(pid, signal.SIGKILL)
        os.waitpid(pid, 0)
        raise AssertionError(f"15초 안에 끝나지 않았다: {seen!r}")
    os.close(fd)
    return seen.decode("utf-8", "replace")


# 1. 공백·따옴표·한글 경로와 여러 줄 할 일 — 값은 바이트 그대로, AI 와 뒤에 남는 셸은 새 폴더에.
repo = new_repo("my $(touch PWNED) 'repo' 한글")
folder = repo + ".tasks/fix-login"
prompt = "--help 로그인 \"고쳐\" '줘' $(touch PWNED) `touch PWNED`\n둘째 줄; exit 3\n"
seen = launch(repo, folder, "task/fix-login", [], prompt, MARU_SHELL_INTEGRATION="/통합 dir/zsh", ZDOTDIR="/사용자 dir", AI_EXIT="7")
assert out("args") == "\0".join(["--", prompt]) + "\0", out("args")
assert out("shell-prompt") == prompt and out("ai-prompt") == "(없음)", "「다시 시작」이 쓸 할 일 글은 AI 가 끝난 뒤의 셸에만 남는다"
assert out("ai-cwd").strip() == folder
assert out("shell-cwd").strip() == folder, "AI 가 끝난 뒤 셸이 새 폴더에 있어야 한다"
assert out("shell-args") == "-l\0-i\0"
assert f"\x1b]7;file://{urllib.parse.quote(folder)}\x1b\\" in seen, "새 폴더를 OSC 7 로 알려야 한다"
assert git(folder, "branch", "--show-current").stdout.strip() == "task/fix-login"
assert not [p for p, d, f in os.walk(base) if "PWNED" in f + d], "값이 셸 글로 실행됐다"
assert out("shell-zdot") == "/통합 dir/zsh|/사용자 dir|(없음)", "마지막 셸이 zsh 통합을 다시 읽어야 한다(사용자의 ZDOTDIR 은 보존)"
print("ok 1 값 그대로 · AI 와 셸이 새 폴더에")

# 2. 브랜치가 이미 있으면 git 의 말을 그대로 보이고 AI 는 안 뜬다. 셸은 저장소에 남는다.
seen = launch(repo, repo + ".tasks/again", "task/fix-login", [], "hi")
assert out("ai-cwd") is None, "폴더를 못 만들었는데 AI 가 떴다"
assert "already exists" in seen and "FAILED-TEXT" in seen, seen
assert out("shell-cwd").strip() == repo
assert not os.path.exists(repo + ".tasks/again")
print("ok 2 worktree add 실패면 AI 없음")

# 3. 스스로 멈춘 AI(⌃Z)는 곧바로 이어진다 — 되살릴 셸이 없으니 멈춘 채면 터미널이 굳는다.
launch(repo, repo + ".tasks/stop", "task/stop", [], "", STOP="1")
assert out("ai-done") and out("args") == "\0", (out("ai-done"), out("args"))
print("ok 3 멈춘 AI 가 이어진다")

# 3-1. ⌃C 는 AI 만 끝낸다 — 새 폴더의 셸이 남는다. 폴더를 만드는 중의 ⌃C 도 AI 를 엉뚱한 데서 띄우지 않는다.
launch(repo, repo + ".tasks/int", "task/int", [], "", interrupt_at="hanging", HANG="1")
assert not out("ai-done") and out("shell-cwd").strip() == repo + ".tasks/int"
hook = repo + "/.git/hooks/post-checkout"
executable(hook, '#!/bin/sh\necho up > "$OUT/hanging"\nsleep 30\n')
seen = launch(repo, repo + ".tasks/int2", "task/int2", [], "", interrupt_at="hanging")
os.unlink(hook)
assert out("ai-cwd") is None and "FAILED-TEXT" in seen and out("shell-cwd").strip() == repo, seen
print("ok 3-1 ⌃C")

# 4. worktree 없이(지금 폴더).
launch("", repo, "", [], "hi")
assert out("ai-cwd").strip() == repo and out("shell-cwd").strip() == repo
print("ok 4 지금 폴더에서")


# 5. 정리 명령(앱이 쓰는 것과 같은 둘 — `--force`·`-D` 없음).
def remove(path):
    return git(repo, "worktree", "remove", path, ok=False)


with open(folder + "/new file.txt", "w") as f:
    f.write("x")
p = remove(folder)
assert p.returncode != 0 and "contains modified or untracked files" in p.stderr, p.stderr
assert os.path.exists(folder + "/new file.txt")
git(folder, "add", "-A")
git(folder, "commit", "-qm", "work")
os.mkdir(folder + "/build")
with open(folder + "/build/big.o", "w") as f:
    f.write("x" * 1000)
assert remove(folder).returncode == 0 and not os.path.exists(folder), "무시된 빌드 산출물은 함께 지워져야 한다"
assert git(repo, "branch", "-d", "task/fix-login", ok=False).returncode != 0, "합쳐지지 않은 커밋이 있으면 브랜치는 남는다"
assert git(repo, "log", "-1", "--format=%s", "task/fix-login").stdout.strip() == "work"
assert remove(repo + ".tasks/stop").returncode == 0
assert git(repo, "branch", "-d", "task/stop", ok=False).returncode == 0
print("ok 5 정리는 변경을 안 지우고, 무시된 산출물은 지운다")


# ── 폴더 준비 ──
def attributes(*patterns):
    """task_setup.zig 의 `plan` 이 내는 모양."""
    out = ""
    for pattern in patterns:
        sign, body = ("-", pattern[1:]) if pattern[0] == "!" else ("", pattern)
        inner = body.rstrip("/")
        lead = "/" if "/" in inner else ""
        out += f'"{lead}{body}" {sign}maru-copy\n"{lead or "**/"}{inner}/**" {sign}maru-copy\n'
    return out


def put(path, text="x", mode=0o644):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)
    os.chmod(path, mode)


def lines(script, *args):
    p = subprocess.run(["/bin/sh", "-c", script, "maru", *args], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=30)
    assert p.returncode == 0, p.stderr
    return p.stdout.splitlines()


DEFAULTS = attributes(".env", ".env.*")
repo = new_repo("준비 'repo'")
put(repo + "/.gitignore", ".env*\n!.env.example\nnode_modules/\nprivate/\n*.key\nlinks/\n")
put(repo + "/.env.example", "예시")
put(repo + "/apps/웹/page.txt")
git(repo, "add", ".")
git(repo, "commit", "-qm", "files")
put(repo + "/.env", "TOKEN=비밀", 0o600)
put(repo + "/.env.example", "예시 — 커밋 안 한 변경")
put(repo + "/apps/웹/.env.local", "WEB=1", 0o660)  # umask(022) 를 지나면 달라지는 권한
put(repo + "/scratch.txt", "추적 안 된 하던 일")
put(repo + "/node_modules/p/.env", "남의 것")
put(repo + "/node_modules/p/run.sh", "#!/bin/sh\n", 0o755)
put(repo + "/private/deep/a.json", "{}", 0o600)
put(repo + "/private/other.json", "{}")
os.chmod(repo + "/private/deep", 0o700)
put(base + "/outside/secret.key", "밖의 비밀")


def mode(path):
    return os.stat(path).st_mode & 0o777


# 6. 기본값: 무시된 .env 들만, 어느 깊이든, 권한 그대로. 추적되는 것·추적 안 된 것·의존성 폴더 안은 건드리지 않는다.
folder = repo + ".tasks/env"
seen = launch(repo, folder, "task/env", [], "hi", setup=("로그인 고치기", DEFAULTS, "", "", ""))
assert open(folder + "/.env").read() == "TOKEN=비밀" and mode(folder + "/.env") == 0o600
assert open(folder + "/apps/웹/.env.local").read() == "WEB=1" and mode(folder + "/apps/웹/.env.local") == 0o660
assert open(folder + "/.env.example").read() == "예시", "추적되는 파일은 덮지 않는다"
assert not os.path.exists(folder + "/scratch.txt") and not os.path.exists(folder + "/node_modules")
assert "COPYING .env, apps/웹/.env.local" in seen and "OUTSIDE" not in seen, seen
assert out("ai-cwd").strip() == folder and git(folder, "status", "--porcelain").stdout == ""
meta = git(folder, "rev-parse", "--absolute-git-dir").stdout.strip()
assert open(meta + "/maru-task").read() == "claude\n로그인 고치기\n"
print("ok 6 .env 복사 · 권한 그대로")

# 6-1. 주 저장소가 추적을 그만둔 파일은 새 폴더에 옛 판이 있다 — 그것을 덮지 않는다. 준비가 통째로 틀려도 AI 는 뜬다.
put(repo + "/old.key", "옛 판")
git(repo, "add", "-f", "old.key")
git(repo, "commit", "-qm", "old")
git(repo, "rm", "-q", "--cached", "old.key")
put(repo + "/old.key", "새 판")
folder = repo + ".tasks/keep"
launch(repo, folder, "task/keep", [], "", setup=("", attributes("*.key"), "", "", ""))
assert open(folder + "/old.key").read() == "옛 판"
git(repo, "reset", "-q", "--hard")
launch(repo, repo + ".tasks/broken", "task/broken", [], "", prepare="exit 3")
assert out("ai-done")
print("ok 6-1 덮지 않는다 · 준비가 틀려도 AI 는 뜬다")

# 7. 목록에 적은 큰 폴더는 폴더째, 통째로 무시된 폴더 안의 한 파일은 그것만. 빼기도 된다. 폴더의 권한도 따라온다.
folder = repo + ".tasks/listed"
wanted = attributes("node_modules", "private/deep/a.json", ".env*", "!.env.local")
seen = launch(repo, folder, "task/listed", [], "", setup=("", wanted, "private/deep/a.json\n", "", ""))
assert mode(folder + "/node_modules/p/run.sh") == 0o755 and os.path.exists(folder + "/node_modules/p/.env")
assert mode(folder + "/private/deep/a.json") == 0o600 and mode(folder + "/private/deep") == 0o700
assert not os.path.exists(folder + "/private/other.json") and not os.path.exists(folder + "/apps/웹/.env.local")
assert os.path.exists(folder + "/.env")
print("ok 7 폴더째 · 무시된 폴더 안 한 파일 · 빼기")

# 8. 저장소 밖으로 나가는 것은 복사하지 않는다 — 심링크 자신, 폴더 안의 심링크, 새 폴더 쪽 부모가 심링크인 것.
os.symlink("../outside/secret.key", repo + "/leak.key")
os.symlink(base + "/outside/secret.key", repo + "/absolute.key")
os.symlink("private/deep/a.json", repo + "/inside.key")
os.makedirs(repo + "/links/sub")
os.symlink("../../../outside", repo + "/links/sub/up")
os.symlink("../../apps", repo + "/links/sub/in")
os.symlink("/etc", repo + "/links/etc")
blob = subprocess.run(["git", "-C", repo, "hash-object", "-w", "--stdin"], input=base + "/outside", env=env, stdout=subprocess.PIPE, text=True, check=True).stdout.strip()
put(repo + "/trap/x.key", "빠져나갈 것")
git(repo, "update-index", "--add", "--cacheinfo", f"120000,{blob},trap")
git(repo, "commit", "-qm", "trap")
folder = repo + ".tasks/links"
seen = launch(repo, folder, "task/links", [], "", setup=("", attributes("*.key", "links/"), "", "", ""))
assert os.path.islink(folder + "/trap") and not os.path.exists(base + "/outside/x.key"), "새 폴더의 심링크를 타고 밖에 썼다"
assert not os.path.lexists(folder + "/leak.key") and not os.path.lexists(folder + "/absolute.key")
assert os.readlink(folder + "/inside.key") == "private/deep/a.json"
assert sorted(os.listdir(folder + "/links/sub")) == ["in"] and not os.path.lexists(folder + "/links/etc")
told = next(line for line in seen.splitlines() if "OUTSIDE" in line)
for name in ("leak.key", "absolute.key", "trap/x.key", "links/sub/up", "links/etc"):
    assert name in told, (name, told)
assert "inside.key" not in told and out("ai-cwd").strip() == folder
print("ok 8 밖으로 나가는 경로 거절")

# 9. 명령: 새 폴더에서 차례로, 주 저장소 자리를 알고. 하나가 실패하면 거기서 멈추고 까닭을 보이되 AI 는 뜬다. ⌃C 도 같다.
folder = repo + ".tasks/run"
seen = launch(repo, folder, "task/run", [], "hi", setup=("", DEFAULTS, "", 'pwd > ran; printf "%s" "$MARU_TASK_REPO" >> ran\nexit 7\ntouch never\n', ""))
assert open(folder + "/ran").read() == f"{folder}\n{repo}" and not os.path.exists(folder + "/never")
assert "$ exit 7" in seen and "SETUP-FAILED (7)" in seen and out("ai-cwd").strip() == folder, seen
seen = launch(repo, repo + ".tasks/run2", "task/run2", [], "", interrupt_at="hanging", setup=("", "", "", 'echo up > "$OUT/hanging"; sleep 30\ntouch never\n', ""))
assert "SETUP-FAILED" in seen and out("ai-done") and not os.path.exists(repo + ".tasks/run2/never"), seen
print("ok 9 명령이 실패해도 AI 는 뜬다")

# 10. 신뢰하지 않은 저장소 — 앱은 명령을 빼고 한 줄을 준다. 그 줄이 보이고, 복사와 AI 는 그대로다.
folder = repo + ".tasks/untrusted"
seen = launch(repo, folder, "task/untrusted", [], "", setup=("", DEFAULTS, "", "", "NOT-TRUSTED"))
assert "NOT-TRUSTED" in seen and os.path.exists(folder + "/.env") and out("ai-done")
print("ok 10 신뢰하지 않은 저장소는 알리기만")

# 11. 정리하기 전의 확인: 고친 복사본만 짚는다. 첫 명령이 고친 것·원본과 같아진 것·지운 것은 잃을 것이 없다.
folder = repo + ".tasks/edited"
launch(repo, folder, "task/edited", [], "", setup=("", DEFAULTS, "", "echo PORT=1 >> .env\n", ""))
meta = git(folder, "rev-parse", "--absolute-git-dir").stdout.strip()
assert lines(CHECK, repo, folder, meta) == []
put(folder + "/apps/웹/.env.local", "WEB=2")
assert lines(CHECK, repo, folder, meta) == ["apps/웹/.env.local"]
put(repo + "/apps/웹/.env.local", "WEB=2")
os.unlink(folder + "/.env")
assert lines(CHECK, repo, folder, meta) == []
put(folder + "/apps/웹/.env.local", "WEB=3")
assert git(repo, "worktree", "remove", repo + ".tasks/untrusted", ok=False).returncode == 0, "손대지 않은 복사본은 정리를 막지 않는다"
print("ok 11 고친 복사본을 찾는다")

# 12. 남은 폴더: 우리 작업 폴더만, 쓰는 중인 것은 빼고, 바뀐 수와 AI·제목. 지문이 없는 옛 폴더도 든다.
os.makedirs(repo + ".tasks/그냥 폴더")
git(repo, "worktree", "add", "-q", repo + ".tasks/old", "-b", "old")
other = new_repo("other")
git(other, "worktree", "add", "-q", repo + ".tasks/foreign", "-b", "foreign")
put(repo + ".tasks/env/새 파일.txt")
busy = [repo + ".tasks/" + name for name in ("links", "run", "run2", "listed", "keep", "broken")]
got = lines(SCAN, CHECK, "\n".join(busy), base + "/없는 저장소", repo)
assert got == [repo + ".tasks/edited\t1\tclaude\t", repo + ".tasks/env\t1\tclaude\t로그인 고치기", repo + ".tasks/old\t0\t\t"], got
print("ok 12 남은 폴더를 훑는다")
# 13. 폴더를 지운 뒤의 브랜치: git 이 합쳐졌다고 보면 지운다. 스쿼시한 것은 확인한 커밋 그대로일 때만 — 더한 커밋이 있거나, 확인하지 못했거나,
# 다른 폴더가 서 있으면 남는다.
repo = new_repo("forget")
def branch(name, squash=True):
    git(repo, "switch", "-qc", name, "main")
    put(f"{repo}/{name.replace('/', '-')}.txt", name)
    git(repo, "add", "."); git(repo, "commit", "-qm", name)
    tip = git(repo, "rev-parse", "HEAD").stdout.strip()
    git(repo, "switch", "-q", "main")
    if squash:
        git(repo, "merge", "-q", "--squash", name); git(repo, "commit", "-qm", "squash")
    git(repo, "config", f"branch.{name}.remote", "origin")
    return tip
def forget(name, landed=""):
    subprocess.run(["/bin/sh", "-c", FORGET, "maru", repo, name, landed, "git"], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    return git(repo, "rev-parse", "-q", "--verify", "refs/heads/" + name, ok=False).returncode != 0
tip = branch("task/squashed")
assert not forget("task/squashed"), "합쳐졌는지 모르면 남긴다"
assert not forget("task/squashed", "0" * 40)
assert forget("task/squashed", tip) and git(repo, "config", "branch.task/squashed.remote", ok=False).returncode != 0
tip = branch("task/more")
git(repo, "switch", "-q", "task/more"); git(repo, "commit", "-q", "--allow-empty", "-m", "더한 일"); git(repo, "switch", "-q", "main")
assert not forget("task/more", tip), "확인한 뒤 더한 커밋이 있다"
tip = branch("task/held")
git(repo, "worktree", "add", "-q", repo + ".tasks/held", "task/held")
assert not forget("task/held", tip), "다른 폴더가 서 있다"
branch("task/plain", squash=False); git(repo, "merge", "-q", "--no-edit", "task/plain")
assert forget("task/plain")
print("ok 13 합친 작업의 브랜치만 거둔다")
root.cleanup()
print("모두 통과")
PY
