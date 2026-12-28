#!/usr/bin/env python3
"""Facts and actions behind sng (__sng.sh), the picker of live agents.

  rows             pane id, name and the shown row per agent, those that need Piotr first
  summary          how many agents need Piotr or work, and who holds the graphics card
  screen PANE      the pane's screen, redrawn as it changes, without its empty prompt
  card PANE        that agent in the style of the Alt+M panel: its state, Piotr's last words to it, its last to him
  say PANE TEXT    type TEXT into the agent's prompt and send it
"""
import glob
import json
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
FIELDS = ('pane_id', '@agent_name', 'session_name', 'pane_pid', '@claude_state', '@claude_state_since', '@agent_wait',
          '@session_waits', '@agent_human_input', '@agent_resumed', '@claude_goal', '@claude_label', '@agent_model', '@agent_resume_handle', 'pane_current_path')
ANSI = re.compile(r'\x1b\[[0-9;:]*m|\x1b\]8;[^\x1b]*\x1b\\')
RULE = re.compile(r'^─{10,}')
JOB = 'shell-snapshots/snapshot-'   # Claude Code starts each command of an agent with this
CARD_MIB = 300   # below this a process only draws a window


def tmux(*args):
    return subprocess.run(['tmux', *args], capture_output=True, text=True, check=False).stdout


def number(text):
    return int(text) if text.isdigit() else 0


def agents():
    found = []
    for line in tmux('list-panes', '-a', '-F', '\x1f'.join('#{' + f + '}' for f in FIELDS)).splitlines():
        pane = dict(zip(FIELDS, line.split('\x1f')))
        if not pane.get('@agent_name'):
            continue
        # The names __tmux_jump.sh answers to.
        pane['name'] = pane['@agent_name']
        if pane['name'] == 'triage':
            pane['name'] = 'gordon' if pane['session_name'] == 'task' else pane['session_name']
        elif pane['name'] == 'intake':
            pane['name'] = 'kendra'
        found.append(pane)
    # One look at the process table: what each pane started, and the commands an agent
    # left running after it stopped talking.
    now, children = int(time.time()), {}
    table = subprocess.run(['ps', '-eo', 'pid=,ppid=,etimes=,args='], capture_output=True, text=True, check=False).stdout
    for line in table.splitlines():
        pid, parent, seconds, args = (*line.split(None, 3), '')[:4]
        children.setdefault(parent, []).append((pid, int(seconds), JOB in args))
    for pane in found:
        pane['family'], pane['job'] = [pane['pane_pid']], 0
        for parent in pane['family']:
            for pid, seconds, job in children.get(parent, ()):
                pane['family'].append(pid)
                if job:
                    pane['job'] = min(pane['job'] or now, now - seconds)
    return found


def tail(path, size):
    try:
        with open(path, 'rb') as f:
            f.seek(0, 2)
            f.seek(max(0, f.tell() - size))
            lines = f.read().decode(errors='replace').splitlines()
    except OSError:
        return
    for line in reversed(lines):
        try:
            yield json.loads(line)
        except ValueError:
            continue


def settled():
    """What each agent last recorded as its session's end or its open question."""
    last = {}
    for event in tail(SETTLED, 400_000):
        last.setdefault(event.get('name'), event)
    return last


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
            held[unit] = held.get(unit, 0) + process['vram_mib']
            continue
        if pane := owner.get(str(process['pid'])):
            held[pane] = held.get(pane, 0) + process['vram_mib']
    return held, gpu


def age(since, now):
    if not since:
        return ''
    minutes = max(0, int(now - since)) // 60
    return f'{minutes}m' if minutes < 60 else f'{minutes // 60}h{minutes % 60:02d}'


def describe(pane, event):
    """(rank, state, since, what it says) for one agent."""
    state, resumed = pane['@claude_state'], number(pane['@agent_resumed'])
    waits, spoke = number(pane['@session_waits']), number(pane['@agent_human_input'])
    goal = note(pane['name'], spoke) or pane['@claude_goal'].strip('" ')
    if pane['@agent_wait']:
        return 0, 'needs you', number(pane['@agent_wait'].split()[-1]), 'a permission question on its screen'
    if waits > spoke:
        return 0, 'needs you', waits, event.get('why') if event.get('piotr') else goal
    since = number(pane['@claude_state_since'])
    if state == 'idle' and pane['job']:
        return 1, 'job runs', pane['job'], goal
    if state == 'idle':
        try:
            fresh = datetime.fromisoformat(event['at']).timestamp() >= resumed
        except (KeyError, ValueError):
            fresh = False
        if fresh and event.get('kind') == 'done':
            return 3, 'done', since, event.get('outcome') or goal
        if fresh and event.get('kind') == 'open':
            return 2, 'waits', since, event.get('why') or goal
        return 2, 'idle', since, goal
    return 1, state or '?', since, goal


def rows():
    panes, events, now = agents(), settled(), time.time()
    held, _ = card_holders(panes)
    colour = {'needs you': '1;38;5;215', 'working': '32', 'job runs': '32', 'waits': '36', 'done': '2', 'idle': '2'}
    width = max((len(p['name']) for p in panes), default=0)
    out = []
    for pane in panes:
        rank, state, since, text = describe(pane, events.get(pane['name'], {}))
        card = f"\x1b[35mcard {held[pane['pane_id']] / 1024:.1f} GB\x1b[0m  " if pane['pane_id'] in held else ''
        shown = (f"{pane['name']:<{width}} \x1b[{colour.get(state, '0')}m{state:<9}\x1b[0m {age(since, now):>5}  "
                 f"{card}{' '.join((text or '').split())}")
        out.append((rank, pane['name'], f"{pane['pane_id']}\t{pane['name']}\t{shown}"))
    for _, _, line in sorted(out):
        print(line)


def summary():
    panes, events = agents(), settled()
    held, gpu = card_holders(panes)
    states = [describe(p, events.get(p['name'], {}))[1] for p in panes]
    line = f"{len(panes)} live, {states.count('needs you')} need you, {states.count('working')} working"
    if gpu:
        names = {p['pane_id']: p['name'] for p in panes}
        owners = ', '.join(names.get(p, p) for p in sorted(held, key=held.get, reverse=True)) or 'no agent'
        line += (f"\ngraphics card {gpu.get('utilization_percent') or 0:.0f}%, {gpu.get('vram_used_mib', 0) / 1024:.1f} of "
                 f"{gpu.get('vram_total_mib', 0) / 1024:.0f} GB: {owners}")
    print(line)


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


def transcript(agent):
    """The agent's own session file. Its process names the session; the pane's handle can name an earlier one."""
    sessions = {agent['@agent_resume_handle'], settled().get(agent['name'], {}).get('session')} - {'', None}
    for pid in agent['family']:
        for path in glob.glob(f'{SESSIONS}/{pid}.json'):
            try:
                with open(path) as f:
                    sessions = {json.load(f)['sessionId']}
            except (OSError, ValueError, KeyError):
                continue
    paths = {os.path.realpath(p) for s in sessions for p in glob.glob(f'{PROJECTS}/*/{s}.jsonl')}
    return max(paths, key=os.path.getmtime) if paths else None


def spoken(entry):
    """(who, text) of a transcript line that Piotr typed or the agent wrote to him, else None."""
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
    return ('you', content.strip()) if ((note or entry).get('origin') or {}).get('kind') == 'human' else None


def card(pane):
    agent = next((p for p in agents() if p['pane_id'] == pane), None)
    if agent is None:
        return
    now, wide, room = time.time(), int(os.environ.get('FZF_PREVIEW_COLUMNS', '80')) - 1, int(os.environ.get('FZF_PREVIEW_LINES', '40'))
    _, state, since, text = describe(agent, settled().get(agent['name'], {}))
    held, _ = card_holders([agent])
    last, path = {}, transcript(agent)
    for entry in tail(path, 6_000_000) if path else ():
        if (found := spoken(entry)) and found[0] not in last:
            when = datetime.fromisoformat(entry['timestamp']).astimezone() if entry.get('timestamp') else None
            last[found[0]] = (f'{when:%H:%M}  ' if when else '') + found[1]
            if len(last) == 2:
                break
    if not path:   # no transcript here, as with Codex: the end of its screen is the nearest thing
        lines = tmux('capture-pane', '-p', '-J', '-t', pane).splitlines()
        lines = [x.rstrip() for x in without_prompt(lines) if x.strip()]
        ends = [i for i, x in enumerate(lines) if x.startswith('›')]   # Codex: its prompt is the last of these
        lines = lines[:ends[-1]] if ends else lines
        starts = [i for i, x in enumerate(lines) if x.startswith('• ')]
        last['said'] = '\n'.join(lines[starts[-1]:] if starts else lines[-15:]).removeprefix('• ')
        last['said'] = re.sub(r'\n +(?![-*\d] ?)(?=\S)', ' ', last['said'])   # its lines were cut at the pane's width
    place = agent['pane_current_path']
    branch = subprocess.run(['git', '-C', place, 'branch', '--show-current'], capture_output=True, text=True, check=False).stdout.strip()
    facts = [
        ('AGENT', ' · '.join(x for x in (agent['name'], agent['@agent_model'].strip('"').replace('claude · ', '')) if x), '1'),
        ('STATUS', f'{state} {age(since, now)}', '1;38;5;215' if state == 'needs you' else '32' if state in ('working', 'job runs') else '2'),
        ('NEEDS' if state == 'needs you' else 'LATEST', text, '0'),
        ('NOW', agent['@claude_label'] if state == 'working' else '', '2'),
        ('CARD', f"{held[pane] / 1024:.1f} GB of graphics memory" if pane in held else '', '35'),
        ('FOLDER', place.replace(HOME, '~') + (f' · {branch}' if branch else ''), '2'),
        ('', '', ''),
        ('YOU', last.get('you'), '36'),
        ('', '', ''),
        ('SAID', last.get('said'), '0'),
    ]
    out = []
    for label, value, colour in facts:
        if label and not value:
            continue
        lines = []
        for line in (value or '').splitlines() or ['']:
            # Markdown marks are noise here; a list keeps its shape.
            line = re.sub(r'\*\*|`|^#+ ', '', line)
            lines += textwrap.wrap(line, wide - 9, subsequent_indent='   ' if re.match(r'\s*([-*]|\d+\.) ', line) else '') or ['']
        most = {'YOU': 8, 'NOW': 2, 'LATEST': 4}.get(label, room)
        if len(lines) > most:
            lines = [*lines[:most - 1], lines[most - 1][:wide - 11] + ' …']
        out += [f"\x1b[1;34m{(label + ':' if label and not n else ''):<9}\x1b[0m\x1b[{colour}m{line}\x1b[0m" for n, line in enumerate(lines)]
    print('\n'.join(out[:room]))


def say(pane, text):
    agent = next((p for p in agents() if p['pane_id'] == pane), None)
    if agent is None:
        return 'that agent is gone'
    if not text.strip():
        return 'nothing to send'
    # There the first key would answer the question.
    if agent['@agent_wait']:
        return f"not sent: {agent['name']} shows a permission question, press Enter to go there"
    prompts = [x for x in tmux('capture-pane', '-ep', '-t', pane).splitlines() if re.match(r'\s*[❯›]', ANSI.sub('', x))]
    if not prompts:
        return f"not sent: no prompt on the screen of {agent['name']}"
    # Dim text is the program's own hint. Anything else is a draft, and this would be added to it.
    draft = ANSI.sub('', re.sub(r'\x1b\[(?:0;)?2m.*?(?=\x1b\[(?:0|22)?m|$)', '', prompts[-1])).strip().lstrip('❯› \xa0')
    if draft and draft != 'Ask Codex to do anything':
        return f"not sent: a draft is in the prompt of {agent['name']}"
    subprocess.run(['tmux', 'send-keys', '-t', pane, '-l', '--', text], check=False)
    time.sleep(0.3)   # a program that got a burst of text takes an Enter inside it as a new line
    subprocess.run(['tmux', 'send-keys', '-t', pane, 'Enter'], check=False)
    return f"sent to {agent['name']}"


if __name__ == '__main__':
    command, args = (sys.argv[1] if len(sys.argv) > 1 else ''), sys.argv[2:]
    try:
        if command == 'say':
            print(say(*args))
        elif command in ('rows', 'summary', 'screen', 'card'):
            {'rows': rows, 'summary': summary, 'screen': screen, 'card': card}[command](*args)
        else:
            sys.exit(__doc__)
    except (BrokenPipeError, KeyboardInterrupt):
        os._exit(0)
