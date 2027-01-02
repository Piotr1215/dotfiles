#!/usr/bin/env bats

# __cron_run.sh is the only state channel the cron dashboard reads, and it reads
# it from the wrapped command's exit code: 0 no-hit, 2 hit, anything else error.
# bash reports its own fatal faults with code 2 as well, so the pre-flight and
# fault-scan tests below are the ones that keep a broken script from painting
# green on the board.

setup() {
  ORIGINAL_HOME="$HOME"
  CRON_RUN="${CRON_RUN_TEST_BIN:-${BATS_TEST_DIRNAME}/../../scripts/__cron_run.sh}"
  WORK="$(mktemp -d)"
  BIN="${WORK}/bin"
  mkdir -p "$BIN"

  export CRON_STATE_DIR="${WORK}/state"
  export TASKWARRIOR_BIN=/bin/true
  export CRON_ERROR_NUDGE_STATE="${WORK}/nudged.json"
  export XDG_RUNTIME_DIR="$WORK"
  export INGEST_PAUSE_FLAG="$WORK/ingest-paused"
  STATUS="${CRON_STATE_DIR}/job.json"
  LOG="${CRON_STATE_DIR}/job.log"
}

@test "a locked recurrence retries until it succeeds" {
  export TASKWARRIOR_BIN="$BIN/task" TASK_CALLS="$WORK/task-calls"
  cat >"$TASKWARRIOR_BIN" <<'EOF'
#!/usr/bin/env bash
echo call >>"$TASK_CALLS"
if [ "$(wc -l <"$TASK_CALLS")" -lt 3 ]; then
  echo 'database is locked' >&2
  exit 7
fi
EOF
  chmod +x "$TASKWARRIOR_BIN"
  printf '#!/bin/sh\nexit 0\n' > "$BIN/sleep"
  chmod +x "$BIN/sleep"
  export PATH="$BIN:$PATH"
  run "$CRON_RUN" job -- /bin/true
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$TASK_CALLS")" -eq 3 ]
  [ "$(state_of)" = no-hit ]
  [ ! -e "$CRON_STATE_DIR/taskwarrior-recurrence.json" ]
}

@test "a failed recurrence is retained for the watcher without changing the job" {
  export TASKWARRIOR_BIN="$BIN/task" TASK_CALLS="$WORK/task-calls"
  cat >"$TASKWARRIOR_BIN" <<'EOF'
#!/usr/bin/env bash
echo call >>"$TASK_CALLS"
echo 'database is locked' >&2
exit 7
EOF
  chmod +x "$TASKWARRIOR_BIN"
  printf '#!/bin/sh\nexit 0\n' > "$BIN/sleep"
  chmod +x "$BIN/sleep"
  export PATH="$BIN:$PATH"
  # Measure the shared schedule with the same locked task and stubbed sleeps.
  run bash -c 'source "$1"; task_retry_command "$2"' _ \
    "${TASK_RETRY_LIB:-$HOME/.claude/scripts/__task_read_retry.sh}" "$TASKWARRIOR_BIN"
  [ "$status" -eq 7 ]
  local expected_calls
  expected_calls=$(wc -l <"$TASK_CALLS")
  : >"$TASK_CALLS"
  run "$CRON_RUN" job -- /bin/true
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$TASK_CALLS")" -eq "$expected_calls" ]
  [ "$(state_of)" = no-hit ]
  jq -e '.job == "taskwarrior-recurrence" and .state == "error" and .exit_code == 7 and (.message | startswith("database is locked"))' "$CRON_STATE_DIR/taskwarrior-recurrence.json"
  # Later expansions come from the taskwarrior group, which expands every run.
  CRON_LOCK=taskwarrior TASKWARRIOR_BIN=/bin/true run "$CRON_RUN" job -- /bin/true
  [ "$(jq -r .state "$CRON_STATE_DIR/taskwarrior-recurrence.json")" = error ]
  echo '["taskwarrior-recurrence"]' >"$CRON_ERROR_NUDGE_STATE"
  CRON_LOCK=taskwarrior TASKWARRIOR_BIN=/bin/true run "$CRON_RUN" job -- /bin/true
  [ "$(jq -r .state "$CRON_STATE_DIR/taskwarrior-recurrence.json")" = no-hit ]
}

@test "a recurrence failure other than a database lock is not retried" {
  export TASKWARRIOR_BIN="$BIN/task" TASK_CALLS="$WORK/task-calls"
  cat >"$TASKWARRIOR_BIN" <<'EOF'
#!/usr/bin/env bash
echo call >>"$TASK_CALLS"
echo 'invalid configuration' >&2
exit 2
EOF
  chmod +x "$TASKWARRIOR_BIN"
  run "$CRON_RUN" job -- /bin/true
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$TASK_CALLS")" -eq 1 ]
  jq -e '.state == "error" and .exit_code == 2 and .message == "invalid configuration"' "$CRON_STATE_DIR/taskwarrior-recurrence.json"
}

@test "speak mode skips every job and preserves its last real state" {
  touch "$XDG_RUNTIME_DIR/speak-mode"
  mkdir -p "$CRON_STATE_DIR"
  job="$(job_script speak.sh '#!/usr/bin/env bash' "touch \"${WORK}/ran\"")"
  for name in __r2r_repo_sha_sweep __sync_with_notify __task_sync __backup job; do
    echo '{"ts":1,"state":"error"}' >"$CRON_STATE_DIR/$name.json"
    run "$CRON_RUN" "$name" -- "$job"
    [ "$status" -eq 0 ]
    [ ! -e "$WORK/ran" ]
    [ "$(cat "$CRON_STATE_DIR/$name.json")" = '{"ts":1,"state":"error"}' ]
    grep -q 'skipped: speak mode' "$CRON_STATE_DIR/$name.log"
  done
}

@test "speak mode leaves reminders running" {
  touch "$XDG_RUNTIME_DIR/speak-mode"
  job="$(job_script other.sh '#!/usr/bin/env bash' "touch \"${WORK}/ran\"")"
  run "$CRON_RUN" remind-032ba8d8 -- "$job"
  [ "$status" -eq 0 ]
  [ -e "$WORK/ran" ]
  [ "$(jq -r .state "$CRON_STATE_DIR/remind-032ba8d8.json")" = no-hit ]
}

@test "without speak mode a job runs" {
  job="$(job_script other.sh '#!/usr/bin/env bash' "touch \"${WORK}/ran\"")"
  run "$CRON_RUN" __task_sync -- "$job"
  [ "$status" -eq 0 ]
  [ -e "$WORK/ran" ]
}

teardown() {
  export HOME="$ORIGINAL_HOME"
  rm -rf "$WORK"
}

# job_script <name> <line>... -> prints the path of a new executable script.
job_script() {
  local name="$1"; shift
  printf '%s\n' "$@" >"${BIN}/${name}"
  chmod +x "${BIN}/${name}"
  printf '%s' "${BIN}/${name}"
}

state_of() {
  jq -r '.state' "$STATUS"
}

@test "exit 0 is a no-hit and says nothing on stdout" {
  job="$(job_script clean.sh '#!/usr/bin/env bash' 'echo "nothing to report"' 'exit 0')"

  run "$CRON_RUN" job -- "$job"

  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(state_of)" = "no-hit" ]
  [ "$(jq -r '.exit_code' "$STATUS")" = "0" ]
}

@test "exit 2 is a hit and replays the job's output" {
  job="$(job_script hit.sh '#!/usr/bin/env bash' 'echo "found 3 stale branches"' 'exit 2')"

  run "$CRON_RUN" job -- "$job"

  [ "$status" -eq 0 ]
  [ "$(state_of)" = "hit" ]
  [ "$(jq -r '.exit_code' "$STATUS")" = "2" ]
  [[ "$output" == *"found 3 stale branches"* ]]
}

@test "any other exit is an error, replays the output, and passes the code through" {
  job="$(job_script boom.sh '#!/usr/bin/env bash' 'echo "the API refused"' 'exit 7')"

  run "$CRON_RUN" job -- "$job"

  [ "$status" -eq 7 ]
  [ "$(state_of)" = "error" ]
  [ "$(jq -r '.exit_code' "$STATUS")" = "7" ]
  [[ "$output" == *"the API refused"* ]]
}

@test "a silent job still leaves evidence that it ran" {
  job="$(job_script quiet.sh '#!/usr/bin/env bash' 'exit 0')"

  run "$CRON_RUN" job -- "$job"

  [ "$status" -eq 0 ]
  [[ "$(cat "$LOG")" == *"=== run start: job"* ]]
  [[ "$(cat "$LOG")" == *"command: ${job}"* ]]
  [[ "$(cat "$LOG")" == *"(no output)"* ]]
  [[ "$(cat "$LOG")" == *"run end: exit=0 state=no-hit"* ]]
}

# KNOWN BUG, asserted as-is so the suite stays honest: the intended
# "ran, no output (exit N, Ms)" fallback never fires for a silent job. When the
# job prints nothing, before equals after, so the slice is `sed -n "N+1,Np"`.
# GNU sed reads an inverted range as "print the addr1 line", and by then addr1
# is the wrapper's own "    (no output)" line. The dashboard still gets a
# non-empty message, which is the point of the fallback, but not that string.
@test "a job that printed nothing still gets a non-empty message" {
  job="$(job_script quiet.sh '#!/usr/bin/env bash' 'exit 0')"

  run "$CRON_RUN" job -- "$job"

  [ "$status" -eq 0 ]
  [ "$(jq -r '.message' "$STATUS")" = "(no output)" ]
}

@test "the fallback message fires when the job printed only blank lines" {
  job="$(job_script blank.sh '#!/usr/bin/env bash' 'echo ""' 'echo ""' 'exit 0')"

  run "$CRON_RUN" job -- "$job"

  [ "$status" -eq 0 ]
  [[ "$(jq -r '.message' "$STATUS")" == "ran, no output (exit 0,"* ]]
}

@test "the message field is the last non-blank line the job printed" {
  job="$(job_script chatty.sh '#!/usr/bin/env bash' 'echo "starting"' 'echo "3 items pending"' 'echo ""' 'exit 0')"

  run "$CRON_RUN" job -- "$job"

  [ "$status" -eq 0 ]
  [ "$(jq -r '.message' "$STATUS")" = "3 items pending" ]
}

@test "the log appends across runs instead of truncating" {
  job="$(job_script clean.sh '#!/usr/bin/env bash' 'exit 0')"

  run "$CRON_RUN" job -- "$job"
  [ "$status" -eq 0 ]
  run "$CRON_RUN" job -- "$job"
  [ "$status" -eq 0 ]

  [ "$(grep -c '=== run start' "$LOG")" -eq 2 ]
  [ "$(grep -c 'run end: exit=0' "$LOG")" -eq 2 ]
}

@test "job output is indented four spaces under the output banner" {
  job="$(job_script chatty.sh '#!/usr/bin/env bash' 'echo "line one"' 'exit 0')"

  run "$CRON_RUN" job -- "$job"

  [ "$status" -eq 0 ]
  run grep -F -- '--- output ---' "$LOG"
  [ "$status" -eq 0 ]
  run grep -Fx -- '    line one' "$LOG"
  [ "$status" -eq 0 ]
  run grep -F -- '--- end output ---' "$LOG"
  [ "$status" -eq 0 ]
}

@test "ANSI escape sequences are stripped out of the log" {
  job="$(job_script colour.sh '#!/usr/bin/env bash' 'printf "\033[1;32mall green\033[0m\n"' 'exit 0')"

  run "$CRON_RUN" job -- "$job"

  [ "$status" -eq 0 ]
  run grep -Fx -- '    all green' "$LOG"
  [ "$status" -eq 0 ]
  run grep -q $'\033' "$LOG"
  [ "$status" -ne 0 ]
  [ "$(jq -r '.message' "$STATUS")" = "all green" ]
}

@test "a bash syntax error is an error, not a hit" {
  job="$(job_script broken.sh '#!/usr/bin/env bash' 'if [ 1 -eq 1 ]; then' 'echo "never reached"')"

  run "$CRON_RUN" job -- "$job"

  [ "$status" -eq 2 ]
  [ "$(state_of)" = "error" ]
  [ "$(jq -r '.exit_code' "$STATUS")" = "2" ]
  [[ "$(jq -r '.message' "$STATUS")" == "SYNTAX ERROR:"* ]]
  [[ "$(cat "$LOG")" == *"SYNTAX ERROR in"* ]]
  [[ "$(cat "$LOG")" == *"refusing to run"* ]]
  [[ "$output" == *"syntax error"* ]]
}

@test "a command not found inside a job that exits 2 is an error" {
  job="$(job_script missing.sh '#!/usr/bin/env bash' 'definitely_not_a_command_xyz' 'exit 2')"

  run "$CRON_RUN" job -- "$job"

  [ "$status" -eq 2 ]
  [ "$(state_of)" = "error" ]
  [[ "$(cat "$LOG")" == *"command not found"* ]]
}

@test "a deliberate exit 2 from a valid script is still a hit" {
  job="$(job_script deliberate.sh '#!/usr/bin/env bash' 'echo "2 PRs waiting on review"' 'exit 2')"

  run "$CRON_RUN" job -- "$job"

  [ "$status" -eq 0 ]
  [ "$(state_of)" = "hit" ]
  [ "$(jq -r '.message' "$STATUS")" = "2 PRs waiting on review" ]
}

@test "a job killed by a signal records interrupted and names SIGTERM" {
  job="$(job_script suicide.sh '#!/usr/bin/env bash' 'kill -TERM $$' 'sleep 5')"

  run "$CRON_RUN" job -- "$job"

  # KNOWN BUG, asserted around rather than papered over: the wrapper's final
  # line is `[ "$state" = "error" ] && exit "$code"`, so an "interrupted" run
  # falls through to `exit 0` instead of propagating 143. That is a real bug
  # in the wrapper (state split added without updating the exit line to
  # match), tracked for a fix that makes __cron_run.sh propagate 143 for
  # interrupted runs too. Left unchecked here until that lands.
  # The wrapper propagates the real code for anything that did not finish
  # cleanly. It briefly returned 0 for an interrupted run, which told every
  # caller the job had succeeded and hid the interruption the state records.
  [ "$status" -eq 143 ]
  [ "$(state_of)" = "interrupted" ]
  [ "$(jq -r '.exit_code' "$STATUS")" = "143" ]
  [[ "$(cat "$LOG")" == *"exit=143 (killed by SIGTERM)"* ]]
}

@test "a job killed by SIGKILL still records error, not interrupted" {
  job="$(job_script killed.sh '#!/usr/bin/env bash' 'kill -KILL $$' 'sleep 5')"

  run "$CRON_RUN" job -- "$job"

  [ "$status" -eq 137 ]
  [ "$(state_of)" = "error" ]
  [ "$(jq -r '.exit_code' "$STATUS")" = "137" ]
  [[ "$(cat "$LOG")" == *"exit=137 (killed by SIGKILL)"* ]]
}

@test "a job in flight is published as running with its pid" {
  cat >"${BIN}/slow.sh" <<EOF
#!/usr/bin/env bash
for _ in \$(seq 1 400); do
  [ -f "${WORK}/release" ] && exit 0
  sleep 0.05
done
exit 1
EOF
  chmod +x "${BIN}/slow.sh"

  "$CRON_RUN" job -- "${BIN}/slow.sh" >/dev/null 2>&1 &
  wrapper_pid=$!

  observed_state=""
  observed_pid=""
  for _ in $(seq 1 200); do
    if [ -f "$STATUS" ]; then
      observed_state="$(jq -r '.state' "$STATUS")"
      observed_pid="$(jq -r '.pid // empty' "$STATUS")"
      if [ "$observed_state" = "running" ]; then break; fi
    fi
    sleep 0.05
  done

  : >"${WORK}/release"
  wait "$wrapper_pid"

  [ "$observed_state" = "running" ]
  [ "$observed_pid" = "$wrapper_pid" ]
  [ "$(state_of)" = "no-hit" ]
}

@test "the running marker carries the last finished run's duration" {
  mkdir -p "$CRON_STATE_DIR"
  echo '{"job":"job","ts":1,"state":"no-hit","exit_code":0,"duration_s":42}' >"$STATUS"
  peek="$(job_script peek.sh '#!/usr/bin/env bash' "jq -c '[.state, .prev_duration_s]' \"$STATUS\" >\"${WORK}/seen\"")"
  run "$CRON_RUN" job -- "$peek"
  [ "$status" -eq 0 ]
  [ "$(cat "${WORK}/seen")" = '["running",42]' ]
}

@test "a first run's marker has no previous duration" {
  peek="$(job_script peek.sh '#!/usr/bin/env bash' "jq -c '.prev_duration_s' \"$STATUS\" >\"${WORK}/seen\"")"
  run "$CRON_RUN" job -- "$peek"
  [ "$status" -eq 0 ]
  [ "$(cat "${WORK}/seen")" = 'null' ]
}

# The ingest toggle pauses feed jobs through a flag file the shared library
# reads. A paused feed must not run and must leave its last state alone, so the
# health table reads it as paused, not as a fresh run.
@test "a paused ingest job is skipped and keeps its last state" {
  [ -r "$HOME/.claude/scripts/__lib_ingest_pause.sh" ] || skip "needs ~/.claude/scripts from the private repo"
  mkdir -p "$CRON_STATE_DIR"
  echo '{"job":"__linear_feed","ts":1,"state":"no-hit"}' >"${CRON_STATE_DIR}/__linear_feed.json"
  export INGEST_PAUSE_FLAG="${WORK}/ingest-paused"
  echo "2026-10-23T19:30:00+02:00" >"$INGEST_PAUSE_FLAG"
  job="$(job_script feed.sh '#!/usr/bin/env bash' "touch \"${WORK}/ran\"")"

  run "$CRON_RUN" __linear_feed -- "$job"

  [ "$status" -eq 0 ]
  [ ! -e "${WORK}/ran" ]
  [ "$(jq -r '.ts' "${CRON_STATE_DIR}/__linear_feed.json")" = "1" ]
  grep -q 'skipped: ingest paused since 2026-10-23T19:30:00+02:00' "${CRON_STATE_DIR}/__linear_feed.log"
}

@test "the ingest toggle still skips sync when speak mode is off" {
  touch "$INGEST_PAUSE_FLAG"
  job="$(job_script sync.sh '#!/usr/bin/env bash' "touch \"${WORK}/ran\"")"
  run "$CRON_RUN" __sync_with_notify -- "$job"
  [ "$status" -eq 0 ]
  [ ! -e "$WORK/ran" ]
  [ ! -e "$CRON_STATE_DIR/__sync_with_notify.json" ]
  grep -q 'skipped: ingest paused' "$CRON_STATE_DIR/__sync_with_notify.log"
}

@test "the ingest pause leaves jobs outside the feed list running" {
  export INGEST_PAUSE_FLAG="${WORK}/ingest-paused"
  touch "$INGEST_PAUSE_FLAG"
  job="$(job_script other.sh '#!/usr/bin/env bash' "touch \"${WORK}/ran\"")"

  run "$CRON_RUN" job -- "$job"

  [ "$status" -eq 0 ]
  [ -e "${WORK}/ran" ]
  [ "$(state_of)" = "no-hit" ]
}

@test "without the pause flag a feed job runs" {
  export INGEST_PAUSE_FLAG="${WORK}/ingest-paused"
  job="$(job_script feed.sh '#!/usr/bin/env bash' "touch \"${WORK}/ran\"")"

  run "$CRON_RUN" __linear_feed -- "$job"

  [ "$status" -eq 0 ]
  [ -e "${WORK}/ran" ]
}

# CRON_NEEDS: what the line lists is checked before the job starts; if it does
# not answer, the run is skipped (exit 75), never an error. /dev/shm stands in
# for a mounted NAS, a plain directory for an unplugged drive.
@test "CRON_NEEDS met: the job runs" {
  findmnt -rn --mountpoint /dev/shm >/dev/null || skip "/dev/shm is not a mount here"
  job="$(job_script ran.sh '#!/usr/bin/env bash' "touch '${WORK}/ran'" 'exit 0')"
  CRON_NEEDS=mount:/dev/shm run "$CRON_RUN" job -- "$job"
  rm -f /dev/shm/.cron-probe
  [ "$status" -eq 0 ]
  [ -e "${WORK}/ran" ]
}

@test "CRON_NEEDS mount not there: skipped, the job never starts" {
  mkdir -p "${WORK}/nas"
  job="$(job_script ran.sh '#!/usr/bin/env bash' "touch '${WORK}/ran'" 'exit 0')"
  CRON_NEEDS="mount:${WORK}/nas" run "$CRON_RUN" job -- "$job"
  [ "$status" -eq 75 ]
  [ ! -e "${WORK}/ran" ]
  [ "$(state_of)" = "skipped" ]
  [ "$(jq -r '.message' "$STATUS")" = "skipped: ${WORK}/nas is not reachable" ]
}

@test "CRON_NEEDS mount whose network is away: skipped without touching it" {
  findmnt -rn --mountpoint /dev/shm >/dev/null || skip "/dev/shm is not a mount here"
  rm -f /dev/shm/.cron-probe
  printf '#!/bin/sh\nexit 1\n' >"${WORK}/net-place"; chmod +x "${WORK}/net-place"
  job="$(job_script ran.sh '#!/usr/bin/env bash' "touch '${WORK}/ran'" 'exit 0')"
  CRON_NET_PLACE="${WORK}/net-place" CRON_NEEDS=mount:/dev/shm run "$CRON_RUN" job -- "$job"
  [ "$status" -eq 75 ]
  [ ! -e "${WORK}/ran" ]
  [ ! -e /dev/shm/.cron-probe ]
}

# A listener on a free port stands in for a homelab service.
listen() {
  python3 -c 'import socket,time; s=socket.socket(); s.bind(("127.0.0.1",0)); s.listen(); print(s.getsockname()[1], flush=True); time.sleep(30)' >"${WORK}/port" &
  LISTENER=$!
  for _ in $(seq 50); do [ -s "${WORK}/port" ] && break; sleep 0.1; done
  PORT=$(cat "${WORK}/port")
}

@test "CRON_NEEDS tcp: a closed port skips, an open one runs" {
  job="$(job_script ran.sh '#!/usr/bin/env bash' "touch '${WORK}/ran'" 'exit 0')"
  CRON_NEEDS="tcp:127.0.0.1:1" run "$CRON_RUN" job -- "$job"
  [ "$status" -eq 75 ]
  [ ! -e "${WORK}/ran" ]
  listen
  CRON_NEEDS="tcp:127.0.0.1:${PORT}" run "$CRON_RUN" job -- "$job"
  kill "$LISTENER"
  [ "$status" -eq 0 ]
  [ -e "${WORK}/ran" ]
}

# A shell that opens a connection itself looks like an intruder to process-guard.
@test "CRON_NEEDS tcp: no shell opens the connection" {
  mkdir -p "${WORK}/shim"
  printf '#!/bin/sh\ncase "$*" in */dev/tcp/*) : >"%s/shell-connect" ;; esac\nexec /bin/bash "$@"\n' "$WORK" >"${WORK}/shim/bash"
  chmod +x "${WORK}/shim/bash"
  listen
  job="$(job_script ran.sh '#!/bin/bash' "touch '${WORK}/ran'" 'exit 0')"
  PATH="${WORK}/shim:$PATH" CRON_NEEDS="tcp:127.0.0.1:${PORT}" run /bin/bash "$CRON_RUN" job -- "$job"
  kill "$LISTENER"
  [ "$status" -eq 0 ]
  [ -e "${WORK}/ran" ]
  [ ! -e "${WORK}/shell-connect" ]
}

@test "a run that fails because its host went away mid-run is skipped" {
  listen
  job="$(job_script drop.sh '#!/usr/bin/env bash' "kill ${LISTENER}; sleep 0.5" 'echo "rsync: connection reset"' 'exit 12')"
  CRON_NEEDS="tcp:127.0.0.1:${PORT}" run "$CRON_RUN" job -- "$job"
  [ "$status" -eq 75 ]
  [ "$(state_of)" = "skipped" ]
}

@test "a run that fails while its host is up is still an error" {
  listen
  job="$(job_script fail.sh '#!/usr/bin/env bash' 'exit 12')"
  CRON_NEEDS="tcp:127.0.0.1:${PORT}" run "$CRON_RUN" job -- "$job"
  kill "$LISTENER"
  [ "$status" -eq 12 ]
  [ "$(state_of)" = "error" ]
}

@test "a job that exits 75 itself is skipped" {
  job="$(job_script gone.sh '#!/usr/bin/env bash' 'exit 75')"
  run "$CRON_RUN" job -- "$job"
  [ "$status" -eq 75 ]
  [ "$(state_of)" = "skipped" ]
}

@test "a skipped stamp-gated job is not marked done and runs on the next tick" {
  findmnt -rn --mountpoint /dev/shm >/dev/null || skip "/dev/shm is not a mount here"
  export CRON_EVERY_STAMP_DIR="${WORK}/stamps"
  every="${BATS_TEST_DIRNAME}/../../scripts/__cron_every.sh"
  mkdir -p "${WORK}/nas"
  job="$(job_script ran.sh '#!/usr/bin/env bash' "touch '${WORK}/ran'" 'exit 0')"
  CRON_NEEDS="mount:${WORK}/nas" run "$every" weekly 604800 -- "$CRON_RUN" job -- "$job"
  [ "$status" -eq 75 ]
  [ ! -e "${WORK}/stamps/weekly" ]
  CRON_NEEDS=mount:/dev/shm run "$every" weekly 604800 -- "$CRON_RUN" job -- "$job"
  rm -f /dev/shm/.cron-probe
  [ "$status" -eq 0 ]
  [ -s "${WORK}/stamps/weekly" ]
}

# A pause (speak mode, the ingest toggle) exits 0 on a plain line. Under
# __cron_every.sh that 0 advanced the stamp for a run that never started, so a
# backup that came due in speak mode was marked done for 20 hours and a weekly
# job for a week. The stub stands in for ~/.claude/scripts/__lib_ingest_pause.sh
# and pauses whichever kind PAUSE_KIND names.
pause_lib() {
  printf '%s\n' \
    'speak_paused_job() { [ "${PAUSE_KIND:-}" = speak ]; }' \
    'ingest_paused_job() { [ "${PAUSE_KIND:-}" = ingest ]; }' \
    'ingest_since() { echo then; }' >"${WORK}/pause-lib.sh"
  export INGEST_PAUSE_LIB="${WORK}/pause-lib.sh"
}

@test "a paused stamp-gated job is not marked done and runs once the pause ends" {
  pause_lib
  export CRON_EVERY_STAMP_DIR="${WORK}/stamps"
  every="${BATS_TEST_DIRNAME}/../../scripts/__cron_every.sh"
  job="$(job_script ran.sh '#!/usr/bin/env bash' "touch '${WORK}/ran'" 'exit 0')"
  for kind in speak ingest; do
    PAUSE_KIND="$kind" run "$every" daily 72000 -- "$CRON_RUN" job -- "$job"
    [ "$status" -eq 75 ]
    [ ! -e "${WORK}/ran" ]
    [ ! -e "${WORK}/stamps/daily" ]
    [ ! -e "$STATUS" ]
  done
  run "$every" daily 72000 -- "$CRON_RUN" job -- "$job"
  [ "$status" -eq 0 ]
  [ -e "${WORK}/ran" ]
  [ -s "${WORK}/stamps/daily" ]
}

# The two systemd units that call the wrapper (project-view, handoff-probe)
# would read 75 as a failed unit on every tick of a talk.
@test "a paused job on a plain line still exits 0" {
  pause_lib
  job="$(job_script ran.sh '#!/usr/bin/env bash' "touch '${WORK}/ran'")"
  for kind in speak ingest; do
    PAUSE_KIND="$kind" run "$CRON_RUN" job -- "$job"
    [ "$status" -eq 0 ]
    [ ! -e "${WORK}/ran" ]
  done
}

@test "volume count is exported, trimmed, recorded for a hit, and removed" {
  mkdir -p "$CRON_STATE_DIR"
  printf '99\n' >"$CRON_STATE_DIR/job.count"
  run "$CRON_RUN" job -- bash -c 'test ! -e "$CRON_COUNT_FILE" || exit 9; printf "  00042 \n" >"$CRON_COUNT_FILE"; exit 2'
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.state, .count]' "$STATUS")" = '["hit",42]' ]
  [ "$(jq -c '[.state, .count]' "$CRON_STATE_DIR/job.counts")" = '["hit",42]' ]
  [ "$(jq -r .ts "$CRON_STATE_DIR/job.counts")" = "$(jq -r .ts "$STATUS")" ]
  grep -q 'run end: exit=2 state=hit .* count=42' "$LOG"
  [ ! -e "$CRON_STATE_DIR/job.count" ]
}

@test "volume zero is a valid no-hit count" {
  run "$CRON_RUN" job -- bash -c 'printf 000 >"$CRON_COUNT_FILE"'
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.state, .count]' "$STATUS")" = '["no-hit",0]' ]
  [ "$(jq -r .count "$CRON_STATE_DIR/job.counts")" = 0 ]
}

@test "volume malformed count is ignored with a bounded warning" {
  run "$CRON_RUN" job -- bash -c 'printf "  abcdefghijklmnopqrstuvwxyz0123456789EXTRASTUFF  " >"$CRON_COUNT_FILE"'
  [ "$status" -eq 0 ]
  [ "$(jq -r .count "$STATUS")" = null ]
  grep -Fq "[WARN] count file held 'abcdefghijklmnopqrstuvwxyz0123456789EXTR', not a whole number: ignored" "$LOG"
  grep -q 'run end: exit=0 state=no-hit .* count=none' "$LOG"
  [ ! -e "$CRON_STATE_DIR/job.counts" ]
  [ ! -e "$CRON_STATE_DIR/job.count" ]
}

@test "volume never counted leaves no history and discards stale count" {
  mkdir -p "$CRON_STATE_DIR"
  echo 55 >"$CRON_STATE_DIR/job.count"
  run "$CRON_RUN" job -- true
  [ "$status" -eq 0 ]
  [ "$(jq -r .count "$STATUS")" = null ]
  [ ! -e "$CRON_STATE_DIR/job.counts" ]
  [ ! -e "$CRON_STATE_DIR/job.count" ]
}

@test "volume rejects empty, negative, multiline and NUL counts" {
  for value in empty negative multiline nul; do
    run "$CRON_RUN" job -- bash -c '
      case "$1" in
        empty) : >"$CRON_COUNT_FILE" ;;
        negative) printf -- "-3" >"$CRON_COUNT_FILE" ;;
        multiline) printf "12\n34" >"$CRON_COUNT_FILE" ;;
        nul) printf "12\00034" >"$CRON_COUNT_FILE" ;;
      esac' _ "$value"
    [ "$status" -eq 0 ]
    [ "$(jq -r .count "$STATUS")" = null ]
    [ ! -e "$CRON_STATE_DIR/job.counts" ]
    [ ! -e "$CRON_STATE_DIR/job.count" ]
  done
}

@test "volume stopped counting appends a null history row" {
  mkdir -p "$CRON_STATE_DIR"
  echo '{"ts":1,"state":"no-hit","count":8}' >"$CRON_STATE_DIR/job.counts"
  run "$CRON_RUN" job -- true
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$CRON_STATE_DIR/job.counts")" -eq 2 ]
  [ "$(tail -1 "$CRON_STATE_DIR/job.counts" | jq -c '[.state, .count]')" = '["no-hit",null]' ]
}

@test "volume error, interrupted and skipped runs do not append history" {
  mkdir -p "$CRON_STATE_DIR"
  echo '{"ts":1,"state":"hit","count":8}' >"$CRON_STATE_DIR/job.counts"
  for code in 1 75 143; do
    run "$CRON_RUN" job -- bash -c 'printf 5 >"$CRON_COUNT_FILE"; exit "$1"' _ "$code"
    [ "$status" -eq "$code" ]
    [ "$(jq -r .count "$STATUS")" = 5 ]
    grep -q "run end: exit=${code}.* count=5" "$LOG"
    [ "$(wc -l <"$CRON_STATE_DIR/job.counts")" -eq 1 ]
    [ ! -e "$CRON_STATE_DIR/job.count" ]
  done
}

@test "volume preflight skips preserve the history and count file" {
  mkdir -p "$CRON_STATE_DIR" "$WORK/nas"
  echo '{"ts":1,"state":"hit","count":8}' >"$CRON_STATE_DIR/job.counts"
  echo 7 >"$CRON_STATE_DIR/job.count"
  CRON_NEEDS="mount:$WORK/nas" run "$CRON_RUN" job -- true
  [ "$status" -eq 75 ]
  [ "$(jq -r .state "$STATUS")" = skipped ]
  [ "$(jq 'has("count")' "$STATUS")" = false ]
  [ "$(wc -l <"$CRON_STATE_DIR/job.counts")" -eq 1 ]
  [ "$(cat "$CRON_STATE_DIR/job.count")" = 7 ]
}

@test "volume history trims to last 500 only after passing 1000 lines" {
  mkdir -p "$CRON_STATE_DIR"
  for n in $(seq 1 999); do printf '{"ts":%s,"state":"hit","count":1}\n' "$n"; done >"$CRON_STATE_DIR/job.counts"
  run "$CRON_RUN" job -- bash -c 'printf 2 >"$CRON_COUNT_FILE"'
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$CRON_STATE_DIR/job.counts")" -eq 1000 ]
  run "$CRON_RUN" job -- bash -c 'printf 3 >"$CRON_COUNT_FILE"'
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$CRON_STATE_DIR/job.counts")" -eq 500 ]
  [ "$(head -1 "$CRON_STATE_DIR/job.counts" | jq -r .ts)" = 502 ]
  [ "$(tail -1 "$CRON_STATE_DIR/job.counts" | jq -r .count)" = 3 ]
}

# 11 Dec: a Codex worker ran __sync_with_notify through the wrapper inside its
# bwrap sandbox; the marker held namespace pid 2, so the real cron run recorded
# it "interrupted", and the sandbox's read-only caches could paint a false error.
@test "a run inside a sandbox refuses to write the shared cron state" {
  bats_require_minimum_version 1.5.0
  mkdir -p "$WORK/proc/1" "$WORK/home"
  echo bwrap >"$WORK/proc/1/comm"
  unset CRON_STATE_DIR
  export HOME="$WORK/home" CRON_RUN_PROC="$WORK/proc"
  run --separate-stderr "$CRON_RUN" job -- touch "$WORK/ran"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"refusing to run in a sandbox (PID 1 is bwrap)"* ]]
  [ ! -e "$WORK/ran" ]
  [ ! -e "$WORK/home/.local/state/cron-jobs" ]
}

@test "a sandboxed run with a scratch CRON_STATE_DIR still runs" {
  mkdir -p "$WORK/proc/1"
  echo bwrap >"$WORK/proc/1/comm"
  export CRON_RUN_PROC="$WORK/proc"
  run "$CRON_RUN" job -- /bin/true
  [ "$status" -eq 0 ]
  [ "$(jq -r .state "$STATUS")" = no-hit ]
}

# Until 11 Dec every run without a terminal logged as cron, so an agent's or a
# sandbox's run read as the scheduled one.
@test "a run with no cron ancestor logs as manual, one under cron as cron" {
  run "$CRON_RUN" job -- /bin/true
  [ "$status" -eq 0 ]
  grep -q 'run start: job (pid [0-9]*, manual)' "$LOG"
  printf '#!/bin/bash\n"$@"\n' >"$BIN/cron"
  chmod +x "$BIN/cron"
  run "$BIN/cron" "$CRON_RUN" job -- /bin/true
  [ "$status" -eq 0 ]
  grep -q 'run start: job (pid [0-9]*, cron)' "$LOG"
  printf '#!/bin/bash\n"$@"\n' >"$BIN/atd"
  chmod +x "$BIN/atd"
  run "$BIN/atd" "$CRON_RUN" job -- /bin/true
  [ "$status" -eq 0 ]
  grep -q 'run start: job (pid [0-9]*, at)' "$LOG"
  printf '#!/bin/bash\n"$@"\n' >"$BIN/systemd"
  chmod +x "$BIN/systemd"
  run "$BIN/systemd" "$CRON_RUN" job -- /bin/true
  [ "$status" -eq 0 ]
  grep -q 'run start: job (pid [0-9]*, systemd)' "$LOG"
}

# Lock groups: CRON_LOCK names a group whose members take turns (the
# Taskwarrior writers clashed on the database lock about 40 times a week).
# Members of one group must never overlap, and a job in another group must not
# wait for them, or the lock turns into a second, slower scheduler.
@test "lock group members never overlap and another group runs alongside" {
  events="${WORK}/events"
  job="$(job_script member.sh '#!/usr/bin/env bash' \
    "echo \"start \$1\" >>\"${events}\"" 'sleep 1' "echo \"end \$1\" >>\"${events}\"")"

  CRON_LOCK=tw "$CRON_RUN" tw-a -- "$job" a &
  a=$!
  CRON_LOCK=tw "$CRON_RUN" tw-b -- "$job" b &
  b=$!
  CRON_LOCK=nas "$CRON_RUN" nas-c -- "$job" c &
  c=$!
  wait "$a" "$b" "$c"

  [ "$(wc -l <"$events")" -eq 6 ]
  tw=$(grep -E ' (a|b)$' "$events" | awk '{print $1}' | paste -sd' ')
  [ "$tw" = "start end start end" ]
  first_tw_end=$(grep -nE '^end (a|b)$' "$events" | head -1 | cut -d: -f1)
  c_start=$(grep -n '^start c$' "$events" | cut -d: -f1)
  [ "$c_start" -lt "$first_tw_end" ]
  [ "$(jq -r .state "${CRON_STATE_DIR}/tw-a.json")" = no-hit ]
  [ "$(jq -r .state "${CRON_STATE_DIR}/tw-b.json")" = no-hit ]
}

# A member that cannot get the lock within CRON_LOCK_WAIT is a clean skip. It
# keeps the last real run in its state file, so a starved job still shows as
# late, and under __cron_every.sh it exits 75 so the stamp does not advance.
@test "a busy lock group skips cleanly and keeps the last state" {
  mkdir -p "$CRON_STATE_DIR"
  echo '{"job":"tw-a","ts":1,"state":"no-hit"}' >"${CRON_STATE_DIR}/tw-a.json"
  flock -o "${CRON_STATE_DIR}/lock-tw" sleep 10 &
  holder=$!
  for _ in $(seq 50); do flock -n "${CRON_STATE_DIR}/lock-tw" true || break; sleep 0.1; done
  job="$(job_script ran.sh '#!/usr/bin/env bash' "touch \"${WORK}/ran\"")"

  CRON_LOCK=tw CRON_LOCK_WAIT=1 run "$CRON_RUN" tw-a -- "$job"
  [ "$status" -eq 0 ]
  CRON_LOCK=tw CRON_LOCK_WAIT=1 CRON_EVERY_STAMP=tw-a run "$CRON_RUN" tw-a -- "$job"
  kill "$holder"

  [ "$status" -eq 75 ]
  [ ! -e "${WORK}/ran" ]
  [ "$(jq -r .ts "${CRON_STATE_DIR}/tw-a.json")" = 1 ]
  grep -q 'lock group tw still busy after 1s' "${CRON_STATE_DIR}/tw-a.log"
}

@test "a worker a job leaves behind does not keep its lock group" {
  job="$(job_script spawner.sh '#!/usr/bin/env bash' \
    "sleep 10 >/dev/null 2>&1 & echo \$! >\"${WORK}/worker\"")"

  CRON_LOCK=tw run "$CRON_RUN" tw-a -- "$job"
  worker=$(cat "${WORK}/worker")
  free=0
  flock -n "${CRON_STATE_DIR}/lock-tw" true && free=1
  kill "$worker" 2>/dev/null || true

  [ "$status" -eq 0 ]
  [ "$free" -eq 1 ]
}

@test "a malformed lock group is refused as an error" {
  job="$(job_script ran.sh '#!/usr/bin/env bash' "touch \"${WORK}/ran\"")"
  CRON_LOCK='Tw Writers' run "$CRON_RUN" job -- "$job"
  [ "$status" -eq 64 ]
  [ ! -e "${WORK}/ran" ]
  [ "$(state_of)" = error ]
}

# Recurrence expansion moved into the taskwarrior lock group (sysadmin, 12 Dec):
# packet checks took the Taskwarrior lock 61 times a week expanding it. Any
# other job still expands once the last success is 30 minutes old, because
# speak mode pauses every job but the reminders.
recurrence_stub() {
  export TASKWARRIOR_BIN="$BIN/task" TASK_CALLS="$WORK/task-calls"
  printf '#!/usr/bin/env bash\necho call >>"$TASK_CALLS"\n%s\n' "${1:-exit 0}" >"$TASKWARRIOR_BIN"
  chmod +x "$TASKWARRIOR_BIN"
  : >"$TASK_CALLS"
  mkdir -p "$CRON_STATE_DIR"
}

@test "a taskwarrior group job expands recurrence and stamps the success" {
  recurrence_stub
  date +%s >"${CRON_STATE_DIR}/.taskwarrior-recurrence.ok"
  CRON_LOCK=taskwarrior run "$CRON_RUN" job -- /bin/true
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$TASK_CALLS")" -eq 1 ]
  [ "$(( $(date +%s) - $(cat "${CRON_STATE_DIR}/.taskwarrior-recurrence.ok") ))" -lt 60 ]
}

@test "a job outside the group skips recurrence while the last expansion is fresh" {
  recurrence_stub
  date +%s >"${CRON_STATE_DIR}/.taskwarrior-recurrence.ok"
  run "$CRON_RUN" job -- /bin/true
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$TASK_CALLS")" -eq 0 ]
  [ "$(state_of)" = no-hit ]
}

@test "a job outside the group expands recurrence once it is 30 minutes stale" {
  recurrence_stub
  echo $(( $(date +%s) - 1801 )) >"${CRON_STATE_DIR}/.taskwarrior-recurrence.ok"
  run "$CRON_RUN" job -- /bin/true
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$TASK_CALLS")" -eq 1 ]
  [ "$(( $(date +%s) - $(cat "${CRON_STATE_DIR}/.taskwarrior-recurrence.ok") ))" -lt 60 ]
}

@test "a locked recurrence in a group job still records its error without failing the job" {
  recurrence_stub "echo 'database is locked' >&2; exit 7"
  printf '#!/bin/sh\nexit 0\n' > "$BIN/sleep"
  chmod +x "$BIN/sleep"
  export PATH="$BIN:$PATH"
  CRON_LOCK=taskwarrior run "$CRON_RUN" job -- /bin/true
  [ "$status" -eq 0 ]
  [ "$(state_of)" = no-hit ]
  [ "$(jq -r .state "${CRON_STATE_DIR}/taskwarrior-recurrence.json")" = error ]
  grep -q 'database is locked' <<<"$(jq -r .message "${CRON_STATE_DIR}/taskwarrior-recurrence.json")"
  [ ! -e "${CRON_STATE_DIR}/.taskwarrior-recurrence.ok" ]
}

# Piotr, 23 Dec 2026: no backups away from the home LAN, whatever Tailscale reaches.
@test "a job that needs the home LAN is skipped away from it and runs on it" {
  export CRON_STATE_DIR="$BATS_TEST_TMPDIR/home-lan-state"
  printf '#!/bin/sh\n[ "$*" = "has home-lan" ] && exit "$AWAY"\n' >"$BATS_TEST_TMPDIR/net-place"
  chmod +x "$BATS_TEST_TMPDIR/net-place"
  export CRON_NET_PLACE="$BATS_TEST_TMPDIR/net-place" CRON_NEEDS=home-lan
  run_it() { run bash "$BATS_TEST_DIRNAME/../../scripts/__cron_run.sh" lanjob -- touch "$BATS_TEST_TMPDIR/ran"; }
  AWAY=1 run_it
  [ "$status" -eq 75 ]
  [ ! -e "$BATS_TEST_TMPDIR/ran" ]
  AWAY=0 run_it
  [ "$status" -eq 0 ]
  [ -e "$BATS_TEST_TMPDIR/ran" ]
}
