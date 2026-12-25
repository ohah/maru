#!/usr/bin/env python3
"""Real AppKit/host/core/CLI output and retired-stream capture checks.

The observer is a descendant of a separate live terminal. Only isolated targets
are closed; neither model APIs nor the user's shell profile are involved.
"""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys


# 스스로 끝나는 터미널에 물으면 어느 순간이냐에 따라 거절 이름이 다르다 — 화면이 걷히는 중·권한이 회수된 뒤·연결이 닫힌 뒤·사라진 뒤.
# 두 이름만 알던 동안 CI 가 두 번 졌다(2026-12-22 `Unauthorized`, 12-25 `ConnectionClosed`). 옆 터미널이 멀쩡한지는 바로 다음에 따로 묻는다.
ENDED = ('CaptureUnavailable', 'Unauthorized', 'ConnectionClosed', 'TargetClosed')


def lifecycle():
    path = Path(__file__).with_name('test-agent-hub-lifecycle-app.py')
    if not path.exists():
        path = Path(__file__).with_name('lifecycle.py')
    spec = importlib.util.spec_from_file_location('pty_lifecycle', path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


base = lifecycle()


def pane(root, cli):
    if (root / 'observer.started').exists():
        if (root / 'retire-next').exists():
            (root / 'retire-next').unlink()
            os.execv(str(root / 'fast-probe'), [str(root / 'fast-probe')])
        # The C subprocess exits immediately; its live terminal owner preserves the viewport.
        # Immediate PTY session-leader exit is covered separately by PTS22/PTS23.
        subprocess.run([str(root / 'fast-probe')], check=True)
        os.execv('/bin/bash', ['bash', '--noprofile', '--norc', '-i'])
    base.pane(root, cli)


def exercise(root, runtime, d, panes, args, app, launch):
    source = root / 'fast-probe.c'
    source.write_bytes(Path(args.probe_source).read_bytes())
    command = ['/usr/bin/cc', '-Wall', '-Wextra', '-Werror', str(source), '-o', str(root / 'fast-probe')]
    subprocess.run(command, check=True, capture_output=True)
    base.publish_json(root / 'compile-command.json', command)
    observer = panes[0]['surface']
    results = []
    for index in range(args.samples):
        target = d.ask('session', 'spawn', observer, '--kind=terminal')['id']
        def captured():
            value = d.ask('session', 'capture', target, '--lines=100')
            text = value['text']
            if 'MARU_FAST_APP_STDOUT pid:' not in text or 'MARU_FAST_APP_STDERR' not in text:
                return None
            return value
        value = base.wait(captured)
        pid = int(re.search(r'MARU_FAST_APP_STDOUT pid:(\d+)', value['text']).group(1))
        base.wait(lambda: subprocess.run(['ps', '-p', str(pid), '-o', 'pid='], capture_output=True).returncode != 0)
        if args.screenshot and index == args.samples - 1:
            (root / 'capture-ready').touch()
            base.wait(lambda: base.helper(root).ppm_is_complete(root / 'agents.ppm'))
            subprocess.run(['/usr/bin/sips', '-s', 'format', 'png', str(root / 'agents.ppm'), '--out', str(root / 'fast-output.png')], check=True, capture_output=True)
        d.ask('session', 'close', target)
        base.wait(lambda: not any(s['id'] == target for p in d.ask('panes', 'list') for s in p['surfaces']))
        (root / 'retire-next').touch()
        retired = d.ask('session', 'spawn', observer, '--kind=terminal')['id']
        def retirement():
            reply = d.ask('session', 'capture', retired, '--scrollback', '--lines=100', ok=False)
            if reply['code'] == 0:
                return None
            # Natural terminal exit removes its surface; if queried before GUI reap the
            # host reports a valid capture rejection. Both preserve the sibling connection.
            assert any(code in reply['stdout'] for code in ENDED), reply
            return reply
        history = base.wait(retirement)
        d.ask('session', 'capture', observer, '--scrollback', '--lines=100')
        if 'CaptureUnavailable' in history['stdout']:
            closed = d.ask('session', 'close', retired, ok=False)
            assert closed['code'] == 0 or 'TargetClosed' in closed['stdout'], closed
        base.wait(lambda: [s['id'] for p in d.ask('panes', 'list') for s in p['surfaces']] == [observer])
        results.append(dict(target=target, pid=pid, native_exit=True, capture=value, history=history))
        base.publish_json(root / 'samples.json', results)
    base.publish_json(root / 'result.json', dict(passed=True, samples=len(results), evidence='actual immediately exiting C subprocess; separate leader-exit capture rejection and sibling continuity'))
    print(json.dumps(dict(passed=True, samples=len(results))))


if __name__ == '__main__':
    if len(sys.argv) > 1 and sys.argv[1] == '--pane':
        pane(Path(sys.argv[2]), sys.argv[3])
    else:
        parser = argparse.ArgumentParser(description=__doc__)
        for name in ['app', 'cli', 'output']:
            parser.add_argument('--' + name, required=True)
        parser.add_argument('--samples', type=int, default=20)
        parser.add_argument('--screenshot', action='store_true')
        parser.add_argument('--probe-source', default=str(Path(__file__).resolve().parents[1] / 'tests/fixtures/pty_fast_probe.c'))
        args = parser.parse_args()
        assert 1 <= args.samples <= 100
        args.scenario = 'fast-output'
        base.run(args, exercise=exercise, driver_file=__file__)
