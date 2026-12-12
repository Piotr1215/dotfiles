#!/usr/bin/env bash
# PROJECT: window-manager
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/__lib_screen.sh
source "$script_dir/__lib_screen.sh"

# Follow the window that opened the picker, with the same override and
# primary-screen fallback as the numbered layouts.
if [[ -z "${LAYOUT_MONITOR:-}" ]] && window=$(xdotool getactivewindow 2>/dev/null); then
    LAYOUT_MONITOR=$(window_monitor "$window") || LAYOUT_MONITOR=""
fi
if ! work_area=$(get_target_work_area); then
    notify-send "Layout Picker" "Could not determine the screen work area."
    exit 1
fi
exec python3 "$script_dir/__layout_picker.py" "$work_area"
