#!/usr/bin/env bash

# Queue every package update in the pueue group "updates".
# --no-root leaves out the sudo tasks: pueue's sudo waits for a YubiKey touch
# when an agent queued it, so the system-updates agent runs those four itself.

set -uo pipefail
IFS=$'\n\t'

root=1
[[ "${1:-}" == --no-root ]] && root=0

if ! command -v pueue &>/dev/null; then
    echo "pueue not installed" >&2
    exit 1
fi

pueue clean
pueue group add updates 2>/dev/null || true
pueue parallel 7 -g updates

add_update() {
    local name="$1"
    shift
    if command -v "$1" &>/dev/null; then
        # -e: pueue joins the words into one sh line, so quoting must be escaped.
        pueue add -e -g updates -l "$name" -- "$@"
    fi
}

if ((root)); then
    add_update "apt-update" sudo apt update
    add_update "apt-upgrade" sudo DEBIAN_FRONTEND=noninteractive apt upgrade -y -o Dpkg::Options::="--force-confold"
    add_update "snap" sudo snap refresh
    add_update "locate" sudo updatedb
fi
add_update "flatpak" flatpak update -y
add_update "pipx" pipx upgrade-all
# npm 12 blocks install scripts, and bun does not run without its own. It also
# refuses its own bundled tarball as "remote", which fails the whole update, so
# npm updates by itself and only that call may fetch it.
add_update "npm" bash -c 'npm update -g --allow-scripts=bun $(npm ls -g --depth=0 --json | jq -r ".dependencies | keys[] | select(. != \"npm\")") && npm install -g --allow-remote=all npm@latest'
add_update "tldr" tldr --update
add_update "go" go-global-update
# Named upstream Go tools only. go-global-update stays uninstalled on purpose:
# it would rebuild every ~/go/bin binary from @latest, clobbering local builds
# such as intake.
if command -v go &>/dev/null; then
    add_update "go-tools" bash -c 'for m in github.com/direnv/direnv/v2 github.com/muesli/duf github.com/jesseduffield/lazygit; do go install "$m@latest" || exit 1; done'
fi
add_update "cargo" cargo install-update -a --locked
add_update "uv" uv self update

echo "Tasks queued. Run: pueue status -g updates"
