#!/usr/bin/env bats

# nagy attaches an interactive tmux session to agy's shared server only when
# this pane started that server on the Neon billing route, because tools and
# MCP servers run with the server's environment. Every other case runs
# standalone. A stub agy records how it was called and fakes `server status`.

setup() {
  SCRIPT="${BATS_TEST_DIRNAME}/../../scripts/nagy"
  STUB="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "$STUB"
  export AGY_LOG="${BATS_TEST_TMPDIR}/agy.log"
  export AGY_SERVER="${BATS_TEST_TMPDIR}/server.pid"
  export XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/run"
  : >"$AGY_LOG"

  cat >"$STUB/agy" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$AGY_LOG"
if [[ "$1" == server ]]; then
  case "$2" in
    status) if [[ -s "$AGY_SERVER" ]]; then echo "Status: running"; echo "PID: $(<"$AGY_SERVER")"; else echo "Status: inactive"; fi ;;
    start) echo 4242 >"$AGY_SERVER" ;;
    stop) : >"$AGY_SERVER" ;;
  esac
fi
EOF
  cat >"$STUB/tmux" <<'EOF'
#!/usr/bin/env bash
# Only pane %1 and %2 exist.
target=""
while [[ $# -gt 0 ]]; do [[ "$1" == -t ]] && target="$2"; shift; done
[[ "$target" == %1 || "$target" == %2 ]]
EOF
  chmod +x "$STUB/agy" "$STUB/tmux"
  export PATH="$STUB:$PATH"
  export NAGY_AGY_BIN="$STUB/agy"
  export TMUX="/tmp/tmux-test,1,0"
  export TMUX_PANE="%1"
  unset ANTIGRAVITY_MODEL ANTIGRAVITY_PROJECT
  export NAGY_SHARED_SERVER=1
}

last_call() { tail -n 1 "$AGY_LOG"; }
owner() { cat "$XDG_RUNTIME_DIR/nagy/server.owner"; }

@test "starts the shared server from this pane and attaches on Neon" {
  run "$SCRIPT" -c
  [ "$status" -eq 0 ]
  grep -qx 'server start' "$AGY_LOG"
  [ "$(last_call)" = "--server --model gemini-4-neon-high -c" ]
  [ "$(owner)" = "4242 %1 adc:loft-development-310817" ]
}

@test "reattaches to the server this pane started" {
  "$SCRIPT"
  : >"$AGY_LOG"
  run "$SCRIPT" -c
  ! grep -qx 'server start' "$AGY_LOG"
  [ "$(last_call)" = "--server --model gemini-4-neon-high -c" ]
}

@test "another live pane's server leaves this pane standalone" {
  "$SCRIPT"
  : >"$AGY_LOG"
  TMUX_PANE=%2 run "$SCRIPT" -c
  [ "$status" -eq 0 ]
  [[ "$output" == *"belongs to pane %1"* ]]
  [ "$(last_call)" = "--no-server --model gemini-4-neon-high -c" ]
}

@test "takes over the server of a closed pane" {
  echo "4242" >"$AGY_SERVER"
  mkdir -p "$XDG_RUNTIME_DIR/nagy"
  echo "4242 %9 adc:loft-development-310817" >"$XDG_RUNTIME_DIR/nagy/server.owner"
  run "$SCRIPT"
  grep -qx 'server stop' "$AGY_LOG"
  grep -qx 'server start' "$AGY_LOG"
  [ "$(owner)" = "4242 %1 adc:loft-development-310817" ]
  [ "$(last_call)" = "--server --model gemini-4-neon-high" ]
}

@test "a server nagy did not start, such as a free-plan one, leaves nagy standalone" {
  echo "777" >"$AGY_SERVER"
  run "$SCRIPT"
  [[ "$output" == *"did not start"* ]]
  ! grep -qx 'server stop' "$AGY_LOG"
  [ "$(last_call)" = "--no-server --model gemini-4-neon-high" ]
}

@test "a server started for another billing project leaves nagy standalone" {
  "$SCRIPT"
  : >"$AGY_LOG"
  ANTIGRAVITY_PROJECT=other-project run "$SCRIPT"
  [ "$(last_call)" = "--no-server --model gemini-4-neon-high" ]
}

@test "headless, subcommand and outside-tmux runs never touch the server" {
  run "$SCRIPT" -p "hi"
  [ "$(last_call)" = "--model gemini-4-neon-high -p hi" ]
  run "$SCRIPT" models
  [ "$(last_call)" = "models" ]
  TMUX="" run "$SCRIPT" -c
  [ "$(last_call)" = "--model gemini-4-neon-high -c" ]
  ! grep -q '^server' "$AGY_LOG"
}

@test "an explicit model replaces the Neon default" {
  run "$SCRIPT" --model gemini-4-carbon
  [ "$(last_call)" = "--server --model gemini-4-carbon" ]
}

@test "the shared server stays off unless NAGY_SHARED_SERVER=1" {
  unset NAGY_SHARED_SERVER
  run "$SCRIPT" -c
  [ "$(last_call)" = "--model gemini-4-neon-high -c" ]
  NAGY_SHARED_SERVER=0 run "$SCRIPT" -c
  [ "$(last_call)" = "--model gemini-4-neon-high -c" ]
}
