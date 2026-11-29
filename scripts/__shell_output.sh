#!/usr/bin/env bash
# PROJECT: value-picker
# ";;shell ": asks for a shell command and puts what it prints where the word was.
# "how many of these are folders ;;shell;;sol " adds a listing to the text, and the
# next word answers with it.
#
# The command runs in the person's own zsh, with their aliases, in the folder of the
# shell, the agent or the Neovim that has the keyboard, else in the home folder. It
# gets no input, no terminal and a minute. Its errors are part of what lands, so a
# word after it can say why something fails.
#
# When nothing lands (Esc, no output, too much of it), the word stays as typed and a
# chain (SHORTCUT_CHAIN) stops.
#
# Usage: __shell_output.sh <chars to erase>
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/__lib_rofi_theme.sh
source "$SCRIPT_DIR/__lib_rofi_theme.sh"
# shellcheck source=scripts/__lib_clipboard.sh
source "$SCRIPT_DIR/__lib_clipboard.sh"
# shellcheck source=scripts/__lib_focus.sh
source "$SCRIPT_DIR/__lib_focus.sh"

# AutoKey keeps the TMUX and TMUX_PANE of the shell that restarted it.
unset TMUX TMUX_PANE

MAX_BYTES=100000
LIMIT="${SHELL_OUTPUT_LIMIT:-60}"

# Leave with nothing pasted. Only a chain tells that from a result.
land_nothing() {
    [[ -z "${1:-}" ]] || notify-send "Shell output" "$1" 2>/dev/null || true
    [[ -z "${SHORTCUT_CHAIN:-}" ]] || exit 130
    exit 0
}

# The folder of the program in the foreground of the focused terminal.
focused_folder() {
    local tty pid class
    class=$(xprop -id "$1" WM_CLASS 2>/dev/null || true)
    [[ "${class,,}" == *alacritty* ]] || return 1
    read -r tty _ < <(window_tty "$1") || return 1
    pid=$(ps -o pid=,stat= -t "${tty#/dev/}" | awk '$2 ~ /\+/ { print $1; exit }')
    readlink "/proc/$pid/cwd"
}

# Run the command of $SHELL_COMMAND as typed at the prompt: an eval, because zsh
# expands aliases when it reads a line. What zsh says while it starts is dropped.
run_command() {
    # shellcheck disable=SC2016  # zsh expands it, not this script
    (cd "$1" && timeout "$LIMIT" zsh -ic 'exec 2>&1; eval "$SHELL_COMMAND"' < /dev/null 2> /dev/null)
}

# No colours, no other control characters, no newline at the end.
plain() { perl -0777 -pe 's/\e\[[0-9;?]*[ -\/]*[@-~]//g; s/\e\][^\a\e]*(?:\a|\e\\)//g; s/[\x00-\x08\x0b-\x1f\x7f]//g; s/\n+\z//'; }

window=$(focused_window) || land_nothing
folder=$(focused_folder "$window") || folder=$HOME
[[ -d "$folder" && -x "$folder" ]] || folder=$HOME

rofi_theme 1000 1
SHELL_COMMAND=$(rofi -dmenu -p shell -mesg "${folder/#"$HOME"/\~}" "${ROFI_THEME[@]}" -theme-str 'listview { enabled: false; }' < /dev/null) || land_nothing
[[ "$SHELL_COMMAND" == *[![:space:]]* ]] || land_nothing
export SHELL_COMMAND

work=$(mktemp -d "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/shell-output.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
code=0
run_command "$folder" > "$work/raw" || code=$?
plain < "$work/raw" > "$work/out"
(( code != 124 )) || land_nothing "Stopped after $LIMIT seconds: $SHELL_COMMAND"
[[ -s "$work/out" ]] || land_nothing "It printed nothing (exit $code): $SHELL_COMMAND"
(( $(stat -c %s "$work/out") <= MAX_BYTES )) || land_nothing "It printed over $((MAX_BYTES / 1000)) kB, nothing pasted: $SHELL_COMMAND"
# The space that closed the word, as after a picked value.
printf ' ' >> "$work/out"

# rofi hands the keyboard back a moment after it closes, and a key sent sooner is lost.
for ((i = 0; i < 40; i++)); do
    [[ "$(focused_window)" != "$window" ]] || break
    sleep 0.025
done
erase_chars "${1:-0}"
paste_file "$work/out"
