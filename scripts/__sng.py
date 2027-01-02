#!/usr/bin/python3
"""Facts and actions behind sng (__sng.sh), the picker of live agents.

A session that never joined the agents bus is listed too, after the agents and under the name of its
tmux session, so that it can be asked to join. One started by hand has no agent's tag on its pane even
after it joins: the mark its register call leaves there (__lib_bus_join.sh) gives its name.

  rows             pane id, name, the shown row and a ! when it needs Piotr or has news, per agent, by name;
                   rows WIDTH FILE puts the agents under a line for each bus group, adds the group and "mute"
                   for one the bus does not hear to each row, and writes the summary to FILE, from the
                   same look at the agents
  summary          how many agents need Piotr or work, and who holds the graphics card
  screen PANE      the pane's screen, redrawn as it changes, without its empty prompt
  card PANE        that agent in the style of the Alt+M panel: its state, Piotr's last words to it, its last to him
  say PANE TEXT    type TEXT into the agent's prompt and send it
  join PANE...     type the request to join the bus into those of the panes whose session is not on it
"""
import functools
import glob
import json
import math
import mmap
import os
import re
import subprocess
import sys
import textwrap
import time
from datetime import datetime

HOME = os.path.expanduser('~')
SETTLED = os.environ.get('SNG_SETTLED', f'{HOME}/.local/state/session-settle/events.jsonl')
WATCHER = os.environ.get('SNG_WATCHER', f'{HOME}/.local/state/resource-watcher/current.json')
NOTES = os.environ.get('SNG_NOTES', f'{HOME}/.claude/tmp/cockpit-updates')
SESSIONS = os.environ.get('SNG_SESSIONS', f'{HOME}/.claude*/sessions')
PROJECTS = os.environ.get('SNG_PROJECTS', f'{HOME}/.claude*/projects')
IN_FRONT = '&&:#{pane_active},#{&&:#{window_active},#{session_attached}}'   # tmux: is it on his screen
FIELDS = ('pane_id', '@agent_name', 'session_name', 'pane_pid', '@claude_state', '@claude_state_since', '@agent_wait',
          '@session_waits', '@agent_human_input', '@agent_resumed', '@claude_goal', '@claude_goal_full', '@claude_label', '@agent_model', '@agent_resume_handle', '@agent_seen', '@agent_prs', 'pane_current_path', 'pane_tty', '@agent_bus', '@agent_bus_name', '@agent_group', IN_FRONT)
ANSI = re.compile(r'\x1b\[[0-9;:]*m|\x1b\]8;[^\x1b]*\x1b\\')
RULE = re.compile(r'^─{10,}')
JOB = re.compile(r'/tasks/([^/]+)\.output$')   # what an agent leaves running writes here
PICTURE = r'/\S+/sng-pictures/\d+\.png'   # where C-v in the list puts one
OLLAMA_SEEN = os.environ.get('SNG_OLLAMA_SEEN', f"{os.environ.get('XDG_RUNTIME_DIR', '/tmp')}/sng-ollama")
OLLAMA = ':11434'   # agents use the graphics card through it, so its clients are the real users
# What costs more to make again than to keep, and is checked before it is used: answers as drawn (one file
# per pane, loading the library that draws them costs more than the rest of a card) and where session files are.
KEPT = os.environ.get('SNG_KEPT', f"{os.environ.get('XDG_RUNTIME_DIR', '/tmp')}/sng-kept")
TICKS = os.sysconf('SC_CLK_TCK')
# Who stays off the bus and what asks a session to join are the auto-join's own, so both come from its file.
JOIN_LIB = os.environ.get('SNG_JOIN_LIB', f'{HOME}/.claude/scripts/__lib_bus_join.sh')
JOIN_KEY = 'C-x'
# Who is in which group: what the bus hears now, which is also how it delivers, and what register calls wrote down.
PRESENCE = os.environ.get('AGENTS_PRESENCE_HELPER', f'{os.path.dirname(os.path.realpath(__file__))}/__agents_presence.sh')
LEDGER = os.environ.get('AGENTS_SESSION_LEDGER', f'{HOME}/.claude/data/agent-sessions.tsv')
# Arguments that make a program answer one prompt and end, and those that make it a server.
ONE_SHOT = {'claude': {'-p', '--print', '--input-format'}, 'codex': {'exec', 'e', 'review'},
            'agy': {'-p', '--print', '--prompt', '--input-format'}}
SERVERS = {'app-server', 'mcp-server', 'exec-server', 'mcp'}
TEAMS = os.environ.get('MS_TEAM_STATE') or f'{HOME}/.local/state/ms-team'   # a folder per team that ms team started
LINE = 'line'   # begins what a line in the list has in place of a pane id; the group it stands above follows
NOT_TYPED = re.compile(r'<(dm|bcast|channel|environment_context|skill|hook_prompt)\b|# AGENTS\.md')   # in Codex these come in as his messages
# His message over the bus, as Claude Code records it and as Codex does.
HUMAN = re.compile(r'(?:\A<channel [^>]*from_agent="human[^>]*>\s*<(?:bcast|dm)[^>]*> [\d:]+ \[[^]]*\]'
                   r'|\A<(?:bcast|dm)[^>]*> \[[^]]*\] \[HUMAN[^]]*\]) ?(.*?)\s*(?:</channel>|\Z)', re.DOTALL)
ISSUE = re.compile(r'\b(?:DEVOPS|DOC|ENGAI|ENGPLAT|IT)-\d+\b')
CAPTAIN = '\x1b[1;38;5;16;48;5;220mCAPTAIN\x1b[0m'   # a colour that nothing else in the list has
COLOUR = {'needs you': '1;38;5;215', 'working': '32', 'job runs': '32', 'waits': '36', 'done': '2', 'idle': '2'}
SLEEPERS, SHELLS = {'sleep', 'tail', 'inotifywait'}, {'bash', 'zsh', 'sh', 'timeout'}
HEADER = 21   # rows of a card above the answer; __sng.sh keeps them in place while it scrolls
SIDE = 11   # the card's column of labels
CARD_MIB = 300   # below this a process only draws a window


def tmux(*args):
    return subprocess.run(['tmux', *args], capture_output=True, text=True, check=False).stdout


def number(text):
    return int(text) if text.isdigit() else 0


def command_line(pid):
    try:
        with open(f'/proc/{pid}/cmdline') as f:
            return f.read().split('\0')
    except OSError:
        return ['']


def job_of(pid, codex):
    """What names the command a process belongs to: Claude Code's task id, or the command as Codex started it."""
    try:
        if task := JOB.search(os.readlink(f'/proc/{pid}/fd/1')):
            return task[1]
    except OSError:
        return None
    # Codex calls the shell by its path; the "sh -c" of its tool servers has none.
    if codex and re.fullmatch(r'/\S*/(zsh|bash)', (args := command_line(pid))[0]) and args[1] in ('-c', '-lc'):
        return ' '.join(args[2].split())
    return None


def started(pid):
    """What the pane's process started, oldest pid first; the kernel lists it under the thread that did."""
    found = []
    try:
        for thread in os.listdir(f'/proc/{pid}/task'):
            with open(f'/proc/{pid}/task/{thread}/children') as f:
                found += f.read().split()
    except OSError:
        pass
    return sorted(found, key=int)


def running(pid, uptime):
    """(program, seconds it has run), or None when it is gone."""
    try:
        with open(f'/proc/{pid}/stat') as f:
            head, _, rest = f.read().rpartition(')')
    except OSError:
        return None
    return head.partition('(')[2], max(0, int(uptime - int(rest.split()[19]) / TICKS))


def join_lib(script, pid=None, *args):
    """What SCRIPT prints with the auto-join's file read, its ARGS from $2 on, in the environment of
    process PID when one is given, or None when it fails."""
    env = None
    if pid:
        try:
            with open(f'/proc/{pid}/environ', 'rb') as f:
                env = dict(x.split(b'=', 1) for x in f.read().split(b'\0') if b'=' in x)
        except OSError:
            return None
    done = subprocess.run(['/bin/bash', '-p', '-c', f'source "$1" && {script}', '_', JOIN_LIB, *args],
                          env=env, capture_output=True, text=True, check=False)
    return done.stdout if done.returncode == 0 else None


def session_of(pane):
    """The process of a session somebody can talk to in this pane, or None: a program that answers one
    prompt and ends (claude -p, codex exec) is none, nor is one the auto-join leaves off the bus."""
    for pid in pane['family']:
        args = command_line(pid)
        program = os.path.basename(args[0])
        if program not in ONE_SHOT or SERVERS & set(args[1:]):
            continue
        if ONE_SHOT[program] & set(args[1:]) or join_lib('! bus_join_exempt', pid) is None:
            return None
        return pid
    return None


def in_front(pane, pid):
    """True when what is typed into the pane goes to this process: not when it is stopped, in the
    background, or in a terminal of its own inside an editor."""
    try:
        with open(f'/proc/{pid}/stat') as f:
            field = f.read().rpartition(')')[2].split()
        return field[2] == field[5] and int(field[4]) == os.stat(pane['pane_tty']).st_rdev
    except (OSError, KeyError, IndexError):
        return False


def alive(mark):
    """True while the process that a pid:starttime mark names still runs."""
    pid, _, start = mark.partition(':')
    try:
        with open(f'/proc/{pid}/stat') as f:
            return bool(start) and f.read().rpartition(')')[2].split()[19] == start
    except (OSError, IndexError):
        return False


def agents(only=None, off=True):
    """The panes that hold an agent, or just pane ONLY, each with the processes under it: those a
    launcher named, those that joined the bus on their own and, with OFF, those not on the bus."""
    found = []
    for line in tmux('list-panes', '-a', '-F', '\x1f'.join('#{' + f + '}' for f in FIELDS)).splitlines():
        pane = dict(zip(FIELDS, line.split('\x1f')))
        if only not in (None, pane.get('pane_id')):
            continue
        pane['tagged'] = bool(pane.get('@agent_name'))
        joined = not pane['tagged'] and alive(pane.get('@agent_bus', ''))
        pane['off_bus'] = not pane['tagged'] and not joined
        if pane['off_bus'] and not off:
            continue
        # The names __tmux_jump.sh answers to.
        pane['name'] = pane.get('@agent_name') or (joined and pane.get('@agent_bus_name')) or pane.get('session_name', '')
        if pane['tagged'] and pane['name'] == 'triage':
            pane['name'] = 'gordon' if pane['session_name'] == 'task' else pane['session_name']
        elif pane['tagged'] and pane['name'] == 'intake':
            pane['name'] = 'kendra'
        found.append(pane)
    # What each pane started, and the commands an agent left running after it stopped talking.
    # Only those processes are read: listing the whole machine took longer than all the rest.
    now = int(time.time())
    with open('/proc/uptime') as f:
        uptime = float(f.read().split()[0])
    for pane in found:
        pane['family'], pane['job'], pane['jobs'], codex, at_work = [pane['pane_pid']], 0, {}, set(), []
        for parent in pane['family']:
            if parent in codex or os.path.basename(command_line(parent)[0]) == 'codex':
                codex.add(parent)
            for pid in started(parent):
                if not (program := running(pid, uptime)):
                    continue
                seconds = program[1]
                pane['family'].append(pid)
                if name := job_of(pid, parent in codex):
                    pane['jobs'].setdefault(name, now - seconds)
                    pane['job'] = min(pane['job'] or now, now - seconds)
                    at_work.append(program)
                elif parent in codex:
                    codex.add(pid)   # its sandbox stands between it and the command
        # A loop that sleeps and looks again does no work: the agent waits. What such a loop looks with is gone at once.
        pane['watches'] = any(name in SLEEPERS for name, _ in at_work) and all(
            name in SLEEPERS or name in SHELLS or seconds < 3 for name, seconds in at_work)
        pane['session'] = None if pane['tagged'] else session_of(pane)
    return [p for p in found if not p['off_bus'] or p['session']]


def team(group):
    """The members in the plan that ms team wrote for a group, the captain first, or none."""
    try:
        with open(f'{TEAMS}/{os.path.basename(group)}/plan.json') as f:
            plan = json.load(f)
        return plan['members'] if plan['team'] == group else []
    except (OSError, ValueError, LookupError, TypeError):
        return []


def find_groups(panes):
    """Gives each of PANES its bus group, "" when nobody knows it, whether the bus hears it now, and its
    part in the team that group is."""
    beats = subprocess.run([PRESENCE, '--rows'], capture_output=True, text=True, check=False).stdout.splitlines()
    beats = sorted((x for x in (line.split('\t') for line in beats) if len(x) == 5), key=lambda x: number(x[4]))
    now = {name: group for _, name, group, _, _ in beats}
    try:
        with open(LEDGER) as f:
            ledger = [x for x in (line.rstrip('\n').split('\t') for line in f) if len(x) == 4]
    except OSError:
        ledger = []
    for pane in panes:
        names = [] if pane['off_bus'] else [x for x in (pane.get('@agent_name'), pane.get('@agent_bus_name')) if x]
        pane['heard'] = any(name in now for name in names)
        if pane['heard']:
            pane['group'] = next(now[name] for name in names if name in now)
        else:
            # One that is mute for a moment keeps its place. Codex adds a row at each register call, so its last
            # one counts. Claude Code adds none that is there already, so one that went back to an earlier group
            # has another group last; its register call also sets the pane's tag, which Codex removes.
            wrote = [group for session, name, group, _ in ledger if session == pane['session_name'] and name in names]
            tag = pane.get('@agent_group', '')
            pane['group'] = tag if tag in wrote else wrote[-1] if wrote else ''
        # A finished team leaves its plan behind, so the name has to be in it as well.
        part = next(((n, x) for n, x in enumerate(team(pane['group'])) if x.get('name') in names), (None, {}))
        pane['captain'], role = part[0] == 0, part[1].get('role') or ''
        pane['role'] = '' if pane['captain'] and role == 'captain' else role


def leaders():
    """Each team at work: its captain's bus name, its group, whether the bus hears the captain now, and its panes."""
    panes = agents(off=False)
    find_groups(panes)
    led = {p['group']: p for p in panes if p['captain']}
    return [(team(group)[0]['name'], group, led[group]['heard'], [p for p in panes if p['group'] == group]) for group in sorted(led)]


def captains():
    for name, group, heard, _ in leaders():
        print(name, group, '' if heard else 'mute', sep='\t')


def cpu_seconds(agent):
    """Processor time of an agent and all it started, ended commands included."""
    ticks = 0
    for pid in agent['family']:
        try:
            with open(f'/proc/{pid}/stat') as f:
                ticks += sum(map(int, f.read().rpartition(')')[2].split()[11:15]))
        except (OSError, ValueError):
            continue
    return ticks / os.sysconf('SC_CLK_TCK')


def remember_cpu(panes):
    """Keep the last two readings, so a card can say what an agent used between them and now."""
    if path := os.environ.get('SNG_ROWS'):
        try:
            with open(path + '.cpu') as f:
                before = json.load(f)[-1:]
        except (OSError, ValueError):
            before = []
        with open(path + '.cpu.new', 'w') as f:   # read by the next card
            json.dump([*before, [time.time(), {p['pane_id']: cpu_seconds(p) for p in panes}]], f)
        os.replace(path + '.cpu.new', path + '.cpu')


def resources(agent, vram):
    """The agent's share of the machine, in the words of the tmux status bar."""
    try:
        with open(os.environ['SNG_ROWS'] + '.cpu') as f:
            when, used = json.load(f)[0]
        start = used[agent['pane_id']]
    except (OSError, ValueError, KeyError):
        when, start = time.time(), cpu_seconds(agent)
    time.sleep(max(0, 0.1 - (time.time() - when)))   # a share needs a stretch of time to be one
    cpu = max(0, 100 * (cpu_seconds(agent) - start) / (time.time() - when) / os.cpu_count())
    ram = 0
    for pid in agent['family']:
        try:
            with open(f'/proc/{pid}/status') as f:
                ram += sum(int(x.split()[1]) for x in f if x.startswith('RssAnon'))
        except (OSError, ValueError):
            continue
    shown = [('CPU', f'{cpu:.0f}%', cpu > 25), ('VRAM', f'{vram / 1024:.1f}G' if vram else 'N/A', vram > 6144), ('RAM', f'{ram / 1048576:.1f}G', ram > 8 * 1048576)]
    return '  '.join(f"\x1b[0;1m{name}:\x1b[0m \x1b[{'38;5;215' if high else '32'}m{value:<6}\x1b[0m" for name, value, high in shown)


def tail(path, size, wanted=None, holding=b''):
    """The entries in the last SIZE bytes of a file of JSON lines, newest first. It reads only as
    far back as the caller goes, and parses only the lines that hold HOLDING and that WANTED
    says may matter."""
    try:
        with open(path, 'rb') as f:
            end = f.seek(0, 2)
            first, rest = max(0, end - size), b''
            while end > first:
                step = min(1 << 18, end - first)
                end -= step
                f.seek(end)
                block = f.read(step) + rest
                if holding not in block:   # nothing here to take apart
                    rest = block.partition(b'\n')[0] if end > first else b''
                    continue
                lines = block.split(b'\n')
                rest = lines.pop(0) if end > first else b''   # it may begin in the block before
                for line in reversed(lines):
                    if holding not in line or wanted and not wanted(line):
                        continue
                    try:
                        yield json.loads(line.decode(errors='replace'))
                    except ValueError:
                        continue
    except OSError:
        return


def may_be_words(line):
    """False for a line that holds only what a tool returned: often megabytes, and nobody's words."""
    return b'"type":"tool_result"' not in line or b'"type":"text"' in line or b'"origin"' in line


def settled():
    """What each agent last recorded as its session's end or its open question."""
    last = {}
    for event in tail(SETTLED, 400_000):
        last.setdefault(event.get('name'), event)
    return last


def filed(events, pane):
    """What the agent last recorded, filed under its bus name: a session off the bus has nothing there."""
    return {} if pane['off_bus'] else events.get(pane['name'], {})


def note(name, spoke):
    """The agent's own latest line on the Alt+M board, unless Piotr has spoken to it since."""
    try:
        if os.path.getmtime(f'{NOTES}/{name}.txt') < spoke:
            return ''
        with open(f'{NOTES}/{name}.txt') as f:
            text = f.readline().partition(' | ')[2].partition(' | pr=')[0].strip()
    except OSError:
        return ''
    return '' if text.startswith('spawned ') else text


def ancestors(pid):
    while pid not in ('', '0', '1'):
        try:
            with open(f'/proc/{pid}/stat') as f:
                pid = f.read().rpartition(')')[2].split()[1]
        except OSError:
            return
        yield pid


def ollama_clients():
    """Pids that talk to Ollama, or did within two minutes: a job has gaps between its questions."""
    table = subprocess.run(['ss', '-Htnp', f'dport = {OLLAMA}'], capture_output=True, text=True, check=False).stdout
    if pids := set(re.findall(r'pid=(\d+)', table)):
        with open(OLLAMA_SEEN, 'w') as f:
            # A question can come from a short-lived command; what started it is there longer.
            f.write(' '.join(pids | {p for pid in pids for p in ancestors(pid)}))
        return pids
    try:
        with open(OLLAMA_SEEN) as f:
            return set(f.read().split()) if time.time() - os.path.getmtime(OLLAMA_SEEN) < 120 else set()
    except OSError:
        return set()


def card_holders(panes):
    """MiB of graphics memory per agent pane or service: a process belongs to the pane it descends from."""
    try:
        with open(WATCHER) as f:
            gpu = json.load(f)['gpu']
    except (OSError, ValueError, KeyError):
        return {}, None
    owner = {pid: p['pane_id'] for p in panes for pid in p['family']}
    held = {}
    for process in gpu.get('processes') or []:
        if process.get('vram_mib', 0) < CARD_MIB:
            continue
        # A shared program such as Ollama belongs to no pane, so its own name is shown.
        if (group := process.get('group', '')).startswith('service:') and 'gnome' not in group:
            unit = group.removeprefix('service:').removesuffix('.service')
            users = {owner[p] for p in ollama_clients() if p in owner} if unit == 'ollama' else ()
            for user in users or (unit,):
                held[user] = held.get(user, 0) + process['vram_mib']
            continue
        if pane := owner.get(str(process['pid'])):
            held[pane] = held.get(pane, 0) + process['vram_mib']
    return held, gpu


def age(since, now):
    if not since:
        return ''
    minutes = max(0, int(now - since)) // 60
    return f'{minutes}m' if minutes < 60 else f'{minutes // 60}h{minutes % 60:02d}'


def task_of(pane):
    """What the agent works on, in its own latest note or else as its goal says it."""
    # A note about a job that still runs stays true after Piotr spoke; it often says when the job ends.
    spoke = number(pane['@agent_human_input'])
    # The goal is cut for the status bar. A program that sets a new one may leave the old whole one behind.
    goal, whole = pane['@claude_goal'].strip('" '), pane['@claude_goal_full'].strip('" ')
    goal = whole if goal.endswith('...') and whole.startswith(goal[:-3]) else goal
    own = '' if pane['off_bus'] else note(pane['name'], min(spoke, pane['job'] or spoke))
    return own or goal.replace('##', '#')


def describe(pane, event):
    """(state, since, what it says) for one agent."""
    state, resumed = pane['@claude_state'], number(pane['@agent_resumed'])
    waits, spoke = number(pane['@session_waits']), number(pane['@agent_human_input'])
    goal = task_of(pane)
    if pane['@agent_wait']:
        return 'needs you', number(pane['@agent_wait'].split()[-1]), 'a permission question on its screen'
    if waits > spoke:
        return 'needs you', waits, event.get('why') if event.get('piotr') else goal
    since = number(pane['@claude_state_since'])
    if state == 'idle' and pane['job'] and not pane['watches']:
        return 'job runs', pane['job'], goal
    if state == 'idle':
        try:
            fresh = datetime.fromisoformat(event['at']).timestamp() >= resumed
        except (KeyError, ValueError):
            fresh = False
        if fresh and event.get('kind') == 'done':
            return 'done', since, event.get('outcome') or goal
        if fresh and event.get('kind') == 'open':
            return 'waits', since, event.get('why') or goal
        if pane['watches']:
            return 'waits', since, jobs(pane, transcript(pane))[0].partition(' · ')[2]
        return 'idle', since, goal
    return state or '?', since, goal


def unread(pane, state, since):
    """An answer Piotr has not seen: neither its pane nor its card was in front of him since.
    An agent that only answered another agent has no news for him."""
    if pane['off_bus'] or state in ('working', 'needs you') or since <= number(pane['@agent_seen']):
        return False
    return pane.get(IN_FRONT) != '1' and last_words(pane).get('asked by') == 'piotr'


def places_before():
    """Where each row and each group stood in the list that is open, so that none jumps while he looks: one
    that just joined a group goes to its end, a new group after the others, and by name only when the list
    is opened again."""
    try:
        with open(os.environ['SNG_ROWS']) as f:
            items = f.read().split('\0')
    except (KeyError, OSError):
        return {}
    places = {}
    for n, item in enumerate(filter(None, items)):
        pane, _, _, flag, group = [*item.split('\t'), ''][:5]
        for key in ((pane, flag == 'off', group), group):
            places.setdefault(key, n)
    return places


def divider(label, count, wide, words=()):
    """A line of the list that is no agent: LABEL, and COUNT when there is one, across the WIDE columns."""
    after = f' · {count}' if count else ''
    most = wide - len(after) - 5   # the number stays in sight, however long the name
    line = f"── {label if len(label) <= most else label[:most - 1] + '…'}{after} "
    # fzf has no row that a query leaves alone. This one holds the text of the rows it is for, past its
    # right edge, so it stays as long as a query finds any of them.
    return f"\x1b[38;5;244m{line:─<{max(wide, 50)}}\x1b[0m{hidden(' '.join(words), wide)}"


def hidden(text, wide):
    """TEXT that a query finds and nobody sees: past the right edge of a list of WIDE columns."""
    return f"{' ' * max(wide, 50)}\x1b[8m{text}\x1b[0m"


def rows(wide=None, facts=None):
    """One line per agent, or with WIDE a small card of that width each, ended by a NUL for fzf."""
    # --list and completion give names to go to, and a session off the bus has none.
    panes, events, now = agents(off=bool(wide)), settled(), time.time()
    held, _ = card_holders(panes)
    width = max((len(p['name']) for p in panes), default=0)
    out, states, words, before = [], [], {}, places_before() if wide else {}
    if wide:
        find_groups(panes)
        led = {p['group'] for p in panes if p['captain']}
    for pane in panes:
        state, since, text = describe(pane, filed(events, pane))
        states.append(state)
        name, hue, old = pane['name'], COLOUR.get(state, '0'), age(since, now)
        new = unread(pane, state, number(pane['@claude_state_since']))
        off = pane['off_bus']
        dot = '\x1b[38;5;248m○\x1b[0m' if off else '\x1b[1;38;5;215m●\x1b[0m' if new else ' '
        text = ' '.join((text or re.sub(r'[#*`|]|\|?-{3,}', '', last_words(pane).get('said', ''))).split())
        if pane['pane_id'] in held:
            text = f"VRAM {held[pane['pane_id']] / 1024:.1f}G  {text}"
        if off:
            text = f'not on the bus · {text}' if text else 'not on the bus'
        if wide:
            most = max(int(wide), 50)
            text = ' · '.join(x for x in (pane['role'], text) if x)
            # Before the name, where it is in sight in a narrow list too: he opens the list to find the captains.
            rank = f'{CAPTAIN} ' if pane['captain'] else ''
            room = most - 18 - len(ANSI.sub('', rank))
            # Fixed columns: the eye runs down the names on the left and the states on the right.
            shown = f"{dot} {rank}\x1b[1m{name:<{room}}\x1b[0m \x1b[{hue}m{state:<9}\x1b[0m\x1b[38;5;248m{old:>6}\x1b[0m"
            # Two lines always, or a longer note would push the rows below it down.
            # fzf cuts blanks at the end of a row, so an empty line holds a blank it takes for a letter.
            says = [*textwrap.wrap(text, most - 2, max_lines=2, placeholder=' …'), '\u2800', '\u2800'][:2]
            group = pane['group']
            shown += hidden(group, int(wide)) + ''.join(f'\n  \x1b[38;5;248m{x}\x1b[0m' for x in says)
        else:
            shown = f"{name:<{width}}{dot}\x1b[{hue}m{state:<9}\x1b[0m {old:>5}  {text}"
        flag = 'off' if off else '!' if new or state == 'needs you' else ''   # C-g stops at a !
        row = f"{pane['pane_id']}\t{name}\t{shown}\t{flag}"
        if not wide:
            out.append((name, row))
            continue
        # The groups, those with a captain first, then the agents whose group nobody knows, then the sessions off the bus.
        part = (off, not group, before.get(group, math.inf), group not in led, group)
        out.append(((*part, not pane['captain'], before.get((pane['pane_id'], off, group), math.inf), name), f"{row}\t{group}\t{'' if off or pane['heard'] else 'mute'}"))
        words.setdefault(part, []).append(' '.join(ANSI.sub('', shown).split()))
    remember_cpu(panes)
    if facts:
        with open(facts, 'w') as f:
            print(totals(panes, states, *card_holders(panes)), file=f)
    if wide:
        for part, texts in words.items():
            if not part[0]:
                label = divider(part[-1] or 'group not known', len(texts), int(wide), texts)
                out.append(((*part, False, -1, ''), f"{LINE} {part[-1]}\t\t{label}\t\t{part[-1]}\t"))
        # There with none below it too: a line that is missing reads as a line that is broken.
        label = 'not on the bus' if any(p['off_bus'] for p in panes) else 'not on the bus: none'
        label = divider(label, 0, int(wide), [x for texts in words.values() for x in texts])
        out.append(((True, True, -1), f"{LINE}\t\t{label}\t\t\t"))
    # By name, never by state: a row that moves on its own is lost to the eye. Sessions off the bus come
    # after all agents, so one that starts or ends moves no agent. A captain is the first of its group.
    for _, line in sorted(out):
        print(line, end='\0' if wide else '\n')


def totals(panes, states, held, gpu):
    """The two lines of the summary."""
    on = [state for pane, state in zip(panes, states) if not pane['off_bus']]
    line = f"{len(on)} live, {on.count('needs you')} need you, {on.count('working')} working"
    if off := len(panes) - len(on):
        line += f', {off} not on the bus'
    names = {p['pane_id']: p['name'] for p in panes}
    owners = ', '.join(names.get(p, p) for p in sorted(held, key=held.get, reverse=True)) or 'no agent'
    line += (f"\ngraphics card {gpu.get('utilization_percent') or 0:.0f}%, {gpu.get('vram_used_mib', 0) / 1024:.1f} of "
             f"{gpu.get('vram_total_mib', 0) / 1024:.0f} GB: {owners}") if gpu else '\ngraphics card N/A'
    return line


def summary():
    panes, events = agents(), settled()
    states = [describe(p, filed(events, p))[0] for p in panes]
    print(totals(panes, states, *card_holders(panes)))


def without_prompt(lines):
    """Drop Claude Code's empty prompt box and status bar; keep a prompt that holds a draft."""
    plain = [ANSI.sub('', line).rstrip() for line in lines]
    rules = [i for i, line in enumerate(plain) if RULE.match(line)]
    if len(rules) > 1 and len(plain) - rules[-2] < 14 and [x.strip() for x in plain[rules[-2] + 1:rules[-1]]] == ['❯']:
        return lines[:rules[-2]]
    return lines


def screen(pane):
    before = None
    while True:
        lines = [x for x in tmux('capture-pane', '-ep', '-S', '-60', '-t', pane).splitlines() if ANSI.sub('', x).strip()]
        shown = [re.sub('─{60,}', '─' * 60, x) for x in without_prompt(lines)][-int(os.environ.get('FZF_PREVIEW_LINES', '40')):]
        if shown != before:
            sys.stdout.write(('' if before is None else '\x1b[2J') + '\n'.join(shown) + '\x1b[0m\n')
            sys.stdout.flush()
            before = shown
        if os.environ.get('SNG_ONCE'):
            return
        time.sleep(1)


@functools.cache
def session_dirs():
    return glob.glob(SESSIONS)


@functools.cache
def project_dirs():
    """Thousands of them, so they are listed once; a pattern search for each session took longer."""
    found = []
    for root in glob.glob(PROJECTS):
        with os.scandir(root) as entries:
            found += [x.path for x in entries if not x.name.startswith('.') and x.is_dir()]
    return found


def session_files(session):
    """The files of a session in all project folders. There are thousands of folders and a session's
    file does not move, so where it was found is kept, for as long as it is still there."""
    note = f'{KEPT}/session-{os.path.basename(session)}'
    try:
        with open(note) as f:
            pattern, *kept = f.read().split('\n')
        if pattern == PROJECTS and kept and all(map(os.path.isfile, kept)):
            return kept
    except (OSError, ValueError):
        pass
    found = [os.path.realpath(p) for d in project_dirs() if os.path.exists(p := f'{d}/{session}.jsonl')]
    if found:
        keep(note, '\n'.join([PROJECTS, *found]))
    return found


def keep(path, text):
    """Written whole or not at all, since the list and a card may write at once."""
    os.makedirs(KEPT, mode=0o700, exist_ok=True)
    with open(f'{path}.{os.getpid()}', 'w') as f:
        f.write(text)
    os.replace(f'{path}.{os.getpid()}', path)


def transcript(agent):
    """The agent's own session file. Its process names the session, or as Codex does holds the
    file open; the pane's handle can name an earlier one."""
    if 'transcript' in agent:   # a card asks three times
        return agent['transcript']
    sessions = {agent['@agent_resume_handle'], filed(settled(), agent).get('session')} - {'', None}
    for pid in agent['family']:
        for folder in session_dirs():
            try:
                with open(f'{folder}/{pid}.json') as f:
                    sessions = {json.load(f)['sessionId']}
            except (OSError, ValueError, KeyError):
                continue
        try:
            held = os.listdir(f'/proc/{pid}/fd')
        except OSError:
            continue
        for fd in held:
            try:
                if re.search(r'/rollout-[^/]+\.jsonl$', path := os.readlink(f'/proc/{pid}/fd/{fd}')):
                    agent['transcript'] = path
                    return path
            except OSError:
                continue
    paths = {p for s in sessions for p in session_files(s)}
    agent['transcript'] = max(paths, key=os.path.getmtime) if paths else None
    return agent['transcript']


def spoken(entry):
    """(who, text) of a transcript line that Piotr typed or the agent wrote to him, else None."""
    if entry.get('type') == 'response_item':   # Codex
        said = entry.get('payload') or {}
        text = '\n'.join(b.get('text', '') for b in said.get('content') or () if isinstance(b, dict)).strip()
        if said.get('type') != 'message' or not text:
            return None
        # The harness and the bus write in his place there, each with a mark of its own.
        if said.get('role') == 'user' and (sent := HUMAN.search(text)):
            return 'you', sent[1].strip()
        typed = said.get('role') == 'user' and not NOT_TYPED.match(text)
        return ('said', text) if said.get('role') == 'assistant' else ('you', text) if typed else None
    if entry.get('isSidechain') or entry.get('type') not in ('user', 'assistant', 'attachment'):
        return None
    note = entry.get('attachment') or {}
    content = note.get('prompt') if note else (entry.get('message') or {}).get('content')
    if isinstance(content, list):
        content = '\n'.join(b['text'] for b in content if b.get('type') == 'text')
    if not isinstance(content, str) or not content.strip():
        return None
    if entry['type'] == 'assistant':
        return 'said', content.strip()
    if sent := HUMAN.search(content):   # his C-s to all comes over the bus
        return 'you', sent[1].strip()
    return ('you', content.strip()) if ((note or entry).get('origin') or {}).get('kind') == 'human' else None


def markdown(text, wide):
    """The answer as the agents show it themselves: tables with lines, bold, code in colour."""
    from typing import ClassVar

    from rich import box
    from rich.console import Console
    from rich.markdown import Heading, Markdown, TableElement
    from rich.text import Text
    from rich.theme import Theme

    class Head(Heading):
        def __rich_console__(self, console, options):
            yield Text.assemble((self.text.plain, 'bold'))

    class Grid(TableElement):
        def __rich_console__(self, console, options):
            for table in super().__rich_console__(console, options):
                table.box, table.show_lines, table.show_edge = box.SQUARE, True, True
                table.border_style, table.pad_edge = 'dim', True
                yield table

    class Answer(Markdown):
        elements: ClassVar = {**Markdown.elements, 'heading_open': Head, 'table_open': Grid}

    answer = Answer(text, code_theme='ansi_dark', hyperlinks=False)
    for token in answer.parsed:
        for child in token.children or ():
            if child.type == 'softbreak':   # a line end the agent wrote is one it wants
                child.type = 'hardbreak'
    look = Theme({'markdown.code': 'bright_blue', 'markdown.item.bullet': 'none', 'markdown.item.number': 'none'})
    console = Console(width=wide, force_terminal=True, color_system='256', theme=look)
    with console.capture() as shown:
        console.print(answer)
    return [re.sub(r' +((?:\x1b\[0m)?)$', r'\1', x) for x in shown.get().strip('\n').splitlines()]


def drawn(pane, text, wide):
    """markdown() of an answer, kept until the answer, the width or this program changes."""
    path, key = f'{KEPT}/{pane}', [text, wide, os.path.getmtime(__file__)]
    try:
        with open(path) as f:
            kept = json.load(f)
        if kept['key'] == key:
            return kept['lines']
    except (OSError, ValueError, KeyError):
        pass
    lines = markdown(text, wide)
    keep(path, json.dumps({'key': key, 'lines': lines}))
    return lines


def asked_by(entry):
    """Who an entry of a session file is from when it is a message to the agent: piotr, a peer, or None."""
    if (found := spoken(entry)) and found[0] == 'you':
        return 'piotr'
    if entry.get('type') == 'response_item':
        return 'peer' if re.search(r'"text": "<(dm|bcast)\b', json.dumps(entry)[:600]) else None
    kind = ((entry.get('attachment') or entry).get('origin') or {}).get('kind')
    return 'peer' if kind == 'channel' else 'piotr' if kind else None   # else a job of the agent ended, which is news


def last_words(agent):
    """What Piotr last typed to this agent and what it last said, each with its time."""
    if 'words' in agent:
        return agent['words']
    last, path = agent.setdefault('words', {}), transcript(agent)
    for entry in tail(path, 6_000_000, may_be_words) if path else ():
        if (found := spoken(entry)) and found[0] not in last:
            last['waiting'] = last.get('waiting') or found[0] == 'you' and 'said' not in last
            when = datetime.fromisoformat(entry['timestamp']).astimezone() if entry.get('timestamp') else None
            last[found[0]] = found[1]
            last[found[0] + ' at'] = f'{when:%H:%M}' if when else ''
        if 'said' in last and 'asked by' not in last and (who := asked_by(entry)):
            last['asked by'] = who
        if 'you' in last and 'said' in last and 'asked by' in last:
            break
    return last


def runs_on(agent, path):
    """Program, model and, for a special agent, its definition."""
    told = [x.strip() for x in agent['@agent_model'].strip('"').split('·') if x.strip()]
    names, special = set(), told[2] if len(told) > 2 else ''
    for pid in agent['family']:
        args = command_line(pid)
        name = {'claude': 'Claude', 'codex': 'Codex', 'agy': 'Antigravity'}.get(os.path.basename(args[0]))
        if name:
            names.add(name)
            special = args[args.index('--agent') + 1] if '--agent' in args[:-1] else special
    # What it answers with now; the pane's tag only knows what it was started with.
    model = ''
    for entry in tail(path, 3_000_000) if path else ():
        model = (entry.get('message') or {}).get('model') if entry.get('type') == 'assistant' else (
            (entry.get('payload') or {}).get('model') if entry.get('type') == 'turn_context' else '')
        if model and model != '<synthetic>':
            break
    return ' · '.join(x for x in (*(sorted(names) or told[:1]), model or ''.join(told[1:2]), special) if x)


def helpers(path):
    """The helper agents at work for this one: each writes its own file beside the session's."""
    busy = []
    for log in glob.glob(f"{(path or '').removesuffix('.jsonl')}/subagents/**/*.jsonl", recursive=True) if path else ():
        try:
            if time.time() - os.path.getmtime(log) > 90:
                continue
            with open(log.removesuffix('.jsonl') + '.meta.json') as f:
                busy.append(json.load(f).get('agentType') or 'helper')
        except (OSError, ValueError):
            continue
    return f"{len(busy)} at work: {', '.join(sorted(busy))}" if busy else ''


def described(path, task):
    """What Claude Code wrote down when it started a task: the description it gave, and the command."""
    try:
        with open(path or '') as f, mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as whole:
            def nearest(text, before):
                """The content of the last line before BEFORE that holds TEXT, and where that line begins.
                From the end, since a job still running started not long ago."""
                at = whole.rfind(text.encode(), 0, before)
                if at < 0:
                    raise LookupError
                begin = whole.rfind(b'\n', 0, at) + 1
                return json.loads(whole[begin:(whole.find(b'\n', at) + 1 or len(whole))])['message']['content'], begin

            result, at = nearest(f'"backgroundTaskId":"{task}"', len(whole))
            call = result[0]['tool_use_id']
            asked = next(x['input'] for x in nearest(f'"id":"{call}"', at)[0] if x.get('id') == call)
            return asked.get('description') or '', ' '.join(asked['command'].split())
    except (OSError, ValueError, LookupError, TypeError, StopIteration):
        return None   # not a job left running, but the command it waits for now


def jobs(agent, path):
    """Two lines about what it left running: for how long and what for, and the command. Of several
    the oldest, since the status counts from that one."""
    known, idle = [], agent['@claude_state'] == 'idle'
    for name, since in sorted(agent['jobs'].items(), key=lambda job: job[1]):
        # A task id is one word that the session file explains; from Codex it is the command itself.
        about = described(path, name) if re.fullmatch(r'[a-z0-9]{2,12}', name) else ('', name)
        if about or idle:   # else it is the command a working agent waits for, which NOW has
            known.append((since, *(about or ('it left no description', ''))))
    if not known:
        return '', ' '
    since, what, command = known[0]
    more = f' · and {len(known) - 1} more' if known[1:] else ''
    return f'{age(since, time.time())} · {what or command}{more}', command if what and command else ' '


def linear(agent, branch):
    """The issue named by the agent, its session or its branch, with the title Taskwarrior has for it."""
    if not (key := ISSUE.search(' '.join((agent['name'], agent['session_name'], branch)).upper())):
        return ''
    found = subprocess.run(['task', 'rc.context=none', 'rc.hooks=0', 'rc.verbose=nothing', f'linear_issue_id:{key[0]}', 'export'],
                           capture_output=True, text=True, check=False).stdout
    try:
        return f"{key[0]}  {json.loads(found)[0]['description']}"
    except (ValueError, LookupError):
        return key[0]


def pull_requests(agent, path):
    """What the agent opened, newest first, as the Alt+M panel has it, else as its session file does."""
    refs = agent['@agent_prs'].split()[::-1]
    try:
        if not agent['off_bus']:
            with open(f"{NOTES}/{agent['name']}.txt") as f:
                refs += re.findall(r'\| pr=(\S+#\d+)', f.read())
    except OSError:
        pass
    if not refs and path:
        refs = [f"{e['prRepository']}#{e['prNumber']}" for e in tail(path, 6_000_000, holding=b'pr-link')
                if e.get('type') == 'pr-link']
    refs = list(dict.fromkeys(refs))
    if not refs:
        return ''
    try:
        with open(f"{os.path.dirname(NOTES)}/cockpit-pr-titles/{refs[0].replace('/', '_').replace('#', '_')}") as f:
            title = '  ' + f.readline().strip()
    except OSError:
        title = ''
    return refs[0] + title + (f'  and {len(refs) - 1} more' if refs[1:] else '')


def card(pane):
    agent = next(iter(agents(only=pane)), None)
    if agent is None:
        return
    find_groups([agent])
    now, full = time.time(), int(os.environ.get('FZF_PREVIEW_COLUMNS', '80')) - 1
    wide = min(full, 130)   # longer lines are hard to read, so his words and the answer keep to this
    state, since, text = describe(agent, filed(settled(), agent))
    held, _ = card_holders([agent])
    if 'FZF_PREVIEW_COLUMNS' in os.environ:   # it is in front of him now
        tmux('set-option', '-p', '-t', pane, '@agent_seen', str(int(now)))
    path = transcript(agent)
    last = last_words(agent)
    if not last:   # no session file to be found: the end of its screen is the nearest thing
        last['screen'] = '\n'.join(without_prompt([x for x in tmux('capture-pane', '-p', '-J', '-t', pane).splitlines() if x.strip()])[-15:])
    place = agent['pane_current_path']
    branch = subprocess.run(['git', '-C', place, 'branch', '--show-current'], capture_output=True, text=True, check=False).stdout.strip()
    job, command = jobs(agent, path)
    task = task_of(agent) if state in ('needs you', 'waits') else text
    if task and not agent['off_bus'] and task == note(agent['name'], 0):   # its own words, which nobody updates for it
        task += f" · written {age(os.path.getmtime(f"{NOTES}/{agent['name']}.txt"), now)} ago"
    # What a status promises stands in its row: needs you and waits in NEEDS, working in NOW, job runs
    # in JOB. The same rows with the same height for every agent, so each fact has its own place on the
    # screen. Only the answer, the last one, is as long as it is; fzf scrolls it.
    needs = text if state in ('needs you', 'waits') else ''
    rank = ''.join(f' · {x}' for x in ('CAPTAIN' if agent['captain'] else '', agent['role']) if x)
    on_bus = f'not on the bus, {JOIN_KEY} asks it to join' if agent['off_bus'] else f"on the bus, group {agent['group'] or 'not known'}"
    facts = [
        ('AGENT', 1, f"{agent['name']}{rank} · {on_bus}", '1'),
        ('RUNS ON', 1, runs_on(agent, path), '0'),
        ('TASK', 1, task, '0'),
        ('STATUS', 1, f'{state} {age(since, now)}', COLOUR.get(state, '0')),
        ('NEEDS', 2, needs, '0'),
        ('NOW', 1, re.sub(r'^mcp__(.+?)__', r'\1: ', agent['@claude_label']) or 'thinks' if state == 'working' else '', '2'),
        ('JOB', 1, job, '32'),
        ('', 1, command, '2'),
        ('HELPERS', 1, helpers(path), '32'),
        ('RESOURCES', 1, None, '0'),
        ('FOLDER', 1, place.replace(HOME, '~') + (f' · {branch}' if branch else ''), '2'),
        ('LINEAR', 1, linear(agent, branch), '0'),
        ('PR', 1, pull_requests(agent, path), '0'),
        ('', 1, None, 'rule'),
        ('YOU', 4, last.get('you'), '36'),
        ('', 1, 'no answer yet' if last.get('waiting') else ' ', '1;38;5;215'),
        # The answer follows these rows, below them: they are on the screen while it is drawn.
        ('', 1, None, 'rule'),
    ]
    out = []

    def put(label, lines, colour):
        when = last.get(label.lower() + ' at')
        beside = {0: f'\x1b[1;34m{label + ":" if label else "":<{SIDE}}', 1: f'\x1b[2m{when or "":<{SIDE}}'}
        out.extend(f"{beside.get(n, ' ' * SIDE)}\x1b[0m\x1b[{colour}m{line}\x1b[0m" for n, line in enumerate(lines))

    for label, high, value, colour in facts:
        if colour == 'rule':
            out.append(f"\x1b[2m{'─' * full}\x1b[0m")
            continue
        if label == 'RESOURCES':
            lines = [resources(agent, held.get(pane, 0))]
        elif value:
            lines = textwrap.wrap(' '.join(value.split()), (wide if label == 'YOU' else full) - SIDE, max_lines=high, placeholder=' …') or [' ']
        else:
            lines, colour = ['N/A'], '2'
        if label == 'AGENT':   # coloured after it is cut, which counts a colour as letters
            name, dot, rest = lines[0].partition(' · ')
            grey = '\x1b[22;38;5;248m'
            lines = [name + grey + dot + (rest.replace('CAPTAIN', CAPTAIN + grey, 1) if agent['captain'] else rest)]
        put(label, lines + [' '] * (high - len(lines)), colour)

    print('\n'.join(out), flush=True)
    out.clear()
    said = drawn(pane, last['said'], wide - SIDE) if last.get('said') else (last.get('screen') or 'N/A').splitlines()
    put('SAID', said + [' '] * (2 - len(said)), '0')
    print('\n'.join(out))


def unready(agent):
    """Why keys must not go to this agent's prompt, or ''."""
    pane = agent['pane_id']
    # There the first key would answer the question.
    if agent['@agent_wait']:
        return f"{agent['name']} shows a permission question, Enter goes there"
    # A launched agent's pane is its own; a session found in a pane may sit behind a shell or an editor.
    if not agent['tagged'] and not in_front(agent, agent['session']):
        return f"typing in that pane does not reach {agent['name']}, Enter goes there"
    prompts = [x for x in tmux('capture-pane', '-ep', '-t', pane).splitlines() if re.match(r'\s*[❯›]', ANSI.sub('', x))]
    if not prompts:
        return f"no prompt on the screen of {agent['name']}"
    # Dim text is the program's own hint. Anything else is a draft, and this would be added to it.
    draft = ANSI.sub('', re.sub(r'\x1b\[(?:0;)?2m.*?(?=\x1b\[(?:0|22)?m|$)', '', prompts[-1])).strip().lstrip('❯› \xa0')
    if draft and draft != 'Ask Codex to do anything':
        return f"a draft is in the prompt of {agent['name']}"
    return ''


def say(pane, text):
    agent = next(iter(agents(only=pane)), None)
    if agent is None:
        return 'that agent is gone'
    if not text.strip():
        return 'nothing to send'
    if why := unready(agent):
        return f'not sent: {why}'

    def pictures():
        return tmux('capture-pane', '-p', '-t', pane).count('[Image #')

    for part in re.split(f'({PICTURE})', text):
        if re.fullmatch(PICTURE, part):   # a path pasted by itself becomes a real picture in the prompt
            before = pictures()
            subprocess.run(['tmux', 'set-buffer', '-b', 'sng', '--', part, ';', 'paste-buffer', '-dp', '-b', 'sng', '-t', pane], check=False)
            # Codex and Claude both name it then; words typed sooner would make it plain text.
            for _ in range(15):
                time.sleep(0.2)
                if pictures() > before:
                    break
        elif part.strip():
            subprocess.run(['tmux', 'send-keys', '-t', pane, '-l', '--', part], check=False)
    time.sleep(0.3)   # a program that got a burst of text takes an Enter inside it as a new line
    subprocess.run(['tmux', 'send-keys', '-t', pane, 'Enter'], check=False)
    return f"sent to {agent['name']}"


def join(*panes):
    """Types the auto-join's request into those of PANES whose session is not on the bus."""
    found = {p['pane_id']: p for p in agents()}
    asked, no = [], []
    for pane in panes:
        agent = found.get(pane)
        if agent is None:
            no.append('that session is gone')
        elif not agent['off_bus']:
            no.append(f"{agent['name']} is on the bus already")
        elif (said := say(pane, join_lib('bus_join_ask "$2"', None, agent['session_name']) or '')).startswith('sent to '):
            asked.append(agent['name'])
        else:
            no.append(said)
    if len(panes) == 1:
        return f'asked {asked[0]} to join' if asked else no[0]
    return f'asked {len(asked)} of {len(panes)} to join' + (f'; {no[0]}' if no else '')


if __name__ == '__main__':
    command, args = (sys.argv[1] if len(sys.argv) > 1 else ''), sys.argv[2:]
    try:
        if command == 'say':
            print(say(*args))
        elif command == 'join':
            print(join(*args))
        elif command == 'unready':
            agent = next(iter(agents(only=args[0])), None)
            print(unready(agent) if agent else 'that agent is gone')
        elif command in ('rows', 'summary', 'screen', 'card', 'captains'):
            {'rows': rows, 'summary': summary, 'screen': screen, 'card': card, 'captains': captains}[command](*args)
        else:
            sys.exit(__doc__)
    except (BrokenPipeError, KeyboardInterrupt):
        os._exit(0)
