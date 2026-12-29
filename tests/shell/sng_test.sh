#!/usr/bin/env bash
# Test agent jumps and the desktop shortcut that opens the picker.
set -euo pipefail

ROOT=$(dirname "$(readlink -f "$0")")/../..
SNG="$ROOT/scripts/__sng.sh"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"
printf '#!/bin/sh\necho "jump $*"\n' >"$T/jump"
cat >"$T/bin/tmux" <<'EOF'
#!/usr/bin/env bash
case "$1" in
    list-clients) printf '%s\n' '10 /dev/pts/terminal' '20 /dev/pts/ssh'; exit ;;
    display-message)
        [[ "$3" != /dev/pts/terminal ]] || echo 4241
        exit 0 ;;
    display-popup) echo "tmux ${*:1:3}"; exit ;;
    list-panes) ;;
    *) echo "tmux $1"; exit ;;
esac
rest=$(printf '\x1f%.0s' {1..16})   # the fields these fake panes leave empty
printf '%%7\x1ftriage\x1ftask%s\n%%8\x1f\x1fplain%s\n%%23\x1ffile-notes-picker\x1fyoutube-private-main%s\n' "$rest" "$rest" "$rest"
EOF
cat >"$T/bin/xdotool" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == 'search --pid 4241' ]]; then
    echo 4242
elif [[ "$*" == 'windowactivate 4242' ]]; then
    echo 'raised terminal' >"$FOCUS_LOG"
fi
EOF
# Rows of several lines, each row ended by a NUL.
# shellcheck disable=SC2016
printf '#!/bin/sh\ntee %s/rows | grep -az "$PICK" >%s/hit && tr -d "\\000" <%s/hit\n' "$T" "$T" "$T" >"$T/bin/fzf"
chmod +x "$T"/bin/* "$T/jump"
export PATH="$T/bin:$PATH" SNG_JUMP="$T/jump"
export FOCUS_LOG="$T/focus"

# script gives sng the terminal that a shell in a pane has.
on_terminal() { script -qec "$SNG" /dev/null </dev/null | tr -d '\r'; }
check() {
    if [[ "$2" == "$3" ]]; then
        echo "PASS: $1"
    else
        printf 'FAIL: %s\nwant: %s\ngot:  %s\n' "$1" "$2" "$3" >&2
        exit 1
    fi
}

check 'a name goes to the jump script' 'jump file-notes-picker' "$("$SNG" file-notes-picker)"
check 'the list has only named agents, Gordon by his own name' $'file-notes-picker\ngordon' "$("$SNG" --list | cut -f2 | sort)"
check 'a picked row jumps by its pane, tagged or not' 'jump --pane %23' "$(PICK=file-notes on_terminal)"
check 'closing the list jumps nowhere' '' "$(PICK=nobody on_terminal)"
# A row whose last field is "off" is a session that is not on the bus.
cat >"$T/off" <<'EOF'
#!/bin/sh
case $1 in join) shift; echo "asked $*" ;; esac
EOF
mkdir "$T/copy"
cp "$SNG" "$T/copy/__sng.sh"
cp "$T/off" "$T/copy/__sng.py"
chmod +x "$T"/copy/*
export SNG_ROWS="$T/shown"
printf '%%7\tada\tada shown\t!\0%%9\tstray\tstray shown\toff\0' >"$SNG_ROWS"
"$T/copy/__sng.sh" --key tell '' >/dev/null
check 'telling all says whom it does not reach' 'Enter:send to all but the 1 off the bus  Esc:cancel ' "$(cat "$SNG_ROWS.said")"
"$T/copy/__sng.sh" --key join %9 %7 >/dev/null
check 'C-x asks the rows it was pressed on' 'asked %9 %7 ' "$(cat "$SNG_ROWS.said")"
unset SNG_ROWS
check 'with no terminal the list opens in a popup' 'tmux display-popup -E -w' "$(setsid -w "$SNG" </dev/null)"
check 'the desktop popup uses the local terminal ahead of SSH' 'tmux display-popup -c /dev/pts/terminal' "$(DISPLAY=:test "$SNG" --popup)"
check 'the local client window was raised' 'raised terminal' "$(cat "$FOCUS_LOG")"
check 'a headless popup still uses the most recent client' 'tmux display-popup -c /dev/pts/ssh' "$(env -u DISPLAY "$SNG" --popup)"
