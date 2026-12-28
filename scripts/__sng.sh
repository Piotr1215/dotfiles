#!/usr/bin/env bash
# sng: the live agents on this machine, what each one does or needs, and beside the list a
# card for one of them in the style of the Alt+M panel. C-l shows its screen instead.
# An agent's bus name often differs from its tmux session, so tmux's list does not show it.
#
#   sng            open the list; also Ctrl+Alt+A, and C-a inside M-x
#   sng NAME       go straight there, with Tab completion
#   sng --list     pane id, name and row, tab-separated
#   sng --popup    open the list over the terminal in use, from outside tmux
#
# In the list, agents that need Piotr come first, with their question. C-r answers one
# from here: the words go into that agent's own prompt, since an agent does not take a
# bus message as Piotr's yes. C-s tells or asks all of them at once, as sna does.
#
# A program and not a zsh function, so it also works after ! in Claude Code, which has
# no terminal: there the list opens in a tmux popup.
# Exit: 0 went somewhere or opened the popup, 1 nothing picked, 2 no agents.
set -euo pipefail

self=$(readlink -f "${BASH_SOURCE[0]}")
here=$(dirname "$self")
facts="$here/__sng.py"
jump="${SNG_JUMP:-$here/__tmux_jump.sh}"
keys='Enter:go  C-r:reply  C-s:tell all  C-l:its screen  C-o:links  Tab:paste name  C-y:copy name  Esc:back'
list_prompt='agents> '
all_prompt='to all agents> '
card_window='right:34%:wrap'
screen_window='right:67%:wrap'

# What a key does depends on the prompt: "reply to NAME> " means the line is a message.
# Prints fzf actions; the last one takes the rest of the line, so its text needs no quotes.
key() {
    local writing='' pane="${2:-}" name="${3:-}" text="${4:-}"
    case "${FZF_PROMPT:-}" in 'reply to '*) writing=one ;; "$all_prompt") writing=all ;; esac
    case "$1" in
        reply) echo "unbind(change)+disable-search+clear-query+change-prompt(reply to $name> )+change-header:Enter:send to $name  Esc:cancel" ;;
        enter)
            [[ -n "$writing" ]] || { echo accept; return; }
            # The list closes, so an agent that answers can bring his screen to its pane.
            [[ "$writing" != all || -z "${text// /}" ]] || {
                # shellcheck disable=SC2016
                setsid -f bash -c 'if "$1" --human "$2"; then said="sent to all agents"; else said="the message to all agents failed"; fi
                    tmux display-message "$said"' _ "${SNG_SNA:-$here/__sna.sh}" "$text" >/dev/null 2>&1 </dev/null
                echo 'become(true)'; return
            }
            echo "clear-query+enable-search+rebind(change)+change-prompt($list_prompt)+change-header:$("$facts" say "$pane" "$text")   $keys" ;;
        esc)
            [[ -n "$writing" ]] || { echo abort; return; }
            echo "clear-query+enable-search+rebind(change)+change-prompt($list_prompt)+change-header:$keys" ;;
        all) echo "unbind(change)+disable-search+clear-query+change-prompt($all_prompt)+change-header:Enter:send to every agent, such as: which of you uses the graphics card? swap me to your pane  Esc:cancel" ;;
        # The message goes to the row under the cursor, so the prompt always names it.
        focus) [[ "$writing" != one ]] || echo "change-prompt(reply to $name> )+change-header:Enter:send to $name  Esc:cancel" ;;
        screen)
            if [[ "${FZF_PREVIEW_LABEL:-}" == *screen* ]]; then
                echo "change-preview-label( agent )+change-preview-window($card_window)+change-preview:$facts card {1}"
            else
                echo "change-preview-label( screen )+change-preview-window($screen_window)+change-preview:$facts screen {1}"
            fi ;;
        # A reload would drop letters typed at that moment, so it waits while he writes.
        tick)
            [[ -n "$writing" ]] || {
                "$facts" rows >"$SNG_ROWS.new"
                cmp -s "$SNG_ROWS.new" "$SNG_ROWS" || { mv "$SNG_ROWS.new" "$SNG_ROWS"; printf 'track-current+reload-sync(cat %q)+' "$SNG_ROWS"
                    [[ "${FZF_PREVIEW_LABEL:-}" == *screen* ]] || printf 'refresh-preview+'; }
                echo "change-footer:$("$facts" summary)"
            } ;;
    esac
}

case "${1:-}" in
    --list) "$facts" rows ;;
    --key) shift; key "$@" ;;
    --popup)
        client=$(tmux list-clients -F '#{client_activity} #{client_name}' | sort -rn | awk 'NR == 1 { print $2 }')
        [[ -n "$client" ]] || exit 1
        exec tmux display-popup -c "$client" -E -w 95% -h 95% "$self" ;;
    -h | --help) sed -n '2,/^set /{/^set /d;s/^# \{0,1\}//;p}' "$self" ;;
    ?*) exec "$jump" "$1" ;;
    *)
        SNG_ROWS=$(mktemp)
        export SNG_ROWS
        trap 'rm -f "$SNG_ROWS" "$SNG_ROWS.new"' EXIT
        "$facts" rows >"$SNG_ROWS"
        [[ -s "$SNG_ROWS" ]] || { echo 'sng: no agents have a pane here' >&2; exit 2; }
        if ! { : </dev/tty; } 2>/dev/null; then
            tmux display-popup -E -w 95% -h 95% "$self"
            exit
        fi
        picked=$(SHELL=/bin/bash fzf --ansi --delimiter=$'\t' --with-nth=3 --id-nth=1 --exact --tiebreak=begin --reverse \
            --prompt="$list_prompt" --header="$keys" --footer="$("$facts" summary)" --info=inline-right \
            --preview="$facts card {1}" --preview-window="$card_window" --preview-label=' agent ' \
            --bind "enter:transform($self --key enter {1} {2} {q})" \
            --bind "esc:transform($self --key esc)" \
            --bind "ctrl-r:transform($self --key reply {1} {2})" \
            --bind "ctrl-s:transform($self --key all)" \
            --bind "ctrl-l:transform($self --key screen)" \
            --bind "ctrl-o:execute($here/__tmux_pane_urls.sh --pick {1})" \
            --bind "ctrl-y:execute-silent(printf %s {2} | xsel --clipboard --input)+change-header:copied   $keys" \
            --bind "tab:execute-silent(tmux set-buffer -- {2}; tmux run-shell -b 'sleep 0.1; tmux paste-buffer')+abort" \
            --bind "focus:transform($self --key focus {1} {2})" \
            --bind "change:first" \
            --bind "every(3):bg-transform($self --key tick)" <"$SNG_ROWS") || exit 1
        [[ -n "$picked" ]] || exit 0   # a message to all went out
        # The pane id tells two agents of one name apart.
        "$jump" "${picked%%$'\t'*}" ;;
esac
