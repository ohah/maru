#!/usr/bin/env python3
"""Opt-in macOS playback test in an isolated Maru browser. Requires ffmpeg with libx264 and libvpx."""
import argparse
import http.server
import importlib.util
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import tempfile
import threading
import time


def lifecycle():
    # The fixture copies its driver into the temporary HOME and boots a real CLI pane.
    path = Path(__file__).with_name('test-agent-hub-lifecycle-app.py')
    if not path.is_file():
        path = path.with_name('lifecycle.py')
    spec = importlib.util.spec_from_file_location('media_lifecycle', path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


base = lifecycle()
PAGE = b'''<!doctype html><title>Maru media</title><div id="players" style="display:grid;grid-template-columns:repeat(2, min(46vw,160px))"></div>
<script>
const results = {};
function player(name) {
  const v = document.createElement('video');
  v.muted = true; v.playsInline = true; v.style.cssText = 'width:100%;height:min(40vh,90px)';
  document.getElementById('players').append(v);
  const r = results[name] = {frames: 0, time: 0};
  // For the silent AAC control verify the playback clock separately from video frames.
  v.ontimeupdate = () => {
    r.position = v.currentTime;
    r.totalFrames = v.getVideoPlaybackQuality().totalVideoFrames;
    r.width = v.videoWidth;
  };
  const frame = (now, metadata) => {
    if (r.frames === 0) r.first = metadata.mediaTime;
    r.frames++;
    r.time = metadata.mediaTime;
    v.requestVideoFrameCallback(frame);
  };
  // Register on the active player. HLS can replace the initial media backend on load.
  if (name !== 'aac') v.addEventListener('playing', () => v.requestVideoFrameCallback(frame), {once:true});
  v.onerror = () => r.error = v.error.message || String(v.error.code);
  return v;
}
async function start(name, path) {
  const v = player(name);
  try {
    if (name === 'mse') {
      // Require actual playback of the fragmented stream, even when MIME support is advertised.
      const source = new MediaSource();
      v.src = URL.createObjectURL(source);
      await new Promise(resolve => source.addEventListener('sourceopen', resolve, {once:true}));
      const sb = source.addSourceBuffer('video/mp4; codecs="avc1.42C01E,mp4a.40.2"');
      const reader = (await fetch(path)).body.getReader();
      let playing;
      while (true) {
        const {done, value} = await reader.read();
        if (done) break;
        const appended = new Promise(resolve => sb.addEventListener('updateend', resolve, {once:true}));
        sb.appendBuffer(value);
        await appended;
        if (!playing && sb.buffered.length)
          playing = v.play().catch(e => { results[name].error = e.name; });
      }
      source.endOfStream();
      await playing;
      return;
    } else {
      v.src = path;
    }
    await v.play();
  } catch (e) { results[name].error = e.name; }
}
start('webm', 'control.webm');
start('mp4', 'video.mp4');
start('mse', 'fragmented.mp4');
start('hls', 'live.m3u8');
start('aac', 'audio.m4a');
window.mediaResult = results;
</script>'''


def generate(folder):
    # All media is synthetic. The HLS playlist is published incrementally below.
    def ff(*args):
        subprocess.run(['ffmpeg', '-nostdin', '-v', 'error', *args], cwd=folder, check=True, timeout=60)

    pattern = ['-f', 'lavfi', '-i', 'testsrc2=size=320x180:rate=24']
    ff(*pattern, '-t', '4', '-c:v', 'libvpx-vp9', '-deadline', 'realtime', 'control.webm')
    ff(*pattern, '-f', 'lavfi', '-i', 'anullsrc=cl=stereo:r=48000', '-t', '26', '-c:a', 'aac',
       '-c:v', 'libx264', '-profile:v', 'baseline', '-level', '3.0', '-g', '24', '-sc_threshold', '0',
       '-movflags', '+faststart', 'video.mp4')
    copy = ['-i', 'video.mp4', '-c', 'copy']
    ff(*copy, '-vn', '-t', '4', 'audio.m4a')
    ff(*copy, '-movflags', 'empty_moov+default_base_moof+frag_keyframe', 'fragmented.mp4')
    ff(*copy, '-f', 'hls', '-hls_time', '1', '-hls_list_size', '0', '-hls_segment_filename', 'part%d.ts', 'all.m3u8')
    return {path.name: path.read_bytes() for path in folder.iterdir() if path.suffix in ('.webm', '.mp4', '.m4a', '.ts')}


def serve(media):
    token = '/' + secrets.token_hex(16) + '/'
    started = None
    requested = set()
    playlists = set()

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            nonlocal started
            if not self.path.startswith(token):
                return self.send_error(404)
            name = self.path[len(token):]
            if name == '':
                data, mime = PAGE, 'text/html'
            elif name == 'live.m3u8':
                # No ENDLIST. New TS segments appear only when the player reloads the playlist.
                if started is None:
                    started = time.monotonic()
                first = min(19, int(time.monotonic() - started))
                playlists.add(first)
                items = ''.join(f'#EXTINF:1.0,\npart{i}.ts\n' for i in range(first, first + 5))
                data = (f'#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:1\n'
                        f'#EXT-X-MEDIA-SEQUENCE:{first}\n' + items).encode()
                mime = 'application/vnd.apple.mpegurl'
            elif name in media:
                data = media[name]
                mime = {'.m4a': 'audio/mp4', '.mp4': 'video/mp4', '.webm': 'video/webm', '.ts': 'video/mp2t'}[Path(name).suffix]
                if name.endswith('.ts'):
                    requested.add(name)
            else:
                return self.send_error(404)
            # WebKit starts MP4 loads with a small byte-range request.
            a, b = 0, len(data) - 1
            interval = re.fullmatch(r'bytes=([0-9]{1,15})-([0-9]{0,15})', self.headers.get('Range', ''))
            if interval:
                a, b = int(interval[1]), min(b, int(interval[2] or b))
                if a > b:
                    return self.send_error(416)
                self.send_response(206)
                self.send_header('Content-Range', f'bytes {a}-{b}/{len(data)}')
            else:
                self.send_response(200)
            self.send_header('Cache-Control', 'no-store')
            self.send_header('Content-Type', mime)
            self.send_header('Accept-Ranges', 'bytes')
            self.send_header('Content-Length', str(b - a + 1))
            self.end_headers()
            try:
                self.wfile.write(data[a:b + 1])
            except (BrokenPipeError, ConnectionResetError):
                pass

    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    return server, f'http://127.0.0.1:{server.server_port}{token}', playlists, requested


def exercise(root, runtime, driver, panes, args, app, launch):
    def browser(*cmd):
        r = driver.ask('browser', *cmd, ok=False)
        if r['code'] != 0:
            if 'not ready' in r.get('stdout', ''):
                return None
            raise RuntimeError(r)
        return r['stdout']

    match = base.wait(lambda: re.search(r'^surface (\d+) .*engine=(\w+)', browser('list') or '', re.M))
    if match[2] != args.engine:
        raise RuntimeError(f'Expected {args.engine}, got {match[2]}')
    if args.sidecar:
        # A hardened app can ignore MARU_WEB_OSR_DIR and run a Homebrew install instead.
        expected = 'browser engine: chromium (' + str(Path(args.sidecar).resolve()) + ')'
        if expected not in (root / 'app-seed.log').read_text(errors='replace'):
            raise RuntimeError('The app did not select the requested sidecar')
    sid = match[1]
    with tempfile.TemporaryDirectory() as tmp:
        media = generate(Path(tmp))
    server, url, playlists, parts = serve(media)
    with server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            base.wait(lambda: browser('navigate', '--surface', sid, url), 30)
            end = time.monotonic() + 14
            while True:
                raw = browser('exec', '--surface', sid, 'window.mediaResult || {}')
                result = json.loads(raw or '{}')
                ok = all(result.get(k, {}).get('frames', 0) >= 10 and result[k].get('width') == 320
                         and result[k]['time'] - result[k]['first'] >= 1.5
                         and not result[k].get('error') for k in ('mp4', 'webm', 'hls', 'mse'))
                audio = result.get('aac', {})
                passed = (ok and audio.get('position', 0) >= 1.5 and not audio.get('error')
                          and len(playlists) >= 2 and len(parts) >= 6)
                if passed or time.monotonic() >= end:
                    break
                time.sleep(.3)
        finally:
            server.shutdown()
    report = dict(engine=args.engine, video=result, playlists=sorted(playlists), segments=sorted(parts), passed=passed)
    base.publish_json(root / 'result.json', report)
    print(json.dumps(report))
    if not passed:
        raise SystemExit(1)


if __name__ == '__main__':
    if len(sys.argv) > 1 and sys.argv[1] == '--pane':
        base.pane(Path(sys.argv[2]), sys.argv[3])
    else:
        parser = argparse.ArgumentParser(description=__doc__)
        for key in ('app', 'cli', 'output'):
            parser.add_argument('--' + key, required=True)
        parser.add_argument('--sidecar', help='Chromium install tree to test. Without this option, test WebKit.')
        args = parser.parse_args()
        args.engine = 'chromium' if args.sidecar else 'webkit'
        args.scenario = 'browser-media'
        args.extra_config = f'notifications.update-check = false\nbrowser.engine = {args.engine}\n'
        for key in list(os.environ):
            if key.startswith('MARU_'):
                del os.environ[key]
        if args.sidecar:
            os.environ['MARU_WEB_OSR_DIR'] = str(Path(args.sidecar).resolve(strict=True))
        os.environ['MARU_WEB_PANEL'] = '1'
        base.run(args, exercise=exercise, driver_file=__file__)
