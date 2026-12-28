#!/usr/bin/env bash
# sng hands a name to the jump script as it is, and turns a picked row into its pane id.
set -euo pipefail

ROOT=$(dirname "$(readlink -f "$0")")/../..
SNG="$ROOT/scripts/__sng.sh"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"
printf '#!/bin/sh\necho "jump $*"\n' >"$T/jump"
cat >"$T/bin/tmux" <<'EOF'
#!/usr/bin/env bash
[[ $1 == list-panes ]] || { echo "tmux $1"; exit; }
rest=$(printf '\x1f%.0s' {1..16})   # the fields these fake panes leave empty
printf '%%7\x1ftriage\x1ftask%s\n%%8\x1f\x1fplain%s\n%%23\x1ffile-notes-picker\x1fyoutube-private-main%s\n' "$rest" "$rest" "$rest"
EOF
# Rows of several lines, each row ended by a NUL.
# shellcheck disable=SC2016
printf '#!/bin/sh\ntee %s/rows | grep -az "$PICK" >%s/hit && tr -d "\\000" <%s/hit\n' "$T" "$T" "$T" >"$T/bin/fzf"
chmod +x "$T"/bin/* "$T/jump"
export PATH="$T/bin:$PATH" SNG_JUMP="$T/jump"

# script gives sng the terminal that a shell in a pane has.
on_terminal() { script -qec "$SNG" /dev/null </dev/null | tr -d '\r'; }
check() { [[ "$2" == "$3" ]] && echo "PASS: $1" || { echo "FAIL: $1"; printf 'want: %s\ngot:  %s\n' "$2" "$3"; exit 1; }; }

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
check 'with no terminal the list opens in a popup' 'tmux display-popup' "$(setsid -w "$SNG" </dev/null)"
