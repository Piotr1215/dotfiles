#!/usr/bin/env python3
"""Resolve one handoff destination and open it beside the editable brief."""
import json
import importlib.util
import fcntl
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import time
from urllib.parse import parse_qs, quote, urlsplit

ROOT = Path(__file__).resolve().parent
# One workspace, two permalink hosts: since the Enterprise Grid move Slack hands
# out vcluster-internal.enterprise links beside the older loft-labs-inc ones.
SLACK_HOSTS = {"slack.com", "loft-labs-inc.slack.com", "vcluster-internal.enterprise.slack.com"}
HOSTS = SLACK_HOSTS | {"app.slack.com", "github.com", "linear.app",
                       "mail.google.com", "app.notion.com", "docs.google.com", "calendar.google.com", "claude.ai"}
MERGE_ROW = "1fdea853-9f5a-49a6-9221-d27d0d218065"
UUID = re.compile(r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}")


def checked_file(value):
    """Accept an absolute local Markdown report path."""
    path = Path(value)
    if not path.is_absolute() or path.suffix.lower() != '.md' or not path.is_file() or '\n' in value:
        raise ValueError("Handoff file must be an existing absolute Markdown path")
    return str(path)


def checked_url(url, *, any_host=False):
    """Reject ambiguous authorities and schemes before any process is launched."""
    if any(ord(c) <= 32 or ord(c) == 127 for c in url) or "\\" in url:
        raise ValueError("Invalid destination URL")
    parsed = urlsplit(url)
    if (parsed.hostname in SLACK_HOSTS and
            re.match(r"^/archives/[UW][A-Z0-9]+(?:/|$)", parsed.path)):
        raise ValueError("Slack user ID is not a DM channel; use the DM channel ID (D...)")
    if (parsed.scheme != "https" or not parsed.hostname or (not any_host and parsed.hostname not in HOSTS)
            or parsed.username is not None or parsed.password is not None
            or parsed.port is not None):
        raise ValueError("Handoff destination must use an allowed HTTPS host")
    return url


def single_url(text, *, any_host=False):
    """Read one URL, allowing a Markdown link or a terminal sentence period."""
    urls = list(dict.fromkeys(u.rstrip(".,;") for u in re.findall(r"https?://[^\s<>\])]+", text)))
    if len(urls) != 1:
        raise ValueError("Handoff needs one destination in target: or link:")
    return checked_url(urls[0], any_host=any_host)


def mail_sent_url(done):
    """Find the newest message and its mail account for a mail-sent condition."""
    match = re.match(r"^mail-sent\s+([0-9a-fA-F]+)(?:\s|$)", done)
    if not match:
        return None
    try:
        messages = run(["notmuch", "search", "--output=messages", "--sort=newest-first",
                        "thread:" + match.group(1)], capture_output=True, text=True).stdout.splitlines()
        if not messages or not messages[0].startswith("id:") or not messages[0][3:]:
            return None
        message = messages[0][3:]
        files = run(["notmuch", "search", "--output=files", messages[0]],
                    capture_output=True, text=True).stdout.splitlines()
        root = Path.home() / ".local/share/mail"
        for name in files:
            try:
                parts = Path(name).relative_to(root).parts
            except ValueError:
                continue
            if len(parts) >= 2 and ".." not in parts:
                return checked_url(f"https://mail.google.com/mail/?authuser={quote(parts[0], safe='@')}"
                                   f"#search/rfc822msgid%3A{quote(message, safe='')}")
    except (OSError, subprocess.SubprocessError):
        return None
    return None


def destination(task):
    """Use the newest explicit field; never follow links embedded in a draft."""
    if "piotr" not in task.get("tags", []):
        return None
    fields = {}
    for annotation in sorted(task.get("annotations", []), key=lambda a: a.get("entry", "")):
        key, sep, value = annotation.get("description", "").partition(":")
        if sep and key.lower() in {"target", "link", "tab", "done-when"}:
            fields[key.lower()] = value.strip()
    if "tab" in fields:
        return single_url(fields["tab"], any_host=True)
    if "target" in fields:
        target = fields["target"]
        slack = re.match(r"slack:([CDG][A-Z0-9]+)/(top|[0-9]+\.[0-9]{6})(?:\s|$)", target)
        if slack:
            channel, stamp = slack.groups()
            canonical = f"https://loft-labs-inc.slack.com/archives/{channel}"
            if stamp != "top":
                canonical += f"/p{stamp.replace('.', '')}"
            if "http" in target:
                supplied = single_url(target)
                parsed = urlsplit(supplied)
                path = re.fullmatch(rf"/archives/{re.escape(channel)}/p[0-9]+", parsed.path)
                thread = parse_qs(parsed.query).get("thread_ts", [])
                matches = (parsed.path.rstrip('/') == urlsplit(canonical).path or path
                           if stamp == "top" else
                           path and (parsed.path == urlsplit(canonical).path or thread == [stamp]))
                if parsed.hostname not in SLACK_HOSTS or not matches:
                    uuid = task.get("uuid") or os.environ.get("HANDOFF_TASK_UUID")
                    suffix = f" (task {uuid})" if uuid else " (task UUID unavailable)"
                    raise ValueError("Slack target and permalink disagree" + suffix)
                return supplied
            return canonical if stamp == "top" else canonical + "?thread_ts=" + stamp
        return single_url(target)
    if "link" in fields:
        return single_url(fields["link"], any_host=plain_link_row(task))
    done = fields.get("done-when", "")
    if re.match(r"^mail-sent(?:\s|$)", done):
        return mail_sent_url(done)
    if "http" in done:
        return single_url(done)
    prs = re.findall(r"\b((?:[A-Za-z0-9_.-]+/)?[A-Za-z0-9_.-]+)#([1-9][0-9]*)\b", done)
    if len(set(prs)) == 1:
        repo, number = prs[0]
        if "/" not in repo:
            repo = "loft-sh/" + repo
        return checked_url(f"https://github.com/{repo}/pull/{number}")
    issues = set(re.findall(r"\b[A-Z][A-Z0-9]+-[1-9][0-9]*\b", done))
    if len(issues) == 1 and not prs:
        return checked_url(f"https://linear.app/loft/issue/{issues.pop()}")
    if prs or issues:
        raise ValueError("Handoff has multiple destinations; add one target: annotation")
    return None


def live_argv(argv):
    """Run Claude task and spawn tools through the committed snapshot."""
    args = [str(a) for a in argv]
    scripts = Path.home() / ".claude/scripts"
    if args and args[0] in {str(scripts / "__tw.sh"), str(scripts / "__spawn_agent.sh")}:
        return [str(scripts / "__live_exec.sh"), *args]
    return args


def run(argv, timeout=15, **kwargs):
    """Keep argument boundaries intact and bound external commands."""
    return subprocess.run(live_argv(argv), timeout=timeout, check=True, **kwargs)


def log(line):
    """Report on stderr and in a state log; the task hook discards stderr."""
    print(line, file=sys.stderr)
    path = Path(os.environ.get("HANDOFF_NAV_LOG", str(
        Path(os.environ.get("XDG_STATE_HOME", str(Path.home() / ".local/state"))) / "handoff-navigate.log")))
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("a") as handle:
            handle.write(time.strftime("%Y-%m-%dT%H:%M:%S%z ") + line + "\n")
    except OSError:
        pass


def window_id(window_class):
    """Capture the active matching managed window before navigation changes focus."""
    try:
        windows = run(["wmctrl", "-lx"], capture_output=True, text=True).stdout.splitlines()
        ids = [str(int(line.split()[0], 16)) for line in windows
               if len(line.split()) > 2 and window_class in line.split()[2].lower()]
        active = run(["xdotool", "getactivewindow"], capture_output=True, text=True).stdout.strip()
        return active if active in ids else (ids[0] if ids else "")
    except (OSError, subprocess.SubprocessError, ValueError):
        return ""


def terminal_monitor(terminal):
    """Find the connected output containing the source window's center."""
    if not terminal:
        log("handoff: terminal xid=missing geometry=missing monitor=missing")
        return ""
    geometry = "missing"
    try:
        windows = run(["wmctrl", "-lG"], capture_output=True, text=True).stdout.splitlines()
        for line in windows:
            fields = line.split()
            if len(fields) >= 6 and int(fields[0], 16) == int(terminal):
                x, y, width, height = map(int, fields[2:6])
                geometry = f"{x},{y},{width},{height}"
                cx, cy = x + width // 2, y + height // 2
                break
        else:
            log(f"handoff: terminal xid={terminal} geometry={geometry} monitor=missing")
            return ""
        outputs = run(["xrandr", "--current"], capture_output=True, text=True).stdout.splitlines()
        nearest = None
        for line in outputs:
            match = re.match(r"(\S+) connected (?:primary )?(\d+)x(\d+)([+-]\d+)([+-]\d+)", line)
            if match:
                name, w, h, x, y = match.groups()
                if int(x) <= cx < int(x) + int(w) and int(y) <= cy < int(y) + int(h):
                    log(f"handoff: terminal xid={terminal} geometry={geometry} monitor={name}")
                    return name
                dx = max(int(x) - cx, 0, cx - (int(x) + int(w) - 1))
                dy = max(int(y) - cy, 0, cy - (int(y) + int(h) - 1))
                candidate = (dx * dx + dy * dy, name)
                if nearest is None or candidate < nearest:
                    nearest = candidate
        if nearest:
            log(f"handoff: terminal xid={terminal} geometry={geometry} monitor={nearest[1]} (nearest)")
            return nearest[1]
    except (OSError, subprocess.SubprocessError, ValueError) as error:
        log(f"handoff: terminal lookup error={type(error).__name__}")
    log(f"handoff: terminal xid={terminal} geometry={geometry} monitor=missing")
    return ""


def slack_deep_link(url):
    """Convert a workspace channel or message URL to a desktop link."""
    parsed = urlsplit(checked_url(url))
    match = re.fullmatch(r"/archives/([CDG][A-Z0-9]+)(?:/p([0-9]{7,}))?/?", parsed.path)
    if parsed.hostname not in SLACK_HOSTS or not match:
        raise ValueError("Unsupported Slack destination; use a channel or message permalink")
    team = os.environ.get("SLACK_TEAM_ID", "")
    config = Path(os.environ.get("SLACK_OPEN_TEAMS_CONFIG", str(
        Path(os.environ.get("XDG_CONFIG_HOME", str(Path.home() / ".config"))) / "slack-open/teams")))
    if not team and config.is_file():
        for line in config.read_text().splitlines():
            parts = line.split()
            # Both permalink hosts address this workspace; the desktop app maps its
            # team ID to the enterprise org.
            if len(parts) >= 2 and parts[0] == "loft-labs-inc":
                team = parts[1]
                break
    if not re.fullmatch(r"T[A-Z0-9]+", team):
        raise ValueError("Slack team ID missing; configure slack-open/teams")
    channel, raw_ts = match.groups()
    link = f"slack://channel?team={team}&id={channel}"
    if raw_ts:
        link += f"&message={raw_ts[:-6]}.{raw_ts[-6:]}"
    thread = parse_qs(parsed.query).get("thread_ts", [])
    if raw_ts and not thread:
        thread = [f"{raw_ts[:-6]}.{raw_ts[-6:]}"]
    if thread:
        if len(thread) != 1 or not re.fullmatch(r"[0-9]+\.[0-9]{6}", thread[0]):
            raise ValueError("Invalid Slack thread timestamp")
        link += f"&thread_ts={thread[0]}"
    return link


def open_page(url):
    """Open and select one page in the existing Chrome window, bridge first.

    A stale bridge extension exits 1; xdg-open still reaches the page (11 Nov).
    The bridge gets about a second: a bridge that accepted the request and never
    answered held s for its full timeout first (Piotr, 11 Nov: the right mail
    "but with huge delay"). The bridge selects the page after grouping it;
    neither path asks for a new window.
    """
    taskdata = os.environ.get("TASKDATA")
    taskrc = os.environ.get("TASKRC")
    if ("PYTEST_CURRENT_TEST" in os.environ or "BATS_TEST_FILENAME" in os.environ or
            (taskdata and Path(taskdata).resolve() != (Path.home() / ".task").resolve()) or
            (taskrc and Path(taskrc).resolve() != (Path.home() / ".taskrc").resolve())):
        log("handoff: browser suppressed for test or non-default TASKDATA or TASKRC")
        return
    try:
        timeout = float(os.environ.get("HANDOFF_TAB_TIMEOUT", "1"))
    except ValueError:
        timeout = 1.0
    try:
        run([os.environ.get("HANDOFF_TAB_COMMAND", str(ROOT / "__handoff_tab.py")), "--focus", url],
            timeout=timeout, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
        log(f"handoff: opened via tab bridge {url}")
    except (OSError, subprocess.SubprocessError) as error:
        detail = getattr(error, "stderr", None) or str(error)
        if isinstance(detail, bytes):
            detail = detail.decode(errors="replace")
        log(f"handoff: tab bridge error: {detail.strip()}")
        log(f"handoff: tab bridge failed, fallback xdg-open {url}")
        run(["xdg-open", url], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def navigate_many(urls, terminal, slack_tabs=False):
    """Open URLs and tile the browser or Slack beside the terminal."""
    urls = list(dict.fromkeys(urls))
    files = [u for u in urls if u.startswith('/')]
    urls = [u for u in urls if not u.startswith('/')]
    for path in files:
        open_floating('report', [os.environ.get('HANDOFF_NVIM_COMMAND', 'nvim'), '--', checked_file(path)])
    env = dict(os.environ, LAYOUT_ALACRITTY_WINDOW=terminal)
    is_slack = lambda u: urlsplit(u).hostname in SLACK_HOSTS | {"app.slack.com"}
    desktop = [u for u in urls if is_slack(u)]
    pages = [u for u in urls if u not in desktop]
    for url in desktop:
        deep_link = slack_deep_link(url)
        log(f"handoff: opening desktop {deep_link}")
        run([str(ROOT / "__slack_open.sh"), deep_link], env=dict(env, SLACK_OPEN_LAYOUT="0"),
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    browser = os.environ.get("HANDOFF_BROWSER_COMMAND")
    if browser and pages:
        run([browser, *pages])
    else:
        for page in pages:
            open_page(page)
    if desktop or pages:
        monitor = terminal_monitor(terminal)
        if not terminal or not monitor:
            log("handoff: cannot tile without the source terminal and its monitor")
            return
        env["LAYOUT_MONITOR"] = monitor
        if pages:
            browser_id = window_id("google-chrome")
            if not terminal or not browser_id:
                log("handoff: cannot tile without the source terminal and Chrome window")
                return
            env["LAYOUT_BROWSER_WINDOW"] = browser_id
        run([os.environ.get("HANDOFF_LAYOUT_COMMAND", str(ROOT / "__layouts.sh")),
             "10" if desktop and pages else "8" if desktop else "2"], env=env, stdout=subprocess.DEVNULL)


SESSION_NOTE = re.compile(r"\btmux session ([A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)*)")


def agent_sessions(task):
    """Return declared agent sessions, newest first: `agent:` notes and `tmux session <name>`."""
    names = []
    for annotation in sorted(task.get("annotations", []), key=lambda a: a.get("entry", "")):
        text = annotation.get("description", "")
        key, sep, value = text.partition(":")
        if sep and key.strip().lower() == "agent" and value.strip():
            names.append(value.strip())
        names.extend(SESSION_NOTE.findall(text))
    return list(dict.fromkeys(reversed(names)))


def agent_session(task):
    """Return the newest declared agent session without checking that it lives."""
    sessions = agent_sessions(task)
    return sessions[0] if sessions else ""


def handoff_owner(task):
    """Prefer an explicit owner, then a live recorded session, then Gordon."""
    annotations = sorted(task.get("annotations", []), key=lambda a: a.get("entry", ""), reverse=True)
    for annotation in annotations:
        key, sep, value = annotation.get("description", "").partition(":")
        if sep and key.strip().lower() == "agent" and value.strip():
            return value.strip()
    return live_agent_session(task) or "handoffs"


def live_agent_session(task):
    """Return the newest declared session tmux has-session confirms, or ''."""
    tmux = os.environ.get("HANDOFF_TMUX_COMMAND", "tmux")
    sessions = agent_sessions(task)
    command = newest_note(task, "cmd")
    try:
        argv = shlex.split(command)
        if argv and Path(argv[0]).name == "__spawn_agent.sh" and "--name" in argv:
            sessions = [argv[len(argv) - 1 - argv[::-1].index("--name") + 1]]
        elif argv and Path(argv[0]).name == "__spawn_agent.sh":
            sessions = []
    except (ValueError, IndexError):
        sessions = [] if command else sessions
    if not command and (task_kind(task) in AGENT_KINDS or sessions) and UUID.fullmatch(task.get("uuid", "")):
        sessions.append(task["uuid"][:8] + "-handoff")
    for session in dict.fromkeys(sessions):
        if any(ord(char) < 32 or ord(char) == 127 for char in session):
            continue
        try:
            if subprocess.run([tmux, "has-session", "-t", "=" + session], timeout=5,
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0:
                return session
        except (OSError, subprocess.SubprocessError):
            continue
    return ""


def prefer_linear(task, urls):
    """Include the linked issue alongside any originating Slack thread."""
    urls = list(urls)
    issue = task.get("linear_issue_id", "") or ""
    if not issue:
        done = newest_note(task, "done-when")
        match = re.match(r"linear-closed\s+([A-Z][A-Z0-9]+-[1-9][0-9]*)\b", done)
        issue = match.group(1) if match else ""
    if re.fullmatch(r"[A-Z][A-Z0-9]+-[1-9][0-9]*", issue):
        urls.append(f"https://linear.app/loft/issue/{issue}")
    return list(dict.fromkeys(urls))


def annotation_urls(task):
    """Return the latest target, every explicit link note in task order, then the cmd_page."""
    annotations = sorted(task.get("annotations", []), key=lambda a: a.get("entry", ""))
    target_rows = [a for a in annotations
                   if re.match(r"^\s*target:\s*\S", a.get("description", ""), re.I)]
    urls = []
    if target_rows:
        try:
            urls.append(destination({"uuid": task.get("uuid"), "tags": ["piotr"],
                                     "annotations": [target_rows[-1]]}))
        except ValueError as error:
            print(f"Could not open handoff destination: {error}", file=sys.stderr)
    plain_link = plain_link_row(task)
    for annotation in annotations:
        match = re.match(r"^\s*(link|tab|file):\s*(.*)$", annotation.get("description", ""), re.I)
        if match:
            kind, value = match.groups()
            try:
                urls.append(checked_file(value.strip()) if kind.lower() == 'file' else
                            single_url(value, any_host=plain_link or kind.lower() == 'tab'))
            except ValueError as error:
                print(f"Could not open handoff destination: {error}", file=sys.stderr)
    urls.append(cmd_page(task))
    return list(dict.fromkeys(url for url in urls if url))


def cmd_page(task):
    """Return the page a legacy `cmd: xdg-open <url>` note opens, or ''."""
    try:
        args = shlex.split(newest_note(task, "cmd"))
        if len(args) == 2 and args[0] == "xdg-open":
            return checked_url(args[1], any_host=True)
    except ValueError:
        pass
    return ""


AGENT_KINDS = {"agent", "claude", "codex"}
KINDS = {"slack", "command", "pr", "ack", "email", "meeting", "approval", "other"} | AGENT_KINDS
# The fixed line puts the row's command in the next editing buffer, unsubmitted,
# and arms a one-shot hook: the first command Piotr runs there that exits 0
# calls `verify` (Piotr, 11 Nov: "once command is ran verify it and close task").
# no_equals: zsh reads a word that starts with `=` as a command path, so
# `tmux switch-client -t =76e4-cloudzero-login` failed with "zsh: 76e4-cloudzero-login
# not found" on 12 Nov 12:05Z and Start looked broken (claude ledger 9ae24e1d).
PREFILL = (' setopt no_equals;'
           ' xdg-open() { command xdg-open "$@" > >(sed \"/^[Oo]pening in existing browser session\\.$/d\") 2> >(sed -E \"/zygote_linux\\.cc:.*Broken pipe|zygote_main_linux\\.cc:.*Broken pipe/d\" >&2); };'
           ' handoff_ran() { HANDOFF_RAN=1; };'
           ' handoff_rc() { local rc=$?; [[ -n $HANDOFF_RAN ]] || return 0; unset HANDOFF_RAN;'
           ' (( rc == 0 )) || return 0;'
           ' precmd_functions=(${precmd_functions:#handoff_rc});'
           ' preexec_functions=(${preexec_functions:#handoff_ran});'
           ' print -r -- "handoff: verifying ${HANDOFF_UUID[1,8]} in background";'
           ' "$HANDOFF_NAVIGATOR" verify "$HANDOFF_UUID" </dev/null >/dev/null 2>&1 &! };'
           ' preexec_functions+=(handoff_ran); precmd_functions+=(handoff_rc);'
           ' print -rz -- "$HANDOFF_CMD"; unset HANDOFF_CMD; clear')
# The floating pane geometry the brief floater uses (__handoff_floater.sh).
FLOAT = ["-x", "90%", "-y", "65%", "-X", "5%", "-Y", "30%"]


def newest_note(task, key):
    """Return the newest `key:` note's text, inner lines kept, or ''."""
    pattern = re.compile(rf"^\s*{re.escape(key)}:[^\S\n]*", re.I)
    values = [pattern.sub("", a.get("description", ""), count=1)
              for a in sorted(task.get("annotations", []), key=lambda a: a.get("entry", ""))
              if pattern.match(a.get("description", ""))]
    return values[-1].strip() if values else ""


def task_kind(task):
    """Read the row's kind; rows written before the field keep their actions."""
    kind = task.get("kind", "")
    if kind in KINDS:
        return kind
    if "draft" in task.get("tags", []):
        return "slack"
    return "command" if newest_note(task, "cmd") else "other"


def plain_link_row(task):
    """Allow a handoff's direct link when it has no separate action."""
    return ("piotr" in task.get("tags", []) and task_kind(task) == "other"
            and not newest_note(task, "cmd") and not newest_note(task, "tab"))


def copy_to_clipboard(text):
    """Copy text with wl-copy on Wayland, falling back to xclip."""
    commands = [[os.environ.get("HANDOFF_XCLIP_COMMAND", "xclip"), "-selection", "clipboard"]]
    if os.environ.get("WAYLAND_DISPLAY"):
        commands.insert(0, [os.environ.get("HANDOFF_WLCOPY_COMMAND", "wl-copy")])
    for argv in commands:
        try:
            run(argv, input=text, text=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            return True
        except (OSError, subprocess.SubprocessError):
            continue
    return False


def slack_row(task):
    """A +draft row or a slack kind: the only rows whose brief floater opens on s."""
    return "draft" in task.get("tags", []) or task_kind(task) == "slack"


def origin_pane():
    pane = os.environ.get("TMUX_PANE", "")
    if not re.fullmatch(r"%[0-9]+", pane):
        raise ValueError("no tmux pane to open the floating window over; press s in the handoffs view")
    return pane


def open_floating(title, argv, focus=True):
    """Open a floating tmux pane over the handoffs view; it takes the keyboard unless focus is False."""
    tmux = os.environ.get("HANDOFF_TMUX_COMMAND", "tmux")
    flags = ["-P", "-F", "#{pane_id}"] + ([] if focus else ["-d"])
    # Multiple argv elements bypass tmux's shell-string path.
    pane = run([tmux, "new-pane", *flags, "-t", origin_pane(), *FLOAT, "-T", title, "--", *argv],
               capture_output=True, text=True).stdout.strip()
    if not re.fullmatch(r"%[0-9]+", pane):
        raise ValueError("tmux did not report the floating pane")
    return pane


def open_command_window(uuid, command, focus=True):
    """Queue the command for Enter in a tmux window that stays open."""
    if not command:
        raise ValueError("command handoff has no cmd: note; add one with __tw.sh note <ref> 'cmd: <command>'")
    if any(ord(char) < 32 or ord(char) == 127 for char in command):
        raise ValueError("cmd: note must be one line without control characters")
    tmux = os.environ.get("HANDOFF_TMUX_COMMAND", "tmux")
    argv = ["env", "HANDOFF_CMD=" + command, "HANDOFF_UUID=" + uuid,
            "HANDOFF_NAVIGATOR=" + str(Path(__file__).resolve()), "zsh", "-i"]
    if re.fullmatch(r"%[0-9]+", os.environ.get("TMUX_PANE", "")):
        flags = [] if focus else ["-d"]
        session = run([tmux, "display-message", "-p", "-t", origin_pane(), "#{session_id}"],
                      capture_output=True, text=True).stdout.strip()
        if not re.fullmatch(r"\$[0-9]+", session):
            raise ValueError("tmux did not report the origin session")
        pane = run([tmux, "new-window", "-P", "-F", "#{pane_id}", *flags,
                    "-t", session + ":", "-n", "handoff-" + uuid[:8], *argv],
                   capture_output=True, text=True).stdout.strip()
        if not re.fullmatch(r"%[0-9]+", pane):
            raise ValueError("tmux did not report the new window pane")
    else:
        pane = open_floating("handoff cmd " + uuid[:8], argv, focus)
    run([tmux, "send-keys", "-t", pane, "-l", PREFILL])
    run([tmux, "send-keys", "-t", pane, "Enter"])
    return pane


def attach_agent_session(session):
    """Switch the outer client to the live agent session."""
    tmux = os.environ.get("HANDOFF_TMUX_COMMAND", "tmux")
    current = run([tmux, "display-message", "-p", "-t", origin_pane(), "#{session_name}"],
                  capture_output=True, text=True).stdout.strip()
    if current == session:
        raise ValueError(f"agent session {session} is the session s was pressed in")
    run([tmux, "switch-client", "-t", "=" + session])


def attach_handoff_session(task, session):
    """Switch to the existing session and record the action on the row."""
    attach_agent_session(session)
    run([str(Path.home() / ".claude/scripts/__tw.sh"), "note", task["uuid"],
         "s: attached to live session " + session], capture_output=True, text=True)


def open_sign_split(session, sign_id):
    """Run the signer directly in the agent session for Piotr to use."""
    tmux = os.environ.get("HANDOFF_TMUX_COMMAND", "tmux")
    signer = Path.home() / ".claude/gh-admin/bin/gh-admin-approve"
    run([tmux, "split-window", "-t", "=" + session + ":", str(signer), sign_id])


def report_spawn_failure(task, reason):
    """Show the spawn error and leave it on the task for Gordon."""
    reason = " ".join(reason.split()) or "spawn failed without an error message"
    message = "Agent spawn failed: " + reason
    for argv in (["notify-send", "Handoff", message],
                 [str(Path.home() / ".claude/scripts/__tw.sh"), "note", task["uuid"], "spawn-failed: " + reason]):
        try:
            run(argv, capture_output=True, text=True)
        except (OSError, subprocess.SubprocessError) as error:
            log(f"handoff: could not report spawn failure: {error}")


def spawn_command(command):
    """Parse a literal launcher command without invoking a shell."""
    lexer = shlex.shlex(command, posix=True, punctuation_chars=True)
    lexer.whitespace_split = True
    argv = list(lexer)
    if not argv or Path(argv[0]).name != "__spawn_agent.sh":
        return None
    if any(arg and all(c in "();<>|&" for c in arg) for arg in argv):
        raise ValueError("spawn command must be a single literal command")
    argv = [os.path.expanduser(arg) for arg in argv]
    if "--json" not in argv:
        argv.append("--json")
    return argv


def record_start(uuid):
    run([str(Path.home() / ".claude/scripts/__tw.sh"), "start", uuid], capture_output=True, text=True)


def act_on_kind(task, slack=False):
    """Run what s means for the row once its links are open; returns what it did.

    slack: copy the newest draft: (its brief floater shows the draft); a cmd: also
    waits unfocused, since the draft keeps the keyboard. command: the cmd: waits
    for Enter in a separate tmux window. agent: the newest live `agent:` or
    `tmux session <name>` session is selected in the outer client.
    none: nothing applied. failed: the action was logged with its remedy.
    """
    kind = task_kind(task)
    slack = slack or slack_row(task)
    command = newest_note(task, "cmd")
    # annotation_urls already opened a cmd_page, so it needs no window.
    runnable = not cmd_page(task) and (command or kind == "command")
    try:
        sign_notes = any(re.match(r"^\s*sign:", a.get("description", ""), re.I)
                         for a in task.get("annotations", []))
        sign_id = newest_note(task, "sign") if kind == "agent" and newest_note(task, "agent") == "gh-admin" and sign_notes else None
        if sign_id is not None and not re.fullmatch(r"[0-9a-f]{32}", sign_id):
            raise ValueError("invalid sign id: expected 32 lowercase hex characters")
        if kind in AGENT_KINDS and not command and not newest_note(task, "agent-brief"):
            report_spawn_failure(task, "add a cmd: or agent-brief: note before starting this agent")
            return "failed"
        if (command or kind in AGENT_KINDS) and (session := live_agent_session(task)):
            attach_agent_session(session)
            if sign_id is not None:
                open_sign_split(session, sign_id)
            return "agent"
        spawn_argv = spawn_command(command) if command else None
        if spawn_argv:
            if kind in AGENT_KINDS:
                provider = "claude" if kind == "agent" else kind
                # The launcher uses the last occurrence, so leave literal arguments intact.
                spawn_argv += ["--runner", provider, "--origin", "piotr"]
            try:
                result = run(spawn_argv, timeout=120, capture_output=True, text=True)
            except subprocess.CalledProcessError as error:
                report_spawn_failure(task, (error.stderr or "").strip() or f"exit {error.returncode}")
                raise
            session = json.loads(result.stdout.splitlines()[-1])["session"]
            if not re.fullmatch(r"[a-zA-Z0-9_-]+", session):
                raise ValueError("spawn returned an invalid session")
            # The launcher may associate its own task, not this handoff row.
            # Record the returned name here so key 0 can find it later.
            run([str(Path.home() / ".claude/scripts/__tw.sh"), "note", task["uuid"],
                 "tmux session " + session], capture_output=True, text=True)
            if sign_id is not None:
                open_sign_split(session, sign_id)
                attach_agent_session(session)
            return "agent"
        if kind in AGENT_KINDS and not command:
            uuid = task["uuid"]
            if not UUID.fullmatch(uuid):
                raise ValueError("invalid task UUID")
            session = uuid[:8] + "-handoff"
            if live_agent_session({"annotations": [{"description": "tmux session " + session}]}):
                attach_handoff_session(task, session)
                if sign_id is not None:
                    open_sign_split(session, sign_id)
                return "agent"
            brief = newest_note(task, "agent-brief")
            if not brief:
                raise ValueError("agent handoff needs an agent-brief: note")
            spawn = os.environ.get("HANDOFF_SPAWN_COMMAND", str(Path.home() / ".claude/scripts/__spawn_agent.sh"))
            argv = [spawn, "--name", uuid[:8] + "-handoff", "--cwd", str(Path.home() / "loft"),
                    "--origin", "piotr", "--task", uuid, "--prompt", brief, "--json"]
            argv += ["--runner", "claude" if kind == "agent" else kind]
            agent = newest_note(task, "agent")
            if re.fullmatch(r"[a-zA-Z0-9_-]+", agent) and any(
                (Path.home() / directory / (agent + suffix)).is_file()
                for directory, suffix in ((".claude/agents", ".md"), (".codex/agents", ".toml"))
            ):
                argv += ["--agent", agent]
            try:
                result = run(argv, timeout=120, capture_output=True, text=True)
            except subprocess.CalledProcessError as error:
                held = re.search(r"task ([0-9a-fA-F-]+) is already held by live tmux session '([a-zA-Z0-9_-]+)'", error.stderr or "")
                if held and uuid.lower().startswith(held.group(1).lower()):
                    attach_handoff_session(task, held.group(2))
                    if sign_id is not None:
                        open_sign_split(held.group(2), sign_id)
                    return "agent"
                report_spawn_failure(task, (error.stderr or "").strip() or f"exit {error.returncode}")
                raise
            except (OSError, subprocess.SubprocessError) as error:
                report_spawn_failure(task, str(error))
                raise
            session = json.loads(result.stdout.splitlines()[-1])["session"]
            if not re.fullmatch(r"[a-zA-Z0-9_-]+", session):
                raise ValueError("spawn returned an invalid session")
            if sign_id is not None:
                open_sign_split(session, sign_id)
                attach_agent_session(session)
            return "agent"
        if slack:
            draft = newest_note(task, "draft")
            if draft and not copy_to_clipboard(draft):
                log("Could not copy the draft: install xclip or wl-copy, then press s again.")
            if runnable:
                open_command_window(task["uuid"], command, focus=False)
            return "slack"
        if runnable:
            open_command_window(task["uuid"], command)
            return "command"
        session = live_agent_session(task) if not command else ""
        if session:
            attach_agent_session(session)
            return "agent"
    except subprocess.CalledProcessError as error:
        detail = (error.stderr or "").strip()
        log(f"handoff: {kind} action on {task.get('uuid')} failed: exit {error.returncode}" + (f": {detail}" if detail else ""))
        return "failed"
    except (ValueError, KeyError, IndexError, OSError, subprocess.SubprocessError) as error:
        log(f"handoff: {kind} action on {task.get('uuid')} failed: {error}")
        return "failed"
    return "none"


def verify(task):
    """After the row's cmd: exits 0, let its done-when probe close the row with proof.

    The probe (__handoff_probe.py run) owns the evidence and the close; a row
    without a machine-checkable done-when, or one the probe does not prove,
    stays open with a note saying why.
    """
    uuid = task["uuid"]
    tw = os.environ.get("HANDOFF_TW_WRAPPER", str(Path.home() / ".claude/scripts/__tw.sh"))
    probe = newest_note(task, "done-when")
    if not probe or probe.split()[0].lower() == "manual":
        why = "no machine-checkable done-when"
    else:
        try:
            result = subprocess.run([os.environ.get("HANDOFF_PROBE_COMMAND",
                                                    str(Path.home() / ".claude/scripts/__handoff_probe.py")),
                                     "run", "--uuid", uuid], capture_output=True, text=True, timeout=120)
            lines = [line for line in result.stdout.splitlines() if line.startswith(uuid[:8])]
            verdict = (lines or [result.stderr.strip() or f"probe exit {result.returncode}"])[-1]
            if result.returncode == 2:
                log(f"handoff: closed {uuid[:8]} by done-when probe: {verdict}")
                return 0
            why = f"done-when not proved ({verdict})"
        except (OSError, subprocess.SubprocessError) as error:
            why = f"done-when probe failed ({error})"
    # A timer can close the row before or during our probe. An empty probe
    # result is not evidence that it remained pending.
    def current():
        rows = task_export(os.environ.get("HANDOFF_TASK_COMMAND", "task"), uuid)
        if len(rows) != 1 or rows[0].get("uuid", "").lower() != uuid.lower():
            raise ValueError("task state unavailable")
        return rows[0]

    def closed(row):
        if row.get("status") == "completed":
            proof = newest_note(row, "done-when proved")
            actor = "done-when probe" if "__handoff_probe.py" in proof else "another action (actor unknown)"
            log(f"handoff: {uuid[:8]} already closed by {actor}")
            return True
        return False

    try:
        if closed(current()):
            return 0
        note = f"s: cmd exited 0; {why}; row stays open"
        result = subprocess.run(live_argv([tw, "--all", "note", uuid, note]), capture_output=True, text=True, timeout=15)
        if closed(current()):
            return 0
        if result.returncode:
            detail = (result.stderr or result.stdout).strip().splitlines()
            log(f"handoff: {uuid[:8]} could not save result: {detail[-1] if detail else 'note failed'}")
            return 1
        log(f"handoff: {uuid[:8]} {note}")
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        log(f"handoff: {uuid[:8]} could not check or save result: {type(error).__name__}")
    return 1


def wait_for_slack_focus():
    """Wait briefly for the desktop app to raise itself before restoring the draft."""
    deadline = time.monotonic() + 3
    while time.monotonic() < deadline:
        try:
            slack = window_id("slack")
            active = run(["xdotool", "getactivewindow"], capture_output=True, text=True).stdout.strip()
            if slack and active == slack:
                return
        except (OSError, subprocess.SubprocessError):
            return
        time.sleep(0.1)


def show_slack_draft(pane, terminal, runtime):
    """Position the pinned brief at its draft and restore its terminal window."""
    if re.fullmatch(r"%[0-9]+", pane):
        socket = runtime / ("handoff-" + pane[1:] + ".sock")
        expression = ("luaeval(\"(function() local l=vim.api.nvim_buf_get_lines(0,0,-1,false); "
                      "for i=#l,1,-1 do if l[i]=='<!-- begin generated draft -->' then "
                      "vim.api.nvim_win_set_cursor(0,{math.min(i+2,#l),0}); "
                      "vim.cmd('normal! zz'); return true end end return false end)()\")")
        try:
            run([os.environ.get("HANDOFF_NVIM_COMMAND", "nvim"), "--server", socket,
                 "--remote-expr", expression], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except (OSError, subprocess.SubprocessError) as error:
            print(f"Could not position handoff draft: {error}", file=sys.stderr)
    if terminal:
        try:
            run(["xdotool", "windowactivate", terminal], stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL)
        except (OSError, subprocess.SubprocessError) as error:
            print(f"Could not restore terminal focus: {error}", file=sys.stderr)


def open_block(path, *, any_host=False, skip_slack=False):
    """Read only the editable generated block; never interpret the draft.

    Prepare skips writing the block while the editor holds the brief, so a
    missing block opens the task's own links instead of nothing (9 Nov).
    """
    text = Path(path).read_text()
    match = re.search(r"<!-- begin open -->[^\S\n]*\n(.*?)\n<!-- end open -->", text, re.S)
    if not match:
        return []
    lines = [line.strip() for line in match.group(1).splitlines() if line.strip()]
    if skip_slack:
        lines = [line for line in lines if urlsplit(line).hostname not in SLACK_HOSTS | {"app.slack.com"}]
    return [checked_file(line) if line.startswith('/') else checked_url(line, any_host=any_host) for line in lines]


def navigation_urls(task, path):
    """Prefer a draft's latest target over Slack URLs saved in its editable block."""
    has_draft_target = "draft" in task.get("tags", []) and bool(newest_note(task, "target"))
    annotations = annotation_urls(task)
    block = open_block(path, any_host=plain_link_row(task), skip_slack=has_draft_target)
    return list(dict.fromkeys((annotations + block) if has_draft_target else (block + annotations)))


def standing_merge_urls(task_bin, uuid):
    """Refresh the merge row, then verify only its current explicit PR links."""
    run(["python3", Path.home() / ".claude/scripts/__merge_row_sync.py"], timeout=180,
        stdout=subprocess.DEVNULL)
    rows = task_export(task_bin, uuid)
    if len(rows) != 1 or rows[0].get("uuid", "").lower() != uuid.lower() or "standing" not in rows[0].get("tags", []):
        raise ValueError("Standing merge row did not resolve")
    spec = importlib.util.spec_from_file_location("merge_row_sync", Path.home() / ".claude/scripts/__merge_row_sync.py")
    merge_sync = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(merge_sync)
    ready_urls = {pr["url"] for pr in merge_sync.fetch() if merge_sync.ready(pr, {})}
    urls = []
    for annotation in rows[0].get("annotations", []):
        match = re.fullmatch(r"\s*link:\s*(https://github[.]com/[^/\s]+/[^/\s]+/pull/[0-9]+)\s*", annotation.get("description", ""), re.I)
        if not match or match.group(1) in urls:
            continue
        url = match.group(1)
        if url in ready_urls:
            urls.append(url)
    return urls


def task_export(task_bin, *filters):
    result = run([task_bin, "rc.context=none", "rc.hooks=off", "rc.verbose=nothing",
                  "rc.gc=off", *filters, "export"], capture_output=True, text=True)
    return json.loads(result.stdout)


def main(argv=None):
    args = list(sys.argv[1:] if argv is None else argv)
    mode = args.pop(0) if args and args[0] in {"start", "stop", "verify"} else "start"
    if not args or not (UUID.fullmatch(args[0]) or ("--resolve" in args and re.fullmatch(r"[0-9a-fA-F]{8}", args[0]))):
        print("Select a handoff using its full task UUID.", file=sys.stderr)
        return 2
    uuid = args[0]
    task_bin = os.environ.get("HANDOFF_TASK_COMMAND", "task")
    if "--dry-run-merge" in args:
        if uuid.lower() != MERGE_ROW:
            raise ValueError("Dry run is only available for the standing merge row")
        print("\n".join(standing_merge_urls(task_bin, uuid)))
        return 0
    if mode == "verify":
        rows = task_export(task_bin, uuid)
        if len(rows) != 1 or rows[0].get("uuid", "").lower() != uuid.lower():
            raise ValueError("Task UUID did not resolve to exactly one task")
        return verify(rows[0])
    runtime = Path(os.environ.get("XDG_RUNTIME_DIR", "/tmp")) / "taskwarrior-tui"
    runtime.mkdir(mode=0o700, parents=True, exist_ok=True)
    state = runtime / "handoff-work.json"
    floater = Path(os.environ.get("HANDOFF_FLOATER_COMMAND", str(ROOT / "__handoff_floater.sh")))
    with (runtime / "handoff-work.lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        old = json.loads(state.read_text()) if state.exists() else {}
        if mode == "stop":
            if old.get("uuid") != uuid:
                return 0
            run([floater, "close", uuid, old["pane"]])
            if old.get("terminal"):
                run([os.environ.get("HANDOFF_LAYOUT_COMMAND", str(ROOT / "__layouts.sh")), "1"],
                    env=dict(os.environ, LAYOUT_ALACRITTY_WINDOW=old["terminal"]), stdout=subprocess.DEVNULL)
            state.unlink(missing_ok=True)
            return 0
        # The hook starts us before Taskwarrior commits the modification.
        # Wait briefly for the start to become visible in the database.
        for attempt in range(40):
            rows = task_export(task_bin, uuid)
            if mode != "start" or "--resolve" in args or (rows and (rows[0].get("start") or "piotr" not in rows[0].get("tags", []))):
                break
            time.sleep(0.05)
        if len(rows) != 1 or not rows[0].get("uuid", "").lower().startswith(uuid.lower()):
            raise ValueError("Task UUID did not resolve to exactly one task")
        task = rows[0]
        is_merge = task.get("uuid", "").lower() == MERGE_ROW and "standing" in task.get("tags", [])
        if "piotr" not in task.get("tags", []) and not is_merge:
            return 0
        # A stale selection can still be started after the board hides a draft.
        # Resolve the recorded blocker before any draft window or link opens.
        blocked = False
        after = newest_note(task, "after") if "draft" in task.get("tags", []) else None
        if after and after.lower() != "none":
            if not UUID.fullmatch(after):
                raise ValueError("Invalid draft dependency")
            blockers = task_export(task_bin, after)
            if len(blockers) != 1 or blockers[0].get("uuid", "").lower() != after.lower():
                raise ValueError("Draft dependency did not resolve")
            blocker = blockers[0]
            if blocker.get("status") not in ("pending", "waiting", "completed"):
                raise ValueError("Draft dependency is not pending or completed")
            if blocker.get("status") in ("pending", "waiting") and "settled" not in (blocker.get("tags") or []):
                task = blocker
                uuid = after
                blocked = True
        if "--resolve" in args:
            files = [u for u in annotation_urls(task) if u.startswith('/')]
            brief_path = Path(os.environ.get('XDG_STATE_HOME', str(Path.home() / '.local/state'))) / 'taskwarrior/briefs' / task['uuid'] / 'brief.md'
            if not files and brief_path.is_file():
                files = [u for u in open_block(brief_path, any_host=plain_link_row(task)) if u.startswith('/')]
            url = files[-1] if files else destination(task)
            if url:
                print(url)
            return 0
        # This detached process runs after the originating hook returns.
        if not task.get("start") and not blocked and not is_merge:
            return 0
        command = newest_note(task, "cmd")
        if task_kind(task) in AGENT_KINDS and not command and not newest_note(task, "agent-brief"):
            act_on_kind(task)
            run([task_bin, "rc.context=none", "rc.hooks=off", "rc.confirmation=no", uuid, "stop"],
                capture_output=True, text=True)
            return 1
        if task_kind(task) in AGENT_KINDS or (command and spawn_command(command)) or agent_sessions(task):
            record_start(uuid)
        if (task_kind(task) in AGENT_KINDS and not command) or (command and spawn_command(command)):
            act_on_kind(task)
            return 0
        if uuid.lower() == MERGE_ROW and "standing" in task.get("tags", []):
            tmux = os.environ.get("HANDOFF_TMUX_COMMAND", "tmux")
            session = run([tmux, "display-message", "-p", "-t", origin_pane(), "#{session_id}"],
                          capture_output=True, text=True).stdout.strip()
            if not re.fullmatch(r"\$[0-9]+", session):
                raise ValueError("tmux did not report the origin session")
            run([tmux, "new-window", "-S", "-t", session + ":", "-n", "merge-queue",
                 str(Path.home() / ".claude/scripts/__merge_row_run.sh")])
            return 0
        if task_kind(task) == "approval":
            pane = os.environ.get("TMUX_PANE", "")
            run([floater, "pin", uuid, pane])
            run([floater, "focus", uuid, pane])
            return 0
        pane = os.environ.get("TMUX_PANE", "")
        terminal = window_id("alacritty")
        # Piotr, 11 Nov 12:44: "do not open the floating window brief for
        # anything else than slack". Other rows act directly.
        slack = slack_row(task)
        if old and old.get("uuid") != uuid and (old.get("pane") != pane or not slack):
            run([floater, "close", old["uuid"], old["pane"]])
        state.write_text(json.dumps({"uuid": uuid, "pane": pane, "terminal": terminal}))
        try:
            prepared = run([floater, "prepare", uuid, pane], capture_output=True, text=True,
                           env=dict(os.environ, HANDOFF_TASK_UUID=uuid)).stdout.strip()
            urls = navigation_urls(task, prepared)
            if not urls:
                fallback_task = dict(task, annotations=[a for a in task.get("annotations", [])
                    if not re.match(r"^\s*(target|link):", a.get("description", ""), re.I)])
                fallback = destination(fallback_task)
                urls = [fallback] if fallback else []
            urls = prefer_linear(task, urls)
            previous_owner = os.environ.get("HANDOFF_AGENT")
            os.environ["HANDOFF_AGENT"] = handoff_owner(task)
            try:
                navigate_many(urls, terminal)
            finally:
                if previous_owner is None:
                    os.environ.pop("HANDOFF_AGENT", None)
                else:
                    os.environ["HANDOFF_AGENT"] = previous_owner
            action = act_on_kind(task, slack)
            if action == "none" and not urls:
                # Nothing to open or run: Gordon fixes the row (link:, cmd: or agent:).
                log(f"handoff: no action on {uuid}")
        finally:
            if slack:
                run([floater, "pin", uuid, pane])
        if slack and action != "agent":
            if any(urlsplit(url).hostname in SLACK_HOSTS for url in urls):
                wait_for_slack_focus()
            show_slack_draft(pane, terminal, runtime)
            if re.fullmatch(r"%[0-9]+", pane):
                # A cmd: pane may hold the keyboard; the draft brief takes it back.
                run([os.environ.get("HANDOFF_TMUX_COMMAND", "tmux"), "select-window", "-t", pane])
                run([floater, "focus", uuid, pane])
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, OSError, subprocess.SubprocessError) as error:
        print(f"Handoff navigation: {error}", file=sys.stderr)
        sys.exit(1)
