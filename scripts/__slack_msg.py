#!/usr/bin/env python3
""";;msg and ;;cmd: capture the focused Slack composer and hand it on.

;;msg asks for a reply draft. ;;cmd sends Piotr's words to Gordon as a command
about this thread, with its link, instead of a draft. Piotr, 5 Dec: "I see a
Slack thread, I don't necessarily want to respond to it, but I want to make a
command that at the end should end up with Gordon ... rather than ending up as
a message draft Slack, it's simply forwards the command to Gordon".

The place helper reads the composer over its unix socket. A successful capture
clears the composer and emits an intake event; failures are reported by toast.

;;msg also works in a Linear comment box. Linear runs in Google Chrome and its tab title holds the issue
id ("Inbox › DEVOPS-2045 title - Google Chrome", or "DEVOPS-2045 title - Google Chrome"). When Chrome is focused on
such a title, the words come from the box (select all, copy, restore the old clipboard), the box is cleared and the
event carries place=linear and issue=<id> instead of a channel. Piotr, 7 Dec: "extend the MSG ... which would work in
the same way how the MSG works, but instead help me with responses in linear".

Usage: __slack_msg.py [erase] [--cmd]
  erase  characters to erase first (the trigger and its space), from AutoKey.
  --cmd  the ;;cmd form: a command for Gordon, not a reply request.
"""
import json
import os
import re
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
WORKSPACE = os.environ.get("SLACK_WORKSPACE_URL", "https://loft-labs-inc.slack.com")
# mode: (trigger, intake kind)
# The flatpak window (the one with the composer) reports "com.slack.slack", not "slack".
SLACK_CLASSES = {"slack", "com.slack.slack"}
MODES = {"msg": (";;msg", "reply-request"), "cmd": (";;cmd", "command")}


CHROME_CLASSES = {"google-chrome", "google-chrome-stable"}
# Linear's tab title: the id at the start, or after a breadcrumb (Inbox › ...), then the issue title.
LINEAR_TITLE = re.compile(r"^(?:[^›]*›\s*)*([A-Z][A-Z0-9]*-\d+)\s+(.+?)(?:\s+-\s+Google Chrome)?$")


def linear_issue_of(title):
    """(issue id, issue title) from a Chrome tab title that is a Linear issue, else None. A GitHub page that names an issue id
    ends in "GitHub" and never counts."""
    title = (title or "").strip()
    bare = re.sub(r"\s+-\s+Google Chrome$", "", title)
    found = LINEAR_TITLE.match(title)
    if not found or bare.endswith("GitHub"):
        return None
    return found.group(1), found.group(2)


def linear_focused():
    """(issue id, issue title) when the active window is Chrome on a Linear issue, else None."""
    try:
        active = subprocess.run(["xdotool", "getactivewindow"], capture_output=True, text=True, check=False)
        if active.returncode != 0 or not active.stdout.strip().isdigit():
            return None
        wid = active.stdout.strip()
        result = subprocess.run(["xprop", "-id", wid, "WM_CLASS"], capture_output=True, text=True, check=False)
        classes = re.findall(r'"([^"\\]*)"', result.stdout)
        if result.returncode != 0 or not any(c.lower() in CHROME_CLASSES for c in classes):
            return None
        name = subprocess.run(["xdotool", "getwindowname", wid], capture_output=True, text=True, check=False)
        return linear_issue_of(name.stdout) if name.returncode == 0 else None
    except OSError:
        return None


def get_clipboard():
    """The clipboard text, or None when it is empty or xclip fails."""
    try:
        out = subprocess.run(["xclip", "-selection", "clipboard", "-o"], capture_output=True, text=True, check=False)
    except OSError:
        return None
    return out.stdout if out.returncode == 0 else None


def linear_words():
    """The focused Linear comment box's text: select all and copy, then put the old clipboard back. A sentinel on the clipboard
    tells an empty box (nothing copied) from text."""
    old = get_clipboard()
    sentinel = f"__slack_msg_{os.getpid()}_{time.time_ns()}"
    set_clipboard(sentinel)
    subprocess.run(["xdotool", "key", "--clearmodifiers", "ctrl+a", "ctrl+c"], check=False)
    time.sleep(0.15)
    got = get_clipboard()
    if old is not None:
        set_clipboard(old)
    return "" if got is None or got == sentinel else got


def emit_linear(issue, title, words):
    """The Linear form of the request: place=linear and the issue, no channel (intake handlers/reply/open reads them)."""
    emitter = os.environ.get("SLACK_MSG_EMIT", str(Path.home() / ".claude/scripts/__intake_emit.py"))
    return subprocess.run([emitter, "--source", "slack-msg", "--kind", "reply-request", "--title", words or "(no words)",
                           "--meta", "place=linear", "--meta", f"issue={issue}", "--meta", "how=page",
                           "--meta", f"label={issue} {title}"], capture_output=True, text=True, check=False)


def run_linear(issue, title, record):
    """The Linear path of ;;msg; the exit code. The box is cleared once its words are read, as on Slack; a failure leaves them on the clipboard."""
    words = linear_words().replace(";;msg", "").strip()
    record.update(place="linear", issue=issue, words=words)
    clear_composer()
    seen = {"words": words}
    try:
        emitted = emit_linear(issue, title, words)
        record["emit"] = {"returncode": emitted.returncode, "stdout": emitted.stdout.strip(), "stderr": emitted.stderr.strip()}
        if emitted.returncode:
            fail(seen, emitted.stderr.strip() or emitted.stdout.strip() or f"emitter exited {emitted.returncode}")
        return int(emitted.returncode != 0)
    except OSError as e:
        record["emit"] = {"error": str(e)}
        fail(seen, str(e))
        return 1


def erase(count):
    """Erase the trigger and its space in the focused field."""
    if count > 0:
        subprocess.run(["xdotool", "key", "--clearmodifiers", "--delay", "12",
                        *["BackSpace"] * count], check=False)


def slack_focused():
    """Check the active X window class immediately before clearing."""
    try:
        active = subprocess.run(["xdotool", "getactivewindow"],
                                capture_output=True, text=True, check=False)
        if active.returncode != 0 or not active.stdout.strip().isdigit():
            return False
        result = subprocess.run(["xprop", "-id", active.stdout.strip(), "WM_CLASS"],
                                capture_output=True, text=True, check=False)
        classes = re.findall(r'"([^"\\]*)"', result.stdout)
        return result.returncode == 0 and any(c.lower() in SLACK_CLASSES for c in classes)
    except OSError:
        return False


def gordon_offline():
    """Use the bus presence cache and intake processor's 30 second TTL."""
    path = Path(os.environ.get("INTAKE_PRESENCE", Path.home() / ".cache/agents-presence.tsv"))
    try:
        rows = path.read_text().splitlines()
    except OSError:
        return False  # Unknown is not evidence that Gordon is offline.
    now = time.time() * 1000
    for row in rows:
        fields = row.split("\t")
        if len(fields) >= 5 and fields[1] == "triage" and fields[4].isdigit():
            if 0 <= now - int(fields[4]) <= 30000:
                return False
    return True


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


def link(seen):
    """The thread's permalink, or the channel's when there is no thread."""
    base = f"{WORKSPACE}/archives/{seen['channel']}"
    thread = seen.get("thread") or ""
    return f"{base}/p{thread.replace('.', '')}" if thread and thread != "top" else base


def emit(seen, mode="msg"):
    """Send the captured place and words to intake. A command's title says it
    is Piotr's and where it points, so Gordon reads it as an instruction."""
    emitter = os.environ.get("SLACK_MSG_EMIT", str(Path.home() / ".claude/scripts/__intake_emit.py"))
    title, extra = seen["words"] or "(no words)", []
    if mode == "cmd":
        where = seen.get("label") or seen["channel"]
        title, extra = f"Piotr via ;;cmd on {where} {link(seen)}: {seen['words']}", ["--meta", f"link={link(seen)}", "--meta", f"words={seen['words']}"]
    return subprocess.run([emitter, "--source", "slack-msg", "--kind", MODES[mode][1],
                           "--title", title,
                           "--meta", f"ch={seen['channel']}",
                           "--meta", f"thread={seen.get('thread') or 'top'}",
                           "--meta", "how=page", "--meta", f"label={seen.get('label') or ''}", *extra],
                          capture_output=True, text=True, check=False)


def fail(seen, why, trigger=";;msg"):
    """The composer is already empty: keep his words on the clipboard and say so."""
    kept = seen["words"] and set_clipboard(seen["words"])
    toast(f"{trigger} failed", why + ("\nyour words are on the clipboard" if kept else ""))


def main(argv):
    count = int(argv[1]) if len(argv) > 1 and argv[1].isdigit() else 0
    mode = "cmd" if "--cmd" in argv[1:] else "msg"
    trigger = MODES[mode][0]
    erase(count)
    time.sleep(0.15)
    record = {"at": time.strftime("%Y-%m-%dT%H:%M:%S%z")}
    linear = linear_focused() if mode == "msg" else None
    if linear:
        result = run_linear(*linear, record)
        record["mode"] = mode
        LOG.parent.mkdir(parents=True, exist_ok=True)
        with LOG.open("a") as f:
            f.write(json.dumps(record) + "\n")
        return result
    try:
        seen = ask_place()
    except Exception as e:  # the toast is the only place he sees a failure
        record["error"] = str(e)
        seen = None
    if seen:
        seen["words"] = (seen.get("words") or "").replace(trigger, "").strip()
        record.update(seen)
    record["mode"] = mode
    if not seen:
        toast(f"{trigger} failed", record.get("error", "unknown"))
        result = 1
    elif not seen.get("focused"):
        toast(f"{trigger}: no composer focused", f"{seen.get('title')}\n{seen.get('path')}")
        result = 1
    elif mode == "cmd" and not seen["words"]:
        # A command with no words says nothing; the composer is left as it is.
        toast(";;cmd: no command", "type the command before ;;cmd")
        result = 1
    elif not slack_focused():
        toast(";;msg: Slack lost focus, composer kept", "")
        result = 1
    else:
        clear_composer()
        try:
            emitted = emit(seen, mode)
            record["emit"] = {"returncode": emitted.returncode, "stdout": emitted.stdout.strip(),
                              "stderr": emitted.stderr.strip()}
            result = int(emitted.returncode != 0)
            if result:
                fail(seen, emitted.stderr.strip() or emitted.stdout.strip() or f"emitter exited {emitted.returncode}", trigger)
            elif mode == "cmd" and gordon_offline():
                toast(";;cmd queued: Gordon is offline, he gets it when he is back", "")
        except OSError as e:
            record["emit"] = {"error": str(e)}
            fail(seen, str(e), trigger)
            result = 1
    LOG.parent.mkdir(parents=True, exist_ok=True)
    with LOG.open("a") as f:
        f.write(json.dumps(record) + "\n")
    return result


if __name__ == "__main__":
    sys.exit(main(sys.argv))
