#!/usr/bin/env bats

setup() {
  SCRIPT="${BATS_TEST_DIRNAME}/../../scripts/__play_track.sh"
  SOCKET_NAME="play-track-${BATS_TEST_NUMBER}-$$"
  export MUSIC_DIR="${BATS_TEST_TMPDIR}/music"
  export PLAY_TRACK_STATE_DIR="${BATS_TEST_TMPDIR}/state"
  export XDG_STATE_HOME="${BATS_TEST_TMPDIR}/state"
  export TIMEOFF_MODE_FILE="${BATS_TEST_TMPDIR}/home-mode"
  local mpv
  mpv="$(command -v mpv)"
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "$HOME" "$MUSIC_DIR" "$PLAY_TRACK_STATE_DIR" "${BATS_TEST_TMPDIR}/bin"
  ffmpeg -loglevel error -f lavfi -i sine=frequency=250:duration=2 "$MUSIC_DIR/first_song.mp3"
  # Use a real player and IPC while routing its audio to the null output.
  printf '#!/usr/bin/env bash\nexec %q --no-config --ao=null "$@"\n' "$mpv" > "${BATS_TEST_TMPDIR}/bin/mpv"
  chmod +x "${BATS_TEST_TMPDIR}/bin/mpv"
  export PATH="${BATS_TEST_TMPDIR}/bin:$PATH"
  tmux -L "$SOCKET_NAME" -f /dev/null new-session -d -s test -x 120 -y 30
  tmux -L "$SOCKET_NAME" set-option -g remain-on-exit on
}

teardown() {
  tmux -L "$SOCKET_NAME" kill-server 2>/dev/null || true
}

# Start the picker in its own pane and wait for it to draw the track.
start_picker() {
  PICKER_PANE="$(tmux -L "$SOCKET_NAME" new-window -d -P -F '#{pane_id}' "exec '$SCRIPT' $*")"
  wait_for_screen 'first song'
}

wait_for_screen() {
  for _ in {1..40}; do
    [[ "$(tmux -L "$SOCKET_NAME" capture-pane -p -t "$PICKER_PANE")" == *"$1"* ]] && return
    sleep 0.05
  done
  return 1
}

wait_for_playing() {
  for _ in {1..70}; do
    [ -s "$PLAY_TRACK_STATE_DIR/current_music_session.txt" ] && return
    sleep 0.05
  done
  tmux -L "$SOCKET_NAME" capture-pane -p -t "$PICKER_PANE" >&2
  return 1
}

@test "stay mode returns to the picker after a selection" {
  start_picker --run --stay
  tmux -L "$SOCKET_NAME" send-keys -t "$PICKER_PANE" Enter
  wait_for_playing

  wait_for_screen '► '
  [ "$(tmux -L "$SOCKET_NAME" display-message -p -t "$PICKER_PANE" '#{pane_dead}')" = 0 ]
  music_session="$(<"$PLAY_TRACK_STATE_DIR/current_music_session.txt")"
  tmux -L "$SOCKET_NAME" has-session -t "=$music_session"
  [[ "$music_session" == side-b-* ]]
  [ "$(cat "$PLAY_TRACK_STATE_DIR/current_music_path.txt")" = "$MUSIC_DIR/first_song.mp3" ]
}

@test "run mode without stay exits after a selection" {
  start_picker --run
  tmux -L "$SOCKET_NAME" send-keys -t "$PICKER_PANE" Enter
  wait_for_playing

  for _ in {1..40}; do
    [ "$(tmux -L "$SOCKET_NAME" display-message -p -t "$PICKER_PANE" '#{pane_dead}')" = 1 ] && break
    sleep 0.05
  done
  [ "$(tmux -L "$SOCKET_NAME" display-message -p -t "$PICKER_PANE" '#{pane_dead}')" = 1 ]
}

@test "reading margin starts the picker in stay mode" {
  run grep -F '__play_track.sh\" --run --stay' "${BATS_TEST_DIRNAME}/../../scripts/__tmux_toggle_reading_margin.sh"
  [ "$status" -eq 0 ]
}

@test "rejecting an invalid mp3 keeps a valid recording playing" {
  start_picker --run --stay
  tmux -L "$SOCKET_NAME" send-keys -t "$PICKER_PANE" Enter
  wait_for_playing
  music_session="$(<"$PLAY_TRACK_STATE_DIR/current_music_session.txt")"
  touch "$MUSIC_DIR/broken.mp3"

  SELECTOR="$(tmux -L "$SOCKET_NAME" new-window -d -P -F '#{pane_id}' \
    "exec '$SCRIPT' __select '$MUSIC_DIR/broken.mp3'")"
  for _ in {1..70}; do
    [ "$(tmux -L "$SOCKET_NAME" display-message -p -t "$SELECTOR" '#{pane_dead}')" = 1 ] && break
    sleep 0.05
  done
  [ "$(tmux -L "$SOCKET_NAME" display-message -p -t "$SELECTOR" '#{pane_dead_status}')" = 1 ]
  [ "$(<"$PLAY_TRACK_STATE_DIR/current_music_session.txt")" = "$music_session" ]
  tmux -L "$SOCKET_NAME" has-session -t "=$music_session"
}

@test "a short real playback eventually enters discovery history" {
  start_picker --run --stay
  tmux -L "$SOCKET_NAME" send-keys -t "$PICKER_PANE" Enter
  wait_for_playing
  for _ in {1..70}; do
    if rg -q -F "$MUSIC_DIR/first_song.mp3" "$XDG_STATE_HOME/side-b" -g history.json 2>/dev/null; then
      return 0
    fi
    sleep 0.05
  done
  return 1
}

@test "the existing pause shortcut controls the staged socket after handover" {
  start_picker --run --stay
  tmux -L "$SOCKET_NAME" send-keys -t "$PICKER_PANE" Enter
  wait_for_playing
  control="${BATS_TEST_DIRNAME}/../../scripts/__mpv_control.sh"
  session="$(<"$PLAY_TRACK_STATE_DIR/current_music_session.txt")"
  socket="$HOME/.mpv_sockets/$session.sock"
  run "$control" toggle
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' '{"command":["get_property","pause"]}' | socat -t 0.3 - "UNIX-CONNECT:$socket" | jq -r '.data')" = true ]
  run "$control" toggle
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' '{"command":["get_property","pause"]}' | socat -t 0.3 - "UNIX-CONNECT:$socket" | jq -r '.data')" = false ]
  [ "$(<"$PLAY_TRACK_STATE_DIR/current_music_session.txt")" = "$session" ]
}

@test "resizing preserves typed search and a redirected result stays clean" {
  result="$BATS_TEST_TMPDIR/result"
  PICKER_PANE="$(tmux -L "$SOCKET_NAME" new-window -d -P -F '#{pane_id}' \
    "exec '$SCRIPT' --run > '$result'")"
  wait_for_screen 'first song'
  tmux -L "$SOCKET_NAME" send-keys -t "$PICKER_PANE" f i r
  wait_for_screen '♪ fir'
  tmux -L "$SOCKET_NAME" resize-window -t "$PICKER_PANE" -x 55 -y 20
  wait_for_screen 'first song'
  tmux -L "$SOCKET_NAME" send-keys -t "$PICKER_PANE" Enter
  wait_for_playing
  for _ in {1..30}; do
    [[ -s "$result" ]] && break
    sleep 0.05
  done
  [ "$(<"$result")" = Playing. ]
}

@test "work focus loss closes a popup and conceals a persistent picker" {
  start_picker --run
  tmux -L "$SOCKET_NAME" send-keys -t "$PICKER_PANE" -l $'\e[O'
  for _ in {1..30}; do
    [[ "$(tmux -L "$SOCKET_NAME" display-message -p -t "$PICKER_PANE" '#{pane_dead}')" == 1 ]] && break
    sleep 0.05
  done
  [ "$(tmux -L "$SOCKET_NAME" display-message -p -t "$PICKER_PANE" '#{pane_dead}')" = 1 ]

  start_picker --run --stay
  tmux -L "$SOCKET_NAME" send-keys -t "$PICKER_PANE" -l $'\e[O'
  wait_for_screen 'Music hidden'
  [[ "$(tmux -L "$SOCKET_NAME" capture-pane -pt "$PICKER_PANE")" != *"first song"* ]]
  tmux -L "$SOCKET_NAME" send-keys -t "$PICKER_PANE" -l $'\e[I'
  wait_for_screen 'Music hidden'
  tmux -L "$SOCKET_NAME" send-keys -t "$PICKER_PANE" Enter
  wait_for_screen 'first song'
  [ ! -e "$PLAY_TRACK_STATE_DIR/current_music_session.txt" ]
}

@test "the second Enter in the margin stops the track chosen by search" {
  cp "$MUSIC_DIR/first_song.mp3" "$MUSIC_DIR/zeta.mp3"
  printf '%s\n' first_song.mp3 > "$MUSIC_DIR/.favourites"
  start_picker --run --stay
  tmux -L "$SOCKET_NAME" send-keys -t "$PICKER_PANE" C-s
  wait_for_screen 'Favourites'
  tmux -L "$SOCKET_NAME" send-keys -t "$PICKER_PANE" C-s z e t a
  wait_for_screen '1/2'
  tmux -L "$SOCKET_NAME" send-keys -t "$PICKER_PANE" Enter
  wait_for_playing
  wait_for_screen 'Enter stop'
  [ "$(<"$PLAY_TRACK_STATE_DIR/current_music_path.txt")" = "$MUSIC_DIR/zeta.mp3" ]
  tmux -L "$SOCKET_NAME" send-keys -t "$PICKER_PANE" Enter
  wait_for_screen 'Stopped.'
  [ ! -e "$PLAY_TRACK_STATE_DIR/current_music_session.txt" ]
}

@test "the home sleeve shows the selected track duration without playing it" {
  touch "$TIMEOFF_MODE_FILE"
  start_picker --run
  wait_for_screen 'Selected track'
  wait_for_screen '0:02'
  [ ! -e "$PLAY_TRACK_STATE_DIR/current_music_session.txt" ]
}

@test "work mode neutralizes a playing legacy session without changing its PID" {
  old=glass-canary_1234
  mkdir -p "$HOME/.mpv_sockets"
  tmux -L "$SOCKET_NAME" new-session -d -s "$old" -n GLASS-CANARY \
    "printf 'GLASS-CANARY\\n'; exec mpv --loop-file=inf --no-video --input-ipc-server='$HOME/.mpv_sockets/$old.sock' '$MUSIC_DIR/first_song.mp3'"
  printf '%s\n' "$old" > "$PLAY_TRACK_STATE_DIR/current_music_session.txt"
  for _ in {1..50}; do
    [[ -S "$HOME/.mpv_sockets/$old.sock" ]] && break
    sleep 0.03
  done
  pid="$(tmux -L "$SOCKET_NAME" display-message -p -t "=$old:" '#{pane_pid}')"
  mode_script="${BATS_TEST_DIRNAME}/../../scripts/__tmux_toggle_reading_margin.sh"
  tmux -L "$SOCKET_NAME" run-shell "'$mode_script' --sync-mode"
  new="$(<"$PLAY_TRACK_STATE_DIR/current_music_session.txt")"
  [[ "$new" == side-b-* ]]
  [ "$(tmux -L "$SOCKET_NAME" display-message -p -t "=$new:" '#{pane_pid}:#{window_name}:#{pane_title}')" = "$pid:Music:Music" ]
  [ ! -e "$HOME/.mpv_sockets/$old.sock" ]
  [ -S "$HOME/.mpv_sockets/$new.sock" ]
  [[ "$(tmux -L "$SOCKET_NAME" capture-pane -p -S - -t "=$new:")" != *GLASS-CANARY* ]]
}
