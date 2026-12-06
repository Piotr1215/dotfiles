#!/usr/bin/env python3
"""Run Slack with a DevTools pipe and serve place and focus requests.

Runs inside the Slack flatpak (python3 of the freedesktop runtime), started by
__slack_launch.sh. flatpak closes inherited file descriptors, so the pipe has
to be made here, inside the sandbox. Slack gets --remote-debugging-pipe: it
reads DevTools commands on fd 3 and writes replies on fd 4, and nothing else
can reach them. No TCP port exists.

The helper serves a unix socket (mode 0600) in the app's runtime dir, which the
host sees at the same path. "place" reads the focused composer; "focus CHANNEL
THREAD|top" focuses the matching composer and then reads it; "composers" lists
the page's editors by place and state, never their text. Focus never types,
clicks or sends. No request can run arbitrary code.

Usage (inside the sandbox): python3 __slack_place_helper.py [slack args...]
"""
import fcntl
import json
import os
import re
import socket
import subprocess
import sys
import threading

APP = os.environ.get("FLATPAK_ID", "com.slack.Slack")
SOCK = os.environ.get("SLACK_PLACE_SOCK") or os.path.join(
    os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}"), "app", APP, "slack-place.sock")
SLACK = os.environ.get("SLACK_BIN", "/app/bin/com.slack.Slack")

# Read only: the composer with the cursor, its place by Slack's own attributes
# (the same reading as textback page/slack.js), and its text.
PROBE = r"""(() => {
  const m = /^\/client\/([TE][A-Z0-9]+)\/([A-Z0-9]+)(?:\/thread\/([A-Z0-9]+)-([0-9]+\.[0-9]+))?\/?$/.exec(location.pathname);
  const el = [...document.querySelectorAll('[data-qa="message_input"] [contenteditable="true"]')]
    .find(e => e.contains(document.activeElement));
  const box = el && el.closest('[data-channel-id]');
  return {
    title: document.title,
    path: location.pathname,
    team: m && m[1],
    focused: !!el,
    channel: box ? box.dataset.channelId || null : null,
    thread: box ? box.dataset.threadTs || null : null,
    label: el ? el.getAttribute('aria-label') : null,
    words: el ? el.innerText : null,
  };
})()"""

# Only a composer belonging to the open channel and the requested thread may
# receive focus. Every candidate already carries that channel and thread, and
# the reply reads the focused composer back, so the desk still verifies the
# destination. Slack nests editable nodes and can keep a second editor for the
# same thread, which made the old "exactly one" rule focus nothing and left the
# cursor in the channel box with the thread open (Piotr, 6 Dec: "it opens it but
# placces cursor in wrong place"). The innermost editors count; of several, the
# one in the side pane (the thread view), else the last on the page.
FOCUS = r"""((channel, thread) => {
  const m = /^\/client\/([TE][A-Z0-9]+)\/([A-Z0-9]+)(?:\/thread\/([A-Z0-9]+)-([0-9]+\.[0-9]+))?\/?$/.exec(location.pathname);
  let candidates = 0;
  if (m && m[2] === channel && (thread === null || !m[3] || (m[3] === channel && m[4] === thread))) {
    let matches = [...document.querySelectorAll('[data-qa="message_input"] [contenteditable]')]
      .filter(el => {
        const box = el.closest('[data-channel-id]');
        return el.isContentEditable && box && box.dataset.channelId === channel &&
          (box.dataset.threadTs || null) === thread && el.getClientRects().length;
      });
    matches = matches.filter(el => !matches.some(other => other !== el && el.contains(other)));
    candidates = matches.length;
    const side = matches.filter(el => el.closest('[data-qa*="flexpane"], [class*="flexpane"]'));
    const pick = thread !== null && side.length ? side[side.length - 1] : matches[matches.length - 1];
    if (pick && document.activeElement !== pick && !pick.contains(document.activeElement)) pick.focus();
  }
  return Object.assign(PROBE_RESULT, {candidates});
})(CHANNEL, THREAD)"""

# Read only, for diagnosis: every editable node and message box on the page by
# its place and state, never its text. "composers" answers it.
COMPOSERS = r"""(() => [...new Set([
    ...document.querySelectorAll('[data-qa="message_input"]'),
    ...document.querySelectorAll('[contenteditable]'),
  ])].slice(0, 40).map(el => {
    const box = el.closest('[data-channel-id]');
    return {
      qa: el.getAttribute('data-qa'),
      editable: el.getAttribute('contenteditable'),
      live: !!el.isContentEditable,
      in_input: !!el.closest('[data-qa="message_input"]'),
      channel: box ? box.dataset.channelId || null : null,
      thread: box ? box.dataset.threadTs || null : null,
      side: !!el.closest('[data-qa*="flexpane"], [class*="flexpane"]'),
      visible: el.getClientRects().length > 0,
      active: el === document.activeElement || el.contains(document.activeElement),
      label: el.getAttribute('aria-label'),
    };
  }))()"""


class Pipe:
    """DevTools over the two pipe ends: NUL-terminated JSON each way."""

    def __init__(self, rfd, wfd):
        self.rfd, self.wfd = rfd, wfd
        self.lock = threading.Lock()
        self.waiting = {}
        self.next_id = 0
        self.closed = threading.Event()
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        buf = b""
        while True:
            chunk = os.read(self.rfd, 65536)
            if not chunk:
                break
            buf += chunk
            while b"\0" in buf:
                raw, buf = buf.split(b"\0", 1)
                msg = json.loads(raw)
                slot = self.waiting.pop(msg.get("id"), None)
                if slot:
                    slot[1] = msg
                    slot[0].set()
        self.closed.set()
        for slot in list(self.waiting.values()):
            slot[0].set()

    def call(self, method, params=None, session=None, timeout=3):
        with self.lock:
            self.next_id += 1
            mid = self.next_id
            slot = self.waiting[mid] = [threading.Event(), None]
            msg = {"id": mid, "method": method, "params": params or {}}
            if session:
                msg["sessionId"] = session
            os.write(self.wfd, json.dumps(msg).encode() + b"\0")
        if not slot[0].wait(timeout) or slot[1] is None:
            self.waiting.pop(mid, None)
            raise RuntimeError(f"{method}: no reply")
        if "error" in slot[1]:
            raise RuntimeError(f"{method}: {slot[1]['error'].get('message')}")
        return slot[1]["result"]


class Place:
    """Read the focused composer or focus the requested composer."""

    def __init__(self, pipe):
        self.pipe = pipe
        self.sessions = {}

    def session(self):
        pages = [t for t in self.pipe.call("Target.getTargets")["targetInfos"]
                 if t["type"] == "page" and "app.slack.com/client" in t["url"]]
        if not pages:
            raise RuntimeError("no Slack client page")
        target = pages[0]["targetId"]
        if target not in self.sessions:
            self.sessions = {target: self.pipe.call(
                "Target.attachToTarget", {"targetId": target, "flatten": True})["sessionId"]}
        return self.sessions[target]

    def read(self, channel=None, thread=None, composers=False):
        expression = COMPOSERS if composers else PROBE
        if channel is not None:
            expression = (FOCUS.replace("PROBE_RESULT", PROBE)
                          .replace("CHANNEL", json.dumps(channel))
                          .replace("THREAD", json.dumps(None if thread == "top" else thread)))
        for attempt in (1, 2):
            try:
                res = self.pipe.call("Runtime.evaluate",
                                     {"expression": expression, "returnByValue": True},
                                     session=self.session())
                if "exceptionDetails" in res:
                    raise RuntimeError(res["exceptionDetails"].get("text", "page error"))
                return res["result"]["value"]
            except RuntimeError:
                self.sessions = {}
                if attempt == 2:
                    raise


def serve(place):
    try:
        os.unlink(SOCK)
    except FileNotFoundError:
        pass
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    old = os.umask(0o177)
    srv.bind(SOCK)
    os.umask(old)
    os.chmod(SOCK, 0o600)
    srv.listen(4)
    while True:
        conn, _ = srv.accept()
        with conn:
            conn.settimeout(2)
            try:
                req = conn.recv(256).decode(errors="replace").strip()
                if req == "place":
                    reply = place.read()
                elif req == "composers":
                    reply = {"composers": place.read(composers=True)}
                elif match := re.fullmatch(r"focus ([A-Z0-9]+) (top|[0-9]+\.[0-9]+)", req):
                    reply = place.read(*match.groups())
                else:
                    reply = {"error": "unknown request; use place, composers or focus CHANNEL THREAD|top"}
            except Exception as e:
                reply = {"error": str(e)}
            try:
                conn.sendall(json.dumps(reply).encode() + b"\n")
            except OSError:
                pass


def high(fd):
    """Move fd above 9 so placing the pipe on 3 and 4 never overwrites the other end."""
    new = fcntl.fcntl(fd, fcntl.F_DUPFD_CLOEXEC, 10)
    os.close(fd)
    return new


def main(args):
    cmd_r, cmd_w = map(high, os.pipe())      # Slack reads commands on fd 3
    reply_r, reply_w = map(high, os.pipe())  # Slack writes replies on fd 4

    def place_fds():
        os.dup2(cmd_r, 3)
        os.dup2(reply_w, 4)
        os.set_inheritable(3, True)
        os.set_inheritable(4, True)

    child = subprocess.Popen([SLACK, *args, "--remote-debugging-pipe"],
                             preexec_fn=place_fds, close_fds=False)
    os.close(cmd_r)
    os.close(reply_w)
    pipe = Pipe(reply_r, cmd_w)
    threading.Thread(target=serve, args=(Place(pipe),), daemon=True).start()
    code = child.wait()
    try:
        os.unlink(SOCK)
    except FileNotFoundError:
        pass
    return code


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
