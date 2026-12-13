#!/usr/bin/env bash

set -euo pipefail

ensure=false
repair=false
status=false
sync=false
sync_mode=false
sync_client=""
manual_zoom=false
upgrade_legacy=false
case "${1:-}" in
--upgrade-legacy)
  target_pane="${2:-}"
  [[ -n "$target_pane" ]] || { printf 'usage: %s --upgrade-legacy content-pane\n' "${0##*/}" >&2; exit 2; }
  upgrade_legacy=true
  ;;
--ensure-session)
  session_name="${2:-}"
  if [[ -z "$session_name" ]]; then
    printf 'usage: %s --ensure-session session-name\n' "${0##*/}" >&2
    exit 2
  fi
  [[ "$session_name" =~ (_[0-9a-f]{4}$|^side-b-[0-9a-f]{12}$) ]] && exit 0
  target_pane="$(tmux display-message -p -t "$session_name" '#{pane_id}' 2>/dev/null || true)"
  [ -n "$target_pane" ] || exit 0
  ensure=true
  ;;
--repair-window)
  window_id="${2:-}"
  if [[ -z "$window_id" ]]; then
    printf 'usage: %s --repair-window window-id\n' "${0##*/}" >&2
    exit 2
  fi
  window_id="$(tmux display-message -p -t "$window_id" '#{window_id}' 2>/dev/null || true)"
  [ -n "$window_id" ] || exit 0
  repair=true
  ;;
--status)
  target_pane="${2:-${TMUX_PANE:-}}"
  if [[ -z "$target_pane" ]]; then
    target_pane="$(tmux display-message -p '#{pane_id}' 2>/dev/null || true)"
  fi
  status=true
  ;;
--toggle-client)
  sync_client="${2:-}"
  target_pane="${3:-}"
  if [[ -z "$sync_client" || -z "$target_pane" ]]; then
    printf 'usage: %s --toggle-client client-name pane-id\n' "${0##*/}" >&2
    exit 2
  fi
  ;;
--sync-client)
  sync_client="${2:-}"
  # An empty client is the boot case, not a typo. tmuxinator builds every
  # session detached at login, so the hooks that pass "#{hook_client}" fire
  # before any client exists and expand it to "". Nothing is on screen to sync,
  # so this is the same no-op as an unresolvable pane below, and it must stay
  # silent: a usage error here printed into the first pane that attached.
  if [[ -z "$sync_client" ]]; then
    exit 0
  fi
  # display-message -c selects the message client, not its pane context. An
  # inherited TMUX_PANE can point at another window, so read the client's row.
  target_pane="$(tmux list-clients -F '#{client_name}|#{pane_id}' 2>/dev/null \
    | awk -F'|' -v client="$sync_client" '$1 == client { print $2; exit }' || true)"
  [ -n "$target_pane" ] || exit 0
  sync=true
  ;;
--sync-mode)
  mode_file="${TMUX_READING_MARGIN_TIMEOFF_FILE:-${TIMEOFF_MODE_FILE:-/tmp/timeoff_mode}}"
  if [[ ! -f "$mode_file" || ! -r "$mode_file" ]]; then
    script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
    "$script_dir/__play_track.sh" __conceal
  fi
  while IFS= read -r window_id; do
    "$0" --sync-mode-window "$window_id"
  done < <(tmux list-windows -a -F '#{window_id} #{@reading_margin_pane}' 2>/dev/null \
    | awk 'NF == 2 && !seen[$1]++ {print $1}')
  exit 0
  ;;
--sync-window|--sync-mode-window)
  window_id="${2:-}"
  if [[ -z "$window_id" ]]; then
    printf 'usage: %s --sync-window window-id\n' "${0##*/}" >&2
    exit 2
  fi
  window_id="$(tmux display-message -p -t "$window_id" '#{window_id}' 2>/dev/null || true)"
  [ -n "$window_id" ] || exit 0
  sync=true
  if [[ "$1" == --sync-mode-window ]]; then sync_mode=true; fi
  ;;
--toggle-zoom)
  target_pane="${2:-${TMUX_PANE:-}}"
  if [[ -z "$target_pane" ]]; then
    printf 'usage: %s --toggle-zoom pane-id\n' "${0##*/}" >&2
    exit 2
  fi
  manual_zoom=true
  ;;
*)
  target_pane="${1:-${TMUX_PANE:-}}"
  ;;
esac
if ! $repair && ! $sync && [[ -z "$target_pane" ]]; then
  printf 'usage: %s pane-id | --ensure-session session-name\n' "${0##*/}" >&2
  exit 2
fi

if ! $repair && [[ -z "${window_id:-}" ]]; then
  window_id="$(tmux display-message -p -t "$target_pane" '#{window_id}')"
fi
# Hooks run in the background, so the window can close between the lookup above
# and a later write. tmux prints such a failure as "returned 1" into whatever
# pane is on screen. A closed window has nothing left to fix: exit clean.
# display-message exits 0 on a missing target, so test its output instead.
if $repair || $sync || $ensure; then
  trap 'rc=$?; ((rc)) && [[ -z "$(tmux display-message -p -t "$window_id" "#{window_id}" 2>/dev/null)" ]] && exit 0' EXIT
fi
# Skipped windows have a fixed margin at startup. Do not add another one
# automatically, but allow a manual toggle to replace a fixed pane that was
# closed. Once created, the managed margin must receive resize hooks as usual.
window_key="$(tmux display-message -p -t "$window_id" '#{session_name}:#{window_name}' 2>/dev/null || true)"
if [[ -n "$window_key" && " $(tmux show-options -gqv @reading_margin_skip_windows) " == *" $window_key "* ]]; then
  tracked_margin="$(tmux show-options -wqv -t "$window_id" @reading_margin_pane)"
  if [[ -z "$tracked_margin" ]] && { $ensure || $repair || $sync || $status || $manual_zoom; }; then
    if $manual_zoom; then
      tmux resize-pane -Z -t "$target_pane"
    elif $status; then
      printf 'reading-margin skipped window=%s (%s)\n' "$window_id" "$window_key"
    fi
    exit 0
  fi
fi
# Resize, layout, and selection hooks may overlap. Keep each window's zoom and
# ownership marker as one serialized state transition.
lock_file="${XDG_RUNTIME_DIR:-/tmp}/tmux-reading-margin-$UID-${window_id#@}.lock"
exec {lock_fd}>"$lock_file"
flock "$lock_fd"
margin_pane="$(tmux show-options -wqv -t "$window_id" @reading_margin_pane)"
margin_exists=false
if [[ -n "$margin_pane" ]] &&
  [[ "$(tmux display-message -p -t "$margin_pane" '#{window_id}' 2>/dev/null || true)" == "$window_id" ]]; then
  margin_exists=true
fi

if $upgrade_legacy; then
  $margin_exists || exit 0
  [[ "$target_pane" != "$margin_pane" ]] || exit 0
  viewer_pid="$(tmux display-message -p -t "$margin_pane" '#{pane_pid}')"
  [[ "$viewer_pid" =~ ^[0-9]+$ && -r "/proc/$viewer_pid/cmdline" ]] || exit 0
  mapfile -d '' -t viewer_args < "/proc/$viewer_pid/cmdline"
  viewer_name="${viewer_args[0]:-}"
  [[ "${viewer_name##*/}" == viddy && "${viewer_args[1]:-}" == --interval &&
     "${viewer_args[2]:-}" =~ ^[0-9]+([.][0-9]+)?$ && "${viewer_args[3]:-}" == --no-title &&
     "${viewer_args[4]:-}" == "$HOME/dev/dotfiles/scripts/__tmux_reading_margin_work.sh" &&
     ( "${viewer_args[5]:-}" == --render || "${viewer_args[5]:-}" == --cached-render ) ]] || exit 0
  [[ "${viewer_args[2]}" == 0.1 && "${viewer_args[5]}" == --cached-render ]] && exit 0
fi

set_visible() {
  tmux set-option -w -t "$window_id" @reading_margin_visible "$1"
}

window_zoomed() {
  tmux display-message -p -t "$window_id" '#{window_zoomed_flag}'
}

auto_zoomed_pane() {
  tmux show-options -wqv -t "$window_id" @reading_margin_auto_zoomed
}

active_pane() {
  tmux display-message -p -t "$window_id" '#{pane_id}'
}

auto_zoom_active() {
  local pane
  pane="$(auto_zoomed_pane)"
  [[ -n "$pane" && "$(window_zoomed)" == 1 && "$(active_pane)" == "$pane" ]]
}

content_pane() {
  # The time-off visualizer sits under the margin and is never content either.
  tmux list-panes -t "$window_id" -F '#{pane_id}|#{pane_active}' |
    awk -F'|' -v margin="$margin_pane" \
      -v visualizer="$(tmux show-options -wqv -t "$window_id" @reading_margin_visualizer_pane)" '
    $1 != margin && $1 != visualizer {
      if ($2 == 1) { print $1; found = 1; exit }
      if (first == "") first = $1
    }
    END { if (!found && first != "") print first }
  '
}

display_state() {
  local client_pid client_name x_window_id wm_state
  case "${TMUX_READING_MARGIN_DISPLAY_STATE:-}" in
    expanded|tiled)
      printf '%s\n' "$TMUX_READING_MARGIN_DISPLAY_STATE"
      return
      ;;
  esac

  x_window_id="${TMUX_READING_MARGIN_X_WINDOW_ID:-}"
  if [[ -z "$sync_client" ]]; then
    client_name="$(tmux list-clients -F '#{client_name}|#{window_id}' 2>/dev/null \
      | awk -F'|' -v window="$window_id" '$2 == window { print $1; exit }')"
    sync_client="$client_name"
  fi
  if [[ -z "$x_window_id" && -n "$sync_client" ]]; then
    # WINDOWID belongs to this exact tmux client. Never guess from the first
    # visible Alacritty because several terminals may use different layouts.
    client_pid="$(tmux display-message -p -c "$sync_client" '#{client_pid}' 2>/dev/null || true)"
    if [[ -n "$client_pid" && -r "/proc/$client_pid/environ" ]]; then
      x_window_id="$(tr '\0' '\n' < "/proc/$client_pid/environ" | sed -n 's/^WINDOWID=//p' | head -n 1)"
    fi
  fi
  if [[ -z "$x_window_id" ]] || ! command -v xprop >/dev/null 2>&1; then
    printf 'unknown\n'
    return
  fi

  wm_state="$(xprop -id "$x_window_id" _NET_WM_STATE 2>/dev/null || true)"
  if [[ "$wm_state" != _NET_WM_STATE* ]]; then
    printf 'unknown\n'
  elif [[ "$wm_state" == *'_NET_WM_STATE_FULLSCREEN'* ]] ||
    [[ "$wm_state" == *'_NET_WM_STATE_MAXIMIZED_HORZ'* &&
      "$wm_state" == *'_NET_WM_STATE_MAXIMIZED_VERT'* ]]; then
    printf 'expanded\n'
  else
    printf 'tiled\n'
  fi
}

sync_display_state() {
  local state="$1" pane tracked
  $margin_exists || return 0

  tracked="$(auto_zoomed_pane)"
  case "$state" in
    tiled)
      if [[ "$(window_zoomed)" == 1 ]]; then
        if [[ -n "$tracked" && "$(active_pane)" != "$tracked" ]]; then
          tmux set-option -wu -t "$window_id" @reading_margin_auto_zoomed 2>/dev/null || true
        fi
        set_visible off
        return 0
      fi
      pane="$(content_pane)"
      [[ -n "$pane" ]] || return 0
      tmux resize-pane -Z -t "$pane"
      tmux set-option -w -t "$window_id" @reading_margin_auto_zoomed "$pane"
      set_visible off
      ;;
    expanded)
      [[ -n "$tracked" ]] || return 0
      if auto_zoom_active; then
        tmux resize-pane -Z -t "$tracked"
      fi
      tmux set-option -wu -t "$window_id" @reading_margin_auto_zoomed 2>/dev/null || true
      set_visible on
      repair_width
      ;;
  esac
}

clear_auto_zoom() {
  local tracked
  tracked="$(auto_zoomed_pane)"
  [[ -n "$tracked" ]] || return 0
  if auto_zoom_active; then
    tmux resize-pane -Z -t "$tracked"
  fi
  tmux set-option -wu -t "$window_id" @reading_margin_auto_zoomed 2>/dev/null || true
}

# The margin is as wide as the left column of the task session's todo window,
# which holds the same content in a fixed pane: 74 of 255 columns in the layout
# in .config/tmuxinator/task.yml. Scale that ratio to the window, rounded, so a
# 255 column window gets exactly 74 and the two read the same side by side.
# The bats suite checks these numbers against task.yml.
margin_width_for() {
  local margin_cols=74 layout_cols=255 width
  width=$((($1 * margin_cols + layout_cols / 2) / layout_cols))
  ((width > 0)) || width=1
  printf '%s\n' "$width"
}

repair_width() {
  local expected_width margin_width window_width
  [[ "$(window_zoomed)" == 1 ]] && return 0
  window_width="$(tmux display-message -p -t "$window_id" '#{window_width}')"
  margin_width="$(tmux display-message -p -t "$margin_pane" '#{pane_width}')"
  # A margin with no pane beside it spans the window and tmux cannot narrow it,
  # yet each attempt fires window-layout-changed, whose hook calls this again.
  ((margin_width < window_width)) || return 0
  expected_width="$(margin_width_for "$window_width")"
  if ((margin_width != expected_width)); then
    tmux resize-pane -t "$margin_pane" -x "$expected_width"
  fi
}

if $manual_zoom; then
  tmux set-option -wu -t "$window_id" @reading_margin_auto_zoomed 2>/dev/null || true
  tmux resize-pane -Z -t "$target_pane"
  if $margin_exists && [[ "$(window_zoomed)" == 1 ]]; then
    set_visible off
  elif $margin_exists; then
    set_visible on
    repair_width
  fi
  exit 0
fi

if $status; then
  default="$(tmux show-options -gqv @reading_margin_default)"
  hidden=""
  if $margin_exists && [[ "$(window_zoomed)" == 1 ]]; then
    visible=off
    if auto_zoom_active; then hidden=' hidden=tiled'
    else hidden=' hidden=zoomed'
    fi
  elif $margin_exists; then
    visible=on
  else
    visible=off
  fi
  printf 'reading-margin default=%s visible=%s window=%s' "${default:-off}" "$visible" "$window_id"
  if $margin_exists; then
    printf '%s pane=%s width=%s\n' "$hidden" "$margin_pane" \
      "$(tmux display-message -p -t "$margin_pane" '#{pane_width}')"
  else
    printf '\n'
  fi
  exit 0
fi

# Read runtime mode only when creating or replacing margin content.
read_margin_mode() {
  script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
  timeoff_file="${TMUX_READING_MARGIN_TIMEOFF_FILE:-${TIMEOFF_MODE_FILE:-/tmp/timeoff_mode}}"
  margin_mode=work
  if [[ -f "$timeoff_file" && -r "$timeoff_file" ]]; then
    margin_mode=home
  fi
}

# The home picker and work view occupy the same pane.
margin_command() {
  local session_name
  if [[ "$margin_mode" == home ]]; then
    printf '%s\n' "${TMUX_READING_MARGIN_WEEKEND_COMMAND:-exec env SIDE_B_READING_MARGIN=1 \"$script_dir/__play_track.sh\" --run --stay}"
  else
    session_name="$(tmux display-message -p -t "$window_id" '#{session_name}')"
    if [[ -n "${TMUX_READING_MARGIN_WORK_COMMAND:-}" ]]; then
      printf '%s\n' "$TMUX_READING_MARGIN_WORK_COMMAND"
    else
      printf 'exec %q %q %q\n' "$script_dir/__tmux_reading_margin_work.sh" "$session_name" "$window_id"
    fi
  fi
}

# Keep CAVA alongside home music. It watches both the mode and its owner pane.
start_margin_visualizer() {
  local visualizer_pane
  if [[ "$margin_mode" != home ]] || ! command -v "${TMUX_READING_MARGIN_VISUALIZER-cava}" >/dev/null 2>&1; then
    return 0
  fi
  visualizer_pane="$(tmux show-options -wqv -t "$window_id" @reading_margin_visualizer_pane)"
  if [[ -n "$visualizer_pane" ]] &&
    [[ "$(tmux display-message -p -t "$visualizer_pane" '#{window_id}' 2>/dev/null)" == "$window_id" ]]; then
    return 0
  fi
  visualizer_pane="$(
    tmux split-window -vd -l 35% -t "$margin_pane" -e "TMUX_READING_MARGIN_TIMEOFF_FILE=$timeoff_file" -P -F '#{pane_id}' \
      "exec \"$script_dir/__tmux_reading_margin_visualizer.sh\" \"$margin_pane\""
  )"
  tmux set-option -w -t "$window_id" @reading_margin_visualizer_pane "$visualizer_pane"
  tmux select-pane -T 'cava  f/b colors  ↑↓ sensitivity  ←→ bars  q quit' -t "$visualizer_pane"
}

# End only the owned visualizer, then confirm tmux removed its pane.
stop_margin_visualizer() {
  local pane window command pid
  pane="$(tmux show-options -wqv -t "$window_id" @reading_margin_visualizer_pane)"
  [[ -n "$pane" ]] || return 0
  window="$(tmux display-message -p -t "$pane" '#{window_id}' 2>/dev/null || true)"
  [[ "$window" == "$window_id" ]] || return 0
  command="$(tmux display-message -p -t "$pane" '#{pane_start_command}' 2>/dev/null || true)"
  [[ "$command" == *__tmux_reading_margin_visualizer.sh* ]] || return 0
  pid="$(tmux display-message -p -t "$pane" '#{pane_pid}' 2>/dev/null || true)"
  [[ "$pid" =~ ^[0-9]+$ ]] || return 0
  kill -TERM "$pid" 2>/dev/null || true
  for _ in {1..20}; do
    [[ "$(tmux display-message -p -t "$pane" '#{pane_id}' 2>/dev/null || true)" != "$pane" ]] && break
    sleep 0.015
  done
  tmux set-option -wu -t "$window_id" @reading_margin_visualizer_pane
}

if $sync_mode; then
  $margin_exists || exit 0
  read_margin_mode
  if [[ "$margin_mode" == work ]]; then "$script_dir/__play_track.sh" __conceal; fi
  existing_mode="$(tmux show-options -wqv -t "$window_id" @reading_margin_mode)"
  if [[ -z "$existing_mode" ]]; then
    # Recognise margins opened before we recorded their mode.
    case "$(tmux display-message -p -t "$margin_pane" '#{pane_start_command}')" in
      *__play_track.sh*) existing_mode=home ;;
      *__tmux_reading_margin_work.sh*) existing_mode=work ;;
      *) exit 0 ;;
    esac
  fi
  if [[ "$existing_mode" != "$margin_mode" ]]; then
    if [[ "$margin_mode" == work ]]; then stop_margin_visualizer; fi
    tmux respawn-pane -k -t "$margin_pane" "$(margin_command)"
    tmux clear-history -t "$margin_pane"
    tmux set-option -w -t "$window_id" @reading_margin_mode "$margin_mode"
    start_margin_visualizer
  fi
  exit 0
fi

if $sync; then
  sync_display_state "$(display_state)"
  exit 0
fi

if $repair; then
  if $margin_exists; then
    # A margin pane created before 2026-08-31 was built with select-pane -d, so
    # it silently swallows the j/k/G that scroll viddy. Creation-time flags do
    # not apply retroactively, which left long-lived panes permanently
    # unscrollable with no visible cause. Re-assert it on every repair so an
    # existing pane heals itself instead of needing a toggle off and on.
    tmux select-pane -e -t "$margin_pane" 2>/dev/null || true
    if [[ "$(window_zoomed)" == 1 ]]; then
      set_visible off
    else
      set_visible on
      repair_width
    fi
  else
    tmux set-option -wu -t "$window_id" @reading_margin_pane 2>/dev/null || true
    set_visible off
  fi
  exit 0
fi

if $margin_exists; then
  if $ensure; then
    set_visible on
    repair_width
    sync_display_state "$(display_state)"
    exit 0
  fi
  clear_auto_zoom
  set_visible off
  tmux kill-pane -t "$margin_pane"
  tmux set-option -wu -t "$window_id" @reading_margin_pane
  if ! $upgrade_legacy; then exit 0; fi
fi

tmux set-option -wu -t "$window_id" @reading_margin_pane 2>/dev/null || true
if $ensure && [[ "$(tmux show-options -gqv @reading_margin_default)" != on ]]; then
  set_visible off
  exit 0
fi
read_margin_mode
margin_width="$(margin_width_for "$(tmux display-message -p -t "$window_id" '#{window_width}')")"
margin_pane="$(
  tmux split-window -bdfl "$margin_width" -h -t "$target_pane" -e "TMUX_READING_MARGIN_TIMEOFF_FILE=$timeoff_file" -P -F '#{pane_id}' "$(margin_command)"
)"
tmux set-option -w -t "$window_id" @reading_margin_pane "$margin_pane"
tmux set-option -w -t "$window_id" @reading_margin_mode "$margin_mode"
margin_exists=true
set_visible on
tmux select-pane -e -T ' ' -t "$margin_pane"
start_margin_visualizer
tmux select-pane -t "$target_pane"
sync_display_state "$(display_state)"
