#!/usr/bin/env bash
# sna <message...>: broadcast to every live group on the agents bus, as snt does to
# tasks. The bus has no address for all groups, so this sends one message per group.
# The human group is left out: only Piotr's own phone and voice bridges are in it.
# A program and not a zsh function, so it also works after ! in Claude Code.
set -uo pipefail

# --human is for a caller that knows Piotr typed the message, as sng's C-s does.
human=()
[[ "${1:-}" == --human ]] && { human=(--human); export SND_FROM=human; shift; }
(($#)) || { echo 'usage: sna <message...>' >&2; exit 1; }
helper="${AGENTS_PRESENCE_HELPER:-$HOME/dev/dotfiles/scripts/__agents_presence.sh}"
mapfile -t groups < <("$helper" --groups | grep -vx human)
((${#groups[@]})) || { echo 'sna: no live groups on the bus' >&2; exit 1; }
rc=0
for group in "${groups[@]}"; do
    # snd names the sender: Piotr from his own shell, the agent from an agent's pane.
    "${SNA_SND:-$HOME/.claude/scripts/snd}" "${human[@]}" -g "$group" "$@" || rc=$?
done
exit "$rc"
