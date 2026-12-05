#!/usr/bin/env bash
if [[ -e "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/speak-mode" ]]; then printf '%s\n' '---'; exit 0; fi
# Argos applet for Slack reply jobs (plan Piotr1215/claude#245). The panel
# says how many replies are ready, plus drafting and failed counts when there
# are any; the dropdown lists every open job and a click opens the reply desk
# (~/.claude/scripts/__reply_desk.py, also Ctrl+Alt+R) on that job.
# Piotr, 28 Nov: "I don't want to see notifications", "but argos". Piotr,
# 5 Dec: "I also need slightly better way of seeing what's queued etc".
# Nothing shows when no job is open. An amber ~N counts jobs the engine flags
# stale (idle 3 days); they stay open and listed with a STALE badge. A consumer of `list --json` only.
#
# A red S:! means Slack runs but its place helper socket does not answer:
# Slack was started outside __slack_launch.sh, and every ;;msg fails in that
# state (Piotr, 5 Dec). Overrides for tests: REPLY_SLACK_PS (prints running
# flatpak app ids) and REPLY_SLACK_SOCK.
#
# "S:" rather than an emoji, for the reason reminders.30s.sh gives: a label
# with no Latin letter draws larger than its neighbours.
REPLY_PANEL_SIZE=12
# shellcheck source=/dev/null
if source "$HOME/dev/dotfiles/scripts/__lib_screen.sh" 2>/dev/null; then
    REPLY_PANEL_SIZE=$(panel_label_size 12) || REPLY_PANEL_SIZE=12
fi
export REPLY_PANEL_SIZE
exec python3 - <<'PY'
import datetime as dt
import html
import json
import os
import re
import shlex
import socket
import subprocess
import sys

size = os.environ.get("REPLY_PANEL_SIZE", "12")
job_cmd = shlex.split(os.environ.get("REPLY_JOB_BIN") or f"python3 {os.path.expanduser('~/.claude/scripts/__reply_job.py')}")
desk = os.environ.get("REPLY_DESK_BIN") or os.path.expanduser("~/.claude/scripts/__reply_desk.py")


def safe(value, limit=80):
    text = " ".join(str(value).split())
    if len(text) > limit:
        text = text[: limit - 1] + "…"
    return html.escape(text, quote=True).replace("|", "&#124;")


def group(job):
    # An error wins over ready: after a failed re-draft the engine keeps the old
    # draft in a ready job, and that must not count as a fresh reply.
    if job.get("error"):
        return "failed"
    return "ready" if job.get("state") == "ready" else "drafting"


def age(value):
    try:
        stamp = dt.datetime.fromisoformat(str(value))
    except ValueError:
        return ""
    if stamp.tzinfo is None:
        stamp = stamp.replace(tzinfo=dt.timezone.utc)
    secs = max(0, int((dt.datetime.now(dt.timezone.utc) - stamp).total_seconds()))
    for unit, span in (("d", 86400), ("h", 3600), ("m", 60)):
        if secs >= span:
            return f"{secs // span}{unit}"
    return f"{secs}s"


def slack_degraded():
    """True when the Slack flatpak runs but the place socket does not answer."""
    ps = shlex.split(os.environ.get("REPLY_SLACK_PS") or "flatpak ps --columns=application")
    try:
        apps = subprocess.run(ps, capture_output=True, text=True, timeout=3, check=False).stdout.split()
    except (OSError, subprocess.SubprocessError):
        return False
    if "com.slack.Slack" not in apps:
        return False
    runtime = os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"
    sock = os.environ.get("REPLY_SLACK_SOCK") or f"{runtime}/app/com.slack.Slack/slack-place.sock"
    probe = socket.socket(socket.AF_UNIX)
    probe.settimeout(0.5)
    try:
        probe.connect(sock)
        return False
    except OSError:
        return True
    finally:
        probe.close()


degraded = slack_degraded()
try:
    res = subprocess.run(job_cmd + ["list", "--json"], capture_output=True, text=True, timeout=10, check=False)
    jobs = json.loads(res.stdout) if res.returncode == 0 else None
except (OSError, ValueError, subprocess.SubprocessError):
    jobs = None
if not isinstance(jobs, list):
    print(f"<tt><b>S:</b></tt><tt><span color='#ff4444'>?</span></tt> | font='monospace' size={size}")
    print("---")
    print("Reply jobs are unavailable")
    sys.exit(0)
jobs = [j for j in jobs if isinstance(j, dict) and re.fullmatch(r"[A-Za-z0-9]+-(?:top|[0-9]+(?:\.[0-9]+)?)", str(j.get("key", "")))]
if not jobs and not degraded:
    print("---")
    sys.exit(0)

counts = {"ready": 0, "drafting": 0, "failed": 0}
for job in jobs:
    counts[group(job)] += 1
# Idle 3 days: the engine flags `stale: true` and keeps the job open.
stale = sum(1 for j in jobs if j.get("stale") is True and group(j) != "failed")
label = f"<span color='{'#44ff44' if counts['ready'] else '#888888'}'>{counts['ready']}</span>"
if counts["drafting"]:
    label += f"<span color='#f1fa8c'>+{counts['drafting']}</span>"
if stale:
    label += f"<span color='#ffb86c'>~{stale}</span>"
if counts["failed"]:
    label += f"<span color='#ff4444'>!{counts['failed']}</span>"
if degraded:
    label = "<span color='#ff4444'>!</span>"
print(f"<tt><b>S:</b></tt><tt>{label}</tt> | font='monospace' size={size}")
print("---")
if degraded:
    print("Slack runs without the place helper: quit Slack and start it from the app menu | color=#ff4444")
    print("---")
print(f"Open reply desk | bash='{desk}' terminal=false")
print("---")


def prio(job):
    try:
        return -int(job.get("priority") or 0)
    except (TypeError, ValueError):
        return 0


rank = {"ready": 0, "drafting": 1, "failed": 2}
colour = {"ready": "#44ff44", "drafting": "#f1fa8c", "failed": "#ff4444", "stale": "#ffb86c"}
for job in sorted(jobs, key=lambda j: (rank[group(j)], prio(j) if group(j) == "ready" else 0, str(j.get("created", "")))):
    g = group(job)
    desk_name = job.get("desk") if job.get("desk") not in (None, "", "general") else job.get("label") or job.get("channel")
    when = age(job.get("created") if g == "ready" else job.get("updated"))
    if g == "failed" and str(job.get("draft") or "").strip():
        text = f"old draft, re-draft failed: {job.get('error')}"
    else:
        text = job.get("error") if g == "failed" else (str(job.get("draft") or "").strip().split("\n", 1)[0] or "no draft yet")
    badge = "stale" if job.get("stale") is True and g != "failed" else g
    if badge == "stale":
        when = age(job.get("stale_since") or job.get("updated"))
    print(f"<span color='{colour[badge]}'>{badge.upper()}</span> {safe(desk_name, 24)} {when}  {safe(text)}"
          f" | bash='{desk} --key {job['key']}' terminal=false font=monospace emojize=false")
PY
