#!/usr/bin/env bash
# PROJECT: value-picker
# Runs a chain of ";;" words typed with no space between them, left to right, as
# if each had been typed and closed with its own space:
#   ";;lin;;dot;;claude " adds an issue, adds a path, then Claude gets all of it.
#
# Every word takes the text in the field and leaves text in the field, so a word
# needs to know nothing about the others. Words next to each other that rewrite the
# text are a pipe: the result of one is the text of the next, and only the last one
# lands (TEXT_PIPE_OUT and TEXT_PIPE_IN, see __text_rewrite.sh). The entries call this (see
# manage_shortcut.sh, write_entry_py): AutoKey fires only the last word and
# erases nothing.
#
# Nothing is touched until every word is known. The chain stops at a step that
# is cancelled (a picker's Esc, the box's :cq) or fails, and the text stays as
# the last finished step left it. A result still in the pipe goes to the clipboard.
#
# Usage: __shortcut_chain.sh <chars to erase> <;;a;;b;;c>
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/__lib_clipboard.sh
source "$SCRIPT_DIR/__lib_clipboard.sh"
# shellcheck source=scripts/__lib_shortcut_entry.sh
source "$SCRIPT_DIR/__lib_shortcut_entry.sh"

erase="${1:?chars to erase}"
chain="${2:?chain}"

# A picker restores the clipboard in the background. The wait between steps is
# longer, so one step's restore can't replace what the next one just copied.
RESTORE_DELAY=0.3
STEP_DELAY="${SHORTCUT_CHAIN_STEP_DELAY:-0.6}"

refuse() {
    notify-send "Shortcut chain" "$1" 2>/dev/null || true
    echo "$1" >&2
    exit 1
}

mapfile -t words < <(grep -oE ';;[^;[:space:]]+' <<< "$chain")
if (( ${#words[@]} < 2 )) || [[ "$(printf '%s' "${words[@]}")" != "$chain" ]]; then
    refuse "Not a chain: $chain"
fi

kinds=()
targets=()
for word in "${words[@]}"; do
    json=$(entry_json "$word") || refuse "No shortcut $word, nothing changed"
    if [[ "$(jq -r '.type // "phrase"' "$json")" == phrase ]]; then
        target=$(entry_phrase "$json")
        [[ -f "$target" ]] || refuse "$word has no text, nothing changed"
        kinds+=(phrase)
    else
        target=$(entry_file "$json" py)
        if ! { entry_chainable "$target" && entry_argv "$target" > /dev/null; }; then
            refuse "$word can't be part of a chain, nothing changed"
        fi
        kinds+=(script)
    fi
    targets+=("$target")
done

# Steps read SHORTCUT_CHAIN to report a cancel as exit 130.
export SHORTCUT_CHAIN=1 VALUE_PICKER_RESTORE_DELAY="$RESTORE_DELAY"

# Does this word rewrite the text?
rewrites() {
    local argv
    [[ "${kinds[$1]:-}" == script ]] || return 1
    mapfile -d '' -t argv < <(entry_argv "${targets[$1]}")
    [[ "${argv[0]##*/}" == __text_rewrite.sh ]]
}

# The chain stops. What the last finished step wrote is not in the field, so keep it.
stop() {
    if [[ -n "${TEXT_PIPE_IN:-}" && -s "$TEXT_PIPE_IN" && ! -e "$TEXT_PIPE_IN.kept" ]]; then
        xclip -selection clipboard < "$TEXT_PIPE_IN" > /dev/null 2>&1
        notify-send "Shortcut chain" "${words[$1]} stopped. The result of ${words[$1 - 1]} is on the clipboard." 2>/dev/null || true
    fi
    exit 0
}

umask 077
pipe=$(mktemp -d "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/shortcut-chain.XXXXXX")
trap 'rm -rf -- "$pipe"' EXIT

erase_chars "$erase"
for i in "${!words[@]}"; do
    (( i == 0 )) || sleep "$STEP_DELAY"
    # A step that runs long waits for the text to be in front before the next.
    if (( i + 1 < ${#words[@]} )); then export SHORTCUT_CHAIN_MORE=1; else unset SHORTCUT_CHAIN_MORE; fi
    if [[ "${kinds[i]}" == phrase ]]; then
        paste_file "${targets[i]}"
    else
        if [[ -n "${TEXT_PIPE_OUT:-}" ]]; then export TEXT_PIPE_IN="$TEXT_PIPE_OUT" TEXT_PIPE_FROM="${words[i - 1]}"; else unset TEXT_PIPE_IN TEXT_PIPE_FROM; fi
        if rewrites "$i" && rewrites $((i + 1)); then export TEXT_PIPE_OUT="$pipe/$i"; else unset TEXT_PIPE_OUT; fi
        mapfile -d '' -t argv < <(entry_argv "${targets[i]}")
        "${argv[@]}" || stop "$i"
    fi
done
