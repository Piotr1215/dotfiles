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
# bus message as Piotr's yes. C-s tells or asks
# all of them at once, as sna does, or types it into the prompts of those marked with Tab.
#
# Sessions that are not on the agents bus stand after the agents, under a line the cursor steps over,
# marked with a circle. C-x asks the one under the cursor, or the marked ones, to join; a message to
# all does not reach them. No row changes its place while the list is open.
#
# A program and not a zsh function, so it also works after ! in Claude Code, which has
# no terminal: there the list opens in a tmux popup.
# Exit: 0 went somewhere or opened the popup, 1 nothing picked, 2 no agents.
set -euo pipefail

self=$(readlink -f "${BASH_SOURCE[0]}")
here=$(dirname "$self")
facts="$here/__sng.py"
jump="${SNG_JUMP:-$here/__tmux_jump.sh}"
keys='Enter:go  C-r:reply  Tab:mark  C-s:tell all, or the marked
C-v:paste, pictures too  PgDn/PgUp:scroll answer
C-g:next that needs you or has news
C-l:its screen  C-o:links  C-t:type name  C-y:copy name
C-x:ask a session to join the bus  Esc:back'
# Nothing on this screen moves: the prompts have one width, every row and the card's header one
# height, and all that the list has to say goes to a line of the footer that is always there.
list_prompt='agents> '
all_prompt='to all> '
reply_prompt=' reply> '
marked_prompt='marked> '
card_window='right:68%:wrap:~21'   # the list needs only names and a short note each; ~21 is HEADER in __sng.py

# The list has the third that the card leaves, less fzf's own marks at both ends.
list_width() {
    local all="${FZF_COLUMNS:-}"
    [[ -n "$all" ]] || read -r _ all < <({ stty size </dev/tty; } 2>/dev/null)
    echo $((${all:-160} * 32 / 100 - 4))
}

# How many rows are sessions that are not on the bus, which a message to all does not reach.
off_bus() { tr '\n\0' ' \n' <"$SNG_ROWS" | awk -F'\t' '$4 == "off" { n++ } END { print n + 0 }'; }

# Says $1 on the message line of the footer; "" clears it.
say() { tr '\n' ' ' <<<"$1" >"$SNG_ROWS.said"; printf 'transform-footer(%s --footer)' "$self"; }

# The footer: two lines of facts, the message line, the keys. Always as many lines.
footer() {
    cat "$SNG_ROWS.facts"
    printf '\e[1;38;5;215m%s\e[0m\n%s\n' "$(cut -c "1-$(($(list_width) + 1))" "$SNG_ROWS.said" 2>/dev/null | sed 's/ *$//;s/^$/ /')" "$keys"
}

# The place in the list of the next row after place $1 that needs him or has news, or nothing.
next_news() { tr '\n\0' ' \n' <"$SNG_ROWS" | awk -F'\t' -v at="$1" '$4 ~ /!/ { if (!first) first = NR; if (NR > at && !then) then = NR } END { print then ? then : first }'; }

# What a key does depends on the prompt: " reply> " means the line is a message.
# Prints fzf actions; the last one takes the rest of the line, so its text needs no quotes.
key() {
    local writing='' pane="${2:-}" name="${3:-}" text="${4:-}"
    case "${FZF_PROMPT:-}" in "$reply_prompt") writing=one ;; "$all_prompt") writing=all ;; "$marked_prompt") writing=marked ;; esac
    case "$1" in
        reply) echo "unbind(change,tab)+disable-search+clear-query+change-prompt($reply_prompt)+$(say "Enter:send to $name  Esc:cancel")" ;;
        enter)
            # A query can leave the line alone in the list, and it leads nowhere.
            [[ -n "$writing" ]] || { [[ "$pane" == line ]] || echo clear-multi+accept; return; }
            if [[ "$writing" == marked ]]; then
                local said no='' sent=0 to
                for to in "${@:5}"; do
                    said=$("$facts" say "$to" "$text")
                    [[ "$said" == 'sent to '* ]] && sent=$((sent + 1)) || no="${no:-$said}"
                done
                said="sent to $sent of $(($# - 4))${no:+; $no}"
                echo "clear-multi+track-current+clear-query+enable-search+rebind(change,tab)+change-prompt($list_prompt)+$(say "$said")"; return
            fi
            local said
            if [[ "$writing" == all && -n "${text// /}" ]]; then
                "${SNG_SNA:-$here/__sna.sh}" --human "$text" >/dev/null 2>&1 && said='sent to all agents' || said='not every group of agents got it'
                local off
                off=$(off_bus)
                ((!off)) || said+=", not the $off off the bus"
            else
                said=$("$facts" say "$pane" "$text")
                # What did not go out stays in the line, so he need not write it again.
                [[ "$said" == 'sent to '* || -z "${text// /}" ]] || { say "$said"; return; }
            fi
            echo "track-current+clear-query+enable-search+rebind(change,tab)+change-prompt($list_prompt)+$(say "$said")" ;;
        esc)
            [[ -n "$writing" ]] || { echo abort; return; }
            echo "track-current+clear-query+enable-search+rebind(change,tab)+change-prompt($list_prompt)+$(say "")" ;;
        tell)
            if ((${FZF_SELECT_COUNT:-0})); then
                echo "unbind(change,tab)+disable-search+clear-query+change-prompt($marked_prompt)+$(say "Enter:send to the $FZF_SELECT_COUNT marked  Esc:cancel")"
            else
                local off to='every agent'
                off=$(off_bus)
                ((!off)) || to="all but the $off off the bus"
                echo "unbind(change,tab)+disable-search+clear-query+change-prompt($all_prompt)+$(say "Enter:send to $to  Esc:cancel")"
            fi ;;
        join)
            [[ -z "$writing" ]] || return 0
            echo "clear-multi+$(say "$("$facts" join "${@:2}")")" ;;
        # The message goes to the row under the cursor, so the footer always names it.
        focus)
            # The line above the sessions off the bus is no row: the cursor goes on the way it was going.
            if [[ "$pane" == line ]]; then
                local last=0
                read -r last 2>/dev/null <"$SNG_ROWS.pos" || true
                if ((FZF_POS == 1 || FZF_POS > last && FZF_POS < FZF_MATCH_COUNT)); then echo down; else echo up; fi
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
        trap 'rm -f "$SNG_ROWS"{,.new,.cpu,.cpu.new,.scrolled,.said,.facts,.facts.new,.pos}' EXIT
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
            --bind "ctrl-s:transform($self --key tell {+2})" \
            --bind "ctrl-x:transform($self --key join {+1})" \
            --bind 'right-click:transform([[ {1} == line ]] || echo toggle)' \
            --bind "ctrl-v:transform($self --key paste {1} {2})" \
            --bind "ctrl-g:transform($self --key news {q})" \
            --bind "ctrl-l:transform($self --key screen)" \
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
