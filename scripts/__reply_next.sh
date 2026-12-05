#!/usr/bin/env bash
# Open the next ready reply for editing, or pass a saved steer back to the job.
set -eo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
job_bin="${REPLY_JOB_BIN:-$HOME/.claude/scripts/__reply_job.py}"
launcher="${SLACK_LAUNCH_BIN:-$SCRIPT_DIR/__slack_launch.sh}"
# shellcheck source=scripts/__lib_alacritty_popup.sh
source "$SCRIPT_DIR/__lib_alacritty_popup.sh"

# Find the next job whose thread has not moved since its draft.
next_job() {
    local candidate status key moved
    while :; do
        status=0
        candidate=$("$job_bin" next --json) || status=$?
        if [[ $status == 3 ]]; then
            notify-send -a reply-job "no ready replies"
            return 3
        fi
        (( status == 0 )) || return "$status"
        key=$(jq -er '.key' <<<"$candidate") || return 1
        moved=$("$job_bin" refresh "$key" | jq -er 'if .moved == true then "yes" elif .moved == false then "no" else error("invalid refresh") end') || return 1
        [[ $moved == yes ]] || { printf '%s\n' "$candidate"; return 0; }
    done
}

# Resolve the same workspace ID used by the handoff navigator.
team_id() {
    local team=${SLACK_TEAM_ID:-} config=${SLACK_OPEN_TEAMS_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/slack-open/teams}
    if [[ -z $team && -f $config ]]; then
        team=$(awk '$1 == "loft-labs-inc" {print $2; exit}' "$config")
    fi
    [[ $team =~ ^T[A-Z0-9]+$ ]] || { echo 'Slack team ID missing; configure slack-open/teams' >&2; return 1; }
    printf '%s\n' "$team"
}

# Give the keyboard to the editor popup once its window exists.
focus_editor() {
    local window
    window=$(timeout 5 xdotool search --sync --limit 1 --class '^reply-job$' 2>/dev/null) || return 0
    xdotool windowactivate --sync "$window" 2>/dev/null || xdotool windowfocus "$window" 2>/dev/null || true
}

# Open the thread and wait for an editor on a private copy of the draft.
edit_job() (
    local job=$1 channel thread label team link work before after first window
    channel=$(jq -er '.channel' <<<"$job")
    thread=$(jq -er '.thread' <<<"$job")
    label=$(jq -r '.label // ""' <<<"$job")
    team=$(team_id)
    link="slack://channel?team=$team&id=$channel"
    [[ $thread == top ]] || link+="&message=$thread&thread_ts=$thread"
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
    jq -jr '.draft' <<<"$job" > "$work/draft"
    before="$(stat -c '%y:%s' "$work/draft"):$(sha256sum "$work/draft" | cut -d ' ' -f1)"
    "$launcher" "$link" >/dev/null 2>&1 &
    # Slack raises itself when it takes the link; open the editor after that so
    # Slack does not take the focus back.
    sleep "${REPLY_SLACK_SETTLE:-1}"
    focus_editor &
    POPUP_COLUMNS="${REPLY_POPUP_COLUMNS:-110}" POPUP_LINES="${REPLY_POPUP_LINES:-24}" \
        "${REPLY_POPUP_BIN:-alacritty_popup}" reply-job /usr/local/bin/nvim -n -- "$work/draft" || return 0
    after="$(stat -c '%y:%s' "$work/draft"):$(sha256sum "$work/draft" | cut -d ' ' -f1)"
    [[ $before != "$after" ]] || return 0
    IFS= read -r first < "$work/draft" || true
    if [[ $first == '>>'* ]]; then
        first=${first#\>\>}
        first=${first#"${first%%[![:space:]]*}"}
        "$job_bin" open --ch "$channel" --thread "$thread" --words "$first" --label "$label" >/dev/null
        return 0
    fi
    xclip -selection clipboard < "$work/draft"
    window=$(xdotool search --class Slack | tail -n 1)
    [[ -n $window ]] && xdotool windowactivate "$window"
    notify-send -a reply-job "pasted to clipboard: $label"
)

status=0
job=$(next_job) || status=$?
[[ $status == 3 ]] && exit 0
(( status == 0 )) || exit "$status"
edit_job "$job"
