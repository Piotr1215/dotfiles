#!/usr/bin/env bash
# PROJECT: text-rewrite
# What has the keyboard, for the ;; scripts.
#
# Functions:
#   focused_window        its id
#   focus_client_window CLIENT   raise the terminal that owns a tmux client
#   window_tty WINDOW     the terminal it runs, or in tmux its pane's, and the pane's id
#   window_context WINDOW PANE FOLDER   facts for a model, a line each: the system, and
#                         for a terminal its programs with their versions and the branch

# The keyboard's window, also where no window manager reports an active one.
focused_window() { xdotool getactivewindow 2>/dev/null || xdotool getwindowfocus 2>/dev/null; }

# Walk up from the tmux client through its shell to the process that owns the window.
# An unattached desktop or an SSH client can have no local window.
focus_client_window() {
    local pid window
    command -v xdotool >/dev/null 2>&1 || return 1
    pid=$(tmux display-message -c "$1" -p '#{client_pid}' 2>/dev/null) || return 1
    while [[ "$pid" =~ ^[0-9]+$ ]] && (( pid > 1 )); do
        window=$(timeout 5 xdotool search --pid "$pid" 2>/dev/null | head -1) || true
        if [[ -n "$window" ]]; then
            timeout 5 xdotool windowactivate "$window" >/dev/null 2>&1
            return $?
        fi
        pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ') || return 1
    done
    return 1
}

# The terminal of the popup a tmux client shows, if any. tmux names it nowhere: its
# program is a child of the server, on a terminal that is no pane's. One that was opened
# in a session another client shows is that client's.
tmux_popup() {
    local session="$1" server="$2" pid tty of shown found=""
    shown=$(tmux list-clients -F '#{session_id}' 2>/dev/null) || return 0
    while read -r pid tty; do
        of=$(tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null | sed -n 's/^TMUX=.*,/$/p') || true
        if [[ "$of" == "$session" ]] || ! grep -qxF -- "$of" <<< "$shown"; then found="/dev/$tty"; fi
    done < <(ps -o pid=,tty= --ppid "$server" 2>/dev/null | awk 'NR == FNR { pane[$1]; next } $2 != "?" && !("/dev/" $2 in pane)' <(tmux list-panes -a -F '#{pane_tty}' 2>/dev/null) -)
    printf '%s' "$found"
}

# The terminal a window runs, or inside tmux the pane its client shows and its id. A
# popup covers the pane and has the keyboard. It has no id, so no keys can be sent to it.
window_tty() {
    local pid child name="" shown="" id="" session="" server="" popup=""
    pid=$(xdotool getwindowpid "$1" 2>/dev/null) || return 1
    for child in $(pgrep -P "$pid"); do
        name=$(ps -o tty= -p "$child" | tr -d ' ')
        [[ -n "$name" && "$name" != "?" ]] && break
    done
    [[ -n "$name" && "$name" != "?" ]] || return 1
    read -r shown id session server < <(tmux list-clients -F '#{client_tty} #{pane_tty} #{pane_id} #{session_id} #{pid}' 2>/dev/null | awk -v t="/dev/$name" '$1 == t { print $2, $3, $4, $5; exit }') || true
    [[ -z "$server" ]] || popup=$(tmux_popup "$session" "$server")
    if [[ -n "$popup" ]]; then shown="$popup" id=""; fi
    printf '%s\n' "${shown:-/dev/$name}${id:+ $id}"
}

# One fact: its name, and the value on one line, short, with nothing that looks like a tag.
fact() {
    local value
    value=$(tr '\n\t' '  ' <<< "$2" | tr -d '[:cntrl:]"<>' | cut -c1-120 | sed 's/ *$//')
    [[ -z "$value" ]] || printf -- '- %s: %s\n' "$1" "$value"
}

# Names and versions only: no screen, history, environment or Kubernetes context, as
# the pane can hold what is nobody's business.
window_context() {
    local exe name
    name=$(sed -nE 's/^PRETTY_NAME="?([^"]*)"?$/\1/p' "${OS_RELEASE:-/etc/os-release}" 2>/dev/null) || true
    fact System "${name:+$name, }$(uname -srm)"
    fact Desktop "${XDG_CURRENT_DESKTOP:-}${XDG_SESSION_TYPE:+ on $XDG_SESSION_TYPE}"
    fact 'Local time' "$(date '+%A %F %H:%M %Z')"
    exe=$(readlink "/proc/$(xdotool getwindowpid "$1" 2>/dev/null)/exe" 2>/dev/null) || return 0
    [[ "${exe##*/}" == alacritty ]] || return 0
    fact Terminal "$(timeout 2 "$exe" --version 2>/dev/null || true)"
    fact Shell "$(timeout 2 zsh --version 2>/dev/null || true)"
    if [[ -n "${2:-}" ]]; then
        fact tmux "$(timeout 2 tmux -V 2>/dev/null || true), $(timeout 2 tmux display-message -p -t "$2" 'session #{session_name}, window #{window_name}, pane #{pane_width}x#{pane_height}' 2>/dev/null || true)"
    fi
    [[ ! -d "${3:-}" ]] || fact 'Git branch' "$(timeout 2 git -C "$3" branch --show-current 2>/dev/null || true)"
}
