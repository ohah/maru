#!/usr/bin/env python3
"""Exercise real CLI failure contracts using private HOME/files and a fake endpoint."""
import argparse
import base64
import itertools
import json
import os
import re
from pathlib import Path
import selectors
import socket
import shutil
import subprocess
import struct
import tempfile
import threading
import time
import zlib
from agent_events_stream_recovery import verify_recovery


# Current version-1 golden envelopes, produced by EmergencyRing.publish from
# ConnectionIncident records with sequence/timestamp 1, 2, 3. Do not duplicate
# the Blake3 writer in Python; decoder output and limit order have independent oracles.
INCIDENT_ENVELOPES = (
    'AQABAdAAAAABAAAAAAAAAAEAAQUBAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAgAAAAAAAAAAAAAAAAAAAAMAAAAAAAAABAAAAAAAAAABAAABAQEBAQEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA9DjxenItzrDOU+U/t/c7/8LZCwJFvgZdJegYO4hf4yQ==',
    'AQABAdAAAAACAAAAAAAAAAEAAQUBAAAAAAAAAAAAAAAAAAAAAgAAAAAAAAACAAAAAAAAAAAAAAAAAAAAAgAAAAAAAAAAAAAAAAAAAAMAAAAAAAAABAAAAAAAAAABAAABAQEBAQEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAgAAAAAAAAAAAAAAAAAAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACVXE31mCLtHtWjkjcC9xZyrNiF06zVocDBkzIWcMaxww==',
    'AQABAdAAAAADAAAAAAAAAAEAAQUBAAAAAAAAAAAAAAAAAAAAAwAAAAAAAAADAAAAAAAAAAAAAAAAAAAAAgAAAAAAAAAAAAAAAAAAAAMAAAAAAAAABAAAAAAAAAABAAABAQEBAQEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAwAAAAAAAAAAAAAAAAAAAAMAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAD6fRWDMpfnIOIJOejEF8RMdXqIVrI8iPiwVl84s00Fyg==',
)


def verify(cli, root):
    home = root / 'home'
    home.mkdir()
    env = {k: v for k, v in os.environ.items() if not k.startswith(('MARU_', 'XDG_', 'DYLD_'))}
    env.update(HOME=str(home), CFFIXED_USER_HOME=str(home), XDG_CACHE_HOME=str(root / 'cache'), MARU_PANE_ID='987654321')
    records = []

    def record(args, code, stdout, stderr, failure=None, fixture_terminated=False):
        # TimeoutExpired can expose bytes even with text=True. Keep partial output.
        def text(value):
            return value.decode(errors='replace') if isinstance(value, bytes) else value or ''
        entry = dict(args=args, exit=code, stdout=text(stdout), stderr=text(stderr))
        if failure:
            entry['failure'] = failure
        if fixture_terminated:
            entry['fixture_terminated'] = True
        records.append(entry)
        (root / 'results.json').write_text(json.dumps(records, indent=2) + '\n')

    def run(args, expected, cwd=None):
        try:
            p = subprocess.run([str(cli), *args], cwd=cwd or root, env=env, capture_output=True, text=True, timeout=15)
        except subprocess.TimeoutExpired as exc:
            record(args, None, exc.stdout, exc.stderr, 'timeout')
            raise
        except OSError as exc:
            record(args, None, '', str(exc), 'spawn')
            raise
        # Persist before assertions so CI also retains the failing invocation.
        record(args, p.returncode, p.stdout, p.stderr)
        assert p.returncode == expected, records[-1]
        assert 'panic' not in p.stderr and 'stack trace' not in p.stderr, records[-1]
        return p

    # `maru --version` / `maru version`: the value is build.zig.zon's .version (the release SSOT),
    # read here from the source tree so a build that stops wiring it through is caught. It must
    # answer without an app, socket, HOME or cache, so it runs first against an empty HOME.
    zon = (Path(__file__).resolve().parent.parent / 'build.zig.zon').read_text()
    zon_version = re.search(r'^\s*\.version\s*=\s*"([^"]+)"', zon, re.M).group(1)
    for word in ['--version', 'version']:
        p = run([word], 0)
        assert p.stdout == f'maru {zon_version}\n' and p.stderr == '', records[-1]
    # Only a lone request; whatever follows is a usage error on stderr, nothing on stdout.
    for args in [['--version', '--help'], ['--version', 'extra'], ['version', '--version'], ['--version', '']]:
        p = run(args, 1)
        assert p.stdout == '' and p.stderr == 'usage: maru --version\n', records[-1]
    # No short flag, and other spellings stay unknown commands.
    for word in ['-V', '-v', '--Version', '--version=1']:
        assert run([word], 1).stderr.startswith(f'unknown maru command: {word}\n'), records[-1]
    # `maru mcp` announces the same value as serverInfo.version (it used to be a fixed "0"). The
    # initialize reply needs no app or socket, so stdin carries one request and then closes.
    request = '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}\n'
    try:
        p = subprocess.run([str(cli), 'mcp'], cwd=root, env=env, input=request, capture_output=True, text=True, timeout=15)
    except subprocess.TimeoutExpired as exc:
        record(['mcp', '<initialize>'], None, exc.stdout, exc.stderr, 'timeout')
        raise
    record(['mcp', '<initialize>'], p.returncode, p.stdout, p.stderr)
    assert p.returncode == 0 and p.stdout.count('\n') == 1, records[-1]
    info = json.loads(p.stdout)['result']['serverInfo']
    assert info == {'name': 'maru', 'version': zon_version}, records[-1]
    assert not any(home.iterdir()) and not (root / 'cache').exists(), 'version request touched HOME or cache'

    link = home / '.local/bin/maru'
    link.parent.mkdir(parents=True)
    link.write_text('KEEP INSTALL\n')
    for args, code in [(['--help'], 0), (['-h'], 0), (['install-cli'], 1), (['--help', 'extra'], 1), (['unknown'], 1)]:
        run(['install-cli', *args], code)
        assert not link.is_symlink() and link.read_text() == 'KEEP INSTALL\n'
    run(['install-cli'], 0)
    assert link.is_symlink() and link.resolve() == cli
    # Invalid requests also preserve an already installed symlink.
    run(['install-cli', 'extra'], 1)
    assert link.is_symlink() and link.resolve() == cli
    source = root / 'in.trace'
    source.write_text('maru.trace.v1\n')
    output = root / 'out.trace'
    output.write_text('KEEP OUTPUT\n')
    for args in [['anonymize', 'in.trace', 'out.trace', 'extra'], ['anonymize', 'missing', 'out.trace', 'extra']]:
        run(['trace', *args], 1)
        assert output.read_text() == 'KEEP OUTPUT\n'
    for args in [['--help'], ['-h'], ['anonymize', '--help'], ['anonymize', '-h']]:
        assert 'usage:' in run(['trace', *args], 0).stdout
    run(['trace', 'anonymize', 'in.trace', 'out.trace'], 0)
    assert output.read_text().startswith('maru.trace.v1')
    assert run(['trace', 'anonymize', 'in.trace'], 0).stdout.startswith('maru.trace.v1')
    check_out_preflight(cli, root, home, env, run, record)
    help_text = run(['--help'], 0).stdout
    for command in ['incidents', 'control', 'agent-events', 'agent-hooks', 'browser', '--version']:
        assert '  ' + command + ' ' in help_text, command
    assert '\n  maru --version\n' in help_text, 'usage list lacks maru --version'
    run(['editor', 'editor'], 1)
    # Provider overrides can escape a private HOME; pin both explicitly before hook calls.
    hooks = root / 'hook-fixture'
    hooks.mkdir()
    env.update(CLAUDE_CONFIG_DIR=str(hooks / 'claude'), CODEX_HOME=str(hooks / 'codex'))
    hook_dir = hooks / 'events' / '--provider=codex'

    def hook_state():
        state = {}
        # Include directory permissions and symlinks, not just config/trust file bytes.
        for base in [home, hooks]:
            for p in [base, *base.rglob('*')]:
                stat = p.lstat()
                payload = os.readlink(p) if p.is_symlink() else p.read_bytes() if p.is_file() else None
                state[str(p)] = (stat.st_mode, payload)
        return state

    def reject_hook_duplicates():
        before = hook_state()
        for action in ['install', 'uninstall']:
            for provider in ['claude', 'codex']:
                options = [f'--provider={provider}', '--scope=remote', f'--dir={hook_dir}']
                extras = ['--provider=claude', '--provider=codex', f'--dir={hook_dir}', f'--dir={hooks / "other"}', '--scope=remote']
                for order in itertools.permutations(options):
                    for extra in extras:
                        p = run(['agent-hooks', action, *order, extra], 2)
                        assert not p.stdout and 'Each option may only be specified once.' in p.stderr
            for first in ['--dir=', '--dir=relative']:
                run(['agent-hooks', action, '--provider=claude', '--scope=remote', first, f'--dir={hook_dir}'], 2)
        assert hook_state() == before, 'rejected hook selectors changed config, trust or log paths'

    def hook_reply(args):
        # The app skips every line that is not JSON; the hook revision travels on such a line.
        lines = run(args, 0).stdout.splitlines()
        replies = [line for line in lines if line.startswith('{')]
        assert len(replies) == 1 and any(re.fullmatch(r'!maru-agent-hooks/revision=[0-9]+', line) for line in lines), lines
        return json.loads(replies[0])

    # Check both absence and already-installed hooks: uninstall must not remove existing state.
    reject_hook_duplicates()
    (hooks / 'claude').mkdir()
    (hooks / 'codex').mkdir()
    claude_settings = hooks / 'claude/settings.json'
    claude_settings.write_text('{"keep":"sentinel"}\n')
    codex_config = hooks / 'codex/config.toml'
    codex_config.write_text('# keep sentinel\n')
    for provider in ['claude', 'codex']:
        args = ['agent-hooks', 'install', f'--provider={provider}', '--scope=remote', f'--dir={hook_dir}']
        outcome = hook_reply(args)
        assert outcome['provider'] == provider and outcome['action'] == 'install' and outcome['changed']
        assert hook_dir.is_dir()
        target = claude_settings if provider == 'claude' else hooks / 'codex/hooks.json'
        assert 'MARU_HOOK_V3' in target.read_text() and str(hook_dir) in target.read_text()
    assert json.loads(claude_settings.read_text())['keep'] == 'sentinel'
    assert '# keep sentinel' in codex_config.read_text()
    assert 'MARU_HOOK_V3' in codex_config.read_text() and 'trusted_hash' in codex_config.read_text()
    # Claude refuses the tool call when a PreToolUse hook times out unless the entry says otherwise.
    # Entries written before 2026-12-26 lack the key: the next install must repair them by itself.
    def on_failure():
        entries = {event: group['hooks'][0].get('onFailure') for event, groups in json.loads(claude_settings.read_text())['hooks'].items() for group in groups}
        assert entries.pop('PreToolUse') == 'continue' and not any(entries.values()), entries
    on_failure()
    assert 'onFailure' not in (hooks / 'codex/hooks.json').read_text()
    old = json.loads(claude_settings.read_text())
    del old['hooks']['PreToolUse'][0]['hooks'][0]['onFailure']
    claude_settings.write_text(json.dumps(old))
    assert hook_reply(['agent-hooks', 'install', '--provider=claude', '--scope=remote', f'--dir={hook_dir}'])['changed']
    on_failure()
    reject_hook_duplicates()
    before = hook_state()
    for flag in ['--help', '-h']:
        for action in ['install', 'uninstall']:
            for extra in ['--provider=codex', f'--dir={hooks / "other"}', '--scope=remote']:
                run(['agent-hooks', action, '--provider=claude', '--scope=remote', f'--dir={hook_dir}', extra, flag], 0)
    assert hook_state() == before, 'hook help changed installed provider state'
    for provider in ['claude', 'codex']:
        options = [f'--provider={provider}', '--scope=remote', f'--dir={hook_dir}']
        assert not hook_reply(['agent-hooks', 'install', *options])['changed']
        outcome = hook_reply(['agent-hooks', 'uninstall', *options])
        assert outcome['action'] == 'uninstall' and outcome['changed']
        target = claude_settings if provider == 'claude' else hooks / 'codex/hooks.json'
        assert 'MARU_HOOK_V3' not in target.read_text()
    assert json.loads(claude_settings.read_text())['keep'] == 'sentinel'
    assert '# keep sentinel' in codex_config.read_text()
    assert 'MARU_HOOK_V3' not in codex_config.read_text()
    streams = root / 'stream-fixture'
    streams.mkdir()
    stream_dirs = [streams / 'first', streams / 'last']
    for directory in stream_dirs:
        directory.mkdir()
        stale = directory / 'a.ndjson'
        stale.write_text('claude\t{"tag":"stale"}\n')
        os.utime(stale, (0, 0))
    before = {str(p): (p.lstat().st_mode, p.read_bytes() if p.is_file() else None)
              for p in streams.rglob('*')}
    options = ['--stdio', f'--dir={stream_dirs[0]}', '--heartbeat-ms=0', '--resume=']
    extras = [f'--dir={stream_dirs[0]}', f'--dir={stream_dirs[1]}', '--heartbeat-ms=0',
              '--heartbeat-ms=00', '--heartbeat-ms=200', '--resume=', '--resume=a:0']
    for order in itertools.permutations(options):
        for extra in extras:
            p = run(['agent-events', *order, extra], 1)
            assert not p.stdout and 'may only be specified once' in p.stderr
    for first, last in [('--dir=', f'--dir={stream_dirs[0]}'), ('--dir=relative', f'--dir={stream_dirs[0]}'),
                        ('--resume=invalid', '--resume='), ('--heartbeat-ms=0', '--heartbeat-ms=4294967295')]:
        run(['agent-events', '--stdio', f'--dir={stream_dirs[0]}', first, last], 1)
    for flag in ['--help', '-h']:
        run(['agent-events', flag, *options, extras[1]], 0)
        p = run(['agent-events', *options, extras[1], flag], 1)
        assert not p.stdout
    # Internal duplicates must not emit hello or let startup cleanup delete stale logs.
    for spec in ['a:23,a:0', 'a:0,a:23', 'a:23,a:23', 'a:01,b:2,a:1',
                 'a:0,b:1,c:2,a:18446744073709551615']:
        for directory in [stream_dirs[0], streams / 'missing']:
            p = run(['agent-events', '--stdio', f'--dir={directory}', f'--resume={spec}'], 1)
            assert not p.stdout and 'one cursor per file name' in p.stderr
        for flag in ['--help', '-h']:
            p = run(['agent-events', '--stdio', f'--dir={stream_dirs[0]}', f'--resume={spec}', flag], 0)
            assert 'Each resume file name may only appear once' in p.stdout
    # Mixed resumes also reject duplicates within a profile before any cleanup.
    for spec in ['1:a:0,1:a:1',
                 '2:a:0:00112233445566778899aabbccddeeff,2:a:1:00112233445566778899aabbccddeeff']:
        p = run(['agent-events', '--stdio', f'--dir={streams}',
                 '--log-format=mixed', f'--resume={spec}'], 1)
        assert not p.stdout and 'one cursor per file name' in p.stderr
    after = {str(p): (p.lstat().st_mode, p.read_bytes() if p.is_file() else None)
             for p in streams.rglob('*')}
    assert before == after, 'rejected stream options started log cleanup'

    # A real bounded stream proves we did not merely disable startup to pass negatives.
    active = streams / 'active' / '--heartbeat-ms=0'
    active.mkdir(parents=True)
    first_line = b'claude\t{"tag":"first"}\n'
    second_line = b'claude\t{"tag":"second"}\n'
    (active / 'a.ndjson').write_bytes(first_line + second_line)

    def check_stream(extra, expected_tags, heartbeat):
        args = ['agent-events', '--stdio', f'--dir={active}', *extra]
        proc = subprocess.Popen([str(cli), *args], cwd=root, env=env, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        selector = selectors.DefaultSelector()
        output = bytearray()
        pending = bytearray()
        frames = []
        settled = None
        try:
            selector.register(proc.stdout, selectors.EVENT_READ)
            deadline = time.monotonic() + 15
            while time.monotonic() < deadline:
                now = time.monotonic()
                if settled is not None and now >= settled:
                    break
                wait_until = min(deadline, settled) if settled is not None else deadline
                for key, _ in selector.select(max(0, wait_until - now)):
                    chunk = os.read(key.fd, 65536)
                    assert chunk, 'stream closed before fixture stopped it'
                    output.extend(chunk)
                    pending.extend(chunk)
                    while b'\n' in pending:
                        line, _, remainder = pending.partition(b'\n')
                        pending[:] = remainder
                        frames.append(json.loads(line))
                tags = [json.loads(f['line'].split('\t', 1)[1])['tag'] for f in frames if 'line' in f]
                cursor = any(f.get('cur') == 'a' and f.get('at') == len(first_line + second_line) for f in frames)
                hb = any(f.get('hb') == 0 for f in frames)
                if frames and tags == expected_tags and (cursor or not expected_tags) and (hb or not heartbeat) and settled is None:
                    settled = time.monotonic() + 0.35
            assert frames and frames[0] == {'hello': 'maru-agent-events', 'v': 1}, frames
            assert tags == expected_tags and (cursor or not expected_tags), frames
            assert hb if heartbeat else not any('hb' in f for f in frames), frames
            assert settled is not None, frames
        finally:
            selector.close()
            controlled = proc.poll() is None
            if controlled:
                proc.terminate()
            try:
                tail, stderr = proc.communicate(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
                tail, stderr = proc.communicate(timeout=3)
            output.extend(tail)
            record(args, proc.returncode, bytes(output), stderr, fixture_terminated=controlled)
        assert controlled, 'normal stream exited on its own'

    check_stream([], ['first', 'second'], False)
    check_stream(['--stdio', '--heartbeat-ms=0', '--resume='], ['first', 'second'], False)
    check_stream(['--heartbeat-ms=200', f'--resume=a:{len(first_line)}'], ['second'], True)
    check_stream(['--heartbeat-ms=200', f'--resume=a:{len(first_line + second_line)}'], [], True)
    # A second independent file and a prefix name must keep their own byte cursors.
    (active / 'aa.ndjson').write_bytes(first_line + second_line)
    check_stream(['--resume=a:23,aa:47', '--heartbeat-ms=200'], ['second'], True)
    check_stream(['--resume=aa:47,a:23', '--heartbeat-ms=200'], ['second'], True)
    (active / 'aa.ndjson').unlink()
    large = active / 'large.ndjson'
    large.write_bytes(b'x' * (2 * 1024 * 1024))
    active_before = {p.name: p.read_bytes() for p in active.iterdir()}
    p = run(['agent-events', '--stdio', f'--dir={active}', '--resume=large:0,a:0,large:1'], 1)
    assert not p.stdout and 'one cursor per file name' in p.stderr
    assert active_before == {p.name: p.read_bytes() for p in active.iterdir()}, 'duplicate resume cleaned logs'
    large.unlink()
    verify_recovery(cli, root, env, record)
    incident_dir = root / 'cache/maru/incidents'
    maximum_limit = str((1 << (8 * struct.calcsize('P'))) - 1)

    def reject_incident_limits():
        for first in ['1', '20', '01', maximum_limit]:
            for second in ['1', '2', '20', '01', maximum_limit, '0', '', 'bad']:
                for args in [['--limit', first, '--limit', second],
                             ['--json', '--limit', first, '--json', '--limit', second]]:
                    p = run(['incidents', 'list', *args], 2)
                    assert not p.stdout and 'specify once' in p.stderr
                    assert 'no incident directory' not in p.stderr
        p = run(['incidents', 'list', '--limit', '1', '--limit'], 2)
        assert not p.stdout

    # Missing directory diagnostics would expose a caller that started I/O before rejection.
    reject_incident_limits()
    missing = run(['incidents', 'list', '--json'], 0)
    assert not missing.stdout and 'no incident directory' in missing.stderr
    incident_dir.mkdir(parents=True)
    assert 'no incident records' in run(['incidents', 'list'], 0).stdout
    assert not run(['incidents', 'list', '--json'], 0).stdout
    for index, blob in enumerate(INCIDENT_ENVELOPES, 1):
        path = incident_dir / f'item-{index}.incident'
        path.write_bytes(base64.b64decode(blob))
        # Deliberately reverse filesystem time: the sealed record time owns ordering.
        os.utime(path, (1000 - index, 1000 - index))
    (incident_dir / 'bad-size.incident').write_bytes(b'BROKEN')
    corrupt = bytearray(base64.b64decode(INCIDENT_ENVELOPES[0]))
    corrupt[-1] ^= 1
    (incident_dir / 'bad-digest.incident').write_bytes(corrupt)
    before = {p.name: (p.stat().st_mode, p.read_bytes()) for p in incident_dir.iterdir()}
    reject_incident_limits()
    for flag in ['--help', '-h']:
        run(['incidents', 'list', '--limit', '1', flag, '--limit', '2'], 0)
        p = run(['incidents', 'list', '--limit', '1', '--limit', '2', flag], 2)
        assert not p.stdout
    for flags, sequences in [([], [3, 2, 1]), (['--limit', '1'], [3]),
                             (['--limit', '2'], [3, 2]), (['--limit', '01'], [3]),
                             (['--limit', '20'], [3, 2, 1]), (['--limit', maximum_limit], [3, 2, 1]),
                             (['--json'], [3, 2, 1])]:
        p = run(['incidents', 'list', '--json', *flags], 0)
        rows = [json.loads(line) for line in p.stdout.splitlines()]
        assert [row['sequence'] for row in rows] == sequences, rows
    text = run(['incidents', 'list', '--limit', '2'], 0).stdout
    assert '2 record(s) shown of 3' in text and '2 file(s) rejected' in text, text
    for flags in [['--limit', '0'], ['--limit', str(int(maximum_limit) + 1)], ['--limit=1']]:
        p = run(['incidents', 'list', *flags], 2)
        assert not p.stdout
    after = {p.name: (p.stat().st_mode, p.read_bytes()) for p in incident_dir.iterdir()}
    assert before == after, 'incident queries changed artifact bytes or modes'

    control = root / 'cache/maru/control'
    control.mkdir(parents=True)
    listener = socket.socket(socket.AF_UNIX)
    listener.bind(str(control / 'fixture.sock'))
    listener.listen()
    listener.settimeout(10)
    # Help cannot connect to reachable control endpoints or modify persistent state.
    before = {str(p.relative_to(root)): p.read_bytes() for p in root.rglob('*') if p.is_file() and p != root / 'results.json'}
    rid = '0000000000000000000000000000aabb'
    for flag in ['--help', '-h']:
        for args in [[flag], ['terminfo', flag], ['control', flag], ['host', 'status', flag],
                     ['host', 'status', '--json', flag], ['runtime', 'list', flag],
                     ['runtime', 'get', flag], ['runtime', 'get', rid, '--json', flag],
                     ['runtime', 'end', flag], ['runtime', 'end', rid, '--yes', flag]]:
            assert 'usage:' in run(args, 0).stdout
    for args in [['--help', '--bad'], ['-h', 'extra'], ['terminfo', '--clear', '--help'], ['terminfo', '--help', '--refresh'],
                 ['control', '--stdio', '--help'], ['control', '--help', '--stdio'],
                 ['host', 'unknown', '--help'], ['host', 'status', '--bad', '--help'],
                 ['runtime', 'unknown', '--help'], ['runtime', 'get', 'bad', '--help'],
                 ['runtime', 'end', 'bad', '--help'],
                 ['runtime', 'end', rid, '--yes', '--yes', '--help']]:
        run(args, 2 if args[0] in ['host', 'runtime'] else 1)
    after = {str(p.relative_to(root)): p.read_bytes() for p in root.rglob('*') if p.is_file() and p != root / 'results.json'}
    assert before == after, 'help or rejected arguments changed filesystem state'
    target_verbs = [
        ['navigate', 'https://example.invalid/'], ['get-url'], ['exec', '1+1'],
        ['get-cookies'], ['set-cookie', '--name', 'n', '--value', 'v'],
        ['delete-cookie', '--name', 'n'], ['get-local-storage', '--key', 'k'],
        ['set-local-storage', '--key', 'k', '--value', 'v'],
        ['remove-local-storage', '--key', 'k'], ['clear-storage'],
        ['click', '--ref', 'e1'], ['type', '--ref', 'e1', '--text', 't'],
        ['scroll', '--ref', 'e1'], ['wait', '--load'], ['snapshot'], ['console'],
        ['screenshot', '--out', 'preserved.png'],
    ]
    sentinel = root / 'preserved.png'
    sentinel.write_bytes(b'KEEP SCREENSHOT OUTPUT')
    for verb in target_verbs:
        for first in [['--surface', '1'], ['--surface=1']]:
            for second in [['--surface', '1'], ['--surface', '2'], ['--surface=1'], ['--surface=2']]:
                p = run(['browser', verb[0], *first, *verb[1:], *second], 1)
                assert '--surface may only be specified once' in p.stderr
                assert sentinel.read_bytes() == b'KEEP SCREENSHOT OUTPUT'
    for first in [['--window', '1'], ['--window=1'], ['--window', '0'], ['--window=0']]:
        for second in [['--window', '1'], ['--window=1'], ['--window', '2'], ['--window=2'], ['--window=0'], ['--window=01']]:
            p = run(['sessions', 'list', *first, *second], 1)
            assert '--window may only be specified once' in p.stderr
    for namespace in [['editor', 'lsp'], ['lsp']]:
        for verb in ['revoke', 'forget']:
            for first in [['--volume', 'a'], ['--volume=A'], ['--volume', '0'], ['--volume=0']]:
                for second in [['--volume', 'a'], ['--volume=A'], ['--volume', 'b'], ['--volume=b'], ['--volume=0'], ['--volume=0a']]:
                    p = run([*namespace, 'trust', verb, '/fixture/repository', *first, *second], 1)
                    assert '--volume may only be specified once' in p.stderr
    # M4·M8 (2026-11-16): a command's own --help, an unknown command and a named bad option are all answered before the
    # socket (the endpoint below must still see no connection). A parse error prints that command's few help lines, not
    # the whole 9 KB help; an unknown word with --help fails instead of printing the global help with exit 0.
    p = run(['browser', 'open', '--help'], 0)
    assert p.stdout.startswith('  open ') and 'maru browser --help' in p.stdout and len(p.stdout) < 1024 and not p.stderr, records[-1]
    p = run(['browser', 'nosuchcmd', '--help'], 1)
    assert "unknown subcommand 'nosuchcmd'" in p.stderr and ' open ' in p.stderr and not p.stdout, records[-1]
    p = run(['browser', 'click', '--surface', '1', '--selector', 'a', '--valeu', 'x'], 1)
    assert p.stderr.startswith("maru browser click: unknown option '--valeu'\n  click ") and len(p.stderr) < 2048, records[-1]
    p = run(['browser', 'snapshot', '--surface', '1', '--interactive', 'yes'], 1)
    assert "too many arguments: 'yes' was not expected" in p.stderr, records[-1]
    # An option left without its value names that option (before: "the option needs a value" on a line with several).
    p = run(['browser', 'click', '--surface', '1', '--selector'], 1)
    assert p.stderr.startswith("maru browser click: option '--selector' needs a value\n  click "), records[-1]
    # A hidden character in an echoed word is shown, not dropped: dropping it made '--sel<ZWSP>ector' read as '--selector'.
    p = run(['browser', 'click', '--surface', '1', '--sel\u200bector', 'a'], 1)
    assert p.stderr.startswith("maru browser click: unknown option '--sel<U+200B>ector'\n"), records[-1]
    # M5: a screenshot without --out is refused before the socket (PNG bytes never reach stdout — an agent's shell
    # output is a pipe, so a terminal-only check would not protect it).
    p = run(['browser', 'screenshot', '--surface', '1'], 1)
    assert p.stderr.startswith('maru browser screenshot: needs --out <file>') and '$TMPDIR/shot-1.png' in p.stderr, records[-1]
    assert not p.stdout and p.stderr.count('\n') == 1, records[-1]
    p = run(['browser', '--help'], 0)
    assert p.stdout.count('\n  open ') == 1 and len(p.stdout) > 8192, 'the global help keeps every command line'
    # `--out` refusals are judged before the socket too: a reachable endpoint must see no connection.
    out_keep = root / 'out-fixture' / 'keep.json'
    for verb in [['exec', '--surface', '1', '--out', 'keep.json', '1'], ['screenshot', '--surface', '1', '--out', 'keep.json'],
                 ['network-request', '--surface', '1', '--req', '7', '--out', '.hidden'], ['trace', 'stop', '--surface', '1', '--out', '/maru-out-x']]:
        p = run(['browser', *verb], 1, cwd=root / 'out-fixture')
        assert 'cannot write the output file' in p.stderr, records[-1]
    assert out_keep.read_text() == 'KEEP OUT\n'
    # A reachable endpoint exists: rejection must happen before even auth is sent.
    listener.settimeout(0.05)
    try:
        connection, _ = listener.accept()
    except socket.timeout:
        pass
    else:
        connection.close()
        raise AssertionError('duplicate target invocation connected to the endpoint')
    listener.settimeout(10)
    plans = []
    for args, result in [(['sessions', 'list'], []), (['browser', 'get-url', '--surface', '1'], {'url': 'https://example.invalid/'}), (['browser', 'navigate', '--surface', '1', 'https://example.invalid/'], {'ok': True}), (['editor', 'lsp', 'trust', 'list'], {'decisions': []})]:
        for kind in ['success', 'error', 'malformed', 'wrong-envelope']:
            plans.append((args, kind, result))
    selector_positive = []
    for option, value in [(['--window', '2'], 2), (['--window=0'], 0), (['--window=01'], 1)]:
        args = ['sessions', 'list', *option]
        plans.append((args, 'success', []))
        selector_positive.append((args, 'sessions.list', {'window': value}))
    for namespace in [['editor', 'lsp'], ['lsp']]:
        for verb in ['revoke', 'forget']:
            for option, value in [(['--volume', 'A'], 'a'), (['--volume=0'], '0'), (['--volume=0a'], 'a')]:
                args = [*namespace, 'trust', verb, '/fixture/repository', *option]
                plans.append((args, 'success', {'changed': True, 'saved': True, 'previous': 'allow'}))
                selector_positive.append((args, 'lsp.trust.' + verb, {'path': '/fixture/repository', 'volume': value}))
    for namespace in [['editor', 'lsp'], ['lsp']]:
        for verb in ['revoke', 'forget']:
            args = [*namespace, 'trust', verb, '/fixture/repository']
            plans.append((args, 'success', {'changed': True, 'saved': True, 'previous': 'allow'}))
            selector_positive.append((args, 'lsp.trust.' + verb, {'path': '/fixture/repository'}))
    wire_seen = []
    # Empty wrapped results are successful, not protocol failures.
    plans += [(['browser', 'snapshot', '--surface', '1'], 'success', {'snapshot': {'tree': []}}), (['browser', 'console', '--surface', '1'], 'success', {'console': []})]
    # `--out` through the fake endpoint: the whole body lands as a new 0600 file; a server error or a short body leaves no file
    # (and no temporary file) behind.
    out_nr = root / 'nr'
    out_nr.mkdir()
    out_args = ['browser', 'network-request', '--surface', '1', '--req', '7', '--out']
    plans += [(out_args + ['nr/body.json'], 'success', {'body_state': 'captured', 'body_size': 5, 'body_encoding': 'utf-8', 'body': 'hello'}),
              (out_args + ['nr/err.json'], 'error', None),
              (out_args + ['nr/short.json'], 'short', {'body_state': 'captured', 'body_size': 9, 'body_encoding': 'utf-8', 'body': 'hello'})]
    errors = []

    def serve():
        try:
            for _, kind, result in plans:
                conn, _ = listener.accept()
                with conn:
                    conn.settimeout(10)
                    f = conn.makefile('rb')
                    auth = json.loads(f.readline())
                    req = json.loads(f.readline())
                    wire_seen.append((auth, req))
                    if kind == 'malformed':
                        wire = 'invalid-json'
                    elif kind == 'wrong-envelope':
                        wire = json.dumps({'jsonrpc': '2.0', 'method': 'fixture.notification'})
                    elif kind == 'error':
                        wire = json.dumps({'jsonrpc': '2.0', 'id': req['id'], 'error': {'code': -32601, 'message': 'fixture error'}})
                    else:
                        wire = json.dumps({'jsonrpc': '2.0', 'id': req['id'], 'result': result})
                    conn.sendall((wire + '\n').encode())
                    f.close()
        except Exception as exc:
            errors.append(repr(exc))
        finally:
            listener.close()

    thread = threading.Thread(target=serve, daemon=True)
    thread.start()
    for args, kind, _ in plans:
        run(args, 0 if kind == 'success' else 1)
        for positive_args, method, params in selector_positive:
            if args == positive_args:
                auth, req = wire_seen[-1]
                assert req['method'] == method and req['params'] == params, req
                if method.startswith('lsp.'):
                    assert auth['params'] == {}, auth
    thread.join(timeout=10)
    assert not thread.is_alive() and not errors, errors
    assert sorted(os.listdir(out_nr)) == ['body.json'], os.listdir(out_nr)
    assert (out_nr / 'body.json').read_bytes() == b'hello'
    assert (out_nr / 'body.json').stat().st_mode & 0o777 == 0o600
    check_scripted_endpoint(cli, root, env, control, run, record)
    (root / 'results.json').write_text(json.dumps(records, indent=2) + '\n')
    return len(records)


def tiny_png(width=4, height=3):
    """A valid RGB PNG (the CLI checks the IHDR size against the final frame)."""
    raw = b''.join(b'\x00' + b'\xff\x00\x00' * width for _ in range(height))

    def chunk(kind, data):
        return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data) & 0xffffffff)
    return (b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', width, height, 8, 2, 0, 0, 0))
            + chunk(b'IDAT', zlib.compress(raw)) + chunk(b'IEND', b''))


def serve_script(sock, script, errors):
    """Bind `sock` and answer one connection per item: each item maps the request to the frames sent back."""
    listener = socket.socket(socket.AF_UNIX)
    listener.bind(str(sock))
    listener.listen()
    listener.settimeout(10)

    def serve():
        try:
            for frames in script:
                conn, _ = listener.accept()
                with conn:
                    conn.settimeout(10)
                    f = conn.makefile('rb')
                    json.loads(f.readline())  # auth
                    req = json.loads(f.readline())
                    conn.sendall(''.join(json.dumps(frame) + '\n' for frame in frames(req)).encode())
                    f.close()
        except Exception as exc:
            errors.append(repr(exc))
        finally:
            listener.close()
            sock.unlink()

    thread = threading.Thread(target=serve, daemon=True)
    thread.start()
    return thread


def check_scripted_endpoint(cli, root, env, control, run, record):
    """Answers that need an app, scripted through the endpoint: `maru mcp`'s screenshot image (M5) and which -32002 gets a hint (M7)."""
    sock = control / 'fixture.sock'
    sock.unlink(missing_ok=True)  # the earlier endpoint closed but left its file behind
    png = tiny_png()

    def shot(req):
        return [{'jsonrpc': '2.0', 'method': 'browser.screenshotChunk',
                 'params': {'capture_id': 1, 'seq': 0, 'encoding': 'base64', 'data': base64.b64encode(png).decode()}},
                {'jsonrpc': '2.0', 'id': req['id'],
                 'result': {'capture_id': 1, 'seq_total': 1, 'bytes': len(png), 'width': 4, 'height': 3, 'format': 'png'}}]
    errors = []
    thread = serve_script(sock, [shot], errors)
    # M5: the one-shot CLI refuses a screenshot without --out (checked before the socket, above), but `maru mcp` runs the
    # same runner in-process and must still return the capture as an image result.
    lines = [json.dumps({'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {'protocolVersion': '2025-06-18'}}),
             json.dumps({'jsonrpc': '2.0', 'id': 2, 'method': 'tools/call', 'params': {'name': 'browser_screenshot', 'arguments': {'surface': 1}}})]
    p = subprocess.run([str(cli), 'mcp'], cwd=root, env=env, input='\n'.join(lines) + '\n', capture_output=True, text=True, timeout=15)
    record(['mcp', '<browser_screenshot through the endpoint>'], p.returncode, p.stdout, p.stderr)
    thread.join(timeout=10)
    assert not thread.is_alive() and not errors, errors
    answer = json.loads(p.stdout.splitlines()[1])
    content = answer['result']['content'][0]
    assert not answer['result']['isError'] and content['type'] == 'image' and base64.b64decode(content['data']) == png, answer

    # M7: a -32002 that names its reason (data.reason) gets no pane hint — the server already said why, and that rejection only
    # comes after the pane check. Only the uniform rejection (no data, the default message) gets the fixed two-way hint;
    # the CLI and `maru mcp` render through the same code.
    def refusal(message, reason=None):
        def frames(req):
            error = {'code': -32002, 'message': message}
            if reason:
                error['data'] = {'reason': reason}
            return [{'jsonrpc': '2.0', 'id': req['id'], 'error': error}]
        return frames
    reasoned = "recording response bodies needs this tab's network permission first — run maru browser network on this tab"
    hint = 'hint: maru does not say why it refused'
    errors = []
    thread = serve_script(sock, [refusal(reasoned, 'needs_network_permission'), refusal('Unauthorized'),
                                 refusal(reasoned, 'needs_network_permission'), refusal('Unauthorized')], errors)
    p = run(['browser', 'network-record', '--surface', '1', '--on'], 1)
    assert reasoned in p.stdout and 'hint:' not in p.stdout + p.stderr, (p.returncode, p.stdout, p.stderr)
    p = run(['browser', 'get-url', '--surface', '1'], 1)
    assert 'error: Unauthorized (-32002)' in p.stdout and hint in p.stdout and 'tmux inside the pane' in p.stdout and 'permission' not in p.stdout, (p.returncode, p.stdout, p.stderr)
    lines = [json.dumps({'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {'protocolVersion': '2025-06-18'}}),
             json.dumps({'jsonrpc': '2.0', 'id': 2, 'method': 'tools/call', 'params': {'name': 'browser_network_record', 'arguments': {'surface': 1, 'on': True}}}),
             json.dumps({'jsonrpc': '2.0', 'id': 3, 'method': 'tools/call', 'params': {'name': 'browser_get_url', 'arguments': {'surface': 1}}})]
    p = subprocess.run([str(cli), 'mcp'], cwd=root, env=env, input='\n'.join(lines) + '\n', capture_output=True, text=True, timeout=15)
    record(['mcp', '<-32002 with and without a reason>'], p.returncode, p.stdout, p.stderr)
    thread.join(timeout=10)
    assert not thread.is_alive() and not errors, errors
    with_reason, uniform = [json.loads(line)['result'] for line in p.stdout.splitlines()[1:]]
    assert with_reason['isError'] and reasoned in with_reason['content'][0]['text'] and 'hint:' not in with_reason['content'][0]['text'], with_reason
    assert uniform['isError'] and hint in uniform['content'][0]['text'], uniform


def check_out_preflight(cli, root, home, env, run, record):
    """`maru browser … --out` (2026-11-15): a new file only, under the current folder or the temp folder, never through a
    hidden name. These run with no app at all — the refusal must not depend on a running instance, so it has to happen
    before the CLI looks for the control socket (a passing path ends in 'no running maru instance found' instead)."""
    fixture = root / 'out-fixture'
    fixture.mkdir()
    (fixture / '.git').mkdir()
    (fixture / 'sub').mkdir()
    (fixture / 'keep.json').write_text('KEEP OUT\n')
    (fixture / 'dangling').symlink_to('nowhere')
    (home / 'Library' / 'LaunchAgents').mkdir(parents=True)
    # A case-sensitive file system (Linux CI) has no `LIBRARY` unless it is made — the refusal would then be 'directory does
    # not exist' before the hidden-part check. On APFS it is the same folder and already there.
    (home / 'LIBRARY' / 'LaunchAgents').mkdir(parents=True, exist_ok=True)

    def state():
        snap = {}
        for base in [fixture, home]:
            for p in [base, *base.rglob('*')]:
                st = p.lstat()
                snap[str(p)] = (st.st_mode, os.readlink(p) if p.is_symlink() else p.read_bytes() if p.is_file() else None)
        return snap

    def with_out(verb, path):
        # exec takes its expression last; the others take --out anywhere.
        return ['browser', verb[0], *verb[1:-1], '--out', path, verb[-1]] if verb[0] == 'exec' else ['browser', *verb, '--out', path]

    verbs = [['exec', '--surface', '1', '1'], ['screenshot', '--surface', '1'], ['network-request', '--surface', '1', '--req', '7'],
             ['trace', 'stop', '--surface', '1'], ['trace', '--surface', '1', '--duration', '1s']]
    refusals = [('keep.json', 'already exists'), ('dangling', 'symbolic link'), ('sub', 'is a directory'), ('sub/', 'is a directory'),
                ('.zshrc', 'hidden part'), ('.git/x', 'hidden part'), ('sub/.envrc', 'hidden part'),
                (str(home / '.zshenv'), 'hidden part'), (str(home / 'Library/LaunchAgents/x.plist'), 'hidden part'),
                (str(home / 'LIBRARY/LaunchAgents/x.plist'), 'hidden part'),
                ('/usr/bin/maru-out-x', 'current folder or the temp folder'), ('/maru-out-x', 'current folder or the temp folder'),
                ('missing/x', 'directory does not exist')]
    before = state()
    for verb in verbs:
        for path, reason in refusals:
            if verb[0] == 'network-request' and reason == 'current folder or the temp folder':
                reason = 'only under the temp folder'  # network-request's body goes to the temp folder only
            p = run(with_out(verb, path), 1, cwd=fixture)
            assert reason in p.stderr and 'no running maru instance' not in p.stderr and not p.stdout, (path, p.stderr)
    # From the home folder: dotfiles and ~/Library stay closed, a visible name passes the check.
    for path, reason in [('.zshrc', 'hidden part'), ('Library/LaunchAgents/y.plist', 'hidden part')]:
        p = run(with_out(verbs[1], path), 1, cwd=home)
        assert reason in p.stderr, (path, p.stderr)
    # Passing paths reach the socket lookup (no app here) and create nothing.
    for path, cwd in [('sub/new.png', fixture), ('shot.png', home), (str(fixture / 'sub' / 'abs.png'), fixture)]:
        p = run(with_out(verbs[1], path), 1, cwd=cwd)
        assert 'no running maru instance found' in p.stderr, (path, p.stderr)
    # network-request --out is temp-folder only (user decision 2026-11-15: the body is the server's bytes). /usr/bin is a
    # usable current folder but not a temp root, so the current folder cannot hide behind /tmp here; screenshot still passes.
    p = run(['browser', 'network-request', '--surface', '1', '--req', '7', '--out', 'maru-out-x'], 1, cwd='/usr/bin')
    assert 'only under the temp folder' in p.stderr and '$TMPDIR' in p.stderr and p.stderr.count('\n') == 1, p.stderr
    p = run(with_out(verbs[1], 'maru-out-x'), 1, cwd='/usr/bin')
    assert 'no running maru instance found' in p.stderr, p.stderr
    p = run(['browser', 'network-request', '--surface', '1', '--req', '7', '--out', str(fixture / 'sub' / 'body.bin')], 1, cwd='/usr/bin')
    assert 'no running maru instance found' in p.stderr, p.stderr  # an absolute path under /tmp is fine
    # `maru mcp` passes `out`/`file_path` to the same runner in-process.
    calls = [{'name': 'browser_network_request', 'arguments': {'surface': 1, 'req': 7, 'out': '.zshrc'}},
             {'name': 'browser_trace_stop', 'arguments': {'surface': 1, 'file_path': str(home / 'Library/LaunchAgents/x.plist')}},
             {'name': 'browser_trace_stop', 'arguments': {'surface': 1, 'file_path': '/maru-out-x.json.gz'}}]
    lines = [json.dumps({'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {'protocolVersion': '2025-06-18'}})]
    lines += [json.dumps({'jsonrpc': '2.0', 'id': i + 2, 'method': 'tools/call', 'params': c}) for i, c in enumerate(calls)]
    p = subprocess.run([str(cli), 'mcp'], cwd=fixture, env=env, input='\n'.join(lines) + '\n', capture_output=True, text=True, timeout=15)
    record(['mcp', '<out refusals>'], p.returncode, p.stdout, p.stderr)
    answers = [json.loads(line) for line in p.stdout.splitlines()][1:]
    assert len(answers) == 3, p.stdout
    for answer, reason in zip(answers, ['hidden part', 'hidden part', 'current folder or the temp folder']):
        assert answer['result']['isError'] and reason in answer['result']['content'][0]['text'], answer
    p = subprocess.run([str(cli), 'mcp'], cwd='/usr/bin', env=env, capture_output=True, text=True, timeout=15,
                       input=lines[0] + '\n' + json.dumps({'jsonrpc': '2.0', 'id': 9, 'method': 'tools/call', 'params': {
                           'name': 'browser_network_request', 'arguments': {'surface': 1, 'req': 7, 'out': 'maru-out-x'}}}) + '\n')
    record(['mcp', '<network-request out in cwd>'], p.returncode, p.stdout, p.stderr)
    answer = json.loads(p.stdout.splitlines()[1])
    assert answer['result']['isError'] and 'only under the temp folder' in answer['result']['content'][0]['text'], answer
    assert state() == before, 'a refused or unanswered --out changed files'


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--cli', type=Path, default=Path('zig-out/bin/maru'))
    parser.add_argument('--repeat', type=int, default=1)
    parser.add_argument('--output-dir', type=Path)
    opts = parser.parse_args()
    if opts.repeat < 1:
        parser.error('--repeat must be at least 1')
    if opts.output_dir:
        opts.output_dir.mkdir(parents=True, exist_ok=True)
    cli = opts.cli.resolve(strict=True)
    for index in range(opts.repeat):
        root = Path(tempfile.mkdtemp(prefix='maru-cli-failure-', dir='/tmp'))
        try:
            count = verify(cli, root)
        finally:
            # Keep AF_UNIX endpoints in short /tmp paths, independent of CI checkout length.
            if opts.output_dir and (root / 'results.json').exists():
                shutil.copy2(root / 'results.json', opts.output_dir / f'{root.name}.json')
        print(f'iteration {index + 1}: {count} process checks passed; evidence: {root}', flush=True)


if __name__ == '__main__':
    main()
