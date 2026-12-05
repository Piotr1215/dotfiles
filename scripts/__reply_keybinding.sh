#!/usr/bin/env bash
# Restore the reply cycle shortcut without replacing other custom shortcuts.
set -eo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Add this one binding to the existing GNOME list.
install_binding() {
    python3 - "$SCRIPT_DIR/__reply_next.sh" <<'PY'
import ast
import subprocess
import sys

schema = 'org.gnome.settings-daemon.plugins.media-keys'
path = '/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/reply-next/'
custom = schema + '.custom-keybinding:'
def get(schema_name, key):
    return subprocess.check_output(['gsettings', 'get', schema_name, key], text=True).strip()
def set_value(schema_name, key, value):
    subprocess.run(['gsettings', 'set', schema_name, key, value], check=True)
raw = get(schema, 'custom-keybindings')
paths = ast.literal_eval(raw.removeprefix('@as '))
for existing in paths:
    if existing != path and ast.literal_eval(get(custom + existing, 'binding')) in ('<Primary><Alt>r', '<Control><Alt>r', '<Ctrl><Alt>r'):
        sys.exit('Ctrl+Alt+R is already assigned')
set_value(custom + path, 'name', 'Next Slack reply')
set_value(custom + path, 'command', sys.argv[1])
set_value(custom + path, 'binding', '<Primary><Alt>r')
if path not in paths:
    set_value(schema, 'custom-keybindings', str(paths + [path]))
PY
}

install_binding
