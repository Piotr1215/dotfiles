#!/usr/bin/env bats
# The focus-out hook must mark the pane that lost focus and stay silent. A failing
# hook puts an error in the status line, and tmux freezes all output while it shows,
# so every popup opened 750 ms late.

setup() {
  unset TMUX TMUX_PANE
  CONF="$BATS_TEST_DIRNAME/../../.tmux.conf"
  INNER="focus-in-$$-$BATS_TEST_NUMBER"
  OUTER="focus-out-$$-$BATS_TEST_NUMBER"
  grep -E "^set -g @now |^set-hook -g '?pane-focus-out\[71\]" "$CONF" > "$BATS_TEST_TMPDIR/hook.conf"
  tmux -L "$INNER" -f /dev/null new-session -d -s t -x 100 -y 29 sh
  tmux -L "$INNER" set -s focus-events on
  tmux -L "$INNER" set -g display-time 5000
  tmux -L "$INNER" source-file "$BATS_TEST_TMPDIR/hook.conf"
  tmux -L "$INNER" split-window -h -t t sh
  tmux -L "$OUTER" -f /dev/null new-session -d -s o -x 100 -y 30 \
    "env -u TMUX -u TMUX_PANE tmux -L $INNER attach -t t"
  for _ in $(seq 50); do
    [ -n "$(tmux -L "$INNER" list-clients)" ] && break
    sleep 0.05
  done
}

teardown() {
  tmux -L "$OUTER" kill-server 2>/dev/null || true
  tmux -L "$INNER" kill-server 2>/dev/null || true
}

@test "leaving a pane marks that pane and shows no error" {
  left=$(tmux -L "$INNER" display-message -p -t t '#{pane_id}')
  tmux -L "$INNER" select-pane -t t -L
  sleep 0.4
  screen=$(tmux -L "$OUTER" capture-pane -p -t o)
  [[ "$screen" != *"No such pane"* ]]
  seen=$(tmux -L "$INNER" display-message -p -t "$left" '#{@agent_seen}')
  [[ "$seen" =~ ^[0-9]{10}$ ]]
}
