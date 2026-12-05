#!/usr/bin/env bash
# Bind Ctrl+Alt+R to the reply desk without replacing other custom shortcuts.
# The desk replaced the reply-next cycle key on 5 Dec; its old entry is
# dropped so the key has one owner.
set -eo pipefail
desk="${REPLY_DESK_BIN:-$HOME/.claude/scripts/__reply_desk.py}"

# Add this one binding to the existing GNOME list.
install_binding() {
    python3 - "$desk" <<'PY'
import ast
import subprocess
import sys

schema = 'org.gnome.settings-daemon.plugins.media-keys'
base = '/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/'
path = base + 'reply-desk/'
legacy = base + 'reply-next/'
custom = schema + '.custom-keybinding:'
def get(schema_name, key):
    return subprocess.check_output(['gsettings', 'get', schema_name, key], text=True).strip()
def set_value(schema_name, key, value):
    subprocess.run(['gsettings', 'set', schema_name, key, value], check=True)
raw = get(schema, 'custom-keybindings')
paths = [p for p in ast.literal_eval(raw.removeprefix('@as ')) if p != legacy]
for existing in paths:
    if existing != path and ast.literal_eval(get(custom + existing, 'binding')) in ('<Primary><Alt>r', '<Control><Alt>r', '<Ctrl><Alt>r'):
        sys.exit('Ctrl+Alt+R is already assigned')
set_value(custom + path, 'name', 'Slack reply desk')
set_value(custom + path, 'command', sys.argv[1])
set_value(custom + path, 'binding', '<Primary><Alt>r')
wanted = paths if path in paths else paths + [path]
if str(wanted) != str(ast.literal_eval(raw.removeprefix('@as '))):
    set_value(schema, 'custom-keybindings', str(wanted))
PY
}

install_binding
