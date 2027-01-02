"""The executive summaries of the teams, against fake agents on a private tmux server."""
import json
import os
import re
import subprocess
import sys
import time

import pytest
from test_sng import SNG, bus  # noqa: F401  the fixture

BRIEF = SNG.with_name('__ms_brief.py')
GOOD = {'status': 'on-track', 'headline': 'You can open the shop on Monday.', 'done': 'The shelves stand', 'flight': 'Painting',
        'planned': 'Opening, Monday', 'blocker': 'none', 'decision': 'none'}


@pytest.fixture
def teams(bus):  # noqa: F811
    (bus.tmp / 'snd').write_text('#!/bin/bash\necho "$SND_FROM $*" >>"${0%snd}sent"\n')
    (bus.tmp / 'snd').chmod(0o755)
    bus.env.update(SNA_SND=str(bus.tmp / 'snd'), COLUMNS='120', SNG_ROWS=str(bus.tmp / 'rows'), FZF_COLUMNS='200')
    bus.env.pop('FZF_PREVIEW_COLUMNS')

    def crew(team, *names, **options):
        (bus.tmp / 'teams' / team).mkdir(parents=True)
        (bus.tmp / 'teams' / team / 'plan.json').write_text(json.dumps({'team': team, 'goal': f'{team} sails', 'members': [{'name': n} for n in names]}))
        for name in names:
            bus.hears(name, team)
        return [bus.agent(name, claude_state='working', **options) for name in names]

    def run(*args, program=(sys.executable, BRIEF), **env):
        here = {**bus.env, 'TMUX': f"{bus.tmp / 's'},0,0", **env}
        done = subprocess.run([*program, *args], env=here, capture_output=True, text=True, check=False)
        return done.returncode, re.sub(r'\x1b\[[0-9;]*m', '', done.stdout), done.stderr

    def write(team, **fields):
        return run('write', '--team', team, *(x for k, v in {**GOOD, **fields}.items() for one in ([v] if isinstance(v, str) else v) for x in (f'--{k}', one)))

    bus.crew, bus.run, bus.write = crew, run, write
    return bus


def test_what_waits_for_him_stands_first_and_the_worst_team_next(teams):
    teams.crew('boats', 'boss', 'mate')
    teams.crew('crew', 'zed')
    pane, = teams.crew('dock', 'dora')
    teams.crew('empty', 'eve')
    assert teams.write('boats')[0] == 0
    assert teams.write('crew', status='blocked', blocker='No paint left', done=['Roof', 'Door'], decision='Buy paint or wait? I would buy it.')[0] == 0
    assert teams.write('dock', status='at-risk', blocker='Rain')[0] == 0
    code, screen, _ = teams.run('show', pane)
    lines = [x.strip() for x in screen.splitlines()]
    assert code == 0 and lines[:2] == ['NEEDS YOU', 'crew: Buy paint or wait? I would buy it.']
    heads = [x for x in lines if re.search(r' agents?, ', x)]
    assert [x.split('  ')[:2] for x in heads] == [['crew', 'BLOCKED'], ['▌dock', 'AT RISK'], ['boats', 'ON TRACK'], ['empty', 'NO SUMMARY YET']]
    assert '2 agents, 2 working' in heads[2] and 'written 0m ago' in heads[0]
    assert re.search(r'DONE +Roof\n +Door\nIN FLIGHT +Painting\nPLANNED +Opening, Monday\nBLOCKER +No paint left\n', screen)
    assert re.search(r'GOAL +empty sails', screen) and screen.count('BLOCKER') == 2   # none is no line


def test_a_question_on_an_agents_screen_waits_for_him_without_any_summary(teams):
    teams.crew('boats', 'boss', agent_wait=f'permission {teams.now}')
    teams.crew('crew', 'zed')
    teams.agent('abe', session_waits=teams.now, claude_goal='Paint the roof')
    teams.hears('abe', 'crew')
    assert [x.strip() for x in teams.run()[1].splitlines()[:3]] == [
        'NEEDS YOU', 'boats: its captain waits for your answer: a permission question on its screen',
        'crew: abe waits for your answer: C-l shows its screen']   # his goal is not the question


@pytest.mark.parametrize('fields, why', [
    ({'headline': 'x' * 121}, '--headline: 121 letters, at most 120'),
    ({'done': ['a', 'b', 'c', 'd']}, '--done: 4 results, he reads at most 3'),
    ({'flight': ' '}, '--flight is missing: what is in flight'),
    ({'status': 'blocked'}, 'blocked by what?'),
    ({'team': 'nobody'}, 'there is no team "nobody"'),
])
def test_a_summary_that_breaks_the_form_is_refused_and_the_last_one_stays(teams, fields, why):
    teams.crew('boats', 'boss')
    teams.write('boats')
    code, _, err = teams.write(fields.pop('team', 'boats'), **fields)
    assert code == 2 and why in err
    assert 'You can open the shop on Monday.' in teams.run()[1]


def test_an_old_summary_says_so_and_one_of_an_earlier_team_is_gone(teams):
    teams.crew('boats', 'boss')
    teams.write('boats')
    file = teams.tmp / 'teams/boats/executive.json'
    said = json.loads(file.read_text())
    file.write_text(json.dumps({**said, 'at': time.time() - 3600}))   # before this session began
    assert 'NO SUMMARY YET' in teams.run()[1]
    file.write_text('{"team": ')
    assert 'NO SUMMARY YET' in teams.run()[1]


def test_his_keys_open_the_summaries_and_ask_each_captain(teams):
    teams.crew('boats', 'boss', 'mate')
    teams.crew('crew', 'zed')
    (teams.tmp / 'rows').write_text(teams.sng('rows', '60'))
    keys = ('bash', SNG.with_suffix('.sh'), '--key')
    assert re.search(r'change-preview:\S+__ms_brief\.py show \{1\}$', teams.run('briefs', program=keys)[1].strip())
    assert 'card {1}' in teams.run('briefs', program=keys, FZF_PREVIEW_LABEL=' teams ')[1]
    assert teams.run('fresh', program=keys, FZF_PROMPT='   reply> ')[1] == ''   # an f in a message is no order
    assert not (teams.tmp / 'sent').exists()
    teams.run('fresh', program=keys, FZF_PROMPT='  agents> ')
    assert (teams.tmp / 'rows.said').read_text().strip() == 'asked 2 captains for a summary'
    sent = (teams.tmp / 'sent').read_text().splitlines()
    assert [x.split()[:4] for x in sent] == [['human', '--human', '-t', 'boss'], ['human', '--human', '-t', 'zed']]
    assert all(f'--{field} ' in sent[0] for field in GOOD)
    assert teams.run()[1].count('new one asked for 0m ago') == 2
    teams.write('boats')
    assert teams.run()[1].count('new one asked for 0m ago') == 1   # it came


def test_it_says_when_no_team_is_at_work(teams):
    teams.agent('plain')
    assert teams.run()[:2] == (0, 'No team is at work. F4 starts one.\n') and teams.run('ask')[0] == 1
    assert os.access(BRIEF, os.X_OK)


def test_a_captain_who_wrote_the_decision_down_is_not_listed_again_for_waiting(teams):
    teams.crew('boats', 'boss', session_waits=teams.now, claude_goal='Sail')
    assert 'waits for your answer' in teams.run()[1]
    teams.write('boats', decision='Sail on Monday? I would.')
    screen = teams.run()[1]
    assert 'boats: Sail on Monday? I would.' in screen and 'waits for your answer' not in screen


def test_what_an_ended_team_left_for_him_stays(teams):
    pane, = teams.crew('boats', 'boss')
    quiet, = teams.crew('crew', 'zed')
    teams.crew('dock', 'dora')
    teams.write('boats', status='blocked', decision='Sail on Monday? I would.', flight='Rigging')
    teams.write('crew', headline='The roof is on.')
    for gone in (pane, quiet):
        teams.tmux('kill-pane', '-t', gone)
    screen = teams.run()[1]
    lines = [x.strip() for x in screen.splitlines()]
    assert lines[:2] == ['NEEDS YOU', 'boats, ended, asked 0m ago: Sail on Monday? I would.']
    assert [x.split('  ')[:2] for x in lines if re.search(r' agents?, |ENDED', x)] == [['dock', 'NO SUMMARY YET'], ['crew', 'ENDED'], ['boats', 'ENDED']]
    assert 'was blocked' in screen and 'Rigging' not in screen and 'The roof is on.' in screen

    def aged(team, days):
        file = teams.tmp / 'teams' / team / 'executive.json'
        file.write_text(json.dumps({**json.loads(file.read_text()), 'at': time.time() - days * 86400}))
    aged('boats', 2)
    aged('crew', 2)
    screen = teams.run()[1]
    assert 'Sail on Monday?' in screen and 'The roof is on.' not in screen   # an open decision outlives the day
    aged('boats', 8)
    assert 'Sail on Monday?' not in teams.run()[1]
