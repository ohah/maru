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
    text = "exact 한글\x00\n"
    data = text.encode()
    ack = dict(jsonrpc="2.0", id=1, result=dict(capture_id=7, generation=0, atomic=True,
        bytes=len(data), rows=1, first_row=0, truncated=False))
    chunk = dict(jsonrpc="2.0", method="session.capture.chunk", params=dict(capture_id=7,
        generation=0, seq=0, encoding="base64", data=base64.b64encode(data).decode()))
    end = dict(jsonrpc="2.0", method="session.capture.complete", params=dict(capture_id=7, generation=0, chunks=1))
    cases = [("valid", [ack, chunk, end], True)]

    def changed(label, index, key, value):
        frames = copy.deepcopy([ack, chunk, end])
        obj = frames[index]["result" if index == 0 else "params"]
        obj[key] = value
        cases.append((label, frames, False))

    for label, index, key, value in [
        ("future-sequence", 1, "seq", 1), ("wrong-capture", 1, "capture_id", 8),
        ("wrong-generation", 1, "generation", 1), ("wrong-encoding", 1, "encoding", "utf8"),
        ("bad-base64", 1, "data", "!!!"), ("empty-chunk", 1, "data", ""),
        ("byte-overrun", 0, "bytes", 1), ("byte-underrun", 0, "bytes", len(data) + 1),
        ("oversized-ack", 0, "bytes", 8 * 1024 * 1024 + 1), ("negative-bytes", 0, "bytes", -1),
        ("zero-capture", 0, "capture_id", 0), ("string-id", 0, "capture_id", "7"),
        ("wrong-terminal-id", 2, "capture_id", 8), ("wrong-terminal-generation", 2, "generation", 1),
        ("wrong-chunk-count", 2, "chunks", 2), ("invalid-utf8", 1, "data", base64.b64encode(b"\xff" * len(data)).decode()),
    ]:
        changed(label, index, key, value)
    cases += [
        ("missing-terminal", [ack, chunk], False), ("missing-chunk", [ack, end], False),
        ("duplicate-chunk", [ack, chunk, chunk, end], False), ("duplicate-ack", [ack, ack, chunk, end], False),
        ("chunk-before-ack", [chunk, ack, end], False),
        ("revoked", [ack, dict(jsonrpc="2.0", method="session.capture.revoked", params=dict(capture_id=7))], False),
        ("invalidated", [ack, dict(jsonrpc="2.0", method="session.capture.invalidated", params=dict(capture_id=7))], False),
        ("malformed-json", [ack, b"{"], False),
        ("empty-inline", [dict(jsonrpc="2.0", id=1, result={})], False),
        ("wrong-rpc-id", [dict(ack, id=2), chunk, end], False),
        ("valid-inline", [dict(jsonrpc="2.0", id=1, result=dict(text=text, truncated=False, rows=1, first_row=0))], True),
    ]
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
            process = subprocess.run([args.cli, "session", "capture", "9", "--scrollback"],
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
                assert json.loads(process.stdout)["result"]["text"] == text, record
            else:
                assert process.stdout == "", record
            assert observed[1]["method"] == "session.capture", observed
    print(f"{len(results)} capture transport cases passed (synthetic peer)")


if __name__ == "__main__":
    main()
