#!/bin/sh
# 「새 작업」이 터미널 안에서 돌리는 스크립트(src/session/task_launch.zig 의 `script`)를 진짜 git · 가짜 AI · 진짜 PTY 로 끝까지 돌린다.
# 모델은 부르지 않는다. 임시 폴더는 TMPDIR 아래에 만들고 스스로 지운다.
#
#   sh tools/test-task-launch.sh
set -eu
cd "$(dirname "$0")/.."
exec python3 -I - "$PWD/src/session/task_launch.zig" <<'PY'
import os, pty, re, select, signal, subprocess, sys, tempfile, time, urllib.parse

source = open(sys.argv[1], encoding="utf-8").read()
block = re.search(r"^pub const script =\n((?: *\\\\.*\n)+);", source, re.M)
assert block, "스크립트를 소스에서 못 찾았다"
SCRIPT = "\n".join(re.sub(r"^ *\\\\", "", line) for line in block.group(1).splitlines())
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
printf '%s|%s' "${ZDOTDIR-(없음)}" "${MARU_ZDOTDIR_PREV-(없음)}" > "$OUT/shell-zdot"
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


def launch(repo, folder, branch, flags, prompt, interrupt_at=None, zdot="", **extra):
    """세션 우두머리 + 제어 터미널에서 — 앱의 PTY 와 같은 자리. `interrupt_at` 파일이 생기면 ⌃C 를 친다."""
    for name in os.listdir(base + "/out"):
        os.unlink(f"{base}/out/{name}")
    url = "file://" + urllib.parse.quote(folder)
    argv = ["/bin/sh", "-i", "-c", SCRIPT, "maru-task", repo, folder, branch, url, shell, "-l", "-i", "FAILED-TEXT", zdot, "claude", *flags]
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
seen = launch(repo, folder, "task/fix-login", [], prompt, zdot="/통합 dir", ZDOTDIR="/사용자 dir", AI_EXIT="7")
assert out("args") == "\0".join(["--", prompt]) + "\0", out("args")
assert out("shell-prompt") == prompt and out("ai-prompt") == "(없음)", "「다시 시작」이 쓸 할 일 글은 AI 가 끝난 뒤의 셸에만 남는다"
assert out("ai-cwd").strip() == folder
assert out("shell-cwd").strip() == folder, "AI 가 끝난 뒤 셸이 새 폴더에 있어야 한다"
assert out("shell-args") == "-l\0-i\0"
assert f"\x1b]7;file://{urllib.parse.quote(folder)}\x1b\\" in seen, "새 폴더를 OSC 7 로 알려야 한다"
assert git(folder, "branch", "--show-current").stdout.strip() == "task/fix-login"
assert not [p for p, d, f in os.walk(base) if "PWNED" in f + d], "값이 셸 글로 실행됐다"
assert out("shell-zdot") == "/통합 dir|/사용자 dir", "마지막 셸이 zsh 통합을 다시 읽어야 한다(사용자의 ZDOTDIR 은 보존)"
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
root.cleanup()
print("모두 통과")
PY
