#!/usr/bin/env python3
"""The executive summary of every team at work, on one screen.

Piotr, 2 Jan 2027: "some kind of single-pane-of-glass experience where I can clearly see some details from each
team lead", "like executive summary from each team lead", "to a CEO or SLT member": "what's done, what's in flight,
what's planned and what are blockers or decisions I need to make", without "too deep tactical details".

First come the decisions of all teams in one list, since those wait for him, then a few lines per team, the worst first.
A team whose session has ended stays below them for a day, and for a week while its decision is open: the work is over
then, but what it left for him is not.

    __ms_brief.py                      show it; C-e in sng. With a pane id it marks the team of that agent
    __ms_brief.py write --team T ...   a captain hands in its summary, which replaces the one before
    __ms_brief.py ask [--human]        ask every captain for a fresh one over the bus; C-f in sng

A captain writes, and code only holds the form: one status, short fields, each of them answered. What code knows
by itself stands beside the words: how old they are, what the agents do now, and a question that waits for him, so
an old summary never looks like news. A summary from before the team's session started belongs to an earlier team
of that name and is not shown.

Each is in ~/.local/state/ms-team/<team>/executive.json. Exit: 0 fine, 1 nobody to ask, 2 a summary that breaks the form.
"""
import argparse
import importlib
import json
import os
import subprocess
import sys
import textwrap
import time

sng = importlib.import_module('__sng')
SND = os.environ.get('SNA_SND') or f'{sng.HOME}/.claude/scripts/snd'
STATUS = {'blocked': '1;38;5;203', 'at-risk': '1;38;5;215', 'on-track': '1;32', 'done': '1;36'}   # the worst first
NONE = {'', 'none', 'none.', 'no', 'n/a', 'nothing'}
# What each field answers, and its most letters: one line on his screen, two for a decision.
FIELDS = {
    'headline': (120, 'where it stands and what that means for him, in one sentence'),
    'done': (110, 'a result he can use now; up to 3 times, or none'),
    'flight': (110, 'what is in flight'),
    'planned': (110, 'what comes after that, and when he can expect the end result'),
    'blocker': (110, 'what stops or threatens it, and what you do about it; or none'),
    'decision': (220, 'what only he can decide, with your recommendation; or none'),
}
OLD = 30 * 60
DAY = 24 * 3600
MARK = '\x1b[38;5;161m▌\x1b[0m'   # as fzf marks the row under the cursor
SIDE = 12


def form(team='<your team>'):
    """How a captain hands in a summary. ms team puts it into a new captain's orders, and request() sends it to one at work."""
    me = os.path.realpath(__file__).replace(sng.HOME, '~', 1)
    return (f"`{me} write --team {team} --status {'|'.join(STATUS)} {' '.join(f"--{name} '...'" for name in FIELDS)}`. " +
            ' '.join(f'{name}: {about}.' for name, (_, about) in FIELDS.items()) +
            ' Write it for a CEO who reads it in ten seconds and knows nothing of the work inside: results and what they mean, in plain '
            'words, no names of agents, files, commands or commits. Only what is checked counts as done; say what is not proven. '
            'Hand in a new one by yourself when the status changes, a result is there, or you need his decision.')


def request():
    return (f"Piotr wants your team's executive summary on his overview of all teams. Hand it in with {form()} "
            'Then carry on with your work, he needs no answer here.')


def path(team):
    return f'{sng.TEAMS}/{os.path.basename(team)}/executive.json'


def write(args):
    wrong = []
    if not sng.team(args.team):
        wrong.append(f'there is no team "{args.team}"; --team takes the name of your group on the bus')
    fields = {name: ' '.join((getattr(args, name) or '').split()) for name in FIELDS if name != 'done'}
    fields['done'] = [' '.join(x.split()) for x in args.done if x.strip().lower() not in NONE]
    for name, (most, about) in FIELDS.items():
        said = fields[name]
        if name == 'done':
            if len(said) > 3:
                wrong.append(f'--done: {len(said)} results, he reads at most 3')
        elif not said:
            wrong.append(f'--{name} is missing: {about}')
        wrong += [f'--{name}: {len(x)} letters, at most {most}' for x in (said if name == 'done' else [said]) if len(x) > most]
    if args.status == 'blocked' and fields['blocker'].lower() in NONE and fields['decision'].lower() in NONE:
        wrong.append('blocked by what? Say it in --blocker or --decision')
    if wrong:
        print('not taken:\n  ' + '\n  '.join(wrong), file=sys.stderr)
        return 2
    new = f'{path(args.team)}.{os.getpid()}'
    with open(new, 'w') as f:
        json.dump({'team': args.team, 'at': time.time(), 'status': args.status, **fields}, f, ensure_ascii=False, indent=1)
    os.replace(new, path(args.team))
    print('on his overview')
    return 0


def ask(args):
    sent, missed = 0, []
    for name, team, heard, _ in sng.leaders():
        mine = heard and subprocess.run([SND, *(['--human'] if args.human else []), '-t', name, request()], capture_output=True, check=False,
                                        env={**os.environ, **({'SND_FROM': 'human'} if args.human else {})}).returncode == 0
        sent += mine
        if mine:
            with open(f'{path(team)}.asked', 'w'):   # its time tells the screen that one is on the way
                pass
        missed += [] if mine else [name]
    print(f"asked {sent} captain{'' if sent == 1 else 's'} for a summary" + (f", could not reach {', '.join(missed)}" if missed else '')
          if sent or missed else 'no team is at work')
    return 0 if sent else 1


def brief(team, began):
    try:
        with open(path(team)) as f:
            said = json.load(f)
        return said if said['at'] >= began and said['status'] in STATUS else None
    except (OSError, ValueError, LookupError, TypeError):
        return None


def goal(team):
    try:
        with open(f'{sng.TEAMS}/{os.path.basename(team)}/plan.json') as f:
            return json.load(f)['goal']
    except (OSError, ValueError, LookupError, TypeError):
        return 'not known'


def asked(team):
    try:
        return os.path.getmtime(f'{path(team)}.asked')
    except OSError:
        return 0


def ended(live, now):
    """The last summaries of teams that are no longer at work, newest first."""
    found = []
    for team in sorted(os.listdir(sng.TEAMS)) if os.path.isdir(sng.TEAMS) else []:
        said = None if team in live else brief(team, 0)
        if said and now - said['at'] < (7 * DAY if said['decision'].lower() not in NONE else DAY):
            found.append((team, said))
    return sorted(found, key=lambda x: -x[1]['at'])


def show(args):
    full = int(os.environ.get('FZF_PREVIEW_COLUMNS') or os.environ.get('COLUMNS') or 110) - 1
    wide, now = min(full, 134) - SIDE, time.time()
    events, teams, decisions = sng.settled(), [], []
    began = dict(x.split('\t') for x in sng.tmux('list-sessions', '-F', '#{session_name}\t#{session_created}').splitlines())
    for _, team, _, panes in sng.leaders():
        states = [(p, *sng.describe(p, sng.filed(events, p))) for p in panes]
        since = sng.number(began.get(next(p for p in panes if p['captain'])['session_name']))
        said = brief(team, since)
        waits = [said['decision']] if said and said['decision'].lower() not in NONE else []
        for p, state, _, text in states:
            # Without a recorded question all there is to show is the agent's goal, which would read as the question.
            # From a captain who wrote down what he has to decide, it is that decision once more.
            recorded = ' '.join(text.split()) if text and text != sng.task_of(p) else ''
            if state == 'needs you' and (recorded or not (waits and p['captain'])):
                waits.append(f"{'its captain' if p['captain'] else p['name']} waits for your answer: {recorded or 'C-l shows its screen'}")
        decisions += [(team, x) for x in waits]
        working = f"{len(states)} agent{'' if len(states) == 1 else 's'}, {sum(s in ('working', 'job runs') for _, s, _, _ in states)} working"
        here = args.pane in [p['pane_id'] for p in panes]
        teams.append((list(STATUS).index(said['status']) if said else len(STATUS), team, said, working, here, asked(team) if asked(team) > since else 0))
    past = ended({x[1] for x in teams}, now)
    decisions += [(f"{team}, ended, asked {sng.age(said['at'], now)} ago", said['decision']) for team, said in past if said['decision'].lower() not in NONE]
    if not teams and not past:
        print('No team is at work. F4 starts one.')
        return 0
    teams.sort(key=lambda x: x[:2])

    def put(label, text, colour='0', label_colour='1;34', most=3):
        lines = textwrap.wrap(text, wide, max_lines=most, placeholder=' …')
        for n, line in enumerate(lines or ['']):
            print(f"\x1b[{label_colour}m{label if n == 0 else '':<{SIDE}}\x1b[0m\x1b[{colour}m{line}\x1b[0m")

    def left(said):
        for label, field, colours in (('IN FLIGHT', 'flight', ()), ('PLANNED', 'planned', ()), ('BLOCKER', 'blocker', ('38;5;203', '1;38;5;203'))):
            if said[field].lower() not in NONE:
                put(label, said[field], *colours)

    print('\x1b[1;38;5;16;48;5;215m NEEDS YOU \x1b[0m' if decisions else '\x1b[1;32mNothing needs you.\x1b[0m')
    for team, text in decisions:
        put('', f'{team}: {text}', '1')
    for _, team, said, working, here, wanted in teams:
        word = f"\x1b[{STATUS[said['status']]}m{said['status'].replace('-', ' ').upper()}\x1b[0m" if said else '\x1b[38;5;248mNO SUMMARY YET\x1b[0m'
        facts = []
        if said:
            late = now - said['at'] > OLD and said['status'] != 'done'
            facts.append(f"\x1b[{'38;5;215' if late else '38;5;248'}mwritten {sng.age(said['at'], now)} ago\x1b[0m")
        if wanted > (said['at'] if said else 0):
            facts.append(f'\x1b[38;5;215mnew one asked for {sng.age(wanted, now)} ago\x1b[0m')
        facts.append(f'\x1b[38;5;248m{working}\x1b[0m')
        print(f"\n\x1b[2m{'─' * full}\x1b[0m\n{MARK if here else ''}\x1b[1m{team}\x1b[0m  {word}  " + '  '.join(facts))
        if not said:
            put('GOAL', goal(team), '38;5;248', most=2)
            continue
        put('', said['headline'], '1')
        for n, result in enumerate(said['done'] or ['nothing yet']):
            put('' if n else 'DONE', result)
        left(said)
    for team, said in past:
        print(f"\n\x1b[2m{'─' * full}\x1b[0m\n\x1b[1m{team}\x1b[0m  \x1b[38;5;248mENDED  was {said['status'].replace('-', ' ')}, written {sng.age(said['at'], now)} ago\x1b[0m")
        put('', said['headline'])
        left({**said, 'flight': 'none'})   # nobody is at it any more
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.set_defaults(run=show, pane='')
    commands = parser.add_subparsers()
    one = commands.add_parser('show')
    one.add_argument('pane', nargs='?', default='')
    one.set_defaults(run=show)
    one = commands.add_parser('ask')
    one.add_argument('--human', action='store_true', help='Piotr himself asks, as with the key in sng')
    one.set_defaults(run=ask)
    one = commands.add_parser('write')
    one.add_argument('--team', required=True)
    one.add_argument('--status', required=True, choices=list(STATUS))
    for name, (most, about) in FIELDS.items():
        one.add_argument(f'--{name}', help=f'{about} (at most {most} letters)', **({'action': 'append', 'default': []} if name == 'done' else {}))
    one.set_defaults(run=write)
    args = parser.parse_args()
    return args.run(args)


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (BrokenPipeError, KeyboardInterrupt):
        os._exit(0)
