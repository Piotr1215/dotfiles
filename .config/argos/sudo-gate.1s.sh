#!/usr/bin/env bash
set -eo pipefail

# Render pending sudo requests, or refuse one after rechecking its state.
# Same label size as the other panel labels (see panel_label_size).
SUDO_GATE_PANEL_SIZE=12
# shellcheck source=/dev/null
if source "$HOME/dev/dotfiles/scripts/__lib_screen.sh" 2>/dev/null; then
    SUDO_GATE_PANEL_SIZE=$(panel_label_size 12) || SUDO_GATE_PANEL_SIZE=12
fi
export SUDO_GATE_PANEL_SIZE
exec python3 - "$0" "$@" <<'PY'
import hashlib
import html
import json
import math
import os
import re
import shlex
import signal
import shutil
import subprocess
import sys
import textwrap
import time

script, *args = sys.argv[1:]
pending = os.environ.get("SUDO_GATE_PENDING_DIR", "/run/sudo-agent-gate/pending")
comm = "sudo"
proc_root = "/proc"
if os.environ.get("SUDO_GATE_TEST_MODE") == "1":
    comm = os.environ.get("SUDO_GATE_TEST_COMM", comm)
    proc_root = os.environ.get("SUDO_GATE_TEST_PROC_ROOT", proc_root)
now = time.time()


def pid_exists(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OverflowError as error:
        raise ValueError("invalid pid") from error


def live(path, strict=False):
    try:
        with open(path, encoding="utf-8") as source:
            record = json.load(source)
        pid, ts = record["sudo_pid"], record["ts"]
        if type(pid) is not int or pid <= 0 or type(ts) not in (int, float) or not math.isfinite(ts):
            raise ValueError("invalid pid or timestamp")
        if os.path.basename(path) != f"{pid}.json":
            raise ValueError("invalid filename")
        for key in ("command", "detection", "agent"):
            if not isinstance(record.get(key), str) or not record[key]:
                raise ValueError("invalid request")
        start = record.get("start_time")
        if start is None:
            if not 0 <= now - ts < 120:
                return None
        else:
            if not isinstance(start, str) or not start.isdigit():
                raise ValueError("invalid process start")
            with open(f"{proc_root}/{pid}/stat", encoding="utf-8") as source:
                actual = source.read().rsplit(")", 1)[1].split()[19]
            if start != actual:
                return None
        for key in ("cwd", "session", "pane"):
            if not isinstance(record.get(key), str) or not record[key].strip():
                record[key] = "unknown"
        with open(f"{proc_root}/{pid}/comm", encoding="utf-8") as source:
            if source.read().strip() != comm:
                return None
        with open(f"{proc_root}/{pid}/task/{pid}/children", encoding="utf-8") as source:
            children = source.read().split()
        for child in children:
            try:
                with open(f"{proc_root}/{child}/cmdline", "rb") as source:
                    command = source.read().split(b"\0")
            except FileNotFoundError:
                # A vanished child is safe only once the process is gone.
                if strict and pid_exists(int(child)):
                    raise
                continue
            if not any(command):
                # A just-exited gate helper can be a zombie until sudo reaps it.
                continue
            if not any(arg == b"/usr/local/sbin/sudo-agent-gate" or
                       (os.environ.get("SUDO_GATE_TEST_MODE") == "1" and
                        arg.endswith(b"/__sudo_agent_gate.py")) for arg in command):
                return None
        return record
    except FileNotFoundError:
        if strict:
            name = os.path.basename(path).removesuffix(".json")
            if not name.isdigit() or int(name) <= 0 or pid_exists(int(name)):
                raise
        return None
    except (OSError, ValueError, TypeError, KeyError, IndexError):
        if strict:
            raise
        return None


def safe(value):
    return html.escape(str(value).replace("\n", " ").replace("\r", " "), quote=True).replace("|", "&#124;")


def scan():
    try:
        with os.scandir(pending) as entries:
            paths = sorted(entry.path for entry in entries if entry.name.endswith(".json"))
    except FileNotFoundError:
        return [], False, False
    except OSError:
        return [], True, False
    records = []
    unknown = False
    for path in paths:
        try:
            record = live(path, strict=True)
            if record:
                records.append(record)
        except (OSError, ValueError, TypeError, KeyError, IndexError):
            unknown = True
    # The gate's queue order: the first record is the one a touch allows.
    records.sort(key=lambda record: (record["ts"], record["sudo_pid"]))
    return records, unknown, bool(paths)


def tmux_path():
    test = os.environ.get("SUDO_GATE_TEST_MODE") == "1"
    return (os.environ.get("SUDO_GATE_TMUX") if test else None) or "/usr/local/bin/tmux"

# The floater: Alt+n's window with every sudo of the Bash call that asks for root, in
# full, so Piotr can see "aha, the agent somewhere in its bash call tries to sudo
# whatever" (28 Nov) and allow or refuse the call at once. It reads the gate's
# root-owned records; the call text is what the agent's shell runs, from /proc, the
# same for Claude Code and Codex.
ASSIGN = re.compile(r"[A-Za-z_][A-Za-z0-9_]*=")
# A word the shell expands when it runs: the gate lets it stand for any one word.
LOOSE = re.compile(r"[$`*?\[~]")
ROOT_PATH = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin"
# The group of a waiting sudo the gate found in neither the call nor its scripts.
UNLISTED = "\0"


def plain(text):
    """Text for the terminal: control characters shown as \\xNN, so a command cannot
    move the cursor or hide part of itself."""
    return re.sub(r"[\x00-\x08\x0b-\x1f\x7f-\x9f]", lambda m: f"\\x{ord(m.group()):02x}", str(text))


def allow_line(words):
    """The allow-list line for exactly these sudo words, or None and why it cannot be one.
    The gate checks the line again before it writes it."""
    argv = list(words)
    while argv and argv[0] in ("-n", "--non-interactive"):
        argv.pop(0)
    if argv[:1] == ["--"]:
        argv.pop(0)
    if not argv:
        return None, "no command"
    if argv[0].startswith("-") or ASSIGN.match(argv[0]):
        return None, "uses sudo options or VAR=value"
    if any(LOOSE.search(w) for w in argv):
        return None, "uses variables or globs, so the command is not known until it runs"
    program = argv[0] if os.path.isabs(argv[0]) else shutil.which(argv[0], path=ROOT_PATH)
    if not program:
        return None, f"{argv[0]} is not on root's PATH"
    program = os.path.realpath(program)
    return (shlex.join([program, *argv[1:]]) if len(argv) > 1 else "exactly " + shlex.quote(program)), ""


def allowed_lines():
    """The allow list's lines, so the floater marks what any agent already runs with no
    touch. The file is world-readable; a test reads only the file it names."""
    test = os.environ.get("SUDO_GATE_TEST_MODE") == "1"
    path = os.environ.get("SUDO_GATE_RULES_FILE", "") if test else "/etc/sudo-agent-gate/allow"
    try:
        with open(path, encoding="utf-8") as handle:
            return {line.split("#", 1)[0].strip() for line in handle} - {""}
    except OSError:
        return set()


def read_script(path, digest):
    """A script as Piotr can read it, and whether it is what the gate pinned when the
    request arrived (None when he cannot read it)."""
    try:
        with open(path, "rb") as handle:
            data = handle.read()
    except OSError as exc:
        return f"cannot read it as you: {exc.strerror}", None
    return data[:200_000].decode("utf-8", "replace"), hashlib.sha256(data).hexdigest() == digest


def items_for(record):
    """The numbered rows for one request: every sudo the gate found in its Bash call and
    in the scripts on its way, the waiting one marked. The gate finds them, since a touch
    approves exactly those rows."""
    call = record.get("call") if isinstance(record.get("call"), dict) else {}
    rows = []
    for number, row in enumerate(call.get("rows") or []):
        words = row.get("words") if isinstance(row.get("words"), list) else None
        line, why = allow_line(words) if words is not None else (None, "a quote the gate could not read")
        rows.append({"text": str(row.get("text", "")), "line": line, "why": why, "waiting": number == call.get("waiting"),
                     "from": str(row.get("from") or ""), "asks": row.get("asks") is not False,
                     "loose": [w for w in words or [] if LOOSE.search(w)]})
    if not any(row["waiting"] for row in rows):
        try:
            line, why = allow_line(shlex.split(record["command"])[1:])
        except (ValueError, KeyError):
            line, why = None, "no command"
        rows.insert(0, {"text": record.get("command", ""), "line": line, "why": why, "waiting": True,
                        "from": UNLISTED if call else "", "asks": False, "loose": []})
    return rows


def wrap(text, width, indent):
    lines = []
    for raw in plain(text).split("\n"):
        lines += textwrap.wrap(raw, max(20, width - indent), break_long_words=True, break_on_hyphens=False,
                               replace_whitespace=False, drop_whitespace=False) or [""]
    return [lines[0]] + [" " * indent + line for line in lines[1:]] if lines else [""]


BOLD, DIM, RED, YELLOW, GREEN, INVERT, RESET = "\033[1m", "\033[2m", "\033[31m", "\033[33m", "\033[32m", "\033[7m", "\033[0m"


def excerpt(text, width, whole):
    """A script or Bash call, indented and wrapped, every sudo in red; 12 lines unless whole."""
    body = text.rstrip("\n").split("\n")
    shown = body if whole else body[:12]
    out = []
    for line in shown:
        for part in wrap(line, width - 4, 4):
            out.append("    " + re.sub(r"(?<![\w/.-])sudo(?![\w.-])", f"{RED}{BOLD}sudo{RESET}", part))
    if len(body) > len(shown):
        out.append(f"    {DIM}... {len(body) - len(shown)} more lines, s shows all{RESET}")
    return out


def keyed(key, text, width):
    """A key and what it does, the text wrapped under itself."""
    lines = wrap(text, width, 11)
    return [f"{BOLD}{key:<10}{RESET} {lines[0]}", *lines[1:]]


def render(records, selected, width, whole, status):
    """The floater's screen as text."""
    return body(records, selected, width, whole) + (footer(width, whole, status) if records else [])


def body(records, selected, width, whole):
    """What the request shows, above the keys; the floater scrolls it."""
    if not records:
        return [f"{DIM}No agent root request waiting. This window closes in a moment.{RESET}"]
    first = records[0]
    rows = items_for(first)
    out = [f"{BOLD}{plain(first['agent'])}{RESET} asks for root"]
    out += [DIM + line + RESET for line in wrap(f"pane {first.get('session', '')} {first.get('pane', '')}   cwd {first.get('cwd', '')}", width, 0)] + [""]
    have = allowed_lines()
    group = None
    for number, row in enumerate(rows, 1):
        if row["from"] != group:
            group = row["from"]
            title = ("the waiting sudo: a program the call runs started it, so the call does not show it" if group == UNLISTED else
                     f"sudo in {group}" if group else "sudo in this Bash call" if first.get("call") else "sudo call")
            out += ([""] if number > 1 else []) + [BOLD + line + RESET for line in wrap(title, width, 0)]
        known = bool(row["line"]) and row["line"] in have
        mark = "[=]" if known else "[x]" if number in selected else "[ ]" if row["line"] else " - "
        head = f" {number:>2} {mark} "
        text = wrap(row["text"], width, len(head))
        tag = f"  {INVERT}{RED} WAITING FOR YOUR TOUCH {RESET}" if row["waiting"] else ""
        out.append(head + BOLD + text[0] + RESET + tag)
        out += [BOLD + line + RESET for line in text[1:]]
        notes = [(GREEN, "in the allow list: any agent runs it with no touch")] if known else []
        if row["asks"] and not row["waiting"]:
            notes.append((YELLOW, "not covered by your touch: asks again when it runs"))
        elif row["loose"]:
            notes.append((YELLOW, f"{', '.join(row['loose'])}: any one word, set when it runs"))
        if not row["line"] and not row["loose"]:
            notes.append((DIM, f"cannot be allowed always: {row['why']}"))
        for color, note in notes:
            out += [" " * len(head) + color + line.strip() + RESET for line in wrap(note, width, len(head))]
    if first.get("call"):
        out += ["", f"{BOLD}the whole Bash call{RESET}"] + excerpt(first["call"]["text"], width, whole)
    for path, digest in (first.get("scripts") or {}).items():
        text, same = read_script(path, digest)
        out += [""] + [BOLD + line + RESET for line in wrap(f"script on the way to this sudo: {path}", width, 0)]
        out.append(f"    {GREEN}same as when the request arrived{RESET}" if same else
                   f"    {RED}CHANGED since the request: the gate will refuse it{RESET}" if same is False else
                   f"    {YELLOW}{plain(text)}{RESET}")
        if same:
            out += excerpt(text, width, whole)
    if first.get("busy"):
        out += ["", f"{YELLOW}Wait: the key is busy with an age unlock ({plain(first['busy'])}).{RESET}"]
    if len(records) > 1:
        out += ["", f"{BOLD}next in line{RESET}"]
        for record in records[1:]:
            out += ["    " + line for line in wrap(f"{record['agent']}: {record['command']}", width, 4)]
    return out


def footer(width, whole, status):
    """The keys and the last action's result, kept at the bottom of the floater."""
    out = ["", f"{DIM}{'-' * min(width, 60)}{RESET}",
            *keyed("touch key", "allow this request, and the sudo calls listed here for the rest of this Bash call, 10 min at most; any other sudo asks again", width),
            *keyed("N", "refuse, and stop this Bash call", width),
            *keyed("a / A", "put the selected / all listed commands in the allow list: any agent then runs them as root with no touch, until you take them out; y confirms", width),
            f"{BOLD}1-9{RESET} select  {BOLD}s{RESET} {'less' if whole else 'whole call and scripts'}  {BOLD}q{RESET} close"]
    if status:
        out += ["", status]
    return out


def refuse(record):
    """Stop the request: SIGKILL its whole Bash call when the gate recorded one whose
    shell still runs, else the sudo alone. SIGKILL, because sudo traps SIGTERM while it
    authenticates and tries again (28 Nov, 16:15: one SIGTERM, six more tries in 4 s)."""
    call = record.get("call") if isinstance(record.get("call"), dict) else None
    try:
        if call and type(call.get("pgid")) is int and call["pgid"] > 1:
            with open(os.path.join(proc_root, str(call["pgid"]), "stat"), encoding="utf-8") as handle:
                if handle.read().rsplit(")", 1)[1].split()[19] == call.get("start"):
                    os.killpg(call["pgid"], signal.SIGKILL)
                    return
        os.kill(record["sudo_pid"], signal.SIGKILL)
    except (OSError, IndexError):
        pass


def add_lines(lines):
    """Append each line to the allow list through the gate, as Piotr's own sudo."""
    test = os.environ.get("SUDO_GATE_TEST_MODE") == "1"
    manage = (os.environ.get("SUDO_GATE_MANAGE") if test else None) or "/usr/local/sbin/sudo-agent-gate"
    added, failed = [], []
    for line in lines:
        result = subprocess.run((["sudo", "-n"] if not test else []) + [manage, "allow-line", line],
                                capture_output=True, text=True, timeout=10)
        if result.returncode == 0:
            added.append(line)
        else:
            failed.append(result.stderr.strip() or line)
    out = [f"{GREEN}{BOLD}added to the allow list{RESET}{GREEN}, from the next sudo:{RESET}", *(f"    {plain(line)}" for line in added)] if added else []
    return "\n".join(out + [f"{RED}not added: {plain(why)}{RESET}" for why in failed])


def watch():
    """The floater loop: redraw each second, act on keys, close 3 s after the last request."""
    import select
    import termios
    import tty
    fd = os.open("/dev/tty", os.O_RDWR)
    old = termios.tcgetattr(fd)
    tty.setcbreak(fd)
    # Mouse reporting, so tmux hands the popup the wheel (Piotr, 28 Nov: "how can I see
    # all those commands?", "I cannot scoll").
    os.write(fd, b"\033[?1000h\033[?1006h")
    selected, whole, status, idle, shown, pending, top = set(), False, "", 0, None, [], 0
    try:
        while True:
            records = scan()[0]
            if records and records[0]["sudo_pid"] != shown:
                # What was added stays on screen (Piotr, 28 Nov: "so I have no confirmation
                # if it worked", "other than checking the file").
                if pending:
                    status = f"{YELLOW}the request changed, nothing was added{RESET}"
                selected, whole, shown, pending, top = set(), False, records[0]["sudo_pid"], [], 0
            idle = 0 if records else idle + 1
            if idle > 3:
                return
            size = os.get_terminal_size(fd)
            width = size.columns - 1
            main, keys = body(records, selected, width, whole), footer(width, whole, status) if records else []
            room = max(1, size.lines - len(keys))
            if len(main) > room:
                room = max(1, room - 1)
                top = max(0, min(top, len(main) - room))
                main = main[top:top + room] + [f"{DIM}lines {top + 1}-{top + room} of {len(main)}: wheel, j/k or arrows scroll, space and b page{RESET}"]
            else:
                top = 0
            screen = "\n".join(main + keys)
            os.write(fd, ("\033[H\033[2J" + screen.replace("\n", "\r\n")).encode())
            if not select.select([fd], [], [], 1)[0]:
                continue
            key = os.read(fd, 1024)
            wheel = re.findall(rb"\033\[<(\d+);\d+;\d+[Mm]", key)
            if wheel or key.startswith(b"\033[<"):
                # A click is no key: only the wheel scrolls, and a pending y/n stays pending.
                top += sum(3 if button == b"65" else -3 if button == b"64" else 0 for button in wheel)
                top = max(0, top)
                continue
            step = {b"j": 1, b"\033[B": 1, b"k": -1, b"\033[A": -1, b" ": room, b"\033[6~": room, b"b": -room, b"\033[5~": -room}.get(key)
            if step and not pending:
                top = max(0, top + step)
                continue
            rows = items_for(records[0]) if records else []
            if pending:
                status = add_lines(pending) if key in (b"y", b"Y") else f"{DIM}nothing was added{RESET}"
                pending, selected = [], set()
                continue
            if key in (b"q", b"\x1b"):
                return
            if key in (b"N", b"\x1bN") and records:
                refuse(records[0])
                status = f"{RED}refused: {plain(records[0]['agent'])}'s Bash call stopped{RESET}"
            elif key == b"s":
                whole = not whole
            elif key.isdigit() and 1 <= int(key) <= len(rows) and rows[int(key) - 1]["line"] not in allowed_lines() | {None}:
                selected ^= {int(key)}
            elif key in (b"a", b"A") and rows:
                # a and A write the allow list for every agent, forever, which is bigger than
                # a touch, so they ask first (side agent, 28 Nov: "It feels like an approval").
                have = allowed_lines()
                pending = [row["line"] for n, row in enumerate(rows, 1) if row["line"] and row["line"] not in have and (key == b"A" or n in selected)]
                width = os.get_terminal_size(fd).columns - 1
                status = "\n".join([YELLOW + line + RESET for line in wrap("Allow forever? Any agent then runs these as root with no touch, until you take them out of the allow list:", width, 0)]
                                   + [f"    {plain(line)}" for line in pending] + [f"{BOLD}y{RESET} adds them, any other key cancels"]) if pending else \
                    f"{YELLOW}nothing new to add: press 1-9 to select, or A for all{RESET}"
    finally:
        os.write(fd, b"\033[?1006l\033[?1000l")
        termios.tcsetattr(fd, termios.TCSADRAIN, old)
        os.close(fd)


if args:
    if args == ["--watch"]:
        watch()
        sys.exit(0)
    if args[:1] == ["--show"]:
        width = int(args[1]) if len(args) > 1 and args[1].isdigit() else 100
        print("\n".join(render(scan()[0], set(), width, len(args) > 2, "")))
        sys.exit(0)
    if args[:1] == ["--popup"] and len(args) == 2:
        # Alt+n: tmux centres the popup; size it to the content (Piotr, 28 Nov: "floater
        # should somehow start in the middle of the screen", "the window is too long for
        # the content"). The client is the one that pressed the key.
        tmux, client = tmux_path(), args[1]
        try:
            size = subprocess.run([tmux, "display-message", "-c", client, "-p", "#{client_width} #{client_height}"],
                                  capture_output=True, text=True, timeout=5).stdout.split()
            cols, lines = int(size[0]), int(size[1])
        except (OSError, ValueError, IndexError, subprocess.SubprocessError):
            cols, lines = 120, 40
        width = max(40, min(cols - 4, 104))
        height = max(14, min(lines - 2, len(render(scan()[0], set(), width - 3, False, "")) + 8))
        os.execv(tmux, [tmux, "display-popup", "-c", client, "-E", "-w", str(width), "-h", str(height),
                        "-T", " agent root request ", f"{shlex.quote(script)} --watch"])
    if args in (["--busy"], ["--state-present"]):
        records, unknown, present = scan()
        if args == ["--state-present"]:
            sys.exit(2 if unknown else 0 if present else 1)
        sys.exit(2 if unknown else 0 if records else 1)
    # Without a pid, --refuse and --goto act on the oldest waiting request: the tmux
    # bindings M-N and M-n (Piotr, 28 Nov: "I feel bindings are really needed here").
    # Exit 1 when there is no such request.
    def target(action):
        if args == [action]:
            records = scan()[0]
            return records[0] if records else None
        if len(args) == 2 and args[0] == action and args[1].isdigit():
            return live(os.path.join(pending, f"{args[1]}.json"))
        return None
    if args[0] == "--refuse":
        record = target("--refuse")
        if not record:
            sys.exit(1)
        refuse(record)
    # Piotr, 28 Nov: "take me to the agent session that requested it". The pane comes
    # from the gate's root-owned record; the client is the one he typed in last.
    if args[0] == "--goto":
        record = target("--goto")
        if not record:
            sys.exit(1)
        # A request with no known pane is not "no request" (28 Nov: Alt+n said so while
        # the bottom bar showed one).
        if not re.fullmatch(r"%[0-9]+", str(record.get("pane", ""))):
            sys.exit(2)
        # The cockpit's jump resolver: a live tagged pane, the client Piotr typed in last.
        jump = (os.environ.get("SUDO_GATE_JUMP") if os.environ.get("SUDO_GATE_TEST_MODE") == "1" else None) or \
            os.path.normpath(os.path.join(os.path.dirname(os.path.realpath(script)), "../../scripts/__tmux_jump.sh"))
        os.execv(jump, [jump, record["pane"]])
    sys.exit(0)

def tmux_cue(text):
    """Show that a request waits in tmux, beside the centred window tab, under the input box.

    Piotr, 28 Nov: "I look all the time in the middle of the screen (where you input
    box is)", and of the red pane tint tried next: "don't make my screen red but the
    botton part is good". .tmux.conf draws @sudo_gate as a red block. tmux runs only
    when the text changes; when it fails the state file is left as it was, so the next
    second tries again.
    """
    test = os.environ.get("SUDO_GATE_TEST_MODE") == "1"
    runtime = os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"
    path = (os.environ.get("SUDO_GATE_CUE_STATE") if test else None) or os.path.join(runtime, "sudo-gate-tmux-cue")
    tmux = tmux_path()
    try:
        with open(path, encoding="utf-8") as handle:
            if handle.read() == text:
                return
    except (OSError, UnicodeError):
        pass
    try:
        subprocess.run([tmux, "set", "-g", "@sudo_gate", text], timeout=2, capture_output=True, check=True)
        clients = subprocess.run([tmux, "list-clients", "-F", "#{client_name}"], timeout=2, capture_output=True, text=True).stdout.split()
        for client in clients:
            subprocess.run([tmux, "refresh-client", "-S", "-t", client], timeout=2, capture_output=True)
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(text)
    except (OSError, subprocess.SubprocessError):
        pass


records, unknown, _ = scan()
size = os.environ.get("SUDO_GATE_PANEL_SIZE", "12")
size = size if size.replace(".", "", 1).isdigit() else "12"
if unknown:
    print(f"<tt><span color='#ff4444'>🔑 ROOT state unavailable</span></tt> | font='monospace' size={size}")
elif records:
    first = records[0]
    label = f"ROOT {first['agent']}: {first['command']}"
    if len(label) > 40:
        label = label[:39] + "…"
    # Same shape as SU:0, C:OK and R:30: a plain prefix, then the coloured part. A label
    # coloured from its first character rendered white on the panel (screenshot, 28 Nov
    # 15:08 and 15:10: #F2F2F2). The tmux bottom bar is the alert; this stays steady
    # (Piotr, 28 Nov: "this doens't need to blink").
    print(f"<tt><b>SU:</b></tt><tt><span color='#ff4444'>{safe(label)}</span></tt> | font='monospace' size={size}")
else:
    # Idle reads like the other labels (C:OK, K:3) at their size: the old small grey
    # key was there but too faint to find (Piotr, 28 Nov: "I still don't see argos").
    print(f"<tt><b>SU:</b></tt><tt><span color='#888888'>0</span></tt> | font='monospace' size={size}")
sys.stdout.flush()
if unknown:
    tmux_cue("ROOT request state unavailable: do not touch the YubiKey")
elif records:
    # Any agent can rewrite a tmux option, so the cue names only who asks (Piotr, 28 Nov:
    # "it shoul say which agent"); the command to judge is in the SU menu, read from the
    # gate's root-owned records, and Alt+n goes to the pane in that record.
    queued = f" (+{len(records) - 1} queued)" if len(records) > 1 else ""
    tmux_cue(f"ROOT REQUEST from {records[0]['agent']}{queued}: Alt+n shows its sudo calls")
else:
    tmux_cue("")
print("---")
if unknown:
    print("<b>Root request state unavailable</b> | color=#ff4444")
    print("Do not touch the YubiKey.")
# Three rows decide a request: who wants what, how to allow, how to refuse. The rest sits
# under Details (Piotr, 28 Nov: "it has no ryhme or structure", "I don't understand what
# I'm looiking for", "I don't need 80% of things there").
# Nothing here may change while a request waits: argos rebuilds an open menu whenever
# its text changes, so a ticking Age row reset his hover each second (Piotr, 28 Nov:
# "when I hover over it it keeps blinking").
for index, record in enumerate(records):
    if index:
        print("---")
    print(f"<b>{safe(record['agent'])} wants root:</b> {safe(record['command'])} | font=monospace")
    if index:
        print("Queued: waits for the request above")
    elif not unknown:
        print("Touch the YubiKey to allow it")
    command = shlex.quote(os.path.abspath(script)) + " --refuse " + str(record["sudo_pid"])
    print(f"<b>✕ Refuse</b> | bash='{command}' terminal=false refresh=true color=#ff4444")
    if re.fullmatch(r"%[0-9]+", str(record["pane"])):
        goto = shlex.quote(os.path.abspath(script)) + " --goto " + str(record["sudo_pid"])
        print(f"Go to {safe(record['agent'])}'s pane | bash='{goto}' terminal=false")
    print("Details")
    for title, value in (("Command", record["command"]), ("Agent", record["agent"]),
                         ("Session / pane", f"{record['session']} / {record['pane']}"),
                         ("Cwd", record["cwd"]), ("Detection", record["detection"])):
        print(f"--{title}: {safe(value)} | font=monospace")
    program = record.get("program")
    if isinstance(program, str) and program:
        pid = record["sudo_pid"]
        gate = "sudo -n /usr/local/sbin/sudo-agent-gate"
        print(f"--Always allow {safe(os.path.basename(program))} for agents, from the next call | bash='{gate} allow-program-from {pid}' terminal=false refresh=true")
        print(f"--Always allow exactly this command, from the next call | bash='{gate} allow-exact-from {pid}' terminal=false refresh=true")

def jsonlines(path):
    try:
        with open(path, encoding="utf-8") as source:
            for line in source:
                try:
                    value = json.loads(line)
                    if isinstance(value, dict):
                        yield value
                except ValueError:
                    continue
    except OSError:
        pass

if records or unknown:
    print("---")
# The list itself lives in a root-owned file Piotr edits, not in this menu
# (Piotr, 28 Nov: "I need file that I can edit that contains this list").
edit = os.path.normpath(os.path.join(os.path.dirname(os.path.realpath(script)), "../../scripts/__sudo_gate_allow_edit.sh"))
print(f"Edit allowed commands | bash='/usr/local/bin/tmux new-window -n sudo-allow {edit}' terminal=false")
recent = os.environ.get("SUDO_GATE_RECENT_FILE", "/run/sudo-agent-gate/recent.jsonl")
recent_items = list(jsonlines(recent))[-5:]
if recent_items:
    print("Recently auto-allowed")
for item in recent_items:
    print(f"--{safe(item.get('agent', 'unknown'))}: {safe(item.get('command', ''))} | font=monospace")
PY
