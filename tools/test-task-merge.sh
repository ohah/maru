#!/bin/sh
# 작업의 결과 보기와 합치기 — src/session/task_merge.zig 의 두 스크립트를 진짜 git · 가짜 gh 로 끝까지 돌린다.
# 네트워크도 모델도 쓰지 않는다. 임시 폴더는 TMPDIR 아래에 만들고 스스로 지운다.
#
#   sh tools/test-task-merge.sh
set -eu
cd "$(dirname "$0")/.."
exec python3 -I - "$PWD/src/session/task_merge.zig" <<'PY'
import os, re, subprocess, sys, tempfile

source = open(sys.argv[1], encoding="utf-8").read()


def script(name):
    block = re.search(rf"^pub const {name} =\n((?: *\\\\.*\n)+);", source, re.M)
    assert block, f"{name} 을 소스에서 못 찾았다"
    return "\n".join(re.sub(r"^ *\\\\", "", line) for line in block.group(1).splitlines())


SURVEY, FINISH, PR = script("survey_script"), script("finish_script"), script("pr_script")
root = tempfile.TemporaryDirectory(prefix="maru-merge-")
base = os.path.realpath(root.name)
env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
env.update(GIT_CONFIG_GLOBAL=base + "/config", GIT_CONFIG_NOSYSTEM="1", LC_ALL="C", OUT=base + "/out", TMPDIR=base + "/tmp")
for name in ("out", "tmp", "bin"):
    os.mkdir(f"{base}/{name}")
with open(base + "/config", "w") as f:
    f.write("[user]\n name = t\n email = t@example.invalid\n[init]\n defaultBranch = main\n")
git_exe = subprocess.run(["/usr/bin/which", "git"], env=env, capture_output=True, text=True).stdout.strip()


def executable(path, body):
    with open(path, "w", encoding="utf-8") as f:
        f.write(body)
    os.chmod(path, 0o755)


gh = base + "/bin/gh"
executable(gh, """#!/bin/sh
printf '%s\\n' "$*" >> "$OUT/gh"
[ ! -e "$OUT/gh-code" ] || { echo 'gh 의 말' >&2; exit "$(cat "$OUT/gh-code")"; }
case "$1 $2" in
  'pr create') [ ! -e "$OUT/pr-exists" ] || { echo 'already exists' >&2; exit 1; }; echo https://example.invalid/pull/1 ;;
  'pr list')
    case "$*" in
      *'--state merged'*) [ ! -e "$OUT/pr-merged" ] || cat "$OUT/pr-merged" ;;
      *) [ ! -e "$OUT/pr-exists" ] || echo https://example.invalid/pull/1 ;;
    esac ;;
esac
""")


def git(at, *args, ok=True):
    p = subprocess.run([git_exe, "-C", at, *args], env=env, capture_output=True, text=True)
    assert not ok or p.returncode == 0, p.stderr
    return p


def write(path, text):
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)


def read(path):
    return open(path, encoding="utf-8").read()


def new_repo(name):
    repo = f"{base}/{name}"
    os.mkdir(repo)
    git(repo, "init", "-q")
    write(repo + "/.gitignore", "build/\n")
    write(repo + "/a.txt", "".join(f"줄 {i}\n" for i in range(20)))
    git(repo, "add", ".")
    git(repo, "commit", "-qm", "first")
    return repo


def task(repo, name):
    folder = f"{repo}.tasks/{name}"
    git(repo, "worktree", "add", "-q", "-b", "task/" + name, folder)
    return folder


def survey(repo, folder):
    before = git(folder, "status", "--porcelain").stdout, git(repo, "status", "--porcelain").stdout
    index = open(git(folder, "rev-parse", "--absolute-git-dir").stdout.strip() + "/index", "rb").read()
    p = subprocess.run(["/bin/sh", "-c", SURVEY, "maru-result", repo, folder, git_exe, "--no-optional-locks", "-c", "core.quotePath=false"],
                       env=env, capture_output=True, text=True)
    assert p.returncode == 0, p.stderr
    assert before == (git(folder, "status", "--porcelain").stdout, git(repo, "status", "--porcelain").stdout)
    assert index == open(git(folder, "rev-parse", "--absolute-git-dir").stdout.strip() + "/index", "rb").read(), "살피기가 index 를 바꿨다"
    assert not os.listdir(base + "/tmp"), "임시 index 가 남았다"
    head, body = p.stdout.split("\n\n", 1)
    facts = dict(line.split(" ", 1) for line in head.splitlines())
    files = {line.split("\t", 2)[2]: tuple(line.split("\t")[:2]) for line in body.splitlines() if not line.startswith(":")}
    assert len(files) == sum(line.startswith(":") for line in body.splitlines())
    return facts, files


def finish(mode, repo, folder, title="제목", commit="", into="main", branch=None):
    branch = branch or "task/" + os.path.basename(folder)
    p = subprocess.run(["/bin/sh", "-c", FINISH, "maru-finish", mode, repo, folder, into, branch, commit, title, git_exe, gh],
                       env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
    assert p.returncode == 0, p.stderr
    word, *extra = p.stdout.splitlines()
    return word, extra, p.stderr


def head(at):
    return git(at, "rev-parse", "HEAD").stdout.strip()


def state(repo):
    """주 저장소의 모든 것 — 되돌렸으면 바이트까지 같아야 한다."""
    files = {name: open(f"{repo}/{name}", "rb").read() for name in sorted(os.listdir(repo)) if os.path.isfile(f"{repo}/{name}")}
    return head(repo), git(repo, "status", "--porcelain").stdout, git(repo, "stash", "list").stdout, files


def cleans(repo, folder, branch_goes=True):
    """앱의 정리와 같은 두 명령."""
    assert git(repo, "worktree", "remove", folder, ok=False).returncode == 0
    gone = git(repo, "branch", "-d", "task/" + os.path.basename(folder), ok=False).returncode == 0
    assert gone == branch_goes, git(repo, "branch", "-a").stdout


# 1. 살피기 — 커밋한 것·고친 것·새 파일(한글·빈칸)을 갈라진 자리부터 함께 세고, 무시된 것과 main 의 새 커밋은 세지 않는다.
repo = new_repo("my $(touch PWNED) 'repo' 한글")
fix = task(repo, "fix")
facts, files = survey(repo, fix)
assert facts == {"base": "main", "branch": "task/fix", "fork": head(repo), "head": head(repo), "loose": "0", "pushed": "", "remote": ""} and not files, (facts, files)
write(fix + "/b.txt", "하나\n둘\n")
git(fix, "add", ".")
git(fix, "commit", "-qm", "b")
write(fix + "/a.txt", read(fix + "/a.txt").replace("줄 3\n", "고침\n더함\n"))
write(fix + "/새 파일.txt", "x\ny\nz")
os.mkdir(fix + "/build")
write(fix + "/build/big.o", "x")
write(repo + "/main-only.txt", "x\n")
git(repo, "add", ".")
git(repo, "commit", "-qm", "main 이 앞서 갔다")
facts, files = survey(repo, fix)
assert facts["fork"] == git(repo, "rev-parse", "HEAD~1").stdout.strip() and facts["loose"] == "2", facts
assert files == {"a.txt": ("2", "1"), "b.txt": ("2", "0"), "새 파일.txt": ("3", "0")}, files
print("ok 1 살피기")

# 2. 저장 안 한 변경 — 허락 없이는 아무것도 하지 않고, 허락하면 커밋하고 합친다. 제목은 글자 그대로다.
before = state(repo), head(fix), git(fix, "status", "--porcelain").stdout
assert finish("merge", repo, fix)[0] == "task_edited"
assert before == (state(repo), head(fix), git(fix, "status", "--porcelain").stdout)
title = "-m \"제목\" '$(touch PWNED)' `touch PWNED`"
assert finish("merge", repo, fix, title, commit="1")[0] == "merged"
assert git(fix, "log", "-1", "--format=%s").stdout.strip() == title
assert read(repo + "/새 파일.txt") == "x\ny\nz" and "더함" in read(repo + "/a.txt") and os.path.exists(repo + "/main-only.txt")
assert not git(repo, "status", "--porcelain").stdout
assert not [p for p, d, f in os.walk(base) if "PWNED" in f + d], "값이 셸 글로 실행됐다"
print("ok 2 커밋하고 합치기")

# 3. 이미 합쳐졌으면 그렇게 말하고, 살피기는 바뀐 것이 없다고 한다. 정리의 `branch -d` 가 이제 통한다.
before = state(repo)
assert finish("merge", repo, fix)[0] == "already" and state(repo) == before
assert not survey(repo, fix)[1]
cleans(repo, fix)
print("ok 3 이미 합쳐짐 · 정리")

# 4. 깨끗한 합치기(빨리 감기).
ff = task(repo, "ff")
write(ff + "/c.txt", "c\n")
git(ff, "add", ".")
git(ff, "commit", "-qm", "c")
assert finish("merge", repo, ff)[0] == "merged" and head(repo) == head(ff)
cleans(repo, ff)
print("ok 4 깨끗한 합치기")

# 5. 주 저장소에 저장 안 한 변경이 있으면 시작도 하지 않는다 — 고친 것이든 올려 둔 것이든. 작업 쪽도 커밋하지 않는다.
dirty = task(repo, "dirty")
write(dirty + "/d.txt", "d\n")
for stage in (False, True):
    write(repo + "/a.txt", read(repo + "/a.txt") + "내 것\n")
    if stage:
        git(repo, "add", "a.txt")
    before = state(repo), git(dirty, "status", "--porcelain").stdout
    assert finish("merge", repo, dirty, commit="1")[0] == "base_edited"
    assert before == (state(repo), git(dirty, "status", "--porcelain").stdout)
    git(repo, "add", "a.txt")
    git(repo, "commit", "-qm", "내 것")
print("ok 5 주 저장소가 더러움")

# 6. 충돌 — 되돌려 바이트까지 원래대로 두고, 어느 파일인지 말한다. 추적 안 하는 파일도 그대로다.
write(dirty + "/a.txt", read(dirty + "/a.txt").replace("줄 0\n", "저쪽\n"))
write(repo + "/a.txt", read(repo + "/a.txt").replace("줄 0\n", "이쪽\n"))
git(repo, "commit", "-qam", "이쪽")
write(repo + "/note.txt", "추적 안 함\n")
before = state(repo)
word, extra, _ = finish("merge", repo, dirty, commit="1")
assert (word, extra) == ("conflict", ["a.txt"]), (word, extra)
assert state(repo) == before
assert not git(dirty, "status", "--porcelain").stdout and "저쪽" in read(dirty + "/a.txt"), "작업 쪽의 일은 커밋으로 남는다"
print("ok 6 충돌 되돌리기")

# 7. 추적 안 하는 파일을 덮어쓸 자리면 git 이 거절한다 — 그 파일은 그대로다.
over = task(repo, "over")
write(over + "/note.txt", "작업 것\n")
word, _, said = finish("merge", repo, over, commit="1")
assert word == "merge_failed" and "note.txt" in said and state(repo) == before, (word, said)
print("ok 7 덮어쓰지 않는다")

# 8. 하던 합치기가 남아 있으면 손대지 않는다 — 어느 쪽이든. 사용자가 풀던 것을 `--abort` 로 지우지 않는다.
assert git(repo, "merge", "task/dirty", ok=False).returncode != 0
write(repo + "/a.txt", "풀던 중\n")
before = state(repo)
assert finish("merge", repo, over)[0] == "base_busy" and state(repo) == before
git(repo, "merge", "--abort")
assert git(dirty, "merge", "main", ok=False).returncode != 0
before = git(dirty, "status", "--porcelain").stdout
assert finish("merge", repo, dirty, commit="1")[0] == "task_busy" and git(dirty, "status", "--porcelain").stdout == before
git(dirty, "merge", "--abort")
print("ok 8 하던 합치기는 그대로")

# 9. 화면이 본 브랜치와 다르면 멈춘다.
assert finish("merge", repo, over, into="other")[0] == "base_moved"
assert finish("merge", repo, over, branch="task/ff")[0] == "task_moved"
print("ok 9 브랜치가 바뀜")

# 10. 사용자의 훅을 건너뛰지 않는다. 거절하면 되돌린다. 합치기를 미루는 설정이 있어도 반쯤 하고 끝내지 않는다.
hooks = repo + "/.git/hooks"
later = task(repo, "later")
write(later + "/e.txt", "e\n")
executable(hooks + "/pre-commit", "#!/bin/sh\necho 'hook said no' >&2\nexit 1\n")
word, _, said = finish("merge", repo, later, commit="1")
assert word == "commit_failed" and "hook said no" in said and read(later + "/e.txt") == "e\n"
os.unlink(hooks + "/pre-commit")
write(repo + "/main2.txt", "x\n")
git(repo, "add", "main2.txt")
git(repo, "commit", "-qm", "main2")
executable(hooks + "/pre-merge-commit", "#!/bin/sh\necho 'merge hook said no' >&2\nexit 1\n")
before = state(repo)
word, _, said = finish("merge", repo, later, commit="1")
assert word == "merge_failed" and "merge hook said no" in said and state(repo) == before, (word, said)
os.unlink(hooks + "/pre-merge-commit")
git(repo, "config", "branch.main.mergeOptions", "--squash")
assert finish("merge", repo, later)[0] == "merged" and not survey(repo, later)[1]
cleans(repo, later)
print("ok 10 훅과 설정")

# 11. PR — 이때만 원격에 올린다. 주 저장소가 더러워도 된다(건드리지 않으므로). 두 번째는 올리기만 한다.
remote = base + "/remote.git"
subprocess.run([git_exe, "init", "-q", "--bare", remote], env=env, check=True)
git(repo, "remote", "add", "origin", remote)
pr = task(repo, "pr")
write(pr + "/f.txt", "f\n")
assert survey(repo, pr)[0]["remote"] == "origin"
assert not git(remote, "branch").stdout, "고르기 전에 원격에 올렸다"
write(repo + "/a.txt", "내 것\n")
before = state(repo)
assert finish("pr", repo, pr, title)[0] == "task_edited"
# 로그인하지 않았거나 GitHub 가 답하지 않으면 커밋하기 전에 멈춘다 — 작업도 원격도 그대로다.
undone = state(pr)
for code, want in (("4", "pr_login"), ("1", "pr_unready")):
    write(base + "/out/gh-code", code)
    word, _, said = finish("pr", repo, pr, title, commit="1")
    assert word == want and "gh 의 말" in said and state(pr) == undone, (word, said)
assert not git(remote, "branch").stdout, "로그인도 안 했는데 원격에 올렸다"
os.remove(base + "/out/gh-code")
os.remove(base + "/out/gh")
word, extra, said = finish("pr", repo, pr, title, commit="1")
assert (word, extra) == ("pr_made", ["https://example.invalid/pull/1"]), (word, extra, said)
assert state(repo) == before
assert git(remote, "branch", "--format=%(refname:short)").stdout.split() == ["task/pr"]
calls = read(base + "/out/gh").splitlines()
assert calls[0].startswith("pr list --head task/pr"), calls
assert calls[1:] == [f"pr create --fill --head task/pr --base main --title {title}", "pr view task/pr --web"], calls
write(base + "/out/pr-exists", "")
write(pr + "/g.txt", "g\n")
assert finish("pr", repo, pr, commit="1")[:2] == ("pr_updated", ["https://example.invalid/pull/1"])
assert git(remote, "rev-parse", "task/pr").stdout.strip() == head(pr)
write(pr + "/h.txt", "h\n")
git(pr, "add", ".")
git(pr, "commit", "-qm", "올린 뒤")
git(repo, "remote", "set-url", "origin", base + "/nowhere.git")
assert finish("pr", repo, pr)[0] == "push_failed"
cleans(repo, pr, branch_goes=False)  # 올리지 않은 커밋이 있으면 브랜치는 남는다
git(repo, "branch", "-f", "task/pr", "task/pr~1")
assert git(repo, "branch", "-d", "task/pr", ok=False).returncode == 0, "모두 올렸으면 지워도 커밋은 원격에 있다"
assert git(remote, "log", "-1", "--format=%H", "task/pr").stdout.strip()
assert not [p for p, d, f in os.walk(base) if "PWNED" in f + d], "값이 셸 글로 실행됐다"
print("ok 11 PR")

# 12. 스쿼시·리베이스로 합쳐진 것을 받으면 갈라진 자리는 그대로여도 「다 들어 있다」를 안다. 모르면 아니라고 한다.
repo = new_repo("squash")


def inside(folder):
    facts, files = survey(repo, folder)
    return facts.get("inside") == "1", len(files)


def commit(at, name, text, said="x"):
    write(f"{at}/{name}", text)
    git(at, "add", ".")
    git(at, "commit", "-qm", said)


def edited(at, old, new):
    return read(at + "/a.txt").replace(old, new)


sq = task(repo, "sq")
commit(sq, "a.txt", edited(sq, "줄 3\n", "작업 3\n더함\n"))
commit(sq, "빈칸 [x] 파일.txt", "하나\n")
assert inside(sq) == (False, 2)
commit(repo, "main.txt", "x\n")
git(repo, "merge", "--squash", "task/sq")
git(repo, "commit", "-qm", "스쿼시")
assert inside(sq) == (True, 2), "받은 그대로"
commit(repo, "a.txt", edited(repo, "줄 15\n", "main 15\n"))
assert inside(sq) == (True, 2), "main 이 같은 파일의 다른 곳을 더 고쳤다"
commit(repo, "a.txt", edited(repo, "작업 3\n", "다시 3\n"))
assert inside(sq) == (True, 2), "main 이 바로 그 줄을 또 고쳤다"
write(sq + "/new.txt", "저장 안 함\n")
assert not inside(sq)[0], "저장 안 한 일이 있다"
commit(sq, "new.txt", "더 한 일\n")
assert not inside(sq)[0], "합친 뒤 더 한 일이 있다"

rb = task(repo, "rb")
commit(rb, "a.txt", edited(rb, "줄 8\n", "작업 8\n"))
commit(rb, "r.txt", "r\n")
commit(repo, "a.txt", edited(repo, "줄 18\n", "main 18\n"))
git(repo, "cherry-pick", "task/rb~1")
assert not inside(rb)[0], "하나만 들어갔다"
git(repo, "cherry-pick", "task/rb")
commit(repo, "r.txt", "main 이 또 고침\n")
assert inside(rb) == (True, 2), "리베이스로 하나씩 들어갔다"

# 비슷하지만 같지 않은 것 — 빈칸만 다르거나, 같은 그림 파일을 다르게 고쳤다.
near = task(repo, "near")
commit(near, "a.txt", edited(near, "줄 10\n", "    줄 10\n"))
commit(repo, "a.txt", edited(repo, "줄 10\n", "\t줄 10\n"))
assert not inside(near)[0], "빈칸이 다르다"
for at in (repo, task(repo, "pic")):
    with open(at + "/p.bin", "wb") as f:
        f.write(b"\0" + at.encode())
    git(at, "add", ".")
    git(at, "commit", "-qm", "p")
assert not inside(f"{repo}.tasks/pic")[0], "다른 그림이다"
print("ok 12 스쿼시·리베이스")

# 13. GitHub 에서 합쳐졌나 — 지금 커밋이 그 PR 에 있을 때만. 물어보지 못하면 모른다고 한다.
def merged(folder, commit=None):
    p = subprocess.run(["/bin/sh", "-c", PR, "maru-pr", folder, "task/" + os.path.basename(folder), commit or head(folder), gh],
                       env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
    return p.returncode, p.stdout


os.remove(base + "/out/gh")
assert merged(rb) == (0, "")
write(base + "/out/pr-merged", git(repo, "rev-parse", "task/rb~1").stdout + head(rb) + "\n")
assert merged(rb) == (0, "merged\n")
assert merged(rb, "0" * 40) == (0, ""), "올린 뒤 더 한 일이 있다"
write(base + "/out/gh-code", "4")
assert merged(rb)[0] != 0
os.remove(base + "/out/gh-code")
assert set(read(base + "/out/gh").splitlines()) == {"pr list --head task/rb --state merged --limit 5 --json commits --jq .[].commits[].oid"}
print("ok 13 GitHub 에서 합쳐짐")
root.cleanup()
print("모두 통과")
PY
