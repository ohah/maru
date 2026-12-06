#!/usr/bin/env python3
"""Actual AppKit/PTY close requests: no model API, no user's app or processes."""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import time


def load_base():
    p = Path(__file__).with_name('test-agent-hub-lifecycle-app.py')
    if not p.exists():
        p = Path(__file__).with_name('lifecycle.py')
    spec = importlib.util.spec_from_file_location('close_fixture_base', p)
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m


base = load_base()


def pane(root, executable):
    try:
        fd = os.open(root / 'observer.started', os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        os.close(fd)
    except FileExistsError:
        os.execv('/bin/bash', ['bash', '--noprofile', '--norc', '-i'])
    if os.fork() == 0:
        n = 1
        while True:
            request = root / f'command-{n}.json'
            if not request.exists():
                time.sleep(.05)
                continue
            try:
                args = json.loads(request.read_text())
                if args[0] == '__mcp__':
                    mcp = base.helper(root).MCP(executable, root, dict(os.environ))
                    try:
                        ok = args[3]
                        value = mcp.call(args[1], json.loads(args[2]), ok=ok)
                        record = dict(args=args, code=0 if ok else 1, stdout=json.dumps({'result' if ok else 'error': value}), stderr='')
                    finally:
                        mcp.close()
                else:
                    r = subprocess.run([executable, *map(str, args)], capture_output=True, text=True, timeout=15)
                    record = dict(args=args, code=r.returncode, stdout=r.stdout, stderr=r.stderr)
                base.publish_json(root / f'reply-{n}.json', record)
            except Exception as exc:
                base.publish_json(root / f'reply-{n}.json', dict(code=-1, error=repr(exc)))
            n += 1
    os.execv('/bin/bash', ['bash', '--noprofile', '--norc', '-i'])


def surfaces(driver):
    return {s['id'] for p in driver.ask('panes', 'list') for s in p.get('surfaces', [{'id': p.get('surface')}])}


def birth(pid):
    r = subprocess.run(['ps', '-p', str(pid), '-o', 'lstart='], capture_output=True, text=True)
    return r.stdout.strip()


def exercise(root, runtime, d, panes, args, app, launch):
    first = panes[0]
    observer = first['surfaces'][0]['id'] if 'surfaces' in first else first['surface']
    window = first['window']
    results = []

    def job(target, name):
        output = root / f'job-{name}.json'
        code = "import json,os,time;from pathlib import Path;Path(" + repr(str(output)) + ").write_text(json.dumps(dict(pid=os.getpid())));time.sleep(180)"
        d.ask('session', 'send-text', target, '--text=' + shlex.join([sys.executable, '-c', code]) + '\r')
        base.wait(output.exists)
        pid = json.loads(output.read_text())['pid']
        identity = birth(pid)
        assert identity, pid
        return dict(surface=target, pid=pid, birth=identity)

    def closed(record):
        base.wait(lambda: record['surface'] not in surfaces(d), 20)
        base.wait(lambda: not birth(record['pid']) or birth(record['pid']) != record['birth'], 20)
        assert observer in surfaces(d)

    target = d.ask('session', 'spawn', observer, '--kind=terminal')['id']
    running = job(target, 'cli-term')
    response = d.ask('session', 'close', target)
    base.publish_json(root / 'first-close.json', dict(response=response, running=running, remaining=sorted(surfaces(d))))
    if args.screenshot:
        (root / 'capture-ready').touch()
        base.wait(lambda: base.helper(root).ppm_is_complete(root / 'agents.ppm'), 30)
        subprocess.run(['/usr/bin/sips', '-s', 'format', 'png', str(root / 'agents.ppm'), '--out', str(root / 'close.png')], check=True, capture_output=True)
    assert response['status'] in ('closed', 'closing'), response
    closed(running)
    results.append(dict(case='CLI session.close terminates foreground job without modal', passed=True, process=running))
    stale = d.ask('session', 'close', target, ok=False)
    assert stale['code'] != 0, stale
    assert observer in surfaces(d)
    results.append(dict(case='stale target does not close another terminal', passed=True))

    for client in ['cli', 'mcp']:
        target = d.ask('pane', 'split', observer, '--direction=horizontal')['id']
        running = job(target, client + '-sole-term')
        if client == 'cli':
            response = d.ask('session', 'close', target)
        else:
            response = d.ask('__mcp__', 'session_close', json.dumps(dict(id=target)), True)
        base.publish_json(root / (client + '-sole-term-close.json'), dict(response=response, running=running, remaining=sorted(surfaces(d))))
        assert response['status'] in ('closed', 'closing'), response
        closed(running)
        results.append(dict(case=client + ' session.close removes a pane sole terminal and preserves the observer pane', passed=True, process=running))

    extra_window = d.ask('window', 'new')['window']
    target = next(p['surface'] for p in d.ask('panes', 'list') if p['window'] == extra_window)
    running = job(target, 'mcp-sole-window-term')
    response = d.ask('__mcp__', 'session_close', json.dumps(dict(id=target)), True)
    assert response['status'] in ('closed', 'closing'), response
    closed(running)
    assert all(p['window'] != extra_window for p in d.ask('panes', 'list'))
    results.append(dict(case='MCP session_close removes a sole terminal window without ending another window', passed=True, process=running))

    target = d.ask('pane', 'split', observer, '--direction=horizontal')['id']
    sibling = d.ask('session', 'spawn', target, '--kind=terminal')['id']
    jobs = [job(target, 'mcp-pane-a'), job(sibling, 'mcp-pane-b')]
    response = d.ask('__mcp__', 'pane_close', json.dumps(dict(id=target)), True)
    assert response['status'] in ('closed', 'closing'), response
    for running in jobs:
        closed(running)
    results.append(dict(case='MCP pane_close terminates both sibling jobs and preserves other pane', passed=True, processes=jobs))

    target = d.ask('session', 'spawn', observer, '--kind=terminal')['id']
    running = job(target, 'manual')
    other = d.ask('pane', 'split', observer, '--direction=horizontal')['id']
    d.ask('session', 'focus', target)
    d.ask('app', 'send-keys', window, 'D-w')
    assert target in surfaces(d) and birth(running['pid']) == running['birth']
    blocked = d.ask('__mcp__', 'session_close', json.dumps(dict(id=other)), False, ok=False)
    assert blocked['code'] != 0 and 'OverlayBusy' in blocked['stdout'], blocked
    assert target in surfaces(d) and other in surfaces(d)
    d.ask('app', 'send-keys', window, 'Escape')
    assert target in surfaces(d) and birth(running['pid']) == running['birth']
    results.append(dict(case='manual close still asks, unrelated automation cannot accept its confirmation', passed=True))
    response = d.ask('__mcp__', 'session_close', json.dumps(dict(id=target)), True)
    assert response['status'] in ('closed', 'closing'), response
    closed(running)
    d.ask('pane', 'close', other)
    assert observer in surfaces(d)
    results.append(dict(case='MCP session_close after manual cancellation closes exact job', passed=True))
    # A caller cannot reliably receive a reply after closing its own terminal.
    # Observe the exact surface and process from a separate surviving pane instead.
    target = d.ask('session', 'spawn', observer, '--kind=terminal')['id']
    marker = root / 'self-close-caller.json'
    caller = root / 'self-close-caller.py'
    caller.write_text("import json,os,subprocess,time\nfrom pathlib import Path\n"
        + "pid=os.getpid()\nbirth=subprocess.check_output(['ps','-p',str(pid),'-o','lstart='],text=True).strip()\n"
        + "Path(" + repr(str(marker)) + ").write_text(json.dumps(dict(pid=pid,birth=birth)))\n"
        + "subprocess.run(" + repr([args.cli, 'session', 'close', str(target)]) + ",capture_output=True,timeout=15)\n"
        + "time.sleep(180)\n")
    d.ask('session', 'send-text', target, '--text=exec ' + shlex.join([sys.executable, str(caller)]) + '\r')
    base.wait(marker.exists)
    running = dict(surface=target, **json.loads(marker.read_text()))
    closed(running)
    results.append(dict(case='self-closing caller exits and exact surface disappears, verified externally', passed=True, process=running))

    editor = d.ask('session', 'spawn', observer, '--kind=editor')['id']
    d.ask('session', 'focus', editor)
    d.ask('app', 'type', window, '--text=preserve unsaved automation fixture')
    protected = d.ask('__mcp__', 'session_close', json.dumps(dict(id=editor)), False, ok=False)
    assert protected['code'] != 0 and 'UnsavedChanges' in protected['stdout'], protected
    assert editor in surfaces(d) and observer in surfaces(d)
    assert not any(p['overlay_open'] for p in d.ask('panes', 'list'))
    results.append(dict(case='MCP close preserves dirty editor with structured error and no modal', passed=True))
    base.publish_json(root / 'result.json', dict(passed=True, evidence='actual AppKit/PTY/CLI/MCP, no model API', cases=results))
    print(json.dumps(dict(passed=True, cases=len(results))))


def exercise_last_app(root, runtime, d, panes, args, app, launch):
    assert len(panes) == 1 and len(panes[0]['surfaces']) == 1, panes
    target = panes[0]['surface']
    marker = root / 'caller.json'
    program = root / 'close-own-terminal.py'
    program.write_text(
        "import json, os, subprocess, time\nfrom pathlib import Path\n"
        "pid = os.getpid()\n"
        "birth = subprocess.check_output(['ps', '-p', str(pid), '-o', 'lstart='], text=True).strip()\n"
        f"Path({str(marker)!r}).write_text(json.dumps(dict(pid=pid, birth=birth)))\n"
        "try:\n"
        f"    r = subprocess.run({[args.cli, 'session', 'close', str(target)]!r}, capture_output=True, text=True, timeout=15)\n"
        f"    Path({str(root / 'caller-reply.json')!r}).write_text(json.dumps(dict(code=r.returncode, stdout=r.stdout, stderr=r.stderr)))\n"
        "except Exception as e:\n"
        f"    Path({str(root / 'caller-error.txt')!r}).write_text(repr(e))\n"
        "finally:\n    time.sleep(180)\n"
    )
    import shlex
    # Closing this sole terminal can kill its observer before the send-text reply.
    # Submit from that observer, but prove termination in this external test process.
    d.sequence += 1
    base.publish_json(root / f'command-{d.sequence}.json', ['session', 'send-text', target, '--text=exec ' + shlex.join([sys.executable, str(program)]) + '\r'])
    base.wait(marker.exists, 15)
    caller = json.loads(marker.read_text())
    def ended():
        r = subprocess.run(['ps', '-p', str(caller['pid']), '-o', 'lstart='], capture_output=True, text=True)
        return not r.stdout.strip() or r.stdout.strip() != caller['birth']
    base.wait(ended, 25)
    base.publish_json(root / 'result.json', dict(passed=True, evidence='actual sole terminal self-close observed outside the app with keep-alive-after-quit enabled', caller=caller, app_exit_code=app.poll()))
    print(json.dumps(dict(passed=True, caller=caller, app_exit_code=app.poll())))

if __name__ == '__main__':
    if len(sys.argv) > 1 and sys.argv[1] == '--pane':
        pane(Path(sys.argv[2]), sys.argv[3])
    elif len(sys.argv) > 1 and sys.argv[1] == '--run-provider':
        base.provider(Path(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5:])
    else:
        parser = argparse.ArgumentParser(description=__doc__)
        for name in ['app', 'cli', 'output']:
            parser.add_argument('--' + name, required=True)
        parser.add_argument('--screenshot', action='store_true')
        parser.add_argument('--last-app', action='store_true')
        args = parser.parse_args()
        args.scenario = 'automation-close'
        base.run(args, exercise=exercise_last_app if args.last_app else exercise, driver_file=__file__)
