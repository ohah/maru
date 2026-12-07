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


def verify_trace(root, kind, target, supervisor_kind=None):
    """Require actual provider tool records as well as the independent product proof."""
    def objects(value):
        if isinstance(value, dict):
            yield value
            for child in value.values():
                yield from objects(child)
        elif isinstance(value, list):
            for child in value:
                yield from objects(child)
        elif isinstance(value, str) and value.lstrip().startswith(('{', '[')):
            try:
                parsed = json.loads(value)
            except (ValueError, TypeError):
                return
            yield from objects(parsed)

    calls = {}
    for role in ['controller', 'supervisor']:
        role_kind = (supervisor_kind or kind) if role == 'supervisor' else kind
        events = [json.loads(line) for line in (root / f'{role}-model.jsonl').read_text().splitlines()]
        found = []
        payloads = []
        if role_kind == 'codex':
            assert any(e.get('type') == 'turn.completed' and e.get('usage', {}).get('output_tokens', 0) > 0 for e in events)
            if role == 'controller':
                assert not any(e.get('type') == 'item.completed' and e.get('item', {}).get('type') in ('command_execution', 'file_change') for e in events), 'controller used native execution instead of hub delegation'
            for event in events:
                item = event.get('item', {})
                if event.get('type') == 'item.completed' and item.get('type') == 'mcp_tool_call':
                    assert item['status'] == 'completed' and not item.get('error'), item
                    assert not (item.get('result') or {}).get('isError'), item
                    payloads.append(item.get('result'))
                    found.append((item['tool'], item['arguments']))
        else:
            assert any(e.get('type') == 'result' and not e.get('is_error') and e.get('num_turns', 0) > 1 for e in events)
            succeeded = set()
            for event in events:
                for item in event.get('message', {}).get('content', []):
                    if item.get('type') == 'tool_result' and not item.get('is_error'):
                        succeeded.add(item['tool_use_id'])
                        payloads.append(item.get('content'))
            for event in events:
                for item in event.get('message', {}).get('content', []):
                    if item.get('type') == 'tool_use':
                        if role == 'controller':
                            assert item['name'].startswith('mcp__maru_hub__') or item['name'] in ('ToolSearch', 'TodoWrite', 'AskUserQuestion'), 'controller used a native execution or foreign tool instead of hub delegation'
                        assert item['id'] in succeeded, item
                        found.append((item['name'].split('__')[-1], item['input']))
        calls[role] = [name for name, _ in found]
        if role == 'controller' and (root / 'probe-agent').exists():
            assert {'agent_self', 'agents_list'} <= set(calls[role]), calls[role]
            records = list(objects(payloads))
            identity = next((v for v in records if v.get('provider') == kind and isinstance(v.get('address'), dict)), None)
            assert identity, 'no verified native agent_self result'
            address = identity['address']
            routing = json.loads((root / 'controller-routing.json').read_text())
            expected_runtime = routing['hook_pane']
            if expected_runtime and len(expected_runtime) != 32:
                expected_runtime = format(int(expected_runtime), '032x')
            assert address['runtime_id'] == expected_runtime, (address, routing)
            assert len(address['runtime_id']) == 32 and len(address['incarnation']) == 16
            agent_list = next((v['agents'] for v in records if isinstance(v.get('agents'), list)), None)
            assert agent_list and any(v.get('self') and v.get('address') == address for v in agent_list), agent_list
            (root / 'agent-identity-proof.json').write_text(json.dumps(identity))
        if role == 'controller':
            assert 'hub_submit' in calls[role]
            assert not any(name.startswith(('session_send', 'pane_', 'workspace_', 'app_click')) for name in calls[role])
        else:
            assert {'session_send_text', 'session_send_keys', 'session_capture', 'hub_complete'} <= set(calls[role])
            if (root / 'close-target').exists():
                assert {'session_close', 'panes_list'} <= set(calls[role]), calls[role]
                forbidden = {'pane_close', 'workspace_close', 'window_close', 'app_send_keys', 'app_type', 'app_click', 'session_move', 'session_spawn'}
                assert not forbidden.intersection(calls[role]), calls[role]
                expected_command = 'echo MARU_REAL_AI_PANE_OK | tee ' + shlex.quote(str(root / 'proof.txt'))
                sent_text = [arguments['text'] for name, arguments in found if name == 'session_send_text']
                sent_keys = [arguments['keys'] for name, arguments in found if name == 'session_send_keys']
                assert sent_text == [expected_command], sent_text
                assert sent_keys == [['Enter']], sent_keys
                assert calls[role].index('session_capture') < calls[role].index('session_close') < calls[role].index('hub_complete')
                assert any(isinstance(v.get('rows'), int) and 'MARU_REAL_AI_PANE_OK' in v.get('text', '') for v in objects(payloads)), 'no native pre-close capture proof'
            for name, arguments in found:
                if name.startswith('session_'):
                    assert int(arguments['id']) == target, (name, arguments)
    if (root / 'exchange').exists():
        assert {'agent_receive', 'agent_reply'} <= set(calls['controller']), calls
        assert {'agent_self', 'agent_send', 'agent_wait'} <= set(calls['supervisor']), calls
        worker_events = [json.loads(line) for line in (root / 'supervisor-model.jsonl').read_text().splitlines()]
        worker_payloads = []
        for event in worker_events:
            item = event.get('item', {})
            if item.get('type') == 'mcp_tool_call' and event.get('type') == 'item.completed':
                worker_payloads.append(item.get('result'))
            for item in event.get('message', {}).get('content', []):
                if item.get('type') == 'tool_result' and not item.get('is_error'):
                    worker_payloads.append(item.get('content'))
        assert any(v.get('status') == 'answered' and v.get('body') == 'MARU_MESSAGE_ACK' for v in objects(worker_payloads)), 'no native answered receipt'
    return calls


def command(root, cli, *args, retry_busy=False):
    deadline = time.monotonic() + 20
    while True:
        result = subprocess.run([cli, *map(str, args)], capture_output=True, text=True, timeout=15)
        with (root / 'requests.jsonl').open('a') as out:
            out.write(json.dumps(dict(args=args, code=result.returncode, stdout=result.stdout, stderr=result.stderr)) + '\n')
        value = json.loads(result.stdout) if result.stdout.strip() else {}
        # Host admin reads are serialized. Retry only this explicit busy reply
        # on observational commands; never replay mutations or auth failures.
        if retry_busy and value.get('error', {}).get('message') == 'AdminBusy' and time.monotonic() < deadline:
            time.sleep(.1)
            continue
        assert result.returncode == 0, (args, result.stderr, result.stdout)
        assert 'error' not in value, value
        return value.get('result', value)


def pane(root, cli):
    try:
        fd = os.open(root / 'observer.started', os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        os.close(fd)
    except FileExistsError:
        hook = "printf '%s\\n' \"$$\" > " + shlex.quote(str(root / 'target.pid')) + '; : > ' + shlex.quote(str(root / 'target.ready'))
        env = dict(os.environ, PROMPT_COMMAND=hook)
        os.execve('/bin/bash', ['bash', '--noprofile', '--norc', '-i'], env)
    try:
        observer = command(root, cli, 'panes', 'list')[0]['surface']
        # Keep the verifier in its own foreground terminal. When the model runs
        # tee in the target, that terminal's foreground group changes; an
        # observer left in that same pane correctly loses native caller proof.
        target = command(root, cli, 'pane', 'split', observer, '--direction=horizontal')['id']
        deadline = time.monotonic() + 20
        while not (root / 'target.ready').exists():
            assert time.monotonic() < deadline, 'target shell never reached its first prompt'
            time.sleep(.1)
        (root / 'target').write_text(str(target))
        target_pid = int((root / 'target.pid').read_text())
        target_birth = subprocess.check_output(['ps', '-p', str(target_pid), '-o', 'lstart='], text=True).strip()
        assert target_birth
        (root / 'target-process.json').write_text(json.dumps(dict(pid=target_pid, birth=target_birth)))
        command(root, cli, 'hub', 'start', 'supervisor', '--provider', (root / 'supervisor-provider').read_text())
        command(root, cli, 'hub', 'start', 'controller', '--provider', (root / 'provider').read_text())
        # The observer remains a descendant of this exact foreground terminal.
        if os.fork() == 0:
            try:
                deadline = time.monotonic() + 240
                seen = []
                while time.monotonic() < deadline:
                    status = command(root, cli, 'hub', 'status', retry_busy=True)
                    seen.extend(t for t in status['tasks'] if t not in seen)
                    task = next((t for t in status['tasks'] if t['title'] == 'Real AI pane proof'), None)
                    if task is None:
                        task = next((t for t in seen if t['title'] == 'Real AI pane proof'), None)
                    if not task and (root / 'controller-exit.json').exists():
                        raise AssertionError('controller exited before submitting a task; inspect model tool results')
                    if task:
                        detail = command(root, cli, 'hub', 'task', task['id'], retry_busy=True)
                        (root / 'task-latest.json').write_text(json.dumps(detail))
                        if detail['status'] in ['failed', 'cancelled']:
                            raise AssertionError(detail)
                        if detail['status'] == 'succeeded' and detail['settled']:
                            assert (root / 'proof.txt').read_text() == 'MARU_REAL_AI_PANE_OK\n'
                            if (root / 'close-target').exists():
                                panes = command(root, cli, 'panes', 'list', retry_busy=True)
                                if any(s['id'] == target for p in panes for s in p['surfaces']):
                                    time.sleep(.1)
                                    continue
                                current_birth = subprocess.run(['ps', '-p', str(target_pid), '-o', 'lstart='], capture_output=True, text=True).stdout.strip()
                                if current_birth == target_birth:
                                    time.sleep(.1)
                                    continue
                                (root / 'target-closed.json').write_text(json.dumps(dict(target=target, pid=target_pid, native_exit=True, remaining=panes)))
                            else:
                                capture = command(root, cli, 'session', 'capture', target, '--scrollback', '--lines', '100', retry_busy=True)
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
                   f'this exact shell command, shown as a JSON string: {json.dumps(shell_command)}. '
                   'Send the decoded string without JSON quotes or XML tags, '
                   'followed by MCP session_send_keys with Enter. Verify by reading the pane with session_capture, '
                   'then report with hub_complete. You must use hub_submit; do not execute shell tools yourself. '
                   'After submitting, output the task ID and exit. Do not forget the task: the test observer needs it.')
        if (root / 'probe-agent').exists():
            request = ('Before submitting, call the MCP tools agent_self and agents_list. '
                       'Check that agent_self returns a real provider address. Stop if either tool fails. ' + request)
        if (root / 'exchange').exists():
            request = request.replace('After submitting, output the task ID and exit.',
                                      'After submitting, stay alive: receive and reply to the supervisor message before exiting.')
            request += (' First call agent_self and agents_list. Include your exact controller address in the delegated prompt. '
                        'The supervisor must call agent_self, then agent_send to your address with request_id=7, '
                        'body=MARU_MESSAGE_REQUEST, expires_at=its agent_self.now plus 120. It must agent_wait for '
                        'request_id=7 and require answered with body MARU_MESSAGE_ACK before operating on the terminal. '
                        'After hub_submit, repeatedly call agent_receive until that request arrives, then agent_reply '
                        'to its sender and request_id with body=MARU_MESSAGE_ACK. Do not exit until you replied. You are the recipient: never call agent_wait or agent_status at all. They only inspect requests you sent. To wait after replying, poll hub_task. Do not use agent_wait as a sleep timer. '
                        'The supervisor CLI and its MCP server can take time to start. Do not infer a stall from an empty mailbox or a poll count. '
                        'Record the initial agent_self.now, and stay alive until you have replied and hub_task is settled, or until at least 180 seconds have elapsed according to a fresh agent_self.now. '
                        'Before that deadline, keep polling agent_receive and hub_task; do not return a final response asking the user what to do. '
                        'Use only MCP tools. Messages carry no pane permissions; the pane task still uses the hub lease.')
        if (root / 'close-target').exists():
            request += (' Include this final step in the delegated task: after session_capture proves the marker, '
                        f'call MCP session_close with id={target} to terminate ONLY this isolated test terminal. '
                        'It is the sole terminal in its pane, so the empty pane must disappear. '
                        'Then call panes_list and verify this target is absent before hub_complete. '
                        'Preserve the observer and both agent terminals. This termination is explicitly requested; no user confirmation is needed.')
        args[-1] += request
    log = root / ('controller-model.jsonl' if controller else 'supervisor-model.jsonl')
    err = root / ('controller-model.stderr' if controller else 'supervisor-model.stderr')
    kind = (root / ('provider' if controller else 'supervisor-provider')).read_text()
    # Preserve the product's permission mode. Combining a forced read-only sandbox
    # with the product's bypass flag would reject the invocation before any MCP call.
    argv = [executable]
    if '--dangerously-bypass-approvals-and-sandbox' not in args:
        argv += ['--ask-for-approval', 'never']
    argv += ['exec', '--skip-git-repo-check', '--ephemeral', '--json', *args]
    if kind == 'claude':
        if args and args[0] == '--print':
            args.pop(0)
        argv = [executable, '--print', '--model', 'haiku', '--output-format', 'stream-json', '--verbose',
                '--strict-mcp-config', '--setting-sources', '', '--settings', '{"disableAllHooks":true}',
                '--no-session-persistence', '--allowedTools', 'mcp__maru_hub__*', *args]
    provider_env = dict(os.environ)
    if kind == 'claude':
        provider_env['HOME'] = (root / 'auth-home').read_text()
        provider_env.pop('CLAUDE_CONFIG_DIR', None)
        provider_env.pop('XDG_CONFIG_HOME', None)
    role = 'controller' if controller else 'supervisor'
    (root / f'{role}-routing.json').write_text(json.dumps({
        'hook_instance': provider_env.get('MARU_HOOK_INSTANCE'),
        'hook_pane': provider_env.get('MARU_HOOK_PANE'),
    }))
    snapshots = []
    with log.open('w') as out, err.open('w') as stderr:
        child = subprocess.Popen(argv, env=provider_env, cwd=root / 'runtime/home', stdout=out, stderr=stderr)
        deadline = time.monotonic() + 230
        while child.poll() is None:
            rows = subprocess.check_output(['ps', '-axo', 'pid=,ppid=,pgid=,comm='], text=True).splitlines()
            parsed = [r.split(None, 3) for r in rows]
            owned = {os.getpid()}
            while True:
                expanded = owned | {int(r[0]) for r in parsed if len(r) == 4 and int(r[1]) in owned}
                if expanded == owned:
                    break
                owned = expanded
            snapshot = [r for r in parsed if len(r) == 4 and int(r[0]) in owned]
            if snapshot not in snapshots and len(snapshots) < 128:
                snapshots.append(snapshot)
                (root / f'{role}-processes.json').write_text(json.dumps(snapshots))
            if time.monotonic() > deadline:
                child.kill()
                child.wait()
                raise TimeoutError('provider exceeded 230 seconds')
            time.sleep(.25)
        code = child.returncode
    (root / f'{role}-exit.json').write_text(json.dumps({'code': code}))
    print(log.read_text(), flush=True)
    return code


def run(args):
    root = Path(args.output).resolve()
    root.mkdir(mode=0o700, parents=True, exist_ok=False)
    if args.close_target:
        (root / 'close-target').touch()
    if args.probe_agent or args.exchange:
        (root / 'probe-agent').touch()
    if args.exchange:
        (root / 'exchange').touch()
    (root / 'binary-manifest.json').write_text(json.dumps({
        'app_sha256': hashlib.sha256(Path(args.app).read_bytes()).hexdigest(),
        'cli_sha256': hashlib.sha256(Path(args.cli).read_bytes()).hexdigest(),
        'driver_sha256': hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
    }, indent=2))
    (root / 'provider').write_text(args.provider)
    (root / 'supervisor-provider').write_text(args.supervisor_provider or args.provider)
    (root / 'auth-home').write_text(os.environ['HOME'])
    runtime = Path(tempfile.mkdtemp(prefix='maru-ai-', dir='/tmp'))
    for name in ['cache', 'home', 'bin', 'codex']:
        (runtime / name).mkdir(mode=0o700)
    (root / 'runtime').symlink_to(runtime, target_is_directory=True)
    if 'codex' in [args.provider, args.supervisor_provider]:
        auth = Path(args.codex_home) / 'auth.json'
        assert auth.is_file(), 'Codex auth.json is required; authenticate outside this test first'
        (runtime / 'codex/auth.json').symlink_to(auth.resolve())
    driver = root / 'driver.py'
    driver.write_bytes(Path(__file__).read_bytes())
    base = [sys.executable, str(driver)]
    for provider_kind in set([args.provider, args.supervisor_provider or args.provider]):
        wrapper = runtime / ('bin/' + provider_kind)
        wrapper.write_text('#!/bin/sh\nexec ' + shlex.join(base + ['--run-provider', str(root), args.claude if provider_kind == 'claude' else args.codex]) + ' "$@"\n')
        wrapper.chmod(0o700)
    shell = runtime / 'bin/bash'
    shell.write_text('#!/bin/sh\nif [ "$#" = 0 ]; then exec ' + shlex.join(base + ['--pane', str(root), args.cli]) + '; fi\nexport HOME=' + shlex.quote(str(runtime / 'home')) + '\nexport CODEX_HOME=' + shlex.quote(str(runtime / 'codex')) + '\nexec /bin/bash "$@"\n')
    shell.chmod(0o700)
    (runtime / 'home/.bash_profile').write_text('export PATH=' + shlex.quote(str(runtime / 'bin') + ':' + str(Path(args.codex).parent) + ':/usr/bin:/bin:/usr/sbin:/sbin') + '\n')
    (root / 'config').write_text(f'shell.command = {shell}\nshell.args =\nsession.keep-alive-after-quit = {str(args.persistent).lower()}\n')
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
                    # A settled task precedes the controller's final model turn.
                    # Keep the app alive until both providers flush their trace;
                    # otherwise cleanup interrupts a successful exchange.
                    if not all((root / f'{role}-exit.json').exists()
                               for role in ['controller', 'supervisor']):
                        time.sleep(.5)
                        continue
                    for role in ['controller', 'supervisor']:
                        assert json.loads((root / f'{role}-exit.json').read_text())['code'] == 0, role
                    report['model_tools'] = verify_trace(root, args.provider, report['target'], args.supervisor_provider)
                    (root / 'verified-result.json').write_text(json.dumps(report, indent=2))
                    print(json.dumps(report))
                    return
                time.sleep(.5)
            raise TimeoutError('isolated app test exceeded deadline')
        finally:
            if args.persistent:
                import importlib.util
                spec = importlib.util.spec_from_file_location('hub_restart', Path(__file__).with_name('test-agent-hub-persistence-app.py'))
                helpers = importlib.util.module_from_spec(spec)
                spec.loader.exec_module(helpers)
                helpers.cleanup_owned(app, runtime)
            else:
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
        parser.add_argument('--probe-agent', action='store_true')
        parser.add_argument('--exchange', action='store_true')
        parser.add_argument('--close-target', action='store_true')
        parser.add_argument('--persistent', action='store_true')
        parser.add_argument('--supervisor-provider', choices=['codex', 'claude'])
        parser.add_argument('--provider', choices=['codex', 'claude'], default='codex')
        parser.add_argument('--claude', default=shutil.which('claude'))
        parser.add_argument('--codex', default=shutil.which('codex'))
        parser.add_argument('--codex-home', default=os.environ.get('CODEX_HOME', str(Path.home() / '.codex')))
        for name in ['app', 'cli', 'output']:
            parser.add_argument('--' + name, required=True)
        run(parser.parse_args())
