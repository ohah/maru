#!/usr/bin/env python3
"""Maru 작업의 실제 argv 로 일회용 SSH 연결에서만 원격 작업을 시작한다."""
import json
import subprocess
import sys
import time
from pathlib import Path

from resume_e2e import World


def main(fixture):
    argv = json.loads(Path(fixture).read_text())
    assert argv[:2] == ['/bin/sh', '-c'] and argv[3:5] == ['maru-task-ssh', 'box']
    world = World(None, '/bin/sh', False)
    control = world.local / 'socket'
    argv[6] = str(control)
    master = None
    try:
        # 사용자 계정과 공급자는 호출하지 않는다. 원격 프로세스가 받은 작업 인자를 직접 기록한다.
        sink = world.remote / '.local/bin/codex'
        sink.write_text('#!/bin/sh\npwd > "$HOME/where"\nprintf "%s\\000" "$@" > "$HOME/received"\n')
        master = subprocess.Popen(['/usr/bin/ssh', '-F', str(world.ssh_config), '-M', '-N', '-S', str(control), 'box'])
        for _ in range(100):
            if control.exists():
                break
            assert master.poll() is None
            time.sleep(.05)
        assert control.exists()
        out = subprocess.run(argv, capture_output=True, timeout=15)
        assert out.returncode == 0, (out.returncode, out.stdout, out.stderr)
        assert b']5379;ssh;box' in out.stdout and b']5379;ssh-end' in out.stdout
        assert Path((world.remote / 'where').read_text().strip()).samefile('/tmp')
        args = (world.remote / 'received').read_bytes().decode().split('\0')[:-1]
        assert args[-2:] == ['--', "문장 '$HOME'\nsecond ! `pwd`"], args
        assert 'blue' in args[1] and 'rule 2' in args[1], args
        master.terminate()
        master.wait(timeout=5)
        (world.remote / 'received').unlink()
        assert subprocess.run(argv, capture_output=True, timeout=8).returncode != 0
        assert not (world.remote / 'received').exists()
        print('PASS: SSH task cwd, notes, literal prompt and missing master')
    finally:
        if master and master.poll() is None:
            master.terminate()
            master.wait(timeout=5)
        world.close()


if __name__ == '__main__':
    main(sys.argv[1])
