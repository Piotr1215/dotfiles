#!/usr/bin/env bats

# __pto.sh edits the __boot.sh beside it, so each test runs a copy. The live
# /tmp/timeoff_mode is hidden behind a private /tmp.

setup() {
  DIR="$(mktemp -d "$HOME/.cache/pto-test.XXXXXX")"
  cp "$BATS_TEST_DIRNAME/../../scripts/__pto.sh" "$BATS_TEST_DIRNAME/../../scripts/__trap.sh" "$DIR/"
  mkdir "$DIR/bin"
  for stub in xdg-settings tmux __tmux_active_task.sh; do
    printf '#!/bin/sh\necho "%s $*" >>"%s/calls"\n' "$stub" "$DIR" >"$DIR/bin/$stub"
    chmod +x "$DIR/bin/$stub"
  done
  echo 'timeoff=1' >"$DIR/__boot.sh"
}

teardown() { rm -rf "$DIR"; }

# Runs the copy with the home flag up, then says whether the flag is still there.
pto() {
  bwrap --dev-bind / / --tmpfs /tmp --setenv HOME "$DIR" --setenv PATH "$DIR/bin:/usr/bin:/bin" \
    bash -c 'touch /tmp/timeoff_mode; "$0" "$@"; rc=$?; [ -e /tmp/timeoff_mode ] && echo flag:up || echo flag:down; exit $rc' \
    "$DIR/__pto.sh" "$@"
}

@test "no argument still toggles both ways" {
  run pto
  [ "$status" -eq 0 ] && grep -qx timeoff=0 "$DIR/__boot.sh" && [[ "$output" == *flag:down ]]
  run pto
  [ "$status" -eq 0 ] && grep -qx timeoff=1 "$DIR/__boot.sh" && [[ "$output" == *flag:up ]]
}

@test "off twice stays off" {
  run pto off
  [ "$status" -eq 0 ] && grep -qx timeoff=0 "$DIR/__boot.sh"
  run pto off
  [ "$status" -eq 0 ] && grep -qx timeoff=0 "$DIR/__boot.sh" && [[ "$output" == *"already OFF"* ]]
}

@test "off --next-start changes the setting and leaves the current mode alone" {
  run pto off --next-start
  [ "$status" -eq 0 ] && grep -qx timeoff=0 "$DIR/__boot.sh" && [[ "$output" == *flag:up ]]
  [ ! -e "$DIR/calls" ]
}

@test "an unknown argument changes nothing" {
  run pto of
  [ "$status" -eq 2 ] && grep -qx timeoff=1 "$DIR/__boot.sh" && [[ "$output" == *flag:up ]]
}
