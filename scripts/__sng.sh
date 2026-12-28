#!/usr/bin/env bash
# sng: go to the tmux pane of an agent on this machine. An agent's bus name often
# differs from its tmux session, so tmux's own session list does not show it.
#
#   sng            pick from the live agents; M-x C-a opens the same list
#   sng NAME       go straight there, with Tab completion
#   sng --list     pane id, name and session, tab-separated
#
# A program and not a zsh function, so it also works after ! in Claude Code, which has
# no terminal: there the list opens in a tmux popup.
# Exit: 0 went somewhere or opened the popup, 1 nothing picked, 2 no agents.
set -euo pipefail

self=$(readlink -f "${BASH_SOURCE[0]}")
jump="${SNG_JUMP:-$(dirname "$self")/__tmux_jump.sh}"

# Gordon and Kendra go by the names __tmux_jump.sh answers to.
list() {
    tmux list-panes -a -F $'#{pane_id}\t#{@agent_name}\t#{session_name}' 2>/dev/null | awk -F'\t' -v OFS='\t' '
        $2 == "triage" { $2 = $3 == "task" ? "gordon" : $3 }
        $2 == "intake" { $2 = "kendra" }
        $2 != ""' | sort -t $'\t' -k2,2
}

case "${1:-}" in
    --list) list ;;
    -h | --help) sed -n '2,/^set /{/^set /d;s/^# \{0,1\}//;p}' "$self" ;;
    ?*) exec "$jump" "$1" ;;
    *)
        rows=$(list)
        [[ -n "$rows" ]] || { echo 'sng: no agents have a pane here' >&2; exit 2; }
        if ! { : </dev/tty; } 2>/dev/null; then
            exec tmux display-popup -E -w 90% -h 80% "$self"
        fi
        # The pane id tells two agents of one name apart. fzf, not this shell, expands the preview.
        # shellcheck disable=SC2016
        picked=$(awk -F'\t' '{ printf "%s\t%-42s %s\n", $1, $2, $3 }' <<<"$rows" |
            fzf --delimiter=$'\t' --with-nth=2 --reverse --prompt='agents> ' \
                --header='Enter:go  Esc:back' --preview-window='right:55%:wrap' \
                --preview='tmux capture-pane -ep -t {1} | grep -v "^[[:space:]]*$" | tail -n "${FZF_PREVIEW_LINES:-40}"') || exit 1
        exec "$jump" "${picked%%$'\t'*}"
        ;;
esac
