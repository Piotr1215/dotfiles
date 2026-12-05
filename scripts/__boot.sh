#!/usr/bin/env bash

# Source generic error handling function
source __trap.sh
source "$(dirname "${BASH_SOURCE[0]}")/__lib_screen.sh"

# Set strict error handling
set -eo pipefail

# Function to display help message
help_function() {
	echo "Usage: __boot.sh [-h|--help]"
	echo ""
	echo "This script automates the boot process based on the current day of the week."
	echo "It sets specific bash options for error handling and executes different commands"
	echo "depending on whether it's a weekday or weekend."
	echo ""
	echo "Options:"
	echo "  -h, --help    Show this help message and exit."
	echo ""
	echo "Features:"
	echo "  - Sources a generic error handling function from __trap.sh."
	echo "  - Sets specific bash options for error handling (set -eo pipefail)."
	echo "  - Moves Alacritty window to HDMI 0."
	echo "  - Launches Chrome for work (weekdays) or LibreWolf for home (weekends)."
	echo "  - Starts the task tmux session detached (weekdays)."
	echo ""
	echo "Note: This script includes debug options and references to other scripts."
}

# Check for help argument
if [[ "$1" == "-h" ]] || [[ "$1" == "--help" ]]; then
	help_function
	exit 0
fi

weekdays=('Monday' 'Tuesday' 'Wednesday' 'Thursday' 'Friday')

timeoff=0

current_day=$(date +"%A")

echo "$current_day"

# Move the boot Alacritty onto the main screen (xrandr primary) and maximize it
# there. The origin comes from __lib_screen.sh, so this holds for a single 4k
# screen at home (origin 0,0) and for a laptop panel beside an external monitor.
move_alacritty_to_main_screen() {
	/home/decoder/dev/dotfiles/scripts/__panel_adapt.sh 2>/dev/null || true
	local wa_x wa_y
	IFS=' ' read -r wa_x wa_y _ _ < <(get_target_work_area)
	while ! wmctrl -l | grep -q Alacritty; do
		sleep 0.5
	done
	wmctrl -r Alacritty -b remove,maximized_vert,maximized_horz
	wmctrl -r Alacritty -e "0,${wa_x:-0},${wa_y:-0},-1,-1"
	WID=$(xdotool search --onlyvisible --classname Alacritty | head -1)
	sleep 3
	wmctrl -r Alacritty -b add,maximized_vert,maximized_horz
	xdotool windowactivate --sync "$WID"
	xdotool windowraise "$WID"
}

# Bring the work task session up in the background. The tui panes in it report
# on taskwarrior, so it starts after the recurring tasks exist. --no-attach
# keeps it off the screen: the boot alacritty still lands in poke (.zshrc), and
# task waits in the session picker instead of costing a window of its own.
# Absolute paths because tmux lives in /usr/local/bin and the desktop session
# that runs this script does not source the shell rc that puts it on PATH.
start_task_session() {
	if /usr/local/bin/tmux has-session -t task 2>/dev/null; then
		return 0
	fi
	/usr/local/bin/tmuxinator start task --no-attach >/dev/null 2>&1 || true
}

# Size the font for this desk before alacritty starts. Written after the launch,
# the change lands before alacritty watches its imports and the boot window
# keeps the previous desk's size.
/home/decoder/dev/dotfiles/scripts/__alacritty_font_scale.sh 2>/dev/null || true

# Speak's battery profile does not survive the reboot speak needs.
/home/decoder/dev/dotfiles/scripts/__set_graphics_mode.sh login >/dev/null 2>&1 || true

if [[ " ${weekdays[*]} " =~ $current_day ]] && [[ "$timeoff" == 0 ]]; then
	rm -f /tmp/timeoff_mode
	xdg-settings set default-web-browser google-chrome.desktop 2>/dev/null
	/home/decoder/dev/dotfiles/scripts/__create_recurring_tasks.sh
	start_task_session
	/home/decoder/dev/dotfiles/scripts/__slack_launch.sh 2>/dev/null &
	nohup google-chrome-stable >/dev/null 2>&1 &
	alacritty &
	move_alacritty_to_main_screen
else
	# Weekend :)
	touch /tmp/timeoff_mode
	xdg-settings set default-web-browser io.gitlab.librewolf-community.desktop 2>/dev/null
	nohup flatpak run io.gitlab.librewolf-community >/dev/null 2>&1 &
	alacritty &
	move_alacritty_to_main_screen
fi
