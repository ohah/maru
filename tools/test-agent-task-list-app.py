#!/usr/bin/env python3
"""Actual long Korean task list and workspace boundary capture, isolated providers."""
import argparse
import importlib.util
import json
import os
from pathlib import Path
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
    choice = next(c for c in d.ask('hub', 'controls', '--window', window)['controls'] if c['intent'] == 'tasks' and c.get('visible') is True)
    d.ask('app', 'click', window, choice['x'], choice['y'])
    base.publish_json(root / 'controls.json', d.ask('hub', 'controls', '--window', window))
    (root / 'capture-ready').touch()
    base.wait(lambda: base.helper(root).ppm_is_complete(root / 'agents.ppm'))
    subprocess.run(['/usr/bin/sips', '-s', 'format', 'png', str(root / 'agents.ppm'), '--out', str(root / 'tasks.png')], check=True, capture_output=True)
    # Scroll and navigation must preserve task identity while the reserved band changes.
    before = d.ask('hub', 'controls', '--window', window)
    d.ask('app', 'scroll', window, '--x', before['scroll']['x'], '--y', before['scroll']['y'], '--dx=0', '--dy=-80')
    scrolled = base.wait(lambda: (v if v['scroll']['offset'] > 0 else None) if (v := d.ask('hub', 'controls', '--window', window)) else None)
    base.publish_json(root / 'scrolled-controls.json', scrolled)
    for visible in [False, True, False, True]:
        choice = next(c for c in d.ask('hub', 'controls', '--window', window)['controls'] if c['intent'] == 'tasks' and c.get('visible') is visible)
        d.ask('app', 'click', window, choice['x'], choice['y'])
    resized = []
    for width, height in [(960, 300), (1000, 800), (960, 600)]:
        d.ask('window', 'resize', window, '--width', width, '--height', height)
        controls = d.ask('hub', 'controls', '--window', window)
        assert all(c['y'] - c['height'] / 2 >= 0 and c['y'] + c['height'] / 2 <= height for c in controls['controls']), controls
        resized.append(dict(width=width, height=height, controls=controls))
    base.publish_json(root / 'resize-controls.json', resized)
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
    base.publish_json(root / 'result.json', dict(passed=True, tasks=14, provider=args.provider, dangerous=not args.standard_mode, direct_mutation_denied=True, scope='actual task list capture and provider argv; pixel review separate'))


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
