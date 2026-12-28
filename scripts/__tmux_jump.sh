#!/usr/bin/env bash
# Resolve an Alacritty jump hint (jump:<name> or agent://<name>) to one live agent and switch the clicked client.
# Alacritty does not normally pass a client identity, so use the calling tty if
# it is a tmux client, otherwise the most recently active client.
set -eo pipefail

raw="${1:-}"
# --pane %N goes to that pane whatever runs in it: sng lists sessions that are not on the bus. A bare
# %N stays a tagged agent's only, which the sudo gate's jumps rely on.
untagged=''
if [ "$raw" = --pane ]; then
  untagged=1 raw="${2:-}"
  [[ "$raw" =~ ^%[0-9]+$ ]] || exit 0
fi
token="${raw#jump:}"
token="${token#agent://}"
[ -n "$token" ] || exit 0

notice() {
  if command -v notify-send >/dev/null 2>&1; then notify-send "tmux-jump" "$1" || true; fi
}

# Raise the terminal window that shows the client: a jump started outside the
# terminal, such as the SU menu's Go to row, left it behind the browser (Piotr,
# 28 Nov: "when I click go to your pane but alacritty is not in focus it should put
# it in focus", "I clicked it while watchign a youtube video"). The client runs
# under the terminal's shell, so walk up from its pid to the process that owns a
# window. No --sync, and a timeout, per the window management notes in CLAUDE.md.
focus_client_window() {
  local pid wid
  command -v xdotool >/dev/null 2>&1 || return 0
  pid=$(tmux display-message -c "$1" -p '#{client_pid}' 2>/dev/null) || return 0
  while [[ "$pid" =~ ^[0-9]+$ ]] && (( pid > 1 )); do
    wid=$(timeout 5 xdotool search --pid "$pid" 2>/dev/null | head -1) || true
    if [ -n "$wid" ]; then
      timeout 5 xdotool windowactivate "$wid" >/dev/null 2>&1 || true
      return 0
    fi
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
  done
}

# Mirror the cockpit's labels for the two special agent roles.
label_of() {
  if [ "$1" = task ] && [ "$2" = triage ]; then label=gordon
  elif [ "$2" = triage ]; then label="$1"
  elif [ "$2" = intake ]; then label=kendra
  else label="$2"; fi
}

# A session started by hand joins the bus without a tag. Its register call leaves the name and
# "pid:start time" of the process, so a name whose process ended finds nothing.
runs() {
  local stat
  local -a field
  [[ "$1" =~ ^([0-9]+):([0-9]+)$ ]] || return 1
  IFS= read -r stat 2>/dev/null <"/proc/${BASH_REMATCH[1]}/stat" || return 1
  read -ra field <<<"${stat##*) }"
  [ "${field[19]}" = "${BASH_REMATCH[2]}" ]
}

mapfile -t panes < <(tmux list-panes -a \
  -F '#{session_name}|#{window_name}|#{pane_id}|#{@agent_name}|#{@agent_bus_name}|#{@agent_bus}' 2>/dev/null || true)
matches=()
for row in "${panes[@]}"; do
  IFS='|' read -r s wn p tag joined process <<<"$row"
  if [ -z "$tag" ] && [ "$joined" = "$token" ] && runs "$process"; then matches+=("$p"); continue; fi
  [ -n "$tag" ] || [ -n "$untagged" ] || continue
  # A pane id, from the sudo gate's SU menu and Alt+n (28 Nov): still a live tagged pane.
  if [[ "$token" =~ ^%[0-9]+$ ]]; then
    [ "$p" = "$token" ] || continue
  elif [[ "$token" == *:* ]]; then
    if [ "$s" != "${token%%:*}" ] || [ "$wn" != "${token#*:}" ]; then continue; fi
  else
    label_of "$s" "$tag"
    [ "$label" = "$token" ] || continue
  fi
  matches+=("$p")
done

if [ "${#matches[@]}" -eq 0 ] && [[ "$token" != *:* ]]; then
  # Exact session names take precedence over an ID delimited within a name.
  mapfile -t sessions < <(tmux list-sessions -F '#{session_name}' 2>/dev/null || true)
  for s in "${sessions[@]}"; do
    if [ "$s" = "$token" ]; then matches+=("$s"); fi
  done
  if [ "${#matches[@]}" -eq 0 ]; then
    for s in "${sessions[@]}"; do
      padded="-${s,,}-"
      normalized="${padded//[_.]/-}"
      normalized_token="${token,,}"
      normalized_token="${normalized_token//[_.]/-}"
      if [[ "$normalized" == *"-${normalized_token}-"* ]]; then matches+=("$s"); fi
    done
  fi
  # A session fallback must not silently choose between several tagged panes.
  if [ "${#matches[@]}" -eq 1 ]; then
    session="${matches[0]}"
    tagged=()
    for row in "${panes[@]}"; do
      IFS='|' read -r s wn p tag _ <<<"$row"
      if [ "$s" = "$session" ] && [ -n "$tag" ]; then tagged+=("$p"); fi
    done
    matches=("${tagged[@]}")
  fi
fi

if [ "${#matches[@]}" -eq 0 ]; then notice "no live agent for ${token}"; exit 0; fi
if [ "${#matches[@]}" -gt 1 ]; then notice "ambiguous target ${token}"; exit 0; fi

target="${matches[0]}"
mapfile -t clients < <(tmux list-clients -F '#{client_tty}|#{client_activity}' 2>/dev/null || true)
calling_tty="$(tty 2>/dev/null || true)"
client="" newest=-1
for row in "${clients[@]}"; do
  IFS='|' read -r client_tty activity <<<"$row"
  [ -n "$client_tty" ] || continue
  if [ "$client_tty" = "$calling_tty" ]; then client="$client_tty"; break; fi
  [[ "$activity" =~ ^[0-9]+$ ]] || continue
  if (( activity > newest )); then client="$client_tty"; newest="$activity"; fi
done
if [ -z "$client" ]; then notice "no live tmux client"; exit 0; fi

# switch-client accepts a pane ID and selects its session, window and pane.
# Repeating a hint for the current pane stays on that pane for mouse and keyboard.
if ! tmux switch-client -c "$client" -t "$target" 2>/dev/null; then
  notice "target no longer available: ${token}"
  exit 0
fi
focus_client_window "$client"
