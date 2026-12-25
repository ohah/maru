#!/usr/bin/env python3
"""「이전 대화」 창(docs/agent-session-list.md)을 진짜 앱으로 잰다 — 가짜 기록과 가짜 claude·codex, 격리 HOME.

연다 → 줄이 선다 → 글자로 거른다 → Enter 로 잇는다. 닫으면서 지운 작업 폴더의 대화는 폴더를 되살린 뒤 잇는다. 이은 탭은 그 대화의
제목으로 선다. 모델 API 는 부르지 않는다. 화면은 앱이 그린 것을 그대로 저장한다(<output>/*.png — `last` 는 맨 아래 대화를 고른 모습,
`narrow`·`small` 은 창 폭 480·320).
"""
import argparse
import importlib.util
import json
from pathlib import Path
import os
import re
import shlex
import subprocess
import sys
import time

path = Path(__file__).with_name('test-agent-hub-lifecycle-app.py')
if not path.exists():
    path = Path(__file__).with_name('lifecycle.py')
spec = importlib.util.spec_from_file_location('past_base', path)
base = importlib.util.module_from_spec(spec)
spec.loader.exec_module(base)
IDS = {name: f'{n:08d}-1111-4111-8111-111111111111' for n, name in enumerate(['login', 'docs', 'pay', 'gone', 'lost'], 1)}


def provider(root, kind, argv):
    """진짜 CLI 자리에 선다 — 무엇으로 어디서 불렸는지만 적는다. Claude 처럼 시작한 폴더에 그 대화가 없으면 거절한다."""
    session = argv[argv.index('--resume') + 1] if '--resume' in argv else argv[1] if argv[:1] == ['resume'] else ''
    cwd = os.getcwd()
    slug = ''.join(c if c.isascii() and c.isalnum() else '-' for c in cwd)
    known = kind == 'codex' or (Path(os.environ['HOME']) / '.claude/projects' / slug / f'{session}.jsonl').exists()
    base.publish_json(root / f'resumed-{session}-{os.getpid()}.json', dict(kind=kind, argv=argv, cwd=cwd, known=known))
    print(f'{kind} {session}: ' + ('resumed' if known else 'No conversation found'), flush=True)
    while known:
        time.sleep(1)


def git(repo, *args):
    env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
    subprocess.run(['/usr/bin/git', '-C', str(repo), '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', *args], check=True, capture_output=True, env=env)


def seed(runtime):
    home = (runtime / 'home').resolve()
    shop = home / 'work/shop'
    (shop / 'web').mkdir(parents=True)
    git(shop, 'init', '-qb', 'main')
    (shop / 'a.txt').write_text('a\n')
    git(shop, 'add', '-A')
    git(shop, 'commit', '-qm', 'one')
    git(shop, 'branch', 'task/docs')  # 작업 폴더는 지웠고 브랜치만 남은 모양
    other = home / 'work/other'
    other.mkdir()

    def stamp(minutes):
        return time.strftime('%Y-%m-%dT%H:%M:%S.000Z', time.gmtime(time.time() - minutes * 60))

    def claude(name, start, cwd, title, last, minutes, mode='default'):
        slug = ''.join(c if c.isascii() and c.isalnum() else '-' for c in str(start))
        folder = home / '.claude/projects' / slug
        folder.mkdir(parents=True, exist_ok=True)
        common = dict(sessionId=IDS[name], cwd=str(cwd), timestamp=stamp(minutes))
        rows = [dict(common, type='user', permissionMode=mode, message=dict(role='user', content='첫 부탁')),
                dict(common, type='assistant', message=dict(role='assistant', model='claude-opus-5-6', content=[dict(type='text', text='네.')])),
                dict(common, type='ai-title', aiTitle=title),
                dict(common, type='user', permissionMode=mode, message=dict(role='user', content=last))]
        (folder / f'{IDS[name]}.jsonl').write_text(''.join(json.dumps(r, ensure_ascii=False) + '\n' for r in rows))

    def codex(name, cwd, first, last, minutes):
        folder = home / '.codex/sessions/2026/12/20'
        folder.mkdir(parents=True, exist_ok=True)
        rows = [dict(type='session_meta', payload=dict(id=IDS[name], cwd=str(cwd), originator='codex_cli_rs', source='cli', thread_source='user')),
                dict(type='event_msg', payload=dict(type='user_message', message=first)),
                dict(type='event_msg', payload=dict(type='agent_message', message='했습니다.')),
                dict(type='event_msg', payload=dict(type='user_message', message=last))]
        (folder / f'rollout-2026-12-20T10-00-00-{IDS[name]}.jsonl').write_text(''.join(json.dumps(dict(r, timestamp=stamp(minutes)), ensure_ascii=False) + '\n' for r in rows))

    claude('login', other, other, '로그인 오류 고치기', '테스트까지 돌려 주세요', 2)
    claude('docs', home / 'work/shop.tasks/docs', home / 'work/shop.tasks/docs', '문서 정리하기', '목차도 만들어 주세요', 30, 'acceptEdits')
    claude('pay', shop, shop / 'web', '결제 버그 찾기', '영수증 화면도 봐 주세요', 180)
    codex('gone', '/nowhere/old', '오래된 저장소 옮기기', '이제 지워도 되나요', 60 * 24 * 5)
    claude('lost', '/nowhere/site', '/nowhere/site', '소개 화면 다듬기', '글자 크기도 키워 주세요', 60 * 24 * 9)
    return shop


def exercise(root, runtime, d, panes, args, app, launch):
    window, surface = panes[0]['window'], panes[0]['surface']
    shop = (runtime / 'home').resolve() / 'work/shop'

    def shot(name):
        (root / f'go-{name}').touch()
        picture = root / f'{name}.ppm'
        base.wait(lambda: base.helper(root).ppm_is_complete(picture), 20)
        subprocess.run(['/usr/bin/sips', '-s', 'format', 'png', str(picture), '--out', str(root / f'{name}.png')], check=True, capture_output=True)

    def focus():
        return next(p for p in d.ask('panes', 'list') if p['active'])['input_focus']

    def resumed(name):
        found = list(root.glob(f'resumed-{IDS[name]}-*.json'))
        return json.loads(found[0].read_text()) if found else None

    def titles():
        return re.findall(r'terminal "(.*?)" win', d.ask('sessions', 'list', ok=False)['stdout'])

    def open_and_pick(name, more=()):
        """앱 대본이 창을 열고 글자를 친다(`input.txt`). 그다음 화면을 찍고 Enter."""
        (root / f'open-{name}').touch()
        base.wait(lambda: focus() == 'past_sessions', 10)
        time.sleep(1.2)
        for each in (name, *more):
            shot(each)
        d.ask('app', 'send-keys', window, 'Enter', ok=False)

    d.ask('session', 'send-text', surface, f'--text=cd {shlex.quote(str(shop))}; clear\r')
    time.sleep(1.5)
    # 이 프로젝트의 대화가 먼저다. 맨 위는 폴더를 지운 작업 — 되살려 잇는다.
    open_and_pick('list', ['last', 'narrow', 'small'])
    docs = base.wait(lambda: resumed('docs'), 40)
    folder = shop.parent / 'shop.tasks/docs'
    assert docs['known'] and docs['cwd'] == str(folder), docs
    assert docs['argv'] == ['--resume', IDS['docs'], '--permission-mode', 'acceptEdits', '--model', 'claude-opus-5-6'], docs
    branch = subprocess.run(['/usr/bin/git', '-C', str(folder), 'branch', '--show-current'], capture_output=True, text=True, check=True).stdout.strip()
    assert branch == 'task/docs', branch
    base.wait(lambda: focus() == 'terminal', 10)
    time.sleep(1)
    # 이은 대화는 곧 작업이다 — 목록에 선다.
    assert any(c['intent'] == 'open' and c['label'].startswith('문서 정리하기') for c in base.task_controls(d, window)['controls'])
    assert '문서 정리하기' in titles(), titles()
    shot('resumed')
    # 글자로 거른다. 도중에 하위 폴더로 옮겼어도 시작한 폴더에서 잇는다.
    open_and_pick('filter')
    pay = base.wait(lambda: resumed('pay'), 20)
    assert pay['known'] and pay['cwd'] == str(shop), pay
    base.wait(lambda: focus() == 'terminal', 8)
    assert {'문서 정리하기', '결제 버그 찾기'} <= set(titles()), titles()
    # 빈 결과에서는 Enter 가 아무 일도 하지 않고, Esc 로 닫힌다.
    before = len(list(root.glob('resumed-*.json')))
    open_and_pick('nothing')
    time.sleep(1)
    assert focus() == 'past_sessions' and len(list(root.glob('resumed-*.json'))) == before
    d.ask('app', 'send-keys', window, 'Escape', ok=False)
    base.wait(lambda: focus() == 'terminal', 8)
    result = dict(passed=True, docs=docs, pay=pay, scope='real app, synthetic transcripts and provider stand-ins; no model API')
    base.publish_json(root / 'result.json', result)
    print(json.dumps(result, ensure_ascii=False, indent=1))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ['app', 'cli', 'output']:
        parser.add_argument('--' + name, required=True)
    args = parser.parse_args()
    args.scenario, args.extra_config, args.screenshot = 'past-sessions', 'ui.language = ko\n', False
    root = Path(args.output).resolve()
    popen = subprocess.Popen

    def start(argv, **kw):
        if argv == [args.app]:
            runtime = (root / 'runtime').resolve()
            seed(runtime)
            lines = []
            for name, text in [('list', ''), ('filter', '영수증'), ('nothing', 'zzz')]:
                lines += [f'waitfile {root}/open-{name}', 'action past_sessions', 'sleep 700']
                lines += [f'key 0 U+{ord(ch):04X}' for ch in text]
                lines += [f'waitfile {root}/go-{name}', f'inspect-main-capture {root}/{name}.ppm']
                if name == 'list':
                    down, up = 'key 125 U+F701', 'key 126 U+F700'
                    lines += [f'waitfile {root}/go-last', *[down] * 4, 'sleep 400', f'inspect-main-capture {root}/last.ppm', *[up] * 4]
                    for shot, width in [('narrow', 480), ('small', 320)]:
                        lines += [f'waitfile {root}/go-{shot}', f'windowsize {width} 600', 'sleep 900', f'inspect-main-capture {root}/{shot}.ppm']
                    lines += ['windowsize 960 600', f'waitfile {root}/go-resumed', f'inspect-main-capture {root}/resumed.ppm']
            (root / 'input.txt').write_text('\n'.join(lines) + '\n')
            kw['env'].update(MARU_WEB_OSR_TEST_INPUT=str(root / 'input.txt'), MARU_AGENT_HUB_APP_TEST='1',
                             MARU_WEB_OSR_TEST_REPORT=str(root / 'capture-report.txt'))
        return popen(argv, **kw)
    base.subprocess.Popen = start
    try:
        base.run(args, exercise=exercise, driver_file=__file__)
    finally:
        base.subprocess.Popen = popen


if __name__ == '__main__':
    if len(sys.argv) > 1 and sys.argv[1] == '--pane':
        base.pane(Path(sys.argv[2]), sys.argv[3])
    elif len(sys.argv) > 1 and sys.argv[1] == '--run-provider':
        provider(Path(sys.argv[2]), sys.argv[4], sys.argv[5:])
    else:
        main()
