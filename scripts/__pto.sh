#!/usr/bin/env bash

# Source generic error handling function
source "$(dirname "$0")/__trap.sh"

# Set strict error handling
set -eo pipefail

# Function to display help message
help_function() {
	echo "Usage: __pto.sh [on|off] [--next-start] [-h|--help]"
	echo ""
	echo "Toggle PTO (Paid Time Off) mode in __boot.sh."
	echo "When PTO mode is enabled, the boot script will use weekend mode"
	echo "even on weekdays (no Slack, no Work profile)."
	echo ""
	echo "Options:"
	echo "  on, off       Set PTO mode; already there means nothing changes."
	echo "                With neither, toggle it."
	echo "  --next-start  Change only what the next start does; leave the"
	echo "                current home or work mode alone."
	echo "  -h, --help    Show this help message and exit."
	echo ""
	echo "Examples:"
	echo "  __pto.sh                    Toggle PTO mode on/off"
	echo "  __pto.sh off --next-start   Regular starts again, mode stays as it is"
}

# Check for help argument
if [[ "$1" == "-h" ]] || [[ "$1" == "--help" ]]; then
	help_function
	exit 0
fi

target="" next_start=0
for arg in "$@"; do
	case "$arg" in
	on) target=1 ;;
	off) target=0 ;;
	--next-start) next_start=1 ;;
	*)
		echo "Error: unknown argument '$arg'" >&2
		help_function >&2
		exit 2
		;;
	esac
done

# Get the directory where this script is located
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
boot_script="$script_dir/__boot.sh"

# Check if __boot.sh exists
if [[ ! -f "$boot_script" ]]; then
	echo "Error: __boot.sh not found at $boot_script" >&2
	exit 1
fi

# Read current timeoff value
current_value=$(grep -E "^timeoff=" "$boot_script" | cut -d= -f2)

if [[ -z "$current_value" ]]; then
	echo "Error: Could not find timeoff setting in __boot.sh" >&2
	exit 1
fi

if [[ "$target" == "$current_value" ]]; then
	echo "PTO mode is already $([[ "$target" == 1 ]] && echo ON || echo OFF). Nothing changed."
	exit 0
fi

# Without on or off, toggle the value
if [[ "${target:-$((1 - current_value))}" == "1" ]]; then
	new_value=1
	mode="ON"
	emoji="🏖️"
	message="PTO mode enabled! Enjoy your time off!"
else
	new_value=0
	mode="OFF"
	emoji="💼"
	message="PTO mode disabled. Back to work mode!"
fi

# Update the file
sed -i "s/^timeoff=.*/timeoff=$new_value/" "$boot_script"

# Verify the change
updated_value=$(grep -E "^timeoff=" "$boot_script" | cut -d= -f2)

if [[ "$updated_value" != "$new_value" ]]; then
	echo "Error: Failed to update timeoff setting" >&2
	exit 1
fi

if [[ "$next_start" == "1" ]]; then
	echo "PTO mode is $mode from the next start. The current mode stays as it is."
	exit 0
fi

# Apply runtime environment switch (mirrors ufp function)
profiles_ini="$HOME/.var/app/io.gitlab.librewolf-community/.librewolf/profiles.ini"

if [[ "$new_value" == "1" ]]; then
	touch /tmp/timeoff_mode
	xdg-settings set default-web-browser io.gitlab.librewolf-community.desktop 2>/dev/null
	if [[ -f "$profiles_ini" ]]; then
		sed -i.bak '/^\[InstallAA67A15BF0F93AE3\]/,/^$/{s|^Default=.*|Default=7fs4462i.decoder|}' "$profiles_ini"
	fi
else
	rm -f /tmp/timeoff_mode
	xdg-settings set default-web-browser google-chrome.desktop 2>/dev/null
	if [[ -f "$profiles_ini" ]]; then
		sed -i.bak '/^\[InstallAA67A15BF0F93AE3\]/,/^$/{s|^Default=.*|Default=j549qbym.Work|}' "$profiles_ini"
	fi
fi

# Refresh tmux status bar
__tmux_active_task.sh --update 2>/dev/null || true
tmux refresh-client -S 2>/dev/null || true

echo ""
echo "  $emoji  $message"
echo ""
echo "  PTO mode is now: $mode"
echo "  (Current setting: timeoff=$new_value)"
echo ""
