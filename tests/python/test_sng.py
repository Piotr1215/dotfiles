"""sng's facts and its reply, against fake agents on a private tmux server."""
import json
import os
import re
import subprocess
import sys
import time
from datetime import datetime, timedelta
from pathlib import Path

import pytest

SNG = Path(__file__).resolve().parents[2] / 'scripts' / '__sng.py'
# An agent's screen: some output, then a prompt that shows what was sent to it.
PROMPT = "printf 'hello\\n❯ %s'; read -r x; echo \"GOT:$x\"; sleep 60"


@pytest.fixture
def bus(tmp_path):
    socket = tmp_path / 's'
    env = {k: v for k, v in os.environ.items() if k not in ('TMUX', 'TMUX_PANE')}
    env.update(SNG_SETTLED=str(tmp_path / 'events'), SNG_WATCHER=str(tmp_path / 'card'), SNG_NOTES=str(tmp_path),
               SNG_PROJECTS=str(tmp_path / 'projects'), SNG_SESSIONS=str(tmp_path / 'sessions'), SNG_ONCE='1', SNG_OLLAMA_SEEN=str(tmp_path / 'ollama'), SNG_KEPT=str(tmp_path / 'kept'), SNG_JOIN_LIB=str(tmp_path / 'join.sh'), FZF_PREVIEW_LINES='20',
               FZF_PREVIEW_COLUMNS='100', AGENTS_PRESENCE_CACHE=str(tmp_path / 'beats'), AGENTS_SESSION_LEDGER=str(tmp_path / 'ledger'),
               MS_TEAM_STATE=str(tmp_path / 'teams'))

    # The two things sng takes from the auto-join's file; test_bus_join.sh in ~/.claude holds the real one to them.
    (tmp_path / 'join.sh').write_text('bus_join_ask() { printf "please join as %s" "$1"; }\nbus_join_exempt() { [[ -n "${REPLY_DRAFTER:-}" ]]; }\n')

    class Bus:
        def tmux(self, *args):
            return subprocess.run(['tmux', '-S', socket, '-f', '/dev/null', *args], env=env, capture_output=True, text=True,
                                  check=True).stdout.strip()

        def hears(self, name, group, ago=0):
            """The bus got a sign of life from NAME in GROUP, AGO seconds ago."""
            with open(tmp_path / 'beats', 'a') as f:
                f.write(f'{name}-1\t{name}\t{group}\there\t{int((time.time() - ago) * 1000)}\n')

        def agent(self, name, script='sleep 60', **options):
            pane = self.tmux('new-session', '-d', '-x', '120', '-y', '30', '-s', f's-{name}', '-P', '-F', '#{pane_id}', 'bash', '-c', script)
            for key, value in {'agent_name': name, **options}.items():
                self.tmux('set', '-p', '-t', pane, f'@{key}', str(value))
            return pane

        def stranger(self, session, script='exec -a claude sleep 60'):
            """A pane that holds a session and never joined the bus."""
            return self.tmux('new-session', '-d', '-x', '120', '-y', '30', '-s', session, '-P', '-F', '#{pane_id}', 'bash', '-c', script)

        def sng(self, *args):
            here = {**env, 'TMUX': f'{socket},0,0'}
            out = subprocess.run([sys.executable, SNG, *args], env=here, capture_output=True, text=True, check=True).stdout
            return re.sub(r'\x1b\[[0-9;]*[mJ]', '', out)

        def shows(self, pane, text):
            for _ in range(40):
                if text in self.tmux('capture-pane', '-p', '-t', pane):
                    return True
                time.sleep(0.05)
            return False

        def settle(self, *events):
            (tmp_path / 'events').write_text('\n'.join(json.dumps(e) for e in events))

    bus = Bus()
    bus.env = env
    bus.tmp, bus.now = tmp_path, int(time.time())
    os.mkfifo(tmp_path / 'pipe')   # tee on it stands for a job at work: it lives and is no sleep
    yield bus
    subprocess.run(['tmux', '-S', socket, 'kill-server'], check=False)


def at(seconds_ago):
    return (datetime.now().astimezone() - timedelta(seconds=seconds_ago)).isoformat()


def test_rows_keep_their_place_by_name_and_say_who_needs_him(bus):
    now = bus.now
    bus.agent('busy', claude_state='working', claude_state_since=now - 700, claude_goal='"Building a thing"')
    bus.agent('asks', claude_state='idle', session_waits=now - 60, agent_human_input=now - 90, claude_goal='junk')
    bus.agent('dialog', claude_state='working', agent_wait=f'permission {now - 7200}')
    bus.agent('answered', claude_state='idle', claude_state_since=now, session_waits=now - 60, agent_human_input=now - 30, claude_goal='resting')
    bus.settle({'name': 'asks', 'kind': 'open', 'piotr': True, 'why': 'an old question', 'at': at(900)},
               {'name': 'asks', 'kind': 'open', 'piotr': True, 'why': 'yes to both?', 'at': at(60)},
               {'name': 'answered', 'kind': 'open', 'piotr': True, 'why': 'stale', 'at': at(60)})
    rows = [' '.join(line.split('\t')[2].split()) for line in bus.sng('rows').splitlines()]
    assert rows[0].startswith('answered') and not rows[0].endswith('!')
    assert rows[1] == 'asks needs you 1m yes to both?'
    assert rows[3] == 'dialog needs you 2h00 a permission question on its screen'
    assert rows[2] == 'busy working 11m Building a thing'
    assert [line.split('\t')[3] for line in bus.sng('rows').splitlines()] == ['', '!', '', '!']
    assert bus.sng('summary').strip() == '4 live, 2 need you, 1 working\ngraphics card N/A'


def test_the_agents_own_note_beats_the_goal_until_he_speaks_again(bus):
    (bus.tmp / 'a.txt').write_text('working | retraining, ends 21:30 | pr=x/y#1\n')
    pane = bus.agent('a', claude_state='working', claude_state_since=bus.now, agent_human_input=bus.now - 60, claude_goal='goal')
    assert re.search(r'TASK: +retraining, ends 21:30 · written 0m ago', bus.sng('card', pane))
    assert 'retraining, ends 21:30' in bus.sng('rows') and 'pr=' not in bus.sng('rows')
    bus.tmux('set', '-p', '-t', pane, '@agent_human_input', str(bus.now + 60))
    assert bus.sng('rows').rstrip().endswith('goal')


def test_the_card_belongs_to_the_agent_whose_child_holds_it(bus):
    pane = bus.agent('trainer', 'sleep 61 & wait', claude_state='idle')
    bus.agent('other', claude_state='idle')
    child = subprocess.run(['pgrep', '-P', bus.tmux('display', '-p', '-t', pane, '#{pane_pid}')], capture_output=True, text=True, check=True).stdout.strip()
    (bus.tmp / 'card').write_text(json.dumps({'gpu': {
        'utilization_percent': 93, 'vram_used_mib': 4096, 'vram_total_mib': 12288,
        'processes': [{'pid': int(child), 'vram_mib': 3072}, {'pid': 1, 'vram_mib': 900}]}}))
    assert 'graphics card 93%, 4.0 of 12 GB: trainer' in bus.sng('summary')
    assert [line.split('\t')[1] for line in bus.sng('rows').splitlines() if 'VRAM 3.0G' in line] == ['trainer']


def test_a_reply_reaches_the_agents_own_prompt(bus):
    pane = bus.agent('a', PROMPT % '')
    assert bus.shows(pane, '❯')
    assert bus.sng('say', pane, "yes to both; don't $(touch x) -t").strip() == 'sent to a'
    assert bus.shows(pane, "GOT:yes to both; don't $(touch x) -t")


@pytest.mark.parametrize('script, options, why', [
    (PROMPT % '', {'agent_wait': 'permission 1'}, 'permission question'),
    (PROMPT % 'half a thought', {}, 'draft'),
    ('echo hello; sleep 60', {}, 'no prompt'),
])
def test_a_reply_never_answers_a_dialog_or_joins_a_draft(bus, script, options, why):
    pane = bus.agent('a', script, **options)
    assert bus.shows(pane, 'hello')
    said = bus.sng('say', pane, 'yes')
    assert said.startswith('not sent') and why in said
    time.sleep(0.4)
    assert 'yes' not in bus.tmux('capture-pane', '-p', '-t', pane)


def test_the_programs_dim_hint_is_no_draft(bus):
    pane = bus.agent('a', PROMPT % '\\033[2mTry "fix the bug"\\033[0m')
    assert bus.shows(pane, 'Try')
    assert bus.sng('say', pane, 'yes').strip() == 'sent to a'


def test_the_screen_drops_an_empty_prompt_box_and_keeps_a_draft(bus):
    box = "r=$(printf '─%.0s' {1..40}); printf 'hello\\n%s\\n❯ %s\\n%s\\nstatus bar\\n' $r '{}' $r; sleep 60"
    empty, draft = bus.agent('a', box.replace('{}', '')), bus.agent('b', box.replace('{}', 'half'))
    assert bus.shows(empty, 'status bar') and bus.shows(draft, 'status bar')
    assert bus.sng('screen', empty).strip() == 'hello'
    assert 'half' in bus.sng('screen', draft)


def line(kind, text, **more):
    return json.dumps({'type': kind, 'timestamp': '2026-12-28T19:41:50.664Z', 'message': {'content': [{'type': 'text', 'text': text}]}, **more})


def test_the_card_has_his_last_words_to_it_and_its_last_to_him(bus):
    folder = bus.tmp / 'projects' / 'p'
    folder.mkdir(parents=True)
    human = {'origin': {'kind': 'human'}}
    (folder / 'old.jsonl').write_text(line('assistant', 'long ago'))
    (folder / 'new.jsonl').write_text('\n'.join([
        line('user', 'an early ask', **human), line('assistant', 'the **answer**'),
        json.dumps({'type': 'attachment', 'attachment': {'prompt': 'and faster please', **human}}),
        line('assistant', 'a helper', isSidechain=True), line('user', '<channel>a peer</channel>', origin={'kind': 'channel'})]))
    os.utime(folder / 'old.jsonl', (1, 1))
    pane = bus.agent('a', agent_resume_handle='old', session_waits=bus.now, claude_state='idle')
    bus.settle({'name': 'a', 'kind': 'open', 'session': 'new', 'piotr': True, 'why': 'merge it?', 'at': at(5)})
    card = bus.sng('card', pane)
    assert re.search(r'STATUS: +needs you', card) and re.search(r'NEEDS: +merge it\?', card)
    assert re.search(r'YOU: +and faster please', card)
    assert re.search(r'SAID: +the answer *\n\d\d:\d\d', card)
    assert not any(x in card for x in ('long ago', 'a helper', 'a peer'))


def test_the_session_file_of_the_running_process_beats_an_old_handle(bus):
    for name in ('projects/p', 'sessions'):
        (bus.tmp / name).mkdir(parents=True)
    (bus.tmp / 'projects/p/stale.jsonl').write_text(line('assistant', 'stale'))
    (bus.tmp / 'projects/p/live.jsonl').write_text(line('assistant', 'live'))
    os.utime(bus.tmp / 'projects/p/live.jsonl', (1, 1))
    pane = bus.agent('a', 'sleep 60 & wait', agent_resume_handle='stale')
    child = subprocess.run(['pgrep', '-P', bus.tmux('display', '-p', '-t', pane, '#{pane_pid}')], capture_output=True, text=True, check=True).stdout.strip()
    (bus.tmp / 'sessions' / f'{child}.json').write_text('{"sessionId": "live"}')
    assert re.search(r'SAID: .*live', bus.sng('card', pane))


def test_an_agent_that_left_a_job_running_is_not_idle(bus):
    (bus.tmp / 'tasks').mkdir()
    job = f"exec tee /dev/null <>{bus.tmp}/pipe >{bus.tmp}/tasks/b1.output"
    bus.agent('quiet', claude_state='idle')
    pane = bus.agent('trainer', f'({job}) & sleep 61', claude_state='idle')
    assert bus.tmux('display', '-p', '-t', pane, '#{pane_pid}')
    rows = {line.split('\t')[1]: line for line in bus.sng('rows').splitlines()}
    assert 'job runs' in rows['trainer'] and 'idle' in rows['quiet']


def test_codex_holds_its_session_file_open(bus):
    def said(role, text):
        return json.dumps({'type': 'response_item', 'timestamp': '2026-12-28T19:41:50Z', 'payload': {'type': 'message', 'role': role, 'content': [{'type': 'text', 'text': text}]}})
    path = bus.tmp / 'rollout-1.jsonl'
    path.write_text('\n'.join([said('user', '<ticket>do it</ticket>'), said('assistant', 'The **work** is done.'), said('user', '<dm> [bob@serval] a peer'), said('user', '# AGENTS.md rules')]))
    pane = bus.agent('a', f'exec 5<{path}; sleep 60 & wait')
    card = bus.sng('card', pane)
    assert re.search(r'YOU: +<ticket>do it', card) and re.search(r'SAID: +The work is done\.', card)
    assert 'The work is done.' in bus.sng('rows')   # it has no goal line, so its words stand in


def test_his_message_to_all_counts_and_shows_who_has_not_answered(bus):
    (bus.tmp / 'projects/p').mkdir(parents=True)
    sent = line('user', '<channel source="agents" kind="broadcast" from_agent="human">\n<bcast> 20:22:47 [human@human-cli] who is there?\n</channel>', origin={'kind': 'channel'})
    (bus.tmp / 'projects/p/quiet.jsonl').write_text('\n'.join([line('assistant', 'earlier'), sent]))
    (bus.tmp / 'projects/p/quick.jsonl').write_text('\n'.join([sent, line('assistant', 'me')]))
    quiet, quick = (bus.sng('card', bus.agent(n, agent_resume_handle=n)) for n in ('quiet', 'quick'))
    assert re.search(r'YOU: +who is there\?\n', quiet) and 'no answer yet' in quiet
    assert re.search(r'YOU: +who is there\?\n', quick) and 'no answer yet' not in quick


def test_a_dot_marks_an_answer_he_has_not_seen(bus):
    (bus.tmp / 'projects/p').mkdir(parents=True)
    ask, peer = line('user', 'why?', origin={'kind': 'human'}), line('user', '<channel>x', origin={'kind': 'channel'})
    for name, entry in (('asked', ask), ('chat', peer), ('seen', ask)):
        (bus.tmp / f'projects/p/{name}.jsonl').write_text('\n'.join([entry, line('assistant', 'because')]))
    panes = {n: bus.agent(n, agent_resume_handle=n, claude_state='idle', claude_state_since=bus.now - 60) for n in ('asked', 'chat', 'seen')}
    bus.tmux('set', '-p', '-t', panes['seen'], '@agent_seen', str(int(bus.now)))
    marked = lambda: [x.split('\t')[1] for x in bus.sng('rows').splitlines() if '●' in x]
    assert marked() == ['asked']
    bus.sng('card', panes['asked'])
    assert marked() == []


def test_the_list_can_be_small_cards(bus):
    bus.agent('a', claude_state='working', claude_goal='a long story ' * 20)
    bus.agent('b', claude_state='idle')
    bus.hears('a', 'team')
    bus.hears('b', 'team')
    group, *cards, line = bus.sng('rows', '60').rstrip('\0').split('\0')
    assert group.split('\t')[2].startswith('── team · 2 ──')
    assert '── not on the bus: none ──' in line   # there with no such session too
    assert len(cards) == 2
    first = cards[0].split('\t')[2].splitlines()
    assert len(first) == 3 and first[0].split()[0] == 'a' and re.search(r'working +\S*$', first[0]) and first[2].endswith('…')
    assert first[0][60:].strip() == 'team' and first[0][60:].startswith(' ' * 60)   # out of sight, for a query
    assert all(len(x) <= 60 for x in first[1:])
    assert len(cards[1].split('\t')[2].splitlines()) == 3   # one height, so no row pushes another


def test_a_long_answer_is_whole_and_its_lists_line_up(bus):
    (bus.tmp / 'projects/p').mkdir(parents=True)
    answer = '\n'.join(['- ' + 'word ' * 30, *(f'line {n}' for n in range(80)), 'the end'])
    (bus.tmp / 'projects/p/s.jsonl').write_text(line('assistant', answer))
    card = bus.sng('card', bus.agent('a', agent_resume_handle='s')).splitlines()
    assert card[-1].endswith('the end')
    first = next(n for n, x in enumerate(card) if '• word' in x)
    assert card[first + 1].index('word') == card[first].index('word') or 'SAID' in card[first]
    assert not any(x.endswith('…') for x in card)


def test_markdown_in_the_answer_is_drawn(bus):
    (bus.tmp / 'projects/p').mkdir(parents=True)
    (bus.tmp / 'projects/p/s.jsonl').write_text(line('assistant', '## Result\n\n| Judge | Score |\n| --- | --- |\n| `same-v1` | **0.975** |\n\none\ntwo'))
    card = bus.sng('card', bus.agent('a', agent_resume_handle='s'))
    assert re.search(r'│ same-v1 +│ 0\.975 +│', card) and '┌' in card
    assert not re.search(r'---|\*\*|`|## ', card)
    assert re.search(r'one *\n +two', card)


def test_a_picture_is_pasted_by_itself_so_the_prompt_can_attach_it(bus):
    pane = bus.agent('a', PROMPT % '')
    assert bus.shows(pane, '❯')
    assert bus.sng('say', pane, 'see /tmp/sng-pictures/101112.png please').strip() == 'sent to a'
    assert bus.shows(pane, 'GOT:see /tmp/sng-pictures/101112.png please')


def test_resources_are_those_of_the_agent_and_all_it_started(bus):
    pane = bus.agent('a', 'bash -c "while :; do :; done" & sleep 60')
    time.sleep(0.5)
    said = re.search(r'RESOURCES: CPU: (\d+)% +VRAM: N/A +RAM: [\d.]+G', bus.sng('card', pane))
    assert said and 0.5 < int(said[1]) * os.cpu_count() / 100 < 1.6   # one busy core


def test_every_card_has_the_same_rows_in_the_same_place(bus):
    (bus.tmp / 'projects/p').mkdir(parents=True)
    (bus.tmp / 'projects/p/s.jsonl').write_text('\n'.join([line('user', 'long ' * 300, origin={'kind': 'human'}), line('assistant', 'ok')]))
    full = bus.agent('full', agent_resume_handle='s', session_waits=bus.now, claude_goal='why ' * 200, claude_label='Bash x')
    cards = [bus.sng('card', p).splitlines() for p in (full, bus.agent('bare'))]
    places = [[(n, x.split(':')[0]) for n, x in enumerate(c) if re.match('[A-Z ]+:', x)] for c in cards]
    assert places[0] == places[1]
    assert [name for _, name in places[0]] == ['AGENT', 'RUNS ON', 'TASK', 'STATUS', 'NEEDS', 'NOW', 'JOB', 'HELPERS', 'RESOURCES', 'FOLDER', 'LINEAR', 'PR', 'YOU', 'SAID']
    kept = re.search(r'~(\d+)', SNG.with_suffix('.sh').read_text().split('card_window=')[1])
    assert places[0][-1] == (int(kept[1]), 'SAID')   # the picker holds the rows above it in place
    assert re.search(r'JOB: +N/A', '\n'.join(cards[1])) and re.search(r'YOU: +N/A', '\n'.join(cards[1]))


def test_the_header_names_runner_helpers_issue_and_pull_request(bus):
    (bus.tmp / 'projects/p/s/subagents').mkdir(parents=True)
    (bus.tmp / 'projects/p/s.jsonl').write_text('\n'.join([
        json.dumps({'type': 'pr-link', 'prNumber': 7, 'prRepository': 'o/r'}),
        json.dumps({'type': 'assistant', 'message': {'model': 'claude-x', 'content': [{'type': 'text', 'text': 'hi'}]}})]))
    for name, kind, old in (('a', 'Explore', 0), ('b', 'Plan', 600)):
        (bus.tmp / f'projects/p/s/subagents/{name}.jsonl').write_text('')
        (bus.tmp / f'projects/p/s/subagents/{name}.meta.json').write_text(json.dumps({'agentType': kind}))
        os.utime(bus.tmp / f'projects/p/s/subagents/{name}.jsonl', (bus.now - old, bus.now - old))
    card = bus.sng('card', bus.agent('devops-12-fix', agent_resume_handle='s', agent_model='"claude · claude-old · gh-admin"'))
    assert re.search(r'RUNS ON: +claude · claude-x · gh-admin', card)
    assert re.search(r'HELPERS: +1 at work: Explore', card)
    assert re.search(r'LINEAR: +DEVOPS-12', card) and re.search(r'PR: +o/r#7', card)


def test_a_job_left_running_is_named_as_the_agent_described_it(bus):
    (bus.tmp / 'tasks').mkdir()
    (bus.tmp / 'projects/p').mkdir(parents=True)
    asked = {'type': 'assistant', 'message': {'content': [{'type': 'tool_use', 'id': 'call', 'name': 'Bash', 'input': {'command': 'train\n--now', 'description': 'Train the judge'}}]}}
    began = {'type': 'user', 'message': {'content': [{'type': 'tool_result', 'tool_use_id': 'call'}]}, 'toolUseResult': {'backgroundTaskId': 'b12345678'}}
    (bus.tmp / 'projects/p/s.jsonl').write_text('\n'.join(json.dumps(x, separators=(',', ':')) for x in (asked, began, asked)))
    script = f'(exec tee /dev/null <>{bus.tmp}/pipe >{bus.tmp}/tasks/b12345678.output) & (exec tee /dev/null <>{bus.tmp}/pipe >{bus.tmp}/tasks/b87654321.output) & sleep 62'
    pane = bus.agent('trainer', script, agent_resume_handle='s', claude_state='working', claude_label='Bash x')
    card = bus.sng('card', pane)
    assert re.search(r'JOB: +\d+m · Train the judge *\n +train --now', card)   # the other is the command it waits for
    bus.tmux('set', '-p', '-t', pane, '@claude_state', 'idle')
    assert re.search(r'JOB: +\d+m · .* · and 1 more', bus.sng('card', pane))


def test_a_command_codex_left_running_is_shown_itself(bus):
    script = "exec -a codex bash -c '/usr/bin/bash -c \"sleep 60; echo end\" & sh -c \"sleep 61; echo server\" & wait'"
    pane = bus.agent('cx', script, claude_state='idle')
    time.sleep(0.3)
    assert re.search(r'JOB: +\d+m · sleep 60; echo end *\n', bus.sng('card', pane))


def test_every_status_has_its_reason_on_the_card(bus):
    (bus.tmp / 'tasks').mkdir()
    task = {'claude_goal': 'the task'}
    panes = {
        ('needs you', 'NEEDS', 'merge it?'): bus.agent('asks', claude_state='idle', session_waits=bus.now, **task),
        ('needs you', 'NEEDS', 'a permission'): bus.agent('dialog', claude_state='working', agent_wait=f'permission {bus.now}', **task),
        ('waits', 'NEEDS', 'the commit of builder'): bus.agent('waiter', claude_state='idle', **task),
        ('working', 'NOW', 'agents: agent_dm'): bus.agent('busy', claude_state='working', claude_label='mcp__agents__agent_dm', **task),
        ('working', 'NOW', 'thinks'): bus.agent('thinker', claude_state='working', **task),
        ('job runs', 'JOB', '0m · it left no description'): bus.agent('trainer', f'(exec tee /dev/null <>{bus.tmp}/pipe >{bus.tmp}/tasks/b1.output) & sleep 61', claude_state='idle', **task),
    }
    bus.settle({'name': 'asks', 'kind': 'open', 'piotr': True, 'why': 'merge it?', 'at': at(0)},
               {'name': 'waiter', 'kind': 'open', 'why': 'the commit of builder', 'at': at(0)})
    for (status, row, reason), pane in panes.items():
        card = bus.sng('card', pane)
        assert re.search(rf'STATUS: +{status}', card) and re.search(rf'{row}: +{re.escape(reason)}', card), card
        assert re.search(r'TASK: +the task', card)
        assert [x for x in ('NEEDS', 'NOW', 'JOB') if not re.search(rf'{x}: +N/A', card)] == [row]


def test_a_goal_cut_for_the_status_bar_is_shown_whole(bus):
    whole = 'Check every row of the list and say which of them is cut ' + 'far ' * 15 + 'too early'
    pane = bus.agent('a', claude_state='idle', claude_goal='"Check every row of..."', claude_goal_full=f'"{whole}"')
    assert re.search(rf'TASK: +{whole[:60]}', bus.sng('card', pane)) and '...' not in bus.sng('rows')
    bus.tmux('set', '-p', '-t', pane, '@claude_goal', 'Something newer...')
    assert re.search(r'TASK: +Something newer', bus.sng('card', pane))


def test_a_job_that_only_sleeps_and_looks_again_is_a_wait(bus):
    (bus.tmp / 'tasks').mkdir()
    out = f'>{bus.tmp}/tasks/b1.output'
    watch = bus.agent('watch', f"(exec bash -c 'until [ -e /nowhere ]; do sleep 30; done' {out}) & read x", claude_state='idle')
    both = bus.agent('both', f"(exec bash -c 'sleep 30 & exec python3 -c \"import time; time.sleep(30)\"' {out}) & read x", claude_state='idle')
    time.sleep(3.5)
    assert re.search(r'STATUS: +waits', card := bus.sng('card', watch)) and re.search(r'NEEDS: +it left no description', card)
    assert re.search(r'STATUS: +job runs', bus.sng('card', both))
    bus.settle({'name': 'watch', 'kind': 'open', 'why': 'the graphics card', 'at': at(0)})
    assert re.search(r'NEEDS: +the graphics card', bus.sng('card', watch))


def test_words_and_a_pull_request_are_found_behind_megabytes_of_tool_output(bus):
    folder = bus.tmp / 'projects' / 'p'
    folder.mkdir(parents=True)
    dump = json.dumps({'type': 'user', 'message': {'content': [{'type': 'tool_result', 'tool_use_id': 't', 'content': 'x' * 700_000}]}})
    link = json.dumps({'type': 'pr-link', 'prRepository': 'o/r', 'prNumber': 7})
    (folder / 's.jsonl').write_text('\n'.join([line('user', 'the ask', origin={'kind': 'human'}), link, dump,
                                              line('assistant', 'the answer'), dump]) + '\n')
    card = bus.sng('card', bus.agent('a', agent_resume_handle='s', claude_state='idle'))
    assert re.search(r'YOU: +the ask', card) and re.search(r'SAID: +the answer', card) and re.search(r'PR: +o/r#7', card)


def test_a_session_file_found_once_is_looked_for_again_when_it_is_gone(bus):
    for name in ('one', 'two'):
        (bus.tmp / 'projects' / name).mkdir(parents=True)
    (bus.tmp / 'projects/one/s.jsonl').write_text(line('assistant', 'first place'))
    pane = bus.agent('a', agent_resume_handle='s', claude_state='idle')
    assert 'first place' in bus.sng('card', pane)
    (bus.tmp / 'projects/one/s.jsonl').unlink()
    (bus.tmp / 'projects/two/s.jsonl').write_text(line('assistant', 'second place'))
    assert 'second place' in bus.sng('card', pane)


def test_rows_write_the_summary_beside_them(bus):
    bus.agent('a', claude_state='working')
    bus.agent('b', claude_state='idle', session_waits=bus.now)
    bus.sng('rows', '50', str(bus.tmp / 'facts'))
    assert (bus.tmp / 'facts').read_text() == bus.sng('summary')


def test_a_session_off_the_bus_stands_after_the_agents_and_counts_for_none(bus):
    bus.agent('zed', claude_state='working')
    pane = bus.stranger('aaa', 'exec -a claude sleep 60')
    bus.tmux('set', '-p', '-t', pane, '@agent_wait', f'x {bus.now}')   # even a question does not make it need him
    time.sleep(0.5)
    bus.hears('zed', 'team')
    rows = bus.sng('rows', '60').split('\0')[1:-1]   # past the line of the group
    assert [r.split('\t')[0].startswith('line') for r in rows] == [False, True, False]   # the line stands between the two kinds
    assert [r.split('\t')[1] for r in rows] == ['zed', '', 'aaa']
    assert '── not on the bus ──' in rows[1] and rows[1].endswith('\t\t\t') and 'aaa' in rows[1]   # a query for aaa finds it too
    assert '○' in rows[2] and 'not on the bus' in rows[2] and rows[2].split('\t')[3:] == ['off', '', ''] and '○' not in rows[0]
    assert [r.split('\t')[1] for r in bus.sng('rows').splitlines()] == ['zed']   # --list and completion: agents only
    assert bus.sng('summary').splitlines()[0] == '1 live, 0 need you, 1 working, 1 not on the bus'
    card = bus.sng('card', pane)
    assert re.search(r'AGENT: +aaa · not on the bus, C-x asks it to join\n', card) and re.search(r'NEEDS: +a permission question', card)
    assert re.search(r'AGENT: +zed · on the bus, group team\n', bus.sng('card', bus.tmux('list-panes', '-t', 's-zed', '-F', '#{pane_id}')))
    assert re.search(r'RUNS ON: +Claude', card)


def test_one_shot_runs_and_reply_drafters_are_not_listed(bus):
    bus.stranger('once', "exec -a claude bash -c 'sleep 60; :' x -p hello")
    bus.stranger('exec', "exec -a codex bash -c 'sleep 60; :' x exec hello")
    bus.stranger('drafter', 'REPLY_DRAFTER=1 exec -a claude sleep 60')
    bus.stranger('shell', 'sleep 60')
    bus.stranger('talks', "exec -a codex bash -c 'sleep 60; :' x resume")
    time.sleep(0.5)
    assert [r.split('\t')[1] for r in bus.sng('rows', '60').split('\0')[:-1]] == ['', 'talks']


def test_it_asks_a_session_to_join_and_leaves_an_agent_alone(bus):
    agent = bus.agent('a', "printf '❯ \\n'; exec cat")
    pane = bus.stranger('new', "printf '❯ \\n'; exec -a claude cat")
    assert bus.shows(pane, '❯') and bus.shows(agent, '❯')
    assert bus.sng('join', agent) == 'a is on the bus already\n'
    assert bus.sng('join', pane) == 'asked new to join\n'
    assert bus.shows(pane, 'please join as new') and 'please join' not in bus.tmux('capture-pane', '-p', '-t', agent)
    # It registers: the hook marks the pane with its process and name, and the row is an agent's.
    pid = bus.tmux('display', '-p', '-t', pane, '#{pane_pid}')
    with open(f'/proc/{pid}/stat') as f:
        start = f.read().rpartition(')')[2].split()[19]
    bus.tmux('set', '-p', '-t', pane, '@agent_bus', f'{pid}:{start}')
    bus.tmux('set', '-p', '-t', pane, '@agent_bus_name', 'joined')
    bus.hears('a', 'team')
    bus.hears('joined', 'team')
    rows = bus.sng('rows', '60').split('\0')[1:-1]
    assert [r.split('\t')[1] for r in rows] == ['a', 'joined', ''] and '○' not in rows[1] and 'not on the bus' not in rows[1]
    assert [r.split('\t')[1] for r in bus.sng('rows').splitlines()] == ['a', 'joined']   # completion: it has a name now
    assert bus.sng('summary').splitlines()[0].startswith('2 live,')
    assert bus.sng('join', pane) == 'joined is on the bus already\n'
    bus.tmux('set', '-p', '-t', pane, '@agent_bus', f'{pid}:1')   # a mark left by a process that is gone
    assert 'not on the bus' in bus.sng('rows', '60').split('\0')[3]


def test_nothing_is_typed_where_a_shell_is_in_front_of_the_session(bus):
    pane = bus.stranger('held', "set -m; exec -a claude sleep 60 & printf '❯ \\n'; read x")
    assert bus.shows(pane, '❯')
    time.sleep(0.5)
    assert bus.sng('join', pane) == 'not sent: typing in that pane does not reach held, Enter goes there\n'
    assert 'please join' not in bus.tmux('capture-pane', '-p', '-t', pane)


def test_no_row_changes_its_place_while_the_list_is_open(bus):
    for name in ('mid', 'abe', 'aaron'):
        bus.hears(name, 'team')
    bus.agent('mid', claude_state='idle')
    late = bus.stranger('zz', 'exec -a claude sleep 60')
    time.sleep(0.5)
    open_list = bus.tmp / 'rows'
    open_list.write_text(bus.sng('rows', '60'))
    bus.env['SNG_ROWS'] = str(open_list)

    def names():   # a refresh: what it gives is what the list shows next
        shown = bus.sng('rows', '60')
        open_list.write_text(shown)
        return [r.split('\t')[1] for r in shown.split('\0')[1:-1]]

    bus.agent('abe', claude_state='idle')
    assert names() == ['mid', 'abe', '', 'zz']   # a new agent goes last, though by name it is first
    pid = bus.tmux('display', '-p', '-t', late, '#{pane_pid}')
    with open(f'/proc/{pid}/stat') as f:
        bus.tmux('set', '-p', '-t', late, '@agent_bus', f"{pid}:{f.read().rpartition(')')[2].split()[19]}")
    bus.tmux('set', '-p', '-t', late, '@agent_bus_name', 'aaron')
    assert names() == ['mid', 'abe', 'aaron', '']   # joined: the end of the agents, the line below it
    open_list.write_text('')   # opened again
    assert names() == ['aaron', 'abe', 'mid', '']


def listed(bus):
    """The list as it reads from the top: a group's line by its label, a row by its name."""
    rows = [r.split('\t') for r in bus.sng('rows', '60').split('\0')[:-1]]
    return [r[1] or re.match('── (.*?) ──', r[2])[1] for r in rows]


def test_agents_stand_under_their_group_as_the_bus_has_it(bus):
    for name, group in {'one': 'zoo', 'two': 'default', 'three': 'zoo', 'lost': ''}.items():
        bus.agent(name, agent_group='a stale tag')
        if group:
            bus.hears(name, 'where it was', ago=5)
            bus.hears(name, group)   # it registered again: the newest counts
    bus.agent('triage')
    bus.hears('triage', 'zoo')   # listed under another name than it has on the bus
    bus.stranger('stray')
    time.sleep(0.5)
    assert listed(bus) == ['default · 1', 'two', 'zoo · 3', 'one', 's-triage', 'three', 'group not known · 1', 'lost', 'not on the bus', 'stray']
    rows = {r.split('\t')[1]: r.split('\t') for r in bus.sng('rows', '60').split('\0')[:-1]}
    assert rows['one'][3:] == ['', 'zoo', ''] and rows['lost'][3:] == ['', '', 'mute'] and rows['stray'][3:] == ['off', '', '']
    ids = [r.split('\t')[0] for r in bus.sng('rows', '60').split('\0')[:-1]]
    assert len(set(ids)) == len(ids)   # fzf finds the cursor's row again by it


@pytest.mark.parametrize('wrote, tag, group', [
    (['old', 'new'], '', 'new'),   # Codex: a row at each register call, no tag
    (['first', 'second'], 'first', 'first'),   # Claude Code went back to a group whose row was there already
    (['only'], 'set by a launcher', 'only'),
    ([], 'set by a launcher', 'group not known'),
])
def test_an_agent_the_bus_does_not_hear_is_placed_by_its_register_calls(bus, wrote, tag, group):
    bus.agent('a', **({'agent_group': tag} if tag else {}))
    bus.hears('a', 'heard too long ago', ago=90)
    (bus.tmp / 'ledger').write_text(''.join(f's-a\ta\t{g}\ta-1\n' for g in wrote) + 'elsewhere\ta\tother\ta-1\ns-a\thelper\tother\th-1\n')
    assert listed(bus)[0] == f'{group} · 1'
    assert bus.sng('rows', '60').split('\0')[1].endswith('\tmute')


def test_no_group_changes_its_place_while_the_list_is_open(bus):
    bus.agent('a')
    bus.agent('b')
    bus.agent('c')
    for name, group in {'a': 'mid', 'b': 'zoo', 'c': 'zoo'}.items():
        bus.hears(name, group)
    open_list = bus.tmp / 'rows'
    open_list.write_text(bus.sng('rows', '60'))
    bus.env['SNG_ROWS'] = str(open_list)
    bus.agent('d')
    bus.hears('d', 'abc')
    bus.hears('b', 'mid', ago=-1)   # b changes its group
    assert listed(bus) == ['mid · 2', 'a', 'b', 'zoo · 1', 'c', 'abc · 1', 'd', 'not on the bus: none']
    open_list.write_text('%1\ta\tshown\t\0')   # left open from before rows had a group
    assert listed(bus)[0] == 'abc · 1'


def test_the_number_of_a_group_stays_in_sight_in_a_narrow_list(bus):
    bus.agent('a')
    bus.hears('a', 'a-group-with-a-very-long-name')
    line = bus.sng('rows', '26').split('\0')[0].split('\t')[2]
    assert line[:26] == '── a-group-with-a-v… · 1 ─' and 'a-group-with-a-very-long-name' in line[50:]


def test_the_captain_of_a_team_stands_first_and_says_so(bus):
    def plan(team, *members):
        (bus.tmp / 'teams' / team).mkdir(parents=True)
        (bus.tmp / 'teams' / team / 'plan.json').write_text(json.dumps({'team': team, 'members': [{'name': n, 'role': r} for n, r in members]}))

    plan('crew', ('zed', 'architect'), ('abe', 'tester'))
    plan('old', ('gone', 'captain'))   # finished; somebody else uses the name of its group now
    plan('boats', ('boss', 'captain'))
    panes = {name: bus.agent(name, claude_state='idle', claude_goal='sailing') for name in ('abe', 'zed', 'new', 'gone', 'boss', 'plain')}
    for name, group in {'abe': 'crew', 'zed': 'crew', 'new': 'old', 'gone': 'aft', 'boss': 'boats', 'plain': 'aft'}.items():
        bus.hears(name, group)   # "gone" is in no team now, whatever an old plan says
    assert listed(bus) == ['boats · 1', 'boss', 'crew · 2', 'zed', 'abe', 'aft · 2', 'gone', 'plain', 'old · 1', 'new', 'not on the bus: none']
    rows = {r.split('\t')[1]: [x.split() for x in r.split('\t')[2].splitlines()] for r in bus.sng('rows', '60').split('\0')[:-1]}
    assert rows['zed'][0][:3] == ['CAPTAIN', 'zed', 'idle'] and rows['zed'][1] == ['architect', '·', 'sailing']
    assert rows['abe'][0][:2] == ['abe', 'idle'] and rows['abe'][1] == ['tester', '·', 'sailing']
    assert rows['boss'][0][0] == 'CAPTAIN' and rows['boss'][1] == ['sailing']   # the word once
    assert not any('CAPTAIN' in word for name in ('abe', 'new', 'gone', 'plain') for line in rows[name] for word in line)
    cards = {name: bus.sng('card', pane) for name, pane in panes.items()}
    assert re.search(r'AGENT: +zed · CAPTAIN · architect · on the bus, group crew\n', cards['zed'])
    assert re.search(r'AGENT: +abe · tester · on the bus, group crew\n', cards['abe'])
    assert re.search(r'AGENT: +gone · on the bus, group aft\n', cards['gone'])
    (bus.tmp / 'teams/crew/plan.json').write_text('{"team": "cr')   # being written
    assert listed(bus)[5:8] == ['crew · 2', 'abe', 'zed']


def test_his_words_go_to_the_captains_alone_and_each_reads_who_else_got_them(bus):
    def crew(team, *names):
        (bus.tmp / 'teams' / team).mkdir(parents=True, exist_ok=True)
        (bus.tmp / 'teams' / team / 'plan.json').write_text(json.dumps({'team': team, 'members': [{'name': n, 'role': 'x'} for n in names]}))
        for name in names:
            bus.agent(name)
            bus.hears(name, team)

    def press(key, prompt, *args):
        """What fzf is told to do, and the line that then stands above the keys."""
        env = {**bus.env, 'TMUX': f"{bus.tmp / 's'},0,0", 'FZF_PROMPT': prompt, 'FZF_COLUMNS': '200', 'SNG_ROWS': str(bus.tmp / 'rows'),
               'SNA_SND': str(bus.tmp / 'snd')}
        out = subprocess.run(['bash', SNG.with_suffix('.sh'), '--key', key, *args], env=env, capture_output=True, text=True, check=True).stdout
        said = bus.tmp / 'rows.said'
        return out, said.read_text().strip() if said.exists() else ''

    def sent():
        log = bus.tmp / 'sent'
        lines = log.read_text().splitlines() if log.exists() else []
        log.unlink(missing_ok=True)
        return lines

    (bus.tmp / 'snd').write_text('#!/bin/bash\n[[ "$3" != "$(cat "$0.refuse" 2>/dev/null)" ]] || exit 2\necho "$SND_FROM $*" >>"${0%snd}sent"\n')
    (bus.tmp / 'snd').chmod(0o755)
    crew('boats', 'boss', 'mate')
    bus.agent('plain')
    bus.hears('plain', 'aft')
    (bus.tmp / 'rows').write_text(bus.sng('rows', '60'))

    # One captain: no word about others. C-s goes group, captains, all and back.
    out, said = press('tell', '  agents> ', '%1', 'plain', 'aft')
    assert 'change-prompt(   group> )' in out and '1 agent in aft' in said
    out, said = press('tell', '   group> ', '%1', 'plain', 'aft')
    assert 'change-prompt(captains> )' in out and said.startswith('Enter:send to 1 captain ') and said.endswith('(boats)')
    out, said = press('tell', 'captains> ', '%1', 'plain', 'aft')
    assert 'change-prompt(  to all> )' in out and 'all 3 agents' in said
    assert 'change-prompt(   group> )' in press('tell', '  to all> ', '%1', 'plain', 'aft')[0]
    press('tell', '   group> ', '%1', 'plain', 'aft')
    assert press('enter', 'captains> ', '%1', 'plain', 'how far?')[1] == 'sent to 1 of 1 captain'
    assert sent() == ['human --human -t boss how far?']

    # Another team starts while he writes: nothing goes out until he has seen that.
    crew('crew', 'zed', 'abe')
    out, said = press('enter', 'captains> ', '%1', 'plain', 'one joint update')
    assert 'clear-query' not in out and said.startswith('not sent, the captains have changed. Enter:send to 2 captains') and not sent()
    out, said = press('enter', 'captains> ', '%1', 'plain', 'one joint update')
    assert 'clear-query' in out and 'change-prompt(  agents> )' in out and said == 'sent to 2 of 2 captains'
    first, second = sent()
    assert first.startswith('human --human -t boss one joint update (') and second.startswith('human --human -t zed one joint update (')
    assert all('2 captains: boss, zed. If he' in x for x in (first, second))

    (bus.tmp / 'snd.refuse').write_text('zed')
    assert press('enter', 'captains> ', '%1', 'plain', 'again')[1] == 'sent to 1 of 2 captains, not to zed'
    assert len(sent()) == 1

    # One the bus does not hear is named, and with none left C-s goes on to all.
    (bus.tmp / 'beats').write_text('')
    bus.hears('boss', 'boats')
    bus.hears('plain', 'aft')
    (bus.tmp / 'ledger').write_text('s-zed\tzed\tcrew\tz-1\n')
    assert press('tell', '   group> ', '%1', 'plain', 'aft')[1].endswith('(boats), without zed (not heard on the bus)')
    (bus.tmp / 'beats').write_text('')
    bus.hears('plain', 'aft')
    assert 'change-prompt(  to all> )' in press('tell', '   group> ', '%1', 'plain', 'aft')[0]
