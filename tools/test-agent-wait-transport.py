#!/usr/bin/env python3
"""Bounded CLI agent waits against synthetic peers; not native caller/GUI proof."""
import argparse
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import threading
import time


def run(cli, output):
    output.mkdir(parents=True, exist_ok=True)
    results = []
    for case in ['answered', 'pending-then-answered', 'silent', 'pending-then-silent', 'trickle', 'notifications', 'pending']:
        with tempfile.TemporaryDirectory(prefix='maru-wait-', dir='/tmp') as temporary:
            control = Path(temporary) / 'maru/control'
            control.mkdir(parents=True)
            peer = socket.socket(socket.AF_UNIX)
            peer.bind(str(control / 'test.sock'))
            peer.listen(4)
            peer.settimeout(.1)
            stop = threading.Event()
            requests = []
            failures = []

            def serve():
                try:
                    while not stop.is_set():
                        try:
                            connection, _ = peer.accept()
                        except socket.timeout:
                            continue
                        with connection:
                            connection.settimeout(3)
                            stream = connection.makefile('rb')
                            auth = json.loads(stream.readline())
                            request = json.loads(stream.readline())
                            assert auth['method'] == 'auth.self' and request['method'] == 'agent.status'
                            requests.append(request)
                            if case == 'silent' or case == 'pending-then-silent' and len(requests) > 1:
                                stop.wait(3)
                                continue
                            if case == 'notifications':
                                while not stop.wait(.05):
                                    connection.sendall(b'{"jsonrpc":"2.0","method":"hello","params":{}}\n')
                                continue
                            pending = case in ['pending', 'pending-then-silent'] or case == 'pending-then-answered' and len(requests) == 1
                            body = json.dumps(dict(jsonrpc='2.0', id=1, result=dict(status='pending') if pending else dict(status='answered', body='ACK'))).encode() + b'\n'
                            if case == 'trickle':
                                for byte in body:
                                    connection.sendall(bytes([byte]))
                                    if stop.wait(.1):
                                        break
                            else:
                                connection.sendall(body)
                except (BrokenPipeError, ConnectionResetError):
                    pass
                except Exception as exc:
                    failures.append(repr(exc))

            worker = threading.Thread(target=serve, daemon=True)
            worker.start()
            env = dict(os.environ, XDG_CACHE_HOME=temporary, MARU_PANE_ID='1', MARU_HOOK_INSTANCE='fixture')
            for key in ['MARU_HUB_TASK', 'MARU_HUB_INCARNATION']:
                env.pop(key, None)
            started = time.monotonic()
            try:
                result = subprocess.run([cli, 'agent', 'wait', '7', '--timeout-seconds=1'], env=env, capture_output=True, text=True, timeout=3)
                seconds = time.monotonic() - started
            finally:
                stop.set()
                worker.join(4)
                peer.close()
            record = dict(case=case, code=result.returncode, seconds=seconds, stdout=result.stdout, stderr=result.stderr, requests=requests, failures=failures)
            results.append(record)
            (output / 'results.json').write_text(json.dumps(results, indent=2))
            assert not worker.is_alive() and not failures and requests, record
            assert result.returncode == 0, record
            expected = 'answered' if case in ['answered', 'pending-then-answered'] else 'timed_out'
            assert json.loads(result.stdout)['result']['status'] == expected, record
            # Leave scheduling margin while rejecting the old unbounded read.
            assert seconds < 2, record
            if expected == 'timed_out':
                assert seconds >= .9, record
    print(json.dumps(dict(passed=True, cases=len(results), evidence=str(output))))


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--cli', required=True)
    parser.add_argument('--output', required=True)
    options = parser.parse_args()
    run(str(Path(options.cli).resolve()), Path(options.output))
