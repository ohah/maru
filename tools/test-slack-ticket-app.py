#!/usr/bin/env python3
"""Slack ticket hand-over (docs/plans/slack-pane-integration.md) through the real app, CLI and terminal.

Only Claude is a stand-in: a foreground process named `claude` that draws the input box, runs the hooks the
app installed and reads its terminal. The bot side runs outside every pane, as a real bot does. No model API,
Slack or Notion is contacted.
"""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import select
import shlex
import subprocess
import sys
import time
import tty

path = Path(__file__).with_name('test-agent-hub-lifecycle-app.py')
if not path.exists():
    path = Path(__file__).with_name('lifecycle.py')
spec = importlib.util.spec_from_file_location('slack_base', path)
base = importlib.util.module_from_spec(spec)
spec.loader.exec_module(base)

PAGE = 'https://app.notion.com/p/'


def claude(root, cli):
    """The stand-in. It never submits anything by itself; every prompt it records came through its terminal."""
    settings = json.loads((Path(os.environ['HOME']) / '.claude/settings.json').read_text())
    session = 'slack-fixture-1'
    prompts = []
    draft = ''
    paste = working = False
    pending = b''
    sequence = 1
    started = drawn = 0

    def hook(event, **extra):
        payload = json.dumps(dict(session_id=session, cwd=os.getcwd(), hook_event_name=event, **extra))
        for group in settings['hooks'].get(event, []):
            for entry in group['hooks']:
                subprocess.run(['/bin/sh', '-c', entry['command']], input=payload, text=True, capture_output=True, timeout=10, check=True)

    def draw():
        # Real Claude shows a suggestion in the empty box. It is not something the user typed. While it works, a
        # moving progress line stays above the box; a still box alone reads as idle (docs/agent-hooks.md, C2).
        rule = '─' * 40
        progress = f'✻ Brewing… ({time.monotonic() - started:.1f}s)\r\n' if working else ''
        os.write(1, ('\x1b[2J\x1b[H' + progress + rule + '\r\n❯ ' + (draft or 'Try "fix lint errors"') + '\r\n' + rule + '\r\n').encode())

    tty.setraw(0)
    os.write(1, b'\x1b[?2004h')
    hook('SessionStart', source='startup')
    draw()
    (root / 'claude-ready').touch()
    while True:
        if select.select([0], [], [], .05)[0]:
            chunk = os.read(0, 65536)
            if not chunk:
                return
            pending += chunk
            while pending:
                if pending.startswith((b'\x1b[200~', b'\x1b[201~')):
                    paste = pending.startswith(b'\x1b[200~')
                    pending = pending[6:]
                    continue
                if pending[0] == 0x1b and len(pending) < 6:
                    break
                size = 1 if pending[0] < 0x80 else 2 if pending[0] < 0xe0 else 3 if pending[0] < 0xf0 else 4
                if len(pending) < size:
                    break
                char, pending = pending[:size].decode(), pending[size:]
                if char == '\x7f':
                    draft = draft[:-1]
                elif char == '\r' and not paste:
                    if draft:
                        prompts.append(draft)
                        base.publish_json(root / 'prompts.json', prompts)
                        hook('UserPromptSubmit', prompt=draft)
                        draft, working, started = '', True, time.monotonic()
                else:
                    draft += char
            draw()
        if working and time.monotonic() - drawn > .2:
            drawn = time.monotonic()
            draw()
        if working and (root / 'finish').exists():
            (root / 'finish').unlink()
            working = False
            hook('Stop', last_assistant_message='done', stop_hook_active=False)
            draw()
        request = root / f'claude-command-{sequence}.json'
        if request.exists():
            command = json.loads(request.read_text())
            if command[0] == 'clear':
                session = command[1]
                working = False
                hook('SessionStart', source='clear')
                draw()
                reply = dict(code=0)
            else:
                done = subprocess.run([cli, *command], capture_output=True, text=True, timeout=15)
                reply = dict(code=done.returncode, stdout=done.stdout, stderr=done.stderr)
            base.publish_json(root / f'claude-reply-{sequence}.json', reply)
            sequence += 1


class Claude:
    def __init__(self, root):
        self.root = root
        self.sequence = 0

    def ask(self, *command):
        self.sequence += 1
        base.publish_json(self.root / f'claude-command-{self.sequence}.json', command)
        reply = self.root / f'claude-reply-{self.sequence}.json'
        base.wait(reply.exists, 20)
        return json.loads(reply.read_text())

    def prompts(self):
        path = self.root / 'prompts.json'
        return json.loads(path.read_text()) if path.exists() else []

    def finish(self):
        (self.root / 'finish').touch()
        base.wait(lambda: not (self.root / 'finish').exists(), 10)


def prepare(runtime):
    # The app touches a provider's settings only where that provider is already in use.
    (runtime / 'home/.claude').mkdir()
    (runtime / 'home/.claude/settings.json').write_text('{}\n')


def exercise(root, runtime, d, panes, args, app, launch):
    observer = panes[0]['surface']
    home = runtime / 'home'
    cases = []

    def check(name, passed, detail=None):
        cases.append(dict(case=name, passed=bool(passed)))
        base.publish_json(root / 'cases.json', cases)
        assert passed, (name, detail)

    # The app itself installs the hooks the stand-in runs.
    base.wait(lambda: {'SessionStart', 'UserPromptSubmit', 'Stop'} <= set(json.loads((home / '.claude/settings.json').read_text()).get('hooks', {})))

    source = root / 'claude.c'
    source.write_text('#include <signal.h>\n#include <sys/wait.h>\n#include <unistd.h>\n'
                      'int main(int argc, char **argv) {\n'
                      '  if (argc < 2) return 2;\n'
                      '  pid_t child = fork();\n'
                      '  if (child == 0) { execv(argv[1], argv + 1); _exit(127); }\n'
                      '  int status;\n  return waitpid(child, &status, 0) == child ? 0 : 1;\n}\n')
    (runtime / 'native').mkdir()
    program = runtime / 'native/claude'
    subprocess.run(['/usr/bin/cc', '-Wall', '-Wextra', '-Werror', str(source), '-o', str(program)], check=True, capture_output=True)
    target = d.ask('session', 'spawn', observer, '--kind=terminal')['id']
    d.ask('session', 'send-text', target, '--text=exec ' + shlex.join([str(program), sys.executable, str(root / 'driver.py'), '--claude', str(root), args.cli]) + '\r')
    base.wait((root / 'claude-ready').exists)
    fake = Claude(root)

    env = {k: v for k, v in os.environ.items() if k not in base.HOME_OVERRIDING_ENV}
    env.update(HOME=str(home), CFFIXED_USER_HOME=str(home), XDG_CACHE_HOME=str(runtime / 'cache'))

    def bot(token, *command):
        """Runs beside the app, outside every pane. Returns the status, or the refusal."""
        done = subprocess.run([args.cli, 'slack', *command], env=env if token is None else dict(env, MARU_SLACK_PANE_TOKEN=token),
                              capture_output=True, text=True, timeout=15)
        with (root / 'bot.jsonl').open('a') as out:
            out.write(json.dumps(dict(command=command, code=done.returncode, stdout=done.stdout, stderr=done.stderr)) + '\n')
        if done.returncode == 0:
            value = json.loads(done.stdout)
            if 'error' not in value:
                return value.get('result', value)['status']
        return 'refused: ' + done.stdout + done.stderr

    def bind():
        reply = fake.ask('slack', 'bind')
        if reply['code'] != 0:
            return None
        value = json.loads(reply['stdout'])
        return None if 'error' in value else value.get('result', value)

    url = [PAGE + f'ticket-{n:032x}' for n in range(8)]
    canonical = [PAGE + f'{n:032x}' for n in range(8)]
    check('a terminal without Claude cannot be connected', d.ask('slack', 'bind', ok=False)['code'] != 0)
    check('a caller outside every pane cannot choose the pane', 'nauthorized' in bot(None, 'bind'))
    bound = base.wait(bind)
    token = bound['token']
    check('the connection names the pane Claude runs in', bound['id'] == target, bound)
    check('no token, no ticket', 'nauthorized' in bot(None, 'submit', 'r0', url[0]))
    check('a wrong token is refused', 'nauthorized' in bot('0' * 64, 'submit', 'r0', url[0]))
    check('only a Notion page address is accepted', bot(token, 'submit', 'r0', 'https://example.test/' + '0' * 32).startswith('refused'))

    check('a ticket is accepted', bot(token, 'submit', 'r1', url[1]) in ('pending', 'submitted'))
    first = base.wait(fake.prompts, 15)
    check('Claude received exactly one prompt naming the page', len(first) == 1 and canonical[1] in first[0], first)
    check('the receipt says it was handed over', bot(token, 'status', 'r1') == 'submitted')
    check('a repeated click is the same ticket', bot(token, 'submit', 'r1', url[1]) == 'submitted')
    check('the same request cannot name another page', bot(token, 'submit', 'r1', url[2]).startswith('refused'))

    bot(token, 'submit', 'r2', url[2])
    time.sleep(3)
    check('a ticket waits while Claude works', bot(token, 'status', 'r2') == 'pending' and len(fake.prompts()) == 1, fake.prompts())
    fake.finish()
    base.wait(lambda: len(fake.prompts()) == 2, 15)
    check('it goes in when Claude stops, and the repeated click added nothing', canonical[2] in fake.prompts()[1], fake.prompts())

    fake.finish()
    d.ask('session', 'send-text', target, '--text=draft')
    bot(token, 'submit', 'r3', url[3])
    time.sleep(4)
    check('a ticket never joins text the user is writing', bot(token, 'status', 'r3') == 'pending' and len(fake.prompts()) == 2, fake.prompts())
    d.ask('session', 'send-text', target, '--text=' + '\x7f' * 5)
    base.wait(lambda: len(fake.prompts()) == 3, 15)
    check('it goes in alone once the draft is gone', canonical[3] in fake.prompts()[2] and 'draft' not in fake.prompts()[2], fake.prompts())

    bot(token, 'submit', 'r4', url[4])
    fake.ask('clear', 'slack-fixture-2')
    base.wait(lambda: bot(token, 'status', 'r4') == 'cancelled', 15)
    check('another conversation in the pane cancels waiting tickets', len(fake.prompts()) == 3, fake.prompts())
    check('the old connection takes no more', bot(token, 'submit', 'r5', url[5]).startswith('refused'))
    renewed = base.wait(bind)['token']
    check('connecting again retires the old token', 'nauthorized' in bot(token, 'submit', 'r6', url[6]))
    check('the new token works', bot(renewed, 'submit', 'r6', url[6]) in ('pending', 'submitted'))
    base.wait(lambda: len(fake.prompts()) == 4, 15)
    fake.finish()
    check('Claude can disconnect itself', fake.ask('slack', 'revoke')['code'] == 0)
    check('nothing is accepted afterwards', 'nauthorized' in bot(renewed, 'submit', 'r7', url[7]))
    text = d.ask('session', 'capture', observer)['text']
    check('no other terminal received a ticket', 'app.notion.com' not in text and len(fake.prompts()) == 4, text)
    base.publish_json(root / 'result.json', dict(passed=True, cases=len(cases), prompts=fake.prompts(), scope='real app, CLI, hooks and terminal with a stand-in Claude; no Slack, Notion or model'))
    print(json.dumps(dict(passed=True, cases=len(cases))))


if __name__ == '__main__':
    if len(sys.argv) > 1 and sys.argv[1] == '--pane':
        base.pane(Path(sys.argv[2]), sys.argv[3])
    elif len(sys.argv) > 1 and sys.argv[1] == '--claude':
        claude(Path(sys.argv[2]), sys.argv[3])
    else:
        parser = argparse.ArgumentParser(description=__doc__)
        for name in ['app', 'cli', 'output']:
            parser.add_argument('--' + name, required=True)
        args = parser.parse_args()
        args.scenario = 'slack-ticket'
        args.prepare = prepare
        base.run(args, exercise=exercise, driver_file=__file__)
