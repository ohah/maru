#!/usr/bin/env python3
"""Opt-in paid Claude/Codex hub execution in an isolated AppKit app, never a CI fixture.

The wrapper changes the interactive controller to a bounded `exec` invocation;
both controller and supervisor still use the installed provider and real MCP.
Credentials are read through a temporary symlink, never logged or copied into evidence.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import time


def verify_trace(root, kind, target):
    """Require actual provider tool records as well as the independent product proof."""
    calls = {}
    for role in ['controller', 'supervisor']:
        events = [json.loads(line) for line in (root / f'{role}-model.jsonl').read_text().splitlines()]
        found = []
        if kind == 'codex':
            assert any(e.get('type') == 'turn.completed' and e.get('usage', {}).get('output_tokens', 0) > 0 for e in events)
            for event in events:
                item = event.get('item', {})
                if event.get('type') == 'item.completed' and item.get('type') == 'mcp_tool_call':
                    assert item['status'] == 'completed' and not item.get('error'), item
                    found.append((item['tool'], item['arguments']))
        else:
            assert any(e.get('type') == 'result' and not e.get('is_error') and e.get('num_turns', 0) > 1 for e in events)
            succeeded = set()
            for event in events:
                for item in event.get('message', {}).get('content', []):
                    if item.get('type') == 'tool_result' and not item.get('is_error'):
                        succeeded.add(item['tool_use_id'])
            for event in events:
                for item in event.get('message', {}).get('content', []):
                    if item.get('type') == 'tool_use':
                        assert item['id'] in succeeded, item
                        found.append((item['name'].split('__')[-1], item['input']))
        calls[role] = [name for name, _ in found]
        if role == 'controller':
            assert 'hub_submit' in calls[role]
            assert not any(name.startswith(('session_send', 'pane_', 'workspace_', 'app_click')) for name in calls[role])
        else:
            assert {'session_send_text', 'session_send_keys', 'session_capture', 'hub_complete'} <= set(calls[role])
            for name, arguments in found:
                if name.startswith('session_'):
                    assert int(arguments['id']) == target, (name, arguments)
    return calls


def command(root, cli, *args):
    result = subprocess.run([cli, *map(str, args)], capture_output=True, text=True, timeout=15)
    with (root / 'requests.jsonl').open('a') as out:
        out.write(json.dumps(dict(args=args, code=result.returncode, stdout=result.stdout, stderr=result.stderr)) + '\n')
    assert result.returncode == 0, (args, result.stderr, result.stdout)
    value = json.loads(result.stdout)
    assert 'error' not in value, value
    return value.get('result', value)


def pane(root, cli):
    try:
        target = command(root, cli, 'panes', 'list')[0]['surface']
        (root / 'target').write_text(str(target))
        command(root, cli, 'hub', 'start', 'supervisor', '--provider', (root / 'provider').read_text())
        command(root, cli, 'hub', 'start', 'controller', '--provider', (root / 'provider').read_text())
        # The observer remains a descendant of this exact foreground terminal.
        if os.fork() == 0:
            try:
                deadline = time.monotonic() + 240
                seen = []
                while time.monotonic() < deadline:
                    status = command(root, cli, 'hub', 'status')
                    seen.extend(t for t in status['tasks'] if t not in seen)
                    task = next((t for t in status['tasks'] if t['title'] == 'Real AI pane proof'), None)
                    if task:
                        detail = command(root, cli, 'hub', 'task', task['id'])
                        (root / 'task-latest.json').write_text(json.dumps(detail))
                        if detail['status'] in ['failed', 'cancelled']:
                            raise AssertionError(detail)
                        if detail['status'] == 'succeeded' and detail['settled']:
                            assert (root / 'proof.txt').read_text() == 'MARU_REAL_AI_PANE_OK\n'
                            capture = command(root, cli, 'session', 'capture', target, '--scrollback', '--lines', '100')
                            (root / 'target-capture.json').write_text(json.dumps(capture))
                            (root / 'result.json').write_text(json.dumps(dict(passed=True, task=detail, target=target, seen=seen)))
                            os._exit(0)
                    time.sleep(.5)
                raise TimeoutError('real AI hub execution exceeded 240 seconds')
            except Exception as exc:
                (root / 'result.json').write_text(json.dumps(dict(passed=False, error=repr(exc))))
                os._exit(1)
        os.execv('/bin/bash', ['bash', '--noprofile', '--norc', '-i'])
    except Exception as exc:
        (root / 'result.json').write_text(json.dumps(dict(passed=False, error=repr(exc))))


def provider(root, executable, arguments):
    controller = os.environ['MARU_HUB_TASK'] == '0'
    args = list(arguments)
    if args and args[0] == 'exec':
        args.pop(0)
    if controller:
        target = (root / 'target').read_text()
        shell_command = "echo MARU_REAL_AI_PANE_OK | tee " + shlex.quote(str(root / 'proof.txt'))
        request = ('\nUser request for this isolated test: delegate exactly one task titled "Real AI pane proof". '
                   f'Target ONLY surface {target}. The supervisor must use MCP session_send_text to send '
                   f'this exact shell command between delimiters: <command>{shell_command}</command> '
                   'followed by MCP session_send_keys with Enter. Verify by reading the pane with session_capture, '
                   'then report with hub_complete. You must use hub_submit; do not execute shell tools yourself. '
                   'After submitting, output the task ID and exit. Do not forget the task: the test observer needs it.')
        args[-1] += request
    log = root / ('controller-model.jsonl' if controller else 'supervisor-model.jsonl')
    err = root / ('controller-model.stderr' if controller else 'supervisor-model.stderr')
    kind = (root / 'provider').read_text()
    # Only read-only shell access; the requested mutation is fenced by Maru's MCP lease.
    argv = [executable, '--ask-for-approval', 'never', 'exec', '--sandbox', 'read-only',
            '--skip-git-repo-check', '--ephemeral', '--json', *args]
    if kind == 'claude':
        if args and args[0] == '--print':
            args.pop(0)
        argv = [executable, '--print', '--model', 'haiku', '--output-format', 'stream-json', '--verbose',
                '--strict-mcp-config', '--setting-sources', '', '--settings', '{"disableAllHooks":true}',
                '--no-session-persistence', '--tools', '', '--allowedTools', 'mcp__maru_hub__*', *args]
    provider_env = dict(os.environ)
    if kind == 'claude':
        provider_env['HOME'] = (root / 'auth-home').read_text()
        provider_env.pop('CLAUDE_CONFIG_DIR', None)
        provider_env.pop('XDG_CONFIG_HOME', None)
    with log.open('w') as out, err.open('w') as stderr:
        result = subprocess.run(argv, env=provider_env, cwd=root / 'runtime/home', stdout=out, stderr=stderr, timeout=230)
    print(log.read_text(), flush=True)
    return result.returncode


def run(args):
    root = Path(args.output).resolve()
    root.mkdir(mode=0o700, parents=True, exist_ok=False)
    (root / 'binary-manifest.json').write_text(json.dumps({
        'app_sha256': hashlib.sha256(Path(args.app).read_bytes()).hexdigest(),
        'cli_sha256': hashlib.sha256(Path(args.cli).read_bytes()).hexdigest(),
        'driver_sha256': hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
    }, indent=2))
    (root / 'provider').write_text(args.provider)
    (root / 'auth-home').write_text(os.environ['HOME'])
    runtime = Path(tempfile.mkdtemp(prefix='maru-ai-', dir='/tmp'))
    for name in ['cache', 'home', 'bin', 'codex']:
        (runtime / name).mkdir(mode=0o700)
    (root / 'runtime').symlink_to(runtime, target_is_directory=True)
    if args.provider == 'codex':
        auth = Path(args.codex_home) / 'auth.json'
        assert auth.is_file(), 'Codex auth.json is required; authenticate outside this test first'
        (runtime / 'codex/auth.json').symlink_to(auth.resolve())
    driver = root / 'driver.py'
    driver.write_bytes(Path(__file__).read_bytes())
    base = [sys.executable, str(driver)]
    wrapper = runtime / ('bin/' + args.provider)
    wrapper.write_text('#!/bin/sh\nexec ' + shlex.join(base + ['--run-provider', str(root), args.claude if args.provider == 'claude' else args.codex]) + ' "$@"\n')
    wrapper.chmod(0o700)
    shell = runtime / 'bin/bash'
    shell.write_text('#!/bin/sh\nif [ "$#" = 0 ]; then exec ' + shlex.join(base + ['--pane', str(root), args.cli]) + '; fi\nexport HOME=' + shlex.quote(str(runtime / 'home')) + '\nexport CODEX_HOME=' + shlex.quote(str(runtime / 'codex')) + '\nexec /bin/bash "$@"\n')
    shell.chmod(0o700)
    (runtime / 'home/.bash_profile').write_text('export PATH=' + shlex.quote(str(runtime / 'bin') + ':' + str(Path(args.codex).parent) + ':/usr/bin:/bin:/usr/sbin:/sbin') + '\n')
    (root / 'config').write_text(f'shell.command = {shell}\nshell.args =\nsession.keep-alive-after-quit = false\n')
    env = dict(os.environ, HOME=str(runtime / 'home'), CFFIXED_USER_HOME=str(runtime / 'home'),
               XDG_CACHE_HOME=str(runtime / 'cache'), XDG_CONFIG_HOME=str(runtime / 'home/.config'),
               MARU_CONFIG=str(root / 'config'), MARU_SESSION_HOST_ROOT=str(runtime / 'host'),
               MARU_NO_WORKSPACE_RESTORE='1', CODEX_HOME=str(runtime / 'codex'),
               MARU_SCREENSHOT=str(root / 'agents.ppm'), MARU_SCREENSHOT_DELAY_MS='250000')
    for key in ['MARU_PANE_ID', 'MARU_HUB_TASK', 'MARU_HUB_INCARNATION']:
        env.pop(key, None)
    with (root / 'app.log').open('w') as log:
        app = subprocess.Popen([args.app], env=env, stdout=log, stderr=subprocess.STDOUT)
        (root / 'app.pid').write_text(str(app.pid))
        try:
            deadline = time.monotonic() + 260
            while time.monotonic() < deadline:
                assert app.poll() is None, 'isolated app exited'
                for model_log in root.glob('*-model.jsonl'):
                    for line in model_log.read_text().splitlines():
                        try:
                            event = json.loads(line)
                        except json.JSONDecodeError:
                            continue  # A provider may still be writing this final line.
                        if event.get('type') == 'result' and event.get('is_error'):
                            raise RuntimeError(event.get('result', 'provider failed'))
                if (root / 'result.json').exists():
                    report = json.loads((root / 'result.json').read_text())
                    assert report['passed'], report
                    report['model_tools'] = verify_trace(root, args.provider, report['target'])
                    (root / 'verified-result.json').write_text(json.dumps(report, indent=2))
                    print(json.dumps(report))
                    return
                time.sleep(.5)
            raise TimeoutError('isolated app test exceeded deadline')
        finally:
            app.terminate()
            try:
                app.wait(timeout=8)
            except subprocess.TimeoutExpired:
                app.kill()
                app.wait()
            (runtime / 'codex/auth.json').unlink(missing_ok=True)


if __name__ == '__main__':
    if len(sys.argv) > 1 and sys.argv[1] == '--pane':
        pane(Path(sys.argv[2]), sys.argv[3])
    elif len(sys.argv) > 1 and sys.argv[1] == '--run-provider':
        sys.exit(provider(Path(sys.argv[2]), sys.argv[3], sys.argv[4:]))
    else:
        parser = argparse.ArgumentParser(description=__doc__)
        parser.add_argument('--provider', choices=['codex', 'claude'], default='codex')
        parser.add_argument('--claude', default=shutil.which('claude'))
        parser.add_argument('--codex', default=shutil.which('codex'))
        parser.add_argument('--codex-home', default=os.environ.get('CODEX_HOME', str(Path.home() / '.codex')))
        for name in ['app', 'cli', 'output']:
            parser.add_argument('--' + name, required=True)
        run(parser.parse_args())
