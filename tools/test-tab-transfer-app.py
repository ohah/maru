#!/usr/bin/env python3
"""실제 두 AppKit 창과 PTY에서 탭을 분리하고 다시 놓는다. OS 드래그 정보만 대체한다."""
import argparse
import importlib.util
import os
from pathlib import Path
import sys
import tempfile

here = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('lifecycle', here / ('lifecycle.py' if (here / 'lifecycle.py').exists() else 'test-agent-hub-lifecycle-app.py'))
base = importlib.util.module_from_spec(spec)
spec.loader.exec_module(base)


def exercise(root, runtime, driver, panes, args, app, launch):
    win = panes[0]['window']
    driver.ask('app', 'send-keys', win, 'D-t')

    def tab_ids():
        return [s['id'] for p in driver.ask('panes', 'list') for s in p['surfaces']]

    base.wait(lambda: len(tab_ids()) == 2)
    before = tab_ids()
    (root / 'go').touch()
    report = root / 'report.txt'
    base.wait(lambda: report.exists() and 'transfer ' in report.read_text())
    text = report.read_text()
    assert 'transfer dropped=true same=true windows=1 tabs=2' in text, text
    # 관찰자는 옮긴 PTY의 자식이다. 같은 PID로 다시 응답하고 그 창의 두 표면이 유지되어야 한다.
    assert tab_ids() == before
    # 같은 두 PTY 중 하나를 다시 떼고, 이번에는 사이드바 카드로 옮긴다.
    (root / 'workspace').touch()
    base.wait(lambda: 'workspace ' in report.read_text() or report.read_text().count('transfer ') > 1)
    text = report.read_text()
    assert 'workspace dropped=true windows=1' in text, text
    assert len(driver.ask('workspaces', 'list')) == 2
    assert sorted(tab_ids()) == sorted(before)
    print(text, flush=True)


if sys.argv[1:2] == ['--pane']:
    base.pane(Path(sys.argv[2]), sys.argv[3])
else:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--bundle', default='zig-out/Maru.app')
    parser.add_argument('--output', required=True)
    args = parser.parse_args()
    bin_dir = Path(args.bundle).resolve() / 'Contents/MacOS'
    args.app = str(bin_dir / 'maru-macos-app')
    args.cli = str(bin_dir / 'maru')
    args.scenario = 'tab-transfer'
    args.extra_config = 'sidebar.view = workspaces\nnotifications.update-check = false\n'
    out = Path(args.output).resolve()
    with tempfile.TemporaryDirectory(prefix='maru-tab-') as tmp:
        commands = Path(tmp) / 'input'
        commands.write_text(f'waitfile {out}/go\nsleep 250\ntab-transfer\nwaitfile {out}/workspace\nsleep 250\nworkspace-transfer\n')
        os.environ.update(MARU_WEB_OSR_TEST_INPUT=str(commands), MARU_AGENT_HUB_APP_TEST='1',
                          MARU_WEB_OSR_TEST_REPORT=str(out / 'report.txt'))
        base.run(args, exercise=exercise, driver_file=__file__)
