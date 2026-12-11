#!/usr/bin/env python3
"""Exercise the actual app socket from its foreground PTY, without touching the user's profile.

The child-pane mode is intentionally not a fake socket server. OS caller proof, product input
ownership and AppKit dispatch run unchanged. Artifacts include every request and response.
"""
import base64
import traceback
import argparse
import json
import os
from pathlib import Path
import select
import signal
import socket
import shlex
import subprocess
import sys
import time
# HOME 보다 먼저 읽혀 격리 HOME 을 앞지르는 환경변수 — 물려받으면 시험 앱이 사용자의 진짜 훅(`CLAUDE_CONFIG_DIR`·`CODEX_HOME`)·
# 캐시·설정(`XDG_*`·`MARU_CONFIG`)에 쓴다. 앱을 띄우는 대본들의 `unset` 줄·build.zig `home_overriding_env` 와 같은 목록이다.
HOME_OVERRIDING_ENV = ('CLAUDE_CONFIG_DIR', 'CODEX_HOME', 'XDG_CACHE_HOME', 'XDG_CONFIG_HOME',
                       'XDG_DATA_HOME', 'XDG_STATE_HOME', 'MARU_CONFIG', 'MARU_PANE_ID')


def pane(root, cli):
    root = Path(root)
    try:
        claim = os.open(root / "claimed", os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        os.close(claim)
    except FileExistsError:
        if (root / "generate-large").exists():
            for i in range(8000):
                print(f"CAPTURE_{i:05d}_" + "x" * 65, flush=False)
            print("CAPTURE_COMPLETE_한글", flush=True)
        subprocess.Popen(["/bin/sleep", "300"])
        print("FIXTURE_READY", flush=True)
        was_raw = False
        while True:
            if (root / "generate-raw").exists():
                sys.stdout.buffer.write(b"RAW_BEGIN\x1b[31m\x00\xffRAW_END\n")
                sys.stdout.buffer.flush()
                was_raw = True
            elif was_raw:
                (root / "raw-stopped").touch()
                was_raw = False
            if (root / "change-cwd").exists():
                target = root / "changed-cwd"
                if os.getcwd() != str(target):
                    os.chdir(target)
                    sys.stdout.buffer.write(("\x1b]7;file://localhost"+str(target)+"\x07").encode())
                    sys.stdout.buffer.flush()
            time.sleep(.1)
    env = dict(os.environ, HOME=str(root / "home"), XDG_CACHE_HOME=str(root / "cache"))
    records = []

    def mcp_line(process):
        data = bytearray()
        deadline = time.monotonic() + 15
        while b"\n" not in data:
            left = deadline - time.monotonic()
            assert left > 0 and select.select([process.stdout], [], [], left)[0], "MCP response timeout"
            chunk = os.read(process.stdout.fileno(), 65536)
            assert chunk, "MCP EOF before response"
            data.extend(chunk)
            assert len(data) <= 16 * 1024 * 1024, "MCP response exceeded fixture bound"
        return json.loads(data)

    def command(*args, ok=True):
        started = time.monotonic()
        try:
            p = subprocess.run([cli, *map(str, args)], env=env, text=True, capture_output=True, timeout=15)
        except subprocess.TimeoutExpired:
            if (root / "app.pid").exists():
                subprocess.run(["sample", (root / "app.pid").read_text(), "2", "-file", str(root / "timeout.sample.txt")], capture_output=True, timeout=8)
            raise
        record = dict(args=args, code=p.returncode, elapsed_ms=(time.monotonic()-started)*1000, stdout=p.stdout, stderr=p.stderr)
        records.append(record)
        (root / "requests.json").write_text(json.dumps(records, ensure_ascii=False, indent=2))
        if ok and p.returncode != 0:
            raise AssertionError(record)
        value = json.loads(p.stdout)
        if ok and "error" in value:
            raise AssertionError(record)
        return value.get("result", value)

    try:
        # Startup discovery is bounded; the terminal starts before the first control-server tick.
        for _ in range(40):
            p = subprocess.run([cli, "windows", "list"], env=env, text=True, capture_output=True, timeout=3)
            if p.returncode == 0:
                break
            time.sleep(.25)
        windows = command("windows", "list")["windows"]
        assert len(windows) == 1, windows
        window = windows[0]["window"]
        panes = command("panes", "list")
        caller = panes[0]["surface"]
        command("session", "capture", caller)
        new_id = command("pane", "split", caller, "horizontal")["id"]
        assert new_id != caller
        # Nothing has subscribed to this PTY yet: read its already-produced bytes.
        deadline = time.monotonic() + 3
        while True:
            historical = command("session", "read-output", new_id, "0", "--max-bytes=5")
            epoch = historical["epoch"]
            assert len(epoch) == 32 and not historical["gap"], historical
            rest = command("session", "read-output", new_id, historical["next_offset"], "--epoch=" + epoch)
            if b"FIXTURE_READY" in base64.b64decode(historical["data"], validate=True) + base64.b64decode(rest["data"], validate=True):
                break
            assert time.monotonic() < deadline, (historical, rest)
            time.sleep(.05)
        for offset, supplied in [(1, None), (0, "0" * 32), (0, "abc")]:
            rejected = command("session", "read-output", new_id, offset, *([] if supplied is None else ["--epoch=" + supplied]), ok=False)
            assert "error" in rejected, rejected
        (root / "raw-history.json").write_text(json.dumps(dict(first=historical, rest=rest)))
        empty = command("session", "subscribe-output", new_id, "--duration-ms=40")
        assert empty["bytes"] == len(base64.b64decode(empty["data"], validate=True)), empty
        (root / "generate-raw").touch()
        raw = command("session", "subscribe-output", new_id, "--duration-ms=1500")
        decoded = base64.b64decode(raw["data"], validate=True)
        assert b"RAW_BEGIN\x1b[31m\x00\xffRAW_END" in decoded and len(decoded) == raw["bytes"], raw
        (root / "raw-output.json").write_text(json.dumps(raw, indent=2))
        historical = command("session", "read-output", new_id, 0)
        assert b"RAW_BEGIN\x1b[31m\x00\xffRAW_END" in base64.b64decode(historical["data"], validate=True), historical

        mcp = subprocess.Popen([cli, "mcp"], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            mcp.stdin.write(json.dumps(dict(jsonrpc="2.0", id="raw", method="tools/call",
                params=dict(name="session_subscribe_output", arguments=dict(id=new_id, duration_ms=1000)))) + "\n")
            mcp.stdin.flush()
            reply = mcp_line(mcp)
            assert reply["id"] == "raw" and not reply["result"].get("isError", False), reply
            raw_mcp = json.loads(reply["result"]["content"][0]["text"])["result"]
            assert b"RAW_BEGIN\x1b[31m\x00\xffRAW_END" in base64.b64decode(raw_mcp["data"], validate=True), reply
            (root / "raw-mcp.json").write_text(json.dumps(reply, indent=2))
            mcp.stdin.write(json.dumps(dict(jsonrpc="2.0", id="history", method="tools/call",
                params=dict(name="session_read_output", arguments=dict(id=new_id, offset=0)))) + "\n")
            mcp.stdin.flush()
            reply = mcp_line(mcp)
            assert reply["id"] == "history" and not reply["result"].get("isError", False), reply
            history_mcp = json.loads(reply["result"]["content"][0]["text"])["result"]
            assert history_mcp["epoch"] == epoch, history_mcp
            assert b"RAW_BEGIN\x1b[31m\x00\xffRAW_END" in base64.b64decode(history_mcp["data"], validate=True)
            (root / "raw-history-mcp.json").write_text(json.dumps(reply, indent=2))

        finally:
            mcp.stdin.close()
            mcp.wait(timeout=5)
        for tool, arguments in [("session_subscribe_output", dict(id=new_id, duration_ms=30000)), ("events_subscribe", dict(duration_ms=30000))]:
            mcp = subprocess.Popen([cli, "mcp"], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            try:
                mcp.stdin.write(json.dumps(dict(jsonrpc="2.0", id="held", method="tools/call", params=dict(name=tool, arguments=arguments))) + "\n")
                mcp.stdin.flush()
                time.sleep(.3)
                mcp.stdin.write(json.dumps(dict(jsonrpc="2.0", id="ping", method="ping")) + "\n")
                mcp.stdin.flush()
                assert mcp_line(mcp)["id"] == "ping"
                started = time.monotonic()
                mcp.stdin.write(json.dumps(dict(jsonrpc="2.0", method="notifications/cancelled", params=dict(requestId="held"))) + "\n")
                mcp.stdin.write(json.dumps(dict(jsonrpc="2.0", id="fresh", method="tools/call", params=dict(name="panes_list", arguments={}))) + "\n")
                mcp.stdin.flush()
                reply = mcp_line(mcp)
                assert reply["id"] == "fresh" and not reply["result"].get("isError", False), reply
                assert time.monotonic()-started < 5
                (root / (tool+"-cancel.json")).write_text(json.dumps(reply, indent=2))
            finally:
                mcp.stdin.close()
                mcp.wait(timeout=5)
        # Native wire proof: wait for ACK, then move only this fixture's PTY foreground group.
        # The stream must revoke an already admitted caller before reporting success.
        for method, params, terminal in [
            ("session.subscribeOutput", dict(id=new_id, duration_ms=3000), "session.output.complete"),
            ("events.subscribe", dict(duration_ms=3000), "events.complete")]:
            connection = socket.socket(socket.AF_UNIX)
            connection.settimeout(8)
            connection.connect(str(next((root / "cache/maru/control").glob("*.sock"))))
            connection.sendall((json.dumps(dict(jsonrpc="2.0", method="auth.self", params=dict(surface_id=caller)))+"\n"+
                json.dumps(dict(jsonrpc="2.0", id="revoke", method=method, params=params))+"\n").encode())
            frames = []
            stream = connection.makefile("rb")
            while True:
                frame = json.loads(stream.readline())
                frames.append(frame)
                if frame.get("id") == "revoke":
                    assert "result" in frame, frames
                    break
            original_group = os.tcgetpgrp(0)
            previous_signal = signal.signal(signal.SIGTTOU, signal.SIG_IGN)
            holder = subprocess.Popen(["/bin/sleep", "8"], preexec_fn=os.setpgrp)
            try:
                os.tcsetpgrp(0, holder.pid)
                while True:
                    frame = json.loads(stream.readline())
                    frames.append(frame)
                    if frame.get("method") == terminal:
                        assert frame["params"]["status"] == "unauthorized", frames
                        break
            finally:
                os.tcsetpgrp(0, original_group)
                signal.signal(signal.SIGTTOU, previous_signal)
                holder.terminate()
                holder.wait(timeout=3)
                stream.close()
                connection.close()
                (root / ("origin-revocation.json" if method == "session.subscribeOutput" else "event-origin-revocation.json")).write_text(json.dumps(frames, indent=2))
        (root / "generate-raw").unlink()
        deadline = time.monotonic()+3
        while not (root / "raw-stopped").exists():
            assert time.monotonic() < deadline
            time.sleep(.02)
        slots = []
        quota_frames = []
        try:
            for index in range(9):
                connection = socket.socket(socket.AF_UNIX)
                connection.settimeout(8)
                connection.connect(str(next((root / "cache/maru/control").glob("*.sock"))))
                stream = connection.makefile("rb")
                slots.append((connection, stream))
                connection.sendall((json.dumps(dict(jsonrpc="2.0", method="auth.self", params=dict(surface_id=caller)))+"\n"+
                    json.dumps(dict(jsonrpc="2.0", id="quota", method="session.subscribeOutput", params=dict(id=new_id, duration_ms=10000)))+"\n").encode())
                while True:
                    response = json.loads(stream.readline())
                    if response.get("id") == "quota": break
                quota_frames.append(response)
                if index < 8: assert "result" in response, quota_frames
                else: assert response["error"]["code"] == -32007, quota_frames
            command("panes", "list")
        finally:
            for connection, stream in slots:
                stream.close()
                connection.close()
            (root / "subscription-quota.json").write_text(json.dumps(quota_frames, indent=2))
        deadline = time.monotonic()+3
        while True:
            after_disconnect = command("session", "subscribe-output", new_id, "--duration-ms=20", ok=False)
            if "error" not in after_disconnect: break
            assert time.monotonic() < deadline, after_disconnect
            time.sleep(.05)
        assert isinstance(command("events", "subscribe", "--duration-ms=40")["events"], list)
        connection = socket.socket(socket.AF_UNIX)
        connection.settimeout(8)
        connection.connect(str(next((root / "cache/maru/control").glob("*.sock"))))
        stream = connection.makefile("rb")
        immediate_events = []
        try:
            connection.sendall((json.dumps(dict(jsonrpc="2.0", method="auth.self", params=dict(surface_id=caller)))+"\n"+
                json.dumps(dict(jsonrpc="2.0", id="live", method="events.subscribe", params=dict(duration_ms=4000)))+"\n").encode())
            while True:
                frame = json.loads(stream.readline())
                immediate_events.append(frame)
                if frame.get("id") == "live":
                    assert "result" in frame, immediate_events
                    break
            immediate_editor = command("session", "spawn", new_id, "editor")["id"]
            for expected in ["created", "closed"]:
                if expected == "closed": command("session", "close", immediate_editor)
                while True:
                    frame = json.loads(stream.readline())
                    immediate_events.append(frame)
                    assert frame.get("method") != "events.complete", immediate_events
                    params = frame.get("params", {})
                    if params.get("kind") == expected and params["surface"]["id"]["surface_id"] == immediate_editor: break
            (root / "changed-cwd").mkdir()
            (root / "change-cwd").touch()
            while True:
                frame = json.loads(stream.readline())
                immediate_events.append(frame)
                assert frame.get("method") != "events.complete", immediate_events
                params = frame.get("params", {})
                if frame.get("method") == "session.cwdChanged" and params["surface"]["id"]["surface_id"] == new_id:
                    assert params["surface"]["cwd"] == str(root / "changed-cwd"), params
                    break
            (root / "change-cwd").unlink()
        finally:
            stream.close()
            connection.close()
            (root / "immediate-events.json").write_text(json.dumps(immediate_events, indent=2))
        watcher = subprocess.Popen([cli, "events", "subscribe", "--duration-ms=3000"], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            time.sleep(1.2)
            editor_id = command("session", "spawn", new_id, "editor")["id"]
            command("session", "close", editor_id)
            out, err = watcher.communicate(timeout=8)
            assert watcher.returncode == 0, (out, err)
            events = json.loads(out)["result"]
            (root / "events.json").write_text(json.dumps(events, indent=2))
            kinds = {event["kind"] for event in events["events"] if event["surface"]["id"]["surface_id"] == editor_id}
            assert {"created", "closed"} <= kinds, events
        finally:
            if watcher.poll() is None: watcher.kill(); watcher.wait()
        command("pane", "resize", new_id, ".6")
        command("session", "send-text", new_id, "--text=\r\nAUTOMATION_RAW_한글")
        deadline = time.monotonic() + 3
        while "AUTOMATION_RAW_한글" not in command("session", "capture", new_id)["text"]:
            assert time.monotonic() < deadline, "terminal output did not contain the exact sent text"
            time.sleep(.05)
        # CLI/MCP close ends the exact running target without the GUI running-job modal
        # (tools/test-automation-close-app.py owns the process-exit proof).
        def surface_ids():
            return {surface["id"] for pane in command("panes", "list") for surface in pane["surfaces"]}
        def closes(kind, target):
            response = command(kind, "close", target)
            assert response["status"] in ("closed", "closing") and response.get("id") == target, response
            deadline = time.monotonic() + 10
            while target in surface_ids():
                assert time.monotonic() < deadline, (kind, target, response)
                time.sleep(.05)
            assert not any(p["overlay_open"] for p in command("app", "state")), (kind, target)
        closes("session", new_id)
        assert caller in surface_ids()
        pane_target = command("pane", "split", caller, "horizontal")["id"]
        closes("pane", pane_target)
        assert caller in surface_ids()
        command("session", "focus", caller)
        command("window", "resize", window, "900", "650")
        command("window", "move", window, "80", "100")
        geometry = command("windows", "list")["windows"][0]
        assert abs(geometry["width"] - 900) < 2, geometry
        command("window", "fullscreen", window, "--enabled")
        deadline = time.monotonic() + 10
        while True:
            fullscreen = command("windows", "list")["windows"][0]
            if fullscreen["fullscreen"] and fullscreen["width"] > 900: break
            assert time.monotonic() < deadline, fullscreen
            time.sleep(.1)
        command("window", "fullscreen", window, "--no-enabled")
        deadline = time.monotonic() + 10
        while True:
            restored = command("windows", "list")["windows"][0]
            if not restored["fullscreen"] and abs(restored["width"]-900) < 2: break
            assert time.monotonic() < deadline, restored
            time.sleep(.1)
        command("workspace", "new", window)
        workspaces = command("workspaces", "list")
        assert len(workspaces) == 2, workspaces
        command("workspace", "rename", window, "1", "자동화 검증")
        assert command("workspaces", "list")[1]["name"] == "자동화 검증"
        command("workspace", "new", window)
        assert len(command("workspaces", "list")) == 3
        command("workspace", "focus", window, "0")
        workspace_close = command("workspace", "close", window, "2")
        assert workspace_close["status"] == "closing", workspace_close
        deadline = time.monotonic() + 10
        while len(command("workspaces", "list")) != 2:
            assert time.monotonic() < deadline, command("workspaces", "list")
            time.sleep(.05)
        assert command("workspaces", "list")[1]["name"] == "자동화 검증"
        assert not any(p["overlay_open"] for p in command("app", "state"))
        actions = command("app", "actions")
        assert actions
        command("app", "state")
        command("settings", "schema")
        schema = {field["key"]: field for field in command("settings", "schema")}
        for key, value in [("theme.min-contrast", 4.5), ("window.padding-top", 8), ("ui.language", "en"),
            ("theme.background", "#123456"), ("term-program", "fixture # = 한글")]:
            command("settings", "set", key, json.dumps(value, ensure_ascii=False))
            assert command("settings", "get", key)["value"] == value
            command("settings", "reset", key)
            assert command("settings", "get", key)["value"] == schema[key]["value"]
        assert len(command("settings", "get")) == len(schema)
        for key, value in [("theme.min-contrast", 22), ("window.padding-top", .25), ("ui.language", "bogus"), ("theme.background", "#ggg")]:
            before = (root / "config").read_bytes()
            rejected = command("settings", "set", key, json.dumps(value), ok=False)
            assert rejected["error"]["code"] == -32602
            assert (root / "config").read_bytes() == before
        command("settings", "set", "cursor.blink", "false")
        assert command("settings", "get", "cursor.blink")["value"] is False
        command("settings", "reset", "cursor.blink")
        assert command("settings", "get", "cursor.blink")["value"] is True
        before_invalid = (root / "config").read_bytes()
        invalid = command("settings", "set", "term-program", json.dumps("fixture\nwindow.quit-after-last-window-closed = false"), ok=False)
        assert invalid["error"]["code"] == -32602, invalid
        assert (root / "config").read_bytes() == before_invalid
        document = root / "editor.txt"
        document.write_text("original\n")
        command("app", "open-file", window, str(document))
        outside_pointer = command("app", "click", window, "90000", "220", ok=False)
        assert "error" in outside_pointer, outside_pointer
        for button in ["middle", "right"]:
            command("app", "click", window, "300", "220", "--button", button)
            command("app", "send-keys", window, "Escape")
        command("app", "click", window, "300", "220")
        command("app", "type", window, "--text=입력 검증 ")
        command("app", "state")
        command("app", "send-keys", window, "D-s")
        deadline = time.monotonic() + 3
        while "입력 검증 " not in document.read_text():
            if time.monotonic() >= deadline:
                command("app", "action", window, "editor_save")
                time.sleep(.2)
                raise AssertionError("editor UI input/save did not reach the actual file; catalog fallback content=" + document.read_text())
            command("app", "state")
            time.sleep(.05)
        saved = document.read_bytes()
        editor = next(surface["id"] for pane in command("panes", "list") for surface in pane["surfaces"] if surface["kind"] == "editor" and surface["active"])
        command("app", "type", window, "--text=dirty")
        guarded = command("session", "close", editor, ok=False)
        assert "UnsavedChanges" in json.dumps(guarded), guarded
        assert any(surface["id"] == editor for pane in command("panes", "list") for surface in pane["surfaces"])
        assert document.read_bytes() == saved
        assert not any(p["overlay_open"] for p in command("app", "state"))
        command("app", "send-keys", window, "D-z")
        command("app", "send-keys", window, "D-s")
        # The app routes overlay text through the active NSTextInputContext client, including
        # the immutable chrome-owner proxy, rather than bypassing it with a terminal write.
        command("app", "action", window, "toggle_settings")
        command("app", "type", window, "--text=cursor")
        assert any(p["input_focus"] == "settings" for p in command("app", "state"))
        for _ in range(3):
            command("app", "send-keys", window, "Escape")
            if not any(p["overlay_open"] for p in command("app", "state")):
                break
        else:
            raise AssertionError("settings overlay did not close")
        command("session", "focus", caller)
        command("session", "resize", caller, "100", "30")
        assert command("session", "capture", caller)["rows"] == 30
        fresh = command("session", "spawn", caller, "editor")["id"]
        command("session", "close", fresh)
        assert all(fresh != t["id"] for p in command("panes", "list") for t in p["surfaces"])
        command("session", "focus", caller)
        extra = command("pane", "split", caller, "vertical")["id"]
        command("pane", "move", extra, "1")
        assert any(p["workspace"] == 1 and any(t["id"] == extra for t in p["surfaces"]) for p in command("panes", "list"))
        command("pane", "focus", extra)
        command("session", "focus", caller)
        other_window = command("window", "new")["window"]
        other_pane = command("panes", "list", "--window", other_window)[0]["surface"]
        deadline = time.monotonic()+5
        while "FIXTURE_READY" not in command("session", "capture", other_pane)["text"]:
            assert time.monotonic() < deadline
            time.sleep(.05)
        command("window", "close", other_window)
        assert any(w["window"] == other_window for w in command("windows", "list")["windows"])
        assert any(p["window"] == other_window and p["overlay_open"] for p in command("app", "state"))
        command("app", "send-keys", other_window, "Escape")
        command("workspace", "move", window, "1", other_window)
        assert len(command("workspaces", "list", "--window", window)) == 1
        command("window", "minimize", other_window, "--enabled")
        assert any(w["window"] == other_window and w["minimized"] for w in command("windows", "list")["windows"])
        command("window", "minimize", other_window, "--no-enabled")
        command("window", "focus", window)
        # Settings are global: another window's active editor/overlay must protect write-back too.
        command("app", "action", other_window, "toggle_settings")
        command("app", "type", other_window, "--text=font")
        editing = command("app", "state")
        assert any(p["window"] == other_window and p["input_focus"] == "settings" for p in editing), editing
        assert all(p["window"] != window or p["input_focus"] != "settings" for p in editing), editing
        before = (root / "config").read_bytes()
        (root / "guarded-settings-before.txt").write_bytes(before)
        guarded_settings = command("settings", "set", "cursor.blink", "false", ok=False)
        (root / "guarded-settings-after.txt").write_bytes((root / "config").read_bytes())
        assert guarded_settings.get("error", {}).get("code") == -32007, guarded_settings
        assert (root / "config").read_bytes() == before
        command("app", "send-keys", other_window, "Escape")
        command("window", "focus", window)
        mcp = subprocess.Popen([cli, "mcp"], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            mcp.stdin.write(json.dumps(dict(jsonrpc="2.0", id="events", method="tools/call",
                params=dict(name="events_subscribe", arguments=dict(duration_ms=40)))) + "\n")
            mcp.stdin.flush()
            reply = mcp_line(mcp)
            assert not reply["result"].get("isError", False), reply
            assert "events" in json.loads(reply["result"]["content"][0]["text"])["result"]
            (root / "events-mcp.json").write_text(json.dumps(reply, indent=2))
        finally:
            mcp.stdin.close()
            mcp.wait(timeout=5)
        # One real MCP invocation from the same foreground ancestry; wait for the reply before EOF.
        mcp = subprocess.Popen([cli, "mcp"], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            mcp.stdin.write(json.dumps(dict(jsonrpc="2.0", id="parity", method="tools/call",
                params=dict(name="panes_list", arguments={}))) + "\n")
            mcp.stdin.flush()
            reply = mcp_line(mcp)
            assert reply["id"] == "parity" and not reply["result"].get("isError", False), reply
            (root / "mcp.json").write_text(json.dumps(reply, ensure_ascii=False, indent=2))
            assert json.loads(reply["result"]["content"][0]["text"])["result"] == command("panes", "list")
        finally:
            mcp.stdin.close()
            mcp.wait(timeout=5)
        (root / "generate-large").touch()
        large_id = command("session", "spawn", caller, "terminal")["id"]
        deadline = time.monotonic() + 10
        while True:
            large = command("session", "capture", large_id, "--scrollback")
            if "CAPTURE_COMPLETE_한글" in large["text"] and "FIXTURE_READY" in large["text"]:
                assert len(large["text"].encode()) > 512 * 1024, len(large["text"].encode())
                break
            assert time.monotonic() < deadline, "bulk PTY output did not complete"
            time.sleep(.1)
        viewport = command("session", "capture", large_id)["text"]
        owner_window = next(pane["window"] for pane in command("panes", "list") if any(surface["id"] == large_id for surface in pane["surfaces"]))
        command("app", "scroll", owner_window, "500", "250", "0", "80")
        deadline = time.monotonic()+3
        while command("session", "capture", large_id)["text"] == viewport:
            assert time.monotonic() < deadline, "scroll did not change the target viewport"
            time.sleep(.05)
        mcp = subprocess.Popen([cli, "mcp"], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            mcp.stdin.write(json.dumps(dict(jsonrpc="2.0", id="bulk", method="tools/call",
                params=dict(name="session_capture", arguments=dict(id=large_id, scrollback=True)))) + "\n")
            mcp.stdin.flush()
            reply = mcp_line(mcp)
            assert not reply["result"].get("isError", False), reply
            (root / "bulk-mcp.json").write_text(json.dumps(reply, ensure_ascii=False))
            assert json.loads(reply["result"]["content"][0]["text"])["result"] == large, "stable bulk CLI/MCP capture mismatch; inspect bulk-mcp.json and requests.json"
        finally:
            mcp.stdin.close()
            mcp.wait(timeout=5)
        browser_id = command("session", "spawn", caller, "browser")["id"]
        browser = subprocess.run([cli, "session", "get", str(browser_id)], env=env, capture_output=True, text=True, timeout=8)
        assert browser.returncode == 0 and f"[{browser_id}] web" in browser.stdout, browser.stdout
        (root / "browser-metadata.json").write_text(json.dumps(dict(code=browser.returncode, stdout=browser.stdout, stderr=browser.stderr)))
        nonterminal = command("session", "capture", browser_id, ok=False)
        assert "error" in nonterminal, nonterminal
        command("session", "focus", caller)
        (root / "result.json").write_text(json.dumps(dict(passed=True, caller=caller, window=window)))
    except Exception as exc:
        (root / "result.json").write_text(json.dumps(dict(passed=False, error=repr(exc), traceback=traceback.format_exc())))
    while True:
        time.sleep(10)


def run(root, app, cli, persistent=False):
    root = Path(root).resolve()
    root.mkdir(parents=True, exist_ok=False)
    (root / "home").mkdir()
    driver = root / "driver.py"
    driver.write_bytes(Path(__file__).read_bytes())
    script = root / "pane.sh"
    script.write_text("#!/bin/sh\nexec " + shlex.join([sys.executable, str(driver), "--pane", str(root), cli]) + "\n")
    script.chmod(0o700)
    (root / "config").write_text(f"shell.command = {script}\nshell.args =\nscrollback.lines = 20000\nsession.keep-alive-after-quit = {str(persistent).lower()}\n")
    env = {k: v for k, v in os.environ.items() if k not in HOME_OVERRIDING_ENV}
    env.update(HOME=str(root / "home"), CFFIXED_USER_HOME=str(root / "home"),
        XDG_CACHE_HOME=str(root / "cache"), XDG_CONFIG_HOME=str(root / "home/.config"),
        XDG_STATE_HOME=str(root / "state"), MARU_CONFIG=str(root / "config"),
        MARU_SESSION_HOST_ROOT=str(root / "host"), MARU_NO_WORKSPACE_RESTORE="1",
        CODEX_HOME=str(root / "codex"), CLAUDE_CONFIG_DIR=str(root / "claude"))
    env["MARU_IME_DEBUG"] = "1"
    env.pop("MARU_PANE_ID", None)
    with (root / "app.log").open("w") as log:
        process = subprocess.Popen([app], env=env, stdout=log, stderr=subprocess.STDOUT)
        (root / "app.pid").write_text(str(process.pid))
        try:
            deadline = time.monotonic() + 90
            while not (root / "result.json").exists():
                if process.poll() is not None:
                    raise AssertionError(f"app exited {process.returncode}; see {root / 'app.log'}")
                if time.monotonic() > deadline:
                    raise TimeoutError(f"pane did not finish; see {root}")
                time.sleep(.25)
            result = json.loads((root / "result.json").read_text())
            if result["passed"]:
                # Outside process copies a live target selector: it still must be unauthorized.
                outside = subprocess.run([cli, "window", "focus", str(result["window"])],
                    env=dict(env, MARU_PANE_ID=str(result["caller"])), capture_output=True, text=True, timeout=10)
                (root / "outside.json").write_text(json.dumps(dict(code=outside.returncode, stdout=outside.stdout, stderr=outside.stderr)))
                assert outside.returncode != 0 and json.loads(outside.stdout)["error"]["code"] == -32002
            assert result["passed"], result
            print(json.dumps(dict(passed=True, artifacts=str(root))))
        finally:
            # Snapshot this app's descendants before it exits and they become reparented.
            rows = subprocess.check_output(["ps", "-axo", "pid=,ppid="], text=True)
            children = {}
            for row in rows.splitlines():
                pid, parent = map(int, row.split())
                children.setdefault(parent, []).append(pid)
            owned = []
            def collect(pid):
                for child in children.get(pid, []):
                    collect(child)
                    owned.append(child)
            collect(process.pid)
            # Persistent hosts outlive the GUI and are reparented. Only owners of this fixture's
            # unique lock paths belong to this run; never find or kill hosts by process name.
            locks = list((root / "host").glob("**/owner.lock"))
            if locks:
                owners = subprocess.run(["lsof", "-t", *map(str, locks)], capture_output=True, text=True)
                for pid in set(map(int, owners.stdout.split())):
                    collect(pid)
                    owned.append(pid)
            process.terminate()
            for pid in owned:
                try:
                    os.kill(pid, 15)
                except ProcessLookupError:
                    pass
            try:
                process.wait(timeout=8)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "--pane":
        pane(sys.argv[2], sys.argv[3])
    else:
        parser = argparse.ArgumentParser()
        parser.add_argument("--output", required=True)
        parser.add_argument("--app", required=True)
        parser.add_argument("--cli", required=True)
        parser.add_argument("--persistent", action="store_true")
        args = parser.parse_args()
        run(args.output, str(Path(args.app).resolve()), str(Path(args.cli).resolve()), args.persistent)
