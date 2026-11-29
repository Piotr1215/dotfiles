#!/usr/bin/env bash
# PROJECT: text-rewrite
# What has the keyboard, for the ;; scripts.
#
# Functions:
#   focused_window        its id
#   window_tty WINDOW     the terminal it runs, or in tmux its pane's, and the pane's id
#   window_context WINDOW PANE FOLDER   facts for a model, a line each: the system, and
#                         for a terminal its programs with their versions and the branch

# The keyboard's window, also where no window manager reports an active one.
focused_window() { xdotool getactivewindow 2>/dev/null || xdotool getwindowfocus 2>/dev/null; }

# The terminal a window runs, or inside tmux the pane its client shows and its id.
window_tty() {
    local pid child name="" shown
    pid=$(xdotool getwindowpid "$1" 2>/dev/null) || return 1
    for child in $(pgrep -P "$pid"); do
        name=$(ps -o tty= -p "$child" | tr -d ' ')
        [[ -n "$name" && "$name" != "?" ]] && break
    done
    [[ -n "$name" && "$name" != "?" ]] || return 1
    shown=$(tmux list-clients -F '#{client_tty} #{pane_tty} #{pane_id}' 2>/dev/null | awk -v t="/dev/$name" '$1 == t { print $2, $3; exit }') || true
    printf '%s\n' "${shown:-/dev/$name}"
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
