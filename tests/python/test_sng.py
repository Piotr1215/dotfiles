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
               SNG_PROJECTS=str(tmp_path / 'projects'), SNG_SESSIONS=str(tmp_path / 'sessions'), SNG_ONCE='1', FZF_PREVIEW_LINES='20',
               FZF_PREVIEW_COLUMNS='100')

    class Bus:
        def tmux(self, *args):
            return subprocess.run(['tmux', '-S', socket, '-f', '/dev/null', *args], env=env, capture_output=True, text=True,
                                  check=True).stdout.strip()

        def agent(self, name, script='sleep 60', **options):
            pane = self.tmux('new-session', '-d', '-x', '120', '-y', '30', '-s', f's-{name}', '-P', '-F', '#{pane_id}', 'bash', '-c', script)
            for key, value in {'agent_name': name, **options}.items():
                self.tmux('set', '-p', '-t', pane, f'@{key}', str(value))
            return pane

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
    bus.tmp, bus.now = tmp_path, int(time.time())
    yield bus
    subprocess.run(['tmux', '-S', socket, 'kill-server'], check=False)


def at(seconds_ago):
    return (datetime.now().astimezone() - timedelta(seconds=seconds_ago)).isoformat()


def test_agents_that_need_him_come_first_with_their_question(bus):
    now = bus.now
    bus.agent('busy', claude_state='working', claude_state_since=now - 700, claude_goal='"Building a thing"')
    bus.agent('asks', claude_state='idle', session_waits=now - 60, agent_human_input=now - 90, claude_goal='junk')
    bus.agent('dialog', claude_state='working', agent_wait=f'permission {now - 7200}')
    bus.agent('answered', claude_state='idle', claude_state_since=now, session_waits=now - 60, agent_human_input=now - 30, claude_goal='resting')
    bus.settle({'name': 'asks', 'kind': 'open', 'piotr': True, 'why': 'an old question', 'at': at(900)},
               {'name': 'asks', 'kind': 'open', 'piotr': True, 'why': 'yes to both?', 'at': at(60)},
               {'name': 'answered', 'kind': 'open', 'piotr': True, 'why': 'stale', 'at': at(60)})
    rows = [' '.join(line.split('\t')[2].split()) for line in bus.sng('rows').splitlines()]
    assert rows[0] == 'asks needs you 1m yes to both?'
    assert rows[1] == 'dialog needs you 2h00 a permission question on its screen'
    assert rows[2] == 'busy working 11m Building a thing'
    assert rows[3].startswith('answered')
    assert bus.sng('summary').strip() == '4 live, 2 need you, 1 working'


def test_the_agents_own_note_beats_the_goal_until_he_speaks_again(bus):
    (bus.tmp / 'a.txt').write_text('working | retraining, ends 21:30 | pr=x/y#1\n')
    pane = bus.agent('a', claude_state='working', claude_state_since=bus.now, agent_human_input=bus.now - 60, claude_goal='goal')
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
    assert [line.split('\t')[1] for line in bus.sng('rows').splitlines() if 'card 3.0 GB' in line] == ['trainer']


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
    assert re.search(r'SAID: +\d\d:\d\d +the answer', card)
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
    job = 'exec -a "zsh -c source /x/shell-snapshots/snapshot-zsh-1.sh" sleep 60'
    bus.agent('quiet', claude_state='idle')
    pane = bus.agent('trainer', f'({job}) & sleep 61', claude_state='idle')
    assert bus.tmux('display', '-p', '-t', pane, '#{pane_pid}')
    rows = {line.split('\t')[1]: line for line in bus.sng('rows').splitlines()}
    assert 'job runs' in rows['trainer'] and 'idle' in rows['quiet']


def test_codex_has_no_transcript_so_its_last_block_on_screen_is_shown(bus):
    pane = bus.agent('a', "printf '• older\\n› do it\\n• The work is\\n  done.\\n› Ask Codex to do anything\\n  status\\n'; sleep 60")
    assert bus.shows(pane, 'status')
    assert re.search(r'SAID: +The work is done\.\s*$', bus.sng('card', pane))
