#!/usr/bin/env bash
# PROJECT: value-picker
# Runs a chain of ";;" words typed with no space between them, left to right, as
# if each had been typed and closed with its own space:
#   ";;lin;;dot;;claude " adds an issue, adds a path, then Claude gets all of it.
#
# Every word takes the text in the field and leaves text in the field, so a word
# needs to know nothing about the others. The entries call this (see manage_shortcut.sh,
# write_entry_py): AutoKey fires only the last word and erases nothing.
#
# Words that rewrite the text are a pipe, and only the last one lands:
#   - next to each other, the result of one is the text of the next (TEXT_PIPE_OUT and
#     TEXT_PIPE_IN, see __text_rewrite.sh)
#   - what ;;shell gives is piped into the next word that rewrites, beside the text and
#     never into the field (TEXT_PIPED). With no such word after it, it lands.
# Words that type for the person, a picker or a phrase, type into the text as ever.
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

# Does the word run this program?
runs() {
    local argv
    [[ "${kinds[$1]:-}" == script ]] || return 1
    mapfile -d '' -t argv < <(entry_argv "${targets[$1]}")
    [[ "${argv[0]##*/}" == "$2" ]]
}
rewrites() { runs "$1" __text_rewrite.sh; }
gives() { runs "$1" __shell_output.sh; }

# Does a later word take what this one gives?
passes_on() {
    local next=$(($1 + 1))
    if gives "$1"; then
        while (( next < ${#words[@]} )); do
            if rewrites "$next"; then return 0; fi
            next=$((next + 1))
        done
        return 1
    fi
    rewrites "$1" || return 1
    while gives "$next"; do next=$((next + 1)); done
    rewrites "$next"
}

# The chain stops. What is still in the pipe is not in the field, so keep it.
stop() {
    local from=""
    if [[ -s "$result" && ! -e "$result.kept" ]]; then
        command cat "$result" >> "$pipe/rest"
        from=$result_from
    fi
    if [[ -s "$given" && ! -e "$given.kept" ]]; then
        [[ -z "$from" ]] || printf '\n\n' >> "$pipe/rest"
        command cat "$given" >> "$pipe/rest"
        from="${from:+$from and }$given_from"
    fi
    if [[ -n "$from" ]]; then
        xclip -selection clipboard < "$pipe/rest" > /dev/null 2>&1
        notify-send "Shortcut chain" "${words[$1]} stopped. The result of $from is on the clipboard." 2>/dev/null || true
    fi
    exit 0
}

umask 077
pipe=$(mktemp -d "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/shortcut-chain.XXXXXX")
trap 'rm -rf -- "$pipe"' EXIT
# What is in the pipe: the result of a word that rewrote, and what ;;shell gave.
result="" result_from="" given="$pipe/given" given_from=""

erase_chars "$erase"
for i in "${!words[@]}"; do
    (( i == 0 )) || sleep "$STEP_DELAY"
    # A step that runs long waits for the text to be in front before the next.
    if (( i + 1 < ${#words[@]} )); then export SHORTCUT_CHAIN_MORE=1; else unset SHORTCUT_CHAIN_MORE; fi
    if [[ "${kinds[i]}" == phrase ]]; then
        paste_file "${targets[i]}"
    else
        unset TEXT_PIPE_IN TEXT_PIPE_FROM TEXT_PIPE_OUT TEXT_PIPED TEXT_PIPED_FROM
        if rewrites "$i"; then
            [[ -z "$result" ]] || export TEXT_PIPE_IN="$result" TEXT_PIPE_FROM="$result_from"
            [[ ! -s "$given" ]] || export TEXT_PIPED="$given" TEXT_PIPED_FROM="$given_from"
        fi
        if passes_on "$i"; then export TEXT_PIPE_OUT="$pipe/$i"; fi
        mapfile -d '' -t argv < <(entry_argv "${targets[i]}")
        "${argv[@]}" || stop "$i"
        if rewrites "$i"; then
            result="${TEXT_PIPE_OUT:-}" result_from="${words[i]}" given_from=""
            rm -f "$given"
        elif [[ -n "${TEXT_PIPE_OUT:-}" ]]; then
            [[ ! -s "$given" ]] || printf '\n\n' >> "$given"
            command cat "$TEXT_PIPE_OUT" >> "$given"
            given_from+="${words[i]}"
        fi
    fi
done
