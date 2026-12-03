#!/usr/bin/env python3
"""Exercise the product MCP stdio runner against an isolated Unix control peer.
The peer observes real auth/request bytes; it does not claim to validate app auth policy.
"""
import argparse
import json
import hashlib
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import threading


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def call(name, args, ident=1):
    return {"jsonrpc": "2.0", "id": ident, "method": "tools/call", "params": {"name": name, "arguments": args}}


def run_case(binary, messages, responses, outdir, label):
    with tempfile.TemporaryDirectory(prefix="mcp-", dir=os.environ.get("TMPDIR", "/tmp")) as temp:
        control = Path(temp) / "maru/control"
        control.mkdir(parents=True)
        peer = socket.socket(socket.AF_UNIX)
        peer.bind(str(control / "test.sock"))
        peer.listen(8)
        peer.settimeout(8)
        observed, failures = [], []

        def serve():
            try:
                for response in responses:
                    conn, _ = peer.accept()
                    with conn:
                        conn.settimeout(5)
                        stream = conn.makefile("rb")
                        auth = json.loads(stream.readline())
                        request = json.loads(stream.readline())
                        observed.append({"auth": auth, "request": request})
                        if response is None:
                            continue
                        wire = response if isinstance(response, bytes) else json.dumps({"jsonrpc": "2.0", "id": 1, **response}).encode()
                        # Split frames and prepend a real notification, so read assembly is exercised.
                        conn.sendall(b'{"jsonrpc":"2.0","method":"hello","params":{}}\n')
                        conn.sendall(wire[:3])
                        conn.sendall(wire[3:] + b"\n")
            except Exception as exc:
                failures.append(repr(exc))

        worker = threading.Thread(target=serve, daemon=True)
        worker.start()
        env = dict(os.environ, XDG_CACHE_HOME=temp, MARU_PANE_ID="11")
        proc = subprocess.run([binary], input="".join(json.dumps(x) + "\n" for x in messages), text=True, capture_output=True, timeout=12, env=env)
        worker.join(timeout=9)
        peer.close()
        if worker.is_alive() or failures:
            raise RuntimeError((label, failures, "worker still alive", worker.is_alive()))
        if proc.returncode != 0 or proc.stderr:
            raise RuntimeError((label, proc.returncode, proc.stderr))
        replies = [json.loads(line) for line in proc.stdout.splitlines()]
        require(len(replies) == len(messages), (label, proc.stdout))
        for obs in observed:
            require(obs["auth"]["method"] == "auth.self", 'MCP metadata contract failed')
            require(obs["auth"]["params"]["surface_id"] == 11, 'MCP metadata contract failed')
            require(not obs["auth"]["params"].get("cap_nonce"), 'MCP metadata contract failed')
            require(not obs["request"].get("params", {}).get("inspect"), 'MCP metadata contract failed')
        (outdir / (label + ".json")).write_text(json.dumps({"messages": messages, "observed": observed, "replies": replies}, indent=2) + "\n")
        return replies, observed


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--cli", required=True)
    parser.add_argument("--output-dir", required=True)
    args = parser.parse_args()
    out = Path(args.output_dir)
    out.mkdir(parents=True, exist_ok=True)
    surface = {"id": {"surface_id": 7}, "kind": "terminal", "title": "fixture", "window": 3, "tab": 4, "pane": 5}
    replies, seen = run_case(args.cli, [call("sessions_list", {"window": 3}), call("session_get", {"id": 7}, "agent-2")], [{"result": [surface]}, {"result": surface}], out, "positive-and-fresh-auth")
    require([x["request"]["method"] for x in seen] == ["sessions.list", "session.get"], 'MCP metadata contract failed')
    require(seen[0]["request"]["params"] == {"window": 3}, 'MCP metadata contract failed')
    require(seen[1]["request"]["params"] == {"id": 7}, 'MCP metadata contract failed')
    require(replies[1]["id"] == "agent-2" and not replies[1]["result"].get("isError", False), 'MCP metadata contract failed')
    require("fixture" in replies[1]["result"]["content"][0]["text"], 'MCP metadata contract failed')
    denied = {"error": {"code": -32002, "message": "Unauthorized"}}
    replies, _ = run_case(args.cli, [call("session_get", {"id": 7}), call("session_get", {"id": 999}, 2)], [denied, denied], out, "uniform-denial")
    require(all(x["result"]["isError"] for x in replies), 'MCP metadata contract failed')
    require(replies[0]["result"]["content"] == replies[1]["result"]["content"], 'MCP metadata contract failed')
    replies, _ = run_case(args.cli, [call("session_get", {"id": 7}), {"jsonrpc": "2.0", "id": 2, "method": "ping"}], [b"invalid json"], out, "malformed-peer-and-recovery")
    by_id = {x["id"]: x for x in replies}
    require(by_id[1]["result"]["isError"] and by_id[2]["id"] == 2, 'MCP metadata contract failed')
    replies, _ = run_case(args.cli, [call("session_get", {"id": 7})], [None], out, "closed-peer")
    require(replies[0]["result"]["isError"], 'MCP metadata contract failed')
    replies, seen = run_case(args.cli, [call("session_get", {"id": 7, "inspect": True}), call("session_get", {"id": "--help"}, 2), {"jsonrpc": "2.0", "id": 3, "method": "ping"}], [], out, "reject-before-socket")
    require(not seen and replies[0]["result"]["isError"] and replies[1]["result"]["isError"], 'MCP metadata contract failed')
    with tempfile.TemporaryDirectory(prefix="mcp-none-", dir=os.environ.get("TMPDIR", "/tmp")) as temp:
        proc = subprocess.run([args.cli], input=json.dumps(call("sessions_list", {})) + "\n", capture_output=True, text=True, timeout=5, env=dict(os.environ, XDG_CACHE_HOME=temp))
        require(proc.returncode == 0 and not proc.stderr, 'MCP metadata contract failed')
        require(json.loads(proc.stdout)["result"]["isError"], 'MCP metadata contract failed')
        (out / "no-instance.json").write_text(proc.stdout)
    (out / "summary.json").write_text(json.dumps({"cli_sha256": hashlib.sha256(Path(args.cli).read_bytes()).hexdigest(), "script_sha256": hashlib.sha256(Path(__file__).read_bytes()).hexdigest(), "process_cases": 6, "status": "passed", "actual_app_auth": "not asserted by mock peer"}, indent=2) + "\n")
    print("6 MCP metadata process cases passed")


if __name__ == "__main__":
    main()
