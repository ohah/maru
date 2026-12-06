#!/usr/bin/env python3
"""Opt-in mixed multi-hub AppKit soak with deterministic external CLI providers.

One persistent host retains two independent hubs while tasks are queued, cancelled,
retried, moved between windows and restored. No model API or user profile is used.
"""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import time


def lifecycle():
    path = Path(__file__).with_name('test-agent-hub-lifecycle-app.py')
    if not path.exists():
        path = Path(__file__).with_name('lifecycle.py')
    spec = importlib.util.spec_from_file_location('hub_lifecycle', path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


base = lifecycle()


def provider(root, cli, kind, argv):
    task = int(os.environ['MARU_HUB_TASK'])
    mcp = base.helper(root).MCP(cli, root, dict(os.environ))
    hub = 'unknown'
    try:
        hub = mcp.call('hub_status', {})['hub_id']
        work = root / 'providers' / hub / str(task)
        work.mkdir(parents=True, exist_ok=True)
        base.publish_json(work / 'process.json', dict(pid=os.getpid(), task=task, hub=hub, kind=kind))
        if task == 0:
            sequence = 1
            while True:
                request = work / f'submit-{sequence}.json'
                if request.exists():
                    ids = [mcp.call('hub_submit', item)['id'] for item in json.loads(request.read_text())]
                    base.publish_json(work / f'submitted-{sequence}.json', ids)
                    sequence += 1
                time.sleep(.05)
        detail = mcp.call('hub_task', dict(id=task))
        assert detail['targets'] and not detail['waiting_for_targets'], detail
        target = detail['targets'][0]
        marker = f'MARU_STABILITY_{hub[:8]}_{task}'
        mcp.call('session_send_text', dict(id=target, text=f"printf '%s\\n' {marker}\r"))
        capture = base.wait(lambda: (v if marker in [line.strip() for line in v.get('text', '').splitlines()] else None)
                            if (v := mcp.call('session_capture', dict(id=target))) else None)
        base.publish_json(work / 'ready.json', dict(target=target, capture=capture))
        base.wait((work / 'report').exists, 180)
        mcp.call('hub_complete', dict(id=task, succeeded=True, result=marker))
        (work / 'reported').touch()
        base.wait((work / 'exit').exists, 180)
    except Exception as exc:
        base.publish_json(root / f'provider-error-{hub}-{task}.json', dict(error=repr(exc)))
        raise
    finally:
        mcp.close()


def exercise(root, runtime, d, panes, args, app, launch):
    def checked_wait(predicate, seconds=30):
        def probe():
            errors = list(root.glob('provider-error-*.json'))
            assert not errors, [(p.name, p.read_text()) for p in errors]
            return predicate()
        return base.wait(probe, seconds)

    def call(hub, *command):
        return d.ask('hub', *command, '--window', owners[hub], '--hub', hub)

    def task(hub, identity):
        return call(hub, 'task', identity)

    def work(hub, identity):
        return root / 'providers' / hub / str(identity)

    def ready(hub, identity):
        try:
            return checked_wait((work(hub, identity) / 'ready.json').exists)
        except TimeoutError:
            base.publish_json(root / f'waiting-{hub}-{identity}.json', dict(
                task=task(hub, identity), hubs={h: call(h, 'status') for h in owners},
                panes=d.ask('panes', 'list')))
            raise

    def settled(hub, identity, expected):
        def probe():
            value = task(hub, identity)
            return value if value['settled'] and value['status'] == expected else None
        return checked_wait(probe)

    def process_gone(hub, identity):
        record = json.loads((work(hub, identity) / 'process.json').read_text())
        checked_wait(lambda: subprocess.run(['ps', '-p', str(record['pid']), '-o', 'pid='],
                                           capture_output=True).returncode != 0)

    def finish(hub, identity):
        (work(hub, identity) / 'report').touch()
        checked_wait((work(hub, identity) / 'reported').exists)
        value = task(hub, identity)
        assert value['status'] == 'succeeded' and not value['settled'], value
        (work(hub, identity) / 'exit').touch()
        settled(hub, identity, 'succeeded')
        process_gone(hub, identity)

    first = panes[0]['window']
    second = d.ask('window', 'new')['window']
    owners, targets, sequences, histories, retained = {}, {}, {}, {}, {}
    for index, window in enumerate([first, second]):
        surface = next(p['surface'] for p in d.ask('panes', 'list') if p['window'] == window)
        other = d.ask('pane', 'split', surface, '--direction=horizontal')['id']
        d.ask('hub', 'configure', '--window', window, '--concurrency=2')
        state = d.ask('hub', 'start', 'controller', '--window', window,
                      '--provider', 'claude' if index == 0 else 'codex')
        hub = state['hub_id']
        owners[hub], targets[hub], sequences[hub], histories[hub] = window, [surface, other], 1, []
        retained[hub] = []
        checked_wait((work(hub, 0) / 'process.json').exists)
    hubs = list(owners)
    assert len(set(hubs)) == 2
    controllers = {h: json.loads((work(h, 0) / 'process.json').read_text()) for h in hubs}
    started = time.monotonic()
    cycles = []
    for cycle in range(args.cycles):
        batches = {}
        for hub in hubs:
            sequence = sequences[hub]
            requests = [dict(key=f'cycle-{cycle}-{i}', title=f'Cycle {cycle} lane {i}',
                             prompt='Write the unique isolated fixture marker only.', targets=[targets[hub][i % 2]])
                        for i in range(3)]
            base.publish_json(work(hub, 0) / f'submit-{sequence}.json', requests)
            result = work(hub, 0) / f'submitted-{sequence}.json'
            checked_wait(result.exists)
            batches[hub] = json.loads(result.read_text())
            histories[hub].extend(batches[hub])
            retained[hub].extend(batches[hub])
            sequences[hub] += 1
            for identity in batches[hub][:2]:
                ready(hub, identity)
            assert task(hub, batches[hub][2])['status'] == 'queued'

        # Move a live controller into a window already owning the other hub.
        moving = hubs[cycle % 2]
        destination = second if owners[moving] == first else first
        status = call(moving, 'status')
        source = owners[moving]
        location = next(p for p in d.ask('panes', 'list')
                        if any(s['id'] == status['controller']['surface'] for s in p['surfaces']))
        d.ask('workspace', 'move', source, '--index', location['workspace'], '--destination', destination)
        owners[moving] = destination
        assert call(moving, 'status')['hub_id'] == moving

        if (cycle + 1) % args.restart_every == 0:
            before = {h: call(h, 'status') for h in hubs}
            for name in ['resize-capture-ready', 'resize.ppm']:
                (root / name).unlink(missing_ok=True)
            d.ask('app', 'send-keys', owners[hubs[0]], 'D-q', 'Enter', ok=False)
            app.wait(timeout=75)
            app = launch(f'restored-{cycle}')
            def restored():
                try:
                    inventory = {}
                    for window in d.ask('windows', 'list')['windows']:
                        for entry in d.ask('hub', 'list', '--window', window['window'])['hubs']:
                            inventory[entry['id']] = window['window']
                    if not set(hubs) <= inventory.keys():
                        return False
                    owners.update({h: inventory[h] for h in hubs})
                    return all(not call(h, 'status')['recovering'] for h in hubs)
                except (AssertionError, TimeoutError):
                    return False
            checked_wait(restored, 60)
            restored_panes = d.ask('panes', 'list')
            if any(p['overlay_open'] for p in restored_panes):
                base.publish_json(root / f'restore-overlay-{cycle}.json', restored_panes)
                if args.screenshot:
                    (root / 'resize-capture-ready').touch()
                    checked_wait(lambda: base.helper(root).ppm_is_complete(root / 'resize.ppm'))
                    subprocess.run(['/usr/bin/sips', '-s', 'format', 'png', str(root / 'resize.ppm'), '--out', str(root / f'restore-overlay-{cycle}.png')], check=True, capture_output=True)
                assert args.ack_restore_info, 'restore notice requires explicit fixture acknowledgement; see capture'
                assert all(p['input_focus'] == 'notice' for p in restored_panes if p['overlay_open'])
                # Finished fixture workers leave ended slots. The layout-restored
                # information notice intentionally pauses spawning until dismissed.
                # Escape dismisses it; never accept a destructive confirmation.
                for window in sorted({p['window'] for p in restored_panes if p['overlay_open']}):
                    d.ask('app', 'send-keys', window, 'Escape')
                assert not any(p['overlay_open'] for p in d.ask('panes', 'list'))
            windows = sorted({p['window'] for p in d.ask('panes', 'list')})
            assert len(windows) == 2, windows
            first, second = windows
            for hub in hubs:
                state = call(hub, 'status')
                assert [(t['id'], t['status']) for t in state['tasks']] == [(t['id'], t['status']) for t in before[hub]['tasks']]
                assert json.loads((work(hub, 0) / 'process.json').read_text()) == controllers[hub]
                targets[hub] = [task(hub, identity)['targets'][0] for identity in batches[hub][:2]]

        record = dict(cycle=cycle, owners=dict(owners), outcomes={})
        for hub in hubs:
            running, succeeded, queued = batches[hub]
            call(hub, 'cancel', queued)
            settled(hub, queued, 'cancelled')
            assert not (work(hub, queued) / 'process.json').exists()
            call(hub, 'cancel', running)
            settled(hub, running, 'cancelled')
            process_gone(hub, running)
            retry = call(hub, 'retry', running, '--key', f'retry-{cycle}')['id']
            histories[hub].append(retry)
            retained[hub].append(retry)
            ready(hub, retry)
            finish(hub, succeeded)
            finish(hub, retry)
            record['outcomes'][hub] = [task(hub, identity) for identity in [running, succeeded, queued, retry]]
            assert call(hub, 'status')['active_workers'] == 0
            assert [t['id'] for t in call(hub, 'status')['tasks']] == retained[hub]
            # Exercise the bounded live queue and its persistent history rather
            # than filling the documented 64-task cap during a long run.
            for identity in retained[hub][:-32]:
                expected = task(hub, identity)['status']
                call(hub, 'forget', identity)
                archived = task(hub, identity)
                assert archived['id'] == identity and archived['status'] == expected and archived['settled']
            retained[hub] = retained[hub][-32:]
        cycles.append(record)
        base.publish_json(root / 'cycles.json', cycles)
        if args.cycle_delay:
            time.sleep(args.cycle_delay)
    result = dict(passed=True, cycles=args.cycles, hubs=hubs, task_count=sum(map(len, histories.values())),
                  seconds=time.monotonic() - started, controllers=controllers, owners=owners)
    base.publish_json(root / 'result.json', result)
    print(json.dumps(result))


if __name__ == '__main__':
    if len(sys.argv) > 1 and sys.argv[1] == '--pane':
        base.pane(Path(sys.argv[2]), sys.argv[3])
    elif len(sys.argv) > 1 and sys.argv[1] == '--run-provider':
        provider(Path(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5:])
    else:
        parser = argparse.ArgumentParser(description=__doc__)
        for name in ['app', 'cli', 'output']:
            parser.add_argument('--' + name, required=True)
        parser.add_argument('--cycles', type=int, default=20)
        parser.add_argument('--restart-every', type=int, default=3)
        parser.add_argument('--screenshot', action='store_true')
        parser.add_argument('--ack-restore-info', action='store_true')
        parser.add_argument('--cycle-delay', type=float, default=0)
        args = parser.parse_args()
        assert 1 <= args.cycles <= 100 and 1 <= args.restart_every <= args.cycles
        assert 0 <= args.cycle_delay <= 30
        args.scenario = 'mixed-stability'
        args.resize_stress = args.screenshot
        base.run(args, exercise=exercise, driver_file=__file__)
