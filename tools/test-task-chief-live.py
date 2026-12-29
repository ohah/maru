#!/usr/bin/env python3
"""유료 모델을 실제 호출하는 수동 선택 시험. 임시 앱에서 프로젝트, 예약과 작업을 잇는다."""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time

here = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('lifecycle', here / ('lifecycle.py' if (here / 'lifecycle.py').exists() else 'test-agent-hub-lifecycle-app.py'))
base = importlib.util.module_from_spec(spec)
spec.loader.exec_module(base)


def provider(root, kind, argv):
    config = json.loads((root / 'launch.json').read_text())
    binary = config[kind]
    env = dict(os.environ)
    if config['codex']:
        env['PATH'] = str(Path(config['codex']).parent) + ':' + env['PATH']
    env['CODEX_HOME'] = str(root / 'codex')
    if argv == ['--help']:
        os.execve(binary, [binary, '--help'], env)
    lead = any('maru_tasks' in arg for arg in argv)
    assert kind == config['lead' if lead else 'worker']
    role = 'lead' if lead else 'task'
    assert '--dangerously-skip-permissions' not in argv and '--dangerously-bypass-approvals-and-sandbox' not in argv
    assert not (root / (role + '.started')).exists()
    (root / (role + '.started')).touch(exist_ok=False)
    if lead:
        other = config['worker']
        prompt = (
            'Run a bounded Maru integration test using only maru_tasks MCP. Do not use shell, files or web. '
            f'1. tasks_project name=LiveTest goal=MARU_BLUE folders={root}/example (one absolute path). '
            '2. tasks_schedule project=LiveTest title=Check note="say ok" every_minutes=90. '
            '3. tasks_list to verify, then tasks_unschedule that exact id. '
            f'4. tasks_new exactly once, project=LiveTest agent={other} place=project_folder title=Probe '
            'prompt="Return only the exact project goal from your context, no tools." '
            '5. tasks_list again. Reply only LIVE_DONE on success. No other actions.'
        )
    else:
        assert Path.cwd().samefile(root / 'example')
        assert '--' in argv and 'MARU_BLUE' in ' '.join(argv[:argv.index('--')])
        prompt = argv[-1]
        assert 'MARU_BLUE' not in prompt
        argv = argv[:argv.index('--')]
    if kind == 'claude':
        env['HOME'] = config['home']
        env.pop('CLAUDE_CONFIG_DIR', None)
        env.pop('XDG_CONFIG_HOME', None)
        args = [binary, '--print', '--output-format', 'stream-json', '--verbose',
                '--strict-mcp-config', '--setting-sources', '', '--settings', '{"disableAllHooks":true}',
                '--no-session-persistence', '--tools', '', *argv, '--', prompt]
    else:
        global_flags = ['--no-daemon'] if '--no-daemon' in argv else []
        args = [binary, *global_flags, '--ask-for-approval', 'never', 'exec', '--sandbox', 'read-only',
                '--skip-git-repo-check', '--ephemeral', '--json', *[arg for arg in argv if arg != '--no-daemon'], '--', prompt]
    with (root / (role + '.jsonl')).open('w') as out, (root / (role + '.stderr')).open('w') as err:
        status = subprocess.run(args, env=env, stdin=subprocess.DEVNULL, stdout=out, stderr=err, timeout=180).returncode
    base.publish_json(root / (role + '.result'), dict(status=status, kind=kind))
    time.sleep(45)


def verify_calls(records):
    calls = {}
    for record in records:
        item = record.get('item', {})
        if record['type'] != 'item.completed' or item.get('server') != 'maru_tasks':
            continue
        assert item['status'] == 'completed'
        result = json.loads(item['result']['content'][0]['text'])['result']
        calls.setdefault(item['tool'], []).append(result)
    assert calls['tasks_project'][0]['goal'] == 'MARU_BLUE'
    schedule = calls['tasks_schedule'][0]['id']
    assert any(job['id'] == schedule for v in calls['tasks_list'] for job in v.get('schedules', []))
    assert calls['tasks_unschedule'] == [dict(id=schedule, status='removed')]
    assert len(calls['tasks_new']) == 1
    task = calls['tasks_new'][0]['id']
    assert any(t['id'] == task for v in calls['tasks_list'] for p in v['projects'] for t in p['tasks'])


def exercise(root, runtime, driver, panes, args, app, launch):
    (root / 'example').mkdir()
    (root / 'codex').mkdir(mode=0o700)
    auth = Path(os.environ.get('CODEX_HOME', Path.home() / '.codex')) / 'auth.json'
    link = root / 'codex/auth.json'
    base.publish_json(root / 'launch.json', dict(home=str(Path.home()), lead=args.lead, worker=args.worker, codex=shutil.which('codex'), claude=shutil.which('claude')))
    if 'codex' in [args.lead, args.worker]:
        assert auth.is_file()
        link.symlink_to(auth.resolve())
    try:
        win = panes[0]['window']
        for key in ['D-S-n', 'S-Tab', 'Enter']:
            driver.ask('app', 'send-keys', win, key)
            time.sleep(.25)
        for role in ['lead', 'task']:
            base.wait((root / (role + '.result')).exists, 190 if role == 'lead' else 70)
            result = json.loads((root / (role + '.result')).read_text())
            print(role, result, flush=True)
            assert result['status'] == 0
            records = [json.loads(line) for line in (root / (role + '.jsonl')).read_text().splitlines()]
            if result['kind'] == 'claude':
                replies = [r.get('result', '') for r in records if r.get('type') == 'result' and not r.get('is_error')]
            else:
                replies = [r['item']['text'] for r in records if r.get('type') == 'item.completed' and r['item']['type'] == 'agent_message']
            assert replies and ('LIVE_DONE' if role == 'lead' else 'MARU_BLUE') in replies[-1], role
            if role == 'lead' and result['kind'] == 'codex':
                # 모델이 성공이라고 말해도 실제 도구의 반환값이 없으면 통과시키지 않는다.
                verify_calls(records)
        projects = json.loads((root / 'projects.json').read_text())['items']
        assert len(projects) == 1 and projects[0]['name'] == 'LiveTest' and projects[0]['goal'] == 'MARU_BLUE'
        assert json.loads((root / 'schedules.json').read_text())['items'] == []
        print('PASS project + schedule + cancel + task + goal', flush=True)
    finally:
        link.unlink(missing_ok=True)


if sys.argv[1:2] == ['--pane']:
    base.pane(Path(sys.argv[2]), sys.argv[3])
elif sys.argv[1:2] == ['--run-provider']:
    provider(Path(sys.argv[2]), sys.argv[4], sys.argv[5:])
else:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--bundle', default='zig-out/Maru.app')
    parser.add_argument('--output', required=True)
    parser.add_argument('--lead', choices=['claude', 'codex'], required=True)
    parser.add_argument('--worker', choices=['claude', 'codex'], required=True)
    args = parser.parse_args()
    bin_dir = Path(args.bundle).resolve() / 'Contents/MacOS'
    args.app = str(bin_dir / 'maru-macos-app')
    args.cli = str(bin_dir / 'maru')
    args.scenario = 'task-chief'
    args.extra_config = ('agent.lead-model = ' + ('haiku' if args.lead == 'claude' else 'codex') +
                         '\nagent.task-claude-model = haiku\nnotifications.update-check = false\n')
    base.run(args, exercise=exercise, driver_file=__file__)
