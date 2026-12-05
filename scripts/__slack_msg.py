#!/usr/bin/env python3
""";;msg: say which Slack place the focused composer is in, and what it holds.

Debug stage of plan Piotr1215/claude#245. Asks the place helper
(__slack_place_helper.py, started by __slack_launch.sh) over its unix socket,
shows the answer in a toast and appends it to a log. The helper answers only
this one read-only question. ;;msg then empties the composer with ctrl+a and
BackSpace in the focused window, its receipt; on any failure the text stays.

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


def toast(title, body):
    subprocess.run(["notify-send", "-a", "slack-msg", "-t", "15000", title, body], check=False)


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
    LOG.parent.mkdir(parents=True, exist_ok=True)
    with LOG.open("a") as f:
        f.write(json.dumps(record) + "\n")
    if not seen:
        toast(";;msg failed", record.get("error", "unknown"))
        return 1
    if not seen.get("focused"):
        toast(";;msg: no composer focused", f"{seen.get('title')}\n{seen.get('path')}")
        return 1
    clear_composer()
    where = seen["channel"] + (f" thread {seen['thread']}" if seen.get("thread") else " (top level)")
    toast(f";;msg {where}", f"{seen.get('label')}\nwords: {seen['words'] or '(none)'}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
