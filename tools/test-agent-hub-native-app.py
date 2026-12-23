#!/usr/bin/env python3
"""Real AppKit/PTY/socket hub integration with deterministic external CLI fixtures.

No paid provider calls or global configuration writes. Only the spawned app and fixture
processes are stopped. Provider flags, native caller proof, CLI and MCP paths are real.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import select
import shlex
import signal
import subprocess
import sys
import tempfile
import time
# HOME 보다 먼저 읽혀 격리 HOME 을 앞지르는 환경변수 — 물려받으면 시험 앱이 사용자의 진짜 훅(`CLAUDE_CONFIG_DIR`·`CODEX_HOME`)·
# 캐시·설정(`XDG_*`·`MARU_CONFIG`)에 쓴다. 앱을 띄우는 대본들의 `unset` 줄·build.zig `home_overriding_env` 와 같은 목록이다.
HOME_OVERRIDING_ENV = ('CLAUDE_CONFIG_DIR', 'CODEX_HOME', 'XDG_CACHE_HOME', 'XDG_CONFIG_HOME',
                       'XDG_DATA_HOME', 'XDG_STATE_HOME', 'MARU_CONFIG', 'MARU_PANE_ID')



def ppm_is_complete(path):
    """The Metal writer creates the file before the last pixel write finishes."""
    try:
        with path.open("rb") as stream:
            magic = stream.readline(64)
            dimensions = stream.readline(64)
            maximum = stream.readline(64)
            if magic != b"P6\n" or not dimensions.endswith(b"\n") or maximum != b"255\n":
                return False
            try:
                width, height = map(int, dimensions.split())
            except ValueError:
                return False
            size = width * height * 3
            return 0 < width and 0 < height and size <= 64 * 1024 * 1024 and os.fstat(stream.fileno()).st_size == stream.tell() + size
    except FileNotFoundError:
        return False


def wait_for(predicate, timeout=30):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(.1)
    raise TimeoutError("fixture condition timed out")


def publish_json(path, value):
    # 바깥 프로세스가 파일이 생기면 곧바로 읽는다 — 쓰다 만 JSON 을 보이지 않게 다 쓴 뒤 이름을 바꾼다.
    temporary = path.with_name(path.name + f".tmp-{os.getpid()}")
    temporary.write_text(json.dumps(value))
    temporary.replace(path)


def cli(root, executable, *args, ok=True, extra_env=None):
    env = dict(os.environ, **(extra_env or {}))
    process = subprocess.run([executable, *map(str, args)], env=env, capture_output=True, text=True, timeout=10)
    record = dict(args=args, code=process.returncode, stdout=process.stdout, stderr=process.stderr)
    with (root / f"requests-{os.getpid()}.jsonl").open("a") as out:
        out.write(json.dumps(record, ensure_ascii=False) + "\n")
    value = json.loads(process.stdout)
    if ok:
        assert process.returncode == 0 and "error" not in value, record
    else:
        assert process.returncode != 0 and "error" in value, record
    return value.get("result", value)


class MCP:
    def __init__(self, executable, root, environment):
        self.process = subprocess.Popen([executable, "mcp"], env=environment, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.sequence = 0
        self.buffer = b""
        self.log = root / f"mcp-{os.getpid()}.jsonl"

    def call(self, name, arguments, ok=True):
        self.sequence += 1
        self.process.stdin.write((json.dumps(dict(jsonrpc="2.0", id=self.sequence, method="tools/call", params=dict(name=name, arguments=arguments))) + "\n").encode())
        self.process.stdin.flush()
        deadline = time.monotonic() + 12
        while b"\n" not in self.buffer:
            left = deadline - time.monotonic()
            assert left > 0 and select.select([self.process.stdout], [], [], left)[0], "MCP timeout"
            chunk = os.read(self.process.stdout.fileno(), 65536)
            assert chunk, "MCP EOF"
            self.buffer += chunk
        line, self.buffer = self.buffer.split(b"\n", 1)
        reply = json.loads(line)
        with self.log.open("a") as out:
            out.write(json.dumps(dict(tool=name, arguments=arguments, reply=reply), ensure_ascii=False) + "\n")
        assert reply["id"] == self.sequence, reply
        result = reply["result"]
        assert bool(result.get("isError", False)) != ok, reply
        if not ok:
            return reply
        wire = json.loads(result["content"][0]["text"])
        return wire.get("result", wire)

    def close(self):
        self.process.stdin.close()
        self.process.wait(timeout=5)


def provider(root, executable, kind, arguments):
    task = int(os.environ["MARU_HUB_TASK"])
    incarnation = int(os.environ["MARU_HUB_INCARNATION"])
    (root / f"launch-{incarnation}.json").write_text(json.dumps(dict(pid=os.getpid(), task=task, incarnation=incarnation, kind=kind, argv=arguments)))
    # Exercise the stdio client's environment filtering, rather than accidentally relying
    # on Python inheriting everything. These are the provider's invocation-local settings.
    child_env = {k: v for k, v in os.environ.items() if k in ["HOME", "PATH", "USER", "SHELL", "TMPDIR"]}
    if kind == "codex":
        for i, arg in enumerate(arguments[:-1]):
            if arg != "-c":
                continue
            key, value = arguments[i + 1].split("=", 1)
            if key == "mcp_servers.maru_hub.env_vars":
                for name in json.loads(value):
                    if name in os.environ:
                        child_env[name] = os.environ[name]
            elif key.startswith("mcp_servers.maru_hub.env."):
                child_env[key.removeprefix("mcp_servers.maru_hub.env.")] = json.loads(value)
    else:
        config = json.loads(arguments[arguments.index("--mcp-config") + 1])
        for key, value in config["mcpServers"]["maru_hub"].get("env", {}).items():
            # Synthetic provider expansion; actual Claude is checked separately.
            if value.startswith("${") and value.endswith(":-}"):
                value = os.environ.get(value[2:-3], "")
            child_env[key] = value
    mcp = MCP(executable, root, child_env)
    try:
        if task == 0:
            print(f"Maru controller fixture: {kind}\nReal Maru CLI/MCP; synthetic provider responses.\n", flush=True)
            assert ("exec" not in arguments) if kind == "codex" else ("--print" not in arguments)
            target = cli(root, executable, "panes", "list")[0]["surface"]
            cli(root, executable, "session", "send-text", target, "--text=CONTROLLER_FORBIDDEN", ok=False)
            mcp.call("session_send_text", dict(id=target, text="CONTROLLER_FORBIDDEN"), ok=False)
            ids = []
            for key in ["one", "two", "cancel", "fail"]:
                result = mcp.call("hub_submit", dict(key=key, title=key, prompt="Operate only the isolated fixture pane"))
                ids.append(result["id"])
            duplicate = mcp.call("hub_submit", dict(key="one", title="one", prompt="Operate only the isolated fixture pane"))
            assert duplicate["id"] == ids[0]
            mcp.call("hub_submit", dict(key="one", title="one", prompt="different"), ok=False)
            wait_for(lambda: (root / f"worker-{ids[2]}.json").exists())
            mcp.call("hub_cancel", dict(id=ids[2]))
            def settled():
                tasks = mcp.call("hub_status", {})["tasks"]
                return tasks if len(tasks) == 4 and tasks[-1]["status"] == "failed" else None
            tasks = wait_for(settled)
            assert [t["status"] for t in tasks] == ["succeeded", "succeeded", "cancelled", "failed"], tasks
            first = mcp.call("hub_task", dict(id=ids[0]))
            assert first["result"] == "fixture completed one" and first["settled"], first
            for task_result in tasks:
                print(f"Task {task_result['id']}: {task_result['title']} - {task_result['status']}", flush=True)
            (root / "controller-result.json").write_text(json.dumps(dict(passed=True, ids=ids, tasks=tasks)))
            while True:
                time.sleep(1)
        else:
            assert (arguments[0] == "exec") if kind == "codex" else (arguments[0] == "--print")
            lock = os.open(root / "writer-lock", os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
            try:
                current = mcp.call("hub_task", dict(id=task))
                (root / f"worker-{task}.json").write_text(json.dumps(dict(task=task, incarnation=incarnation, title=current["title"], started=time.monotonic())))
                if current["title"] == "cancel":
                    while True:
                        time.sleep(.1)
                elif current["title"] == "fail":
                    return
                target = cli(root, executable, "panes", "list")[0]["surface"]
                cli(root, executable, "session", "send-text", target, "--text=SUPERVISOR_OK_" + current["title"])
                cli(root, executable, "session", "send-text", target, "--text=STALE_FORBIDDEN", ok=False,
                    extra_env={"MARU_HUB_INCARNATION": str(incarnation + 1)})
                mcp.call("hub_complete", dict(id=task, result="fixture completed " + current["title"], succeeded=True))
                cli(root, executable, "session", "send-text", target, "--text=AFTER_COMPLETE_FORBIDDEN", ok=False)
                time.sleep(.5)  # The next worker must wait for native exit, not the report.
            finally:
                os.close(lock)
                (root / "writer-lock").unlink()
    except KeyboardInterrupt:
        (root / f"cancelled-{task}").touch()
    except Exception as exc:
        (root / f"provider-error-{incarnation}.json").write_text(json.dumps(dict(error=repr(exc))))
        raise
    finally:
        mcp.close()


def pane(root, executable, kind):
    try:
        wait_for(lambda: list((root / "cache/maru/control").glob("*.sock")))
        window = cli(root, executable, "windows", "list")["windows"][0]["window"]
        invalid = subprocess.run([executable, "hub", "start", "controller", "--provider", "invalid"], capture_output=True, text=True, timeout=10)
        assert invalid.returncode != 0 and "OutOfRange" in invalid.stderr
        (root / "invalid-provider.json").write_text(json.dumps(dict(code=invalid.returncode, stderr=invalid.stderr)))
        mode = (root / "launch-mode").read_text()
        initial = cli(root, executable, "hub", "status")
        assert initial["controller"]["provider"] == initial["supervisor"]["provider"] == "claude", initial
        supervisor_kind = (root / "expected-supervisor").read_text()
        expected = {"controller": kind, "supervisor": supervisor_kind}
        def controls():
            def published():
                try:
                    return cli(root, executable, "hub", "controls", "--window", window)
                except AssertionError:
                    return None  # A state change has not reached the next published frame yet.
            return wait_for(published, 5)

        def click_control(intent, *, role=None, provider=None, task="any", model=None, enabled=True, visible=None):
            def matching(snapshot):
                return [item for item in snapshot["controls"]
                        if item["intent"] == intent and item["enabled"] == enabled
                        and (role is None or item["role"] == role)
                        and (provider is None or item["provider"] == provider)
                        and (task == "any" or item["task"] == task)
                        and (model is None or item["model"] == model)
                        and (visible is None or item["visible"] == visible)]
            snapshot = controls()
            found = matching(snapshot)
            if not found and role == "supervisor":
                settings = [item for item in snapshot["controls"] if item["intent"] == "advanced" and item["visible"] is True and item["enabled"]]
                if settings:
                    click_control("advanced", visible=True)
                    snapshot = controls()
                    found = matching(snapshot)
            if not found and snapshot["scroll"]["offset"]:
                anchor = snapshot["scroll"]
                cli(root, executable, "app", "scroll", window, "--x", anchor["x"], "--y", anchor["y"], "--dx=0", "--dy=10000")
                time.sleep(.1)
            for _ in range(64):
                snapshot = controls()
                found = matching(snapshot)
                if found:
                    target = found[0]
                    with (root / "ui-controls.jsonl").open("a") as log:
                        log.write(json.dumps(dict(epoch=snapshot["epoch"], target=target)) + "\n")
                    cli(root, executable, "app", "click", window, target["x"], target["y"])
                    time.sleep(.1)
                    return
                anchor = snapshot["scroll"]
                if anchor["offset"] >= anchor["max"]:
                    break
                cli(root, executable, "app", "scroll", window, "--x", anchor["x"], "--y", anchor["y"], "--dx=0", "--dy=-4")
                time.sleep(.1)
            raise AssertionError(dict(missing=intent, role=role, provider=provider, task=task, model=model, snapshot=snapshot))

        def choose(role, provider):
            click_control("select_provider", role=role, provider=provider)
            assert cli(root, executable, "hub", "status")[role]["provider"] == provider
        if mode == "ui":
            # Discover the product's published controls instead of guessing
            # coordinates; app.click still traverses the normal pointer path.
            for role in ["controller", "supervisor"]:
                choose(role, "codex")
                choose(role, expected[role])
            click_control("start", role="controller")
            wait_for(lambda: cli(root, executable, "hub", "status")["controller"]["phase"] == "live", 10)
        elif mode == "default":
            assert kind == "claude"
            cli(root, executable, "hub", "start", "controller")
        else:
            if supervisor_kind != "claude":
                cli(root, executable, "hub", "start", "supervisor", "--provider", supervisor_kind)
            cli(root, executable, "hub", "start", "controller", "--provider", kind)
        cli(root, executable, "hub", "start", "controller", "--provider", kind, ok=False)
        def controller_finished():
            errors = list(root.glob("provider-error-*"))
            assert not errors, [p.read_text() for p in errors]
            return (root / "controller-result.json").exists()
        wait_for(controller_finished, 60)
        assert not list(root.glob("provider-error-*")), "provider failed"
        if mode == "ui":
            if any(item["intent"] == "advanced" and item["visible"] is True for item in controls()["controls"]):
                click_control("advanced", visible=True)
            locked = controls()
            for role in ["controller", "supervisor"]:
                assert not any(item["intent"] == "select_provider" and item["role"] == role for item in locked["controls"]), locked
                opposite = "codex" if expected[role] == "claude" else "claude"
                cli(root, executable, "hub", "provider", role, "--provider", opposite, ok=False)
                assert cli(root, executable, "hub", "status")[role]["provider"] == expected[role]
            cli(root, executable, "hub", "stop", "supervisor")
            choose("supervisor", "codex" if supervisor_kind == "claude" else "claude")
            choose("supervisor", supervisor_kind)
            cli(root, executable, "hub", "start", "supervisor")
            assert cli(root, executable, "hub", "status")["supervisor"]["provider"] == supervisor_kind

        status = cli(root, executable, "hub", "status")
        assert status["supervisor"]["armed"] and status["supervisor"]["phase"] == "stopped", status
        launches = [json.loads(p.read_text()) for p in root.glob("launch-*.json")]
        assert len(launches) == 5, launches
        assert all(x["kind"] == (kind if x["task"] == 0 else supervisor_kind) for x in launches), launches
        assert len({x["incarnation"] for x in launches}) == 5
        old = next(x for x in launches if x["task"] == 1)
        cli(root, executable, "panes", "list", ok=False,
            extra_env={"MARU_HUB_TASK": str(old["task"]), "MARU_HUB_INCARNATION": str(old["incarnation"])})
        screen = (root / "screen").read_text()
        if screen == "models":
            cli(root, executable, "hub", "stop", "supervisor")
            click_control("models", role="supervisor")
            click_control("select_model", role="supervisor", model="haiku")
            assert cli(root, executable, "hub", "status")["supervisor"]["model"] == "haiku"
            click_control("models", role="supervisor")
        elif screen == "tasks":
            cli(root, executable, "hub", "stop", "supervisor")
            click_control("tasks", visible=True)
            click_control("task", task=4)
            click_control("retry_task", task=4)
            retry = cli(root, executable, "hub", "task", 5)
            assert retry["retry_of"] == 4 and retry["status"] == "queued", retry
            click_control("retry_task", task=4, enabled=False)
            assert len(cli(root, executable, "hub", "status")["tasks"]) == 5
            click_control("task", task=None)
            click_control("task", task=5)
            click_control("cancel_task", task=5)
            assert cli(root, executable, "hub", "task", 5)["status"] == "cancelled"
            click_control("archive_task", task=5)
            assert len(cli(root, executable, "hub", "status")["tasks"]) == 4
            assert cli(root, executable, "hub", "task", 5)["retry_of"] == 4
            assert cli(root, executable, "hub", "history")["tasks"][0]["id"] == 5
        if screen == "agents":
            current = controls()
            if any(item["intent"] == "advanced" and item["visible"] is False for item in current["controls"]):
                click_control("advanced", visible=False)
        # Agent controls and workspace rows share the sidebar; no navigation switch.
        assert cli(root, executable, "hub", "status")["view"] == "workspaces"
        publish_json(root / "result.json", dict(passed=True, window=window, launches=launches))
    except Exception as exc:
        publish_json(root / "result.json", dict(passed=False, error=repr(exc)))
    while True:
        time.sleep(1)


def run(args):
    root = Path(args.output).resolve()
    root.mkdir(parents=True, exist_ok=False)
    (root / 'binary-manifest.json').write_text(json.dumps({
        'app_sha256': hashlib.sha256(Path(args.app).read_bytes()).hexdigest(),
        'cli_sha256': hashlib.sha256(Path(args.cli).read_bytes()).hexdigest(),
        'driver_sha256': hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
    }, indent=2))
    (root / "launch-mode").write_text(args.launch)
    (root / "screen").write_text(args.screen)
    (root / "expected-supervisor").write_text(args.supervisor_provider or (args.provider if args.launch == "ui" else "claude"))
    for name in ["home", "bin"]:
        (root / name).mkdir()
    # Darwin's sockaddr_un cannot hold a long permanent evidence directory. Keep the socket
    # root short, with an evidence link, rather than misclassifying discovery as a hub failure.
    runtime = Path(tempfile.mkdtemp(prefix="maru-hub-", dir="/tmp"))
    (runtime / "cache").mkdir()
    (root / "cache").symlink_to(runtime / "cache", target_is_directory=True)
    (root / "runtime-path.txt").write_text(str(runtime) + "\n")
    driver = root / "driver.py"
    driver.write_bytes(Path(__file__).read_bytes())
    base = [sys.executable, str(driver)]
    for kind in ["codex", "claude"]:
        script = root / "bin" / kind
        script.write_text("#!/bin/sh\nexec " + shlex.join(base + ["--provider", str(root), args.cli, kind]) + ' "$@"\n')
        script.chmod(0o700)
    shell = root / "bin/bash"
    shell.write_text("#!/bin/sh\nif [ \"$#\" = 0 ]; then exec " + shlex.join(base + ["--pane", str(root), args.cli, args.provider]) + "; fi\nexport HOME=" + shlex.quote(str(root / "home")) + '\nexec /bin/bash "$@"\n')
    shell.chmod(0o700)
    (root / "home/.bash_profile").write_text("export PATH=" + shlex.quote(str(root / "bin") + ":/usr/bin:/bin:/usr/sbin:/sbin") + "\n")
    (root / "config").write_text(f"shell.command = {shell}\nshell.args =\nsession.keep-alive-after-quit = false\nui.language = {args.language}\n")
    env = {k: v for k, v in os.environ.items() if k not in HOME_OVERRIDING_ENV}
    env.update(HOME=str(root / "home"), CFFIXED_USER_HOME=str(root / "home"), XDG_CACHE_HOME=str(runtime / "cache"),
               XDG_CONFIG_HOME=str(root / "home/.config"), XDG_STATE_HOME=str(root / "state"), MARU_CONFIG=str(root / "config"),
               MARU_SESSION_HOST_ROOT=str(root / "host"), MARU_NO_WORKSPACE_RESTORE="1", CODEX_HOME=str(root / "codex"), CLAUDE_CONFIG_DIR=str(root / "claude"))
    env.update(MARU_SCREENSHOT=str(root / "agents.ppm"), MARU_SCREENSHOT_DELAY_MS="25000" if args.launch == "ui" else "15000")
    for key in ["MARU_PANE_ID", "MARU_HUB_TASK", "MARU_HUB_INCARNATION"]:
        env.pop(key, None)
    with (root / "app.log").open("w") as log:
        process = subprocess.Popen([args.app], env=env, stdout=log, stderr=subprocess.STDOUT)
        (root / "app.pid").write_text(str(process.pid) + "\n")
        try:
            def result():
                assert process.poll() is None, "isolated app exited"
                return json.loads((root / "result.json").read_text()) if (root / "result.json").exists() else None
            report = wait_for(result, 100)
            wait_for(lambda: ppm_is_complete(root / "agents.ppm"), 40)
            subprocess.run(["/usr/bin/sips", "-s", "format", "png", str(root / "agents.ppm"), "--out", str(root / "agents.png")], check=True, capture_output=True, timeout=10)
            assert report["passed"], report
            print(json.dumps(dict(passed=True, provider=args.provider, evidence=str(root))))
        finally:
            process.terminate()
            try:
                process.wait(timeout=8)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "--provider":
        provider(Path(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5:])
    elif len(sys.argv) > 1 and sys.argv[1] == "--pane":
        pane(Path(sys.argv[2]), sys.argv[3], sys.argv[4])
    else:
        parser = argparse.ArgumentParser()
        parser.add_argument("--app", required=True)
        parser.add_argument("--cli", required=True)
        parser.add_argument("--output", required=True)
        parser.add_argument("--provider", choices=["codex", "claude"], default="claude")
        parser.add_argument("--supervisor-provider", choices=["codex", "claude"])
        parser.add_argument("--launch", choices=["cli", "ui", "default"], default="cli")
        parser.add_argument("--screen", choices=["agents", "models", "tasks"], default="agents")
        parser.add_argument("--language", choices=["auto", "ko", "en"], default="auto")
        run(parser.parse_args())
