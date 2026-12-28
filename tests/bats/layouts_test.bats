#!/usr/bin/env bats

# xdotool search returns windows in stacking order, so a `head -n 1` pick means
# "bottom-most terminal in the stack". With several Alacritty windows open, each
# holding its own tmux session, raising any one of them reshuffled that list and
# the next layout tiled a different terminal, which reads as the split swapping
# tmux sessions at random. These tests pin the two properties that stop it: the
# focused terminal wins, and the fallback does not move when stacking does.

setup() {
  LAYOUTS="${BATS_TEST_DIRNAME}/../../scripts/__layouts.sh"
}

# Load the real helper out of __layouts.sh (the script itself exits without a
# layout argument) with xdotool stubbed to a scripted stacking order.
pick() {
  local stack="$1" active="$2"
  STACK="$stack" ACTIVE="$active" bash -c '
    IFS=$'"'"'\n\t'"'"'
    source <(sed -n "/^get_alacritty_window()/,/^}/p" "'"$LAYOUTS"'")
    xdotool() {
      case "$1 $2" in
        "search --onlyvisible") [[ -n "$STACK" ]] && tr " " "\n" <<< "$STACK" ;;
        "getactivewindow ") [[ -n "$ACTIVE" ]] && printf "%s\n" "$ACTIVE" ;;
      esac
      return 0
    }
    get_alacritty_window
  '
}

@test "focused terminal is picked regardless of stacking order" {
  run pick "125829125 96468997 102760453 62914565" 102760453
  [ "$status" -eq 0 ]
  [ "$output" = "102760453" ]

  run pick "62914565 102760453 125829125 96468997" 102760453
  [ "$status" -eq 0 ]
  [ "$output" = "102760453" ]
}

@test "focus outside alacritty falls back to the same window every time" {
  # 73400324 is a browser or the rofi picker: neither is in the terminal list.
  run pick "125829125 96468997 102760453 62914565" 73400324
  [ "$output" = "62914565" ]

  run pick "62914565 102760453 125829125 96468997" 73400324
  [ "$output" = "62914565" ]
}

@test "handoff pins its source terminal after the browser takes focus" {
  export LAYOUT_ALACRITTY_WINDOW=96468997
  run pick "125829125 96468997 102760453 62914565" 73400324
  [ "$status" -eq 0 ]
  [ "$output" = "96468997" ]
}

@test "stale handoff terminal falls back to a real terminal" {
  export LAYOUT_ALACRITTY_WINDOW=999
  run pick "96468997 62914565" 73400324
  [ "$output" = "62914565" ]
}

@test "handoff browser window bypasses normal layout cycling" {
  run bash -c '
    source <(sed -n "/^alacritty_firefox_vertical()/,/^}/p" "$1")
    get_browser_windows() { printf "111\n222\n"; }
    cycle_browser_window() { echo unexpected-cycle >&2; return 1; }
    tile_left() { echo "left:$1"; }
    tile_right() { echo "right:$1"; }
    LAYOUT_BROWSER_WINDOW=222 alacritty_firefox_vertical 333
  ' bash "$LAYOUTS"
  [ "$status" -eq 0 ]
  [ "$output" = $'left:222\nright:333' ]
}

# Same harness for next_alacritty_window, with xprop stubbed to a scripted
# _NET_CLIENT_LIST_STACKING (bottom to top, hex, as xprop prints it).
pick_next() {
  local stack="$1" active="$2" stacking="$3"
  STACK="$stack" ACTIVE="$active" STACKING="$stacking" bash -c '
    IFS=$'"'"'\n\t'"'"'
    source <(sed -n "/^next_alacritty_window()/,/^}/p" "'"$LAYOUTS"'")
    xdotool() {
      case "$1 $2" in
        "search --onlyvisible") [[ -n "$STACK" ]] && tr " " "\n" <<< "$STACK" ;;
        "getactivewindow ") [[ -n "$ACTIVE" ]] && printf "%s\n" "$ACTIVE" ;;
      esac
      return 0
    }
    xprop() {
      [[ -n "$STACKING" ]] && printf "_NET_CLIENT_LIST_STACKING(WINDOW): window id # %s\n" "$STACKING"
      return 0
    }
    next_alacritty_window
  '
}

@test "max alacritty from a terminal moves to the next terminal by xid" {
  run pick_next "96468997 62914565" 62914565 ""
  [ "$status" -eq 0 ]
  [ "$output" = "96468997" ]
}

@test "max alacritty wraps from the newest terminal to the oldest" {
  run pick_next "96468997 62914565" 96468997 ""
  [ "$output" = "62914565" ]
}

@test "max alacritty with one terminal keeps it" {
  run pick_next "62914565" 62914565 ""
  [ "$output" = "62914565" ]
}

@test "max alacritty from another window brings back the terminal raised last" {
  # 0x3c00017 is a browser; 0x5c00005 (96468997) sits above 0x3c00005 (62914565).
  run pick_next "62914565 96468997" 62914583 "0x3c00005, 0x3c00017, 0x5c00005"
  [ "$output" = "96468997" ]

  run pick_next "62914565 96468997" 62914583 "0x5c00005, 0x3c00017, 0x3c00005"
  [ "$output" = "62914565" ]
}

@test "max alacritty without a stacking list falls back to the lowest xid" {
  run pick_next "96468997 62914565" 73400324 ""
  [ "$output" = "62914565" ]
}

@test "max alacritty with no terminal fails" {
  run pick_next "" 73400324 ""
  [ "$status" -eq 1 ]
}

@test "max alacritty cycles instead of reusing the split-layout pick" {
  run sed -n '/^max_alacritty()/,/^}/p' "$LAYOUTS"
  [[ "$output" == *'next_alacritty_window'* ]]
}

# next window, active window, its state -> what one press of ctrl+alt+a does
press_max() {
  bash -c '
    d=$(mktemp -d); trap "rm -rf $d" EXIT; mkdir "$d/scripts"
    printf "#!/bin/sh\necho list \$1\n" > "$d/scripts/__sng.sh"; chmod +x "$d/scripts/__sng.sh"
    { sed -n "/^is_maximized()/,/^}/p; /^max_alacritty()/,/^}/p" "$1"; } > "$d/scripts/max.sh"; source "$d/scripts/max.sh"
    next=$2 active=$3 props=$4
    next_alacritty_window() { echo "$next"; }; xdotool() { echo "$active"; }; xprop() { echo "$props"; }
    tile_max() { echo "max $1"; }
    unset LAYOUT_ALACRITTY_WINDOW; max_alacritty' _ "$LAYOUTS" "$@"
}

@test "max alacritty opens the agent list only when there is nothing left to maximize" {
  local full='_NET_WM_STATE(ATOM) = _NET_WM_STATE_MAXIMIZED_HORZ, _NET_WM_STATE_MAXIMIZED_VERT'
  [ "$(press_max 5 5 "$full")" = "list --popup" ]
  [ "$(press_max 5 5 '_NET_WM_STATE(ATOM) = _NET_WM_STATE_MAXIMIZED_VERT')" = "max 5" ]   # tiled to a half
  [ "$(press_max 7 5 "$full")" = "max 7" ]   # a second terminal still comes next
  [ "$(press_max 5 9 "$full")" = "max 5" ]   # pressed from the browser
}

@test "no active window falls back to the lowest xid" {
  run pick "96468997 62914565" ""
  [ "$output" = "62914565" ]
}

@test "no alacritty window returns empty and fails" {
  run pick "" 73400324
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

@test "every alacritty pick goes through the helper" {
  run grep -c 'classname Alacritty' "$LAYOUTS"
  # Three direct searches survive by design: the two helpers (focused pick for
  # splits, cycling pick for max), and the two-window split (layout 17) which
  # needs the sorted pair, not a single window.
  [ "$output" -eq 3 ]
}

# The work area no longer starts at 0,0 when a laptop panel sits left of the
# main screen, so a width used as an x coordinate lands on the wrong screen.
@test "no tile call uses a bare width as its x coordinate" {
  run grep -nE 'tile_place [^ ]+ "\$(HALF_W|half_w|third_w|two_third_w)"' "$LAYOUTS"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

@test "work area comes from the screen lib, not the raw wmctrl bounding box" {
  run grep -c 'wmctrl -d' "$LAYOUTS"
  [ "$output" -eq 0 ]
  run grep -c 'get_target_work_area' "$LAYOUTS"
  [ "$output" -eq 1 ]
}

@test "handoff refuses a missing requested browser instead of cycling" {
  run bash -c '
    source <(sed -n "/^alacritty_firefox_vertical()/,/^}/p" "$1")
    get_browser_windows() { echo 333; }
    cycle_browser_window() { echo wrong >&2; return 1; }
    LAYOUT_BROWSER_WINDOW=222 alacritty_firefox_vertical 111
  ' bash "$LAYOUTS"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Requested browser window not found."* ]]
  [[ "$output" != *wrong* ]]
}

# TileXid unmaximizes inside Mutter. The extra wmctrl unmaximize ran outside
# it, so the shell animated it.
@test "slack split tiles without a separate wmctrl unmaximize" {
  run bash -c '
    source <(sed -n "/^slack_alacritty_vertical()/,/^}/p" "$1")
    xdotool() { echo 222; }
    get_alacritty_window() { echo 333; }
    wmctrl() { echo "wmctrl:$*"; }
    tile_left() { echo "left:$1"; }
    tile_right() { echo "right:$1"; }
    slack_alacritty_vertical
  ' bash "$LAYOUTS"
  [ "$status" -eq 0 ]
  [ "$output" = $'left:222\nright:333' ]
}

# Layouts 19 and 20: the reply desk hands over its own window; Slack (19) or
# the browser window it names (20, LEFT=browser) left, desk right.
desk_split() {
  SLACK="$1" bash -c '
    source <(sed -n "/^desk_vertical()/,/^}/p" "$1")
    WA_Y=64 WA_H=2100 HALF_W=1920 MID_X=1920
    xdotool() {
      case "$1" in
      search) [[ -n "$SLACK" ]] && echo "$SLACK" ;;
      get_desktop) echo 1 ;;
      set_desktop_for_window) echo "desktop:$2:$3" ;;
      esac
      return 0
    }
    tile_left() { echo "left:$1"; }
    tile_right() { echo "right:$1"; }
    tile_place() { echo "place:$*"; }
    desk_vertical "${LEFT:-slack}"
  ' bash "$LAYOUTS"
}

@test "reply desk split tiles slack left and the desk right" {
  LAYOUT_DESK_WINDOW=444 run desk_split 222
  [ "$status" -eq 0 ]
  [ "$output" = $'desktop:222:1\ndesktop:444:1\nleft:222\nright:444' ]
}

@test "reply desk editing splits the right half: desk top two thirds, editor bottom third" {
  LAYOUT_DESK_WINDOW=444 LAYOUT_DESK_PLACE=split LAYOUT_EDITOR_WINDOW=555 run desk_split 222
  [ "$status" -eq 0 ]
  # 64 + 1400 = 1464 and 1400 + 700 = 2100: no gap, no overlap.
  [ "$output" = $'desktop:222:1\ndesktop:444:1\ndesktop:555:1\nleft:222\nplace:444 1920 64 1920 1400\nplace:555 1920 1464 1920 700' ]
}

@test "reply desk split without the editor window keeps the full right half" {
  LAYOUT_DESK_WINDOW=444 LAYOUT_DESK_PLACE=split LAYOUT_EDITOR_WINDOW="" run desk_split 222
  [ "$output" = $'desktop:222:1\ndesktop:444:1\nleft:222\nright:444' ]
}

@test "reply desk split without slack moves nothing and succeeds quietly" {
  LAYOUT_DESK_WINDOW=444 run desk_split ""
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "layout 20 tiles the browser the desk names left and the desk right, never Slack" {
  LAYOUT_DESK_WINDOW=444 LAYOUT_BROWSER_WINDOW=777 LEFT=browser run desk_split 222
  [ "$status" -eq 0 ]
  [ "$output" = $'desktop:777:1\ndesktop:444:1\nleft:777\nright:444' ]
}

@test "layout 20 without a browser window moves nothing and succeeds quietly" {
  LAYOUT_DESK_WINDOW=444 LAYOUT_BROWSER_WINDOW="" LEFT=browser run desk_split 222
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "reply desk split without the desk window moves nothing" {
  LAYOUT_DESK_WINDOW="" run desk_split 222
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

# Layout 5 (ctrl+alt+e) placed the window at the full work area before
# maximizing it. A maximized browser went to its saved size and back, and a
# half-tiled LibreWolf drew its client-side shadow border at full size before
# maximize dropped it: a visible jump. A window already on the target screen
# is maximized directly; only one on another screen is moved first.
max_calls() {
  local x="$1" y="$2" w="$3" h="$4"
  # tile_max sends gdbus output to /dev/null, so the stubs log to a file.
  local log="$BATS_TEST_TMPDIR/calls"
  GX="$x" GY="$y" GW="$w" GH="$h" LOG="$log" bash -c '
    source <(sed -n "/^is_on_target_screen()/,/^}/p;/^tile_max()/,/^}/p" "$1")
    WA_X=0 WA_Y=64 WA_W=3840 WA_H=2128
    xdotool() { printf "WINDOW=7\nX=%s\nY=%s\nWIDTH=%s\nHEIGHT=%s\n" "$GX" "$GY" "$GW" "$GH"; }
    tile_place() { echo "place:$*" >> "$LOG"; }
    gdbus() { echo "maximize:${*: -1}" >> "$LOG"; }
    tile_max 7
  ' bash "$LAYOUTS"
  cat "$log"
}

@test "maximized window on the target screen is maximized without placing" {
  run max_calls 0 64 3840 2128
  [ "$status" -eq 0 ]
  [ "$output" = "maximize:7" ]
}

@test "half-tiled window with a shadow border is maximized without placing" {
  # LibreWolf left half: the X window reaches past the screen edge by its
  # client-side shadow, so the top-left alone would read as off screen.
  run max_calls -26 38 1972 2180
  [ "$output" = "maximize:7" ]
}

@test "window on another screen is moved to the target first" {
  run max_calls 3840 0 1920 1080
  [ "$output" = $'place:7 0 64 3840 2128\nmaximize:7' ]
}

# Flipping enable-animations around each layout reached every GTK client via
# gsd-xsettings; browsers read it as prefers-reduced-motion and restyled twice
# per keypress. tile-helper skips the shell effect per window instead.
@test "layouts never toggle the global animation setting" {
  run grep -n 'enable-animations' "$LAYOUTS"
  [ "$status" -eq 1 ]
}

# The ctrl+1 url hint names its terminal in LAYOUT_ALACRITTY_WINDOW. With a
# projector beside the laptop the laptop panel stays primary, so a layout that
# ignored the terminal split on the laptop while the terminal sat on the
# projector. Runs the real layout 18 from a temp copy (the font and panel
# scripts are stubbed there, so no real config is written) and records the
# TileXid geometry: terminal 111 sits on RIGHT, Chrome is 0xde = 222.
split_from_terminal() {
  local dir="$BATS_TEST_TMPDIR" name
  mkdir -p "$dir/scripts" "$dir/bin"
  cp "$LAYOUTS" "${BATS_TEST_DIRNAME}/../../scripts/__lib_screen.sh" "$dir/scripts/"
  for name in __alacritty_font_scale.sh __panel_adapt.sh; do
    printf '#!/bin/sh\nexit 0\n' >"$dir/scripts/$name"
  done
  cat >"$dir/bin/xdotool" <<'STUB'
#!/bin/sh
case "$1" in
search|getactivewindow) echo 111 ;;
getwindowgeometry) printf 'WINDOW=111\nX=2100\nY=100\nWIDTH=800\nHEIGHT=600\nSCREEN=0\n' ;;
esac
STUB
  cat >"$dir/bin/wmctrl" <<'STUB'
#!/bin/sh
case "$*" in
-d) echo '0 * DG: 4000x1200 VP: 0,0 WA: 0,40 4000x1160' ;;
# The browser he uses follows the live ufp switch, so the test passes at home and at work.
*) [ -f /tmp/timeoff_mode ] && b=librewolf.LibreWolf || b=google-chrome.Google-chrome; echo "0x000000de 0 $b host Browser" ;;
esac
STUB
  printf '#!/bin/sh\necho "LEFT connected primary 2000x1200+0+0"\necho "RIGHT connected 2000x1200+2000+0"\n' >"$dir/bin/xrandr"
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>"%s/tiles"\n' "$dir" >"$dir/bin/gdbus"
  printf '#!/bin/sh\nexit 0\n' >"$dir/bin/sleep"
  chmod +x "$dir"/scripts/* "$dir"/bin/*
  : >"$dir/tiles"
  PATH="$dir/bin:$PATH" bash "$dir/scripts/__layouts.sh" 18 >/dev/null 2>&1
  grep -o 'TileXid .*' "$dir/tiles"
}

@test "url hint split lands on the terminal's screen, not the primary" {
  LAYOUT_ALACRITTY_WINDOW=111 run split_from_terminal
  [ "$output" = $'TileXid 222 2000 40 1000 1160\nTileXid 111 3000 40 1000 1160' ]
}

@test "layout without a named terminal still splits on the primary" {
  run split_from_terminal
  [ "$output" = $'TileXid 222 0 40 1000 1160\nTileXid 111 1000 40 1000 1160' ]
}

@test "LAYOUT_MONITOR set by the caller wins over the terminal's screen" {
  LAYOUT_MONITOR=LEFT LAYOUT_ALACRITTY_WINDOW=111 run split_from_terminal
  [ "$output" = $'TileXid 222 0 40 1000 1160\nTileXid 111 1000 40 1000 1160' ]
}
