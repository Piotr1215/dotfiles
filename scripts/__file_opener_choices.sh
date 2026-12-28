#!/usr/bin/env bash
# Stream sessions first so M-x can switch before the file scan finishes.
set -euo pipefail

cache_file="${FILE_OPENER_CACHE_FILE:-/tmp/file_opener_cache_$USER}"

# Publish only complete scans. Closing the picker or a failed scan must not
# leave a truncated cache that hides files on the next invocation.
# Agent worktrees (<repo>-worktrees, no-repo-worktrees) are fresh checkouts
# whose every file passes --changed-within; they were 95% of the list.
if [[ "${1:-}" == --scan ]]; then
    cache_tmp=$(mktemp "${cache_file}.XXXXXX")
    trap 'rm -f "$cache_tmp"' EXIT
    if fd --type f --hidden --absolute-path --color never \
        --exclude .git --exclude node_modules --exclude .cache --exclude image-cache \
        --exclude plugins --exclude stats-cache.json --exclude '*-worktrees' \
        --exclude vendor --changed-within 7d --print0 \
        . "$HOME/dev" "$HOME/loft" "$HOME/.config/nvim" "$HOME/.claude" 2>/dev/null \
        | xargs -0 -r stat --format '%Y %n' 2>/dev/null \
        | sort -rn | cut -d' ' -f2- > "$cache_tmp"; then
        mv -f "$cache_tmp" "$cache_file"
    fi
    exit 0
fi

"$(dirname "${BASH_SOURCE[0]}")/__tmux_session_choices.sh" list
zoxide query -l || true

# The files of the last scan come at once, however old, so the list opens whole. A scan
# then adds the files it does not have yet at the end, where they move no row. The open
# handles keep the old list readable after the scan replaces it; a temporary file would
# stay behind, because fzf ends this producer with SIGKILL.
if [[ -f "$cache_file" ]]; then
    exec 3<"$cache_file" 4<"$cache_file"
else
    exec 3</dev/null 4</dev/null
fi
cat <&3

if [[ ! -f "$cache_file" ]] || (( $(date +%s) - $(stat -c %Y "$cache_file") >= 60 )); then
    # fzf SIGKILLs this producer's process group on reload (C-b, C-t, C-x)
    # and on exit. The scan runs in its own session so it still publishes.
    setsid -w bash "${BASH_SOURCE[0]}" --scan </dev/null >/dev/null 3<&- 4<&- || true
    [[ ! -f "$cache_file" ]] || awk 'FILENAME == "-" { seen[$0]; next } !($0 in seen)' - "$cache_file" <&4
fi
