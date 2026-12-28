#!/usr/bin/env bash

# PROJECT: window_manager
# Add source and line number wher running in debug mode: __run_with_xtrace.sh __layouts.sh
# Set new line and tab for word splitting
IFS=$'\n\t'

if [[ -z "$1" ]]; then
	echo "Usage: $0 {1-20}"
	exit 1
fi

#{{{ Utility Functions

# DBus destination for tile-helper GNOME Shell extension
DBUS_DEST="org.gnome.Shell"
DBUS_PATH="/org/gnome/Shell/Extensions/TileHelper"
DBUS_IFACE="org.gnome.Shell.Extensions.TileHelper"

# Work area of the target screen (xrandr primary, or LAYOUT_MONITOR), clipped
# to the GNOME work area so the top panel is excluded. Every layout is laid out
# inside this rectangle, so it never spans a second monitor. See __lib_screen.sh.
# shellcheck source=scripts/__lib_screen.sh
source "$(dirname "${BASH_SOURCE[0]}")/__lib_screen.sh"
# A layout handed its terminal (LAYOUT_ALACRITTY_WINDOW, as the ctrl+1 url hint
# does) tiles on that terminal's screen, so a terminal on the projector splits
# there instead of on the primary laptop panel. LAYOUT_MONITOR still wins.
if [[ -z "${LAYOUT_MONITOR:-}" && -n "${LAYOUT_ALACRITTY_WINDOW:-}" ]]; then
	LAYOUT_MONITOR=$(window_monitor "$LAYOUT_ALACRITTY_WINDOW") || LAYOUT_MONITOR=""
elif [[ -z "${LAYOUT_MONITOR:-}" && -n "${LAYOUT_DESK_WINDOW:-}" ]]; then
	LAYOUT_MONITOR=$(window_monitor "$LAYOUT_DESK_WINDOW") || LAYOUT_MONITOR=""
fi
IFS=' ' read -r WA_X WA_Y WA_W WA_H < <(get_target_work_area)
IFS=$'\n\t'
if [[ -z "${WA_W:-}" ]]; then
	echo "Cannot determine screen work area (xrandr/wmctrl)." >&2
	exit 1
fi

# Font size and panel padding follow the main screen too. Both are idempotent
# and only write when the desk changed. They run in the background so their
# ~65 ms do not delay the window move.
{
	"$(dirname "${BASH_SOURCE[0]}")/__alacritty_font_scale.sh"
	"$(dirname "${BASH_SOURCE[0]}")/__panel_adapt.sh"
} >/dev/null 2>&1 &

# Derived work area dimensions
HALF_W=$((WA_W / 2))
MID_X=$((WA_X + HALF_W))

# Tile window by X11 window ID (synchronous unmaximize + move_resize_frame inside Mutter)
tile_place() {
	local wid="$1" x="$2" y="$3" w="$4" h="$5"
	gdbus call --session -d "$DBUS_DEST" -o "$DBUS_PATH" \
		-m "$DBUS_IFACE.TileXid" "$wid" "$x" "$y" "$w" "$h" >/dev/null 2>&1
}

tile_left() { tile_place "$1" "$WA_X" "$WA_Y" "$HALF_W" "$WA_H"; }
tile_right() { tile_place "$1" "$MID_X" "$WA_Y" "$HALF_W" "$WA_H"; }

# True when the window's center lies in the target work area, so Mutter
# would maximize it onto the target screen as it is.
is_on_target_screen() {
	local wid="$1" key val X="" Y="" W="" H=""
	while IFS='=' read -r key val; do
		case "$key" in
		X) X="$val" ;; Y) Y="$val" ;; WIDTH) W="$val" ;; HEIGHT) H="$val" ;;
		esac
	done < <(xdotool getwindowgeometry --shell "$wid" 2>/dev/null)
	[[ "$X" =~ ^-?[0-9]+$ && "$Y" =~ ^-?[0-9]+$ && "$W" =~ ^[0-9]+$ && "$H" =~ ^[0-9]+$ ]] || return 1
	local cx=$((X + W / 2)) cy=$((Y + H / 2))
	((cx >= WA_X && cx < WA_X + WA_W && cy >= WA_Y && cy < WA_Y + WA_H))
}

# Mutter maximizes onto the monitor the window is on, so a window sitting on
# the laptop screen would fill that screen: place it on the target work area
# first, then maximize. A window already on the target screen is maximized
# directly. Placing it first drew it un-maximized at full size (LibreWolf
# with its client-side shadow border, a maximized one at its saved size),
# then maximize redrew it again: the small jump before the window settles.
tile_max() {
	local wid="$1"
	is_on_target_screen "$wid" || tile_place "$wid" "$WA_X" "$WA_Y" "$WA_W" "$WA_H"
	gdbus call --session -d "$DBUS_DEST" -o "$DBUS_PATH" \
		-m "$DBUS_IFACE.MaximizeXid" "$wid" >/dev/null 2>&1
}

tile_minimize() {
	local wid="$1"
	gdbus call --session -d "$DBUS_DEST" -o "$DBUS_PATH" \
		-m "$DBUS_IFACE.MinimizeXid" "$wid" >/dev/null 2>&1
}

# Tile by WM_CLASS name (for direct CLI use)
tile_by_class() {
	local class="$1" x="$2" y="$3" w="$4" h="$5"
	gdbus call --session -d "$DBUS_DEST" -o "$DBUS_PATH" \
		-m "$DBUS_IFACE.Tile" "$class" "$x" "$y" "$w" "$h" >/dev/null 2>&1
}

# Pick next browser window, cycling on repeated calls
# Usage: wid=$(cycle_browser_window "layout_name" "${window_array[@]}")
cycle_browser_window() {
	local layout="$1"; shift
	local -a windows=("$@")
	local state_file="/tmp/layout_${layout}_last_wid"
	local last_wid="" pick="${windows[0]}"

	[[ -f "$state_file" ]] && last_wid=$(<"$state_file")

	if [[ -n "$last_wid" && ${#windows[@]} -gt 1 ]]; then
		local i
		for i in "${!windows[@]}"; do
			if [[ "${windows[$i]}" == "$last_wid" ]]; then
				pick="${windows[$(( (i + 1) % ${#windows[@]} ))]}"
				break
			fi
		done
	fi

	printf '%s' "$pick" > "$state_file"
	printf '%s' "$pick"
}

# Get browser windows (Chrome for work, LibreWolf for home).
# xdotool search --classname also returns helper and popup windows, which
# TileHelper rejects, and in time-off mode the LibreWolf helper was paired with
# the real window so the cycle alternated onto a window that never moved. wmctrl
# lists managed toplevel windows only, with the window IDs Mutter knows.
browser_class_pattern() {
	if [[ -f /tmp/timeoff_mode ]]; then
		printf 'librewolf'
	else
		printf 'google-chrome'
	fi
}
get_browser_windows() {
	local pat wid
	pat=$(browser_class_pattern)
	while IFS=' ' read -r wid _ cls _; do
		[[ "${cls,,}" == *"$pat"* ]] && printf '%d\n' "$wid"
	done < <(wmctrl -l -x 2>/dev/null)
}
get_visible_browser_window() {
	get_browser_windows | head -n 1
}
# Pick the Alacritty window a layout should act on.
# xdotool search returns windows in stacking order, so the old `head -n 1` meant
# "bottom-most terminal in the stack": with several Alacritty windows open, each
# attached to its own tmux session, raising any window reshuffled the list and
# the next layout tiled a different terminal, which reads as the split randomly
# swapping tmux sessions. Prefer the focused window so the layout uses the
# terminal in front of you, and fall back to the lowest XID (oldest window) so
# repeat invocations stay put. Same fix as b181293c, applied to every pick.
get_alacritty_window() {
	local -a windows
	mapfile -t windows < <(xdotool search --onlyvisible --classname Alacritty 2>/dev/null | sort -n)
	[[ ${#windows[@]} -eq 0 ]] && return 1
	# Handoff navigation captures its source terminal before raising the app.
	local requested="${LAYOUT_ALACRITTY_WINDOW:-}"
	for w in "${windows[@]}"; do
		[[ "$w" == "$requested" ]] && { printf '%s\n' "$w"; return 0; }
	done

	local active w
	active=$(xdotool getactivewindow 2>/dev/null)
	if [[ -n "$active" ]]; then
		for w in "${windows[@]}"; do
			[[ "$w" == "$active" ]] && { printf '%s\n' "$w"; return 0; }
		done
	fi

	printf '%s\n' "${windows[0]}"
}

# Pick the Alacritty window max_alacritty should maximize, cycling on repeat.
# get_alacritty_window keeps the focused terminal so split layouts stay put,
# which made ctrl+alt+a land on the same window on every press, so a second
# terminal (the Super+r remote one) was unreachable. Pressed from a terminal,
# this moves to the next one by XID and wraps. Pressed from any other window,
# it brings back the terminal raised last, the top Alacritty entry in
# _NET_CLIENT_LIST_STACKING (bottom to top), else the lowest XID.
next_alacritty_window() {
	local -a windows
	mapfile -t windows < <(xdotool search --onlyvisible --classname Alacritty 2>/dev/null | sort -n)
	[[ ${#windows[@]} -eq 0 ]] && return 1

	local active i
	active=$(xdotool getactivewindow 2>/dev/null)
	for i in "${!windows[@]}"; do
		if [[ "${windows[$i]}" == "$active" ]]; then
			printf '%s\n' "${windows[$(((i + 1) % ${#windows[@]}))]}"
			return 0
		fi
	done

	local -A is_term=()
	local w top=""
	for w in "${windows[@]}"; do is_term[$w]=1; done
	while read -r w; do
		printf -v w '%d' "$w" 2>/dev/null || continue
		[[ -n "${is_term[$w]:-}" ]] && top="$w"
	done < <(xprop -root _NET_CLIENT_LIST_STACKING 2>/dev/null | sed -n 's/.*# //p' | tr ',' '\n' | tr -d ' ')
	printf '%s\n' "${top:-${windows[0]}}"
}
#}}}

is_maximized() {
	local state
	state=$(xprop -id "$1" _NET_WM_STATE 2>/dev/null)
	[[ "$state" == *_FULLSCREEN* || ( "$state" == *MAXIMIZED_HORZ* && "$state" == *MAXIMIZED_VERT* ) ]]
}

max_alacritty() {
	local window
	if [[ -n "${LAYOUT_ALACRITTY_WINDOW:-}" ]]; then
		window=$(get_alacritty_window)
		[[ "$window" == "$LAYOUT_ALACRITTY_WINDOW" ]] || return 1
	else
		window=$(next_alacritty_window)
		# The only terminal, focused and maximized: there is nothing to lay out, so the
		# key opens the list of live agents over it.
		if [[ -n "$window" && "$window" == "$(xdotool getactivewindow 2>/dev/null)" ]] && is_maximized "$window"; then
			"$(dirname "${BASH_SOURCE[0]}")/__sng.sh" --popup
			return 0
		fi
	fi
	if [ -n "$window" ]; then
		tile_max "$window"
	else
		echo "No Alacritty window found."
	fi
}

alacritty_firefox_vertical() {
	local alacritty_window="${1:-}"
	local firefox_window
	local -a browser_windows
	mapfile -t browser_windows < <(get_browser_windows)

	if [[ ${#browser_windows[@]} -eq 0 ]]; then
		echo "No browser window found."
		return 1
	fi

	# An exact destination must stay on the Chrome window just navigated to.
	local candidate
	for candidate in "${browser_windows[@]}"; do
		[[ "$candidate" == "${LAYOUT_BROWSER_WINDOW:-}" ]] && firefox_window="$candidate"
	done
	if [[ -n "${LAYOUT_BROWSER_WINDOW:-}" && -z "$firefox_window" ]]; then
		echo "Requested browser window not found."
		return 1
	fi
	[[ -n "$firefox_window" ]] || firefox_window=$(cycle_browser_window "alacritty_browser" "${browser_windows[@]}")

	[[ -z "$alacritty_window" ]] && alacritty_window=$(get_alacritty_window)
	if [[ -z "$alacritty_window" ]]; then
		echo "No Alacritty window found."
		return 1
	fi

	tile_left "$firefox_window"
	tile_right "$alacritty_window"
}

firefox_firefox_vertical() {
	local alacritty_window
	alacritty_window=$(get_alacritty_window)
	if [ -n "$alacritty_window" ]; then
		tile_minimize "$alacritty_window"
	fi

	local firefox_windows
	mapfile -t firefox_windows < <(get_browser_windows | head -n 2)

	if [ ${#firefox_windows[@]} -eq 2 ]; then
		tile_left "${firefox_windows[0]}"
		tile_right "${firefox_windows[1]}"
	elif [ ${#firefox_windows[@]} -eq 1 ]; then
		echo "Only one Firefox window found."
		max_firefox
	else
		echo "No Firefox windows found."
	fi
}

slack_firefox_vertical() {
	local slack firefox_window
	slack=$(xdotool search --onlyvisible --classname Slack | head -n 1)
	if [[ -z "${slack}" ]]; then
		echo "No Slack window found"
		alacritty_firefox_vertical
		exit 0
	fi

	firefox_window=$(get_browser_windows | head -n 1)
	if [ -z "$firefox_window" ]; then
		echo "No browser window found."
		exit 0
	fi

	tile_left "$slack"
	tile_right "$firefox_window"
}

max_firefox() {
	local window
	window=$(get_visible_browser_window | head -n 1)
	if [ -n "$window" ]; then
		tile_max "$window"
	else
		echo "No Firefox window found."
	fi
}

max_slack() {
	local window
	window=$(xdotool search --onlyvisible --classname Slack | head -n 1)
	if [ -n "$window" ]; then
		tile_max "$window"
	else
		echo "No Slack window found."
	fi
}

slack_alacritty_vertical() {
	local slack_window alacritty_window
	slack_window=$(xdotool search --onlyvisible --classname Slack | head -n 1)
	if [[ -z "${slack_window}" ]]; then
		echo "No Slack window found"
		alacritty_firefox_vertical
		exit 0
	fi

	alacritty_window=$(get_alacritty_window)
	if [ -z "$alacritty_window" ]; then
		echo "No Alacritty window found."
		return 1
	fi

	tile_left "$slack_window"
	tile_right "$alacritty_window"
}

# The reply desk (~/.claude/scripts/__reply_desk.py) passes its own window as
# LAYOUT_DESK_WINDOW: Slack left half, desk right half. Piotr, 5 Dec: "can it
# do __layouts.sh slack app side by side?", "when invoked". While the desk edits
# a draft (LAYOUT_DESK_PLACE=split, the nvim window as LAYOUT_EDITOR_WINDOW) the
# right half splits: desk on the top two thirds, editor on the bottom third
# ("and 1/3 would nvim take?", "so it looks nice and tidy?"). No Slack window
# leaves everything where it is and says nothing; no desk window fails quietly.
# Layout 20 puts the browser window the desk names in LAYOUT_BROWSER_WINDOW on
# the left half instead, for a Linear row (Piotr, 7 Dec: "shouldn't it open
# half half web browser instead of Slack").
desk_vertical() {
	local left_window desk_window="${LAYOUT_DESK_WINDOW:-}" editor_window="${LAYOUT_EDITOR_WINDOW:-}" top_h here w
	[[ -n "$desk_window" ]] || return 1
	if [[ "${1:-slack}" == browser ]]; then
		left_window="${LAYOUT_BROWSER_WINDOW:-}"
	else
		left_window=$(xdotool search --onlyvisible --classname Slack | head -n 1)
	fi
	[[ -n "$left_window" ]] || return 0
	# A window on another workspace comes to this one first: TileXid
	# unminimizes and unmaximizes, but activating a window elsewhere would
	# switch workspaces (Piotr, 5 Dec: "ctrl-alt-r doesn't bring slack and the
	# gtk app together").
	here=$(xdotool get_desktop 2>/dev/null) || here=""
	if [[ "$here" =~ ^[0-9]+$ ]]; then
		for w in "$left_window" "$desk_window" $editor_window; do
			xdotool set_desktop_for_window "$w" "$here" 2>/dev/null || true
		done
	fi
	tile_left "$left_window"
	if [[ "${LAYOUT_DESK_PLACE:-half}" == split && -n "$editor_window" ]]; then
		top_h=$((WA_H * 2 / 3))
		tile_place "$desk_window" "$MID_X" "$WA_Y" "$HALF_W" "$top_h"
		tile_place "$editor_window" "$MID_X" "$((WA_Y + top_h))" "$HALF_W" "$((WA_H - top_h))"
	else
		tile_right "$desk_window"
	fi
}

firefox_firefox_alacritty() {
	# 3-window layout: 2 browser top, alacritty bottom
	local half_w=$((WA_W / 2))
	local half_h=$((WA_H / 2))
	local bottom_y=$((WA_Y + half_h))

	local firefox_windows alacritty
	mapfile -t firefox_windows < <(get_browser_windows | head -n 2)
	if [[ -n "${LAYOUT_BROWSER_WINDOW:-}" && -n "${LAYOUT_BROWSER_WINDOW_2:-}" && "$LAYOUT_BROWSER_WINDOW" != "$LAYOUT_BROWSER_WINDOW_2" ]]; then
		firefox_windows=("$LAYOUT_BROWSER_WINDOW" "$LAYOUT_BROWSER_WINDOW_2")
	fi
	alacritty=$(get_alacritty_window)

	if [ ${#firefox_windows[@]} -eq 2 ] && [ -n "$alacritty" ]; then
		tile_place "${firefox_windows[0]}" "$WA_X" "$WA_Y" "$half_w" "$half_h"
		tile_place "${firefox_windows[1]}" "$((WA_X + half_w))" "$WA_Y" "$half_w" "$half_h"
		tile_place "$alacritty" "$WA_X" "$bottom_y" "$WA_W" "$half_h"
	elif [ ${#firefox_windows[@]} -eq 1 ]; then
		echo "Only one Firefox window found."
		alacritty_firefox_vertical
	else
		echo "No Firefox windows found."
	fi
}

slack_browser_alacritty() {
	# 3-window layout: slack left, browser top-right, alacritty bottom-right
	local third_w=$((WA_W / 3))
	local two_third_w=$((WA_W - third_w))
	local half_h=$((WA_H / 2))

	local slack browser alacritty
	slack=$(xdotool search --onlyvisible --classname Slack | head -n 1)
	browser=${LAYOUT_BROWSER_WINDOW:-$(get_visible_browser_window | head -n 1)}
	alacritty=$(get_alacritty_window)

	if [[ -n "$slack" && -n "$browser" && -n "$alacritty" ]]; then
		tile_place "$slack" "$WA_X" "$WA_Y" "$third_w" "$WA_H"
		tile_place "$browser" "$((WA_X + third_w))" "$WA_Y" "$two_third_w" "$half_h"
		tile_place "$alacritty" "$((WA_X + third_w))" "$((WA_Y + half_h))" "$two_third_w" "$half_h"
	else
		echo "Need slack, browser, and alacritty for this layout"
	fi
}

slack_browser_browser() {
	# 3-window layout: slack left, 2 browsers stacked right
	local third_w=$((WA_W / 3))
	local two_third_w=$((WA_W - third_w))
	local half_h=$((WA_H / 2))

	local slack
	slack=$(xdotool search --onlyvisible --classname Slack | head -n 1)
	local browsers
	mapfile -t browsers < <(get_browser_windows | head -n 2)

	if [[ -n "$slack" && ${#browsers[@]} -ge 2 ]]; then
		tile_place "$slack" "$WA_X" "$WA_Y" "$third_w" "$WA_H"
		tile_place "${browsers[0]}" "$((WA_X + third_w))" "$WA_Y" "$two_third_w" "$half_h"
		tile_place "${browsers[1]}" "$((WA_X + third_w))" "$((WA_Y + half_h))" "$two_third_w" "$half_h"
	else
		echo "Need slack and 2 browsers for this layout"
	fi
}

browser_browser_browser() {
	# 3-window layout: 1 browser left, 2 browsers stacked right (comparison mode)
	local half_w=$((WA_W / 2))
	local half_h=$((WA_H / 2))

	local browsers
	mapfile -t browsers < <(get_browser_windows | head -n 3)

	if [[ ${#browsers[@]} -ge 3 ]]; then
		tile_place "${browsers[0]}" "$WA_X" "$WA_Y" "$half_w" "$WA_H"
		tile_place "${browsers[1]}" "$((WA_X + half_w))" "$WA_Y" "$half_w" "$half_h"
		tile_place "${browsers[2]}" "$((WA_X + half_w))" "$((WA_Y + half_h))" "$half_w" "$half_h"
	else
		echo "Need 3 browsers for this layout"
	fi
}

browser_browser_alacritty_slack() {
	# 4-window: 2 browsers top, slack bottom-left, alacritty bottom-right
	# Consistent: slack=bottom-left, alacritty=bottom-right (least surprise)
	local half_w=$((WA_W / 2))
	local half_h=$((WA_H / 2))

	local browsers alacritty slack
	mapfile -t browsers < <(get_browser_windows | head -n 2)
	alacritty=$(get_alacritty_window)
	slack=$(xdotool search --onlyvisible --classname Slack | head -n 1)

	if [[ ${#browsers[@]} -ge 2 && -n "$alacritty" && -n "$slack" ]]; then
		tile_place "${browsers[0]}" "$WA_X" "$WA_Y" "$half_w" "$half_h"
		tile_place "${browsers[1]}" "$((WA_X + half_w))" "$WA_Y" "$half_w" "$half_h"
		tile_place "$slack" "$WA_X" "$((WA_Y + half_h))" "$half_w" "$half_h"
		tile_place "$alacritty" "$((WA_X + half_w))" "$((WA_Y + half_h))" "$half_w" "$half_h"
	else
		echo "Need 2 browsers, alacritty, and slack for this layout"
	fi
}

browser_browser_browser_alacritty() {
	# 4-window: 3 browsers + alacritty (2 top, 2 bottom)
	local half_w=$((WA_W / 2))
	local half_h=$((WA_H / 2))

	local browsers alacritty
	mapfile -t browsers < <(get_browser_windows | head -n 3)
	alacritty=$(get_alacritty_window)

	if [[ ${#browsers[@]} -ge 3 && -n "$alacritty" ]]; then
		tile_place "${browsers[0]}" "$WA_X" "$WA_Y" "$half_w" "$half_h"
		tile_place "${browsers[1]}" "$((WA_X + half_w))" "$WA_Y" "$half_w" "$half_h"
		tile_place "${browsers[2]}" "$WA_X" "$((WA_Y + half_h))" "$half_w" "$half_h"
		tile_place "$alacritty" "$((WA_X + half_w))" "$((WA_Y + half_h))" "$half_w" "$half_h"
	else
		echo "Need 3 browsers and alacritty for this layout"
	fi
}

chatgpt_alacritty_vertical() {
	local firefox_window alacritty_window
	local -a browser_windows
	mapfile -t browser_windows < <(get_browser_windows)

	# PROJECT: brotab
	# Check if ChatGPT tab exists using brotab
	local claude_tab_id=""
	if [[ ${#browser_windows[@]} -gt 0 ]]; then
		claude_tab_id=$(brotab list 2>/dev/null | grep "https://chatgpt\.com" | head -n 1 | cut -f1)
	fi

	if [[ -n "$claude_tab_id" ]]; then
		brotab activate "$claude_tab_id" 2>/dev/null
		firefox_window=$(cycle_browser_window "chatgpt_browser" "${browser_windows[@]}")
		xdotool windowactivate "$firefox_window"
	else
		if [[ -f /tmp/timeoff_mode ]]; then
			flatpak run io.gitlab.librewolf-community "https://chatgpt.com" 2>/dev/null &
		else
			google-chrome-stable "https://chatgpt.com" 2>/dev/null &
		fi
		if [[ ${#browser_windows[@]} -eq 0 ]]; then
			sleep 2
			mapfile -t browser_windows < <(get_browser_windows)
		fi
		sleep 0.5
		firefox_window=$(cycle_browser_window "chatgpt_browser" "${browser_windows[@]}")
	fi

	if [[ -z "$firefox_window" ]]; then
		echo "No browser window found."
		return 1
	fi

	alacritty_window=$(get_alacritty_window)
	if [[ -z "$alacritty_window" ]]; then
		echo "No Alacritty window found."
		return 1
	fi

	tile_left "$firefox_window"
	tile_right "$alacritty_window"
}


alacritty_alacritty_vertical() {
	local -a alacritty_windows
	# Sort by XID so left/right assignment is stable across invocations
	# (xdotool's default order depends on focus/stacking and would swap sides)
	mapfile -t alacritty_windows < <(xdotool search --onlyvisible --classname Alacritty 2>/dev/null | sort -n)

	if [[ ${#alacritty_windows[@]} -lt 2 ]]; then
		echo "Need at least 2 Alacritty windows."
		return 1
	fi

	tile_left "${alacritty_windows[0]}"
	tile_right "${alacritty_windows[1]}"
}

# Same split as layout 2, but focus ends on the terminal instead of the browser.
# Used by the alacritty ctrl+1 url hint: hint mode survives focus loss, so with
# focus back on the terminal the labels are still live and the next letter picks
# another url. Chrome raises itself when the new tab finishes loading, which
# lands after the tiling, so the activate is re-asserted for ~2s to win that
# race; a single call is silently overridden.
alacritty_firefox_vertical_focus_terminal() {
	# Resolve the terminal before tiling: Chrome raises itself while the layout
	# runs, so a second lookup afterwards can hand back a different window than
	# the one that was tiled.
	local alacritty_window i
	alacritty_window=$(get_alacritty_window)
	if [[ -z "$alacritty_window" ]]; then
		echo "No Alacritty window found." >&2
		return 1
	fi

	alacritty_firefox_vertical "$alacritty_window" || return 1

	for ((i = 0; i < 8; i++)); do
		xdotool windowactivate "$alacritty_window" >/dev/null 2>&1
		sleep 0.25
	done
}

case $1 in
1) max_alacritty ;;
2) alacritty_firefox_vertical ;;
3) firefox_firefox_vertical ;;
4) slack_firefox_vertical ;;
5) max_firefox ;;
6) max_slack ;;
7) firefox_firefox_alacritty ;;
8) slack_alacritty_vertical ;;
9) chatgpt_alacritty_vertical ;;
10) slack_browser_alacritty ;;
11) slack_browser_browser ;;
12) browser_browser_browser ;;
13) browser_browser_alacritty_slack ;;
14) browser_browser_browser_alacritty ;;
17) alacritty_alacritty_vertical ;;
18) alacritty_firefox_vertical_focus_terminal ;;
19) desk_vertical slack ;;
20) desk_vertical browser ;;
*)
	echo "Usage: $0 {1-20}"
	exit 1
	;;
esac
