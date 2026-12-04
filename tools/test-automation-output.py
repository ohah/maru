#!/usr/bin/env python3
"""Adversarial CLI transport checks against a synthetic Unix peer, not GUI/auth evidence."""
import argparse
import base64
import copy
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import threading


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--cli", required=True)
    parser.add_argument("--output-dir", required=True)
    args = parser.parse_args()
    output = Path(args.output_dir)
    output.mkdir(parents=True, exist_ok=True)
    data = b"exact\x1b[31m\x00\xff\xfe\n"
    ack = dict(jsonrpc="2.0", id=1, result=dict(subscription_id=7, kind="output"))
    chunk = dict(jsonrpc="2.0", method="session.output", params=dict(subscription_id=7,
        seq=0, offset=10, next_offset=10+len(data), encoding="base64", data=base64.b64encode(data).decode()))
    end = dict(jsonrpc="2.0", method="session.output.complete", params=dict(subscription_id=7,
        status="ok", bytes=len(data), chunks=1, cursor=10+len(data)))
    cases = [("raw-bytes", [ack, chunk, end], True)]
    def changed(label, index, key, value):
        frames = copy.deepcopy([ack, chunk, end])
        frames[index]["result" if index == 0 else "params"][key] = value
        cases.append((label, frames, False))
    for label, index, key, value in [
        ("wrong-subscription", 1, "subscription_id", 8), ("wrong-seq", 1, "seq", 1),
        ("wrong-encoding", 1, "encoding", "utf8"), ("bad-base64", 1, "data", "!!!"),
        ("empty-chunk", 1, "data", ""), ("wrong-offset", 1, "offset", 11),
        ("wrong-next", 1, "next_offset", 11), ("wrong-terminal-id", 2, "subscription_id", 8),
        ("wrong-bytes", 2, "bytes", 1), ("wrong-count", 2, "chunks", 0),
        ("wrong-cursor", 2, "cursor", 1), ("unknown-status", 2, "status", "success"),
        ("revoked", 2, "status", "unauthorized"), ("lagged", 2, "status", "subscriber_lagged"),
        ("closed-source", 2, "status", "process_exited"), ("zero-subscription", 0, "subscription_id", 0),
        ("wrong-kind", 0, "kind", "capture"),
    ]: changed(label, index, key, value)
    cases += [("missing-terminal", [ack, chunk], False), ("missing-chunk", [ack, end], False),
        ("duplicate-chunk", [ack, chunk, chunk, end], False), ("duplicate-ack", [ack, ack, chunk, end], False),
        ("chunk-before-ack", [chunk, ack, end], False),
        ("wrong-rpc-id", [dict(ack, id=2), chunk, end], False)]
    results = []
    for label, frames, expected in cases:
        with tempfile.TemporaryDirectory(prefix="maru-cap-", dir="/tmp") as temp:
            control = Path(temp) / "maru/control"
            control.mkdir(parents=True)
            peer = socket.socket(socket.AF_UNIX)
            peer.bind(str(control / "test.sock"))
            peer.listen(1)
            peer.settimeout(5)
            observed = []
            failures = []
            def serve():
                try:
                    conn, _ = peer.accept()
                    with conn:
                        conn.settimeout(5)
                        stream = conn.makefile("rb")
                        observed.extend([json.loads(stream.readline()), json.loads(stream.readline())])
                        conn.sendall(b'{"jsonrpc":"2.0","method":"hello","params":{}}\n')
                        for frame in frames:
                            body = frame if isinstance(frame, bytes) else json.dumps(frame).encode()
                            conn.sendall(body[:3])
                            conn.sendall(body[3:] + b"\n")
                except (BrokenPipeError, ConnectionResetError):
                    pass  # Early strict rejection is expected for malformed streams.
                except Exception as exc:
                    failures.append(repr(exc))
            worker = threading.Thread(target=serve, daemon=True)
            worker.start()
            process = subprocess.run([args.cli, "session", "subscribe-output", "9"],
                env=dict(os.environ, XDG_CACHE_HOME=temp, MARU_PANE_ID="11"),
                capture_output=True, text=True, timeout=8)
            worker.join(timeout=6)
            peer.close()
            assert not worker.is_alive() and not failures, (label, failures)
            success = process.returncode == 0
            record = dict(case=label, expected=expected, success=success, code=process.returncode,
                stdout=process.stdout, stderr=process.stderr, observed=observed)
            results.append(record)
            (output / "results.json").write_text(json.dumps(results, ensure_ascii=False, indent=2))
            assert success == expected, record
            if expected:
                assert base64.b64decode(json.loads(process.stdout)["result"]["data"], validate=True) == data, record
            else:
                assert process.stdout == "" or "error" in json.loads(process.stdout), record
            assert observed[1]["method"] == "session.subscribeOutput", observed
    print(f"{len(results)} output transport cases passed (synthetic peer)")


if __name__ == "__main__":
    main()
