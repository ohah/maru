#!/usr/bin/env python3
"""Execute the product's pure shell plan against real installed shell binaries.

No user startup files are modified. Each shell gets an isolated HOME/config root.
The probe executable is built from tools/agent-shells/probe.zig and src/agent_shell.
"""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import time
import pty
import select
import signal
import fcntl
import struct
import termios
import base64


def run_pty(command, env, case, actual, gate, wait_gate, keep_shell):
    """A controlling PTY is required for interactive-shell/return-prompt claims."""
    child, master = pty.fork()
    if child == 0:
        fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack('HHHH', 24, 120, 0, 0))
        os.chdir(case)
        os.execvpe(command[0], command, env)
    output = bytearray()
    started = time.monotonic()
    published = not wait_gate
    blocked = None
    next_exit = 0.0
    returned = case / 'returned.json'
    code = f'import json,os;from pathlib import Path;Path({str(returned)!r}).write_text(json.dumps([k for k in os.environ if k.startswith("MARU_LAUNCH_")]))'
    encoded = base64.b64encode(code.encode()).decode()
    return_command = f"python3 -c 'exec(__import__(\"base64\").b64decode(\"{encoded}\"))'\rexit 0\r".encode()
    reaped = False
    replies = {}
    try:
        while True:
            elapsed = time.monotonic() - started
            if elapsed > 30:
                (case / 'timeout-transcript.txt').write_bytes(output)
                raise TimeoutError(f'PTY shell timed out: {command[-1][:80]}')
            if not published and elapsed >= 0.3:
                stopped, status = os.waitpid(child, os.WNOHANG)
                if stopped:
                    reaped = True
                blocked = not stopped and not actual.exists()
                gate.touch()
                published = True
                (case / 'gate-observation.json').write_text(json.dumps(dict(blocked=blocked)))
                if stopped:
                    break
            if keep_shell and elapsed >= next_exit and actual.exists():
                os.write(master, return_command)
                next_exit = elapsed + 0.5
            ready, _, _ = select.select([master], [], [], 0.05)
            if ready:
                try:
                    chunk = os.read(master, 65536)
                    if chunk:
                        output.extend(chunk)
                        # A PTY is a byte transport, not a terminal emulator.
                        # Reply to capability/cursor barriers so shells can
                        # finish startup; these replies are fixture behavior.
                        for query, reply in [(b'\x1b[0c', b'\x1b[?1;2c'), (b'\x1b[6n', b'\x1b[1;1R'), (b'\x1b[?u', b'\x1b[?0u')]:
                            count = output.count(query)
                            for _ in range(count - replies.get(query, 0)):
                                os.write(master, reply)
                            replies[query] = count
                except OSError:
                    pass  # A controlling terminal reports EIO after the last slave closes.
            stopped, status = os.waitpid(child, os.WNOHANG)
            if stopped:
                reaped = True
                break
        return subprocess.CompletedProcess(command, os.waitstatus_to_exitcode(status), output.decode(errors='replace'), ''), blocked
    finally:
        os.close(master)
        if not reaped:
            os.killpg(child, signal.SIGKILL)
            os.waitpid(child, 0)


def run(args):
    root = Path(args.output).resolve()
    root.mkdir(mode=0o700, parents=True, exist_ok=False)
    results = []
    for index, executable in enumerate(args.shell):
        executable = str(Path(executable).absolute())
        case = root / f'{index:02d}-{Path(executable).name}'
        case.mkdir(mode=0o700)
        home = case / 'home'
        home.mkdir(mode=0o700)
        (home / '.config').mkdir(mode=0o700)
        unusual = case / "argv ' ! $ space\n한글"
        unusual.mkdir(mode=0o700)
        script = unusual / 'capture.py'
        script.write_text('import json,os,sys\nfrom pathlib import Path\nPath(sys.argv[1]).write_text(json.dumps(dict(argv=sys.argv[2:],transport=[k for k in os.environ if k.startswith("MARU_LAUNCH_")])))\n')
        actual = case / 'actual.json'
        payload = ['', "single'quote", 'double"quote', '!history', '$(touch SHOULD_NOT_EXIST)', '`touch SHOULD_NOT_EXIST`', 'a\nb\r\tc', '\\back\\slash\\', '한글😀', '--dash', 'x=y']
        request = dict(argv=[sys.executable, str(script), str(actual), *payload], keep_shell=args.keep_shell)
        gate = unusual / 'ready gate'
        if args.gate or args.dead_parent:
            request['gate'] = dict(path=str(gate), parent_pid=99_999_999 if args.dead_parent else os.getpid())
        input_file = case / 'input.json'
        input_file.write_text(json.dumps(request))
        plan = json.loads(subprocess.check_output([args.probe, executable, str(input_file)], text=True))
        (case / 'plan.json').write_text(json.dumps(plan, indent=2))
        env = {k: os.environ[k] for k in ['PATH', 'LANG', 'LC_ALL', 'LC_CTYPE', 'TMPDIR', 'USER', 'LOGNAME'] if k in os.environ}
        env.update(HOME=str(home), XDG_CONFIG_HOME=str(home / '.config'), ZDOTDIR=str(home), TERM='xterm-256color', SHELL=executable, POWERSHELL_TELEMETRY_OPTOUT='1')
        for key in ['BASH_ENV', 'ENV', 'PROMPT_COMMAND', 'CDPATH']:
            env.pop(key, None)
        for item in plan['env']:
            key, value = item.split('=', 1)
            env[key] = value
        # Match the product's login wrapper: the user's shell sees a login argv[0].
        command = ['/bin/bash', '--noprofile', '--norc', '-c', 'exec -l "$@"', 'maru-shell-probe', executable, *plan['args']]
        if args.pty:
            process, blocked = run_pty(command, env, case, actual, gate, args.gate, args.keep_shell)
        elif args.gate:
            # A missing gate must block the actual provider, not merely delay
            # a status response. Preserve this observation separately.
            with subprocess.Popen(command, env=env, cwd=case, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as child:
                time.sleep(0.3)
                blocked = child.poll() is None and not actual.exists()
                (case / 'gate-observation.json').write_text(json.dumps(dict(blocked=blocked)))
                gate.touch()
                try:
                    stdout, stderr = child.communicate(timeout=30)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.communicate()
                    raise
                process = subprocess.CompletedProcess(command, child.returncode, stdout, stderr)
        else:
            process = subprocess.run(command, env=env, cwd=case, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=30)
        (case / 'stdout.txt').write_text(process.stdout)
        (case / 'stderr.txt').write_text(process.stderr)
        record = dict(shell=executable, code=process.returncode, passed=False, blocked=blocked if args.gate else None)
        if args.dead_parent:
            record['passed'] = process.returncode == 75 and not actual.exists()
        elif process.returncode == 0 and actual.exists():
            observed = json.loads(actual.read_text())
            record['passed'] = (blocked if args.gate else True) and observed['argv'] == payload and observed['transport'] == [] and not (case / 'SHOULD_NOT_EXIST').exists()
            record['actual'] = observed
            if args.keep_shell and args.pty:
                returned = case / 'returned.json'
                record['returned_shell'] = returned.exists() and json.loads(returned.read_text()) == []
                record['passed'] = record['passed'] and record['returned_shell']
        results.append(record)
        (root / 'results.json').write_text(json.dumps(results, indent=2))
        print(json.dumps(record, ensure_ascii=False), flush=True)
    assert all(r['passed'] for r in results), results


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--probe', required=True)
    parser.add_argument('--output', required=True)
    parser.add_argument('--shell', action='append', required=True)
    parser.add_argument('--pty', action='store_true', help='Run in an actual controlling terminal and exit returned shell')
    parser.add_argument('--keep-shell', action='store_true', help='Verify provider exits back to a login shell; stdin is closed')
    parser.add_argument('--dead-parent', action='store_true', help='Verify missing parent rejects provider execution with exit 75')
    parser.add_argument('--gate', action='store_true', help='Verify native readiness gate blocks execution until published')
    run(parser.parse_args())
