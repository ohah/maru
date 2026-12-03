#!/usr/bin/env python3
"""Functional MCP liveness/cancellation checks using an owned hanging control peer.
All waits are bounded; no installed app, user profile, or user browser is touched.
"""
import argparse
import json
import hashlib
import os
from pathlib import Path
import select
import socket
import subprocess
import tempfile
import threading
import time
def call(name, args, ident=1):
    return {"jsonrpc": "2.0", "id": ident, "method": "tools/call", "params": {"name": name, "arguments": args}}


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


class Probe:
    def __init__(self, binary, output, label, respond_on_release=False):
        self.temp = tempfile.TemporaryDirectory(prefix="mcpl-", dir=os.environ.get("TMPDIR", "/tmp"))
        control = Path(self.temp.name) / "maru/control"
        control.mkdir(parents=True)
        self.listener = socket.socket(socket.AF_UNIX)
        self.listener.bind(str(control / "test.sock"))
        self.listener.listen(8)
        self.listener.settimeout(0.2)
        self.ready = threading.Event()
        self.release = threading.Event()
        self.respond_on_release = respond_on_release
        self.closed = threading.Event()
        self.stop = threading.Event()
        self.observed = []
        self.errors = []
        self.connection = None
        self.output, self.label = output, label
        self.thread = threading.Thread(target=self.serve, daemon=True)
        self.thread.start()
        self.process = subprocess.Popen([binary], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=dict(os.environ, XDG_CACHE_HOME=self.temp.name, MARU_PANE_ID="11"))
        self.buffer, self.replies = b"", []

    def serve(self):
        try:
            while not self.stop.is_set():
                try:
                    conn, _ = self.listener.accept()
                except socket.timeout:
                    continue
                self.connection = conn
                with conn:
                    conn.settimeout(15)
                    with conn.makefile("rb") as stream:
                        auth = json.loads(stream.readline())
                        request = json.loads(stream.readline())
                        require(auth["params"]["surface_id"] == 11, "pane selector changed")
                        self.observed.append(request)
                        if len(self.observed) == 1:
                            self.ready.set()
                            if self.respond_on_release:
                                require(self.release.wait(10), "fixture response was not released")
                                conn.sendall(b'{"jsonrpc":"2.0","id":1,"result":[]}\n')
                            else:
                                # No response. Cancellation must revoke the client's socket.
                                require(stream.read(1) == b"", "unexpected extra request data")
                                self.closed.set()
                        else:
                            conn.sendall(b'{"jsonrpc":"2.0","id":1,"result":[]}\n')
        except Exception as exc:
            if not self.stop.is_set():
                self.errors.append(repr(exc))

    def send(self, message):
        self.process.stdin.write((json.dumps(message) + "\n").encode())
        self.process.stdin.flush()

    def cancel(self, ident):
        self.send({"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": ident, "reason": "owned test"}})

    def reply(self, ident, timeout=5):
        until = time.monotonic() + timeout
        while True:
            for r in self.replies:
                if r.get("id") == ident:
                    return r
            remaining = until - time.monotonic()
            require(remaining > 0, "reply timed out: " + str(ident))
            ready, _, _ = select.select([self.process.stdout], [], [], remaining)
            require(ready, "MCP stopped responding while tool call was held")
            data = os.read(self.process.stdout.fileno(), 65536)
            require(data, "MCP exited before answering")
            self.buffer += data
            while b"\n" in self.buffer:
                line, self.buffer = self.buffer.split(b"\n", 1)
                self.replies.append(json.loads(line))

    def finish(self, canceled):
        try:
            self.process.stdin.close()
            self.process.stdin = None
            stdout, stderr = self.process.communicate(timeout=5)
            for line in (self.buffer + stdout).splitlines():
                self.replies.append(json.loads(line))
            require(self.process.returncode == 0 and not stderr, "process failed: " + repr(stderr))
            require(not any(r.get("id") in canceled for r in self.replies), "canceled request received a response")
            require(not self.errors, "control peer errors: " + repr(self.errors))
            (self.output / (self.label + ".json")).write_text(json.dumps({"observed": self.observed, "replies": self.replies, "canceled": canceled}, indent=2) + "\n")
        finally:
            self.stop.set()
            if self.connection is not None:
                try:
                    self.connection.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass
            self.thread.join(timeout=5)
            self.listener.close()
            if self.process.poll() is None:
                self.process.kill()
                self.process.wait(timeout=3)
            self.temp.cleanup()
        require(not self.thread.is_alive(), "owned peer thread leaked")


def held_case(binary, output, tool, args, ident, label, malformed=False):
    p = Probe(binary, output, label)
    try:
        p.send(call(tool, args, ident))
        require(p.ready.wait(10), "product runner did not reach native socket")
        if malformed:
            p.cancel("7")  # Must not cancel numeric 7.
            p.cancel(999)
            p.send({"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": None}})
            p.send({"jsonrpc": "2.0", "id": "bad-notification", "method": "notifications/cancelled", "params": {"requestId": ident}})
            require(p.reply("bad-notification")["error"]["code"] == -32601, "cancel request accepted as a notification")
        p.send({"jsonrpc": "2.0", "id": "live", "method": "ping"})
        require(p.reply("live")["result"] == {}, "ping did not succeed")
        require(not p.closed.is_set(), "non-matching cancellation interrupted work")
        p.send({"jsonrpc": "2.0", "id": "catalog", "method": "tools/list"})
        require(p.reply("catalog")["result"]["tools"], "tool discovery blocked")
        p.cancel(ident)
        require(p.closed.wait(5), "cancel did not wake the control socket")
        p.send(call("sessions_list", {}, "fresh"))
        require(not p.reply("fresh")["result"].get("isError", False), "next call inherited cancellation")
    finally:
        p.finish([ident])


def queue_case(binary, output):
    p = Probe(binary, output, "bounded-queue-and-cancel-before-start")
    try:
        p.send(call("session_get", {"id": 7}, 1))
        require(p.ready.wait(10), "active call did not start")
        for ident in range(2, 10):
            p.send(call("session_get", {"id": ident}, ident))
        p.send(call("session_get", {"id": 10}, 10))
        require(p.reply(10)["result"]["isError"], "overflow silently accepted")
        require("queue is full" in p.reply(10)["result"]["content"][0]["text"], "wrong overflow reason")
        for ident in range(2, 10):
            p.cancel(ident)
        p.cancel(1)
        require(p.closed.wait(5), "active socket did not close")
        p.send(call("sessions_list", {}, "fresh"))
        require(not p.reply("fresh")["result"].get("isError", False), "queue did not recover")
        require(len(p.observed) == 2, "canceled queued call reached the control peer")
    finally:
        p.finish(list(range(1, 10)))


def closed_output_case(binary, output):
    p = Probe(binary, output, "closed-output-revokes-owned-work")
    try:
        p.send(call("session_get", {"id": 7}, 1))
        require(p.ready.wait(10), "active call did not start")
        p.send(call("session_get", {"id": 8}, 2))
        p.process.stdout.close()
        p.process.stdout = None
        p.send({"jsonrpc": "2.0", "id": "closed", "method": "ping"})
        require(p.process.wait(timeout=8) == 0, "closed output caused a signal/crash")
        require(p.closed.wait(2), "closed output leaked the active socket")
        require(len(p.observed) == 1, "queued work ran after losing output")
        require(not p.process.stderr.read(), "closed output printed a stack trace")
        (output / "closed-output.json").write_text(json.dumps({"status": "passed", "control_requests": len(p.observed)}, indent=2) + "\n")
    finally:
        p.stop.set()
        if p.connection is not None:
            try:
                p.connection.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
        if p.process.poll() is None:
            p.process.kill()
            p.process.wait(timeout=3)
        if p.process.stdin is not None:
            p.process.stdin.close()
        p.thread.join(timeout=5)
        p.listener.close()
        p.temp.cleanup()
    require(not p.thread.is_alive(), "closed-output peer leaked")


def worker_output_failure_case(binary, output):
    p = Probe(binary, output, "worker-output-failure-wakes-idle-input", respond_on_release=True)
    try:
        p.send(call("sessions_list", {}, 1))
        require(p.ready.wait(10), "active call did not start")
        p.send(call("session_get", {"id": 8}, 2))
        p.send({"jsonrpc": "2.0", "id": "barrier", "method": "ping"})
        p.reply("barrier")  # Queue is populated before output is closed.
        p.process.stdout.close()
        p.process.stdout = None
        p.release.set()
        # stdin stays OPEN and no further request wakes the input reader.
        require(p.process.wait(timeout=8) == 0, "worker output failure did not terminate MCP")
        require(len(p.observed) == 1, "queued call ran after output failed")
        require(not p.process.stderr.read(), "worker output failure printed a stack trace")
        (output / "worker-output-failure.json").write_text(json.dumps({"status": "passed", "stdin_was_open": True, "control_requests": len(p.observed)}, indent=2) + "\n")
    finally:
        p.stop.set()
        p.release.set()
        if p.connection is not None:
            try:
                p.connection.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
        if p.process.poll() is None:
            p.process.kill()
            p.process.wait(timeout=3)
        if p.process.stdin is not None:
            p.process.stdin.close()
        p.thread.join(timeout=5)
        p.listener.close()
        p.temp.cleanup()
    require(not p.thread.is_alive(), "worker-output peer leaked")


def missing_stdin_case(binary, output):
    proc = subprocess.run(["/bin/sh", "-c", 'exec 0<&-; exec "$@"', "mcp-owned", binary], stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=5)
    require(proc.returncode == 0 and not proc.stdout and not proc.stderr, "missing stdin was replaced by an internal descriptor")
    (output / "missing-stdin.json").write_text(json.dumps({"status": "passed", "exit": proc.returncode}) + "\n")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--cli", required=True)
    parser.add_argument("--output-dir", required=True)
    args = parser.parse_args()
    out = Path(args.output_dir)
    out.mkdir(parents=True, exist_ok=True)
    held_case(args.cli, out, "session_get", {"id": 7}, 7, "metadata-ping-and-typed-cancel", malformed=True)
    held_case(args.cli, out, "browser_exec", {"surface": 7, "expression": "1"}, "exec", "execute-stream-cancel")
    held_case(args.cli, out, "browser_screenshot", {"surface": 7}, "shot", "screenshot-stream-cancel")
    held_case(args.cli, out, "browser_get_url", {"surface": 7}, "url", "browser-response-cancel")
    queue_case(args.cli, out)
    closed_output_case(args.cli, out)
    worker_output_failure_case(args.cli, out)
    missing_stdin_case(args.cli, out)
    (out / "summary.json").write_text(json.dumps({"cli_sha256": hashlib.sha256(Path(args.cli).read_bytes()).hexdigest(), "script_sha256": hashlib.sha256(Path(__file__).read_bytes()).hexdigest(), "process_cases": 8, "status": "passed", "latency_bound_seconds": 5, "latency_is_not_a_benchmark": True}, indent=2) + "\n")
    print("8 MCP lifecycle process cases passed")


if __name__ == "__main__":
    main()
