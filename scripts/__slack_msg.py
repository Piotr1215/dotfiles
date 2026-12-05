#!/usr/bin/env python3
""";;msg: capture the focused Slack composer and request a reply draft.

The place helper reads the composer over its unix socket. A successful capture
clears the composer and emits an intake event; failures are reported by toast.

Usage: __slack_msg.py [erase]
  erase  characters to erase first (the trigger and its space), from AutoKey.
"""
import json
import os
import socket
import subprocess
import sys
import time
from pathlib import Path

SOCK = os.environ.get("SLACK_PLACE_SOCK") or os.path.join(
    os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}"),
    "app", "com.slack.Slack", "slack-place.sock")
STATE = Path(os.environ.get("XDG_STATE_HOME", Path.home() / ".local/state"))
LOG = STATE / "slack-msg" / "debug.jsonl"
TRIGGER = ";;msg"


def erase(count):
    """Erase the trigger and its space in the focused field."""
    if count > 0:
        subprocess.run(["xdotool", "key", "--clearmodifiers", "--delay", "12",
                        *["BackSpace"] * count], check=False)


def clear_composer():
    """Empty the focused composer: the receipt that ;;msg took the words."""
    subprocess.run(["xdotool", "key", "--clearmodifiers", "ctrl+a", "BackSpace"], check=False)


def ask_place():
    """The helper's answer to "place", or an exception saying why not."""
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(4)
        try:
            s.connect(SOCK)
        except OSError:
            raise RuntimeError("Slack place helper is not running; start Slack with __slack_launch.sh")
        s.sendall(b"place\n")
        data = b""
        while not data.endswith(b"\n"):
            chunk = s.recv(65536)
            if not chunk:
                break
            data += chunk
    reply = json.loads(data)
    if "error" in reply:
        raise RuntimeError(reply["error"])
    return reply


def set_clipboard(text):
    """Put text on the clipboard; False when xclip is missing or fails."""
    try:
        return subprocess.run(["xclip", "-selection", "clipboard"], input=text, text=True,
                              check=False).returncode == 0
    except OSError:
        return False


def toast(title, body):
    subprocess.run(["notify-send", "-a", "slack-msg", "-t", "15000", title, body], check=False)


def emit(seen):
    """Send the captured place and words to intake."""
    emitter = os.environ.get("SLACK_MSG_EMIT", str(Path.home() / ".claude/scripts/__intake_emit.py"))
    return subprocess.run([emitter, "--source", "slack-msg", "--kind", "reply-request",
                           "--title", seen["words"] or "(no words)",
                           "--meta", f"ch={seen['channel']}",
                           "--meta", f"thread={seen.get('thread') or 'top'}",
                           "--meta", "how=page", "--meta", f"label={seen.get('label') or ''}"],
                          capture_output=True, text=True, check=False)


def fail(seen, why):
    """The composer is already empty: keep his words on the clipboard and say so."""
    kept = seen["words"] and set_clipboard(seen["words"])
    toast(";;msg failed", why + ("\nyour words are on the clipboard" if kept else ""))


def main(argv):
    count = int(argv[1]) if len(argv) > 1 and argv[1].isdigit() else 0
    erase(count)
    time.sleep(0.15)
    record = {"at": time.strftime("%Y-%m-%dT%H:%M:%S%z")}
    try:
        seen = ask_place()
    except Exception as e:  # the toast is the only place he sees a failure
        record["error"] = str(e)
        seen = None
    if seen:
        seen["words"] = (seen.get("words") or "").replace(TRIGGER, "").strip()
        record.update(seen)
    if not seen:
        toast(";;msg failed", record.get("error", "unknown"))
        result = 1
    elif not seen.get("focused"):
        toast(";;msg: no composer focused", f"{seen.get('title')}\n{seen.get('path')}")
        result = 1
    else:
        clear_composer()
        try:
            emitted = emit(seen)
            record["emit"] = {"returncode": emitted.returncode, "stdout": emitted.stdout.strip(),
                              "stderr": emitted.stderr.strip()}
            result = int(emitted.returncode != 0)
            if result:
                fail(seen, emitted.stderr.strip() or emitted.stdout.strip() or f"emitter exited {emitted.returncode}")
        except OSError as e:
            record["emit"] = {"error": str(e)}
            fail(seen, str(e))
            result = 1
    LOG.parent.mkdir(parents=True, exist_ok=True)
    with LOG.open("a") as f:
        f.write(json.dumps(record) + "\n")
    return result


if __name__ == "__main__":
    sys.exit(main(sys.argv))
