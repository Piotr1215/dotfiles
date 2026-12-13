#!/usr/bin/env bash
# Focus a resident Orchestrion directly, or start its desktop process.
set -eo pipefail

action=room
case "$*" in
    --search) action=search ;;
    '') ;;
    *) exec "$(dirname -- "${BASH_SOURCE[0]}")/__orchestrion.py" "$@" ;;
esac
if gdbus call --session --dest io.dotfiles.Orchestrion --object-path /io/dotfiles/Orchestrion \
    --method org.gtk.Actions.Activate "$action" '[]' '{}' >/dev/null 2>&1; then
    exit 0
fi
exec "$(dirname -- "${BASH_SOURCE[0]}")/__orchestrion.py" "$@"
