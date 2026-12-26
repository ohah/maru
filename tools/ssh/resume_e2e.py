#!/usr/bin/env python3
"""끊긴 maru ssh 가 끊기기 전 자리(tmux·폴더·Claude/Codex 대화)로 돌아가는지 진짜 sshd 로 확인한다.

사용자의 sshd·키·tmux·홈을 쓰지 않는다. 일회용 키로 높은 포트에 sshd 를 띄우고, 서버 쪽 HOME 과 로컬 HOME 을
모두 임시 폴더로 돌린다. claude·codex 는 tools/ssh/fake_agent.c 로 만든 가짜다.

끊는 방법이 둘이다.
  cut     양쪽이 모두 끊긴 것을 안다. 서버의 셸도 그 자리에서 죽는다.
  freeze  서버는 끊긴 줄 모른다(노트북 덮개·Wi-Fi 전환). 옛 셸이 계속 살아 있다.
outage 는 끊긴 뒤 한동안 네트워크가 아예 없는 경우다. 그동안 ssh 는 곧바로 실패한다.
설계: docs/ssh-integration.md §10.4·§11.
"""
import argparse
import os
import pty
import re
import select
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
SSHD = next((p for p in ('/usr/sbin/sshd', '/usr/local/sbin/sshd') if os.access(p, os.X_OK)), None)


class Proxy:
    """클라이언트와 sshd 사이의 중계기. cut 은 연결을 닫고 freeze 는 닫지 않은 채 바이트만 멈춘다."""

    def __init__(self, target):
        self.target = target
        self.listener = socket.create_server(('127.0.0.1', 0))
        self.port = self.listener.getsockname()[1]
        self.links = []
        self.refuse = False
        threading.Thread(target=self.accept, daemon=True).start()

    def accept(self):
        while True:
            try:
                left, _ = self.listener.accept()
            except OSError:
                return
            if self.refuse:
                # 바로 끊는다(RST). ssh 는 «Network is unreachable» 때처럼 그 자리에서 255 로 끝난다.
                left.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack('ii', 1, 0))
                left.close()
                continue
            right = socket.create_connection(('127.0.0.1', self.target))
            link = {'ends': (left, right), 'frozen': False}
            self.links.append(link)
            for a, b in ((left, right), (right, left)):
                threading.Thread(target=self.pump, args=(link, a, b), daemon=True).start()

    @staticmethod
    def pump(link, a, b):
        while True:
            try:
                data = a.recv(65536)
            except OSError:
                data = b''
            if link['frozen']:
                return
            if not data:
                break
            try:
                b.sendall(data)
            except OSError:
                break
        for end in (a, b):
            try:
                end.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass

    def cut(self):
        for link in self.links:
            if not link['frozen']:
                for end in link['ends']:
                    try:
                        end.shutdown(socket.SHUT_RDWR)
                    except OSError:
                        pass
        self.links = [l for l in self.links if l['frozen']]

    def freeze(self):
        for link in self.links:
            link['frozen'] = True


class Pane:
    """maru ssh 를 pty 안에서 돌리는 칸 하나."""

    def __init__(self, world, name, args):
        self.world, self.text, self.held = world, '', ''
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            # 이 시험을 띄운 쪽이 신호를 무시하고 있으면 그대로 물려받는다. 그러면 탭을 닫아도 아무도 안 끝난다.
            for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGQUIT, signal.SIGTERM):
                signal.signal(sig, signal.SIG_DFL)
            signal.pthread_sigmask(signal.SIG_SETMASK, [])
            env = dict(world.local_env, MARU_HOOK_INSTANCE='host_' + 'a' * 32, MARU_HOOK_PANE=name * 32)
            os.execve(world.cli, [world.cli, 'ssh', *args], env)

    def pump(self, seconds):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            if select.select([self.fd], [], [], 0.05)[0]:
                try:
                    self.held += os.read(self.fd, 65536).decode('utf-8', 'replace')
                except OSError:
                    return
                # 우분투의 bash 는 명령마다 OSC 3008 을 앞뒤로 붙인다. 화면에 안 보이는 글자라 판정에서 뺀다.
                # 끝에 덜 온 것이 있으면 다음 읽기까지 쥐고 있는다.
                text = re.sub(r'\x1b\][^\x07\x1b]*(\x07|\x1b\\)', '', self.held)
                cut = text.rfind('\x1b]')
                self.held = text[cut:] if cut >= 0 else ''
                self.text += text[:cut] if cut >= 0 else text

    def send(self, line):
        os.write(self.fd, (line + '\r').encode())

    def expect(self, pattern, seconds=25, since=0):
        end = time.monotonic() + seconds
        while True:
            found = re.search(pattern, self.text[since:])
            if found:
                return found
            if time.monotonic() > end:
                raise AssertionError(f'{pattern!r} 를 기다렸지만 오지 않았다:\n{self.text[since:][-1500:]}')
            self.pump(0.2)

    def ask(self, command, seconds=15):
        """셸에 물어보고 답 한 줄을 받는다. 되울림(내가 친 글자)과 구별하려고 표식을 둘로 쪼개 보낸다.
        역따옴표를 쓰는 이유는 tcsh 에 $( ) 가 없어서다."""
        at = len(self.text)
        self.send(f'printf "<%s%s>%s</%s>\\n" AN S "`{command}`" ANS')
        return self.expect(r'<ANS>(.*?)</ANS>', seconds, at).group(1).strip()

    def ready(self):
        """셸이 명령을 받을 때까지 기다린다."""
        for _ in range(30):
            at = len(self.text)
            self.send('echo re""ady')
            try:
                self.expect(r'\nready', 1, at)
                return
            except AssertionError:
                pass
        raise AssertionError('셸이 뜨지 않았다:\n' + self.text[-1500:])

    def finished(self, seconds):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            self.pump(0.05)
            done, status = os.waitpid(self.pid, os.WNOHANG)
            if done:
                self.pid = 0
                return os.waitstatus_to_exitcode(status)
        return None

    def close(self):
        if self.pid:
            self.finished(0.1)  # 스스로 끝난 래퍼는 먼저 거둔다. 맥은 좀비만 남은 묶음에 신호를 보내면 EPERM 이다.
        # 탭을 닫을 때 Maru 가 하는 순서 그대로다(src/pty/macos.zig shutdownChild): 묶음에 HUP → 60ms → TERM → 60ms → KILL.
        for sig in (signal.SIGHUP, signal.SIGTERM, signal.SIGKILL):
            if not self.pid:
                break
            os.killpg(self.pid, sig)
            self.finished(0.06 if sig != signal.SIGKILL else 5)
        os.close(self.fd)


class World:
    def __init__(self, cli, shell, accept_env):
        self.cli, self.accept_env = cli, accept_env
        self.root = Path(tempfile.mkdtemp(prefix='maru-resume-', dir='/tmp')).resolve()
        self.local, self.remote = self.root / 'l', self.root / 'r'
        for d in (self.local, self.remote, self.remote / '.local/bin', self.root / 't'):
            d.mkdir(parents=True)
        self.panes = []
        self.tmux = shutil.which('tmux')
        subprocess.run(['cc', '-o', str(self.remote / '.local/bin/claude'), str(HERE / 'fake_agent.c')], check=True)
        shutil.copy2(self.remote / '.local/bin/claude', self.remote / '.local/bin/codex')
        path = f'{self.remote}/.local/bin:{Path(self.tmux).parent if self.tmux else "/bin"}:/usr/bin:/bin:/usr/sbin:/sbin'
        for rc in ('.zshrc', '.bashrc', '.bash_profile', '.profile'):
            (self.remote / rc).write_text(f'export PATH={path}\nPS1="$ "\nbind "set enable-bracketed-paste off" 2>/dev/null || :\n')
        (self.remote / '.tcshrc').write_text(f'setenv PATH {path}\nset prompt="$ "\n')
        # 진짜 접속에서는 maru ssh 가 terminfo 를 심는다. 여기서는 심었다고 적어 두고 건너뛰므로 직접 심는다.
        subprocess.run(['tic', '-x', '-o', str(self.remote / '.terminfo'), str(HERE.parent.parent / 'terminfo/maru.terminfo')], check=True)
        # sshd 를 일반 사용자로 띄우면 로그인 셸·홈을 바꿀 수 없다. 그래서 대신 서는 스크립트가 바꿔 끼운다.
        login = self.root / 'login'
        login.write_text(f'''#!/bin/sh
export HOME={self.remote} SHELL={shell} TMUX_TMPDIR={self.root}/t LC_ALL=en_US.UTF-8
unset TMUX TMUX_PANE CLAUDE_CONFIG_DIR CODEX_HOME ZDOTDIR
cd
[ -e {self.root}/restricted ] && {{ echo "This account is restricted"; exec sleep 600; }}
[ -n "$SSH_ORIGINAL_COMMAND" ] && {{ c=$SSH_ORIGINAL_COMMAND; unset SSH_ORIGINAL_COMMAND; exec $SHELL -c "$c"; }}
exec $SHELL -l
''')
        login.chmod(0o755)
        for key in ('host', 'user'):
            subprocess.run(['ssh-keygen', '-q', '-t', 'ed25519', '-N', '', '-f', str(self.root / key)], check=True)
        shutil.copy2(self.root / 'user.pub', self.root / 'authorized')
        with socket.create_server(('127.0.0.1', 0)) as s:
            port = s.getsockname()[1]
        (self.root / 'sshd_config').write_text(
            f'Port {port}\nListenAddress 127.0.0.1\nHostKey {self.root}/host\nAuthorizedKeysFile {self.root}/authorized\n'
            f'PidFile none\nStrictModes no\nUsePAM no\nPasswordAuthentication no\nForceCommand {login}\n'
            + ('AcceptEnv LANG LC_*\n' if accept_env else ''))
        self.sshd = subprocess.Popen([SSHD, '-D', '-e', '-f', str(self.root / 'sshd_config')],
                                     stderr=open(self.root / 'sshd.log', 'w'), start_new_session=True)
        for _ in range(100):
            try:
                socket.create_connection(('127.0.0.1', port), 1).close()
                break
            except OSError:
                time.sleep(0.05)
        self.proxy = Proxy(port)
        self.ssh_config = self.root / 'ssh_config'
        self.write_ssh_config('')
        cache = self.local / '.cache/maru'
        cache.mkdir(parents=True)
        (cache / 'ssh-terminfo-hosts').write_text('box\n')
        self.config('')
        # PATH 앞의 ssh 는 우리 설정 파일을 쓰게 하는 얇은 껍데기다. 래퍼도 감시도 PATH 에서 ssh 를 찾는다.
        (self.root / 'bin').mkdir()
        (self.root / 'bin/ssh').write_text(f'#!/bin/sh\nexec /usr/bin/ssh -F {self.ssh_config} "$@"\n')
        (self.root / 'bin/ssh').chmod(0o755)
        self.local_env = {'HOME': str(self.local), 'PATH': f'{self.root}/bin:/usr/bin:/bin', 'TERM': 'xterm-256color',
                          'LANG': 'en_US.UTF-8', 'MARU_CONFIG': str(self.root / 'config'), 'XDG_CACHE_HOME': str(self.local / '.cache')}

    def write_ssh_config(self, extra):
        self.ssh_config.write_text(
            f'Host box\n HostName 127.0.0.1\n Port {self.proxy.port}\n IdentityFile {self.root}/user\n IdentitiesOnly yes\n'
            f' StrictHostKeyChecking no\n UserKnownHostsFile /dev/null\n LogLevel ERROR\n SendEnv LANG LC_*\n{extra}')

    def config(self, extra):
        (self.root / 'config').write_text(
            'sidebar.agent-hooks = false\nssh.server-alive-interval = 1\nssh.server-alive-count-max = 2\n' + extra)

    def open(self, name='1'):
        pane = Pane(self, name, ['box'])
        self.panes.append(pane)
        return pane

    def places(self):
        return self.remote / '.cache/maru/ssh-resume'

    def markers(self, suffix=''):
        """'' 는 자리를 적었다는 표식, '.up' 은 서버에 한 번 붙었다는 표식이다."""
        return [f for f in (self.local / '.cache/maru').glob('ssh-resume-*') if f.suffix == suffix]

    def wait_state(self, kind, count=1, seconds=40, text=''):
        """서버에 그 자리가 적힐 때까지 기다린다. 적히기 전에 끊으면 새 셸이 뜨는 것이 맞는 동작이다."""
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            for p in self.panes:
                p.pump(0.05)
            states = [f.read_text() for f in self.places().glob('*.state')]
            if sum(s.split('\n')[0] == kind and text in s for s in states) >= count:
                return
        raise AssertionError(f'{kind} 가 적히지 않았다: {states} claims={[f.read_text() for f in self.places().glob("*.claim")]} markers={self.markers()}')

    def run_tmux(self, *args):
        env = {'PATH': f'{Path(self.tmux).parent}:/usr/bin:/bin', 'TMUX_TMPDIR': str(self.root / 't'), 'LC_ALL': 'en_US.UTF-8', 'HOME': str(self.remote)}
        return subprocess.run([self.tmux, *args], env=env, capture_output=True, text=True).stdout

    def drop(self, how, panes=None):
        marks = [len(p.text) for p in self.panes]
        getattr(self.proxy, how)()
        for p, at in zip(self.panes, marks):
            if panes is None or p in panes:
                p.expect('reconnecting in', 25, at)
        return marks

    def leftovers(self):
        out = subprocess.run(['ps', '-axo', 'pid=,command='], capture_output=True, text=True).stdout
        return [l.strip()[:200] for l in out.splitlines()
                if str(self.root) in l and 'sshd -D' not in l and 'sshd: ' not in l and 'tmux' not in l]

    def close(self):
        for p in self.panes:
            p.close()
        if self.tmux:
            self.run_tmux('kill-server')
        self.sshd.kill()
        self.sshd.wait()
        self.proxy.freeze()
        for link in self.proxy.links:
            for end in link['ends']:
                end.close()
        self.proxy.listener.close()
        time.sleep(0.8)
        left = self.leftovers()
        for l in left:
            os.kill(int(l.split()[0]), signal.SIGKILL)
        shutil.rmtree(self.root, ignore_errors=True)
        return left


def folder(w, how):
    p = w.open()
    p.ready()
    p.send('mkdir -p "작업 폴더/a" && cd "작업 폴더/a"')
    w.wait_state('shell', text='작업 폴더/a')
    at = w.drop(how)[0]
    p.expect(r'\$ ', since=at)
    p.ready()
    assert p.ask('pwd').endswith('/r/작업 폴더/a'), p.text[-600:]
    # 돌아온 셸은 진짜 로그인 셸이어야 하고, 한 번 더 끊겨도 또 돌아가야 한다.
    p.send('cd ..')
    w.wait_state('shell', text='작업 폴더\n')
    at = w.drop('cut')[0]
    p.ready()
    assert p.ask('pwd').endswith('/r/작업 폴더'), p.text[-600:]
    began = time.monotonic()
    p.send('exit 7')
    assert p.finished(6) == 7, p.text[-600:]
    assert time.monotonic() - began < 3, 'exit 가 감시 때문에 늦었다'
    assert not w.markers()


def tmux(w, how):
    p = w.open()
    p.ready()
    p.send('mkdir -p outer inner; cd outer')
    p.send('tmux -f /dev/null new-session -s "일 하나" -c "$HOME/inner"')
    p.expect(r'\[일 하나')
    inside = p.ask('echo $$')
    w.wait_state('tmux')
    at = w.drop(how)[0]
    p.expect(r'\[일 하나', since=at)
    p.pump(1)
    assert p.ask('echo $$') == inside, 'tmux 안의 셸이 바뀌었다'
    clients = w.run_tmux('list-clients').strip().splitlines()
    assert len(clients) == 1, f'옛 화면이 아직 붙어 있다: {clients}'
    # 빠져나오면 tmux 를 띄웠던 셸 자리다.
    p.send('tmux detach')
    p.expect(r'\[detached', since=at)
    p.ready()
    assert p.ask('pwd').endswith('/r/outer')


def tmux_exec(w, how):
    p = w.open()
    p.ready()
    p.send('exec tmux -f /dev/null new-session -s main')
    p.expect(r'\[main')
    w.wait_state('tmux')
    at = w.drop(how)[0]
    p.expect(r'\[main', since=at)
    p.pump(1)
    # 셸 자리를 tmux 로 바꿔 놓은 사람은 빠져나올 때 접속도 끝나기를 기대한다.
    p.send('tmux detach')
    assert p.finished(8) == 0, p.text[-600:]


def tmux_gone(w, how):
    p = w.open()
    p.ready()
    p.send('mkdir -p outer; cd outer')
    p.send('tmux -f /dev/null new-session -s gone')
    p.expect(r'\[gone')
    w.wait_state('tmux')
    w.proxy.freeze()
    w.run_tmux('kill-server')
    p.expect('reconnecting in')
    p.ready()
    assert p.ask('pwd').endswith('/r/outer')


def claude(w, how):
    p = w.open()
    p.ready()
    p.send('mkdir -p proj && cd proj && claude')
    sid = p.expect(r'FAKE claude id=(\S+)').group(1)
    w.wait_state('claude', text=sid)
    at = w.drop(how)[0]
    got = p.expect(r'FAKE claude id=(\S+) args=(\S+) cwd=(\S+)', since=at)
    assert got.group(1) == sid
    assert got.group(2) == f'[--resume][{sid}][--permission-mode][plan][--model][claude-test-1]', got.group(2)
    assert got.group(3).endswith('/r/proj')
    alive = subprocess.run(['pgrep', '-f', '^(command )?claude'], capture_output=True, text=True).stdout.split()
    mine = [q for q in alive if str(w.root) in subprocess.run(['lsof', '-a', '-p', q, '-d', 'cwd', '-Fn'], capture_output=True, text=True).stdout]
    assert len(mine) == 1, f'같은 대화를 둘이 쓰고 있다: {mine}'
    # 끝내면 평소처럼 셸이 남고, 그 뒤에 끊기면 대화가 아니라 폴더로 돌아간다. 5초 간격으로 두 번 보고 나서야
    # 적어야 한다. 한 번만 보고 적으면 끊기는 순간의 «claude 는 죽고 셸만 남은» 틈이 대화를 지운다.
    # 감시가 새 claude 를 적은 직후에서 2.5초 뒤에 끝낸다. 그러면 첫 번째 눈길은 2.5초쯤, 두 번째는 7.5초쯤 뒤다.
    w.wait_state('claude', text=f'\n{mine[0]} ')
    p.pump(2.5)
    quit_at = time.monotonic()
    p.send('quit')
    p.ready()
    assert p.ask('pwd').endswith('/r/proj')
    w.wait_state('shell', text='/r/proj')
    assert time.monotonic() - quit_at > 4.9, '한 번만 보고 셸로 내려 적었다'
    at = w.drop('cut')[0]
    p.ready()
    assert 'FAKE claude' not in p.text[at:]


def codex(w, how):
    p = w.open()
    p.ready()
    p.send('mkdir -p proj && cd proj && codex')
    sid = p.expect(r'FAKE codex id=(\S+)').group(1)
    p.send('hello')
    p.expect('SAVED')
    w.wait_state('codex', text=sid)
    at = w.drop(how)[0]
    got = p.expect(r'FAKE codex id=(\S+) args=(\S+) cwd=(\S+)', since=at)
    assert got.group(2) == f'[resume][{sid}][--ask-for-approval][never][--sandbox][read-only][--model][gpt-test]', got.group(2)
    assert got.group(3).endswith('/r/proj')


def codex_twins(w, how):
    a = w.open('1')
    a.pump(4)
    b = w.open('2')
    for p in (a, b):
        p.ready()
        p.send('mkdir -p proj && cd proj && codex')
        p.expect(r'FAKE codex id=(\S+)')
    a.send('hello')
    a.expect('SAVED')
    # 어느 쪽 대화인지 알 수 없으면 고르는 화면(번호 없는 codex resume)을 띄운다.
    w.wait_state('codex', count=2, text='\n?\n')
    marks = w.drop(how)
    for p, at in zip((a, b), marks):
        assert p.expect(r'FAKE codex id=\S+ args=(\S+)', since=at).group(1) == '[resume]'


def two_panes(w, how):
    # 맥의 /bin/zsh 는 환경변수를 안 보여 줘서 태어난 때로만 가른다. 거의 같이 연 두 칸은 일부러 포기한다.
    a = w.open('1')
    a.ready()
    a.pump(3)
    b = w.open('2')
    b.ready()
    a.send('mkdir -p one && cd one')
    b.send('mkdir -p two && cd two')
    w.wait_state('shell', text='/r/one')
    w.wait_state('shell', text='/r/two')
    w.drop(how)
    a.ready()
    b.ready()
    assert a.ask('pwd').endswith('/r/one')
    assert b.ask('pwd').endswith('/r/two')
    b.send('exit')
    assert b.finished(6) == 0
    # 하나를 닫아도 남은 칸은 계속 적힌다.
    a.send('mkdir -p later && cd later')
    w.wait_state('shell', text='/r/one/later')


def opened_together(w, how):
    """같은 순간에 연 두 칸은 서로의 자리로 가면 안 된다. 신원을 알 수 없는 서버라면 둘 다 새 셸이 맞다."""
    a, b = w.open('1'), w.open('2')
    a.ready()
    b.ready()
    a.send('mkdir -p one && cd one')
    b.send('mkdir -p two && cd two')
    a.pump(8)
    b.pump(8)
    w.drop(how)
    a.ready()
    b.ready()
    assert not a.ask('pwd').endswith('/two') and not b.ask('pwd').endswith('/one')


def claim_rules(w, how):
    """감시를 끄고 서버 쪽 claim 을 직접 불러, 남의 셸을 내 것으로 적지 않는지 본다."""
    w.config('ssh.reconnect-resume = false\n')
    p = w.open()
    p.ready()
    born = time.monotonic()

    def claim(token, since, settled):
        env = {'HOME': str(w.remote), 'PATH': '/usr/bin:/bin:/usr/sbin:/sbin'}
        script = HERE.parent.parent / 'src/cli/ssh_resume/remote.sh'
        return subprocess.run(['sh', str(script), 'claim', token * 32, 'other', str(since), settled],
                              env=env, capture_output=True, text=True).stdout.strip()

    p.pump(3)
    age = int(time.monotonic() - born) + 60
    # 내 셸이 아직 안 떴을 수 있는 동안에는 하나뿐인 셸도 믿지 않는다.
    assert claim('a', age, '0') == 'wait'
    # 나보다 먼저 태어난 셸은 내 것이 아니다.
    assert claim('a', 0, '1') == 'wait'
    # 신원이 보이는데 다르면 끝까지 남의 것이다. 안 보이면 하나뿐인 셸을 고른다.
    visible = w.accept_env and os.path.isdir('/proc/self')
    assert claim('a', age, '1') == ('wait' if visible else 'claimed')
    if not visible:
        assert claim('b', age, '1') == 'wait', '주인 있는 셸을 또 골랐다'


def turned_off(w, how):
    w.config('ssh.reconnect-resume = false\n')
    p = w.open()
    p.ready()
    p.send('mkdir -p x && cd x')
    p.pump(4)
    w.drop(how)
    p.ready()
    assert p.ask('pwd').endswith('/r')
    assert not w.places().exists() and not w.markers() and not w.markers('.up')


def restricted(w, how):
    (w.root / 'restricted').touch()
    p = w.open()
    p.expect('restricted')
    p.pump(4)
    assert not w.markers()
    at = w.drop(how)[0]
    p.expect('This account is restricted', since=at)


def outage(w, how):
    p = w.open()
    p.ready()
    p.send('tmux -f /dev/null new-session -s work')
    p.expect(r'\[work')
    inside = p.ask('echo $$')
    w.wait_state('tmux')
    w.proxy.refuse = True
    at = w.drop(how)[0]
    # 연달아 세 번 바로 실패해도 포기하지 않는다. 노트북을 열고 Wi-Fi 가 붙기까지 몇 초는 늘 이렇다.
    p.expect(r'reconnecting in 8s \(attempt 4\)', 40, at)
    w.proxy.refuse = False
    back = len(p.text)
    p.send('')  # 맥에서는 Enter 가 남은 8초를 건너뛴다. 우분투의 /bin/sh(dash)는 못 건너뛰어 다 기다린다(§10.4).
    p.expect(r'\[work', 6 if sys.platform == 'darwin' else 20, back)
    p.pump(1)
    assert p.ask('echo $$') == inside, 'tmux 안의 셸이 바뀌었다'


def outage_early(w, how):
    # 시계를 멈춰 모든 접속이 «2초를 못 넘긴» 것으로 보이게 한다. 붙자마자 끊긴 접속과 같다. 인증까지 갔으므로 포기하면 안 된다.
    clock = w.root / 'bin/date'
    clock.write_text('#!/bin/sh\necho 100\n')
    clock.chmod(0o755)
    p = w.open()
    p.ready()
    end = time.monotonic() + 1
    while not w.markers('.up'):
        assert time.monotonic() < end, '붙었다는 표식이 안 섰다'
        p.pump(0.02)
    w.proxy.refuse = True
    at = w.drop(how)[0]
    p.expect(r'reconnecting in 8s \(attempt 4\)', 40, at)
    w.proxy.refuse = False
    p.send('')
    p.ready()
    p.send('exit')
    assert p.finished(15) == 0
    assert not w.markers('') and not w.markers('.up'), '표식이 남았다'


def remote_command(w, how):
    p = w.open()
    p.ready()
    p.send('mkdir -p x && cd x')
    w.wait_state('shell', text='/r/x')
    # 설정에 RemoteCommand 가 있으면 명령을 덧붙일 수 없다. 원래대로 붙어야 한다(ssh 가 255 로 거절하면 영영 못 붙는다).
    w.write_ssh_config(' RemoteCommand echo from-config; exec sh\n RequestTTY yes\n')
    at = w.drop(how)[0]
    p.expect('from-config', since=at)


def closed_tab(w, how):
    p = w.open()
    p.ready()
    w.wait_state('shell')
    assert w.markers()
    w.panes.remove(p)
    p.close()
    time.sleep(1.5)
    assert not w.markers() and not w.markers('.up'), w.markers() + w.markers('.up')
    assert not [l for l in w.leftovers() if '__ssh-resume-watch' in l], w.leftovers()


CASES = {f.__name__: f for f in (folder, tmux, tmux_exec, tmux_gone, claude, codex, codex_twins, two_panes, opened_together, claim_rules, turned_off, restricted, outage, outage_early, remote_command, closed_tab)}


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--cli', required=True)
    parser.add_argument('--shell', default='/bin/zsh' if os.path.exists('/bin/zsh') else '/bin/bash')
    parser.add_argument('--no-accept-env', action='store_true', help='서버가 LC_* 를 받지 않는 경우')
    parser.add_argument('--drop', choices=('cut', 'freeze'))
    parser.add_argument('cases', nargs='*', default=[])
    args = parser.parse_args()
    if not SSHD:
        raise SystemExit('sshd 가 없다')
    failed = []
    for name in args.cases or CASES:
        for how in [args.drop] if args.drop else ['cut', 'freeze']:
            began = time.monotonic()
            w = World(str(Path(args.cli).resolve()), args.shell, not args.no_accept_env)
            error = None
            try:
                CASES[name](w, how)
            except Exception as e:  # 한 경우가 실패해도 나머지를 본다
                error = e
            left = w.close()
            if left and not error:
                error = AssertionError(f'남은 프로세스: {left}')
            print(f'{"FAIL" if error else "ok  "} {name}/{how} {time.monotonic() - began:.1f}s' + (f'\n{error}' if error else ''), flush=True)
            if error:
                failed.append(f'{name}/{how}')
    if failed:
        raise SystemExit('실패: ' + ', '.join(failed))


if __name__ == '__main__':
    main()
