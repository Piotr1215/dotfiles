"""Ctrl+Alt+R opens the reply desk, keeping other GNOME bindings."""
import json
import os
import subprocess
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[2] / 'scripts/__reply_keybinding.sh'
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

