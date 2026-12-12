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

display_name="${DISPLAY:-}"
bus_name="org.dotfiles.LayoutPicker.display${display_name//[^a-zA-Z0-9]/_}"
if owner=$(gdbus call --session --timeout 1 --dest org.freedesktop.DBus --object-path /org/freedesktop/DBus \
    --method org.freedesktop.DBus.NameHasOwner "$bus_name" 2>/dev/null) && [[ "$owner" == '(true,)' ]]; then
    if read -r -a area < <(picker_work_area) &&
        reply=$(gdbus call --session --timeout 2 --dest "$bus_name" --object-path /org/dotfiles/LayoutPicker \
            --method org.dotfiles.LayoutPicker.Open -- "${area[@]}" 2>/dev/null) && [[ "$reply" == '(true,)' ]]; then
        exit 0
    fi
fi

exec python3 "$script_dir/__layout_picker.py" --area-file <(picker_work_area) "$bus_name"
