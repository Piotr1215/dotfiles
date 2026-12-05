"""Ctrl+Alt+R opens the reply desk, keeping other GNOME bindings; the argos
applet shows the reply queue."""
import json
import os
import subprocess
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[2] / 'scripts/__reply_keybinding.sh'
ARGOS = Path(__file__).resolve().parents[2] / '.config/argos/reply-jobs.3s.sh'
PREFIX = '/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/'


def test_installs_idempotently_and_refuses_a_conflict(tmp_path):
    gsettings = tmp_path / 'gsettings'
    gsettings.write_text('''#!/usr/bin/env python3
import json, os, sys
p = os.environ['SETTINGS']; data = json.load(open(p)); op, schema, key, *value = sys.argv[1:]
k = schema + '|' + key
if op == 'get': print(data.get(k, "''"))
else:
    data[k] = value[0]
    json.dump(data, open(p, 'w'))
''')
    gsettings.chmod(0o755)
    schema = 'org.gnome.settings-daemon.plugins.media-keys'
    custom = schema + '.custom-keybinding:'
    other = PREFIX + 'custom0/'
    legacy = PREFIX + 'reply-next/'
    target = PREFIX + 'reply-desk/'
    state = tmp_path / 'state'
    # The old cycle key held Ctrl+Alt+R; the desk takes its place, not a conflict.
    state.write_text(json.dumps({schema + '|custom-keybindings': str([other, legacy]),
                                 custom + other + '|binding': "'<Primary><Alt>a'",
                                 custom + legacy + '|binding': "'<Primary><Alt>r'"}))
    env = {**os.environ, 'PATH': f"{tmp_path}:{os.environ['PATH']}", 'SETTINGS': str(state)}
    env.pop('REPLY_DESK_BIN', None)
    for _ in range(2):
        subprocess.run([str(SCRIPT)], env=env, check=True)
    data = json.loads(state.read_text())
    assert data[schema + '|custom-keybindings'] == str([other, target])
    assert data[custom + target + '|binding'] == '<Primary><Alt>r'
    assert data[custom + target + '|command'].endswith('/.claude/scripts/__reply_desk.py')
    assert data[custom + target + '|name'] == 'Slack reply desk'
    data[custom + other + '|binding'] = "'<Primary><Alt>r'"
    state.write_text(json.dumps(data))
    failed = subprocess.run([str(SCRIPT)], env=env, capture_output=True, text=True)
    assert failed.returncode != 0
    assert 'already assigned' in failed.stderr
    assert json.loads(state.read_text()) == data


def test_desktop_entries_and_boot_use_the_managed_launchers():
    root = Path(__file__).resolve().parents[2]
    desktop = (root / '.local/share/applications/com.slack.Slack.desktop').read_text().splitlines()
    assert [line for line in desktop if line.startswith('Exec=')] == [
        'Exec=/home/decoder/dev/dotfiles/scripts/__slack_launch.sh %U']
    assert 'MimeType=x-scheme-handler/slack;' in desktop
    boot = (root / 'scripts/__boot.sh').read_text()
    assert '/home/decoder/dev/dotfiles/scripts/__slack_launch.sh 2>/dev/null &' in boot
    autostart = (root / '.config/autostart/reply-keybinding.desktop').read_text()
    assert 'Exec=/home/decoder/dev/dotfiles/scripts/__reply_keybinding.sh' in autostart


def test_bindings_list_names_the_desk():
    conf = (Path(__file__).resolve().parents[2] / 'scripts/__gnome_bindings.conf').read_text()
    line = [entry for entry in conf.splitlines() if entry.startswith('ctrl+alt+r ')]
    assert line == ['ctrl+alt+r (M-C-r)|Slack reply desk  /home/decoder/.claude/scripts/__reply_desk.py']


def argos(tmp_path, jobs, **extra):
    stub = tmp_path / 'job.py'
    stub.write_text('import sys\nprint(open(sys.argv[1]).read())\n')
    data = tmp_path / 'jobs.json'
    data.write_text(json.dumps(jobs))
    runtime = tmp_path / 'run'
    runtime.mkdir(exist_ok=True)
    env = {**os.environ, 'HOME': str(tmp_path), 'XDG_RUNTIME_DIR': str(runtime),
           'REPLY_JOB_BIN': f'python3 {stub} {data}', 'REPLY_DESK_BIN': '/x/desk.py',
           'REPLY_SLACK_PS': 'true', 'REPLY_SLACK_SOCK': str(tmp_path / 'none.sock'), **extra}
    return subprocess.run([str(ARGOS)], env=env, capture_output=True, text=True, check=True).stdout.splitlines()


def test_argos_prints_only_the_separator_when_no_job_is_open(tmp_path):
    assert argos(tmp_path, []) == ['---']


def test_argos_counts_and_escapes(tmp_path):
    def job(key, state, draft='', error=None, created='2026-12-05T10:00:00+00:00'):
        j = dict(key=key, state=state, desk='infra-alerts', label='l', channel='C', priority=0,
                 created=created, updated=created, draft=draft)
        if error:
            j['error'] = error
        return j
    out = argos(tmp_path, [job('C1-1.1', 'ready', 'a <b>bold</b> | pipe\nsecond line'),
                           job('C2-2.2', 'ready', 'second', created='2026-12-05T11:00:00+00:00'),
                           job('C3-3.3', 'drafting'), job('C4-4.4', 'updating', error='model <failed> | x'),
                           job('bad key; rm', 'ready', 'never shown')])
    assert out[0] == ("<tt><b>S:</b></tt><tt><span color='#44ff44'>2</span><span color='#f1fa8c'>+1</span>"
                      "<span color='#ff4444'>!1</span></tt> | font='monospace' size=12")
    assert out[1:4] == ['---', "Open reply desk | bash='/x/desk.py' terminal=false", '---']
    rows = out[4:]
    assert len(rows) == 4
    assert rows[0].startswith("<span color='#44ff44'>READY</span> infra-alerts ")
    assert 'a &lt;b&gt;bold&lt;/b&gt; &#124; pipe | bash=' in rows[0] and 'second line' not in rows[0]
    assert rows[0].endswith("bash='/x/desk.py --key C1-1.1' terminal=false font=monospace emojize=false")
    assert '--key C2-2.2' in rows[1] and 'DRAFTING' in rows[2] and 'no draft yet' in rows[2]
    assert 'FAILED' in rows[3] and 'model &lt;failed&gt; &#124; x |' in rows[3]


def test_argos_speak_mode_shows_nothing(tmp_path):
    (tmp_path / 'run').mkdir()
    (tmp_path / 'run' / 'speak-mode').touch()
    assert argos(tmp_path, [{'key': 'C1-1.1', 'state': 'ready'}]) == ['---']


def test_argos_flags_slack_without_the_place_helper(tmp_path):
    running = {'REPLY_SLACK_PS': 'echo com.slack.Slack'}
    out = argos(tmp_path, [], **running)
    assert out[0] == "<tt><b>S:</b></tt><tt><span color='#ff4444'>!</span></tt> | font='monospace' size=12"
    assert out[2] == 'Slack runs without the place helper: quit Slack and start it from the app menu | color=#ff4444'
    import socket
    sock = tmp_path / 'place.sock'
    server = socket.socket(socket.AF_UNIX)
    server.bind(str(sock))
    server.listen(1)
    try:
        assert argos(tmp_path, [], REPLY_SLACK_SOCK=str(sock), **running) == ['---']
    finally:
        server.close()
    assert argos(tmp_path, [], REPLY_SLACK_PS='echo org.other.App') == ['---']


def test_argos_counts_an_old_draft_after_a_failed_redraft_as_failed(tmp_path):
    stale = {'key': 'C1-1.1', 'state': 'ready', 'desk': 'infra-alerts', 'draft': 'old text',
             'error': 'model timed out', 'created': '2026-12-05T10:00:00+00:00', 'updated': '2026-12-05T10:00:00+00:00'}
    out = argos(tmp_path, [stale])
    assert out[0] == ("<tt><b>S:</b></tt><tt><span color='#888888'>0</span><span color='#ff4444'>!1</span></tt>"
                      " | font='monospace' size=12")
    assert 'FAILED' in out[4] and 'old draft, re-draft failed: model timed out' in out[4]


def test_argos_counts_stale_jobs_in_amber_and_badges_them(tmp_path):
    base = {'state': 'ready', 'desk': 'infra-alerts', 'draft': 'text',
            'created': '2026-12-01T10:00:00+00:00', 'updated': '2026-12-01T10:00:00+00:00'}
    jobs = [dict(base, key='C1-1.1', stale=True, stale_since='2026-12-02T10:00:00+00:00'), dict(base, key='C2-2.2')]
    out = argos(tmp_path, jobs)
    assert out[0] == ("<tt><b>S:</b></tt><tt><span color='#44ff44'>2</span><span color='#ffb86c'>~1</span></tt>"
                      " | font='monospace' size=12")
    assert "<span color='#ffb86c'>STALE</span>" in out[4] and "<span color='#44ff44'>READY</span>" in out[5]
