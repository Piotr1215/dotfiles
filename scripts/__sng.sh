#!/usr/bin/env bash
# sng: the live agents on this machine, what each one does or needs, and beside the list a
# card for one of them in the style of the Alt+M panel. C-l shows its screen instead.
# An agent's bus name often differs from its tmux session, so tmux's list does not show it.
#
#   sng            open the list; also Super+Shift+A and C-a inside M-x
#   sng NAME       go straight there, with Tab completion
#   sng --list     pane id, name and row, tab-separated
#   sng --popup    bring the terminal forward and open the list, from outside tmux
#
# In the list, agents that need Piotr come first, with their question. C-r answers one
# from here: the words go into that agent's own prompt, since an agent does not take a
# bus message as Piotr's yes. Agents stand under a line for the bus group they are in. C-s tells or asks
# the whole group of the one under the cursor, over the bus, C-s again only the captains of all teams, and
# once more all groups, as sna does; with agents marked by Tab it types the message into their prompts
# instead. The line above the keys says who gets it before it is sent. Each captain also reads who else
# got it, so they can agree on one answer. C-e puts the executive summaries of all teams in place of the
# card: first what waits for his decision, then what is done, in flight, planned and blocked in each. C-f asks
# every captain for a fresh one, and C-r answers the team under the cursor, which the summaries mark. Typing a group's name finds its agents. The captain of a team that ms team
# started is the first of its group and has the word before its name; typing "captain" finds them all.
#
# Sessions that are not on the agents bus stand after the agents, under a line of their own,
# marked with a circle. C-x asks the one under the cursor, or the marked ones, to join; no message over
# the bus reaches them. The cursor steps over the lines, and no row changes its place while the list is open.
#
# A program and not a zsh function, so it also works after ! in Claude Code, which has
# no terminal: there the list opens in a tmux popup.
# Exit: 0 went somewhere or opened the popup, 1 nothing picked, 2 no agents.
set -euo pipefail

self=$(readlink -f "${BASH_SOURCE[0]}")
here=$(dirname "$self")
facts="$here/__sng.py"
briefs="$here/__ms_brief.py"
jump="${SNG_JUMP:-$here/__tmux_jump.sh}"
presence="${AGENTS_PRESENCE_HELPER:-$here/__agents_presence.sh}"
keys='Enter:go  C-r:reply  Tab:mark  C-v:paste, pictures too
C-s:tell its group, captains or all, or the marked
C-g:next that needs you or has news  PgDn/PgUp:scroll
C-l:its screen  C-o:links  C-t:type name  C-y:copy name
C-e:summary of every team  C-f:ask for fresh ones
C-x:ask a session to join the bus  Esc:back'
# Nothing on this screen moves: the prompts have one width, every row and the card's header one
# height, and all that the list has to say goes to a line of the footer that is always there.
list_prompt='  agents> '
all_prompt='  to all> '
captains_prompt='captains> '
group_prompt='   group> '
reply_prompt='   reply> '
marked_prompt='  marked> '
card_window='right:68%:wrap:~21'   # the list needs only names and a short note each; ~21 is HEADER in __sng.py

# The list has the third that the card leaves, less fzf's own marks at both ends.
list_width() {
    local all="${FZF_COLUMNS:-}"
    [[ -n "$all" ]] || read -r _ all < <({ stty size </dev/tty; } 2>/dev/null)
    echo $((${all:-160} * 32 / 100 - 4))
}

# How many rows are sessions that are not on the bus, which a message to all does not reach.
off_bus() { tr '\n\0' ' \n' <"$SNG_ROWS" | awk -F'\t' '$4 == "off" { n++ } END { print n + 0 }'; }

# Who gets a message to group $1, as the bus has it now; without a group, to all: sna leaves out the group
# "human", which is only Piotr's own phone and voice bridges. A name and its group per line.
reach() {
    "$presence" --rows | GROUP="${1:-}" awk -F'\t' '
        ENVIRON["GROUP"] == "" ? $3 != "human" : ($3 "") == (ENVIRON["GROUP"] "") { print $2 "\t" $3 }' | sort
}

# "3 agents" for the lines of $1.
agents() { local n; n=$(grep -c . <<<"$1") || true; echo "$n agent$( ((n == 1)) || echo s)"; }

# The line that says who gets the message to the group in $SNG_ROWS.group, which it brings up to date with
# the bus, or fails when nobody does. The group stays the one C-s was pressed on, wherever the cursor goes.
to_group() {
    local group names here_too mute='' more
    group=$(head -n1 "$SNG_ROWS.group")
    names=$(reach "$group")
    printf '%s\n' "$group" "$names" >"$SNG_ROWS.group"
    [[ -n "$names" ]] || return 1
    # Who of the list does not hear it, and how many hear it that are not in the list.
    read -r here_too mute < <(tr '\n\0' ' \n' <"$SNG_ROWS" | GROUP="$group" awk -F'\t' '
        $1 ~ /^%/ && $4 != "off" && ($5 "") == (ENVIRON["GROUP"] "") { if ($6 == "mute") mute = mute (mute ? ", " : "") $2; else n++ }
        END { print n + 0, mute }') || true
    more=$(($(grep -c . <<<"$names") - here_too))
    printf 'Enter:send to %s in %s' "$(agents "$names")" "$group"
    ((more <= 0)) || printf ', %s of them not in this list' "$more"
    [[ -z "$mute" ]] || printf ', without %s (not heard on the bus)' "$mute"
    printf '  Esc:cancel  C-s:captains, then all'
}

# The line that says which captains get the message, whom it writes to $SNG_ROWS.captains, or fails when
# the bus hears none.
to_captains() {
    local all names mute n
    all=$("$facts" captains)
    names=$(awk -F'\t' '$3 != "mute" { print $1 "\t" $2 }' <<<"$all")
    printf '%s\n' "$names" >"$SNG_ROWS.captains"
    [[ -n "$names" ]] || return 1
    n=$(grep -c . <<<"$names")
    printf 'Enter:send to %s captain%s  Esc:cancel  C-s:all  (%s)' "$n" "$( ((n == 1)) || echo s)" "$(cut -f2 <<<"$names" | paste -sd, | sed 's/,/, /g')"
    mute=$(awk -F'\t' '$3 == "mute" { print $1 }' <<<"$all" | paste -sd, | sed 's/,/, /g')
    [[ -z "$mute" ]] || printf ', without %s (not heard on the bus)' "$mute"
}

# Sends $1 to each captain in $SNG_ROWS.captains and prints what came of it. Each one also reads who else
# got it: without that they cannot give him one answer together.
tell_captains() {
    local names name text="$1" sent=0 n no=''
    mapfile -t names < <(cut -f1 "$SNG_ROWS.captains")
    n=${#names[@]}
    ((n == 1)) || text+=" (Piotr sent this to $n captains: $(printf '%s, ' "${names[@]}" | sed 's/, $//'). If he asks for one answer from all, agree over the bus who writes it.)"
    for name in "${names[@]}"; do
        if SND_FROM=human "${SNA_SND:-$HOME/.claude/scripts/snd}" --human -t "$name" "$text" >/dev/null 2>&1; then
            sent=$((sent + 1))
        else
            no+="${no:+, }$name"
        fi
    done
    ((sent)) || { echo 'not sent: the bus did not take it'; return 1; }
    echo "sent to $sent of $n captain$( ((n == 1)) || echo s)${no:+, not to $no}"
}

# Says $1 on the message line of the footer; "" clears it.
say() { tr '\n' ' ' <<<"$1" >"$SNG_ROWS.said"; printf 'transform-footer(%s --footer)' "$self"; }

# The footer: two lines of facts, the message line, the keys. Always as many lines: a message that is too
# long for its line covers the first keys, since it may be the end that says who gets what he writes.
footer() {
    local said=() below lines
    mapfile -t said < <(fold -s -w "$(($(list_width) + 1))" "$SNG_ROWS.said" 2>/dev/null | sed 's/ *$//;/^$/d')
    ((${#said[@]})) || said=(' ')
    mapfile -t below <<<"$keys"
    cat "$SNG_ROWS.facts"
    lines=("${said[@]/#/$'\e[1;38;5;215m'}" "${below[@]:${#said[@]}-1}")
    printf '%s\e[0m\n' "${lines[@]:0:${#below[@]}+1}"
}

# The place in the list of the next row after place $1 that needs him or has news, or nothing.
next_news() { tr '\n\0' ' \n' <"$SNG_ROWS" | awk -F'\t' -v at="$1" '$4 ~ /!/ { if (!first) first = NR; if (NR > at && !then) then = NR } END { print then ? then : first }'; }

# What a key does depends on the prompt: " reply> " means the line is a message.
# Prints fzf actions; the last one takes the rest of the line, so its text needs no quotes.
key() {
    local writing='' pane="${2:-}" name="${3:-}" text="${4:-}"
    local listing="enable-search+rebind(change,tab)+change-prompt($list_prompt)"
    case "${FZF_PROMPT:-}" in "$reply_prompt") writing=one ;; "$group_prompt") writing=group ;; "$captains_prompt") writing=captains ;; "$all_prompt") writing=all ;; "$marked_prompt") writing=marked ;; esac
    case "$1" in
        reply) echo "unbind(change,tab)+disable-search+clear-query+change-prompt($reply_prompt)+$(say "Enter:send to $name  Esc:cancel")" ;;
        enter)
            # A query can leave the line alone in the list, and it leads nowhere.
            [[ -n "$writing" ]] || { [[ "$pane" == line* ]] || echo clear-multi+accept; return; }
            if [[ "$writing" == marked ]]; then
                local said no='' sent=0 to
                for to in "${@:5}"; do
                    said=$("$facts" say "$to" "$text")
                    [[ "$said" == 'sent to '* ]] && sent=$((sent + 1)) || no="${no:-$said}"
                done
                said="sent to $sent of $(($# - 4))${no:+; $no}"
                echo "clear-multi+track-current+clear-query+$listing+$(say "$said")"; return
            fi
            local said
            if [[ "$writing" == group && -n "${text// /}" ]]; then
                # It goes to those the line names. If others are in the group by now, he sees that first.
                local shown line group
                shown=$(<"$SNG_ROWS.group")
                line=$(to_group) || { say 'not sent: nobody in that group is on the bus now  Esc:cancel'; return; }
                [[ "$(<"$SNG_ROWS.group")" == "$shown" ]] || { say "not sent, the group has changed. $line"; return; }
                group=${shown%%$'\n'*}
                SND_FROM=human "${SNA_SND:-$HOME/.claude/scripts/snd}" --human -g "$group" "$text" >/dev/null 2>&1 ||
                    { say "not sent: the bus did not take it. $line"; return; }
                said="sent to $(agents "${shown#*$'\n'}") in $group"
            elif [[ "$writing" == captains && -n "${text// /}" ]]; then
                # As with a group: if the captains are others by now, he sees that first.
                local shown line
                shown=$(<"$SNG_ROWS.captains")
                line=$(to_captains) || { say 'not sent: the bus hears no captain now  Esc:cancel  C-s:all'; return; }
                [[ "$(<"$SNG_ROWS.captains")" == "$shown" ]] || { say "not sent, the captains have changed. $line"; return; }
                said=$(tell_captains "$text") || { say "$said. $line"; return; }
            elif [[ "$writing" == all && -n "${text// /}" ]]; then
                "${SNG_SNA:-$here/__sna.sh}" --human "$text" >/dev/null 2>&1 && said='sent to all agents' || said='not every group of agents got it'
                local off
                off=$(off_bus)
                ((!off)) || said+=", not the $off off the bus"
            else
                said=$("$facts" say "$pane" "$text")
                # What did not go out stays in the line, so he need not write it again.
                [[ "$said" == 'sent to '* || -z "${text// /}" ]] || { say "$said"; return; }
            fi
            echo "track-current+clear-query+$listing+$(say "$said")" ;;
        esc)
            [[ -n "$writing" ]] || { echo abort; return; }
            echo "track-current+clear-query+$listing+$(say "")" ;;
        tell)
            # Of the group $4, which is $text here. A second C-s takes what he wrote to the captains, a third to
            # all, a fourth back. With no captain on the bus the second goes to all.
            local line
            if [[ "$writing" == all && -s "$SNG_ROWS.group" ]]; then
                line=$(to_group) || line='nobody in that group is on the bus now  Esc:cancel  C-s:captains, then all'
                echo "change-prompt($group_prompt)+$(say "$line")"
            elif [[ "$writing" == group ]] && line=$(to_captains); then
                echo "change-prompt($captains_prompt)+$(say "$line")"
            elif [[ "$writing" == group || "$writing" == captains ]]; then
                local off='' names
                names=$(reach)
                (($(off_bus) == 0)) || off=", not the $(off_bus) off the bus"
                echo "change-prompt($all_prompt)+$(say "Enter:send to all $(agents "$names") in $(cut -f2 <<<"$names" | sort -u | grep -c .) groups$off  Esc:cancel  C-s:only $(head -n1 "$SNG_ROWS.group")")"
            elif [[ -n "$writing" ]]; then
                return 0
            elif ((${FZF_SELECT_COUNT:-0})); then
                echo "unbind(change,tab)+disable-search+clear-query+change-prompt($marked_prompt)+$(say "Enter:send to the $FZF_SELECT_COUNT marked  Esc:cancel")"
            else
                [[ "$pane" == %* && -n "$text" ]] || { say "${name:-this} is in no group on the bus: C-s on an agent tells its group"; return; }
                printf '%s\n' "$text" >"$SNG_ROWS.group"
                line=$(to_group) || { say "nobody in $text is on the bus now"; return; }
                echo "unbind(change,tab)+disable-search+clear-query+change-prompt($group_prompt)+$(say "$line")"
            fi ;;
        join)
            [[ -z "$writing" ]] || return 0
            echo "clear-multi+$(say "$("$facts" join "${@:2}")")" ;;
        # The message goes to the row under the cursor, so the footer always names it.
        focus)
            # A line is no row: the cursor goes on the way it was going, or back at an end of the list. A query
            # can leave lines alone, so it turns only once and then stays.
            if [[ "$pane" == line* ]]; then
                local last=0 way='' turned=''
                read -r last way turned 2>/dev/null <"$SNG_ROWS.pos" || true
                [[ -n "$way" ]] || { ((FZF_POS > last)) && way=down || way=up; }
                if [[ "$way" == up ]] && ((FZF_POS == 1)); then
                    way=down turned+=x
                elif [[ "$way" == down ]] && ((FZF_POS >= FZF_MATCH_COUNT)); then
                    way=up turned+=x
                fi
                [[ "$turned" == xx ]] && return
                echo "$last $way $turned" >"$SNG_ROWS.pos"
                echo "$way"
                return
            fi
            echo "${FZF_POS:-0}" >"$SNG_ROWS.pos"
            rm -f "$SNG_ROWS.scrolled"; [[ "$writing" != one ]] || say "Enter:send to $name  Esc:cancel" ;;
        screen)
            if [[ "${FZF_PREVIEW_LABEL:-}" == *screen* ]]; then
                echo "change-preview-label( agent )+change-preview-window($card_window)+change-preview:$facts card {1}"
            else
                echo "change-preview-label( screen )+change-preview-window(${card_window%:*})+change-preview:$facts screen {1}"
            fi ;;
        briefs)
            if [[ "${FZF_PREVIEW_LABEL:-}" == *teams* ]]; then
                echo "change-preview-label( agent )+change-preview-window($card_window)+change-preview:$facts card {1}"
            else
                echo "change-preview-label( teams )+change-preview-window(${card_window%:*})+change-preview:$briefs show {1}"
            fi ;;
        # It costs each captain a turn, so it goes out on his key and never by itself.
        fresh)
            [[ -z "$writing" ]] || return 0
            say "$("$briefs" ask --human || true)" ;;
        news)
            local to
            to=$(next_news "${FZF_POS:-0}")
            [[ -n "$writing" || -z "$to" ]] || { [[ -n "$2" ]] && echo clear-query || echo "pos($to)"; } ;;
        # A picture becomes a file, since a line of text cannot hold it; with no message begun
        # it starts a reply to the row under the cursor.
        paste)
            if xclip -selection clipboard -t TARGETS -o 2>/dev/null | grep -qx image/png; then
                local file="${TMPDIR:-/tmp}/sng-pictures"
                mkdir -p "$file" && chmod 700 "$file"
                file+="/$(date +%H%M%S%3N).png"
                xclip -selection clipboard -t image/png -o >"$file"
                [[ -n "$writing" ]] || printf 'unbind(change,tab)+disable-search+clear-query+change-prompt(%s)+%s+' "$reply_prompt" "$(say "Enter:send to $name  Esc:cancel")"
                echo "put:$file "
            else
                echo "put:$(xsel --clipboard --output | tr '\n\t' '  ')"
            fi ;;
        # A reload would drop letters typed at that moment, and marks, and go back to the
        # top of an answer he scrolled, so it waits for all three.
        tick)
            [[ -z "$writing" ]] || return 0
            "$facts" summary >"$SNG_ROWS.facts.new" && mv "$SNG_ROWS.facts.new" "$SNG_ROWS.facts"
            ((${FZF_SELECT_COUNT:-0})) || "$facts" rows "$(list_width)" >"$SNG_ROWS.new"
            [[ -z "$(find "$SNG_ROWS.said" -mmin +0.15 2>/dev/null)" ]] || rm -f "$SNG_ROWS.said"
            printf 'transform-footer(%s --footer)' "$self"
            # Asked last: he may have scrolled while the rows were read.
            [[ -e "$SNG_ROWS.scrolled" ]] || ((${FZF_SELECT_COUNT:-0})) || {
                cmp -s "$SNG_ROWS.new" "$SNG_ROWS" || { mv "$SNG_ROWS.new" "$SNG_ROWS"; printf '+track-current+reload-sync(cat %q)' "$SNG_ROWS"; }
                [[ "${FZF_PREVIEW_LABEL:-}" == *screen* ]] || printf '+refresh-preview'
            } ;;
    esac
}

case "${1:-}" in
    --list) "$facts" rows ;;
    --key) shift; key "$@" ;;
    --footer) footer ;;
    --popup)
        mapfile -t clients < <(tmux list-clients -F '#{client_activity} #{client_name}' | sort -rn | cut -d' ' -f2-)
        client=${clients[0]:-}
        [[ -n "$client" ]] || exit 1
        if [[ -n ${DISPLAY:-} ]]; then
            # shellcheck source=scripts/__lib_focus.sh
            source "$here/__lib_focus.sh"
            # Prefer a local terminal when a newer client is attached over SSH.
            for candidate in "${clients[@]}"; do
                if focus_client_window "$candidate"; then
                    client=$candidate
                    break
                fi
            done
        fi
        exec tmux display-popup -c "$client" -E -w 95% -h 95% "$self" ;;
    -h | --help) sed -n '2,/^set /{/^set /d;s/^# \{0,1\}//;p}' "$self" ;;
    ?*) exec "$jump" "$1" ;;
    *)
        SNG_ROWS=$(mktemp)
        export SNG_ROWS
        trap 'rm -f "$SNG_ROWS"{,.new,.cpu,.cpu.new,.scrolled,.said,.facts,.facts.new,.pos,.group,.captains}' EXIT
        "$facts" rows "$(list_width)" "$SNG_ROWS.facts" >"$SNG_ROWS"   # one look at the agents for both
        [[ -s "$SNG_ROWS" ]] || { echo 'sng: no agents have a pane here' >&2; exit 2; }
        if ! { : </dev/tty; } 2>/dev/null; then
            tmux display-popup -E -w 95% -h 95% "$self"
            exit
        fi
        # shellcheck disable=SC2016
        picked=$(SHELL=/bin/bash fzf --multi --ansi --read0 --gap --gap-line=' ' --highlight-line --delimiter=$'\t' --with-nth=3 --id-nth=1 --exact --no-sort --no-hscroll --ellipsis='' --reverse \
            --prompt="$list_prompt" --footer="$(footer)" --info=inline-right --info-command='((FZF_SELECT_COUNT)) && echo "$FZF_SELECT_COUNT marked"; :' \
            --preview="$facts card {1}" --preview-window="$card_window" --preview-label=' agent ' \
            --bind "enter:transform($self --key enter {1} {2} {q} {+1})" \
            --bind "esc:transform($self --key esc)" \
            --bind "ctrl-r:transform($self --key reply {1} {2})" \
            --bind "ctrl-s:transform($self --key tell {1} {2} {5})" \
            --bind "ctrl-x:transform($self --key join {+1})" \
            --bind 'right-click:transform([[ {1} == line* ]] || echo toggle)' \
            --bind "ctrl-v:transform($self --key paste {1} {2})" \
            --bind "ctrl-g:transform($self --key news {q})" \
            --bind "ctrl-l:transform($self --key screen)" \
            --bind "ctrl-e:transform($self --key briefs)" \
            --bind "ctrl-f:transform($self --key fresh)" \
            --bind 'page-down,page-up:execute-silent(touch "$SNG_ROWS.scrolled")' --bind 'page-down:+preview-half-page-down,page-up:+preview-half-page-up' \
            --bind "ctrl-o:execute($here/__tmux_pane_urls.sh --pick {1})" \
            --bind "ctrl-y:execute-silent(printf %s {2} | xsel --clipboard --input; echo {2} copied >\"\$SNG_ROWS.said\")+transform-footer($self --footer)" \
            --bind "ctrl-t:execute-silent(tmux set-buffer -- {2}; tmux run-shell -b 'sleep 0.1; tmux paste-buffer')+abort" \
            --bind "focus:transform($self --key focus {1} {2})" \
            --bind 'change:transform([[ -n {q} ]] && echo first || echo track-current)' --sync --bind "start:pos($(($(next_news 0) + 0)))" \
            --bind "every(3):bg-transform($self --key tick)" <"$SNG_ROWS") || exit 1
        # By pane, which is what a row is: it tells two agents of one name apart, and a session started
        # by hand has no agent's tag for the jump script to know it by.
        "$jump" --pane "${picked%%$'\t'*}" ;;
esac
