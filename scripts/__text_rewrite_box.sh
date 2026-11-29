#!/usr/bin/env bash
# PROJECT: text-rewrite
# The box __text_rewrite.sh opens for a filter that takes a prompt: Neovim in
# the centred Alacritty popup, then the filter at work in the same window.
#
# The upper window is the prompt. It starts with an empty line for the request
# and the rules for the text below it, all of it sent and all of it editable.
# The lower window shows the text, read only. ;;words work in the upper one, so
# ";;ai " puts a snippet into the prompt.
#
#   ZZ or :wq   send        :cq or an unsaved quit   cancel
#
# Writes <work>/raw and <work>/status: ok, failed or cancelled.
#
# Usage: __text_rewrite_box.sh <work dir> <filters dir> <filter>
set -eo pipefail

work="${1:?work dir}"
filters="${2:?filters dir}"
filter="${3:?filter}"

done_with() { printf '%s' "$1" > "$work/status"; exit 0; }
# shellcheck disable=SC2317 # called by the trap
done_with_signal() { [[ -z "${pid:-}" ]] || kill "$pid" 2>/dev/null; done_with cancelled; }
trap done_with_signal INT TERM HUP

cp "$filters/prompt.md" "$work/prompt.md"
cp "$work/plain" "$work/original"

# "only" closes the text's window first, so one ZZ leaves the editor.
nvim -n "$work/prompt.md" \
    -c "setlocal winbar=ZZ\\ sends\\ to\\ $filter\\ \\ \\ :cq\\ cancels\\ \\ \\ ;;ai\\ and\\ other\\ words\\ work\\ here" \
    -c "autocmd BufWritePost <buffer> call writefile([], '$work/sent')" \
    -c "autocmd QuitPre <buffer> silent! only!" \
    -c "belowright split $work/original" \
    -c "setlocal readonly nomodifiable winbar=The\\ text" \
    -c "wincmd p" -c "normal! gg" -c "startinsert" || done_with cancelled
[[ -e "$work/sent" ]] || done_with cancelled

PROMPT=$(command cat "$work/prompt.md") "$filters/$filter" < "$work/text" > "$work/raw" 2> "$work/err" &
pid=$!
clear
start=$SECONDS
while kill -0 "$pid" 2>/dev/null; do
    printf '\r\n\e[1A  \e[1;36m%s\e[0m is working on the text  \e[33m%ss\e[0m   Ctrl+C cancels ' "$filter" "$((SECONDS - start))"
    sleep 0.2
done
if wait "$pid" && [[ -s "$work/raw" ]]; then done_with ok; fi

printf '\n\n  \e[31m%s failed, the text is as it was.\e[0m\n\n' "$filter"
tail -n 8 "$work/err"
printf '\n  Any key closes this.'
read -rsn1 || true
done_with failed
