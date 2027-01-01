#!/usr/bin/env -S uv run -q --with pyte python
"""Presses the keys of sng in a private tmux and reads the screen as Piotr would see it.

Nothing on that screen may move and the chosen agent stays chosen, whatever key was pressed:
he finds things by their place. Takes about two minutes. Run it after a change of
scripts/__sng.sh or of a card in scripts/__sng.py: tests/screen/sng_screen_test.py
"""
import fcntl
import json
import os
import pty
import re
import select
import shutil
import struct
import subprocess
import sys
import tempfile
import termios
import time
from pathlib import Path

import pyte

SNG = Path(__file__).resolve().parents[2] / 'scripts/__sng.sh'
AGENTS = ('alpha', 'beta', 'delta', 'gamma')
GROUPS = ('first', 'second')   # of the bus: the first two agents are in one, the others in the other
STRAYS = ('stray', 'wild')   # sessions that are not on the bus, under the line
LABELS = ('AGENT', 'RUNS ON', 'TASK', 'STATUS', 'NEEDS', 'NOW', 'JOB', 'HELPERS', 'RESOURCES', 'FOLDER', 'LINEAR', 'PR', 'YOU', 'SAID')
FOOTER = ('Enter:go', 'Esc:back', 'graphics card')
CTRL_G, TAB, ENTER, CTRL_L, CTRL_R, CTRL_S, CTRL_U, CTRL_X, CTRL_Y, ESC = (bytes([n]) for n in (7, 9, 13, 12, 18, 19, 21, 24, 25, 27))
UP, DOWN, PAGE_UP, PAGE_DOWN = b'\x1b[A', b'\x1b[B', b'\x1b[5~', b'\x1b[6~'

folder = Path(tempfile.mkdtemp(prefix='sng-screen-'))
socket, failed = str(folder / 's'), []
screen = pyte.Screen(240, 58)
stream = pyte.ByteStream(screen)


def tmux(*args):
    return subprocess.run(['tmux', '-S', socket, *args], capture_output=True, text=True, check=False).stdout.strip()


def look(seconds):
    end = time.time() + seconds
    while time.time() < end:
        if select.select([terminal], [], [], 0.1)[0]:
            stream.feed(re.sub(rb'\x1b\[[?>=][0-9;]*[nqcum]', b'', os.read(terminal, 65536)))
    return '\n'.join(screen.display)


def left():
    """The list's side as running text: a long message goes on in the next line of the footer."""
    return ' '.join(' '.join(line[:80].strip('│ ') for line in screen.display).split())


def press(*keys, wait=1.2):
    for key in keys:
        os.write(terminal, key)
        look(wait)
    return '\n'.join(screen.display)


def check(what, fine, more=''):
    print('ok  ' if fine else 'FAIL', what, '' if fine else more)
    if not fine:
        failed.append(what)


def places():
    found = {}
    for y, line in enumerate(screen.display):
        found.update({n: y for n in (*AGENTS, *STRAYS, 'aaron') if re.search(rf'^ *│.{{1,5}}(CAPTAIN )?{n} {{6,}}', line)})
        found.update({n: y for n in GROUPS if f'── {n} · ' in line[:80]})
        found.update({'line': y} if '── not on the bus' in line[:80] else {})
        found.update({n: y for n in LABELS if re.search(rf'│ *{n}:', line)})
        found.update({n: y for n in FOOTER if n in line[:80]})
    return found


def chosen():
    return re.search(r'AGENT: +(\w+)', '\n'.join(screen.display))[1]


def got(agent):
    return re.findall('GOT:(.*)', tmux('capture-pane', '-J', '-p', '-t', panes[agent]))


def option(agent, name, value):
    tmux('set', '-p', '-t', panes[agent], f'@{name}', value)


def stays(what, agent, scrolled=False):
    now = places()
    if scrolled:   # the label goes with the answer it stands beside
        now.setdefault('SAID', start['SAID'])
    check(f'nothing moved: {what}', now == start and len(now) == len(AGENTS + GROUPS + STRAYS + ('line',) + LABELS + FOOTER),
          {n: (start.get(n), now.get(n)) for n in {**start, **now} if start.get(n) != now.get(n)})
    check(f'still on {agent}: {what}', chosen() == agent, chosen())


# A long answer to scroll in, and a stand-in for the program that tells every agent.
(folder / 'p/x').mkdir(parents=True)
answer = '\n'.join(f'- point {n}' for n in range(90))
(folder / 'p/x/long.jsonl').write_text(json.dumps({'type': 'assistant', 'message': {'content': [{'type': 'text', 'text': answer}]}}))
(folder / 'sna').write_text(f'#!/bin/sh\nprintf "%s|" "$@" >{folder}/told\n')
(folder / 'snd').write_text(f'#!/bin/sh\nprintf "%s|" "$SND_FROM" "$@" >>{folder}/group\n')
(folder / 'teams/first').mkdir(parents=True)
(folder / 'teams/first/plan.json').write_text('{"team": "first", "members": [{"name": "alpha", "role": "architect"}, {"name": "beta", "role": "tester"}]}')
(folder / 'sna').chmod(0o755)
(folder / 'snd').chmod(0o755)
(folder / 'join.sh').write_text('bus_join_exempt() { false; }\nbus_join_ask() { printf "join as %s" "$1"; }\n')


def hears(**groups):
    with open(folder / 'beats', 'a') as f:
        f.writelines(f'{name}-1\t{name}\t{group}\there\t{time.time_ns() // 1_000_000}\n' for name, group in groups.items())


def click(button, y, x=20):
    """A mouse button pressed and let go on line y of the screen, counted from 0."""
    return press(f'\x1b[<{button};{x};{y + 1}M'.encode(), f'\x1b[<{button};{x};{y + 1}m'.encode(), wait=0.8)


def popup():
    subprocess.Popen(['tmux', '-S', socket, 'display-popup', '-E', '-h', '95%', '-w', '95%', '-c', client, str(SNG)])
    look(3)

child, terminal = pty.fork()
if child == 0:
    for name in ('TMUX', 'TMUX_PANE', 'CLAUDECODE', 'DISPLAY'):
        os.environ.pop(name, None)
    os.environ.update(TERM='xterm-256color', TMPDIR=str(folder), SNG_SNA=str(folder / 'sna'), SNG_PROJECTS=str(folder / 'p'),
                      SNG_SESSIONS=str(folder / 'none'), SNG_KEPT=str(folder / 'kept'), SNG_JOIN_LIB=str(folder / 'join.sh'),
                      SNA_SND=str(folder / 'snd'), AGENTS_PRESENCE_CACHE=str(folder / 'beats'), AGENTS_PRESENCE_TTL_MS='3600000', AGENTS_SESSION_LEDGER=str(folder / 'none'), MS_TEAM_STATE=str(folder / 'teams'))
    os.environ.pop('AGENTS_PRESENCE_HELPER', None)
    os.execvp('tmux', ['tmux', '-S', socket, '-f', '/dev/null', 'new-session', '-s', 'home', 'cat'])

try:
    fcntl.ioctl(terminal, termios.TIOCSWINSZ, struct.pack('HHHH', 58, 240, 0, 0))
    look(1)
    prompt = "bash -c 'while :; do printf \"❯ \"; read -r x; echo GOT:$x; done'"
    panes = {n: tmux('new-session', '-d', '-s', f's-{n}', '-P', '-F', '#{pane_id}', prompt) for n in AGENTS}
    for agent in AGENTS:
        option(agent, 'agent_name', agent)
    hears(alpha='first', beta='first', delta='second', gamma='second', relay='human')
    option('alpha', 'agent_resume_handle', 'long')
    for name in STRAYS:   # a program that calls itself claude and reads what is typed
        panes[name] = tmux('new-session', '-d', '-s', name, '-P', '-F', '#{pane_id}', 'bash', '-c',
                           'exec -a claude bash -c \'while :; do printf "❯ "; read -r x; echo GOT:$x; done\'')
    tmux('set', '-g', 'mouse', 'on')
    client = tmux('list-clients', '-F', '#{client_tty}')
    popup()
    start = places()
    stays('the start', 'alpha')
    check('the line stands between the agents and the sessions off the bus',
          start.get('gamma', 99) < start.get('line', 0) < start.get('stray', 0) < start.get('wild', 0), start)

    check('each agent stands under its group', start.get('first', 99) < start.get('alpha', 0) < start.get('beta', 0)
          < start.get('second', 0) < start.get('delta', 0) < start.get('gamma', 0), start)

    shown = '\n'.join(screen.display)
    check('the row and the card of a captain say so', re.search(r'^ *│.{1,5}CAPTAIN alpha ', shown, re.M) and 'alpha · CAPTAIN · architect' in shown and shown.count('CAPTAIN') == 2)

    press(DOWN)
    stays('one down', 'beta')
    press(CTRL_R)
    stays('C-r', 'beta')
    press(b'hello', ENTER, wait=2)
    stays('a reply', 'beta')
    check('beta got the reply', got('beta') == ['hello'], got('beta'))
    look(7)
    stays('two refreshes', 'beta')
    for what, keys in {'Esc from a reply': (CTRL_R, b'x', ESC), 'Esc from a message to its group': (CTRL_S, b'x', ESC), 'Esc from a message to all': (CTRL_S, CTRL_S, b'x', ESC), 'C-y': (CTRL_Y,),
                       'a mark, C-s, Esc and the mark off': (TAB, CTRL_S, ESC, UP, TAB, UP), 'its screen and back': (CTRL_L, CTRL_L),
                       'a search, cleared': (b'beta', CTRL_U)}.items():
        press(*keys)
        stays(what, 'beta')
    press(b'gam', CTRL_R, b'found')
    press(ENTER, wait=2)
    stays('a reply out of a search', 'gamma')
    check('gamma got it', got('gamma') == ['found'], got('gamma'))

    option('beta', 'claude_label', 'Bash ' + 'long ' * 60)
    option('beta', 'claude_state', 'working')
    look(7)
    stays('an agent starts to work', 'gamma')
    option('delta', 'agent_wait', f'permission {int(time.time())}')
    look(7)
    stays('another one needs him', 'gamma')
    press(CTRL_G)
    stays('C-g', 'delta')
    shown = press(CTRL_R, b'keep me', ENTER, wait=2)
    check('a refused message stays in the line', 'reply> keep me' in shown and 'not sent: delta' in shown)
    press(ESC)
    stays('a refused reply', 'delta')

    shown = press(CTRL_S, b'who of')
    stays('C-s', 'delta')
    check('C-s says which group gets it and how many', ' group> who of' in shown and 'Enter:send to 2 agents in second  Esc:cancel' in shown)
    press(UP, UP)
    stays('the cursor moves to another group', 'alpha')
    shown = press(b' you?')
    check('the message stays with the group it was begun for', 'Enter:send to 2 agents in second  Esc:cancel' in shown)
    hears(eve='second')
    shown = press(ENTER, wait=2)
    check('others in the group by now: it asks again and sends nothing', not (folder / 'group').exists() and ' group> who of you?' in shown
          and 'not sent, the group has changed. Enter:send to 3 agents in second, 1 of them not in this list Esc:cancel C-s:all' in left())
    shown = press(ENTER, wait=2)
    stays('a message to a group', 'alpha')
    check('that group was told, once, and no other', 'sent to 3 agents in second' in shown and (folder / 'group').read_text() == 'human|--human|-g|second|who of you?|')
    check('all but that were told nothing', not (folder / 'told').exists() and not any(got(n) for n in ('alpha', 'delta')))
    press(DOWN, DOWN)
    stays('down, over the line of a group', 'delta')
    shown = press(CTRL_S, b'which of', CTRL_S)
    check('C-s again goes from the group to all', 'to all> which of' in shown and 'Enter:send to all 5 agents in 2 groups, not the 2 off the bus' in left())
    check('and once more back to the group', ' group> which of' in press(CTRL_S))
    press(CTRL_S, b' you?')
    shown = press(ENTER, wait=2)
    stays('a message to all', 'delta')
    check('all were told', 'sent to all agents' in shown and (folder / 'told').read_text() == '--human|which of you?|')

    press(UP, UP, UP, PAGE_DOWN)
    stays('PgDn', 'alpha', scrolled=True)
    before = [line[80:] for line in screen.display[21:-3]]
    option('beta', 'claude_state', 'idle')
    look(7)
    check('he stays where he read', 'point 0' not in '\n'.join(before) and before == [line[80:] for line in screen.display[21:-3]])
    press(PAGE_UP)
    stays('PgUp', 'alpha')

    press(DOWN, DOWN, DOWN)
    stays('down to the last agent', 'gamma')
    press(DOWN)
    stays('down, over the line', 'stray')
    shown = press(CTRL_S)
    check('C-s on a session off the bus begins no message', 'agents> ' in shown and 'stray is in no group on the bus' in shown)
    press(CTRL_U)
    press(UP)
    stays('up, over the line', 'gamma')
    shown = press(TAB)
    stays('Tab on the last agent', 'stray')
    check('one row is marked', '1 marked' in shown)
    shown = press(UP, TAB)
    check('and the mark is off', not re.search(r'\d+ marked', shown) and chosen() == 'stray', chosen())
    shown = click(0, start['beta'])
    check('a click on a row goes there, so clicks do arrive', chosen() == 'beta', chosen())
    check('a right click on a row marks it', '1 marked' in click(2, start['beta']))
    check('and again takes the mark off', not re.search(r'\d+ marked', click(2, start['beta'])))
    press(DOWN, DOWN)
    for what, button in (('a click', 0), ('a right click', 2)):
        shown = click(button, start['line'])
        check(f'{what} on the line: the cursor does not stay there and nothing is marked',
              chosen() in ('gamma', 'stray') and not re.search(r'\d+ marked', shown), chosen())
        stays(f'{what} on the line', chosen())

    press(b'wild')
    now = places()
    check('a search for a session off the bus keeps the line above it',
          now.get('line', 99) < now.get('wild', 0) and 'alpha' not in now and chosen() == 'wild', (now, chosen()))
    press(CTRL_U, b'gam')
    now = places()
    check('a search for an agent keeps the line below it',
          now.get('gamma', 99) < now.get('line', 0) and 'wild' not in now and chosen() == 'gamma', (now, chosen()))
    press(CTRL_U, b'first')
    now = places()
    check('the name of a group finds its agents', now.get('first', 99) < now.get('alpha', 0) < now.get('beta', 0)
          and not {'second', 'gamma', 'delta', 'stray'} & set(now), now)
    press(CTRL_U, b'captain')
    now = places()
    check('"captain" finds the captains', {n for n in now if n in AGENTS + STRAYS} == {'alpha'} and chosen() == 'alpha', now)
    press(CTRL_U, b'alpha beta')   # only the two lines hold both words
    check('with only lines left the list still answers', 'agents> alpha beta' in press(DOWN, UP))
    shown = press(CTRL_S)
    check('and C-s begins no message there', 'agents> ' in shown and 'group> ' not in shown)
    press(CTRL_U, b'gam')
    press(CTRL_U)
    stays('the searches cleared', 'gamma')

    press(DOWN)
    shown = press(CTRL_X, wait=2)
    stays('C-x', 'stray')
    check('the card says it is not', bool(re.search(r'AGENT: +stray · not on the bus, C-x asks it to join', '\n'.join(screen.display))))
    check('it was asked to join under its session name', got('stray') == ['join as stray'] and 'asked stray to join' in shown, got('stray'))
    pid = tmux('display', '-p', '-t', panes['stray'], '#{pane_pid}')
    began = Path(f'/proc/{pid}/stat').read_text().rpartition(')')[2].split()[19]
    hears(aaron='second')
    option('stray', 'agent_bus_name', 'aaron')   # as the register call of the session would
    option('stray', 'agent_bus', f'{pid}:{began}')
    look(8)
    now = places()
    check('joined: the last of the agents, not where its name would put it',
          now.get('gamma', 99) < now.get('aaron', 0) < now.get('line', 0) < now.get('wild', 0), now)
    check('no other row moved', all(now.get(n) == start[n] for n in (*AGENTS, 'wild')), now)
    check('the cursor went with it', chosen() == 'aaron', chosen())
    press(ESC, wait=2)
    popup()
    now = places()
    check('opened again it stands by its name', now.get('second', 99) < now.get('aaron', 0) < now.get('delta', 0), now)

    check('the card says the chosen one is on the bus', bool(re.search(rf'AGENT: +{chosen()} · on the bus, group (first|second)', look(1))), chosen())
    tmux('kill-session', '-t', 'wild')
    shown = look(8)
    now = places()
    check('with none off the bus the line stays and says so',
          now.get('gamma', 99) < now.get('line', 0) and '── not on the bus: none' in shown, now)
    press(DOWN, DOWN, DOWN, DOWN, DOWN, DOWN)
    check('the last agent is the last stop', chosen() == 'gamma' and places() == now, (chosen(), places()))
    click(0, now['line'])
    check('a click on that line leaves the cursor on an agent', chosen() == 'gamma', chosen())
finally:
    tmux('kill-server')
    shutil.rmtree(folder, ignore_errors=True)
sys.exit(f'{len(failed)} failed' if failed else 0)
