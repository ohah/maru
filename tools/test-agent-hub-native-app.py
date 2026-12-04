#!/usr/bin/env python3
"""Real AppKit/PTY/socket hub integration with deterministic external CLI fixtures.

No paid provider calls or global configuration writes. Only the spawned app and fixture
processes are stopped. Provider flags, native caller proof, CLI and MCP paths are real.
"""
import argparse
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


def wait_for(predicate, timeout=30):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(.1)
    raise TimeoutError("fixture condition timed out")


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
        child_env.update(config["mcpServers"]["maru_hub"].get("env", {}))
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
        cli(root, executable, "hub", "start", "controller", "--provider", kind)
        cli(root, executable, "hub", "start", "controller", "--provider", kind, ok=False)
        def controller_finished():
            errors = list(root.glob("provider-error-*"))
            assert not errors, [p.read_text() for p in errors]
            return (root / "controller-result.json").exists()
        wait_for(controller_finished, 60)
        assert not list(root.glob("provider-error-*")), "provider failed"
        status = cli(root, executable, "hub", "status")
        assert status["supervisor"]["armed"] and status["supervisor"]["phase"] == "stopped", status
        launches = [json.loads(p.read_text()) for p in root.glob("launch-*.json")]
        assert len(launches) == 5, launches
        assert len({x["incarnation"] for x in launches}) == 5
        old = next(x for x in launches if x["task"] == 1)
        cli(root, executable, "panes", "list", ok=False,
            extra_env={"MARU_HUB_TASK": str(old["task"]), "MARU_HUB_INCARNATION": str(old["incarnation"])})
        for y in [26, 34, 42, 50, 58]:
            cli(root, executable, "app", "click", window, 40, y)
            time.sleep(.15)
            if cli(root, executable, "hub", "status")["view"] == "agents":
                break
        assert cli(root, executable, "hub", "status")["view"] == "agents"
        (root / "result.json").write_text(json.dumps(dict(passed=True, window=window, launches=launches)))
    except Exception as exc:
        (root / "result.json").write_text(json.dumps(dict(passed=False, error=repr(exc))))
    while True:
        time.sleep(1)


def run(args):
    root = Path(args.output).resolve()
    root.mkdir(parents=True, exist_ok=False)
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
    (root / "config").write_text(f"shell.command = {shell}\nshell.args =\nsession.keep-alive-after-quit = false\n")
    env = dict(os.environ, HOME=str(root / "home"), CFFIXED_USER_HOME=str(root / "home"), XDG_CACHE_HOME=str(runtime / "cache"),
               XDG_CONFIG_HOME=str(root / "home/.config"), XDG_STATE_HOME=str(root / "state"), MARU_CONFIG=str(root / "config"),
               MARU_SESSION_HOST_ROOT=str(root / "host"), MARU_NO_WORKSPACE_RESTORE="1", CODEX_HOME=str(root / "codex"), CLAUDE_CONFIG_DIR=str(root / "claude"))
    env.update(MARU_SCREENSHOT=str(root / "agents.ppm"), MARU_SCREENSHOT_DELAY_MS="15000")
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
            wait_for(lambda: (root / "agents.ppm").exists(), 40)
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
        parser.add_argument("--provider", choices=["codex", "claude"], default="codex")
        run(parser.parse_args())
