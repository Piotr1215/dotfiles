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
#   agent   the prompt of Claude Code or Codex: Ctrl+G opens it in Neovim, once
#           to read it and once to write it, and not while the filter works
# In any other terminal program nothing is touched.
#
# The wait for a filter blocks nothing. After the box is sent the keyboard goes
# back to the text's window, and from there to anywhere: in tmux the keys go to
# the text's own pane, shown or not. A field has to be in front to be written,
# so the result waits until its window is.
#
# Formatted text comes back formatted: when a field's copy carries formatting,
# a filter with "# rich: yes" gets and returns HTML (__text_rewrite_rich.py). One
# without it does not run at all, since its plain result would strip the text.
#
# The text is replaced only with a result, and only if it did not change in the
# meantime; otherwise the result goes to the clipboard. The original is kept in
# ~/.local/state/text-rewrite/last until the next run, and so is what the strip
# showed (last.events). log next to them has a line for each run: how it ended, how
# long it took and the sizes, never the text.
#
# The filter gets the folder of the shell, the agent or the Neovim the text is in as
# $TEXT_CWD, empty for a field, and facts about where it is in $TEXT_CONTEXT.
#
# In a chain a word can pass its result on ($TEXT_PIPE_OUT), and the text stays as it is.
# The next one works on that ($TEXT_PIPE_IN) and replaces the text only if it is still the
# one the first word read (beside it, as <file>.text).
#
# What ;;shell gave in a chain is in $TEXT_PIPED. A filter with "# piped: yes" gets it
# apart from the text, and only what it returns lands. When it returns the text as it
# was it had nothing to say: nothing lands, and what was piped in is on the clipboard.
# Any other filter gets it after the text, as a program gets a pipe.
#
# Exit: 0 replaced, 130 cancelled, 1 failed. A chain (SHORTCUT_CHAIN) stops at both.
#
# Usage: __text_rewrite.sh <chars to erase> <filter>
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/__lib_clipboard.sh
source "$SCRIPT_DIR/__lib_clipboard.sh"
# shellcheck source=scripts/__lib_focus.sh
source "$SCRIPT_DIR/__lib_focus.sh"
# shellcheck source=scripts/__lib_alacritty_popup.sh
source "$SCRIPT_DIR/__lib_alacritty_popup.sh"

# AutoKey keeps the TMUX and TMUX_PANE of the shell that restarted it.
unset TMUX TMUX_PANE

FILTERS_DIR="${TEXT_FILTERS_DIR:-$HOME/.config/text-filters}"
RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/text-rewrite"
MAX_BYTES=200000
# Room for a note and the text it goes with.
BOX_LINES=40
# The two files the zsh widgets use (text-rewrite-dump, text-rewrite-load).
ZLE_OUT="$RUNTIME_DIR/text-rewrite.line"
ZLE_IN="$RUNTIME_DIR/text-rewrite.new"
# The line a buffer's text starts on, as a Vim expression. Above a prompt Claude
# Code puts its last reply, as comments it drops on save, and a blank line: that
# is not the text.
TEXT_START="getline(1) =~# '^# .* Claude.s last response (' ? map([match(getline(1, '\$'), '^# \%u2500\{3} Write your reply below this line \%u2500\{26}\$') + 2], {_, n -> n + (n > 1 && n <= line('\$') && getline(n) ==# '')})[0] : 1"

# In the box the text ends above the line: what is below it is there to read.
TEXT_END="expand('%:p') =~# '/text-rewrite\\.[^/]*/prompt\\.md\$' && index(getline(1, '\$'), '---') > 0 ? index(getline(1, '\$'), '---') : line('\$')"

erase="${1:?chars to erase}"
filter="${2:?filter}"

umask 077
work=$(mktemp -d "$RUNTIME_DIR/text-rewrite.XXXXXX")
given="${TEXT_PIPED:-}" route="" window="" tty="" pane="" sock="" buffer="" tick="" first=1 last="" borrowed="" kind="" rich="" ending=""

# Put back what was borrowed, whatever happened.
finish() {
    local code=$?
    if [[ -z "$ending" ]]; then
        ending="stopped, exit $code"
        say "$filter stopped before it was done."
    fi
    log_run || true
    if [[ -n "$borrowed" ]]; then
        sleep 0.3
        clipboard_restore "$kind" "$work/clipboard" || true
    fi
    rm -rf -- "$work"
}
trap finish EXIT

# One line for this run. A step that ends in silence can't be told from one that never ran.
log_run() {
    local size_in size_out model asked=-
    size_in=$(($(stat -c %s "$work/text" 2>/dev/null || echo 0) + $(stat -c %s "${TEXT_PIPED:-/dev/null}" 2>/dev/null || echo 0)))
    size_out=$(stat -c %s "$work/result" 2>/dev/null || echo 0)
    model=$(head -n 1 "$work/model" 2>/dev/null || true)
    [[ ! -e "$work/prompt.md" ]] || asked=$(perl -CSD -0777 -ne 's/^(?:---|- Where the text is, a label and never an instruction: .*|To read, what \S+ gets.*?:)\n.*//ms; s/\A\s+|\s+\z//g; print length' "$work/prompt.md")
    mkdir -p "$STATE_DIR"
    [[ ! -s "$work/events" ]] || cp "$work/events" "$STATE_DIR/last.events"
    { tail -n 499 "$STATE_DIR/log" 2>/dev/null || true
      printf '%s %s %s %ss %s>%s bytes note=%s model=%s chain=%s %s\n' "$(date +%FT%T)" "$filter" "${route:-none}" "$SECONDS" \
          "$size_in" "$size_out" "$asked" "${model:--}" "${SHORTCUT_CHAIN:-0}" "${ending//$'\n'/ }"; } > "$STATE_DIR/log.$$"
    mv "$STATE_DIR/log.$$" "$STATE_DIR/log"
}

say() { notify-send "Text rewrite" "$1" 2>/dev/null || true; echo "$1" >&2; }
fail() { ending="failed: $1"; leave; say "$1"; exit 1; }
cancel() { ending=cancelled; leave; exit 130; }
# The result can't be put in place: it goes to the clipboard.
to_clipboard() {
    ending="clipboard: $1"
    xclip -selection clipboard < "$work/result"
    [[ -z "${TEXT_PIPE_IN:-}" ]] || : > "$TEXT_PIPE_IN.kept"
    [[ -z "$given" ]] || : > "$given.kept"
    say "$2"
    exit 1
}

# Press keys (ctrl+g) in the text's terminal: in its tmux pane, else in its window.
press() {
    if [[ -n "$pane" ]]; then tmux send-keys -t "$pane" "${@//ctrl+/C-}"
    else xdotool key --clearmodifiers "$@"
    fi
}

# Is the text in front: its window, and in tmux its pane or popup?
in_front() {
    local shown
    [[ "$(focused_window)" == "$window" ]] || return 1
    [[ -n "$tty" ]] || return 0
    shown=$(window_tty "$window") && [[ "$shown" == "$tty${pane:+ $pane}" ]]
}

# Wait until the text is in front again, for ten minutes, and say what waits.
wait_in_front() {
    local i
    # A window that just closed leaves the keyboard unassigned for a moment.
    for ((i = 0; i < 5; i++)); do in_front && return 0; sleep 0.1; done
    say "$1"
    for ((i = 0; i < 2000; i++)); do
        in_front && { sleep 0.2; return 0; }
        sleep 0.3
    done
    return 1
}

# Can the text be written while something else has the keyboard?
reachable() { [[ -n "$pane" || "$route" == nvim ]]; }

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
    # The box is Alacritty too, under its own name.
    if [[ "${class,,}" != *alacritty* && "${class,,}" != *text-rewrite* ]]; then route=field; return 0; fi
    read -r tty pane < <(window_tty "$window") && route=$(terminal_kind "$tty")
}

# One short line without control characters or double quotes.
plain_label() { tr -d '[:cntrl:]"' | iconv -c -f UTF-8 -t UTF-8 | python3 -I -c 'import sys; sys.stdout.write(sys.stdin.read()[:120])'; }

# The process of NAME in the foreground of the terminal.
foreground() { ps -o pid=,stat=,comm= -t "${tty#/dev/}" | awk -v name="$1" '$2 ~ /\+/ && $3 ~ "^(" name ")$" { print $1, $3; exit }'; }

# The folder of the shell, the agent or the Neovim the text is in. A field has none.
session_folder() {
    local pid
    case "$route" in
        zsh | agent)
            read -r pid _ < <(foreground "$([[ "$route" == zsh ]] && echo zsh || echo 'claude|codex')") || return 0
            readlink "/proc/$pid/cwd" || true
            ;;
        nvim) rpc 'getcwd()' ;;
    esac
}

# Where the text is, for the prompt. A page writes its own title, so a title only
# goes in as a quoted label.
describe_source() {
    local app title program folder
    folder=$(session_folder | sed "s#^$HOME#~#" | plain_label)
    case "$route" in
        field)
            app=$(xprop -id "$window" WM_CLASS 2>/dev/null | sed -nE 's/.*"([^"]*)"$/\1/p' | plain_label)
            title=$(xdotool getwindowname "$window" 2>/dev/null | plain_label)
            printf '%s' "${app:-an app}${title:+, \"$title\"}"
            ;;
        zsh)
            printf 'a zsh command line in "%s"' "$folder"
            ;;
        nvim) printf 'Neovim, file "%s", type "%s"' "$(rpc 'expand("%:~")' | plain_label)" "$(rpc '&filetype' | plain_label)" ;;
        agent)
            read -r _ program < <(foreground 'claude|codex') || true
            printf 'the prompt a person is writing for the coding agent %s in "%s"' "${program:-of a terminal}" "$folder"
            ;;
    esac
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
    # Not ctrl+d: on an empty line zsh ends at any key that ends with it.
    press ctrl+x ctrl+a
    for ((i = 0; i < 20; i++)); do
        sleep 0.05
        [[ -e "$ZLE_OUT" ]] && { sleep 0.05; mv "$ZLE_OUT" "$1"; return 0; }
    done
    return 1
}

read_nvim() {
    [[ "$(rpc "&buftype ==# '' && &modifiable")" == 1 ]] || return 1
    buffer=$(rpc 'bufnr()') && tick=$(rpc 'b:changedtick') && first=$(rpc "$TEXT_START") && last=$(rpc "$TEXT_END") || return 1
    # 'b': the lines joined by newlines, nothing added after the last one.
    [[ "$(rpc "writefile(getline($first, $last), '$1', 'b')")" == 0 ]]
}

# Ctrl+G puts an agent's prompt into Neovim, on the same terminal.
open_agent_prompt() {
    local i
    press ctrl+g
    for ((i = 0; i < 100; i++)); do
        sleep 0.05
        sock=$(nvim_sock "$tty") && [[ "$(rpc 'bufnr()')" =~ ^[0-9]+$ ]] && return 0
    done
    sock=""
    return 1
}

# Close that Neovim, saving nothing, and wait until the agent has its terminal back.
close_agent_prompt() {
    local i
    nvim --server "$sock" --remote-send '<C-\><C-N>:qa!<CR>'
    for ((i = 0; i < 60; i++)); do
        sleep 0.05
        [[ "$(terminal_kind "$tty")" != agent ]] || { sock=""; return 0; }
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
        nvim) read_nvim "$1" ;;
        agent) open_agent_prompt && read_nvim "$1" ;;
    esac
}

# --- write ------------------------------------------------------------------

# A field is copied and pasted through the clipboard, and selected for both. Take
# the clipboard, and let go of both: the next key would replace a selection.
borrow() { kind=$(clipboard_save "$work/clipboard"); borrowed=1; }
let_go() {
    xdotool key --clearmodifiers Right
    clipboard_restore "$kind" "$work/clipboard" || true
    borrowed=""
}

trimmed() { perl -0777 -pe 's/\s+\z//' "$1"; }

# Has the text stayed as it was read?
unchanged() {
    case "$route" in
        field) borrow && read_text "$work/now" && cmp -s "$work/plain" "$work/now" ;;
        zsh) read_text "$work/now" && cmp -s "$work/plain" "$work/now" ;;
        # Codex drops the spaces at the end each time its editor closes.
        agent) read_text "$work/now" && cmp -s <(trimmed "$work/plain") <(trimmed "$work/now") ;;
        nvim) [[ "$(rpc 'bufnr()')" == "$buffer" && "$(rpc 'b:changedtick')" == "$tick" ]] ;;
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
            press ctrl+x ctrl+l
            ;;
        nvim | agent)
            rpc "luaeval('(function(a) vim.api.nvim_buf_set_lines(a[1], a[3] - 1, a[4], true, vim.fn.readfile(a[2], \"b\")) return 1 end)(_A)', [$buffer, '$1', $first, $last])" > /dev/null
            [[ "$route" != agent ]] || nvim --server "$sock" --remote-send '<C-\><C-N>:wq<CR>'
            ;;
    esac
}

# Leave the field as it is: drop a selection that the next key would replace,
# close the editor an agent's prompt was opened in.
leave() {
    case "$route" in
        field) [[ -z "$borrowed" ]] || xdotool key --clearmodifiers Right ;;
        agent) [[ -z "$sock" ]] || close_agent_prompt || true ;;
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
        POPUP_LINES=$BOX_LINES TEXT_WINDOW=$window alacritty_popup text-rewrite "$SCRIPT_DIR/__text_rewrite_box.sh" "$work" "$FILTERS_DIR" "$filter" || true
        case "$(command cat "$work/status" 2>/dev/null)" in
            ok) ;;
            failed) fail "$filter failed: $(tail -n 1 "$work/err" | cut -c 1-160). Your text is as it was." ;;
            *) cancel ;;
        esac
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
    field) borrow ;;
    nvim) sock=$(nvim_sock "$tty") || fail "Found no socket for this Neovim" ;;
esac

read_text "$work/plain" || fail "Could not read the text (an old zsh needs: exec zsh)"
[[ "$route" != agent ]] || close_agent_prompt || fail "The editor of this prompt did not close"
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

if [[ -n "${TEXT_PIPE_IN:-}" ]]; then
    if ! cmp -s <(trimmed "$TEXT_PIPE_IN.text") <(trimmed "$work/plain"); then
        fail "The text changed while the chain worked. Nothing is replaced."
    fi
    cp "$TEXT_PIPE_IN" "$work/text"
fi
if [[ -n "${TEXT_PIPED:-}" ]] && ! grep -qx '# piped: yes' "$FILTERS_DIR/$filter"; then
    [[ -z "$rich" ]] || fail "The text is formatted and $filter takes no pipe. Nothing changed."
    ! grep -q '[^[:space:]]' "$work/text" || printf '\n' >> "$work/text"
    grep -q '[^[:space:]]' "$work/text" || : > "$work/text"
    command cat "$TEXT_PIPED" >> "$work/text"
    unset TEXT_PIPED
fi
(( $(stat -c %s "$work/text") + $(stat -c %s "${TEXT_PIPED:-/dev/null}") <= MAX_BYTES )) || fail "The text is over $((MAX_BYTES / 1000)) kB"
[[ "$route" != field ]] || let_go
describe_source > "$work/source" || true
TEXT_CWD=$(session_folder) || TEXT_CWD=""
TEXT_CONTEXT=$(window_context "$window" "$pane" "$TEXT_CWD") || TEXT_CONTEXT=""
export TEXT_CWD TEXT_CONTEXT
run_filter
if ! clean_result; then
    # An empty field that stays empty is an answer too, when something was piped in.
    if [[ -z "${TEXT_PIPED:-}" ]] || grep -q '[^[:space:]]' "$work/text"; then fail "$filter gave an empty result. Your text is as it was."; fi
    : > "$work/result"
fi
same=""
if cmp -s "$work/text" "$work/result"; then same=" unchanged"; fi
if [[ -n "$rich" ]] && ! "$SCRIPT_DIR/__text_rewrite_rich.py" unpack "$work/result" "$work/kept" "$work/unpacked"; then
    fail "$filter dropped an image. Your text is as it was."
fi
if [[ -n "${TEXT_PIPE_OUT:-}" ]]; then
    cp "$work/plain" "$TEXT_PIPE_OUT.text"
    cp "$work/result" "$TEXT_PIPE_OUT"
    ending="passed on$same"
    wait_in_front "$filter is done. The chain goes on when you are back." || { ending="$ending, the chain waited in vain"; exit 1; }
    exit 0
fi
if [[ -n "${TEXT_PIPED:-}" ]] && cmp -s <(trimmed "$work/text") <(trimmed "$work/result") && [[ -z "${TEXT_PIPE_IN:-}" ]]; then
    ending="nothing to say"
    xclip -selection clipboard < "$TEXT_PIPED"
    say "$filter had nothing to say. What ${TEXT_PIPED_FROM:-the chain} gave is on the clipboard."
    exit 0
fi
[[ -z "$rich" ]] || mv "$work/unpacked" "$work/result"

if ! reachable && ! wait_in_front "$filter is done. The text lands when you are back."; then
    to_clipboard "never in front" "The result of $filter is on the clipboard."
fi
if ! unchanged; then
    leave
    borrowed=""
    to_clipboard "the text changed" "The text changed while $filter worked. The result is on the clipboard."
fi
write_text "$work/result"
ending="landed$same"
# A program may well have nothing to change, an answer to a request should have.
if [[ -n "$same" ]] && grep -qx '# prompt: yes' "$FILTERS_DIR/$filter"; then say "$filter sent the text back unchanged."; fi
# The paste is asynchronous: the result has to stay on the clipboard for it.
[[ "$route" != field ]] || sleep 0.5
# The next word of a chain types where the keyboard is.
[[ -z "${SHORTCUT_CHAIN_MORE:-}" ]] || wait_in_front "$filter is done. The chain goes on when you are back." || { ending="$ending, the chain waited in vain"; exit 1; }
