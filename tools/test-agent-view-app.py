#!/usr/bin/env python3
"""Dedicated agent presentation through real AppKit, terminal runtime and CLI."""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import time


def load_base():
    path = Path(__file__).with_name('test-agent-hub-lifecycle-app.py')
    if not path.exists():
        path = Path(__file__).with_name('lifecycle.py')
    spec = importlib.util.spec_from_file_location('agent_view_base', path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


base = load_base()


def exercise(root, runtime, d, panes, args, app, launch):
    ordinary = panes[0]['surface']
    window = panes[0]['window']
    cases = []

    def check(name, predicate):
        assert predicate, name
        cases.append(dict(case=name, passed=True))

    def workspaces():
        return d.ask('workspaces', 'list')

    def active():
        return next(p for p in d.ask('panes', 'list') if p['active'])['surface']

    def controls():
        return d.ask('hub', 'controls', '--window', window)['controls']

    def click(intent, **filters):
        def target():
            return next((c for c in controls() if c['intent'] == intent and c['enabled'] and all(c[k] == v for k, v in filters.items())), None)
        item = base.wait(target, 8)
        d.ask('app', 'click', window, item['x'], item['y'])

    d.ask('hub', 'start', 'controller', '--window', window)
    base.wait((root / 'worker-ready-1').exists)
    state = d.ask('hub', 'status', '--window', window)
    controller = state['controller']['surface']
    worker = state['supervisor']['surface']
    base.wait(lambda: active() == controller)
    check('controller uses dedicated category', sum(w['category'] == 'agent' for w in workspaces()) == 2)
    check('ordinary workspace remains separate', sum(w['category'] == 'workspace' for w in workspaces()) == 1)
    check('worker does not steal conversation focus', active() == controller)
    baseline = {p.name: json.loads(p.read_text()) for p in root.glob('launch-*.json')}
    for index in range(3):
        d.ask('hub', 'hide', '--window', window)
        check(f'hide {index} returns previous ordinary workspace', active() == ordinary)
        d.ask('hub', 'show', 'controller', '--window', window)
        check(f'show {index} returns same conversation surface', active() == controller)
    d.ask('app', 'send-keys', window, 'D-w')
    check('Cmd W hides conversation without destroying it', active() == ordinary)
    check('Cmd W opens no termination confirmation', not any(p['overlay_open'] for p in d.ask('panes', 'list')))
    d.ask('hub', 'show', 'controller', '--window', window)
    check('main hides worker controls', not any(c['role'] == 'supervisor' for c in controls()))
    click('tasks', visible=True)
    check('execution history belongs under task status', any(c['intent'] == 'records' and c['visible'] is True for c in controls()))
    click('records', visible=True)
    check('execution history opens exact worker surface', any(c['intent'] == 'focus_surface' and c['surface'] == worker for c in controls()))
    click('focus_surface', surface=worker)
    check('history focuses execution without creating a workspace', active() == worker)
    click('hide')
    check('history hide returns ordinary workspace', active() == ordinary)
    check('display toggles keep provider incarnations', baseline == {p.name: json.loads(p.read_text()) for p in root.glob('launch-*.json')})
    for record in baseline.values():
        os.kill(record['pid'], 0)
    check('display toggles keep queue and running task', [t['status'] for t in d.ask('hub', 'status')['tasks']] == ['running', 'queued'])
    d.ask('hub', 'show', 'controller')
    if args.screenshot:
        (root / 'capture-ready').touch()
        base.wait(lambda: base.helper(root).ppm_is_complete(root / 'agents.ppm'))
        subprocess.run(['sips', '-s', 'format', 'png', str(root / 'agents.ppm'), '--out', str(root / 'agents.png')], check=True, capture_output=True)
    # Termination is intentionally independent from hiding the presentation.
    d.ask('hub', 'stop', 'supervisor')
    def stopped():
        s = d.ask('hub', 'status')
        return s if s['supervisor']['phase'] == 'stopped' else None
    base.wait(stopped, 20)
    worker_pid = next(record['pid'] for record in baseline.values() if record['task'] == 1)
    base.wait(lambda: subprocess.run(['ps', '-p', str(worker_pid), '-o', 'pid='], capture_output=True).returncode != 0, 20)
    check('automated stop observes native worker process exit', True)
    os.kill(next(record['pid'] for record in baseline.values() if record['task'] == 0), 0)
    check('automated stop opens no GUI confirmation', not any(p['overlay_open'] for p in d.ask('panes', 'list')))
    check('stopping worker preserves controller and ordinary workspace', active() == controller and ordinary in {p['surface'] for p in d.ask('panes', 'list')})
    d.ask('hub', 'hide')
    check('hidden workspace is active before normal Quit', active() == ordinary)
    d.ask('app', 'send-keys', window, 'D-q', 'Enter', ok=False)
    app.wait(timeout=15)
    app = launch('restored')
    def restored():
        try:
            return d.ask('hub', 'status')
        except (AssertionError, TimeoutError):
            return None
    restored_state = base.wait(restored, 30)
    check('restart preserves hub identity', restored_state['hub_id'] == state['hub_id'])
    check('restart preserves task identities', [t['id'] for t in restored_state['tasks']] == [t['id'] for t in state['tasks']])
    check('hidden view stays hidden after restart', next(w for w in workspaces() if w['active'])['category'] == 'workspace')
    d.ask('hub', 'show', 'controller')
    check('restored conversation reopens without duplicate views', sum(w['category'] == 'agent' for w in workspaces()) <= 2)
    check('restored providers are not relaunched', baseline == {p.name: json.loads(p.read_text()) for p in root.glob('launch-*.json')})
    d.ask('app', 'send-keys', window, 'D-t')
    check('new terminal shortcut creates ordinary content outside agent view', next(w for w in workspaces() if w['active'])['category'] == 'workspace')
    check('ordinary content creation keeps conversation membership', sum(w['category'] == 'agent' for w in workspaces()) <= 2)
    base.publish_json(root / 'result.json', dict(passed=True, evidence='actual AppKit and PTY, fixture providers; no model API', cases=cases))
    print(json.dumps(dict(passed=True, cases=len(cases))))


if __name__ == '__main__':
    if len(sys.argv) > 1 and sys.argv[1] == '--pane':
        base.pane(Path(sys.argv[2]), sys.argv[3])
    elif len(sys.argv) > 1 and sys.argv[1] == '--run-provider':
        base.provider(Path(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5:])
    else:
        parser = argparse.ArgumentParser(description=__doc__)
        for name in ['app', 'cli', 'output']:
            parser.add_argument('--' + name, required=True)
        parser.add_argument('--screenshot', action='store_true')
        args = parser.parse_args()
        args.scenario = 'agent-view'
        base.run(args, exercise=exercise, driver_file=__file__)
