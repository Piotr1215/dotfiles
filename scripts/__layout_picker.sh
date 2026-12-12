#!/usr/bin/env bash
# PROJECT: window-manager
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/__lib_screen.sh
source "$script_dir/__lib_screen.sh"

# Resolve the monitor alongside GTK startup. Keep the active-window screen,
# explicit override, and primary-screen fallback used by the numbered layouts.
picker_work_area() {
    local window
    if [[ -z "${LAYOUT_MONITOR:-}" ]] && window=$(xdotool getactivewindow 2>/dev/null); then
        LAYOUT_MONITOR=$(window_monitor "$window") || LAYOUT_MONITOR=""
    fi
    get_target_work_area
}

exec python3 "$script_dir/__layout_picker.py" --area-file <(picker_work_area)
