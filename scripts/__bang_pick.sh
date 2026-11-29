#!/usr/bin/env bash
# PROJECT: value-picker
# ";;?" discovery menu. Shows every ";;" abbreviation in rofi (global, not
# terminal-bound) and EXECUTES the chosen one, so it behaves like having typed
# the trigger directly:
#   - phrase entry -> types the phrase text (its paired .txt)
#   - picker script -> runs __value_picker.sh for that set (erase 0, since the
#     ";;?" trigger is already cleaned below)
#
# So: forget a binding -> type ";;?" -> pick from the list -> it runs.
set -eo pipefail

DOTFILES="/home/decoder/dev/dotfiles"
BINDINGS="$DOTFILES/scripts/__show_autokey_bindings.sh"

# shellcheck source=/dev/null
source "$DOTFILES/scripts/__lib_clipboard.sh"
# shellcheck source=/dev/null
source "$DOTFILES/scripts/__lib_shortcut_entry.sh"

selection=$("$BINDINGS" --bang-rofi) || exit 0
[[ -z "$selection" ]] && exit 0

# Column 1 of the aligned line is the trigger, e.g. ";;awsid".
trigger="${selection%% *}"
[[ -z "$trigger" ]] && exit 0

# Find the AutoKey JSON that owns this trigger.
json=$(entry_json "$trigger") || true

[[ -z "$json" ]] && { notify-send "Bang menu" "No entry for $trigger"; exit 1; }

entry_type=$(jq -r '.type // "phrase"' "$json")
# Erase the ";;?" that launched this menu (3 chars), after rofi has closed so it
# never races AutoKey's own key injection.
xdotool key --clearmodifiers BackSpace BackSpace BackSpace

case "$entry_type" in
    phrase)
        txt=$(entry_phrase "$json")
        [[ -f "$txt" ]] || { notify-send "Bang menu" "Missing phrase: $(basename "$txt")"; exit 1; }
        # Paste, never type. A multi-line phrase typed with xdotool turns every
        # newline into a real Enter, which submits the prompt (or executes the
        # line in a terminal) halfway through the text. AutoKey's own sendMode
        # for these phrases is <shift>+<insert> for exactly this reason.
        paste_file "$txt"
        ;;
    script)
        # The entry's own command, with nothing to erase: the trigger was cleaned above.
        py=$(entry_file "$json" py)
        mapfile -d '' -t argv < <(entry_argv "$py")
        if (( ${#argv[@]} > 0 )); then
            "${argv[@]}"
        else
            notify-send "Bang menu" "Cannot auto-run script: $(basename "$py")"
            exit 1
        fi
        ;;
    *)
        notify-send "Bang menu" "Unknown entry type: $entry_type"
        exit 1
        ;;
esac
