#!/usr/bin/env bash
if [[ -e "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/speak-mode" ]]; then printf '%s\n' '---'; exit 0; fi
# Argos applet for reminders. The panel answers "how many" and "is anything
# overdue"; everything else is the agenda, the whole list as an org file
# opened in the editor. A consumer of `remind list --json` only: it never
# touches the store, at, or cron.

# Panel label size comes from the screen lib. "R:" rather than an alarm emoji:
# the panel draws a label with no Latin letter about 20 percent larger than its
# neighbours, so a letter keeps it in line with C:OK and T:57C.
source "$HOME/dev/dotfiles/scripts/__lib_screen.sh"
PANEL_SIZE=$(panel_label_size 12)

set -o pipefail

if [ -n "${REMINDER_HELPER:-}" ]; then
	helper="$REMINDER_HELPER"
else
	# The engine lives in its own repo since 21 Nov 2026.
	helper="$HOME/.local/bin/__reminder.sh"
fi

if [ ! -x "$helper" ]; then
	echo "<tt><b>R:</b></tt><tt><span color='#ff4444'>?</span></tt> | font='monospace' size=${PANEL_SIZE}"
	echo "---"
	echo "Reminder helper is unavailable"
	exit 0
fi

# A packet whose time passed in `ufp home` waits for `ufp work`, so it is paused,
# not overdue. The engine holds every check not created with --at-home; a plain
# reminder still rings. Same flag as __cron_at_work.sh reads.
home=false
[ -e "${KENDRA_FN_TIMEOFF_FLAG:-/tmp/timeoff_mode}" ] && home=true
mapfile -t records < <("$helper" list --json 2>/dev/null | jq -r --argjson home "$home" '.[] |
	if $home and .action == "exec" and (.at_home // "") == "" then "paused"
	elif .overdue // false then "overdue" else "ok" end')
count="${#records[@]}"
overdue_count=0
paused_count=0
for record in "${records[@]}"; do
	case "$record" in
	overdue) overdue_count=$((overdue_count + 1)) ;;
	paused) paused_count=$((paused_count + 1)) ;;
	esac
done

if [ "$count" -eq 0 ]; then
	color="#666666"
elif [ "$overdue_count" -gt 0 ]; then
	color="#ff9944"
else
	color="#44ff44"
fi

echo "<tt><b>R:</b></tt><tt><span color='${color}'>${count}</span></tt> | font='monospace' size=${PANEL_SIZE}"
echo "---"
[ "$overdue_count" -gt 0 ] && echo "$overdue_count overdue | color=#ff9944"
[ "$paused_count" -gt 0 ] && echo "⏸ ${paused_count} wait in ufp home and run again at ufp work | color=#888888"
# A new window in the session of the most recent client, the terminal in front
# of Piotr. Not a popup: a ctrl+5 task hint opens its own popup, and tmux will
# not stack one popup on another, so an agenda popup hid every task it opened.
# The window closes when the editor exits. No -t, for the reason
# __task_open.sh gives: a hint runs outside tmux with no client context.
echo "📋 Open agenda | bash='/usr/local/bin/tmux new-window -n reminders \"$helper\" agenda' terminal=false refresh=true"
echo "➕ Add reminder | bash='\"$helper\" add-dialog' terminal=false refresh=true"
echo "---"
echo "Sync clocks | bash='\"$helper\" sync' terminal=false refresh=true"
echo "Refresh | refresh=true"
