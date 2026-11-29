#!/usr/bin/env bash
# PROJECT: value-picker
# Finds what a ";;" word runs, from the AutoKey config. Used by the ";;?" menu
# (__bang_pick.sh) and by chains (__shortcut_chain.sh), so both run an entry the
# same way.
#
# Functions:
#   entry_json WORD      the .json that owns the word
#   entry_argv PY        the entry's command, NUL separated, with nothing to erase
#   entry_phrase JSON    the .txt of a phrase entry
#
# Env: AUTOKEY_DATA_DIR  where the entries live (~/.config/autokey/data)

AUTOKEY_DATA_DIR="${AUTOKEY_DATA_DIR:-$HOME/.config/autokey/data}"

# The .json whose abbreviation is WORD.
entry_json() {
    local f
    while IFS= read -r -d '' f; do
        if jq -e --arg t "$1" \
            '((.abbreviation.abbreviations // []) | index($t)) != null' "$f" > /dev/null 2>&1; then
            printf '%s\n' "$f"
            return 0
        fi
    done < <(find "$AUTOKEY_DATA_DIR" -name '*.json' -print0 2>/dev/null)
    return 1
}

# An entry's files share a name: ".lin_picker.json" goes with "lin_picker.py".
entry_file() {
    local name
    name=$(basename "$1" .json)
    printf '%s/%s.%s' "$(dirname "$1")" "${name#.}" "$2"
}

# The text of a phrase entry.
entry_phrase() { entry_file "$1" txt; }

# Every script entry runs a subprocess.Popen list of quoted strings, so take that
# list instead of matching known pickers. The erase count becomes 0: the caller
# has cleared the word, and a stale count would eat the user's own text. Entries
# name it erase; in older ones it is the first numeric argument, since set names
# and snippet names never are numbers.
entry_argv() {
    local py="$1" i argv=()
    mapfile -t argv < <(grep -m1 'subprocess\.Popen' "$py" 2>/dev/null \
        | sed -E 's/([[,] *)erase *([],])/\1"0"\2/' \
        | grep -oE '"[^"]*"' | tr -d '"')
    (( ${#argv[@]} > 0 )) && [[ -x "${argv[0]}" ]] || return 1
    for i in "${!argv[@]}"; do
        (( i == 0 )) && continue
        [[ "${argv[i]}" =~ ^[0-9]+$ ]] && { argv[i]=0; break; }
    done
    printf '%s\0' "${argv[@]}"
}

# Can a chain run this script entry? Only when its program knows SHORTCUT_CHAIN,
# which makes a cancel exit 130. ";;merge" reports a cancel as success, so the
# next word would run, and ";;?" always erases three characters.
entry_chainable() {
    local argv=()
    mapfile -d '' -t argv < <(entry_argv "$1")
    (( ${#argv[@]} > 0 )) && grep -q SHORTCUT_CHAIN "${argv[0]}" 2>/dev/null
}
