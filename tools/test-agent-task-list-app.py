#!/usr/bin/env python3
"""Actual task list (docs/task-list.md) with many long Korean titles, plus provider permission defaults.

Hub workers use the deterministic provider fixture. The list rows are real terminals whose
foreground process is named like Claude and sets its window title, so detection and titles
take the product path; no model API is called.
"""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import time

path = Path(__file__).with_name('test-agent-hub-lifecycle-app.py')
if not path.exists():
    path = Path(__file__).with_name('lifecycle.py')
spec = importlib.util.spec_from_file_location('task_base', path)
base = importlib.util.module_from_spec(spec)
spec.loader.exec_module(base)


def provider(root, cli, kind, argv):
    task_id = int(os.environ['MARU_HUB_TASK'])
    expected = json.loads((root / 'policy-expectation.json').read_text())
    flag = '--dangerously-skip-permissions' if kind == 'claude' else '--dangerously-bypass-approvals-and-sandbox'
    base.publish_json(root / f'policy-{task_id}.json', dict(provider=kind, task=task_id, dangerous=flag in argv, expected_dangerous=expected['dangerous']))
    mcp = base.helper(root).MCP(cli, root, dict(os.environ))
    try:
        assert kind == expected['provider'], (kind, expected['provider'])
        assert (flag in argv) == expected['dangerous'], (kind, task_id, 'wrong permission mode')
        other = '--dangerously-bypass-approvals-and-sandbox' if kind == 'claude' else '--dangerously-skip-permissions'
        assert other not in argv, (kind, 'other provider flag')
        task = int(os.environ['MARU_HUB_TASK'])
        if task == 0:
            try:
                mcp.call('session_send_text', dict(id=expected['observer'], text='printf MARU_CONTROLLER_BYPASS\r'))
            except Exception as exc:
                assert 'DelegationRequired' in repr(exc), repr(exc)
                base.publish_json(root / 'delegation-denied.json', dict(passed=True, error='DelegationRequired'))
            else:
                raise AssertionError('controller direct mutation was allowed')
            ids = []
            for i in range(14):
                ids.append(mcp.call('hub_submit', dict(key=f'row-{i}', title=f'로그인 캐시 무효화 WS Claude 위험모드 {i} 긴 작업 제목', prompt='Report the isolated fixture task only.'))['id'])
            base.publish_json(root / 'submitted.json', ids)
            while True:
                time.sleep(.2)
        else:
            mcp.call('hub_complete', dict(id=task, succeeded=True, result='완료'))
    except Exception as exc:
        base.publish_json(root / f'provider-error-{os.getpid()}.json', dict(error=repr(exc)))
        raise
    finally:
        mcp.close()


ROWS = 14


def spawn_rows(root, runtime, d, window, observer):
    source = root / 'claude-row.c'
    source.write_text('#include <stdio.h>\n#include <unistd.h>\n'
                      'int main(int argc, char **argv) {\n'
                      '  printf("\\033]0;\\342\\234\\263 %s\\007", argc > 1 ? argv[1] : ""); fflush(stdout);\n'
                      '  for (;;) pause();\n}\n')
    program = runtime / 'bin/claude-row'
    subprocess.run(['/usr/bin/cc', '-Wall', '-Wextra', '-Werror', str(source), '-o', str(program)], check=True, capture_output=True)
    rows = {}
    for i in range(ROWS):
        surface = d.ask('session', 'spawn', observer, '--kind=terminal')['id']
        title = f'로그인 캐시 무효화 WS Claude 위험모드 {i} 긴 작업 제목'
        d.ask('session', 'send-text', surface, '--text=exec ' + shlex.join([str(program), title]) + '\r')
        rows[surface] = title
    return rows


def read_all(d, window):
    """맨 위에서 끝까지 굴리며 보인 줄을 순서대로 모은다."""
    snapshot = base.scroll_tasks(d, window, base.task_controls(d, window), to='top')
    seen = {}
    for _ in range(200):
        for c in snapshot['controls']:
            if c['intent'] == 'open':
                seen.setdefault(c['surface'], c['label'])
        if snapshot['scroll']['offset'] >= snapshot['scroll']['max']:
            return seen, snapshot
        snapshot = base.scroll_tasks(d, window, snapshot)
    raise AssertionError('task list never reached its end')


def exercise_list(root, runtime, d, window, observer, controller):
    """줄·순서·굴리기·화면 전환·창 크기. 권한 설정이 닿지 않으므로 provider 마다 한 번만 본다."""
    rows = spawn_rows(root, runtime, d, window, observer)

    def listed():
        seen, end = read_all(d, window)
        titled = all(seen.get(surface, '').startswith(title + ', ') for surface, title in rows.items())
        return (seen, end) if titled and controller in seen else None
    seen, end = base.wait(listed, 30)
    order = list(seen)
    assert observer not in seen, 'an ordinary terminal is not a task'
    # 나머지 줄은 총괄이 시킨 실행뿐이다 — 에이전트 전용 화면의 터미널이라야 한다.
    managed = {(w['window'], w['index']) for w in d.ask('workspaces', 'list') if w['category'] == 'agent'}
    hub = {s['id'] for p in d.ask('panes', 'list') if (p['window'], p['workspace']) in managed for s in p['surfaces']}
    assert controller in hub and set(seen) - set(rows) <= hub, (order, hub)
    assert [s for s in order if s in rows] == list(rows), ('rows must keep tab order', order)
    assert end['scroll']['offset'] > 0, end
    base.publish_json(root / 'scrolled-controls.json', end)
    # 굴린 자리에서도 보이는 줄을 누르면 바로 그 터미널이 앞으로 온다.
    last = order[-1]
    row = next(c for c in end['controls'] if c['intent'] == 'open' and c['surface'] == last)
    d.ask('app', 'click', window, row['x'], row['y'])
    base.wait(lambda: base.active_surface(d) == last, 8)
    base.publish_json(root / 'controls.json', base.scroll_tasks(d, window, end, to='top'))
    (root / 'capture-ready').touch()
    base.wait(lambda: base.helper(root).ppm_is_complete(root / 'agents.ppm'))
    subprocess.run(['/usr/bin/sips', '-s', 'format', 'png', str(root / 'agents.ppm'), '--out', str(root / 'tasks.png')], check=True, capture_output=True)
    # 작업 ↔ 워크스페이스를 오가도 줄과 순서가 그대로다. 탭은 늘 둘이고 작업이 먼저다.
    for index, view in [(1, 'workspaces'), (0, 'tasks')] * 2:
        tabs = [c for c in base.task_controls(d, window)['controls'] if c['intent'] == 'mode']
        assert len(tabs) == 2, tabs
        d.ask('app', 'click', window, tabs[index]['x'], tabs[index]['y'])
        shown = base.wait(lambda: (v if v['view'] == view and any(c['intent'] == 'open' for c in v['controls']) == (view == 'tasks') else None)
                          if (v := base.task_controls(d, window)) else None, 8)
        assert d.ask('hub', 'status', '--window', window)['view'] == shown['view']

    def holds_order(snapshot):
        # 맨 위와 맨 끝에서 보이는 줄이 처음 읽은 순서의 앞과 끝 그대로인가.
        top = [c['surface'] for c in base.scroll_tasks(d, window, snapshot, to='top')['controls'] if c['intent'] == 'open']
        last = base.scroll_tasks(d, window, snapshot, to='end')
        bottom = [c['surface'] for c in last['controls'] if c['intent'] == 'open']
        return top and bottom and top == order[:len(top)] and bottom == order[-len(bottom):] and last['scroll']['offset'] == last['scroll']['max']
    assert holds_order(shown)
    resized = []
    for width, height in [(960, 300), (1000, 800), (960, 600)]:
        d.ask('window', 'resize', window, '--width', width, '--height', height)

        def inside():
            controls = base.task_controls(d, window)
            return controls if all(c['y'] - c['height'] / 2 >= 0 and c['y'] + c['height'] / 2 <= height for c in controls['controls']) else None
        controls = base.wait(inside, 8)
        assert holds_order(controls), (width, height, controls)
        resized.append(dict(width=width, height=height, controls=controls))
    base.publish_json(root / 'resize-controls.json', resized)
    return len(order)


def exercise(root, runtime, d, panes, args, app, launch):
    window = panes[0]['window']
    settings = {}
    for provider_name in ['claude', 'codex']:
        key = f'agent.{provider_name}-dangerous-mode'
        setting = d.ask('settings', 'get', '--key', key)
        expected_value = not (args.standard_mode and provider_name == args.provider)
        assert setting['type'] == 'boolean' and setting['value'] is expected_value and setting['description'], setting
        settings[key] = setting
    base.publish_json(root / 'settings-observed.json', settings)
    base.publish_json(root / 'policy-expectation.json', dict(dangerous=not args.standard_mode, provider=args.provider, observer=panes[0]['surface']))
    d.ask('hub', 'start', 'supervisor', '--window', window, '--provider', args.provider)
    d.ask('hub', 'start', 'controller', '--window', window, '--provider', args.provider)
    base.wait((root / 'submitted.json').exists)
    def finished():
        state = d.ask('hub', 'status', '--window', window)
        return state if len(state['tasks']) == 14 and all(t['status'] == 'succeeded' for t in state['tasks']) and state['active_workers'] == 0 else None
    base.publish_json(root / 'hub.json', base.wait(finished, 90))
    observer = panes[0]['surface']
    controller = d.ask('hub', 'status', '--window', window)['controller']['surface']
    rows = 0 if args.standard_mode else exercise_list(root, runtime, d, window, observer, controller)
    assert len(d.ask('hub', 'status', '--window', window)['tasks']) == 14
    assert (root / 'delegation-denied.json').exists()
    assert len(list(root.glob('policy-[0-9]*.json'))) == 15
    capture = d.ask('session', 'capture', panes[0]['surface'])
    assert 'MARU_CONTROLLER_BYPASS' not in capture['text']
    # Exercise the real write-back/reload path while the original controller stays live.
    key = f'agent.{args.provider}-dangerous-mode'
    updated = args.standard_mode
    d.ask('settings', 'set', '--key', key, '--value', 'true' if updated else 'false')
    base.wait(lambda: d.ask('settings', 'get', '--key', key)['value'] is updated)
    assert f"{key} = {'true' if updated else 'false'}" in (root / 'config').read_text()
    base.publish_json(root / 'settings-persisted.json', d.ask('settings', 'get', '--key', key))
    base.publish_json(root / 'result.json', dict(passed=True, tasks=14, rows=rows, provider=args.provider, dangerous=not args.standard_mode, direct_mutation_denied=True, scope='actual task list capture and provider argv; pixel review separate'))


if __name__ == '__main__':
    if len(sys.argv) > 1 and sys.argv[1] == '--pane':
        base.pane(Path(sys.argv[2]), sys.argv[3])
    elif len(sys.argv) > 1 and sys.argv[1] == '--run-provider':
        provider(Path(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5:])
    else:
        parser = argparse.ArgumentParser(description=__doc__)
        for name in ['app', 'cli', 'output']:
            parser.add_argument('--' + name, required=True)
        parser.add_argument('--provider', choices=['claude', 'codex'], default='claude')
        parser.add_argument('--standard-mode', action='store_true')
        args = parser.parse_args()
        args.extra_config = f'agent.{args.provider}-dangerous-mode = false\n' if args.standard_mode else ''
        args.scenario = 'task-list'
        args.screenshot = True
        base.run(args, exercise=exercise, driver_file=__file__)
