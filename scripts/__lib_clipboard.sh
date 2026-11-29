#!/usr/bin/env bash
# PROJECT: value-picker
# Borrowing the clipboard for a paste, sourced by the ";;" scripts. Contents
# move through files, never through "$(...)", which drops trailing newlines.
#
# Functions:
#   clipboard_kind             what the clipboard holds (see below)
#   clipboard_save FILE        keep it in FILE, print the kind to restore
#   clipboard_restore KIND FILE
#   paste_file FILE            paste FILE at the cursor, then put the clipboard back
#
# Env: VALUE_PICKER_RESTORE_DELAY  seconds before the clipboard is put back (1)

# What the clipboard holds, as the target to save before a pick borrows it:
# "text" for text, an image/* target for an image, empty when nothing is on it.
# Fails for copied files (a file manager copy also offers text, and restoring
# only that would turn the copy into a path), so the caller types instead.
clipboard_kind() {
    local targets image
    targets=$(xclip -selection clipboard -t TARGETS -o 2>/dev/null) || return 0
    if grep -qxE 'x-special/gnome-copied-files|text/uri-list' <<< "$targets"; then
        return 1
    fi
    if grep -qxE 'UTF8_STRING|STRING|TEXT|text/plain(;charset=utf-8)?' <<< "$targets"; then
        printf 'text'
    elif image=$(grep -m1 '^image/' <<< "$targets"); then
        printf '%s' "$image"
    fi
}

# Keep the clipboard in a file and print the kind clipboard_restore needs.
# Copied files are kept as the file manager's own target.
clipboard_save() {
    local kind
    kind=$(clipboard_kind) || kind=x-special/gnome-copied-files
    case "$kind" in
        "") : > "$1" ;;
        text) xclip -selection clipboard -o > "$1" 2>/dev/null || true ;;
        *) xclip -selection clipboard -t "$kind" -o > "$1" 2>/dev/null || true ;;
    esac
    printf '%s' "$kind"
}

# Put back what clipboard_save kept.
clipboard_restore() {
    case "$1" in
        "") : ;;
        text) xclip -selection clipboard < "$2" ;;
        *) xclip -selection clipboard -t "$1" < "$2" ;;
    esac
}

# Paste a file's exact content at the cursor. The restore is delayed because the
# paste is asynchronous.
paste_file() {
    local saved kind
    saved=$(mktemp "${TMPDIR:-/tmp}/clipboard.XXXXXX")
    kind=$(clipboard_save "$saved")
    xclip -selection clipboard < "$1"
    xdotool key --clearmodifiers shift+Insert
    (
        sleep "${VALUE_PICKER_RESTORE_DELAY:-1}"
        clipboard_restore "$kind" "$saved"
        rm -f "$saved"
    ) > /dev/null 2>&1 &
}

# Send COUNT backspaces as one burst.
erase_chars() {
    local count="$1" i keys=()
    [[ "$count" =~ ^[0-9]+$ ]] && (( count > 0 )) || return 0
    for ((i = 0; i < count; i++)); do keys+=(BackSpace); done
    xdotool key --clearmodifiers "${keys[@]}"
}
