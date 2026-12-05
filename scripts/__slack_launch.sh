#!/usr/bin/env bash
# Start work Slack from its own profile with the place helper, or hand the
# arguments (a slack:// link) to the Slack already running from that profile.
# Slack 4.53 refuses DevTools on its default profile, so it runs from a copy
# (SLACK_PROFILE_DIR). The helper holds a DevTools pipe inside the sandbox and
# answers only "where is the focused composer" (__slack_place_helper.py).
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
app=com.slack.Slack
profile="${SLACK_PROFILE_DIR:-$HOME/.var/app/$app/config/Slack-debug}"
sock="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/app/$app/slack-place.sock"
log="${XDG_STATE_HOME:-$HOME/.local/state}/slack-msg/slack.log"
flatpak_bin="${FLATPAK_BIN:-flatpak}"

# running: true when the helper answers on its socket.
running() {
    python3 - "$sock" <<'PY' 2>/dev/null
import socket, sys
s = socket.socket(socket.AF_UNIX)
s.settimeout(1)
s.connect(sys.argv[1])
PY
}

[[ -d "$profile" ]] || { echo "no Slack profile at $profile" >&2; exit 1; }

if running; then
    # Same profile, no DevTools switch: Slack forwards the arguments to the
    # running window and exits.
    exec "$flatpak_bin" run "$app" --user-data-dir="$profile" "$@"
fi

mkdir -p "$(dirname "$log")"
exec "$flatpak_bin" run --command=python3 "$app" \
    -c "$(cat "$SCRIPT_DIR/__slack_place_helper.py")" \
    --user-data-dir="$profile" "$@" >>"$log" 2>&1
