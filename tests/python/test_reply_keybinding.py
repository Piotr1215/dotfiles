"""The restored shortcut keeps existing GNOME custom bindings intact."""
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
    target = PREFIX + 'reply-next/'
    state = tmp_path / 'state'
    state.write_text(json.dumps({schema + '|custom-keybindings': str([other]),
                                 custom + other + '|binding': "'<Primary><Alt>a'"}))
    env = {**os.environ, 'PATH': f"{tmp_path}:{os.environ['PATH']}", 'SETTINGS': str(state)}
    for _ in range(2):
        subprocess.run([str(SCRIPT)], env=env, check=True)
    data = json.loads(state.read_text())
    assert data[schema + '|custom-keybindings'] == str([other, target])
    assert data[custom + target + '|binding'] == '<Primary><Alt>r'
    assert data[custom + target + '|command'].endswith('/scripts/__reply_next.sh')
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
