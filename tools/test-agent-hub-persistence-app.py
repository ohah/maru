#!/usr/bin/env python3
"""Actual AppKit/host restart with deterministic provider processes, never paid AI.

An observer is a descendant of an owned real terminal. Its CLI requests use the
ordinary OS caller proof before and after restore; no external caller spoofing.
"""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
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


def wait(predicate, seconds=30):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        value = predicate()
        if value:
            return value
        time.sleep(.1)
    raise TimeoutError('fixture condition timed out')


def publish_json(path, value):
    # 읽는 쪽은 파일이 생기면 곧바로 읽는다 — 쓰다 만 JSON 을 보이지 않게 다 쓴 뒤 이름을 바꾼다(lifecycle 하네스와 같다).
    temporary = path.with_name(path.name + f'.tmp-{os.getpid()}')
    temporary.write_text(json.dumps(value))
    temporary.replace(path)


def helper(root):
    spec = importlib.util.spec_from_file_location('hub_fixture', root / 'helper.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def pane(root, executable):
    try:
        fd = os.open(root / 'observer.started', os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        os.close(fd)
    except FileExistsError:
        os.execv('/bin/bash', ['bash', '--noprofile', '--norc', '-i'])
    if os.fork() == 0:
        sequence = 1
        while True:
            path = root / f'command-{sequence}.json'
            if not path.exists():
                time.sleep(.05)
                continue
            try:
                args = json.loads(path.read_text())
                result = subprocess.run([executable, *map(str, args)], capture_output=True, text=True, timeout=15)
                record = dict(args=args, code=result.returncode, stdout=result.stdout, stderr=result.stderr)
                publish_json(root / f'reply-{sequence}.json', record)
            except Exception as exc:
                publish_json(root / f'reply-{sequence}.json', dict(code=-1, error=repr(exc)))
            sequence += 1
    os.execv('/bin/bash', ['bash', '--noprofile', '--norc', '-i'])


def provider(root, executable, kind, argv):
    task = int(os.environ['MARU_HUB_TASK'])
    incarnation = int(os.environ['MARU_HUB_INCARNATION'])
    publish_json(root / f'launch-{incarnation}.json', dict(task=task, incarnation=incarnation, pid=os.getpid(), kind=kind, argv=argv))
    mcp = helper(root).MCP(executable, root, dict(os.environ))
    try:
        if task == 0:
            first = mcp.call('hub_submit', dict(key='persist-one', title='Persist one', prompt='Write FIRST to the isolated fixture target'))
            second = mcp.call('hub_submit', dict(key='persist-two', title='Persist two', prompt='Write SECOND to the isolated fixture target'))
            publish_json(root / 'submitted.json', [first['id'], second['id']])
            while True:
                time.sleep(.2)
        lock = os.open(root / 'writer-lock', os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        try:
            if task == 1:
                (root / 'panes-before-restart.json').write_text(json.dumps(mcp.call('panes_list', {})))
                wait(lambda: (root / 'release-worker').exists(), 180)
            state = mcp.call('hub_status', {})
            panes = mcp.call('panes_list', {})
            (root / f'panes-after-{task}.json').write_text(json.dumps(panes))
            targets = [p for p in panes if p['workspace'] == 0 and p['window'] == state['window']]
            assert len(targets) == 2, targets
            target = targets[1]['surface']
            marker = 'FIRST' if task == 1 else 'SECOND'
            command = f'echo {marker} | tee -a ' + shlex.quote(str(root / 'proof.txt'))
            mcp.call('session_send_text', dict(id=target, text=command))
            mcp.call('session_send_keys', dict(id=target, keys=['Enter']))
            capture = mcp.call('session_capture', dict(id=target, scrollback=True, lines=40))
            (root / f'capture-{task}.json').write_text(json.dumps(capture))
            mcp.call('hub_complete', dict(id=task, result=f'{marker} after native restore', succeeded=True))
            time.sleep(.5)  # Report must not release the writer before actual exit.
        finally:
            os.close(lock)
            (root / 'writer-lock').unlink()
    except Exception as exc:
        publish_json(root / f'provider-error-{incarnation}.json', dict(error=repr(exc)))
        raise
    finally:
        mcp.close()


class Driver:
    def __init__(self, root):
        self.root = root
        self.sequence = 0

    def ask(self, *args, ok=True):
        self.sequence += 1
        n = self.sequence
        path = self.root / f'command-{n}.json'
        publish_json(path, args)
        reply = self.root / f'reply-{n}.json'
        wait(reply.exists, 20)
        record = json.loads(reply.read_text())
        if ok:
            assert record['code'] == 0, record
            value = json.loads(record['stdout'])
            assert 'error' not in value, value
            return value.get('result', value)
        return record


def cleanup_owned(app, runtime):
    # Daemons outlive the GUI. Only exact owners of locks in this fixture's host
    # directory and their descendants are included; no process-name killing.
    locks = list((runtime / 'host').rglob('*.lock'))
    owners = subprocess.run(['lsof', '-t', *map(str, locks)], capture_output=True, text=True) if locks else None
    owned = set(map(int, owners.stdout.split())) if owners else set()
    if app and app.poll() is None:
        owned.add(app.pid)
    ps = subprocess.run(['ps', '-axo', 'pid=,ppid=,lstart='], capture_output=True, text=True, check=True)
    rows = [line.split() for line in ps.stdout.splitlines() if line.split()]
    pairs = [(int(row[0]), int(row[1])) for row in rows]
    births = {int(row[0]): ' '.join(row[2:]) for row in rows}
    while True:
        expanded = owned | {pid for pid, parent in pairs if parent in owned}
        if expanded == owned:
            break
        owned = expanded
    for pid in sorted(owned, reverse=True):
        current = subprocess.run(['ps', '-p', str(pid), '-o', 'lstart='], capture_output=True, text=True)
        if ' '.join(current.stdout.split()) != births.get(pid):
            continue
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
    if app and app.poll() is None:
        app.wait(timeout=10)


def run(args):
    root = Path(args.output).resolve()
    root.mkdir(parents=True, exist_ok=False, mode=0o700)
    (root / 'binary-manifest.json').write_text(json.dumps({
        'app_sha256': hashlib.sha256(Path(args.app).read_bytes()).hexdigest(),
        'cli_sha256': hashlib.sha256(Path(args.cli).read_bytes()).hexdigest(),
        'driver_sha256': hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
    }, indent=2))
    runtime = Path(tempfile.mkdtemp(prefix='maru-hp-', dir='/tmp'))
    for name in ['home', 'bin', 'cache']:
        (runtime / name).mkdir(mode=0o700)
    (root / 'runtime').symlink_to(runtime, target_is_directory=True)
    driver_path = root / 'driver.py'
    driver_path.write_bytes(Path(__file__).read_bytes())
    (root / 'helper.py').write_bytes(Path(__file__).with_name('test-agent-hub-native-app.py').read_bytes())
    base = [sys.executable, str(driver_path)]
    for kind in ['claude', 'codex']:
        script = runtime / 'bin' / kind
        script.write_text('#!/bin/sh\nexec ' + shlex.join(base + ['--run-provider', str(root), args.cli, kind]) + ' "$@"\n')
        script.chmod(0o700)
    shell = runtime / 'bin/bash'
    shell.write_text('#!/bin/sh\nexport HOME=' + shlex.quote(str(runtime / 'home')) + '\nif [ "$#" = 0 ]; then exec ' + shlex.join(base + ['--pane', str(root), args.cli]) + '; fi\nexec /bin/bash "$@"\n')
    shell.chmod(0o700)
    (runtime / 'home/.bash_profile').write_text('export PATH=' + shlex.quote(str(runtime / 'bin') + ':/usr/bin:/bin:/usr/sbin:/sbin') + '\n')
    (root / 'config').write_text(f'shell.command = {shell}\nshell.args =\nsession.keep-alive-after-quit = true\n')
    env = {k: v for k, v in os.environ.items() if k not in HOME_OVERRIDING_ENV}
    env.update(HOME=str(runtime / 'home'), CFFIXED_USER_HOME=str(runtime / 'home'),
               XDG_CACHE_HOME=str(runtime / 'cache'), XDG_CONFIG_HOME=str(runtime / 'home/.config'),
               MARU_CONFIG=str(root / 'config'), MARU_SESSION_HOST_ROOT=str(runtime / 'host'))
    for key in ['MARU_PANE_ID', 'MARU_HUB_TASK', 'MARU_HUB_INCARNATION', 'MARU_NO_WORKSPACE_RESTORE', 'MARU_SCREENSHOT']:
        env.pop(key, None)
    app = None
    logs = []
    d = Driver(root)

    def launch(phase):
        log = (root / f'app-{phase}.log').open('w')
        logs.append(log)
        child = subprocess.Popen([args.app], env=env, stdout=log, stderr=subprocess.STDOUT)
        (root / f'app-{phase}.pid').write_text(str(child.pid))
        return child

    try:
        app = launch('seed')
        wait((root / 'observer.started').exists)
        def ready():
            try:
                return d.ask('panes', 'list')
            except (AssertionError, TimeoutError):
                return None
        panes = wait(ready)
        window = panes[0]['window']
        d.ask('pane', 'split', panes[0]['surface'], '--direction=horizontal')
        second_window = d.ask('window', 'new')['window']
        d.ask('hub', 'model', 'controller', '--model=haiku', '--window', second_window)
        second_state = d.ask('hub', 'status', '--window', second_window)
        (root / 'second-window-seeded.json').write_text(json.dumps(second_state))
        d.ask('hub', 'provider', 'controller', '--provider=codex')
        d.ask('hub', 'model', 'controller', '--model=fixture-codex-model')
        d.ask('hub', 'model', 'supervisor', '--model=sonnet')
        d.ask('hub', 'start', 'controller')
        wait((root / 'submitted.json').exists)
        wait((root / 'launch-2.json').exists)
        seeded = d.ask('hub', 'status')
        assert [t['status'] for t in seeded['tasks']] == ['running', 'queued'], seeded
        (root / 'seeded.json').write_text(json.dumps(seeded))
        initial_launches = {p.name: json.loads(p.read_text()) for p in root.glob('launch-*.json')}
        assert second_state['controller']['provider'] == 'claude' and second_state['controller']['model'] == 'haiku'
        assert second_state['hub_id'] != seeded['hub_id']
        d.ask('app', 'send-keys', window, 'D-q', 'Escape')
        assert app.poll() is None, 'cancelled Quit closed the app'
        assert len(d.ask('hub', 'status')['tasks']) == 2
        # AppKit's normal menu path performs the final checkpoint and keep-alive detach.
        (root / 'quit-requested').touch()
        d.ask('app', 'send-keys', window, 'D-q', 'Enter', ok=False)
        app.wait(timeout=75)
        checkpoint = runtime / 'home/Library/Application Support/maru/workspace.v1'
        assert checkpoint.exists() and 'agent-hub=' in checkpoint.read_text()
        app = launch('restore')

        def restored():
            try:
                status = d.ask('hub', 'status')
            except (AssertionError, TimeoutError):
                return None
            assert not status['storage_error'], status
            return status if not status['recovering'] else None

        resumed = wait(restored, 60)
        assert resumed['hub_id'] == seeded['hub_id'], (seeded, resumed)
        assert resumed['controller']['model'] == 'fixture-codex-model' and resumed['supervisor']['model'] == 'sonnet', resumed
        assert resumed['controller']['provider'] == 'codex' and resumed['supervisor']['provider'] == 'claude', resumed
        assert [t['status'] for t in resumed['tasks']] == ['running', 'queued'], resumed
        assert {p.name: json.loads(p.read_text()) for p in root.glob('launch-*.json')} == initial_launches
        other_windows = [w['window'] for w in d.ask('windows', 'list')['windows'] if w['window'] != resumed['window']]
        assert len(other_windows) == 1, other_windows
        second_resumed = d.ask('hub', 'status', '--window', other_windows[0])
        assert second_resumed['hub_id'] == second_state['hub_id'] and second_resumed['controller']['model'] == 'haiku', second_resumed
        assert not second_resumed['tasks']
        (root / 'second-window-resumed.json').write_text(json.dumps(second_resumed))
        (root / 'resumed.json').write_text(json.dumps(resumed))
        (root / 'release-worker').touch()

        def settled():
            errors = list(root.glob('provider-error-*'))
            assert not errors, [p.read_text() for p in errors]
            tasks = [d.ask('hub', 'task', i) for i in [1, 2]]
            return tasks if all(t['status'] == 'succeeded' and t['settled'] for t in tasks) else None

        tasks = wait(settled, 60)
        assert (root / 'proof.txt').read_text() == 'FIRST\nSECOND\n'
        assert len(list(root.glob('launch-*.json'))) == 3
        d.ask('hub', 'forget', 1)
        retired = d.ask('hub', 'task', 1)
        assert retired['result'] == tasks[0]['result']
        history = d.ask('hub', 'history')
        assert history['tasks'][0]['id'] == 1, history
        (root / 'result.json').write_text(json.dumps(dict(passed=True, resumed=resumed, tasks=tasks, history=history), indent=2))
        print(json.dumps(dict(passed=True, evidence=str(root))))
    finally:
        cleanup_owned(app, runtime)
        for log in logs:
            log.close()


if __name__ == '__main__':
    if len(sys.argv) > 1 and sys.argv[1] == '--pane':
        pane(Path(sys.argv[2]), sys.argv[3])
    elif len(sys.argv) > 1 and sys.argv[1] == '--run-provider':
        provider(Path(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5:])
    else:
        parser = argparse.ArgumentParser(description=__doc__)
        for name in ['app', 'cli', 'output']:
            parser.add_argument('--' + name, required=True)
        run(parser.parse_args())
