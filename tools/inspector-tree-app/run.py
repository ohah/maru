#!/usr/bin/env python3
"""Real published dock trees -> native inspector clicks -> CLI and Metal evidence."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import signal
import subprocess
import tempfile
import time
# HOME 보다 먼저 읽혀 격리 HOME 을 앞지르는 환경변수 — 물려받으면 시험 앱이 사용자의 진짜 훅(`CLAUDE_CONFIG_DIR`·`CODEX_HOME`)·
# 캐시·설정(`XDG_*`·`MARU_CONFIG`)에 쓴다. 앱을 띄우는 대본들의 `unset` 줄·build.zig `home_overriding_env` 와 같은 목록이다.
HOME_OVERRIDING_ENV = ('CLAUDE_CONFIG_DIR', 'CODEX_HOME', 'XDG_CACHE_HOME', 'XDG_CONFIG_HOME',
                       'XDG_DATA_HOME', 'XDG_STATE_HOME', 'MARU_CONFIG', 'MARU_PANE_ID')


def identity(node):
    if node is None:
        return None
    generation = node['generation'] if node['source'] in ('file_tree', 'scm', 'agent_sessions', 'pane_divider') else 0
    return node['source'], node['id'], generation


def dock_root(tree, source):
    return next((i for i, v in enumerate(tree) if v['depth'] == 0 and v['key']['source'] == source), None)


def branch_of(tree, key):
    return next((v for v in tree if identity(v['node']) == key), {'expanded': None})


def shape(tree):
    return [[v['key']['source'], v['depth']] for v in tree]


def scroll_plan(tree, source, visible):
    """Visible row of each target, given the panel shows `visible` rows and the product clamps the
    scroll to `min(offset, rows - visible)` (inspector panel `prepare`). Roots before the dock root
    are collapsed one by one, pressing Down once after each, so the dock root ends up as tree row
    `lead`; a short (top/bottom) panel then shows it near the top, a tall one where it is. A root
    without children (e.g. a dock header publishing no controls) has nothing to fold: `None`."""
    starts = [i for i, v in enumerate(tree) if v['depth'] == 0]
    sizes = [b - a for a, b in zip(starts, starts[1:] + [len(tree)])]
    at = dock_root(tree, source)
    lead = starts.index(at)
    def rows(collapsed):  # rows left once the first `collapsed` roots fold to one row each
        return len(tree) - sum(size - 1 for size in sizes[:collapsed])
    def position(offset, count):
        return offset - min(offset, max(0, count - visible))
    return dict(lead=lead, visible=visible, shape=shape(tree), collapse=[position(i, rows(i)) if sizes[i] > 1 else None for i in range(lead)],
                ready=position(lead, rows(lead)), again=position(lead, rows(lead) - (sizes[lead] - 1)))


def preceding_roots(app, env, root, dest, placement, source):
    """Probe launch of the same fixture: the Elements roots published before the dock source and
    how many tree rows this placement's panel shows (hover reports each visible row id)."""
    script, report = dest / 'probe-input.txt', dest / 'probe-report.txt'
    hovers = [f'inspect-hover {100 + 3 * k} probe-row-{k}' for k in range(64)]
    script.write_text('\n'.join(['sleep 1500', f'inspect-click {40 + placement}', 'inspect-click 24', 'sleep 700', *hovers, 'inspect-report probe', 'sleep 60000']) + '\n')
    probe = dict(env, MARU_SESSION_HOST_ROOT=str(root / 'host-probe'), MARU_WEB_OSR_TEST_INPUT=str(script), MARU_WEB_OSR_TEST_REPORT=str(report))
    if 'MARU_SCREENSHOT' in probe:
        probe['MARU_SCREENSHOT'] = str(dest / 'probe-auto.ppm')
    (root / 'host-probe').mkdir()
    with (dest / 'probe-app.log').open('w') as log:
        process = subprocess.Popen([str(app)], env=probe, stdout=log, stderr=log, start_new_session=True)
        try:
            # Status bar items and file rows keep arriving for a few seconds after launch; plan on a
            # tree whose shape has held for 1.5 s, and the round waits for that same shape.
            deadline = time.monotonic() + 30
            last, since = None, time.monotonic()
            while time.monotonic() < deadline and process.poll() is None:
                if report.exists() and 'label=probe ' in report.read_text():
                    result = subprocess.run([str(app.parent / 'maru'), 'session', 'inspect', '1', '--json'], env=probe, capture_output=True, text=True, timeout=3)
                    tree = json.loads(result.stdout)['elements']['tree'] if result.returncode == 0 else None
                    if tree is not None and shape(tree) != last:
                        last, since = shape(tree), time.monotonic()
                    if tree is not None and time.monotonic() - since >= 1.5:
                        (dest / 'probe-tree.json').write_text(json.dumps(tree, indent=2))
                        if dock_root(tree, source) is None:
                            raise RuntimeError(f'probe found no {source} root in {[v["key"] for v in tree]}')
                        visible = report.read_text().count('inspector-cursor label=probe-row-')
                        if not visible:
                            raise RuntimeError('probe saw no visible Elements row')
                        plan = scroll_plan(tree, source, visible)
                        (dest / 'probe-plan.json').write_text(json.dumps(plan, indent=2))
                        return plan
                time.sleep(.12)
            raise RuntimeError('probe launch never reported a settled Elements tree')
        finally:
            if process.poll() is None:
                os.killpg(process.pid, signal.SIGTERM)
                process.wait(timeout=6)


def run(app, output, number):
    dest = output / f'round-{number:02d}'
    dest.mkdir()
    root = Path(tempfile.mkdtemp(prefix='mit-', dir='/tmp'))
    for directory in ('home', 'work', 'cache', 'state', 'host', 'backups'):
        (root / directory).mkdir()
    source = 'file_tree' if number <= 5 or number > 15 else 'scm' if number <= 10 else 'agent_sessions'
    dock = {'file_tree': '1', 'scm': 'scm', 'agent_sessions': 'sessions'}[source]
    work = root / 'work'
    (work / 'sample.txt').write_text('tree fixture\n')
    (work / 'folder').mkdir()
    (work / 'folder' / 'nested.txt').write_text('nested\n')
    subprocess.run(['git', 'init', '-q', str(work)], check=True)
    subprocess.run(['git', '-C', str(work), 'add', '.'], check=True)
    subprocess.run(['git', '-C', str(work), '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', 'commit', '-qm', 'fixture'], check=True)
    (work / 'sample.txt').write_text('changed tree fixture\n')
    archive = root / 'home/.codex/sessions/2026/10/21'
    archive.mkdir(parents=True)
    fixture = Path(__file__).resolve().parents[2] / 'tests/fixtures/agent-session-archive/codex-ready.jsonl'
    (archive / 'rollout-tree.jsonl').write_text(fixture.read_text().replace('"cwd":"/tmp"', '"cwd":' + json.dumps(str(work))))
    (root / 'demo.sh').write_text(f'cd "{work}"\nexec /bin/sh -i\n')
    (root / 'config').write_text(f'session.keep-alive-after-quit=false\nworkspace.restore=false\nworkspace.root={work}\nshell.command=/bin/sh\nshell.args={root}/demo.sh\nui.language={"en" if number % 2 else "ko"}\n')
    placement = (number - 1) % 5
    paused = 11 <= number <= 15
    report = dest / 'report.txt'
    env = {k: v for k, v in os.environ.items() if not k.startswith('MARU_') and k not in HOME_OVERRIDING_ENV}
    env.update(HOME=str(root / 'home'), CFFIXED_USER_HOME=str(root / 'home'), MARU_CONFIG=str(root / 'config'),
               XDG_CONFIG_HOME=str(root / 'home/.config'), XDG_CACHE_HOME=str(root / 'cache'), XDG_STATE_HOME=str(root / 'state'),
               MARU_SESSION_HOST_ROOT=str(root / 'host'), MARU_EDITOR_BACKUP_ROOT=str(root / 'backups'), MARU_NO_WORKSPACE_RESTORE='1',
               MARU_OPEN_INSPECTOR='1', MARU_INSPECTOR_WITH_DOCK=dock, MARU_INSPECTOR_APP_TEST='1', MARU_INSPECTOR_TAB='elements',
               MARU_WEB_OSR_TEST_INPUT=str(dest / 'input.txt'), MARU_WEB_OSR_TEST_REPORT=str(report))
    if number in (2, 7, 12, 17):
        env.update(MARU_SCREENSHOT=str(dest / 'auto.ppm'), MARU_SCREENSHOT_DELAY_MS='60000', MARU_SCREENSHOT_TIMEOUT_MS='70000', MARU_SCREENSHOT_RENDER_SCALE_MILLI='2000')
    # The Elements tree lists every published source in owner order (sidebar header, sidebar,
    # pane tabs, dock header, ... before the dock tree), and a top/bottom panel shows only a few
    # rows. Row ids address visible rows, so learn how many roots precede this dock source from
    # one probe launch of the same fixture, collapse each of them from the first visible row and
    # scroll one row past it (Down in the focused filter). The dock root is then tree row `lead`;
    # `scroll_plan` gives its visible row for this panel height. Pick and clearing the search
    # reset the scroll, so the script scrolls again after each.
    plan = preceding_roots(app, env, root, dest, placement, source)
    lead = plan['lead']
    row, toggle = 100 + 3 * plan['ready'], 20000 + plan['ready']
    down = ['inspect-key 125 U+F701', 'sleep 150']
    phases = ['ready', 'selected', 'collapsed', 'searched', 'cleared', 'expanded', 'picked']
    point = dest / 'point.json'
    lines = ['sleep 1500', f'inspect-click {40 + placement}', 'inspect-click 24', 'sleep 700', f'waitfile {dest}/settled']
    for position in plan['collapse']:
        if position is not None:
            lines += [f'inspect-click {20000 + position}', 'sleep 300']
        lines += ['inspect-click 6', 'sleep 150'] + down
    if lead:
        lines += ['inspect-key 53 U+001B', 'sleep 300']  # empty filter: Escape only blurs it
    lines += [f'inspect-main-capture {dest}/baseline.ppm', 'inspect-report ready', f'waitfile {dest}/ready-ok',
              'inspect-click 48', 'sleep 150']
    if lead:  # Pick resets the scroll; focus the filter (Escape would cancel Pick) and scroll again
        lines += ['inspect-click 6', 'sleep 150'] + down * lead
    lines += [f'inspect-hover {row} row', f'inspect-click {row}', 'sleep 400', f'inspect-main-capture {dest}/selected.ppm', 'inspect-report selected', f'waitfile {dest}/selected-ok']
    if lead:  # after the selection is judged (Pick already completed), leave the scrolled filter
        lines += ['inspect-key 53 U+001B', 'sleep 300']
    if paused:
        lines += ['inspect-click 13']
    lines += [f'inspect-click {toggle}', 'sleep 400', f'inspect-main-capture {dest}/collapsed.ppm', 'inspect-report collapsed', f'waitfile {dest}/collapsed-ok',
              'inspect-click 6', f'inspect-text {source}', 'sleep 600', f'inspect-main-capture {dest}/searched.ppm', 'inspect-report searched', f'waitfile {dest}/searched-ok',
              'inspect-key 53 U+001B', 'sleep 500', 'inspect-report cleared', f'waitfile {dest}/cleared-ok']
    lines += down * lead  # clearing the search resets the scroll; the filter keeps focus
    lines += [f'inspect-click {20000 + plan["again"]}', 'sleep 400', 'inspect-report expanded', f'waitfile {dest}/expanded-ok',
              'inspect-click 48', 'sleep 350', f'waitfile {point}', f'inspect-owner-pointer {point} hover', f'inspect-owner-pointer {point} click', 'sleep 500',
              f'inspect-main-capture {dest}/picked.ppm']
    if placement == 4:
        lines += [f'inspect-capture {dest}/detached.ppm', 'sleep 300']
    lines += ['inspect-report picked', f'waitfile {dest}/picked-ok', 'inspect-finish']
    (dest / 'input.txt').write_text('\n'.join(lines) + '\n')
    observations = []
    errors = []
    done = set()
    initial = None
    selected_key = None
    expected_pick = None
    outline_node = None
    with (dest / 'app.log').open('w') as log:
        process = subprocess.Popen([str(app)], env=env, stdout=log, stderr=log, start_new_session=True)
        try:
            deadline = time.monotonic() + 50
            while time.monotonic() < deadline and process.poll() is None:
                text = report.read_text() if report.exists() else ''
                result = subprocess.run([str(app.parent / 'maru'), 'session', 'inspect', '1', '--json'], env=env, capture_output=True, text=True, timeout=3)
                if result.returncode == 0:
                    data = json.loads(result.stdout)
                    observations.append(data)
                    e = data['elements']
                    if not (dest / 'settled').exists() and shape(e['tree']) == plan['shape']:
                        (dest / 'settled').touch()
                    for phase in phases:
                        if phase in done or f'label={phase} ' not in text:
                            continue
                        tree = e['tree']
                        if phase == 'ready':
                            at = dock_root(tree, source)
                            if at != lead or not tree[at]['children'] or any(v['expanded'] and v['children'] for v in tree[:lead]):
                                raise RuntimeError(f'expected real {source} root at row {lead} after collapsing preceding roots, got {[(v["key"], v["children"], v["expanded"]) for v in tree]}')
                            initial = tree
                            outline_node = tree[at]['node']
                            if data['field_info']['elements.query']['availability'] != 'available':
                                errors.append('empty query mislabeled as missing data')
                            # Verify the exported hierarchy against original published parents.
                            seen = {}
                            for branch in tree:
                                node = branch['node']
                                parent = seen.get((node['source'], node['parent_id'], node['generation']))
                                if branch['depth'] != (parent['depth'] + 1 if parent else 0):
                                    errors.append('CLI hierarchy depth disagrees with published parents')
                                if parent and tuple(branch['parent'][k] for k in ('source','id','generation')) != tuple(parent['key'][k] for k in ('source','id','generation')):
                                    errors.append('CLI hierarchy parent identity disagrees with published tree')
                                seen[(node['source'], node['id'], node['generation'])] = branch
                            selected_key = identity(tree[at]['node'])
                        elif phase == 'selected':
                            if e['picking']:
                                errors.append('tree selection retained Pick mode')
                            if identity(e['selected']) != selected_key:
                                errors.append('tree click did not select published root')
                            if 'label=row actual=hand' not in text:
                                errors.append('tree row cursor was not hand')
                        elif phase == 'collapsed':
                            if len(tree) >= len(initial) or branch_of(tree, selected_key)['expanded']:
                                errors.append('collapse retained descendants')
                            if identity(e['selected']) != selected_key:
                                errors.append('collapse changed selection')
                        elif phase == 'searched':
                            if e['query'] != source or not tree or not all(v['expanded'] for v in tree) or len(tree) <= 1:
                                errors.append('search did not reveal collapsed source ancestry')
                        elif phase == 'cleared':
                            if e['query'] or not tree or branch_of(tree, selected_key)['expanded']:
                                errors.append('clearing search lost collapse state')
                        elif phase == 'expanded':
                            if not tree or not branch_of(tree, selected_key)['expanded'] or len(tree) < len(initial):
                                errors.append('expand failed to restore tree')
                            candidates = [v for v in e['nodes'] if v['source'] == source and v['visible_rect']['width'] >= 4 and v['visible_rect']['height'] >= 4]
                            node = next((v for v in reversed(candidates) if v['action_id'] is not None), candidates[-1])
                            r = node['visible_rect']
                            x, y = r['x'] + r['width'] / 2, r['y'] + r['height'] / 2
                            expected_pick = next(v for v in reversed(e['nodes']) if v['visible_rect']['x'] <= x < v['visible_rect']['x'] + v['visible_rect']['width'] and v['visible_rect']['y'] <= y < v['visible_rect']['y'] + v['visible_rect']['height'])
                            point.write_text(json.dumps({'x': x, 'y': y}))
                        elif phase == 'picked':
                            if e['picking'] or identity(e['selected']) != identity(expected_pick):
                                errors.append('screen pick did not synchronize tree identity')
                            if not any(identity(v['node']) == identity(expected_pick) for v in tree):
                                errors.append('picked node missing from revealed hierarchy')
                        done.add(phase)
                        (dest / f'{phase}-ok').touch()
                if 'inspector finished' in text:
                    break
                time.sleep(.12)
            if not (dest / 'settled').exists():
                errors.append('Elements tree never settled into the probe shape; see probe-plan.json')
            if done != set(phases):
                errors.append(f'missing phases {set(phases) - done}')
        except Exception as exc:
            errors.append(str(exc))
        finally:
            if process.poll() is None:
                try:
                    process.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    os.killpg(process.pid, signal.SIGTERM)
                    process.wait(timeout=4)
    for name in ('baseline', 'selected', 'collapsed', 'searched', 'picked') + (('detached',) if placement == 4 else ()):
        ppm = dest / f'{name}.ppm'
        if ppm.exists():
            subprocess.run(['sips', '-s', 'format', 'png', str(ppm), '--out', str(ppm.with_suffix('.png'))], check=True, stdout=subprocess.DEVNULL)
        else:
            errors.append(f'missing actual Metal capture {name}')
    # Check the actual owner boundary pixels independently of the CLI selection.
    before = dest / 'baseline.ppm'
    after = dest / 'selected.ppm'
    if outline_node and before.exists() and after.exists():
        a, b = before.read_bytes().split(b'\n', 3), after.read_bytes().split(b'\n', 3)
        width, height = map(int, a[1].split())
        r = outline_node['visible_rect']
        x, y, w, h = [int(r[k]) for k in ('x', 'y', 'width', 'height')]
        if a[1] != b[1] or not (0 <= x < x+w <= width and 0 <= y < y+h <= height):
            errors.append('selected outline ROI outside owner capture')
        else:
            edge = [(xx, yy) for yy in range(y, y+h) for xx in range(x, x+w)
                    if xx-x < 2 or x+w-xx <= 2 or yy-y < 2 or y+h-yy <= 2]
            changed = sum(a[3][(yy*width+xx)*3:(yy*width+xx)*3+3] != b[3][(yy*width+xx)*3:(yy*width+xx)*3+3] for xx, yy in edge)
            (dest / 'pixels.json').write_text(json.dumps(dict(outline_edge_changed_pixels=changed, roi=[x,y,w,h])))
            if not changed:
                errors.append('tree selection did not paint owner outline')
    (dest / 'observations.json').write_text(json.dumps(observations, indent=2))
    result = dict(round=number, source=source, placement=placement, paused=paused, passed=not errors, errors=errors,
                  hypothesis=f'{source} hierarchy select/collapse/search/pick stays synchronized in placement {placement}, paused={paused}, language={"en" if number % 2 else "ko"}, retina={number in (2,7,12,17)}',
                  cli_samples=len(observations), root=str(root), transport='native NSEvent callbacks, live CLI, Metal readback; not physical HID')
    (dest / 'result.json').write_text(json.dumps(result, indent=2))
    return result


def main():
    p = argparse.ArgumentParser()
    p.add_argument('--app', type=Path, required=True)
    p.add_argument('--output', type=Path, required=True)
    p.add_argument('--start', type=int, default=1)
    p.add_argument('--rounds', type=int, default=20)
    args = p.parse_args()
    args.output.mkdir(parents=True, exist_ok=False)
    results = []
    for number in range(args.start, args.start + args.rounds):
        result = run(args.app.resolve(), args.output.resolve(), number)
        results.append(result)
        print(number, 'PASS' if result['passed'] else 'FAIL', result['errors'], flush=True)
        (args.output / 'manifest.json').write_text(json.dumps(dict(binary_sha256=hashlib.sha256(args.app.read_bytes()).hexdigest(), passed=all(v['passed'] for v in results), rounds=results), indent=2))
        if not result['passed']:
            raise SystemExit(1)


if __name__ == '__main__':
    main()
