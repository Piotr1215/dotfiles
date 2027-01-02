"""ms team: what code guarantees around the model's pick. No model, no bus and no live tmux here."""
import importlib.util
import json
import shutil
from pathlib import Path
import subprocess
import time

import pytest

SCRIPT = Path(__file__).parents[2] / 'scripts/__ms_team.py'
if not (Path.home() / '.claude/scripts/__spawn_session_name.py').exists():
    pytest.skip('needs the ~/.claude scripts', allow_module_level=True)


@pytest.fixture
def team(tmp_path, monkeypatch):
    spec = importlib.util.spec_from_file_location('ms_team', SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    monkeypatch.setattr(module, 'STATE', tmp_path / 'state')
    monkeypatch.setattr(module, 'LEDGER', tmp_path / 'ledger.tsv')
    return module


QUESTIONS = ['overlap', 'need', 'lead', 'roles', 'specialist', 'hire', 'learn', 'count', 'strength', 'precedent', 'doubt']


def member(**change):
    return {'role': 'implementer', 'model': 'claude/opus', 'effort': 'high', 'resume': '', 'cwd': '/tmp',
            'worktree': False, 'agent': '', 'hires': [], 'skills': [], 'learn': '', 'why': 'Clear work.', 'task': 'Build it.', **change}


def pick(*members, **change):
    return {'goal': 'It runs.', 'say': 'On it.', 'question': '', 'join': '', 'allies': [], 'standing': '', 'name': 'stats-app', 'members': list(members),
            'checklist': dict.fromkeys(QUESTIONS, 'x'), **change}


def facts(**change):
    return {'request': 'build it', 'sessions': [], 'standing': [], 'skills': {}, 'specialists': {}, 'outside': {}, 'live': {}, 'precedents': [], 'codex_only': False, **change}


SESSION = {'key': 's1', 'name': 'learn-ai-architect', 'session': 'abc', 'runner': 'codex', 'model': 'gpt-6.3-astra',
           'effort': 'persistent', 'cwd': '/tmp', 'live': False}


def git(repo, *args):
    subprocess.run(['git', '-C', str(repo), '-c', 'user.name=t', '-c', 'user.email=t@t', *args], check=True, capture_output=True)


@pytest.fixture
def repo(tmp_path):
    path = tmp_path / 'app'
    path.mkdir()
    git(path, 'init', '-q')
    git(path, 'commit', '-q', '--no-verify', '--allow-empty', '-m', 'start')
    return path


def test_resumed_member_keeps_what_its_transcript_records(team):
    plan = team.staff(pick(member(resume='s1', model='claude/haiku', effort='low', cwd='/')), facts(sessions=[SESSION]), [])
    got = plan['members'][0]
    assert (got['runner'], got['model'], got['effort'], got['cwd'], got['name']) == \
        ('codex', 'gpt-6.3-astra', 'persistent', '/tmp', 'learn-ai-architect')


def test_running_session_is_not_resumed_twice(team):
    with pytest.raises(SystemExit, match='still running'):
        team.staff(pick(member(resume='s1')), facts(sessions=[SESSION]), ['learn-ai-architect'])


def test_every_name_is_unique_and_free(team):
    plan = team.staff(pick(member(), member(), member(role='tester')), facts(), ['stats-app', 'stats-app-2-tester'])
    names = [m['name'] for m in plan['members']]
    assert plan['team'] == 'stats-app-2'
    assert names == ['stats-app-2-implementer', 'stats-app-2-implementer-2', 'stats-app-2-tester-2']
    assert len({m['window'] for m in plan['members']}) == 3


@pytest.mark.parametrize('change, says', [
    ({'effort': 'persistent'}, 'persistent'),
    ({'cwd': '/no/such/place'}, 'does not exist'),
])
def test_impossible_member_is_refused(team, change, says):
    assert says in ' '.join(team.problems(pick(member(**change)), facts()))


def test_twelve_members_and_a_new_project_are_fine(team):
    new = str(Path.home() / 'dev/ms-team-test-never-made')
    assert team.problems(pick(*[member(cwd=new, model=m) for m in ['codex/astra', *['claude/opus', 'codex/sol'] * 5, 'claude/opus']]), facts()) == []


def test_schema_offers_only_what_the_facts_hold(team):
    item = team.schema(facts(sessions=[SESSION], skills={'verify': ''}, codex_only=True))['properties']['members']['items']['properties']
    assert item['resume']['enum'] == ['', 's1']
    assert item['skills']['items']['enum'] == ['verify']
    assert all(m.startswith('codex/') for m in item['model']['enum'])


def test_worktree_only_when_picked_and_possible(team, repo, tmp_path):
    plan = team.staff(pick(member(cwd=str(repo)), member(cwd=str(repo), worktree=True), member(cwd=str(tmp_path), worktree=True)),
                      facts(), [])
    assert [m['worktree'] for m in plan['members']] == [False, True, False]
    team.prepare(plan)
    shared, own, plain = plan['members']
    assert shared['cwd'] == str(repo) and plain['cwd'] == str(tmp_path)
    assert own['cwd'] == str(repo.parent / 'app-worktrees' / own['name'])
    assert subprocess.run(['git', '-C', own['cwd'], 'branch', '--show-current'], capture_output=True, text=True,
                          check=True).stdout.strip() == f"agent/{own['name']}"


def test_every_brief_carries_the_marching_orders(team, repo):
    plan = team.staff(pick(member(role='architect', cwd=str(repo)), member(), member(role='tester')), facts(), [])
    team.prepare(plan)
    captain = plan['members'][0]['name']
    for n, me in enumerate(plan['members']):
        text = (team.STATE / 'stats-app' / f'brief-{n}.md').read_text()
        assert text.startswith('build it\n')
        assert f'agent_register with name "{me["name"]}" and group "stats-app"' in text
        assert 'It runs.' in text and me['task'] in text
        assert all(m['name'] in text for m in plan['members'])
        assert ('You are captain:' in text) == (me['name'] == captain)
        assert (f'report to {captain}' in text) == (me['name'] != captain)


def test_tmuxinator_config_has_one_window_per_member(team):
    plan = team.staff(pick(member(), member(role='tester')), facts(), [])
    config = json.loads(team.prepare(plan).read_text())
    assert [list(w) for w in config['windows']] == [['implementer'], ['tester']]


def test_launch_lines(team, monkeypatch):
    plan = team.staff(pick(member(resume='s1'), member(model='claude/opus', effort='xhigh')), facts(sessions=[SESSION]), [])
    codex, claude = team.command(plan, 0), team.command(plan, 1)
    assert codex[1:5] == ['resume', 'abc', '--model', 'gpt-6.3-astra']
    assert 'model_reasoning_effort="persistent"' in codex
    assert claude[1:5] == ['--model', 'opus', '--effort', 'xhigh']


def test_missing_reads_the_group_not_only_the_name(team):
    plan = team.staff(pick(member(), member(role='tester')), facts(), [])
    team.LEDGER.write_text('stats-app\tstats-app-implementer\tstats-app\tid1\nstats-app\tstats-app-tester\tdefault\tid2\n')
    assert [m['name'] for m in team.missing(plan)] == ['stats-app-tester']


def test_settings_come_from_the_last_turn(team, tmp_path):
    codex = tmp_path / 'c.jsonl'
    codex.write_text('\n'.join(json.dumps({'type': 'turn_context', 'payload': {'model': 'm', 'effort': e, 'cwd': '/tmp'}})
                               for e in ('low', 'persistent')))
    claude = tmp_path / 'a.jsonl'
    claude.write_text('\n'.join(json.dumps({'type': 'assistant', 'effort': 'high', 'cwd': '/tmp', 'message': {'model': m}})
                                for m in ('claude-opus-5-6', '<synthetic>')))
    assert team.settings(codex, 'codex') == ('m', 'persistent', '/tmp')
    assert team.settings(claude, 'claude') == ('claude-opus-5-6', 'high', '/tmp')


def test_references(team):
    found = [{'github': 'a/b'}]
    assert team.references('continue gh issue 7 and DEVOPS-12', found)[0] == ['DEVOPS-12', 'a/b#7']
    assert team.references('https://github.com/x/y/pull/3', [])[0] == ['x/y#3']


def test_standing_agents_are_read_from_the_tmuxinator_configs(team):
    keys = {row['key'] for row in team.standing()}
    assert 'services:sysadmin' in keys
    assert not any(key.startswith('poke:') for key in keys)


def test_the_plan_answers_every_question_of_the_checklist(team):
    fields = team.schema(facts())['properties']
    assert list(team.CHECKLIST) == QUESTIONS == fields['checklist']['required']
    shown = team.describe(team.staff(pick(member()), facts(), []))
    assert all(question in shown for question in team.CHECKLIST.values())


def test_designated_agent_runs_as_its_definition_says(team):
    known = facts(specialists={'researcher': {'about': 'a', 'model': 'sonnet', 'effort': ''}})
    plan = team.staff(pick(member(agent='researcher', model='codex/astra', effort='persistent')), known, [])
    assert team.command(plan, 0)[1:7] == ['--agent', 'researcher', '--model', 'sonnet', '--effort', 'medium']


def test_an_agent_without_the_bus_is_hired_and_does_not_join(team):
    known = team.specialists()
    assert known['strategist']['joins'] and known['gcp-reader']['joins'] and not known['notion-reader']['joins']
    assert 'text-rewrite' not in known
    assert 'sre-team-assistant' in team.outside(known, work=True) and 'sre-team-assistant' not in team.outside(known, work=False)
    plan = team.staff(pick(member(hires=['notion-reader'])), facts(outside=team.outside(known, work=False)), [])
    assert 'notion-reader (Agent tool, subagent_type "notion-reader")' in team.brief(plan, plan['members'][0])


def test_precedent_is_finished_work_like_this_with_its_line_up(team, tmp_path, monkeypatch):
    plan = team.staff(pick(member(role='architect'), member(role='tester')), facts(request='build a dashboard for disk usage'), [])
    team.prepare(plan)
    ledger = tmp_path / 'events.jsonl'
    rows = [('done', 's-team', plan['members'][0]['name'], 'x', 'The dashboard shows disk usage.'),
            ('done', 's-other', 'mail-fix', 'repair the mail sync', 'Mail arrives again.'),
            ('open', 's-open', 'disk-two', 'build a disk usage dashboard', '')]
    ledger.write_text('\n'.join(json.dumps({'kind': k, 'session': s, 'name': n, 'asked_for': a, 'outcome': o, 'at': '2027-01-01T10:00:00'})
                                for k, s, n, a, o in rows))
    monkeypatch.setattr(team.who, 'EVENTS', ledger)
    found = team.precedents('a dashboard of my disk usage')
    assert [p['session'] for p in found] == ['s-team']
    assert found[0]['who'] == 'architect claude opus high, tester claude opus high'


def test_a_team_never_takes_the_name_of_its_agent(team):
    plan = team.staff(pick(member(resume='s1'), name='learn-ai-architect'), facts(sessions=[SESSION]), [])
    assert (plan['team'], plan['members'][0]['name']) == ('learn-ai-architect-team', 'learn-ai-architect')


def test_a_running_session_is_sent_back_to_the_coach(team):
    said = team.problems(pick(member(resume='s1')), facts(sessions=[{**SESSION, 'live': True}]))
    assert 'running now' in said[0] and 'learn-ai-architect' in said[0]


def test_allies_hear_of_each_other(team):
    other = {'disk-app': {'pane': '%9', 'captain': 'disk-app-architect', 'group': 'disk-app', 'about': 'team, goal: disk stats'}}
    plan = team.staff(pick(member(), member(role='tester'), allies=['disk-app']), facts(live=other), [])
    assert 'Agree with disk-app-architect' in team.brief(plan, plan['members'][0])
    assert 'stats-app-implementer agrees with disk-app-architect' in team.brief(plan, plan['members'][1])


def test_live_lists_teams_once_and_agents_alone(team, monkeypatch):
    team.prepare(team.staff(pick(member(), member(role='tester')), facts(), []))
    rows = [('%1', 'stats-app', 'implementer', 'stats-app-implementer', 'stats-app', '/tmp'),
            ('%2', 'stats-app', 'tester', 'stats-app-tester', 'stats-app', '/tmp'),
            ('%3', 'solo', 'zsh', 'mail-fix', '', '/tmp'), ('%4', 'mine', 'zsh', 'caller', '', '/tmp'),
            ('%5', 'services', 'sysadmin', 'sysadmin', 'tasks', '/tmp'), ('%6', 'shell', 'zsh', '', '', '/tmp')]
    monkeypatch.setattr(team, 'run', lambda *a, **k: '\n'.join('\x1f'.join(r) for r in rows))
    monkeypatch.setattr(team, 'standing', lambda: [{'key': 'services:sysadmin'}])
    found = team.live('%4')
    assert {k: v['pane'] for k, v in found.items()} == {'stats-app': '%1', 'mail-fix': '%3'}
    assert 'It runs.' in found['stats-app']['about']


def test_an_undecided_coach_asks_and_goes_on_with_the_answer(team, monkeypatch):
    plans = iter([pick(question='Desktop or web? Both fit.'), pick(member())])
    seen = []
    monkeypatch.setattr(team, 'gather', lambda request, cwd: seen.append(request) or facts(request=request))
    monkeypatch.setattr(team, 'pick', lambda facts, model: next(plans))
    monkeypatch.setattr('sys.stdin.isatty', lambda: True, raising=False)
    monkeypatch.setattr(team, 'clarify', lambda question: 'web')
    assert team.decide('build it', 'haiku')[1]['members']
    assert seen[1].startswith('build it') and seen[1].endswith('Piotr: web')


def test_an_undecided_coach_stops_when_nobody_can_answer(team, monkeypatch):
    monkeypatch.setattr(team, 'gather', lambda request, cwd: facts())
    monkeypatch.setattr(team, 'pick', lambda facts, model: pick(question='Desktop or web?'))
    monkeypatch.setattr('sys.stdin.isatty', lambda: False, raising=False)
    with pytest.raises(SystemExit, match='Desktop or web'):
        team.decide('build it', 'haiku')


def editor(tmp_path, monkeypatch, body):
    """An editor that runs body on the form; $f is the file."""
    script = tmp_path / 'editor'
    script.write_text(f'#!/bin/sh\nfor f; do :; done\n{body}\n')
    script.chmod(0o755)
    monkeypatch.setenv('EDITOR', str(script))


def test_form_takes_many_lines_and_his_own_decisions(team, tmp_path, monkeypatch):
    editor(tmp_path, monkeypatch, r"""sed -i 's|^task:.*|task: fix it\n# not a comment\n- see: ~/dev/x|; s|^team:.*|team: astra high leads|' "$f" """)
    got = team.form({'task': ''})
    assert got['task'] == 'fix it\n# not a comment\n- see: ~/dev/x'
    assert got['start'] == 'yes'
    assert team.wording(got) == 'fix it\n# not a comment\n- see: ~/dev/x\n\nTeam: astra high leads'


def test_quitting_without_saving_starts_nothing(team, tmp_path, monkeypatch):
    editor(tmp_path, monkeypatch, 'exit 0')
    assert team.form({'task': 'typed in the picker'}) is None


def test_saving_an_untouched_form_takes_the_typed_task(team, tmp_path, monkeypatch):
    editor(tmp_path, monkeypatch, 'sleep 0.02; touch "$f"')
    assert team.form({'task': 'typed in the picker'})['task'] == 'typed in the picker'


def test_the_answer_to_the_coach_is_written_in_the_editor(team, tmp_path, monkeypatch):
    editor(tmp_path, monkeypatch, r"""grep -q '^# Desktop or web?' "$f" && sed -i 's|^answer:.*|answer: web|' "$f" """)
    assert team.clarify('Desktop or web?\nBoth fit.') == 'web'


@pytest.mark.skipif(not shutil.which('nvim'), reason='needs nvim')
def test_tab_walks_the_fields_and_wraps(team, tmp_path):
    file = tmp_path / 'team'
    file.write_text('# help\ntask: one\ntwo\nwhere:\nstart: yes\n')
    keys = r'AX<Tab>W<Tab>S<Tab>T<S-Tab>!<Esc>:wq<CR>'
    subprocess.run(['nvim', '--clean', '--headless', str(file), '-c', f'luafile {team.FIELDS}', '+2', '-c',
                    f'lua vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("{keys}", true, true, true), "tx", false)'],
                   timeout=20, check=False, capture_output=True)
    assert file.read_text() == '# help\ntask: oneX\ntwoT\nwhere: W\nstart: yesS!\n'


HOSTILE = 'first\ngoal: not a field\n\\team: has a backslash\n\tindented <Tab> <Esc>\n# heading\n\nstart: no\nżółć 日本\nlast'


@pytest.mark.parametrize('value', [HOSTILE, 'goal: at the start', 'one\n\\\\answer: two', 'where:\nwhere:'])
def test_a_value_that_looks_like_fields_comes_back_whole(team, tmp_path, monkeypatch, value):
    editor(tmp_path, monkeypatch, 'sleep 0.02; touch "$f"')
    assert team.form({'task': value, 'where': value, 'goal': 'done'}) == {'task': value, 'where': value, 'goal': 'done', 'team': '', 'start': 'yes'}


@pytest.fixture
def paste(team, tmp_path, monkeypatch):
    """Opens the form in Neovim with a clipboard, runs lua in its task field, and returns what the form gives."""
    if not shutil.which('nvim') or subprocess.run(['nvim', '--version'], capture_output=True, check=False).returncode:
        pytest.skip('needs a nvim that starts')
    (tmp_path / 'bin').mkdir()
    clip = tmp_path / 'clip'   # one file per type it offers; like xclip it answers a type it does not offer too
    clip.mkdir()
    xclip = tmp_path / 'bin/xclip'
    xclip.write_text(f'#!/bin/sh\nfor kind; do :; done\ncd "{clip}" && [ -n "$(ls)" ] || exit 1\n'
                     '[ "$kind" = TARGETS ] && ls | tr _ / | sed s,UTF8/,UTF8_, && exit\n'
                     'cat "$(echo "$kind" | tr / _)" 2>/dev/null || cat "$(ls | head -1)"\n')
    xclip.chmod(0o755)

    def run(lua, **offers):
        for kind, data in offers.items():
            (clip / kind).write_bytes(data)
        (tmp_path / 'do.lua').write_text(KEYS + lua + '\nvim.cmd("silent wq")')
        editor(tmp_path, monkeypatch, f'sleep 0.02; PATH="{tmp_path}/bin:$PATH" timeout 20 nvim --clean --headless "$@" -c "luafile {tmp_path}/do.lua"')
        return team.form({'task': 'see'})
    return run


KEYS = 'local function keys(k) vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(k, true, true, true), "tx", false) end\n'
PNG = b'\x89PNG\r\n\x1a\n\x00\xff picture'


def test_ctrl_v_pastes_long_text_whole(paste):
    text = '\n'.join([HOSTILE] * 500)
    assert paste('keys("A <C-v>")', UTF8_STRING=text.encode())['task'] == f'see {text}'


def test_ctrl_v_escapes_a_field_at_the_start_of_a_line(paste):
    lua = 'keys("o<C-v>") assert(vim.fn.search("\\r") == 0)'   # Windows line ends would show as ^M
    assert paste(lua, UTF8_STRING=b'goal: mine\r\nend')['task'] == 'see\ngoal: mine\nend'


def test_ctrl_v_leaves_a_field_name_inside_a_line_alone(paste):
    assert paste('keys("A <C-v>")', UTF8_STRING=b'goal: mine')['task'] == 'see goal: mine'


@pytest.mark.parametrize('way', ['keys("A<C-v>and this")', 'keys("A") vim.paste({""}, 1) vim.paste({""}, 3)',
                                 'keys("A") vim.paste({"\ufffdPNG", "\x1a", "x"}, -1)'])
def test_a_screenshot_is_saved_and_named_on_its_own_line(team, paste, way):
    task = paste(way, image_png=PNG)['task']
    file, = (team.STATE / 'images').glob('*.png')
    assert file.read_bytes() == PNG
    assert f'\nImage (open it to see it): {file}\n' in f'{task}\n'
    assert team.pictures().sub('', task).split() in (['see'], ['see', 'and', 'this'])


@pytest.mark.parametrize('lua, text, task', [
    ('keys("A<Esc>0<C-v>")', 'log: ', 'log: see'),                                    # normal mode on the field's name
    ('keys("A<Esc>I<C-v>")', 'goal: ', 'goal: see'),                                  # before the field's name
    ('keys("oal: keep<Esc>I<C-v>")', 'one\ngo', 'see\none\ngoal: keep'),         # joins what follows to a field
    ('keys("oone<Esc>0vl<C-v>")', 'goal: copy', 'see\ngoal: copye'),             # over a selection
    ('keys("o<C-v><Esc>k0i<C-v>")', 'goal: a\n', 'see\ngoal: a\ngoal: a'),        # before a line that has its backslash
    ('keys("A<Esc>ciw<C-v>")', '  indented  \n\tcode', '  indented  \n\tcode'),
])
def test_a_paste_anywhere_keeps_the_fields_and_every_letter(paste, lua, text, task):
    got = paste(lua, UTF8_STRING=text.encode())
    assert got == {'task': task, 'where': '', 'goal': '', 'team': '', 'start': 'yes'}


@pytest.mark.parametrize('keys', ['A<Esc>gg<C-v>', 'A<Esc>GA<C-v>'])
def test_a_paste_that_would_not_reach_the_request_is_refused(paste, keys):
    got = paste(f'keys("{keys}")', UTF8_STRING=b'lost\n')
    assert got['task'] == 'see' and got['start'] == 'yes'


def test_a_copied_table_cell_is_text(team, paste):
    assert paste('keys("A <C-v>")', UTF8_STRING=b'42', image_png=PNG)['task'] == 'see 42'
    assert not (team.STATE / 'images').exists()


def test_an_empty_paste_beside_copied_text_saves_no_picture(team, paste):
    assert paste('vim.paste({""}, -1)', UTF8_STRING=b'text')['task'] == 'see'
    assert not (team.STATE / 'images').exists()


def test_an_empty_clipboard_changes_nothing(paste):
    assert paste('keys("A<C-v>")')['task'] == 'see'


def test_the_terminals_own_paste_arrives_whole_in_chunks(paste):
    lua = 'keys("A ") vim.paste({"a", "go"}, 1) vim.paste({"al: b", ""}, 2) vim.paste({"start: c"}, 3)'
    assert paste(lua)['task'] == 'see a\ngoal: b\nstart: c'


def test_a_request_goes_whole_or_as_a_file(team):
    request = 'Fix it.\n' + '\N{FOX FACE}' * team.LONG
    me = {**member(), 'name': 'x', 'hires': {}, 'session': ''}
    order = team.brief({'team': 't', 'goal': 'g', 'members': [me], 'allies': [], 'request': request}, me)
    file, = (team.STATE / 'requests').glob('*.md')
    assert file.read_text() == request and str(file) in order
    assert len(order.encode()) < 131_072   # the launcher passes it as one argument
    assert team.handed(HOSTILE) == HOSTILE


def test_a_prompt_line_names_the_file_of_a_request_with_lines(team):
    assert team.typed('fix the form') == 'fix the form'
    line = team.typed(HOSTILE)
    file, = (team.STATE / 'requests').glob('*.md')
    assert file.read_text() == HOSTILE and str(file) in line and '\n' not in line
    assert 'whole request' in team.typed('match foo  bar')   # one line would eat a space


def test_the_coach_sees_the_screenshots_and_searches_without_them(team, monkeypatch):
    request = f"Fix this\nImage (open it to see it): {team.STATE}/images/1.png"
    asked, calls = [], []
    for name, empty in {'repos': [], 'standing': [], 'skills': {}, 'precedents': [], 'learned': [], 'specialists': {}, 'live': {}}.items():
        monkeypatch.setattr(team, name, lambda *a, empty=empty: asked.extend(a) or empty)
    got = team.gather(request, '/tmp')
    assert got['request'] == request and not any('images' in str(a) for a in asked)
    monkeypatch.setattr(team.subprocess, 'run', lambda argv, **_: calls.append(argv) or subprocess.CompletedProcess(argv, 0, '{"structured_output": {}}', ''))
    monkeypatch.setattr(team.namer, 'claude_bin', lambda: 'claude')
    team.ask(team.prompt(got), got, 'opus')
    team.ask(f'a fact that names {team.STATE}-backup', {**got, 'request': f'see {team.STATE}-backup'}, 'opus')
    assert calls[0][calls[0].index('--allowedTools') + 1] == f'Read(/{team.STATE}/images/1.png)' and 'Open every picture' in team.prompt(got)
    assert calls[1][calls[1].index('--tools') + 1] == '' and '--allowedTools' not in calls[1]


def test_field_reads_panes_without_an_agent(team, repo, monkeypatch):
    stub = repo.parent / 'bin'
    stub.mkdir()
    (stub / 'tmux').write_text(f"#!/bin/sh\nprintf '%%1\\037\\037/x\\n%%2\\037busy\\037{repo}\\n'\n")
    (stub / 'tmux').chmod(0o755)
    monkeypatch.setenv('PATH', f"{stub}:{team.os.environ['PATH']}")
    assert team.field(repo).endswith('agents at work there now: busy')


def test_a_crash_keeps_the_window_and_his_text(team, monkeypatch, capsys):
    shown = []
    monkeypatch.setattr('sys.argv', ['ms team', '--form'])
    monkeypatch.setattr('sys.stdin.isatty', lambda: True, raising=False)
    monkeypatch.setattr(team, 'form', lambda got: shown.append(got) or (None if len(shown) > 1 else {'task': 'mine'}))
    monkeypatch.setattr(team, 'play', lambda *a: 1 / 0)
    monkeypatch.setattr('builtins.input', lambda text: '')
    team.main()
    assert shown[1] == {'task': 'mine'} and 'ZeroDivisionError' in capsys.readouterr().err


def test_again_opens_the_last_saved_form(team, monkeypatch):
    shown = []
    monkeypatch.setattr('sys.stdin.isatty', lambda: True, raising=False)
    monkeypatch.setattr(team, 'play', lambda *a: None)
    monkeypatch.setattr(team, 'form', lambda got: shown.append(got) or {'task': 'mine', 'team': 'same'})
    for flag in ('--form', '--again'):
        monkeypatch.setattr('sys.argv', ['ms team', flag])
        team.main()
    assert shown == [{'task': ''}, {'task': 'mine', 'team': 'same'}]


def test_goal_and_team_lines_do_not_name_the_topic(team, monkeypatch):
    asked = []
    monkeypatch.setattr(team, 'mentioned', lambda path, words, evidence: asked.append(words) or [])
    team.searched(Path('/x/learn-ai'), 'continue work we did yesterday\n\nGoal: finish the whole page\nTeam: same plus a tester')
    assert asked == [['learn-ai']]


def test_a_run_leaves_a_log_that_explains_the_pick(team, monkeypatch):
    answers = iter([pick(member(cwd='/no/such/place')), pick(member())])
    monkeypatch.setattr(team, 'gather', lambda request, cwd: facts(request=request))
    monkeypatch.setattr(team, 'prompt', lambda facts: 'ALL THE FACTS')
    monkeypatch.setattr(team, 'ask', lambda text, facts, model: next(answers))
    monkeypatch.setattr(team.namer, 'live_names', list)
    team.play('build it', 'sonnet', True)
    log = next((team.STATE / 'runs').glob('*.md')).read_text()
    parts = ['## Request', '## Result', 'stats-app-implementer', 'does not exist', 'ALL THE FACTS']
    assert [log.index(p) for p in parts] == sorted(log.index(p) for p in parts)


def test_a_crash_is_in_the_log(team, monkeypatch):
    monkeypatch.setattr(team, 'gather', lambda request, cwd: 1 / 0)
    with pytest.raises(ZeroDivisionError):
        team.play('build it', 'sonnet', True)
    assert 'ZeroDivisionError' in next((team.STATE / 'runs').glob('*.md')).read_text()


def test_goals_hold_the_part_and_a_way_out(team):
    plan = team.staff(pick(member(role='architect'), member(role='tester', task='Test\nit.' + 'x' * 9000)), facts(), [])
    captain, tester = (team.goal_of(plan, m) for m in plan['members'])
    assert captain.startswith('It runs. You checked this yourself') and 'decision of Piotr' in captain
    assert tester.startswith('Your part is done and checked: Test it.') and len(tester) <= 3900 and '\n' not in tester


def test_a_goal_is_typed_when_the_member_stops_and_not_before(team, monkeypatch):
    plan = team.staff(pick(member()), facts(), [])
    states, said = iter(['working', 'idle', 'idle', 'working', 'idle', 'idle', 'idle', 'idle', 'idle', 'idle']), []

    def fake(*argv, **_):
        if 'list-panes' in argv:
            return '%7 claude'
        if 'display-message' in argv:
            return f'%7 {next(states)}'
        said.append(argv[3])
        return 'not sent: a draft is in the prompt' if len(said) == 1 else 'sent to stats-app-implementer'
    monkeypatch.setattr(team, 'run', fake)
    monkeypatch.setattr(team.time, 'sleep', lambda _: None)
    team.set_goals(plan)
    assert len(said) == 2 and said[1].startswith('/goal It runs.') and next(states, None) is None


def test_the_captain_reads_how_strong_everyone_is(team):
    plan = team.staff(pick(member(role='architect'), member(role='tester')), facts(), [])
    tester = plan['members'][1]
    line = next(x for x in team.brief(plan, plan['members'][0]).splitlines() if x.startswith(f"- {tester['name']},"))
    assert f"{tester['runner']} {tester['model']} {tester['effort']} effort" in line


EFFORT = """  Effort
     Faster                             Smarter
     {mark}
     low     medium     high     xhigh      max      tab to toggle
  s to use this session only"""
MODEL = """  Select model
    1.  Default (recommended)  Opus 5.6 · For complex work
  {opus} 2.  Opus 5.6               For complex work
    3.  Fable 5.2              For your toughest challenges
    4.  Sonnet 5.6             Most efficient
  {haiku} 5.  Haiku 5.5 ✔            Fastest
  s to use this session only"""


def picker(team, monkeypatch, screens):
    pressed, screens = [], iter(screens)
    monkeypatch.setattr(team, 'run', lambda *a, **_: 'sent to x')
    monkeypatch.setattr(team, 'keys', lambda pane, *names: pressed.extend(names))
    monkeypatch.setattr(team.time, 'sleep', lambda _: None)
    monkeypatch.setattr(team, 'seen', lambda pane, pattern, wait=8: (None, '') if 'Switch' in pattern else (True, next(screens)))
    return pressed


def test_effort_is_chosen_for_this_session_only(team, monkeypatch):
    low, high = EFFORT.format(mark='─▲──'), EFFORT.format(mark='─' * 21 + '▲──')
    pressed = picker(team, monkeypatch, ['open', low, high])
    assert team.choose('%1', '/effort', 'high') == ''
    assert pressed == ['Right', 'Right', 's'] and 'Enter' not in pressed   # Enter would save it as the default


def test_a_model_is_found_by_name_and_an_unknown_one_changes_nothing(team, monkeypatch):
    haiku, opus = MODEL.format(opus=' ', haiku='❯'), MODEL.format(opus='❯', haiku=' ')
    pressed = picker(team, monkeypatch, ['open', haiku, opus])
    assert team.choose('%1', '/model', 'opus') == '' and pressed == ['Up', 'Up', 'Up', 's']
    pressed = picker(team, monkeypatch, ['open', haiku])
    assert 'not in its' in team.choose('%1', '/model', 'gemini') and pressed == ['Escape']


def test_the_captain_adds_a_member(team, monkeypatch, tmp_path):
    monkeypatch.setattr(team, 'STATE', tmp_path)
    plan = team.staff(pick(member(role='architect'), member(role='tester')), facts(), [])
    (tmp_path / plan['team']).mkdir()
    (tmp_path / plan['team'] / 'plan.json').write_text(json.dumps(plan))
    calls = []
    monkeypatch.setattr(team, 'run', lambda *a, **_: calls.append(a) or ('%9 zsh' if 'list-panes' in a else '%9'))
    monkeypatch.setattr(team.subprocess, 'Popen', lambda argv, **_: calls.append(tuple(argv)))
    monkeypatch.setattr(team.namer, 'live_names', lambda: [])
    team.add(plan['team'], 'Tester', 'Draft the post.', 'claude/haiku', 'low', str(tmp_path), None, False)
    new = json.loads((tmp_path / plan['team'] / 'plan.json').read_text())['members'][-1]
    assert new['window'] != plan['members'][1]['window'] and new['name'] != plan['members'][1]['name']
    assert 'Draft the post.' in (tmp_path / plan['team'] / 'brief-2.md').read_text()
    assert (str(team.SELF), '--watch', plan['team'], '2') in calls
    with pytest.raises(SystemExit, match='no model'):
        team.add(plan['team'], 'x', 'y', 'claude/gemini', None, None, None, False)


def test_only_the_captain_gets_the_tools(team):
    plan = team.staff(pick(member(role='architect'), member(role='tester')), facts(), [])
    captain, tester = (team.brief(plan, m) for m in plan['members'])
    assert f"--add {plan['team']}" in captain and '--tune' in captain and '--tune' not in tester


def test_a_task_that_a_running_session_holds_starts_nothing(team, monkeypatch):
    task = json.dumps([{'annotations': [{'description': 'tmux session old-one'}, {'description': 'tmux session stats-app'}]}])
    monkeypatch.setattr(team, 'run', lambda *a, **_: task if a[0] == 'task' else 'other\nstats-app')
    monkeypatch.setattr(team, 'decide', lambda *_: pytest.fail('asked the coach'))
    with pytest.raises(SystemExit, match='stats-app is already at task 1234abcd'):
        team.play('Build it', 'sonnet', False, '1234abcd-0000')


def test_notes_on_teams_reach_the_coach_and_company_ones_stay_at_work(team, monkeypatch):
    rows = [{'namespace': 'ms-team', 'topics': ['team-lineup'], 'created_at': '2027-01-01T00:00:00Z', 'text': 'Astra led well.'},
            {'namespace': 'ms-team', 'topics': ['company'], 'created_at': '2027-01-01T00:00:00Z', 'text': 'Client work.'},
            {'namespace': 'other', 'topics': [], 'created_at': '2027-01-01T00:00:00Z', 'text': 'Not ours.'}]
    monkeypatch.setattr(team, 'memory', lambda *_: {'memories': rows})
    assert team.learned('x', False) == ['- 2027-01-01: Astra led well.'] and len(team.learned('x', True)) == 2

    def down(*_):
        raise TimeoutError
    monkeypatch.setattr(team, 'memory', down)
    assert 'did not answer' in team.learned('x', False)[0]


def test_a_note_carries_the_line_up_from_the_plan(team, monkeypatch, tmp_path):
    monkeypatch.setattr(team, 'STATE', tmp_path)
    plan = team.staff(pick(member(role='architect'), member(role='tester')), facts(), [])
    (tmp_path / 'demo').mkdir()
    (tmp_path / 'demo/plan.json').write_text(json.dumps(plan))
    sent = []
    monkeypatch.setattr(team, 'memory', lambda path, body, wait: sent.append(body['memories'][0]))
    monkeypatch.setattr(team, 'github', lambda path: 'loft-sh/demo')
    team.note('demo', 'Worked very well.', 'piotr')
    lead = plan['members'][0]
    assert sent[0]['namespace'] == 'ms-team' and 'company' in sent[0]['topics']
    assert sent[0]['text'].startswith('Piotr on the team demo: Worked very well.')
    assert f"architect and captain {lead['runner']} {lead['model']} {lead['effort']}" in sent[0]['text']


def test_a_started_team_shows_the_coachs_reasons_in_a_window(team, monkeypatch, tmp_path):
    monkeypatch.setattr(team, 'STATE', tmp_path)
    plan, calls = pick(member()), []
    monkeypatch.setattr(team, 'decide', lambda *_: team.LOG.append(('What the coach was shown', 'x')) or (facts(), plan))
    monkeypatch.setattr(team, 'start_team', lambda plan: calls.append('start'))
    monkeypatch.setattr(team.namer, 'live_names', lambda: [])
    monkeypatch.setattr(team, 'run', lambda *a, **_: calls.append(a) or '')
    team.play('Build it', 'sonnet', True)
    assert not [c for c in calls if 'coach' in c]
    calls.clear()
    team.play('Build it', 'sonnet', False)
    window = next(c for c in calls if 'coach' in c)
    assert calls[0] == 'start' and window[-1].endswith('.md') and Path(window[-1].split()[-1]).exists()


def test_a_team_whose_captain_is_done_is_shown_as_finished(team, monkeypatch, tmp_path):
    monkeypatch.setattr(team, 'STATE', tmp_path)
    plan = team.staff(pick(member(role='architect'), member(role='tester')), facts(), [])
    (tmp_path / 'demo').mkdir()
    (tmp_path / 'demo/plan.json').write_text(json.dumps(plan))
    events = tmp_path / 'events.jsonl'
    monkeypatch.setattr(team.who, 'EVENTS', events)
    monkeypatch.setattr(team, 'standing', lambda: [])
    monkeypatch.setattr(team, 'run', lambda *_, **__: '\x1f'.join(('%1', 'demo', 'architect', plan['members'][0]['name'], 'demo', '/x')))

    def captain(at, kind):
        events.write_text(json.dumps({'at': at, 'kind': kind, 'name': plan['members'][0]['name'], 'outcome': 'Released.'}) + '\n')
        return team.live('')['demo']['about']
    assert captain('2001-01-01T00:00:00+00:00', 'done').startswith('team, goal')   # an older job of a resumed captain
    assert captain('2999-01-01T00:00:00+00:00', 'done').startswith('FINISHED')
    assert captain('2999-01-01T00:00:00+00:00', 'open').startswith('team, goal')


@pytest.fixture
def working(team, monkeypatch, tmp_path):
    """A team of three whose windows are only rows here: state, last key Piotr typed, what the prompt says."""
    plan = team.staff(pick(member(role='architect'), member(role='tester'), member(role='writer')), facts(), [])
    monkeypatch.setattr(team, 'STATE', tmp_path)
    (tmp_path / plan['team']).mkdir()
    (tmp_path / plan['team'] / 'plan.json').write_text(json.dumps(plan))
    rows = {f'%{n}': {'state': 'idle', 'typed': '', 'prompt': '', 'name': m['name'], 'panes': [f'%{n}']} for n, m in enumerate(plan['members'])}
    windows = {m['window']: f'%{n}' for n, m in enumerate(plan['members'])}
    done = []

    def run(*args, **_):
        args = [str(a) for a in args]
        pane = args[args.index('-t') + 1] if '-t' in args else args[-1]
        pane = windows.get(pane.split(':=')[-1], pane)
        if 'kill-window' in args or 'kill-pane' in args:
            done.append((args[1], pane))
        if 'list-panes' in args:
            return '\n'.join(f'{p} claude' for p in rows[pane]['panes'])
        if '#{@claude_state}|#{@agent_human_input}' in args:
            return f"{rows[pane]['state']}|{rows[pane]['typed']}"
        if 'unready' in args:
            return rows[pane]['prompt']
        return 'a-session' if '#{@agent_resume_handle}' in args else ''
    monkeypatch.setattr(team, 'run', run)
    monkeypatch.setattr(team.time, 'sleep', lambda _: None)
    monkeypatch.setattr(team.settle, 'log', lambda kind, session, **more: done.append((kind, session, more['name'])))
    return plan, rows, done


def test_the_captain_closes_who_is_done(team, working):
    plan, rows, done = working
    rows['%2']['panes'].append('%77')   # a pane that somebody opened beside the writer stays
    team.dismiss([m['name'] for m in plan['members'][1:]])
    assert ('kill-window', '%1') in done and ('kill-pane', '%2') in done
    assert ('close', 'a-session', plan['members'][1]['name']) in done   # he can find and resume it
    left = json.loads((team.STATE / plan['team'] / 'plan.json').read_text())
    assert [m.get('closed', False) for m in left['members']] == [False, True, True]
    assert plan['members'][1]['name'] not in team.brief(left, left['members'][0])


@pytest.mark.parametrize('row, says', [
    ({'state': 'working'}, 'at work'),
    ({'typed': str(int(time.time()))}, 'Piotr typed'),
    ({'prompt': 'a draft is in the prompt'}, 'draft'),
])
def test_a_window_in_use_stays_open(team, working, row, says):
    plan, rows, done = working
    rows['%1'].update(row)
    with pytest.raises(SystemExit, match=says):
        team.dismiss([plan['members'][1]['name'], plan['members'][2]['name']], wait=0)
    assert [d for d in done if d[0].startswith('kill')] == [('kill-window', '%2')]


def test_uncommitted_work_keeps_a_window_open(team, working, monkeypatch):
    plan, _, _ = working
    fake = team.run
    monkeypatch.setattr(team, 'run', lambda *a, **k: ' M app.py' if 'status' in a else fake(*a, **k))
    assert 'not committed' in team.unfinished({**plan['members'][1], 'branch': 'agent/x'}, '%1')
    assert team.unfinished(plan['members'][1], '%1') == ''


def test_the_captains_window_stays_and_it_knows_when_to_stop(team, working):
    plan, _, done = working
    with pytest.raises(SystemExit, match='captain'):
        team.dismiss([plan['members'][0]['name']])
    assert done == []
    captain, tester = (team.brief(plan, m) for m in plan['members'][:2])
    assert '--dismiss' in captain and 'not when nobody can find anything more' in captain and '--dismiss' not in tester
    assert 'closed its window' in team.goal_of(plan, plan['members'][0])
    assert 'hand it over' in captain and 'hand it over' not in tester


def test_whoever_leads_keeps_piotrs_overview_up_to_date(team):
    plan = team.staff(pick(member(role='architect'), member(role='tester')), facts(), [])
    alone = team.staff(pick(member(role='architect')), facts(), [])
    order = f"__ms_brief.py write --team {plan['team']} --status "
    assert order in team.brief(plan, plan['members'][0]) and order in team.brief(alone, alone['members'][0])
    assert '__ms_brief.py' not in team.brief(plan, plan['members'][1])


@pytest.mark.parametrize('models', [['claude/opus'] * 3, ['claude/fable', 'codex/astra', 'claude/fable'], ['codex/luna', 'claude/haiku']])
def test_the_line_up_is_the_coachs_to_judge(team, models):
    assert team.problems(pick(*[member(model=m) for m in models]), facts()) == []


def test_a_member_in_a_public_repo_is_told(team, tmp_path):
    shown = facts(repos=[{'path': str(tmp_path), 'public': True}])
    plan = team.staff(pick(member(cwd=str(tmp_path / 'docs')), member(cwd='/')), shown, [])
    here, there = (team.brief(plan, m) for m in plan['members'])
    assert 'The repo is public' in here and 'The repo is public' not in there


def test_who_leads_brings_decisions_to_him(team):
    """Captains waited in their own window for Piotr to come by. Whoever leads asks him in Slack, a lone agent too."""
    me, mate = ({'name': n, 'role': 'r', 'task': 't', 'cwd': '/tmp', 'skills': [], 'learn': '', 'hires': {}, 'session': '',
                 'runner': 'claude', 'model': 'opus', 'effort': 'high'} for n in ('boat-lead', 'boat-mate'))
    ask = 'approval/request --from boat-lead --topic '
    for members in ([me], [me, mate]):
        plan = {'team': 'boat', 'request': 'x', 'goal': 'It floats.', 'members': members, 'allies': []}
        assert ask in team.brief(plan, me) and 'approval/withdraw` with the same --from' in team.brief(plan, me)
        assert 'asked him for it in Slack' in team.goal_of(plan, me) and 'told him here' not in team.goal_of(plan, me)
    assert ask not in team.brief(plan, mate)   # a member reports to its captain
