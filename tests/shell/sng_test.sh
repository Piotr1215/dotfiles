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
printf '#!/bin/sh\ntee %s/rows | grep -azv "^line" | grep -az "$PICK" >%s/hit && tr -d "\\000" <%s/hit\n' "$T" "$T" "$T" >"$T/bin/fzf"
chmod +x "$T"/bin/* "$T/jump"
export PATH="$T/bin:$PATH" SNG_JUMP="$T/jump"
export FOCUS_LOG="$T/focus"
export AGENTS_PRESENCE_CACHE="$T/none" AGENTS_SESSION_LEDGER="$T/none" MS_TEAM_STATE="$T/none"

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
# A row whose fourth field is "off" is a session that is not on the bus.
cat >"$T/off" <<'EOF'
#!/bin/sh
case $1 in join) shift; echo "asked $*" ;; esac
EOF
mkdir "$T/copy"
cp "$SNG" "$T/copy/__sng.sh"
cp "$T/off" "$T/copy/__sng.py"
chmod +x "$T"/copy/*
export SNG_ROWS="$T/shown"
printf 'line crew\t\t── crew\t\tcrew\t\0%%7\tada\tada shown\t!\tcrew\t\0%%8\tbob\tbob shown\t\tcrew\tmute\0%%9\tstray\tstray shown\toff\t\t\0' >"$SNG_ROWS"
export AGENTS_PRESENCE_HELPER="$T/presence" SNA_SND="$T/snd" SNG_SNA="$T/sna"
# shellcheck disable=SC2016
printf '#!/bin/sh\n[ "$1" = --rows ] && cat %s/beats\n' "$T" >"$AGENTS_PRESENCE_HELPER"
# shellcheck disable=SC2016
printf '#!/bin/sh\n[ ! -e %s/down ] || exit 2\nprintf "%%s|" "$SND_FROM" "$@" >>%s/sent\n' "$T" "$T" >"$SNA_SND"
printf '#!/bin/sh\nprintf "%%s|" "$@" >>%s/all\n' "$T" >"$SNG_SNA"
chmod +x "$AGENTS_PRESENCE_HELPER" "$SNA_SND" "$SNG_SNA"
beats() { for beat in "$@"; do printf '%s-1\t%s\t%s\there\t1\n' "${beat%:*}" "${beat%:*}" "${beat#*:}"; done >"$T/beats"; }
# key PROMPT KEY ARGS...: what the list does on a key while it shows that prompt.
key() { FZF_PROMPT="$1" "$T/copy/__sng.sh" --key "${@:2}"; }
said() { sed 's/ *$//' "$SNG_ROWS.said"; }

beats ada:crew eve:crew zoe:crew-two relay:human
check 'C-s begins a message to the group' 1 "$(key 'agents> ' tell %7 ada crew | grep -c 'change-prompt( group> )')"
check 'the line says who gets it: also who is not in the list, and who of it does not hear' \
    'Enter:send to 2 agents in crew, 1 of them not in this list, without bob (not heard on the bus)  Esc:cancel  C-s:all' "$(said)"
check 'Enter tells that group, though the cursor is elsewhere' 1 "$(key ' group> ' enter %9 stray 'who of  "you"?' %9 | grep -c 'change-prompt(agents> )')"
check 'as him, in one message to that group and no other' 'human|--human|-g|crew|who of  "you"?|' "$(cat "$T/sent")"
check 'and says so' 'sent to 2 agents in crew' "$(said)"
rm "$T/sent"

key 'agents> ' tell %7 ada crew >/dev/null
beats ada:crew zoe:crew
check 'others in the group at Enter: the message stays in the line' 0 "$(key ' group> ' enter %7 ada hi %7 | grep -c clear-query)"
check 'nothing went out' no "$([[ -e "$T/sent" ]] && echo yes || echo no)"
check 'and he reads the new number' 'not sent, the group has changed. Enter:send to 2 agents in crew, 1 of them' "$(said | cut -c 1-74)"
touch "$T/down"
check 'a bus that is down keeps the message too' 0 "$(key ' group> ' enter %7 ada hi %7 | grep -c clear-query)"
check 'and says so' 'not sent: the bus did not take it.' "$(said | cut -c 1-34)"
rm "$T/down"
beats zoe:crew-two
key ' group> ' enter %7 ada hi %7 >/dev/null
check 'a group that is gone gets nothing' 'no|not sent: nobody in that group is on the bus now  Esc:cancel' "$([[ -e "$T/sent" ]] && echo yes || echo no)|$(said)"
check 'nor can a message to it begin' 0 "$(key 'agents> ' tell %7 ada crew | grep -c change-prompt)"

beats ada:crew eve:crew zoe:crew-two relay:human
key 'agents> ' tell %7 ada crew >/dev/null
check 'C-s again is for all and keeps what he wrote' 'change-prompt(to all> )' "$(key ' group> ' tell %7 ada crew | cut -d+ -f1)"
check 'telling all says how many, and whom it does not reach' 'Enter:send to all 3 agents in 2 groups, not the 1 off the bus  Esc:cancel  C-s:only crew' "$(said)"
key 'to all> ' enter %7 ada hi %7 >/dev/null
check 'all are told by sna, the group not once more' 'no|--human|hi|' "$([[ -e "$T/sent" ]] && echo yes || echo no)|$(cat "$T/all")"
check 'a third C-s goes back to the group' 'change-prompt( group> )' "$(key 'to all> ' tell %9 stray '' | cut -d+ -f1)"
check 'the same one' 'Enter:send to 2 agents in crew' "$(said | cut -c 1-30)"
for row in '%9 stray' 'line  '; do
    read -r pane name <<<"$row"
    check "C-s on $pane, which is in no group, begins nothing" 0 "$(key 'agents> ' tell "$pane" "$name" '' | grep -c change-prompt)"
done
check 'with marks it is for the marked' 1 "$(FZF_SELECT_COUNT=2 key 'agents> ' tell %7 ada crew | grep -c 'change-prompt(marked> )')"
check 'C-s in a reply changes nothing' '' "$(key ' reply> ' tell %7 ada crew)"

printf 'one two three four five six seven eight nine ten eleven twelve\n' >"$SNG_ROWS.said"
echo facts >"$SNG_ROWS.facts"
long=$(FZF_COLUMNS=100 "$T/copy/__sng.sh" --footer | sed 's/\x1b\[[0-9;]*m//g')
rm "$SNG_ROWS.said"
check 'a long message is whole in a narrow list' 'one two three four five six seven eight nine ten eleven twelve' "$(sed -n 2,4p <<<"$long" | xargs)"
check 'and the footer has as many lines as ever' "$(FZF_COLUMNS=100 "$T/copy/__sng.sh" --footer | wc -l)" "$(wc -l <<<"$long")"
"$T/copy/__sng.sh" --key join %9 %7 >/dev/null
check 'C-x asks the rows it was pressed on' 'asked %9 %7 ' "$(cat "$SNG_ROWS.said")"
unset SNG_ROWS AGENTS_PRESENCE_HELPER
check 'with no terminal the list opens in a popup' 'tmux display-popup -E -w' "$(setsid -w "$SNG" </dev/null)"
check 'the desktop popup uses the local terminal ahead of SSH' 'tmux display-popup -c /dev/pts/terminal' "$(DISPLAY=:test "$SNG" --popup)"
check 'the local client window was raised' 'raised terminal' "$(cat "$FOCUS_LOG")"
check 'a headless popup still uses the most recent client' 'tmux display-popup -c /dev/pts/ssh' "$(env -u DISPLAY "$SNG" --popup)"
