#!/usr/bin/env bash
# PROJECT: value-picker
# ";;shell ": the person's own zsh in the centred Alacritty popup, in the folder of the
# shell, the agent or the Neovim that has the keyboard, else in the home folder. It is
# a regular shell: history, completion, aliases, snippets, full-screen programs.
#
# Leaving it (Ctrl+D, exit) puts every command run in it, what each printed and its exit
# code where the word was. In "what is wrong here ;;shell;;sol " it goes to the next word
# instead ($TEXT_PIPE_OUT, see __shortcut_chain.sh), and nothing is typed.
# When nothing lands (no command was run, the window was closed, too much output), the
# word stays as typed and a chain (SHORTCUT_CHAIN) stops.
#
# The shell runs under script(1), which records the terminal. preexec and precmd write
# a marker around every command, with a random name, so no output can pass for one.
#
# Usage: __shell_output.sh <chars to erase>
#        __shell_output.sh --inside <work dir> <folder>   (the popup calls this)
set -eo pipefail

SELF="$(readlink -f "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(dirname "$SELF")"

# The popup's side. Closing the window ends this script before it can say "left".
if [[ "${1:-}" == --inside ]]; then
    work="$2" zsh="$(command -v zsh)"
    cd "$3"
    SHELL=/bin/sh ZDOTDIR="$work/zdot" script -q -f -c "SHELL='$zsh' exec '$zsh' -i" "$work/log" || true
    printf left > "$work/status"
    exit 0
fi

# shellcheck source=scripts/__lib_clipboard.sh
source "$SCRIPT_DIR/__lib_clipboard.sh"
# shellcheck source=scripts/__lib_focus.sh
source "$SCRIPT_DIR/__lib_focus.sh"
# shellcheck source=scripts/__lib_alacritty_popup.sh
source "$SCRIPT_DIR/__lib_alacritty_popup.sh"

# AutoKey keeps the TMUX and TMUX_PANE of the shell that restarted it.
unset TMUX TMUX_PANE

MAX_BYTES=100000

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

# The person's startup files, then the markers. TMUX is set but empty while they load,
# which keeps the tmuxinator autostart in .zshrc out of this window.
write_startup() {
    mkdir -p "$1/zdot"
    printf '__shell_mark=%s\n' "$2" > "$1/zdot/.zshrc"
    command cat >> "$1/zdot/.zshrc" <<'ZSH'
ZDOTDIR="$HOME"
TMUX=''
[[ -f "$HOME/.zshenv" ]] && source "$HOME/.zshenv"
[[ -f "$HOME/.zshrc" ]] && source "$HOME/.zshrc"
unset TMUX
unsetopt PROMPT_SP PROMPT_CR
__shell_started() { printf '\e]7373;%s;start;%s\a' "$__shell_mark" "$(print -rn -- "$1" | command base64 -w0)"; }
__shell_ended() { printf '\e]7373;%s;end;%s\a' "$__shell_mark" "$?"; }
preexec_functions+=(__shell_started)
precmd_functions=(__shell_ended $precmd_functions)
print -P '%F{8}Ctrl+D puts every command, its output and exit code where the word was. Closing the window cancels.%f'
ZSH
}

# The finished commands in the recording, in order: the line, what it printed, its exit
# code. No colours, no full-screen programs, and of a line drawn over itself the last state.
commands() {
    MARK="$2" perl -0777 -MMIME::Base64 -ne '
        my @all;
        while (/\e\]7373;$ENV{MARK};start;([A-Za-z0-9+\/=]*)\a((?:(?!\e\]7373;$ENV{MARK};).)*)\e\]7373;$ENV{MARK};end;(\d+)\a/sg) {
            my ($cmd, $out, $code) = (decode_base64($1), $2, $3);
            for ($out) {
                s/\e\[\?(?:1049|1047|47)h.*?\e\[\?(?:1049|1047|47)l//sg;
                s/\e\][^\a\e]*(?:\a|\e\\)//g; s/\e\[[0-9;:?<=>!]*[ -\/]*[@-~]//g; s/\e[()*+].//g; s/\e.//g;
                s/\r+\n/\n/g; s/^[^\n]*\r(?=[^\n])//mg;
                s/[\x00-\x08\x0b-\x1f\x7f]//g; s/\n+\z//;
            }
            push @all, "\$ $cmd\n" . (length $out ? "$out\n" : "") . "exit code $code";
        }
        exit 3 unless @all;
        print join "\n\n", @all;
    ' "$1"
}

window=$(focused_window) || land_nothing
folder=$(focused_folder "$window") || folder=$HOME
[[ -d "$folder" && -x "$folder" ]] || folder=$HOME

work=$(mktemp -d "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/shell-output.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
mark=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')
write_startup "$work" "$mark"
alacritty_popup shell-output "$SELF" --inside "$work" "$folder" || true
[[ "$(command cat "$work/status" 2>/dev/null)" == left ]] || land_nothing
commands "$work/log" "$mark" > "$work/out" || land_nothing
(( $(stat -c %s "$work/out") <= MAX_BYTES )) || land_nothing "It printed over $((MAX_BYTES / 1000)) kB, nothing pasted"

# The keyboard goes back to the text. Elsewhere the result would land in the wrong place.
timeout 2 xdotool windowactivate --sync "$window" 2>/dev/null || timeout 2 xdotool windowfocus "$window" 2>/dev/null || true
for ((i = 0; i < 40; i++)); do
    [[ "$(focused_window)" != "$window" ]] || break
    sleep 0.025
done
if [[ "$(focused_window)" != "$window" ]]; then
    printf ' ' >> "$work/out"
    xclip -selection clipboard < "$work/out" > /dev/null 2>&1
    land_nothing "The window is not in front, the result is on the clipboard"
fi
if [[ -n "${TEXT_PIPE_OUT:-}" ]]; then
    cp "$work/out" "$TEXT_PIPE_OUT"
    exit 0
fi
# The space that closed the word, as after a picked value.
printf ' ' >> "$work/out"
erase_chars "${1:-0}"
paste_file "$work/out"
