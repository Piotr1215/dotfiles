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
LABELS = ('AGENT', 'RUNS ON', 'TASK', 'STATUS', 'NEEDS', 'NOW', 'JOB', 'HELPERS', 'RESOURCES', 'FOLDER', 'LINEAR', 'PR', 'YOU', 'SAID')
FOOTER = ('Enter:go', 'Esc:back', 'graphics card')
CTRL_G, TAB, ENTER, CTRL_L, CTRL_R, CTRL_S, CTRL_U, CTRL_Y, ESC = (bytes([n]) for n in (7, 9, 13, 12, 18, 19, 21, 25, 27))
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
        found.update({n: y for n in AGENTS if re.search(rf'^ *│.{{1,5}}{n} {{6,}}', line)})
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
    check(f'nothing moved: {what}', now == start and len(now) == len(AGENTS + LABELS + FOOTER),
          {n: (start.get(n), now.get(n)) for n in {**start, **now} if start.get(n) != now.get(n)})
    check(f'still on {agent}: {what}', chosen() == agent, chosen())


# A long answer to scroll in, and a stand-in for the program that tells every agent.
(folder / 'p/x').mkdir(parents=True)
answer = '\n'.join(f'- point {n}' for n in range(90))
(folder / 'p/x/long.jsonl').write_text(json.dumps({'type': 'assistant', 'message': {'content': [{'type': 'text', 'text': answer}]}}))
(folder / 'sna').write_text(f'#!/bin/sh\nprintf "%s|" "$@" >{folder}/told\n')
(folder / 'sna').chmod(0o755)

child, terminal = pty.fork()
if child == 0:
    for name in ('TMUX', 'TMUX_PANE', 'CLAUDECODE', 'DISPLAY'):
        os.environ.pop(name, None)
    os.environ.update(TERM='xterm-256color', TMPDIR=str(folder), SNG_SNA=str(folder / 'sna'), SNG_PROJECTS=str(folder / 'p'),
                      SNG_SESSIONS=str(folder / 'none'), SNG_KEPT=str(folder / 'kept'))
    os.execvp('tmux', ['tmux', '-S', socket, '-f', '/dev/null', 'new-session', '-s', 'home', 'cat'])

try:
    fcntl.ioctl(terminal, termios.TIOCSWINSZ, struct.pack('HHHH', 58, 240, 0, 0))
    look(1)
    prompt = "bash -c 'while :; do printf \"❯ \"; read -r x; echo GOT:$x; done'"
    panes = {n: tmux('new-session', '-d', '-s', f's-{n}', '-P', '-F', '#{pane_id}', prompt) for n in AGENTS}
    for agent in AGENTS:
        option(agent, 'agent_name', agent)
    option('alpha', 'agent_resume_handle', 'long')
    client = tmux('list-clients', '-F', '#{client_tty}')
    subprocess.Popen(['tmux', '-S', socket, 'display-popup', '-E', '-h', '95%', '-w', '95%', '-c', client, str(SNG)])
    look(3)
    start = places()
    stays('the start', 'alpha')

    press(DOWN)
    stays('one down', 'beta')
    press(CTRL_R)
    stays('C-r', 'beta')
    press(b'hello', ENTER, wait=2)
    stays('a reply', 'beta')
    check('beta got the reply', got('beta') == ['hello'], got('beta'))
    look(7)
    stays('two refreshes', 'beta')
    for what, keys in {'Esc from a reply': (CTRL_R, b'x', ESC), 'Esc from a message to all': (CTRL_S, b'x', ESC), 'C-y': (CTRL_Y,),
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

    press(CTRL_S, b'which of you?')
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
finally:
    tmux('kill-server')
    shutil.rmtree(folder, ignore_errors=True)
sys.exit(f'{len(failed)} failed' if failed else 0)
