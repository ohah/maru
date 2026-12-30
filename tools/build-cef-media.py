#!/usr/bin/env python3
"""Local, opt-in macOS CEF build and playback check. Never installs or publishes a binary."""
import argparse
import hashlib
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
COMMIT = 'ee5e2fa6b9f1e76853dbb0e88f866bbbca58ee78'
AUTOMATE_SHA256 = '94d3ddd1e0d35482132f45dc101a593c9371b6eb2d8ff4af6cfe2734d2e48c6a'
GN_ARGS = 'is_official_build=true proprietary_codecs=true ffmpeg_branding=Chrome'


def version():
    # A CEF update must explicitly refresh the source pin and automation script.
    text = (ROOT / 'tools/cef-sdk-fetch.sh').read_text()
    match = re.search(r'^version="([^"]+\+g([0-9a-f]+)\+chromium-\d+\.\d+\.(\d+)\.\d+)"$', text, re.M)
    if not match or match[2] != COMMIT[:7]:
        raise SystemExit('Review media build pins for the new CEF SDK.')
    return match[1], match[3]


def build_sdk(folder, branch, arch):
    # Keep the large checkout and per-build cache away from the verified binary SDK.
    script = folder / 'automate-git.py'
    url = f'https://raw.githubusercontent.com/chromiumembedded/cef/{COMMIT}/tools/automate/automate-git.py'
    subprocess.run(['curl', '--proto', '=https', '-fsSL', '--max-filesize', '1048576',
                    '--output', script, url], check=True)
    if hashlib.sha256(script.read_bytes()).hexdigest() != AUTOMATE_SHA256:
        raise SystemExit('Unexpected CEF build script digest.')
    env = dict(os.environ, GN_DEFINES=GN_ARGS, GN_OUT_CONFIGS=f'Release_GN_{arch}',
               GIT_CACHE_PATH=str(folder / 'git-cache'))
    subprocess.run([sys.executable, '-I', script, '--download-dir=' + str(folder / 'checkout'),
                    '--branch=' + branch, '--checkout=' + COMMIT, '--' + arch + '-build',
                    '--no-chromium-history', '--no-debug-build', '--with-pgo-profiles',
                    '--minimal-distrib-only', '--distrib-subdir=maru', '--no-distrib-archive',
                    '--no-distrib-docs', '--no-distrib-symbols'], cwd=folder, env=env, check=True)
    src = folder / 'checkout/chromium/src'
    args = (src / 'out' / f'Release_GN_{arch}' / 'args.gn').read_text()
    for key, val in [('proprietary_codecs', 'true'), ('ffmpeg_branding', '"Chrome"')]:
        if not re.search(rf'^\s*{key}\s*=\s*{val}\s*$', args, re.M):
            raise SystemExit(f'Generated CEF configuration is missing {key}={val}')
    return src / 'cef/binary_distrib/maru_minimal'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True, help='New directory on the build volume')
    parser.add_argument('--app', type=Path, required=True, help='Development Maru.app bundle')
    parser.add_argument('--sdk', type=Path, help='Test a trusted, already built SDK instead of compiling CEF')
    args = parser.parse_args()
    version_string, branch = version()
    arch = {'arm64': 'arm64', 'x86_64': 'x64'}.get(platform.machine())
    if sys.platform != 'darwin' or not arch:
        parser.error('Use a macOS arm64 or x86_64 build host.')
    folder = args.output.absolute()
    if folder.is_symlink() or folder.exists() or not folder.parent.is_dir():
        parser.error('Choose a new output directory with an existing parent.')
    folder = folder.resolve()
    binary = args.app.resolve() / 'Contents/MacOS'
    for name in ('maru-macos-app', 'maru'):
        if not (binary / name).is_file() or not os.access(binary / name, os.X_OK):
            parser.error(f'Missing executable {binary / name}')
    for tool in ('ffmpeg', 'zig'):
        if not shutil.which(tool):
            parser.error(f'Missing {tool} in PATH')
    if not args.sdk:
        # Upstream automate-git constructs unquoted commands for several build paths.
        if any(c.isspace() for c in str(folder) + sys.executable):
            parser.error('CEF source build paths must not contain whitespace.')
        if shutil.disk_usage(folder.parent).free < 200_000_000_000:
            parser.error('Allow at least 200 GB on the CEF build volume or use --sdk.')
    folder.mkdir(mode=0o700)
    sdk = args.sdk.resolve() if args.sdk else build_sdk(folder, branch, arch)
    version_header = sdk / 'include/cef_version.h'
    if not version_header.is_file():
        raise SystemExit(f'Missing SDK header {version_header}')
    header = version_header.read_text().splitlines()
    if (f'#define CEF_VERSION "{version_string}"' not in header or
            f'#define CEF_COMMIT_HASH "{COMMIT}"' not in header):
        raise SystemExit('This SDK does not match the pinned CEF version and commit.')
    # A separate prefix prevents the dist step from cleaning the normal sidecar install.
    prefix = folder / 'stage'
    subprocess.run(['zig', 'build', 'web-sidecar-dist', '-Doptimize=ReleaseFast',
                    '-Dcef-sdk=' + str(sdk), '--prefix', prefix], cwd=ROOT, check=True)
    run = subprocess.run([sys.executable, '-I', '-B', ROOT / 'tools/test-browser-media-app.py',
                          '--app', binary / 'maru-macos-app', '--cli', binary / 'maru',
                          '--output', folder / 'playback', '--sidecar', prefix / 'maru-chromium'],
                         cwd=ROOT)
    if run.returncode:
        raise SystemExit(f'Media acceptance failed. See {folder / "playback"}')


if __name__ == '__main__':
    main()
