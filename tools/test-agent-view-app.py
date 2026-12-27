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

    def capture(name, signal):
        if not args.screenshot:
            return
        (root / signal).touch()
        path = root / f'{name}.ppm'
        base.wait(lambda: base.helper(root).ppm_is_complete(path))
        subprocess.run(['sips', '-s', 'format', 'png', str(path), '--out', str(path.with_suffix('.png'))], check=True, capture_output=True)

    def workspaces():
        return d.ask('workspaces', 'list')

    def active():
        return next(p for p in d.ask('panes', 'list') if p['active'])['surface']

    def rows(intent='open'):
        return [c['surface'] for c in base.task_controls(d, window)['controls'] if c['intent'] == intent]

    def click(surface):
        base.open_task(d, window, surface)

    def view(name):
        # 왼쪽부터 작업, 워크스페이스 차례다.
        tabs = sorted((c for c in base.task_controls(d, window)['controls'] if c['intent'] == 'mode'), key=lambda c: c['x'])
        target = tabs[('tasks', 'workspaces').index(name)]
        d.ask('app', 'click', window, target['x'], target['y'])
        base.wait(lambda: base.task_controls(d, window)['view'] == name, 8)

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
    # 총괄과 실행은 다른 에이전트와 같은 작업 목록의 줄이다. 줄을 누르면 바로 그 터미널로 간다.
    base.wait(lambda: set(rows()) == {controller, worker}, 8)
    order = rows()
    check('task list shows conversation and execution once each, and no ordinary terminal', len(order) == 2 and ordinary not in order)
    check('only the viewed task offers close', base.wait(lambda: rows('close') == [controller], 8))
    before_rows = workspaces()
    click(worker)
    check('execution row opens its exact terminal', active() == worker)
    check('close follows the viewed task', base.wait(lambda: rows('close') == [worker], 8))
    click(controller)
    check('conversation row opens its exact terminal', active() == controller)
    click(worker)
    check('opening rows keeps their order', rows() == order)
    check('opening rows creates no workspace', [w['category'] for w in workspaces()] == [w['category'] for w in before_rows])
    d.ask('hub', 'hide', '--window', window)
    check('hiding from an execution returns ordinary workspace', active() == ordinary)
    check('hidden tasks stay in the list without a close button', rows() == order and rows('close') == [])
    click(controller)
    check('conversation row reopens a hidden conversation', active() == controller)
    d.ask('hub', 'hide', '--window', window)
    check('display toggles keep provider incarnations', baseline == {p.name: json.loads(p.read_text()) for p in root.glob('launch-*.json')})
    for record in baseline.values():
        os.kill(record['pid'], 0)
    check('display toggles keep queue and running task', [t['status'] for t in d.ask('hub', 'status')['tasks']] == ['running', 'queued'])
    d.ask('hub', 'show', 'controller')
    capture('agents', 'capture-ready')
    (root / 'split-request').touch()
    base.wait((root / 'worker-split.json').exists)
    child = json.loads((root / 'worker-split.json').read_text())['id']
    split = d.ask('panes', 'list')
    owner = next(p for p in split if p['surface'] == worker)
    target = next(p for p in split if p['surface'] == child)
    check('worker MCP split retains exact parent', target['workspace'] == owner['workspace'] and target['pane'] != owner['pane'])
    check('split is a selectable workspace', any(w['index'] == target['workspace'] and w['category'] == 'workspace' for w in workspaces()))
    check('conversation remains dedicated', sum(w['category'] == 'agent' for w in workspaces()) == 1)
    d.ask('workspace', 'rename', window, target['workspace'], 'Agent split')
    resized = d.ask('pane', 'resize', child, '.4')
    check('workspace divider adjusts on the exact child', resized['status'] == 'applied' and active() == child)
    sibling = d.ask('session', 'spawn', child, '--kind=terminal')['id']
    check('spawn selects the new terminal in the split', active() == sibling)
    view('workspaces')  # 작업 목록이 보일 때의 ⌘숫자는 작업을 연다(docs/task-list.md)
    d.ask('app', 'send-keys', window, 'D-1')
    check('Cmd 1 selects the original workspace', active() == ordinary)
    d.ask('app', 'send-keys', window, 'D-2')
    check('Cmd 2 selects the split with the same terminal', active() == sibling)
    d.ask('app', 'send-keys', window, 'D-3')
    check('Cmd 3 cannot reveal a hidden conversation', active() == sibling)
    view('tasks')
    check('task list includes only actual providers', base.wait(lambda: set(rows()) == {controller, worker}, 8))
    click(worker)
    check('task row selects the provider instead of its active sibling', active() == worker)
    d.ask('session', 'focus', sibling)
    check('hide never hides a mixed workspace', not d.ask('hub', 'hide')['hidden'] and active() == sibling)
    d.ask('hub', 'show', 'controller')
    d.ask('hub', 'hide')
    check('return selects the previously focused split terminal', active() == sibling)
    base.publish_json(root / 'split-layout.json', dict(workspaces=workspaces(), panes=d.ask('panes', 'list')))
    capture('split', 'split-ready')
    extra = d.ask('session', 'spawn', sibling, '--kind=terminal')['id']
    d.ask('session', 'focus', sibling)
    d.ask('session', 'focus', ordinary)
    d.ask('hub', 'show', 'controller')
    d.ask('session', 'close', extra)
    base.wait(lambda: all(s['id'] != extra for p in d.ask('panes', 'list') for s in p['surfaces']))
    check('background terminal close keeps conversation focus', active() == controller)
    d.ask('hub', 'hide')
    check('background terminal close preserves return workspace', active() == ordinary)
    check('background terminal close preserves selected sibling', sibling in {p['surface'] for p in d.ask('panes', 'list')})
    # Termination is intentionally independent from hiding the presentation.
    d.ask('hub', 'show', 'controller')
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
    surviving = {s['id'] for p in d.ask('panes', 'list') for s in p['surfaces']}
    check('worker stop leaves both user terminals usable', {child, sibling} <= surviving and worker not in surviving)
    check('task list drops only the exited provider', base.wait(lambda: rows() == [controller], 8))
    check('stopping worker preserves controller and ordinary workspace', active() == controller and ordinary in {p['surface'] for p in d.ask('panes', 'list')})
    d.ask('hub', 'hide')
    check('worker stop preserves return workspace before normal Quit', active() == ordinary)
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
    restored_split = next(w for w in workspaces() if w['name'] == 'Agent split')
    check('renamed split stays visible after restart', restored_split['category'] == 'workspace')
    check('both work terminals restore together', any(p['workspace'] == restored_split['index'] and len(p['surfaces']) == 2 for p in d.ask('panes', 'list')))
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
