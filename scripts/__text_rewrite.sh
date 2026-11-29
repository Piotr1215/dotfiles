#!/usr/bin/env bash
# PROJECT: text-rewrite
# Hands everything written in the focused field to a filter and puts the result
# in its place: ";;claude ", ";;codex ", or any program in ~/.config/text-filters.
# It is the counterpart of the pickers: they add to the text and never read it,
# this reads all of it and replaces it.
#
# A filter is an executable file. It gets the text on stdin and prints the whole
# new text. "# prompt: yes" in it opens a box first (__text_rewrite_box.sh), and
# what is written there reaches the filter as $PROMPT.
#
# How the text is read and written depends on what has the keyboard:
#   field   a GUI text field: select all, copy, and paste over it
#   zsh     the command line, through two widgets in .zshrc, byte for byte
#   nvim    the buffer, through Neovim's own socket, undone with one u
#   agent   the prompt of Claude Code or Codex: Ctrl+G opens it in Neovim
# In any other terminal program nothing is touched.
#
# Formatted text comes back formatted: when a field's copy carries formatting,
# a filter with "# rich: yes" gets and returns HTML (__text_rewrite_rich.py). One
# without it does not run at all, since its plain result would strip the text.
#
# The text is replaced only with a result, and only if it did not change in the
# meantime; otherwise the result goes to the clipboard. The original is kept in
# ~/.local/state/text-rewrite/last until the next run.
#
# Exit: 0 replaced, 130 cancelled, 1 failed. A chain (SHORTCUT_CHAIN) stops at both.
#
# Usage: __text_rewrite.sh <chars to erase> <filter>
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/__lib_clipboard.sh
source "$SCRIPT_DIR/__lib_clipboard.sh"
# shellcheck source=scripts/__lib_alacritty_popup.sh
source "$SCRIPT_DIR/__lib_alacritty_popup.sh"

# AutoKey keeps the TMUX and TMUX_PANE of the shell that restarted it.
unset TMUX TMUX_PANE

FILTERS_DIR="${TEXT_FILTERS_DIR:-$HOME/.config/text-filters}"
RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/text-rewrite"
MAX_BYTES=200000
# The two files the zsh widgets use (text-rewrite-dump, text-rewrite-load).
ZLE_OUT="$RUNTIME_DIR/text-rewrite.line"
ZLE_IN="$RUNTIME_DIR/text-rewrite.new"

erase="${1:?chars to erase}"
filter="${2:?filter}"

umask 077
work=$(mktemp -d "$RUNTIME_DIR/text-rewrite.XXXXXX")
route="" window="" tty="" sock="" buffer="" tick="" borrowed="" kind="" rich=""

# Put back what was borrowed, whatever happened.
finish() {
    if [[ -n "$borrowed" ]]; then
        sleep 0.3
        clipboard_restore "$kind" "$work/clipboard" || true
    fi
    rm -rf -- "$work"
}
trap finish EXIT

say() { notify-send "Text rewrite" "$1" 2>/dev/null || true; echo "$1" >&2; }
fail() { leave; say "$1"; exit 1; }
cancel() { leave; exit 130; }

# The keyboard's window, also where no window manager reports an active one.
focused_window() { xdotool getactivewindow 2>/dev/null || xdotool getwindowfocus 2>/dev/null; }

# Give the keyboard back to a window and wait until it has it.
refocus() {
    local i
    timeout 2 xdotool windowactivate --sync "$1" 2>/dev/null \
        || timeout 2 xdotool windowfocus --sync "$1" 2>/dev/null || true
    for ((i = 0; i < 40; i++)); do
        [[ "$(focused_window)" == "$1" ]] && break
        sleep 0.025
    done
    sleep 0.1
}

# The terminal a window runs, or inside tmux the pane its client shows.
window_tty() {
    local pid child name="" pane
    pid=$(xdotool getwindowpid "$1" 2>/dev/null) || return 1
    for child in $(pgrep -P "$pid"); do
        name=$(ps -o tty= -p "$child" | tr -d ' ')
        [[ -n "$name" && "$name" != "?" ]] && break
    done
    [[ -n "$name" && "$name" != "?" ]] || return 1
    pane=$(tmux list-clients -F '#{client_tty} #{pane_tty}' 2>/dev/null | awk -v t="/dev/$name" '$1 == t { print $2; exit }')
    printf '%s\n' "${pane:-/dev/$name}"
}

# What has the keyboard in a terminal, from its foreground processes.
terminal_kind() {
    local programs
    programs=$(ps -o stat=,comm= -t "${1#/dev/}" | awk '$1 ~ /\+/ { print $2 }')
    if grep -qx nvim <<< "$programs"; then echo nvim
    elif grep -qxE 'claude|codex' <<< "$programs"; then echo agent
    elif [[ "$(sort -u <<< "$programs")" == zsh ]]; then echo zsh
    else return 1
    fi
}

# Neovim's socket on a terminal. The server is a child of the process on it.
nvim_sock() {
    local s pid
    for s in "$RUNTIME_DIR"/nvim.*.0; do
        [[ -S "$s" ]] || continue
        pid=${s##*/nvim.}; pid=${pid%.0}
        for pid in "$pid" "$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')"; do
            [[ -n "$pid" && "/dev/$(ps -o tty= -p "$pid" 2>/dev/null | tr -d ' ')" == "$1" ]] && { echo "$s"; return 0; }
        done
    done
    return 1
}

rpc() { timeout 5 nvim --server "$sock" --remote-expr "$1" 2>/dev/null; }

# Name the route for the window the word was typed in.
find_route() {
    local class
    class=$(xprop -id "$window" WM_CLASS 2>/dev/null || true)
    if [[ "${class,,}" != *alacritty* ]]; then route=field; return 0; fi
    tty=$(window_tty "$window") && route=$(terminal_kind "$tty")
}

# --- read -------------------------------------------------------------------

# Copy all of a field to a file. A marker put on the clipboard first tells an
# empty field, which copies nothing, from one that copied.
read_field() {
    local mark="text-rewrite-$$-$RANDOM$RANDOM" i
    printf '%s' "$mark" | xclip -selection clipboard
    xdotool key --clearmodifiers ctrl+a ctrl+c
    for ((i = 0; i < 20; i++)); do
        sleep 0.05
        xclip -selection clipboard -o > "$1" 2>/dev/null || : > "$1"
        [[ "$(head -c 60 "$1")" == "$mark"* ]] || return 0
    done
    : > "$1"
}

read_zsh() {
    local i
    rm -f "$ZLE_OUT"
    xdotool key --clearmodifiers ctrl+x ctrl+d
    for ((i = 0; i < 20; i++)); do
        sleep 0.05
        [[ -e "$ZLE_OUT" ]] && { sleep 0.05; mv "$ZLE_OUT" "$1"; return 0; }
    done
    return 1
}

read_nvim() {
    [[ "$(rpc "&buftype ==# '' && &modifiable")" == 1 ]] || return 1
    buffer=$(rpc 'bufnr()') && tick=$(rpc 'b:changedtick') || return 1
    # 'b': the lines joined by newlines, nothing added after the last one.
    [[ "$(rpc "writefile(getline(1, '\$'), '$1', 'b')")" == 0 ]]
}

# Ctrl+G puts an agent's prompt into Neovim, on the same terminal.
open_agent_prompt() {
    local i
    xdotool key --clearmodifiers ctrl+g
    for ((i = 0; i < 50; i++)); do
        sleep 0.1
        sock=$(nvim_sock "$tty") && [[ "$(rpc 'bufnr()')" =~ ^[0-9]+$ ]] && return 0
    done
    return 1
}

# Does what was just copied carry formatting? Then keep the HTML for the filter.
keep_rich() {
    local html="$work/html"
    xclip -selection clipboard -t TARGETS -o 2>/dev/null | grep -qx text/html || return 1
    xclip -selection clipboard -t text/html -o > "$html" 2>/dev/null || return 1
    "$SCRIPT_DIR/__text_rewrite_rich.py" formatted "$html" || return 1
    "$SCRIPT_DIR/__text_rewrite_rich.py" pack "$html" "$work/text" "$work/kept"
}

read_text() {
    case "$route" in
        field) read_field "$1" ;;
        zsh) read_zsh "$1" ;;
        nvim | agent) read_nvim "$1" ;;
    esac
}

# --- write ------------------------------------------------------------------

# Has the text stayed as it was read?
unchanged() {
    case "$route" in
        field | zsh) read_text "$work/now" && cmp -s "$work/plain" "$work/now" ;;
        nvim | agent) [[ "$(rpc 'bufnr()')" == "$buffer" && "$(rpc 'b:changedtick')" == "$tick" ]] ;;
    esac
}

write_text() {
    case "$route" in
        field)
            if [[ -n "$rich" ]]; then xclip -selection clipboard -t text/html < "$1"; else xclip -selection clipboard < "$1"; fi
            xdotool key --clearmodifiers ctrl+a shift+Insert
            ;;
        zsh)
            cp "$1" "$ZLE_IN"
            xdotool key --clearmodifiers ctrl+x ctrl+l
            ;;
        nvim | agent)
            rpc "luaeval('(function(a) vim.api.nvim_buf_set_lines(a[1], 0, -1, true, vim.fn.readfile(a[2], \"b\")) return 1 end)(_A)', [$buffer, '$1'])" > /dev/null
            [[ "$route" != agent ]] || nvim --server "$sock" --remote-send '<C-\><C-N>:wq<CR>'
            ;;
    esac
}

# Leave the field as it is: drop a selection that the next key would replace,
# close the editor an agent's prompt was opened in.
leave() {
    case "$route" in
        field) [[ -z "$borrowed" ]] || xdotool key --clearmodifiers Right ;;
        agent) [[ -z "$sock" ]] || nvim --server "$sock" --remote-send '<C-\><C-N>:q!<CR>' ;;
    esac
    return 0
}

# The result as it goes back: no control characters (an ESC could end a
# bracketed paste), no code fence the model put around it, and the newlines at
# the end that the original had. Fails on an empty result.
clean_result() {
    python3 -I - "$work/text" "$work/raw" "$work/result" <<'PY'
import re, sys
text, raw = (open(p, newline="", encoding="utf-8", errors="surrogateescape").read() for p in sys.argv[1:3])
out = re.sub(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]", "", raw)
fence = re.fullmatch(r"\s*```[\w-]*\n(.*?)\n?```\s*", out, re.S)
if fence and not text.lstrip().startswith("```"):
    out = fence.group(1)
out = out.rstrip("\n")
if not out.strip():
    sys.exit(1)
out += text[len(text.rstrip("\n")):]
open(sys.argv[3], "w", newline="", encoding="utf-8", errors="surrogateescape").write(out)
PY
}

run_filter() {
    if grep -qx '# prompt: yes' "$FILTERS_DIR/$filter"; then
        alacritty_popup text-rewrite "$SCRIPT_DIR/__text_rewrite_box.sh" "$work" "$FILTERS_DIR" "$filter" || true
        case "$(command cat "$work/status" 2>/dev/null)" in
            ok) ;;
            failed) fail "$filter gave no result. Your text is as it was." ;;
            *) cancel ;;
        esac
        refocus "$window"
    else
        timeout 120 "$FILTERS_DIR/$filter" < "$work/text" > "$work/raw" 2> "$work/err" \
            || fail "$filter failed: $(tail -n 1 "$work/err"). Your text is as it was."
    fi
}

[[ -x "$FILTERS_DIR/$filter" ]] || fail "No filter $filter in $FILTERS_DIR"
window=$(focused_window) || fail "No window has the keyboard"
find_route || fail "Can't read the text of this terminal program"

erase_chars "$erase"
sleep 0.15

case "$route" in
    field)
        kind=$(clipboard_save "$work/clipboard")
        borrowed=1
        ;;
    nvim) sock=$(nvim_sock "$tty") || fail "Found no socket for this Neovim" ;;
    agent) open_agent_prompt || fail "Ctrl+G opened no Neovim for this prompt" ;;
esac

read_text "$work/plain" || fail "Could not read the text (an old zsh needs: exec zsh)"
cp "$work/plain" "$work/text"
if [[ "$route" == field ]] && keep_rich; then
    rich=html
    grep -qx '# rich: yes' "$FILTERS_DIR/$filter" || fail "The text is formatted and $filter returns plain text. Nothing changed."
fi
export TEXT_KIND="${rich:-plain}"
(( $(stat -c %s "$work/text") <= MAX_BYTES )) || fail "The text is over $((MAX_BYTES / 1000)) kB"
mkdir -p "$STATE_DIR"
cp "$work/plain" "$STATE_DIR/last"
[[ -z "$rich" ]] || cp "$work/html" "$STATE_DIR/last.html"

run_filter
clean_result || fail "$filter gave an empty result. Your text is as it was."
if [[ -n "$rich" ]] && ! "$SCRIPT_DIR/__text_rewrite_rich.py" unpack "$work/result" "$work/kept" "$work/unpacked"; then
    fail "$filter dropped an image. Your text is as it was."
fi
[[ -z "$rich" ]] || mv "$work/unpacked" "$work/result"

if ! unchanged; then
    borrowed=""
    xclip -selection clipboard < "$work/result"
    leave
    say "The text changed while $filter worked. The result is on the clipboard."
    exit 1
fi
write_text "$work/result"
# The paste is asynchronous: the result has to stay on the clipboard for it.
[[ "$route" != field ]] || sleep 0.5
