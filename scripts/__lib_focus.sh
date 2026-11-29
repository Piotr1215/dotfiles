#!/usr/bin/env bash
# PROJECT: text-rewrite
# What has the keyboard, for the ;; scripts.
#
# Functions:
#   focused_window        its id
#   window_tty WINDOW     the terminal it runs, or in tmux its pane's, and the pane's id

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
