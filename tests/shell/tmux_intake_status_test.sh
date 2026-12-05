#!/usr/bin/env bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/cache"
printf '#!/bin/sh\necho session\n' > "$tmp/bin/tmux"
chmod +x "$tmp/bin/tmux"
printf 'headline\n' > "$tmp/cache/session"
export PATH="$tmp/bin:$PATH" TMUX_TASK_CACHE_DIR="$tmp/cache" TMUX_INTAKE_STATUS="$tmp/status"
script="$HOME/dev/dotfiles/scripts/__tmux_active_task.sh"
printf '%s\n' '{"count":2,"oldest_age_seconds":10800,"triage_present":false,"stall":"no"}' > "$tmp/status"
[[ $(bash "$script") == 'G off: 2 waiting, oldest 3h | headline' ]]
printf '%s\n' '{"count":2,"oldest_age_seconds":10800,"triage_present":true,"stall":"no"}' > "$tmp/status"
[[ $(bash "$script") == headline ]]
printf '%s\n' '{"count":0,"oldest_age_seconds":null,"triage_present":false,"stall":"no"}' > "$tmp/status"
[[ $(bash "$script") == headline ]]
printf '%s\n' '{"count":null,"oldest_age_seconds":null,"triage_present":null,"stall":"unknown"}' > "$tmp/status"
[[ $(bash "$script") == headline ]]
printf '%s\n' '{"count":0,"oldest_age_seconds":null,"triage_present":false,"stall":"yes"}' > "$tmp/status"
[[ $(bash "$script") == 'intake STALL | headline' ]]
echo '5 checks passed'
