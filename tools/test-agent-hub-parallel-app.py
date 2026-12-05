#!/usr/bin/env python3
"""Actual AppKit/PTY/CLI/MCP resource scheduling with deterministic providers.

No model API is called. Keep reported completion separate from native exit, and
exercise sibling Terms, disjoint panes, scope denials, and independent hub IDs.
"""
import argparse
import importlib.util
import json
import os
import shlex
from pathlib import Path
import subprocess
import sys
import time


def lifecycle():
    local = Path(__file__).with_name('test-agent-hub-lifecycle-app.py')
    path = local if local.exists() else Path(__file__).with_name('lifecycle.py')
    spec = importlib.util.spec_from_file_location('hub_lifecycle', path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


base = lifecycle()


def flatten(panes):
    result = []
    for pane in panes:
        if 'surfaces' in pane:
            for surface in pane['surfaces']:
                result.append(dict(pane, surface=surface['id']))
        else:
            result.append(pane)
    return result


def provider(root, executable, kind, argv):
    task = int(os.environ['MARU_HUB_TASK'])
    mcp = base.helper(root).MCP(executable, root, dict(os.environ))
    try:
        targets = json.loads((root / 'targets.json').read_text())
        status = mcp.call('hub_status', {})
        hub_id = status['hub_id']
        base.publish_json(root / f'provider-{task}.json', dict(task=task, hub=hub_id, pid=os.getpid(), kind=kind))
        if task == 0:
            print('Maru controller fixture — synthetic provider, real CLI/MCP.\n', flush=True)
            ids = []
            for index, surface in enumerate(targets):
                value = mcp.call('hub_submit', dict(key=f'parallel-{index}', title=f'Lane {index}', prompt='Use only the declared isolated pane.', targets=[surface]))
                ids.append(value['id'])
            print('Queued 3 pane tasks. Disjoint panes can run together.\nThe sibling task waits for native exit.\n', flush=True)
            assert ids == [1, 2, 3], ids
            duplicate = mcp.call('hub_submit', dict(key='parallel-0', title='Lane 0', prompt='Use only the declared isolated pane.', targets=[targets[0]]))
            assert duplicate['id'] == 1, duplicate
            base.publish_json(root / 'submitted.json', dict(ids=ids, hub=hub_id))
            while True:
                time.sleep(.1)
        target = targets[task - 1]
        outside = targets[2] if task != 3 else targets[0]
        mcp.call('session_send_text', dict(id=target, text=f"printf 'MARU_PARALLEL_{task}\\n'\r"))
        denied = mcp.call('session_send_text', dict(id=outside, text='OUTSIDE_TASK_FORBIDDEN'), ok=False)
        app_denied = mcp.call('app_action', dict(window=status['window'], action='new_tab'), ok=False)
        assert 'TargetOutsideTask' in json.dumps(denied), denied
        assert 'ExclusiveTaskRequired' in json.dumps(app_denied), app_denied
        cli_denied = subprocess.run([executable, 'session', 'send-text', str(outside), '--text=CLI_OUTSIDE_TASK_FORBIDDEN'], capture_output=True, text=True, timeout=15)
        assert cli_denied.returncode != 0, cli_denied.stdout
        base.publish_json(root / f'ready-{task}.json', dict(task=task, target=target, denied=denied, app_denied=app_denied, cli_denied=dict(code=cli_denied.returncode, stdout=cli_denied.stdout)))
        def ready_to_report():
            if (root / 'recheck-targets').exists() and not (root / f'rechecked-{task}.json').exists():
                current = mcp.call('hub_task', dict(id=task))
                assert not current['waiting_for_targets'] and current['targets'], current
                mcp.call('session_send_text', dict(id=current['targets'][0], text=f"printf 'MARU_RESTORED_{task}\\n'\r"))
                base.publish_json(root / f'rechecked-{task}.json', current)
            return (root / f'report-{task}').exists()
        base.wait(ready_to_report, 180)
        mcp.call('hub_complete', dict(id=task, result=f'Lane {task} verified', succeeded=True))
        (root / f'reported-{task}').touch()
        base.wait(lambda: (root / f'exit-{task}').exists(), 180)
    except Exception as exc:
        base.publish_json(root / f'provider-error-{task}.json', dict(error=repr(exc)))
        raise
    finally:
        mcp.close()


def exercise(root, runtime, driver, panes, args, app, launch):
    initial = flatten(panes)
    first = initial[0]['surface']
    window = initial[0]['window']
    sibling = driver.ask('session', 'spawn', first, '--kind=terminal')['id']
    other = driver.ask('pane', 'split', first, '--direction=horizontal')['id']
    (root / 'targets.json').write_text(json.dumps([first, sibling, other]))
    driver.ask('hub', 'configure', '--window', window, '--concurrency=2')
    driver.ask('hub', 'start', 'controller', '--window', window)
    base.wait((root / 'submitted.json').exists)
    base.wait(lambda: (root / 'ready-1.json').exists() and (root / 'ready-3.json').exists())
    assert not (root / 'ready-2.json').exists(), 'sibling writer started concurrently'
    seeded = driver.ask('hub', 'status', '--window', window)
    assert [t['status'] for t in seeded['tasks']] == ['running', 'queued', 'running'], seeded
    assert seeded['active_workers'] == 2, seeded
    original_hub = seeded['hub_id']
    created = driver.ask('hub', 'create', '--window', window)
    assert created['hub_id'] != original_hub and created['tasks'] == [] and created['window'] == window, created
    owned = driver.ask('hub', 'list', '--window', window)['hubs']
    assert len(owned) == 2, owned
    driver.ask('hub', 'select', '--window', window, '--hub', original_hub)
    if args.screenshot:
        (root / 'capture-ready').touch()
        base.wait(lambda: base.helper(root).ppm_is_complete(root / 'agents.ppm'), 30)
        subprocess.run(['/usr/bin/sips', '-s', 'format', 'png', str(root / 'agents.ppm'), '--out', str(root / 'agents.png')], check=True, capture_output=True)
    if args.restart:
        driver.ask('hub', 'model', 'controller', '--window', window, '--hub', created['hub_id'], '--model=haiku')
        driver.ask('app', 'send-keys', window, 'D-q', 'Escape')
        assert app.poll() is None
        driver.ask('app', 'send-keys', window, 'D-q', 'Enter', ok=False)
        app.wait(timeout=75)
        checkpoint = runtime / 'home/Library/Application Support/maru/workspace.v1'
        saved = checkpoint.read_text()
        assert 'agent-hubs=' in saved and original_hub in saved and created['hub_id'] in saved, saved
        (root / 'workspace-before-restart.v1').write_text(saved)
        launches = sorted(p.name for p in root.glob('provider-*.json'))
        app = launch('restore')
        def recovered():
            try:
                value = driver.ask('hub', 'status')
            except (AssertionError, TimeoutError):
                return None
            assert not value['storage_error'], value
            return value if not value['recovering'] else None
        resumed = base.wait(recovered, 60)
        assert resumed['hub_id'] == original_hub and resumed['active_workers'] == 2, resumed
        window = resumed['window']
        assert len(driver.ask('hub', 'list', '--window', window)['hubs']) == 2
        assert driver.ask('hub', 'status', '--hub', created['hub_id'], '--window', window)['controller']['model'] == 'haiku'
        assert sorted(p.name for p in root.glob('provider-*.json')) == launches
        (root / 'recheck-targets').touch()
        base.wait(lambda: all((root / f'rechecked-{task}.json').exists() for task in (1, 3)), 30)
        base.publish_json(root / 'resumed.json', resumed)
    driver.ask('hub', 'configure', '--window', window, '--concurrency=1')
    assert driver.ask('hub', 'status', '--window', window)['active_workers'] == 2
    (root / 'report-1').touch()
    base.wait((root / 'reported-1').exists)
    reported = driver.ask('hub', 'task', 1, '--window', window)
    assert reported['status'] == 'succeeded' and not reported['settled'], reported
    time.sleep(.3)
    assert not (root / 'ready-2.json').exists(), 'reported completion released a live writer'
    if args.primary_first:
        (root / 'exit-1').touch()
        base.wait(lambda: driver.ask('hub', 'task', 1, '--window', window)['settled'])
        intermediate = driver.ask('hub', 'status', '--window', window)
        base.publish_json(root / 'primary-first-status.json', intermediate)
        assert intermediate['supervisor']['phase'] == 'live' and intermediate['active_workers'] == 1, intermediate
        active = next(worker for worker in intermediate['workers'] if worker['task'] == 3)
        assert intermediate['supervisor']['surface'] == active['surface'], intermediate
        assert not (root / 'ready-2.json').exists()
    (root / 'report-3').touch()
    (root / 'exit-3').touch()
    def third_stopped():
        task = driver.ask('hub', 'task', 3, '--window', window)
        return task if task['settled'] else None
    third = base.wait(third_stopped)
    if not args.primary_first:
        assert not (root / 'ready-2.json').exists(), 'lowered worker limit was ignored'
    (root / 'exit-1').touch()
    base.wait((root / 'ready-2.json').exists)
    (root / 'report-2').touch()
    (root / 'exit-2').touch()
    def finished():
        tasks = [driver.ask('hub', 'task', task, '--window', window) for task in (1, 2, 3)]
        return tasks if all(t['settled'] and t['status'] == 'succeeded' for t in tasks) else None
    final = base.wait(finished)
    if args.resize_stress:
        target = final[2]['targets'][0]
        driver.ask('session', 'focus', target)
        observer = root / 'size-observer.py'
        observer.write_text("import json,os,signal,sys,time\nfrom pathlib import Path\nout=Path(sys.argv[1])\ndef report(*unused):\n s=os.get_terminal_size(0)\n record=dict(pid=os.getpid(),cols=s.columns,rows=s.lines)\n with out.open('a') as f:f.write(json.dumps(record)+'\\n')\n sys.stdout.write('\\x1b[?1049h\\x1b[2J'+f'\\x1b[{max(1,s.lines-1)};1H\\x1b[34mPTY_SIZE_{s.columns}x{s.lines}'+f'\\x1b[{s.lines};1HPTY_FOOTER\\x1b[0m')\n sys.stdout.flush()\nsignal.signal(signal.SIGWINCH,report)\nreport()\ntry:\n while True:signal.pause()\nfinally:\n sys.stdout.write('\\x1b[?1049l');sys.stdout.flush()\n")
        records = root / 'pty-sizes.jsonl'
        driver.ask('session', 'send-text', target, '--text=' + shlex.join([sys.executable, str(observer), str(records)]) + '\r')
        base.wait(records.exists)
        samples = []
        for cols, rows in [(80, 24), (100, 30), (60, 12), (120, 40)]:
            driver.ask('session', 'resize', target, '--cols', cols, '--rows', rows)
            def synchronized():
                captured = driver.ask('session', 'capture', target)
                observed = json.loads(records.read_text().splitlines()[-1])
                if (observed['cols'], observed['rows']) == (cols, rows) and captured['rows'] == rows and f'PTY_SIZE_{cols}x{rows}' in captured['text'] and 'PTY_FOOTER' in captured['text']:
                    return dict(requested=dict(cols=cols, rows=rows), kernel=observed, captured=captured)
                return None
            samples.append(base.wait(synchronized, 20))
        base.publish_json(root / 'resize-samples.json', samples)
        if args.screenshot:
            (root / 'resize-capture-ready').touch()
            base.wait(lambda: base.helper(root).ppm_is_complete(root / 'resize.ppm'), 30)
            subprocess.run(['/usr/bin/sips', '-s', 'format', 'png', str(root / 'resize.ppm'), '--out', str(root / 'resize.png')], check=True, capture_output=True)
        driver.ask('session', 'send-keys', target, 'C-c')
    errors = list(root.glob('provider-error-*'))
    assert not errors, [(p.name, p.read_text()) for p in errors]
    independent = driver.ask('hub', 'status', '--window', window, '--hub', created['hub_id'])
    assert independent['tasks'] == [] and independent['hub_id'] == created['hub_id'], independent
    result = dict(passed=True, evidence='actual AppKit and PTY, synthetic provider', seeded=seeded, reported=reported, third=third, final=final, hubs=owned, independent=independent)
    base.publish_json(root / 'result.json', result)
    print(json.dumps(dict(passed=True, tasks=len(final), hubs=len(owned))))


if __name__ == '__main__':
    if len(sys.argv) > 1 and sys.argv[1] == '--pane':
        base.pane(Path(sys.argv[2]), sys.argv[3])
    elif len(sys.argv) > 1 and sys.argv[1] == '--run-provider':
        provider(Path(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5:])
    else:
        parser = argparse.ArgumentParser(description=__doc__)
        for key in ['app', 'cli', 'output']:
            parser.add_argument('--' + key, required=True)
        parser.add_argument('--restart', action='store_true')
        parser.add_argument('--screenshot', action='store_true')
        parser.add_argument('--resize-stress', action='store_true')
        parser.add_argument('--primary-first', action='store_true')
        args = parser.parse_args()
        args.scenario = 'parallel'
        base.run(args, exercise=exercise, driver_file=__file__)
