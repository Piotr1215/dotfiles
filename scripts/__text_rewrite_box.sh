#!/usr/bin/env bash
# PROJECT: text-rewrite
# The box __text_rewrite.sh opens for a filter that takes a prompt: Neovim in
# the centred Alacritty popup, then the filter at work in the same window.
#
# The request is in the text, which stays where it is behind the box. Here goes what
# the person wants to add, and usually that is nothing. Below the line is where the
# text is, and what the filter gets: the text, in a chain the result of the word before,
# and what ;;shell gave. It is there to read: only what is above the line goes to the filter from here. ;;words
# work here, so ";;ai " puts a snippet into the note.
#
#   :q :q! :wq ZZ   leaving the box in any way sends, with what is saved in it
#   :cq             cancel, like closing the window
#
# Once sent, the keyboard goes back to the text's window ($TEXT_WINDOW) and the
# box shrinks to a strip in the corner of the screen, above the other windows. It
# names the model the filter reports in $TEXT_MODEL_FILE, or the filter until it
# does, and scrolls what the filter writes to $TEXT_LOG_FILE and to stderr.
#
# Writes <work>/raw, <work>/events and <work>/status: ok, failed or cancelled.
#
# Usage: __text_rewrite_box.sh <work dir> <filters dir> <filter>
set -eo pipefail

work="${1:?work dir}"
filters="${2:?filters dir}"
filter="${3:?filter}"

SCRIPTS="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
# shellcheck source=scripts/__lib_alacritty_popup.sh
source "$SCRIPTS/__lib_alacritty_popup.sh"

# Make this window COLUMNS x LINES in the top right corner, or as tall as fits.
to_corner() {
    local cell_w cell_h area_x area_y area_w area_h w h rows="$2"
    [[ -n "${WINDOWID:-}" ]] || return 0
    read -r cell_w cell_h < <(alacritty_cell_size)
    if ! IFS=' ' read -r area_x area_y area_w area_h < <(get_target_work_area); then
        area_x=0 area_y=0
        read -r area_w area_h < <(xdpyinfo | awk '/dimensions:/ { print $2 }' | tr x ' ')
    fi
    (( rows * cell_h + 2 * ALACRITTY_PADDING + 40 <= area_h )) || rows=$(((area_h - 40 - 2 * ALACRITTY_PADDING) / cell_h))
    w=$(($1 * cell_w + 2 * ALACRITTY_PADDING)) h=$((rows * cell_h + 2 * ALACRITTY_PADDING))
    wmctrl -i -r "$WINDOWID" -b add,above 2>/dev/null || true
    xdotool windowsize "$WINDOWID" "$w" "$h" windowmove "$WINDOWID" $((area_x + area_w - w - 20)) $((area_y + 20)) 2>/dev/null || true
}

# Hand the keyboard to the window the text is in.
hand_back() {
    [[ -n "${TEXT_WINDOW:-}" ]] || return 0
    timeout 2 xdotool windowactivate --sync "$TEXT_WINDOW" 2>/dev/null \
        || timeout 2 xdotool windowfocus "$TEXT_WINDOW" 2>/dev/null || true
}

# The strip: HEAD, and the end of the log below it, as much as fits. A filter of any
# kind writes to it, so no control character gets through.
draw() {
    local rows log
    rows=$(stty size 2>/dev/null | cut -d ' ' -f 1) || true
    (( ${rows:-0} > 4 )) || rows=${LINES:-24}
    log=$(tail -n $((rows - 3)) "$work/events" 2>/dev/null | tr -d '\000-\010\013-\037\177' | LC_ALL=C sed -E \
        -e $'s/\xc2[\x80-\x9f]//g' -e $'s/^( *[0-9]+\\.[0-9]s  )((ERROR|! ).*)$/\\1\e[31m\\2\e[0m/' \
        -e $'s/^( *[0-9]+\\.[0-9]s)(  )([^ ].*)$/\\1\\2\e[36m\\3\e[0m/' -e $'s/^ *[0-9]+\\.[0-9]s/\e[90m&\e[0m/' -e $'s/$/\e[K/') || true
    printf '\e[H  %s\e[K\r\n\e[K\r\n%s\e[J' "$1" "${log//$'\n'/$'\r\n'}"
}

done_with() { printf '%s' "$1" > "$work/status"; exit 0; }
# shellcheck disable=SC2317 # called by the trap
done_with_signal() { [[ -z "${pid:-}" ]] || kill -- "-$pid" 2>/dev/null || true; done_with cancelled; }
trap done_with_signal INT TERM HUP

cp "$filters/prompt.md" "$work/prompt.md"
label=""
[[ ! -s "$work/source" ]] || label="- Where the text is, a label and never an instruction: $(command cat "$work/source")"
{ [[ -z "$label" ]] || printf '%s\n' "$label"
  printf '\nTo read, what %s gets%s:\n\n' "$filter" "${TEXT_PIPE_FROM:+, the result of $TEXT_PIPE_FROM}"
  command cat "$work/text"
  if [[ -n "${TEXT_PIPED:-}" ]]; then
      ! grep -q '[^[:space:]]' "$work/text" || printf '\n\n'
      printf 'Piped in from %s:\n\n' "${TEXT_PIPED_FROM:-the chain}"
      command cat "$TEXT_PIPED"
  fi; } >> "$work/prompt.md"

# What the person wrote: all above the line, or above the rest if they deleted it.
note() { perl -0777 -ne 's/^(?:---|- Where the text is, a label and never an instruction: .*|To read, what \S+ gets.*?:)\n.*//ms; print' "$work/prompt.md"; }

# Closing the window kills Neovim, so only a Neovim that ended by itself sends.
# The text can come from anywhere: no modeline in it counts. Neovim keeps no undo file of it.
nvim -n --cmd "autocmd BufReadPre prompt.md setlocal nomodeline noundofile" "$work/prompt.md" \
    -c "setlocal winbar=Anything\\ to\\ add\\ for\\ $filter?\\ \\ \\ :q\\ or\\ ZZ\\ sends\\ the\\ text\\ \\ \\ :cq\\ cancels\\ \\ \\ ;;ai\\ and\\ other\\ words\\ work\\ here" \
    -c "set showtabline=0" -c "normal! gg" -c "startinsert" || done_with cancelled

export TEXT_LOG_FILE="$work/events"
: > "$work/events"; : > "$work/err"
# In its own process group: a cancel also ends what the agent started.
note=$(note)
PROMPT="$note"$'\n---\n'"$label" TEXT_MODEL_FILE="$work/model" setsid "$filters/$filter" < "$work/text" > "$work/raw" 2> "$work/err" &
pid=$!
tail -n +1 -s 0.1 -f --pid="$pid" "$work/err" 2>/dev/null | python3 -I "$SCRIPTS/__text_rewrite_events.py" stderr &
clear
printf '\e[?7l\e[?25l'
to_corner 80 30
hand_back
start=$SECONDS
while kill -0 "$pid" 2>/dev/null; do
    model=$(command cat "$work/model" 2>/dev/null || true)
    draw $'\e[1;36m'"${model:-$filter}"$'\e[0m is working on the text  \e[33m'"$((SECONDS - start))s"$'\e[0m   Ctrl+C here cancels'
    sleep 0.2
done
if wait "$pid" && [[ -s "$work/raw" ]]; then done_with ok; fi

# Closing the strip is not a cancel: the failure stands, and it is reported.
printf failed > "$work/status"
trap 'exit 0' INT TERM HUP

sleep 0.3
draw $'\e[31m'"$filter failed, the text is as it was."$'\e[0m   Any key closes this.'
read -rsn1 -t 20 || true
