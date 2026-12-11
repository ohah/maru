#!/usr/bin/env python3
"""Actual AppKit agent ownership and normal stop with deterministic provider processes, never paid AI.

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
    # Readers treat publication as readiness; never expose a partial JSON file.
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
    publish_json(root / f'launch-{incarnation}.json', dict(task=task, incarnation=incarnation, pid=os.getpid(), kind=kind))
    mcp = helper(root).MCP(executable, root, dict(os.environ))
    try:
        if task == 0:
            first = mcp.call('hub_submit', dict(key='move-one', title='Move one', prompt='Ownership probe only'))
            second = mcp.call('hub_submit', dict(key='move-two', title='Move two', prompt='Ownership probe only'))
            publish_json(root / 'submitted.json', [first['id'], second['id']])
            while True:
                time.sleep(.2)
        if (root / 'scenario').read_text() not in ('stop-idle', 'worker-exit-idle'):
            mcp.call('hub_status', {})
        (root / f'worker-ready-{task}').touch()
        wait(lambda: (root / 'release-worker').exists(), 180)
        state = mcp.call('hub_status', {})
        (root / f'worker-hub-{task}.json').write_text(json.dumps(state))
        mcp.call('hub_complete', dict(id=task, result='ownership probe complete', succeeded=True))
    except Exception as exc:
        (root / f'provider-error-{incarnation}.json').write_text(json.dumps(dict(error=repr(exc))))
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


def click_hub_control(driver, window, intent, role=None):
    """Use the visible product control, including its scroll and settings hierarchy."""
    def snapshot():
        return driver.ask('hub', 'controls', '--window', window)
    current = snapshot()
    if role == 'supervisor' and any(c['intent'] == 'advanced' and c['visible'] is True for c in current['controls']):
        click_hub_control(driver, window, 'advanced')
    for _ in range(64):
        current = snapshot()
        found = [c for c in current['controls'] if c['intent'] == intent and c['enabled'] and (role is None or c['role'] == role)]
        if found:
            c = found[0]
            driver.ask('app', 'click', window, c['x'], c['y'])
            return
        scroll = current['scroll']
        assert scroll['offset'] < scroll['max'], current
        driver.ask('app', 'scroll', window, '--x', scroll['x'], '--y', scroll['y'], '--dx=0', '--dy=-4')
        time.sleep(.1)
    raise AssertionError('hub control did not become visible')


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


def run(args, exercise=None, driver_file=None):
    root = Path(args.output).resolve()
    root.mkdir(parents=True, exist_ok=False, mode=0o700)
    (root / 'binary-manifest.json').write_text(json.dumps({
        'app_sha256': hashlib.sha256(Path(args.app).read_bytes()).hexdigest(),
        'cli_sha256': hashlib.sha256(Path(args.cli).read_bytes()).hexdigest(),
        'driver_sha256': hashlib.sha256(Path(driver_file or __file__).read_bytes()).hexdigest(),
        'lifecycle_sha256': hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
    }, indent=2))
    (root / 'scenario').write_text(args.scenario)
    runtime = Path(tempfile.mkdtemp(prefix='maru-hp-', dir='/tmp'))
    for name in ['home', 'bin', 'cache']:
        (runtime / name).mkdir(mode=0o700)
    (root / 'runtime').symlink_to(runtime, target_is_directory=True)
    driver_path = root / 'driver.py'
    driver_path.write_bytes(Path(driver_file or __file__).read_bytes())
    if driver_file:
        (root / 'lifecycle.py').write_bytes(Path(__file__).read_bytes())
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
    (root / 'config').write_text(f'shell.command = {shell}\nshell.args =\nsession.keep-alive-after-quit = true\n' + getattr(args, 'extra_config', ''))
    env = {k: v for k, v in os.environ.items() if k not in HOME_OVERRIDING_ENV}
    env.update(HOME=str(runtime / 'home'), CFFIXED_USER_HOME=str(runtime / 'home'),
               XDG_CACHE_HOME=str(runtime / 'cache'), XDG_CONFIG_HOME=str(runtime / 'home/.config'),
               MARU_CONFIG=str(root / 'config'), MARU_SESSION_HOST_ROOT=str(runtime / 'host'))
    for key in ['MARU_PANE_ID', 'MARU_HUB_TASK', 'MARU_HUB_INCARNATION', 'MARU_NO_WORKSPACE_RESTORE', 'MARU_SCREENSHOT']:
        env.pop(key, None)
    if getattr(args, 'screenshot', False):
        capture_script = root / 'capture-input.txt'
        capture_lines = f'waitfile {root}/capture-ready\ninspect-main-capture {root}/agents.ppm\n'
        if getattr(args, 'resize_stress', False):
            capture_lines += f'waitfile {root}/resize-capture-ready\ninspect-main-capture {root}/resize.ppm\n'
        capture_script.write_text(capture_lines)
        env['MARU_WEB_OSR_TEST_INPUT'] = str(capture_script)
        env['MARU_AGENT_HUB_APP_TEST'] = '1'
        env['MARU_WEB_OSR_TEST_REPORT'] = str(root / 'capture-report.txt')
    app = None
    logs = []
    d = Driver(root)

    def launch(phase):
        nonlocal app
        log = (root / f'app-{phase}.log').open('w')
        logs.append(log)
        child_env = dict(env)
        if phase != 'seed' and getattr(args, 'screenshot', False):
            # Restart must not overwrite the pre-restart capture and its provenance.
            if getattr(args, 'resize_stress', False):
                resumed_capture = root / f'capture-{phase}.txt'
                resumed_capture.write_text(f'waitfile {root}/resize-capture-ready\ninspect-main-capture {root}/resize.ppm\n')
                child_env['MARU_WEB_OSR_TEST_INPUT'] = str(resumed_capture)
            else:
                child_env.pop('MARU_WEB_OSR_TEST_INPUT', None)
        child = subprocess.Popen([args.app], env=child_env, stdout=log, stderr=subprocess.STDOUT)
        app = child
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
        if exercise is not None:
            exercise(root, runtime, d, panes, args, app=app, launch=launch)
            return
        original = panes[0]['window']
        d.ask('hub', 'start', 'controller', '--window', original)
        wait((root / 'submitted.json').exists)
        wait((root / 'worker-ready-1').exists)
        seeded = d.ask('hub', 'status', '--window', original)
        assert [t['status'] for t in seeded['tasks']] == ['running', 'queued'], seeded
        launches = {p.name: json.loads(p.read_text()) for p in root.glob('launch-*.json')}
        if args.scenario == 'worker-exit-idle':
            worker = next(v for v in launches.values() if v['task'] == 1)
            command = subprocess.check_output(['ps', '-p', str(worker['pid']), '-o', 'command='], text=True)
            assert str(driver_path) in command, command
            os.kill(worker['pid'], signal.SIGTERM)
            wait((root / 'worker-ready-2').exists, 20)
            first = d.ask('hub', 'task', 1)
            assert first['settled'] and first['status'] == 'failed' and first['stopped'] == 'agent_stopped', first
            (root / 'release-worker').touch()
            def completed_after_exit():
                task = d.ask('hub', 'task', 2)
                return task if task['status'] == 'succeeded' and task['settled'] else None
            second = wait(completed_after_exit, 20)
            assert len(list(root.glob('launch-*.json'))) == 3
            result = dict(passed=True, kind=args.scenario, first=first, second=second)
            (root / 'result.json').write_text(json.dumps(result, indent=2))
            print(json.dumps(result))
            return
        if args.scenario == 'stop-sibling':
            sibling = d.ask('session', 'spawn', seeded['supervisor']['surface'], '--kind=terminal')
        if args.scenario != 'move':
            state_file = next((runtime / 'home').rglob('agent-hubs/*/state.json'))
            saved = json.loads(state_file.read_text())
            (root / 'saved-before-stop.json').write_text(json.dumps(saved, indent=2))
            pids = [v['pid'] for v in launches.values()] + [r['leader'] for r in saved['runtimes'] if r['leader'] > 1]
            (root / 'processes-before-stop.txt').write_text(subprocess.run(['ps', '-p', ','.join(map(str, pids)), '-o', 'pid=,ppid=,pgid=,sess=,stat=,comm='], capture_output=True, text=True).stdout)
            (root / 'panes-before-stop.json').write_text(json.dumps(d.ask('panes', 'list')))
            click_hub_control(d, original, 'stop', role='supervisor')
            (root / 'panes-after-request.json').write_text(json.dumps(d.ask('panes', 'list')))
            time.sleep(.3)
            d.ask('app', 'send-keys', original, 'Escape', ok=False)
            cancelled = d.ask('hub', 'status', '--window', original)
            assert cancelled['supervisor']['phase'] == 'live', cancelled
            assert [t['status'] for t in cancelled['tasks']] == ['running', 'queued'], cancelled
            worker = next(v for v in launches.values() if v['task'] == 1)
            os.kill(worker['pid'], 0)
            click_hub_control(d, original, 'stop', role='supervisor')
            time.sleep(.3)
            d.ask('app', 'send-keys', original, 'Enter', ok=False)
            (root / 'panes-after-enter.json').write_text(json.dumps(d.ask('panes', 'list')))
            def stopped():
                state = d.ask('hub', 'status', '--window', original)
                worker = next(v for v in launches.values() if v['task'] == 1)
                alive = subprocess.run(['ps', '-p', str(worker['pid']), '-o', 'pid='], capture_output=True, text=True).returncode == 0
                (root / 'worker-alive-after-stop.json').write_text(json.dumps(dict(pid=worker['pid'], alive=alive, hub=state)))
                return state if state['supervisor']['phase'] == 'stopped' and not alive else None
            stopped_state = wait(stopped, 20)
            remaining = d.ask('panes', 'list')
            assert all(p['surface'] != seeded['supervisor']['surface'] for p in remaining), remaining
            if args.scenario == 'stop-sibling':
                assert any(p['surface'] == sibling['id'] for p in remaining), (sibling, remaining)
            first = d.ask('hub', 'task', 1)
            second = d.ask('hub', 'task', 2)
            assert first['settled'] and first['status'] == 'failed' and second['status'] == 'queued', (first, second)
            d.ask('hub', 'start', 'supervisor', '--window', original)
            wait((root / 'worker-ready-2').exists, 20)
            (root / 'release-worker').touch()
            def completed():
                task = d.ask('hub', 'task', 2)
                return task if task['status'] == 'succeeded' and task['settled'] else None
            second = wait(completed, 20)
            assert len(list(root.glob('launch-*.json'))) == 3
            result = dict(passed=True, kind=args.scenario, stopped=stopped_state, first=first, resumed_second=second)
            (root / 'result.json').write_text(json.dumps(result, indent=2))
            print(json.dumps(result))
            return
        busy = d.ask('window', 'new')['window']
        d.ask('hub', 'model', 'controller', '--model=haiku', '--window', busy)
        before_conflict = d.ask('panes', 'list')
        agent_index = next(p['workspace'] for p in before_conflict if p['surface'] == seeded['supervisor']['surface'])
        accepted = d.ask('workspace', 'move', original, '--index', agent_index, '--destination', busy)
        after_cohabitation = d.ask('panes', 'list')
        assert any(p['surface'] == seeded['supervisor']['surface'] and p['window'] == busy for p in after_cohabitation), after_cohabitation
        assert d.ask('hub', 'status', '--window', busy)['controller']['model'] == 'haiku'
        owned = d.ask('hub', 'list', '--window', busy)['hubs']
        assert len(owned) == 2 and any(h['id'] == seeded['hub_id'] for h in owned), owned
        independent = d.ask('hub', 'status', '--window', busy, '--hub', seeded['hub_id'])
        assert independent['hub_id'] == seeded['hub_id'] and len(independent['tasks']) == 2, independent
        (root / 'cohabitation-move.json').write_text(json.dumps(dict(move=accepted, hubs=owned, preserved=independent), indent=2))
        destination = d.ask('window', 'new')['window']
        before = d.ask('panes', 'list')
        indexes = sorted({p['workspace'] for p in before if p['window'] == original}, reverse=True)
        moves = []
        for index in indexes:
            moves.append(d.ask('workspace', 'move', original, '--index', index, '--destination', destination))
        after_move = d.ask('panes', 'list')
        assert all(any(q['surface'] == p['surface'] and q['window'] == destination for q in after_move) for p in before if p['window'] == original)
        windows = d.ask('windows', 'list')['windows']
        close_result = None
        if any(w['window'] == original for w in windows):
            close_result = d.ask('window', 'close', original)
            time.sleep(.3)
            if any(w['window'] == original for w in d.ask('windows', 'list')['windows']):
                d.ask('app', 'send-keys', original, 'Enter', ok=False)
            wait(lambda: all(w['window'] != original for w in d.ask('windows', 'list')['windows']), 15)
        inherited = d.ask('hub', 'status', '--window', destination)
        alive = {}
        for name, entry in launches.items():
            try:
                os.kill(entry['pid'], 0)
                alive[name] = True
            except ProcessLookupError:
                alive[name] = False
        (root / 'release-worker').touch()
        wait(lambda: all(t['status'] == 'succeeded' for t in d.ask('hub', 'status', '--window', destination)['tasks']), 30)
        errors = {p.name: json.loads(p.read_text()) for p in root.glob('provider-error-*')}
        final = d.ask('hub', 'status', '--window', destination)
        assert all(d.ask('hub', 'task', t['id'], '--window', destination)['settled'] for t in final['tasks']), final
        assert len(list(root.glob('launch-*.json'))) == 3
        result = dict(passed=True, original=original, destination=destination, seeded=seeded, inherited=inherited,
                      final=final, launches=launches, alive_after_original_close=alive,
                      moved_surfaces=after_move, moves=moves, close_result=close_result, errors=errors,
                      ownership_preserved=inherited['hub_id'] == seeded['hub_id'] and len(inherited['tasks']) == 2)
        (root / 'result.json').write_text(json.dumps(result, indent=2))
        assert result['ownership_preserved'] and all(alive.values()) and not errors, result
        print(json.dumps(dict(ownership_preserved=result['ownership_preserved'], old_hub=seeded['hub_id'], new_hub=inherited['hub_id'], tasks_after=len(inherited['tasks']), errors=errors)))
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
        parser.add_argument('--scenario', choices=['move', 'stop', 'stop-idle', 'stop-sibling', 'worker-exit-idle'], required=True)
        run(parser.parse_args())
