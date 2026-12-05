"""__slack_place_helper.py and __slack_msg.py against a stand-in for Slack.

The stand-in plays Slack's side of --remote-debugging-pipe: it reads DevTools
commands on fd 3, writes replies on fd 4 and logs every method it gets. The
helper must answer only "place", and only through the fixed read expression.
"""
import json
import os
import socket
import stat
import subprocess
import sys
import time
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[2] / "scripts"
HELPER = SCRIPTS / "__slack_place_helper.py"
MSG = SCRIPTS / "__slack_msg.py"

FAKE_SLACK = r'''#!/usr/bin/env python3
import json, os, sys
log = open(os.environ["FAKE_LOG"], "a")
log.write(json.dumps({"argv": sys.argv[1:]}) + "\n"); log.flush()
place = json.loads(os.environ["FAKE_PLACE"])
buf = b""
while True:
    chunk = os.read(3, 65536)
    if not chunk:
        break
    buf += chunk
    while b"\0" in buf:
        raw, buf = buf.split(b"\0", 1)
        msg = json.loads(raw)
        log.write(json.dumps(msg) + "\n"); log.flush()
        m = msg["method"]
        if m == "Target.getTargets":
            res = {"targetInfos": [{"type": "service_worker", "url": "https://app.slack.com/sw.js", "targetId": "W"},
                                   {"type": "page", "url": "https://app.slack.com/client/E1/C1", "targetId": "P"}]}
        elif m == "Target.attachToTarget":
            res = {"sessionId": "S-" + msg["params"]["targetId"]}
        elif m == "Runtime.evaluate":
            res = {"result": {"type": "object", "value": place}}
        else:
            res = None
        out = {"id": msg["id"], "result": res} if res is not None else {"id": msg["id"], "error": {"message": "unexpected"}}
        os.write(4, json.dumps(out).encode() + b"\0")
'''

PLACE = {"title": "t", "path": "/client/E1/C1/thread/C1-1.2", "team": "E1", "focused": True,
         "channel": "C1", "thread": "1796435626.970189", "label": "Reply to thread in infra-alerts",
         "words": "draft a reply ;;msg"}


def start(tmp_path, place=PLACE):
    fake = tmp_path / "slack"
    fake.write_text(FAKE_SLACK)
    fake.chmod(0o755)
    sock = tmp_path / "place.sock"
    log = tmp_path / "slack.log"
    env = {**os.environ, "SLACK_BIN": str(fake), "SLACK_PLACE_SOCK": str(sock),
           "FAKE_LOG": str(log), "FAKE_PLACE": json.dumps(place)}
    proc = subprocess.Popen([sys.executable, str(HELPER), "--user-data-dir=/x"], env=env)
    for _ in range(100):
        if sock.exists() and log.exists():
            break
        time.sleep(0.05)
    return proc, sock, log


def ask(sock, request):
    with socket.socket(socket.AF_UNIX) as s:
        s.settimeout(5)
        s.connect(str(sock))
        s.sendall(request)
        return json.loads(s.makefile().readline())


def methods(log):
    return [json.loads(l) for l in log.read_text().splitlines()]


def test_place_answers_through_the_fixed_expression_only(tmp_path):
    proc, sock, log = start(tmp_path)
    try:
        assert stat.S_IMODE(sock.stat().st_mode) == 0o600
        assert ask(sock, b"place\n") == PLACE
        assert ask(sock, b"place\n")["thread"] == "1796435626.970189"
        rows = methods(log)
        assert rows[0]["argv"] == ["--user-data-dir=/x", "--remote-debugging-pipe"]
        sent = [r["method"] for r in rows[1:]]
        assert set(sent) <= {"Target.getTargets", "Target.attachToTarget", "Runtime.evaluate"}
        evals = [r for r in rows[1:] if r["method"] == "Runtime.evaluate"]
        expr = evals[0]["params"]["expression"]
        assert all(e["params"]["expression"] == expr for e in evals)
        assert "data-thread-ts" not in expr and "threadTs" in expr  # reads the attribute, never writes
        for word in ("click(", "dispatchEvent", "execCommand", "innerHTML =", "chat.postMessage", "fetch("):
            assert word not in expr
        assert evals[0]["sessionId"] == "S-P"  # the client page, not the service worker
    finally:
        proc.terminate()
        proc.wait(5)


def test_any_other_request_is_refused_and_reaches_no_page(tmp_path):
    proc, sock, log = start(tmp_path)
    try:
        for req in (b"Runtime.evaluate\n", b'{"method":"Input.insertText"}\n', b"send hi\n", b"\n"):
            assert "error" in ask(sock, req)
        assert [r for r in methods(log)[1:]] == []
    finally:
        proc.terminate()
        proc.wait(5)


def test_socket_goes_when_slack_exits(tmp_path):
    fake = tmp_path / "slack"
    fake.write_text("#!/bin/sh\nsleep 0.5\n")
    fake.chmod(0o755)
    sock = tmp_path / "place.sock"
    env = {**os.environ, "SLACK_BIN": str(fake), "SLACK_PLACE_SOCK": str(sock)}
    assert subprocess.run([sys.executable, str(HELPER)], env=env, timeout=10).returncode == 0
    assert not sock.exists()


def test_msg_reports_the_place_and_strips_the_trigger(tmp_path):
    proc, sock, _ = start(tmp_path)
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    calls = tmp_path / "calls"
    for tool in ("xdotool", "notify-send", "xprop"):
        stub = bin_dir / tool
        stub.write_text(f'''#!/bin/sh\nif [ "$1" = getactivewindow ]; then echo 123; exit 0; fi\nif [ "{tool}" = xprop ]; then printf 'WM_CLASS = "%s"\n' "${{FAKE_WINDOW_CLASS:-Slack}}"; exit 0; fi\nprintf "%s\\n" "{tool} $*" >> "{calls}"\n''')
        stub.chmod(0o755)
    emitter = bin_dir / "emit"
    emit_log = tmp_path / "emit.json"
    emitter.write_text('#!/usr/bin/env python3\nimport json, os, sys\nopen(os.environ["EMIT_LOG"], "w").write(json.dumps(sys.argv[1:]))\n')
    emitter.chmod(0o755)
    env = {**os.environ, "SLACK_PLACE_SOCK": str(sock), "XDG_STATE_HOME": str(tmp_path / "state"),
           "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}", "SLACK_MSG_EMIT": str(emitter), "EMIT_LOG": str(emit_log)}
    try:
        out = subprocess.run([sys.executable, str(MSG), "6"], env=env, timeout=10)
        assert out.returncode == 0
        rec = json.loads((tmp_path / "state/slack-msg/debug.jsonl").read_text().splitlines()[-1])
        assert (rec["channel"], rec["thread"], rec["words"]) == ("C1", "1796435626.970189", "draft a reply")
        lines = calls.read_text().splitlines()
        assert lines[0].count("BackSpace") == 6
        assert lines[1] == "xdotool key --clearmodifiers ctrl+a BackSpace"  # all text goes, after the read
        assert len(lines) == 2  # no toast on success
        assert json.loads(emit_log.read_text()) == ["--source", "slack-msg", "--kind", "reply-request",
            "--title", "draft a reply", "--meta", "ch=C1", "--meta", "thread=1796435626.970189",
            "--meta", "how=page", "--meta", "label=Reply to thread in infra-alerts"]
        assert rec["emit"]["returncode"] == 0
    finally:
        proc.terminate()
        proc.wait(5)


def test_msg_toasts_emitter_failure_after_capture(tmp_path):
    proc, sock, _ = start(tmp_path)
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    calls = tmp_path / "calls"
    for tool in ("xdotool", "notify-send", "xprop"):
        stub = bin_dir / tool
        stub.write_text(f'''#!/bin/sh\nif [ "$1" = getactivewindow ]; then echo 123; exit 0; fi\nif [ "{tool}" = xprop ]; then printf 'WM_CLASS = "%s"\n' "${{FAKE_WINDOW_CLASS:-Slack}}"; exit 0; fi\nprintf "%s\\n" "{tool} $*" >> "{calls}"\n''')
        stub.chmod(0o755)
    clip = tmp_path / "clip"
    xclip = bin_dir / "xclip"
    xclip.write_text(f'#!/bin/sh\ncat > "{clip}"\n')
    xclip.chmod(0o755)
    emitter = bin_dir / "emit"
    emitter.write_text('#!/bin/sh\necho intake-unavailable >&2\nexit 7\n')
    emitter.chmod(0o755)
    env = {**os.environ, "SLACK_PLACE_SOCK": str(sock), "XDG_STATE_HOME": str(tmp_path / "state"),
           "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}", "SLACK_MSG_EMIT": str(emitter)}
    try:
        assert subprocess.run([sys.executable, str(MSG)], env=env, timeout=10).returncode == 1
        assert "intake-unavailable" in calls.read_text()
        # The composer was already emptied, so his words must survive on the clipboard.
        assert clip.read_text() == "draft a reply"
        assert "your words are on the clipboard" in calls.read_text()
        rec = json.loads((tmp_path / "state/slack-msg/debug.jsonl").read_text())
        assert rec["emit"]["returncode"] == 7
    finally:
        proc.terminate()
        proc.wait(5)


def test_msg_empty_top_level_uses_defaults(tmp_path):
    proc, sock, _ = start(tmp_path, {**PLACE, "thread": "", "words": ";;msg"})
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    for tool in ("xdotool", "notify-send", "xprop"):
        stub = bin_dir / tool
        stub.write_text('''#!/bin/sh\nif [ "$1" = getactivewindow ]; then echo 123; elif [ "$1" = -id ]; then echo 'WM_CLASS = "Slack"'; fi\nexit 0\n''')
        stub.chmod(0o755)
    emitter = bin_dir / "emit"
    emitter.write_text('#!/usr/bin/env python3\nimport json, os, sys\nopen(os.environ["EMIT_LOG"], "w").write(json.dumps(sys.argv[1:]))\n')
    emitter.chmod(0o755)
    env = {**os.environ, "SLACK_PLACE_SOCK": str(sock), "XDG_STATE_HOME": str(tmp_path / "state"),
           "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}", "SLACK_MSG_EMIT": str(emitter),
           "EMIT_LOG": str(tmp_path / "emit.json")}
    try:
        assert subprocess.run([sys.executable, str(MSG)], env=env, timeout=10).returncode == 0
        assert json.loads((tmp_path / "emit.json").read_text()) == ["--source", "slack-msg", "--kind", "reply-request",
            "--title", "(no words)", "--meta", "ch=C1", "--meta", "thread=top", "--meta", "how=page",
            "--meta", "label=Reply to thread in infra-alerts"]
    finally:
        proc.terminate()
        proc.wait(5)


def run_msg(tmp_path, place, *args, window_class="Slack", presence=None):
    """Run __slack_msg.py against a fake helper; (exit code, emit argv or None, tool calls)."""
    proc, sock, _ = start(tmp_path, place)
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    calls = tmp_path / "calls"
    for tool in ("xdotool", "notify-send", "xprop"):
        stub = bin_dir / tool
        stub.write_text(f'''#!/bin/sh\nif [ "$1" = getactivewindow ]; then echo 123; exit 0; fi\nif [ "{tool}" = xprop ]; then printf 'WM_CLASS = "%s"\n' "${{FAKE_WINDOW_CLASS:-Slack}}"; exit 0; fi\nprintf "%s\\n" "{tool} $*" >> "{calls}"\n''')
        stub.chmod(0o755)
    emitter = bin_dir / "emit"
    emit_log = tmp_path / "emit.json"
    emitter.write_text('#!/usr/bin/env python3\nimport json, os, sys\nopen(os.environ["EMIT_LOG"], "w").write(json.dumps(sys.argv[1:]))\n')
    emitter.chmod(0o755)
    env = {**os.environ, "SLACK_PLACE_SOCK": str(sock), "XDG_STATE_HOME": str(tmp_path / "state"),
           "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}", "SLACK_MSG_EMIT": str(emitter), "EMIT_LOG": str(emit_log)}
    env["FAKE_WINDOW_CLASS"] = window_class
    presence_path = tmp_path / "presence.tsv"
    if presence is not None:
        presence_path.write_text(presence)
    env["INTAKE_PRESENCE"] = str(presence_path)
    try:
        code = subprocess.run([sys.executable, str(MSG), *args], env=env, timeout=10).returncode
    finally:
        proc.terminate()
        proc.wait(5)
    emitted = json.loads(emit_log.read_text()) if emit_log.exists() else None
    return code, emitted, calls.read_text() if calls.exists() else ""


def test_cmd_sends_piotrs_words_to_gordon_with_the_thread_link(tmp_path):
    # Piotr, 5 Dec: a ;;cmd "simply forwards the command to Gordon" instead of a draft.
    code, emitted, calls = run_msg(tmp_path, {**PLACE, "words": "check this with the agent ;;cmd"}, "6", "--cmd")
    link = "https://loft-labs-inc.slack.com/archives/C1/p1796435626970189"
    assert code == 0
    assert emitted == ["--source", "slack-msg", "--kind", "command",
        "--title", f"Piotr via ;;cmd on Reply to thread in infra-alerts {link}: check this with the agent",
        "--meta", "ch=C1", "--meta", "thread=1796435626.970189", "--meta", "how=page",
        "--meta", "label=Reply to thread in infra-alerts", "--meta", f"link={link}",
        "--meta", "words=check this with the agent"]
    lines = calls.splitlines()
    assert lines[0].count("BackSpace") == 6 and lines[1] == "xdotool key --clearmodifiers ctrl+a BackSpace"
    assert "notify-send" not in calls


def test_cmd_on_a_channel_links_the_channel(tmp_path):
    code, emitted, _ = run_msg(tmp_path, {**PLACE, "thread": "", "words": "file a task for this ;;cmd"}, "6", "--cmd")
    assert code == 0
    assert "link=https://loft-labs-inc.slack.com/archives/C1" in emitted
    assert "thread=top" in emitted


def test_cmd_with_no_words_sends_nothing_and_keeps_the_composer(tmp_path):
    code, emitted, calls = run_msg(tmp_path, {**PLACE, "words": ";;cmd"}, "6", "--cmd")
    assert code == 1 and emitted is None
    assert "ctrl+a" not in calls  # the composer is not cleared
    assert ";;cmd: no command" in calls


def test_msg_says_so_when_the_helper_is_not_running(tmp_path):
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    calls = tmp_path / "calls"
    stub = bin_dir / "notify-send"
    stub.write_text(f'#!/bin/sh\nprintf "%s\\n" "$*" >> "{calls}"\n')
    stub.chmod(0o755)
    env = {**os.environ, "SLACK_PLACE_SOCK": str(tmp_path / "none.sock"),
           "XDG_STATE_HOME": str(tmp_path / "state"), "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}"}
    xdo = bin_dir / "xdotool"
    xdo.write_text(f'#!/bin/sh\nprintf "%s\\n" "xdotool $*" >> "{calls}"\n')
    xdo.chmod(0o755)
    assert subprocess.run([sys.executable, str(MSG), "0"], env=env, timeout=10).returncode == 1
    text = calls.read_text()
    assert "__slack_launch.sh" in text
    assert "ctrl+a" not in text  # a failed capture leaves his words in the composer


def test_msg_clears_the_composer_in_the_flatpak_slack_window(tmp_path):
    # Piotr, 5 Dec: ";;msg does not delete the whole Slack message ... only removes the MSG word".
    # The flatpak Slack window reports WM_CLASS "com.slack.slack", "com.slack.Slack", never plain "slack".
    code, emitted, calls = run_msg(tmp_path, PLACE, "6", window_class='com.slack.slack", "com.slack.Slack')
    assert code == 0 and emitted is not None
    assert "xdotool key --clearmodifiers ctrl+a BackSpace" in calls
    assert "lost focus" not in calls


def test_msg_keeps_composer_when_slack_loses_x_focus(tmp_path):
    code, emitted, calls = run_msg(tmp_path, PLACE, "6", window_class="Firefox")
    assert code == 1 and emitted is None
    assert "ctrl+a" not in calls
    assert ";;msg: Slack lost focus, composer kept" in calls


def test_cmd_keeps_composer_when_slack_loses_x_focus(tmp_path):
    code, emitted, calls = run_msg(tmp_path, {**PLACE, "words": "act ;;cmd"}, "--cmd", window_class="Firefox")
    assert code == 1 and emitted is None
    assert "ctrl+a" not in calls
    assert ";;msg: Slack lost focus, composer kept" in calls


def test_cmd_warns_when_gordon_presence_is_stale(tmp_path):
    stale = int((time.time() - 31) * 1000)
    code, emitted, calls = run_msg(tmp_path, {**PLACE, "words": "act ;;cmd"}, "--cmd",
                                   presence=f"id\ttriage\ttasks\thost\t{stale}\n")
    assert code == 0 and "words=act" in emitted
    assert ";;cmd queued: Gordon is offline, he gets it when he is back" in calls


def test_cmd_does_not_warn_when_gordon_is_present(tmp_path):
    now = int(time.time() * 1000)
    code, emitted, calls = run_msg(tmp_path, {**PLACE, "words": "act ;;cmd"}, "--cmd",
                                   presence=f"id\ttriage\ttasks\thost\t{now}\n")
    assert code == 0 and "words=act" in emitted
    assert "notify-send" not in calls
