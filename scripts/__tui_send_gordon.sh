#!/usr/bin/env bash
set -eo pipefail

# --btw (Ctrl-A on the board): types "/btw " and the packet into Gordon's pane,
# so Piotr types only his question and Claude Code answers it as a side
# question, while Gordon keeps working and nothing enters his history.
# Piotr, 9 Dec: "can this instead run btw command ... paste the thingy I'll do my ask".
mode=send
# --answer is the old name: a TUI reads its taskrc only at start, so one opened
# before the rename still sends it.
if [[ "${1:-}" == --btw || "${1:-}" == --answer ]]; then mode=btw; shift; fi
uuid=${1:-}
[[ "$uuid" =~ ^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$ ]] || { echo 'A full task UUID is required' >&2; exit 1; }
task_bin=${TUI_TASK_COMMAND:-task}
tmux_bin=${TUI_TMUX_COMMAND:-tmux}
root=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck disable=SC1091
source "$root/__lib_tui_packet.sh"
task_json=$("$task_bin" rc.context=none rc.hooks=off "$uuid" export) || { echo 'Task export failed' >&2; exit 1; }
token=$(tui_task_packet "$uuid" no-repo <<< "$task_json") || { echo 'Task not found or UUID does not match' >&2; exit 1; }
agent=triage
prefix=''
[[ "$mode" != btw ]] || prefix='/btw '
# /btw answers from Gordon's own conversation, so --btw skips the Slack desk route.
# Match __focus.py: the newest target annotation determines whether a draft is Slack.
if [[ "$mode" == send ]] && jq -e '.[0] | ((.tags // []) | index("draft")) != null and
  ([.annotations // [] | to_entries[] | select((.value.description // "" | gsub("^\\s+|\\s+$"; "") | ascii_downcase | startswith("target:")))]
   | sort_by([.value.entry // "", -.key]) | reverse | .[0].value.description // ""
   | gsub("^\\s+|\\s+$"; "") | .[7:] | gsub("^\\s+|\\s+$"; "") | startswith("slack:"))' <<< "$task_json" >/dev/null; then
  agent=slack-desk
fi
pane=$("$tmux_bin" list-panes -a -F '#{pane_id} #{@agent_name}' | awk -v agent="$agent" '$2 == agent && !preferred {preferred=$1} $2 == "triage" && !fallback {fallback=$1} END {print preferred ? preferred : fallback}') || { echo 'Could not find Gordon pane' >&2; exit 1; }
[[ "$pane" =~ ^%[0-9]+$ ]] || { echo 'Gordon pane not found' >&2; exit 1; }
"$tmux_bin" send-keys -t "$pane" -l -- "$prefix$token "
exec "$tmux_bin" switch-client -t "$pane"
