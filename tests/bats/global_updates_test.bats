#!/usr/bin/env bats
# __global_updates.sh queues updates in pueue; a stub pueue records each call.

setup() {
    BIN="$BATS_TEST_TMPDIR/bin"
    LOG="$BATS_TEST_TMPDIR/log"
    mkdir -p "$BIN"
    printf '#!/bin/sh\necho "$*" >> "%s"\n' "$LOG" > "$BIN/pueue"
    for c in sudo flatpak pipx npm tldr go cargo uv; do printf '#!/bin/sh\n' > "$BIN/$c"; done
    chmod +x "$BIN"/*
    SCRIPT="$BATS_TEST_DIRNAME/../../scripts/__global_updates.sh"
}

@test "the default run queues the root tasks" {
    PATH="$BIN:/usr/bin:/bin" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    for l in apt-update apt-upgrade snap locate; do grep -q -- "-l $l -- sudo" "$LOG"; done
}

@test "--no-root queues no sudo and keeps the rest" {
    PATH="$BIN:/usr/bin:/bin" run bash "$SCRIPT" --no-root
    [ "$status" -eq 0 ]
    ! grep -q sudo "$LOG"
    for l in flatpak pipx npm tldr go-tools cargo uv; do grep -q -- "-l $l --" "$LOG"; done
}

@test "npm updates itself apart from the rest, and bun may run its install script" {
    PATH="$BIN:/usr/bin:/bin" run bash "$SCRIPT" --no-root
    line=$(grep -- '-l npm -- ' "$LOG")
    job=${line#*-- bash -c }
    printf '#!/bin/sh\n[ "$1" = ls ] && echo %s || echo "$*" >> "%s"\n' \
        "'{\"dependencies\":{\"bun\":{},\"npm\":{},\"@a/b\":{}}}'" "$BATS_TEST_TMPDIR/npm.log" > "$BIN/npm"
    PATH="$BIN:/usr/bin:/bin" bash -c "$job"
    run cat "$BATS_TEST_TMPDIR/npm.log"
    [ "${lines[0]}" = "update -g --allow-scripts=bun @a/b bun" ]
    [ "${lines[1]}" = "install -g --allow-remote=all npm@latest" ]
}
