setup() {
    SCRIPT="${CRON_NUDGE_TEST_SCRIPT:-$BATS_TEST_DIRNAME/../../scripts/__cron_error_nudge.sh}"
    # The wrapper sources its Taskwarrior retry lib from HOME, so pin it
    # before HOME moves into the fixture.
    export TASK_RETRY_LIB="${TASK_RETRY_LIB:-$HOME/.claude/scripts/__task_read_retry.sh}"
    export HOME="$BATS_TEST_TMPDIR/home"
    mkdir -p "$HOME"
    export CRON_STATE_DIR="$BATS_TEST_TMPDIR/jobs"
    export CRON_ERROR_NUDGE_STATE="$BATS_TEST_TMPDIR/nudged.json"
    export CRON_ERROR_GRACE_STATE="$BATS_TEST_TMPDIR/grace.json"
    export CRON_ERROR_NUDGE_LOCK="$BATS_TEST_TMPDIR/lock"
    export CRON_OVERRUN_NUDGE_STATE="$BATS_TEST_TMPDIR/overrun.json"
    export CRON_TIMER_NUDGE_STATE="$BATS_TEST_TMPDIR/timer-nudged.json"
    export CRON_TIMER_BIN="$BATS_TEST_TMPDIR/bin/timer.py"
    export TIMER_DOCUMENT="$BATS_TEST_TMPDIR/timer.json"
    export CRON_BLIND_NUDGE_STATE="$BATS_TEST_TMPDIR/blind.json"
    export SND_NODE_BIN=snd.js
    mkdir -p "$CRON_STATE_DIR" "$BATS_TEST_TMPDIR/bin"
    export CRON_VOLUME_BIN="$BATS_TEST_TMPDIR/bin/volume.py"
    export VOLUME_DOCUMENT="$BATS_TEST_TMPDIR/volume.json"
    printf '%s\n' '{"at":"2026-12-05T00:00:00Z","jobs":{},"totals":{"ok":0,"learning":0,"unverified":0,"blind":0,"reminders":0}}' >"$VOLUME_DOCUMENT"
    cat >"$CRON_VOLUME_BIN" <<'PY'
import os
import sys

assert sys.argv[1:] == ['check', '--json']
if os.environ.get('VOLUME_FAIL'):
    print('crontab unreadable', file=sys.stderr)
    print('second line', file=sys.stderr)
    sys.exit(1)
with open(os.environ['VOLUME_DOCUMENT']) as document:
    print(document.read())
PY
    printf '%s\n' '{"timers":{}}' >"$TIMER_DOCUMENT"
    cat >"$CRON_TIMER_BIN" <<'PYTIMER'
import os
import sys
assert sys.argv[1:] == ['check', '--json']
if os.environ.get('TIMER_FAIL'):
    print('systemd unavailable', file=sys.stderr)
    print('second line', file=sys.stderr)
    sys.exit(1)
with open(os.environ['TIMER_DOCUMENT']) as document:
    print(document.read())
PYTIMER
    SENT="$BATS_TEST_TMPDIR/sent"
    ROUTED="$BATS_TEST_TMPDIR/routed"
    EMITTED="$BATS_TEST_TMPDIR/emitted"
    export SENT ROUTED EMITTED
    export CRON_ERROR_EMIT_BIN="$BATS_TEST_TMPDIR/bin/emit"
    export FAKE_EMIT_RC=3
    cat >"$CRON_ERROR_EMIT_BIN" <<'PY'
import os
import sys

with open(os.environ['EMITTED'], 'a') as output:
    output.write('\t'.join(sys.argv[1:]) + '\n')
sys.exit(int(os.environ.get('FAKE_EMIT_RC', '3')))
PY
    # node: records "<target> <line>" for each snd.js call.
    cat >"$BATS_TEST_TMPDIR/bin/node" <<'S'
#!/usr/bin/env bash
[ "${FAKE_SND_FAIL:-0}" != 1 ] || exit 1
printf '%s %s\n' "$3" "$4" >>"$SENT"
S
    # __intake_route.sh: counts its calls, answers STUB_ROUTE.
    cat >"$BATS_TEST_TMPDIR/bin/route" <<'S'
#!/usr/bin/env bash
echo x >>"$ROUTED"
echo "${STUB_ROUTE:-triage}"
S
    chmod +x "$BATS_TEST_TMPDIR/bin/node" "$BATS_TEST_TMPDIR/bin/route"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
    export INTAKE_ROUTE_BIN="$BATS_TEST_TMPDIR/bin/route"
    unset CRON_ERROR_NUDGE_TO
    # Fake decision router: records argv and stdin, behaviour set by FAKE_ROUTER_MODE.
    ROUTER_CALLS="$BATS_TEST_TMPDIR/router_calls"
    export ROUTER_CALLS
    cat >"$BATS_TEST_TMPDIR/bin/router" <<'S'
#!/usr/bin/env bash
printf '%s\t%s\n' "$*" "$(cat)" >>"$ROUTER_CALLS"
case "${FAKE_ROUTER_MODE:-ok}" in
    fail) echo boom >&2; exit 3 ;;
    hang) sleep 30 ;;
esac
echo '{"verdict":"x"}'
S
    chmod +x "$BATS_TEST_TMPDIR/bin/router"
    export CRON_ROUTER_BIN="$BATS_TEST_TMPDIR/bin/router"
}

job() {
    printf '{"job":"%s","state":"%s","exit_code":%s,"duration_s":3,"message":"boom","log_path":"/l"}\n' \
        "$1" "$2" "${3:-1}" >"$CRON_STATE_DIR/$1.json"
}
seeded() { echo '[]' >"$CRON_ERROR_NUDGE_STATE"; echo '[]' >"$CRON_OVERRUN_NUDGE_STATE"; echo '[]' >"$CRON_BLIND_NUDGE_STATE"; echo '[]' >"$CRON_TIMER_NUDGE_STATE"; }

volume_job() {
    jq -n --arg verdict "$1" --arg detail 'saw 0 then 0' \
        '{at:"2026-12-05T00:00:00Z", jobs:{backup:{verdict:$verdict,detail:$detail}}, totals:{ok:0,learning:0,unverified:0,blind:0,reminders:0}}' >"$VOLUME_DOCUMENT"
}

timer_job() {
    jq -n --arg verdict "$1" '{timers:{"backup.timer":{verdict:$verdict,detail:"timer is inactive",service:"backup.service"}}}' >"$TIMER_DOCUMENT"
}

transient_job() {
    local name="$1" ts="$2" exit_code="${3:-1}"
    jq -n --arg job "$name" --argjson ts "$ts" --argjson code "$exit_code" \
        --arg log "$BATS_TEST_TMPDIR/$name.log" \
        '{job:$job, state:"error", ts:$ts, exit_code:$code, duration_s:3, message:"boom", log_path:$log}' \
        >"$CRON_STATE_DIR/$name.json"
    printf 'WARN: GitHub request failed\n' >"$BATS_TEST_TMPDIR/$name.log"
}

teardown() { [ -z "${WRAPPER_PID:-}" ] || kill "$WRAPPER_PID" 2>/dev/null || true; }

# A live process whose command line reads like __cron_run.sh's for job $1.
wrapper() {
    printf '#!/usr/bin/env bash\nsleep 30\n' >"$BATS_TEST_TMPDIR/__cron_run.sh"
    chmod +x "$BATS_TEST_TMPDIR/__cron_run.sh"
    "$BATS_TEST_TMPDIR/__cron_run.sh" "$1" -- x &
    WRAPPER_PID=$!
}

# running <job> <started seconds ago> <previous duration> [pid]
running() {
    printf '{"job":"%s","state":"running","ts":%s,"pid":%s,"log_path":"/l","prev_duration_s":%s}\n' \
        "$1" "$(($(date +%s) - $2))" "${4:-$WRAPPER_PID}" "$3" >"$CRON_STATE_DIR/$1.json"
}

@test "a newly blind job is emitted once with the blind kind" {
    seeded
    volume_job blind
    FAKE_EMIT_RC=0 run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [[ "$(cat "$EMITTED")" == *'--kind'$'\t''cron-blind'$'\t''--title'$'\t''cron-blind: backup: saw 0 then 0; find why it sees less'* ]]
    [ "$(jq -c . "$CRON_BLIND_NUDGE_STATE")" = '["backup"]' ]
    FAKE_EMIT_RC=0 run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(wc -l <"$EMITTED")" -eq 1 ]
}

@test "a recovered blind job is announced again on relapse" {
    seeded
    volume_job blind
    FAKE_EMIT_RC=0 run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    volume_job ok
    FAKE_EMIT_RC=0 run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(jq -c . "$CRON_BLIND_NUDGE_STATE")" = '[]' ]
    volume_job blind
    FAKE_EMIT_RC=0 run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [ "$(wc -l <"$EMITTED")" -eq 2 ]
}

@test "a blind cold start seeds silently" {
    volume_job blind
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e "$EMITTED" ]
    [ "$(jq -c . "$CRON_BLIND_NUDGE_STATE")" = '["backup"]' ]
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e "$EMITTED" ]
}

@test "a failing volume check reports failure after delivering an error" {
    seeded
    job backup error
    VOLUME_FAIL=1 FAKE_EMIT_RC=0 run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *'volume check failed: crontab unreadable'* ]]
    [[ "$output" != *'second line'* ]]
    [[ "$(cat "$EMITTED")" == *'cron-error: backup'* ]]
    [ "$(jq -c . "$CRON_BLIND_NUDGE_STATE")" = '[]' ]
}

@test "dry run prints blind notices and leaves blind state unchanged" {
    seeded
    volume_job blind
    run bash "$SCRIPT" --dry-run
    [ "$status" -eq 2 ]
    [[ "$output" == *'would deliver: cron-blind: backup: saw 0 then 0; find why it sees less'* ]]
    [ "$(jq -c . "$CRON_BLIND_NUDGE_STATE")" = '[]' ]
    [ ! -e "$EMITTED" ]
    rm "$CRON_BLIND_NUDGE_STATE"
    run bash "$SCRIPT" --dry-run
    [ "$status" -eq 0 ]
    [ ! -e "$CRON_BLIND_NUDGE_STATE" ]
}

@test "failed blind delivery remains eligible for retry" {
    seeded
    volume_job blind
    FAKE_EMIT_RC=1 FAKE_SND_FAIL=1 run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(jq -c . "$CRON_BLIND_NUDGE_STATE")" = '[]' ]
    FAKE_EMIT_RC=0 run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [ "$(jq -c . "$CRON_BLIND_NUDGE_STATE")" = '["backup"]' ]
}

@test "invalid volume output fails without clearing blind state" {
    seeded
    printf '["backup"]\n' >"$CRON_BLIND_NUDGE_STATE"
    printf '{}\n' >"$VOLUME_DOCUMENT"
    run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *'volume check failed: invalid JSON document'* ]]
    [ "$(jq -c . "$CRON_BLIND_NUDGE_STATE")" = '["backup"]' ]
    printf 'not json\n' >"$VOLUME_DOCUMENT"
    run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(jq -c . "$CRON_BLIND_NUDGE_STATE")" = '["backup"]' ]
}

@test "a newly broken job goes to intake while Kendra holds the stream" {
    seeded
    job backup error
    STUB_ROUTE=intake run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [ "$(cat "$SENT")" = "intake cron-error: backup exit=1 after 3s :: boom :: log /l" ]
}

@test "a recurrence failure survives a successful job until the cron watcher emits it" {
    seeded
    export TASKWARRIOR_BIN="$BATS_TEST_TMPDIR/bin/task"
    cat >"$TASKWARRIOR_BIN" <<'S'
#!/usr/bin/env bash
echo 'bad task configuration' >&2
exit 2
S
    chmod +x "$TASKWARRIOR_BIN"
    run "$BATS_TEST_DIRNAME/../../scripts/__cron_run.sh" original-job -- /bin/true
    [ "$status" -eq 0 ]
    [ "$(jq -r .state "$CRON_STATE_DIR/original-job.json")" = no-hit ]
    TASKWARRIOR_BIN=/bin/true run "$BATS_TEST_DIRNAME/../../scripts/__cron_run.sh" original-job -- /bin/true
    FAKE_EMIT_RC=0 run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [[ "$(cat "$EMITTED")" == *'--kind'$'\t''cron-error'$'\t''--title'$'\t''cron-error: taskwarrior-recurrence exit=2 '* ]]
    [[ "$(cat "$EMITTED")" == *'bad task configuration'* ]]
}

@test "it goes to triage when the route says so" {
    seeded
    job backup error
    STUB_ROUTE=triage run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [ "$(cut -d' ' -f1 "$SENT")" = "triage" ]
}

@test "CRON_ERROR_NUDGE_TO wins and the route is not asked" {
    seeded
    job backup error
    CRON_ERROR_NUDGE_TO=worker STUB_ROUTE=intake run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [ "$(cut -d' ' -f1 "$SENT")" = "worker" ]
    [ ! -e "$ROUTED" ]
}

@test "a new error is emitted through intake and recorded once" {
    seeded
    job backup error
    FAKE_EMIT_RC=0 run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    line='cron-error: backup exit=1 after 3s :: boom :: log /l'
    [ "$(cat "$EMITTED")" = "$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' --source cron-watch --kind cron-error --title "$line" --meta to=kendra)" ]
    [[ "$output" == *"sent to intake: $line"* ]]
    [ ! -e "$SENT" ]
    [ ! -e "$ROUTED" ]
    [ "$(jq -c . "$CRON_ERROR_NUDGE_STATE")" = '["backup"]' ]
    [ "$(wc -l <"$ROUTER_CALLS")" -eq 1 ]
}

@test "a new overrun is emitted through intake" {
    seeded
    wrapper slow
    running slow 3700 100
    FAKE_EMIT_RC=0 run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    line="cron-overrun: slow running 61m (previous run 100s) pid $WRAPPER_PID :: log /l"
    [ "$(cat "$EMITTED")" = "$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' --source cron-watch --kind cron-overrun --title "$line" --meta to=kendra)" ]
    [[ "$output" == *"sent to intake: $line"* ]]
    [ ! -e "$SENT" ]
    [ ! -e "$ROUTED" ]
    [ "$(jq length "$CRON_OVERRUN_NUDGE_STATE")" -eq 1 ]
}

@test "emitter failure falls back to the routed DM" {
    seeded
    job backup error
    FAKE_EMIT_RC=1 STUB_ROUTE=intake run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [ "$(cat "$SENT")" = 'intake cron-error: backup exit=1 after 3s :: boom :: log /l' ]
    [ "$(wc -l <"$EMITTED")" -eq 1 ]
    [ "$(wc -l <"$ROUTED")" -eq 1 ]
}

@test "failed emitter and DM leave the error untold" {
    seeded
    job backup error
    FAKE_EMIT_RC=1 FAKE_SND_FAIL=1 run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(jq -c . "$CRON_ERROR_NUDGE_STATE")" = '[]' ]
    [ "$(wc -l <"$EMITTED")" -eq 1 ]
    [ "$(wc -l <"$ROUTED")" -eq 1 ]
    [ ! -e "$ROUTER_CALLS" ]
}

@test "failed emitter and DM leave the overrun untold" {
    seeded
    wrapper slow
    running slow 3700 100
    FAKE_EMIT_RC=1 FAKE_SND_FAIL=1 run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(jq -c . "$CRON_OVERRUN_NUDGE_STATE")" = '[]' ]
    [ "$(wc -l <"$EMITTED")" -eq 1 ]
    [ "$(wc -l <"$ROUTED")" -eq 1 ]
}

@test "an explicit recipient bypasses intake even when emission would succeed" {
    seeded
    job backup error
    CRON_ERROR_NUDGE_TO=worker FAKE_EMIT_RC=0 run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [ "$(cat "$SENT")" = 'worker cron-error: backup exit=1 after 3s :: boom :: log /l' ]
    [ ! -e "$EMITTED" ]
    [ ! -e "$ROUTED" ]
}

@test "dry run delivers neither errors nor overruns" {
    seeded
    job backup error
    wrapper slow
    running slow 3700 100
    FAKE_EMIT_RC=0 run bash "$SCRIPT" --dry-run
    [ "$status" -eq 2 ]
    [[ "$output" == *'would deliver: cron-error: backup'* ]]
    [[ "$output" == *'would deliver: cron-overrun: slow'* ]]
    [ ! -e "$EMITTED" ]
    [ ! -e "$SENT" ]
    [ ! -e "$ROUTED" ]
    [ "$(jq -c . "$CRON_ERROR_NUDGE_STATE")" = '[]' ]
    [ "$(jq -c . "$CRON_OVERRUN_NUDGE_STATE")" = '[]' ]
    FAKE_EMIT_RC=0 run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [ "$(wc -l <"$EMITTED")" -eq 2 ]
}

@test "nothing new sends nothing and never asks the route" {
    seeded
    job backup no-hit 0
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e "$SENT" ]
    [ ! -e "$ROUTED" ]
}

@test "a job still in error is announced once" {
    seeded
    job backup error
    STUB_ROUTE=intake run bash "$SCRIPT"
    STUB_ROUTE=intake run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(wc -l <"$SENT")" -eq 1 ]
}

@test "a cold start seeds silently" {
    job backup error
    STUB_ROUTE=intake run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e "$SENT" ]
    [ "$(jq -c . "$CRON_ERROR_NUDGE_STATE")" = '["backup"]' ]
}

@test "a live run past its limit is announced once" {
    seeded
    wrapper slow
    running slow 3700 100
    STUB_ROUTE=intake run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [[ "$(cat "$SENT")" == "intake cron-overrun: slow running 61m (previous run 100s) pid $WRAPPER_PID :: log /l" ]]
    STUB_ROUTE=intake run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(wc -l <"$SENT")" -eq 1 ]
}

@test "a slow job within four times its previous duration is not an overrun" {
    seeded
    wrapper slow
    running slow 3700 1000
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e "$SENT" ]
}

@test "a job with its own floor is not an overrun below that floor" {
    seeded
    wrapper slow
    running slow 3700 100
    CRON_OVERRUN_JOB_MIN="other=60 slow=7200" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e "$SENT" ]
    [ "$(jq -c . "$CRON_OVERRUN_NUDGE_STATE")" = '[]' ]
}

@test "a job past its own floor is an overrun" {
    seeded
    wrapper slow
    running slow 7300 100
    CRON_OVERRUN_JOB_MIN="slow=7200" STUB_ROUTE=intake run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [[ "$(cat "$SENT")" == "intake cron-overrun: slow running 121m (previous run 100s)"* ]]
}

@test "the weekly R2R re-walk has a 6 h floor by default" {
    seeded
    wrapper __r2r_repo_periodic_resync
    running __r2r_repo_periodic_resync 3000 170
    unset CRON_OVERRUN_JOB_MIN
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e "$SENT" ]
    running __r2r_repo_periodic_resync 21700 170
    STUB_ROUTE=intake run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [[ "$(cat "$SENT")" == "intake cron-overrun: __r2r_repo_periodic_resync running 361m (previous run 170s)"* ]]
}

@test "a floor for another job leaves the default limit alone" {
    seeded
    wrapper slow
    running slow 3700 100
    CRON_OVERRUN_JOB_MIN="other=21600" run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [ "$(wc -l <"$SENT")" -eq 1 ]
}

@test "a running marker whose process is gone is not an overrun" {
    seeded
    running slow 3700 100 999999
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e "$SENT" ]
}

@test "the next run of the same job can overrun again" {
    seeded
    wrapper slow
    running slow 3700 100
    run bash "$SCRIPT"
    running slow 3800 100
    run bash "$SCRIPT"
    [ "$(wc -l <"$SENT")" -eq 2 ]
}

@test "a cold start seeds overruns silently" {
    echo '[]' >"$CRON_ERROR_NUDGE_STATE"
    wrapper slow
    running slow 3700 100
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e "$SENT" ]
    [ "$(jq length "$CRON_OVERRUN_NUDGE_STATE")" -eq 1 ]
}

@test "historical and malformed state files do not add jq scans or hide errors" {
    seeded
    job backup error
    python3 - "$CRON_STATE_DIR" <<'PY'
import json
import pathlib
import sys
root = pathlib.Path(sys.argv[1])
for number in range(300):
    (root / f'retired-{number}.json').write_text(json.dumps({'state': 'no-hit'}))
(root / 'broken.json').write_text('{')
(root / 'array.json').write_text('[]')
PY
    export JQ_CALLS="$BATS_TEST_TMPDIR/jq-calls"
    export REAL_JQ
    REAL_JQ=$(command -v jq)
    cat >"$BATS_TEST_TMPDIR/bin/jq" <<'S'
#!/usr/bin/env bash
printf 'x\n' >>"$JQ_CALLS"
exec "$REAL_JQ" "$@"
S
    chmod +x "$BATS_TEST_TMPDIR/bin/jq"
    run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [ "$(wc -l <"$SENT")" -eq 1 ]
    [ "$(wc -l <"$JQ_CALLS")" -lt 20 ]
    [[ "$(cat "$SENT")" == *"cron-error: backup "* ]]
}

@test "an error transition calls the router error case once with the job in the record" {
    seeded
    printf 'line1\nlast log line\n' >"$BATS_TEST_TMPDIR/job.log"
    printf '{"job":"backup","state":"error","exit_code":7,"duration_s":3,"message":"boom","log_path":"%s"}\n' \
        "$BATS_TEST_TMPDIR/job.log" >"$CRON_STATE_DIR/backup.json"
    STUB_ROUTE=intake run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [ "$(wc -l <"$ROUTER_CALLS")" -eq 1 ]
    [[ "$(cut -f1 "$ROUTER_CALLS")" == "error cron --error "* ]]
    [[ "$(cut -f1 "$ROUTER_CALLS")" == *"--record-json -" ]]
    rec=$(cut -f2 "$ROUTER_CALLS")
    [ "$(jq -r .job <<<"$rec")" = backup ]
    [ "$(jq -r .state <<<"$rec")" = error ]
    [ "$(jq -r .exit_code <<<"$rec")" = 7 ]
    [ "$(jq -r .duration_s <<<"$rec")" = 3 ]
    [[ "$(jq -r .log_tail <<<"$rec")" == *"last log line"* ]]
}

@test "the DM is the same with the router present" {
    seeded
    job backup error
    STUB_ROUTE=intake run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [ "$(cat "$SENT")" = "intake cron-error: backup exit=1 after 3s :: boom :: log /l" ]
}

@test "a failing router does not change the DM or the exit status" {
    seeded
    job backup error
    FAKE_ROUTER_MODE=fail STUB_ROUTE=intake run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [ "$(cat "$SENT")" = "intake cron-error: backup exit=1 after 3s :: boom :: log /l" ]
    [ "$(wc -l <"$ROUTER_CALLS")" -eq 1 ]
}

@test "a hanging router is time-boxed and the DM still goes out" {
    seeded
    job backup error
    start=$SECONDS
    CRON_ROUTER_TIMEOUT_S=1 FAKE_ROUTER_MODE=hang STUB_ROUTE=intake run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [ $((SECONDS - start)) -lt 10 ]
    [ "$(cat "$SENT")" = "intake cron-error: backup exit=1 after 3s :: boom :: log /l" ]
}

@test "a missing router does not change the DM" {
    seeded
    job backup error
    CRON_ROUTER_BIN="$BATS_TEST_TMPDIR/nope" STUB_ROUTE=intake run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [ "$(cat "$SENT")" = "intake cron-error: backup exit=1 after 3s :: boom :: log /l" ]
}

@test "no router call without an error transition" {
    seeded
    job backup no-hit 0
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e "$ROUTER_CALLS" ]
}

@test "no router call on a cold start, on a repeat, or on a dry run" {
    job backup error
    run bash "$SCRIPT"
    [ ! -e "$ROUTER_CALLS" ]
    seeded
    run bash "$SCRIPT" --dry-run
    [ ! -e "$ROUTER_CALLS" ]
    seeded
    STUB_ROUTE=intake run bash "$SCRIPT"
    run bash "$SCRIPT"
    [ "$(wc -l <"$ROUTER_CALLS")" -eq 1 ]
}

@test "a transient first failure is graced without a send or router call" {
    seeded
    ts=$(date +%s)
    transient_job __github_notifications "$ts"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"graced __github_notifications exit=1 ts=$ts: single transient failure"* ]]
    [[ "$output" == *"overruns=0 graced=1"* ]]
    [ "$(jq -r '.__github_notifications' "$CRON_ERROR_GRACE_STATE")" = "$ts" ]
    [ "$(jq -c . "$CRON_ERROR_NUDGE_STATE")" = '[]' ]
    [ ! -e "$SENT" ]
    [ ! -e "$ROUTER_CALLS" ]
    [ ! -e "$ROUTED" ]
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"graced=0"* ]]
    [ ! -e "$SENT" ]
}

@test "recovery clears grace without a send" {
    seeded
    transient_job __linear_feed "$(date +%s)"
    run bash "$SCRIPT"
    job __linear_feed no-hit 0
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"grace cleared __linear_feed"* ]]
    [ "$(jq -c . "$CRON_ERROR_GRACE_STATE")" = '{}' ]
    [ ! -e "$SENT" ]
    [ ! -e "$ROUTER_CALLS" ]
}

@test "a newer consecutive failure is announced and removed from grace" {
    seeded
    ts=$(date +%s)
    transient_job __github_notifications "$ts"
    run bash "$SCRIPT"
    transient_job __github_notifications "$((ts + 1))"
    run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [ "$(wc -l <"$SENT")" -eq 1 ]
    [ "$(wc -l <"$ROUTER_CALLS")" -eq 1 ]
    [ "$(jq -c . "$CRON_ERROR_GRACE_STATE")" = '{}' ]
    [ "$(jq -c . "$CRON_ERROR_NUDGE_STATE")" = '["__github_notifications"]' ]
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(wc -l <"$SENT")" -eq 1 ]
}

@test "a stale failure with the same timestamp is announced" {
    seeded
    ts=$(($(date +%s) - 100))
    transient_job __github_notifications "$ts"
    CRON_ERROR_GRACE_MAX_S=200 run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    CRON_ERROR_GRACE_MAX_S=10 run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [ "$(wc -l <"$SENT")" -eq 1 ]
    [ "$(jq -c . "$CRON_ERROR_GRACE_STATE")" = '{}' ]
}

@test "a job outside the allowlist is announced immediately" {
    seeded
    transient_job backup "$(date +%s)"
    run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [ "$(wc -l <"$SENT")" -eq 1 ]
    [ ! -e "$CRON_ERROR_GRACE_STATE" ]
}

@test "an ERROR line prevents grace" {
    seeded
    transient_job __linear_feed "$(date +%s)"
    printf 'ERROR: another failure\n' >>"$BATS_TEST_TMPDIR/__linear_feed.log"
    run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [ "$(wc -l <"$SENT")" -eq 1 ]
}

@test "exit 2 prevents grace" {
    seeded
    transient_job __linear_feed "$(date +%s)" 2
    run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [ "$(wc -l <"$SENT")" -eq 1 ]
}

@test "a matching error on cold start is seeded without grace" {
    transient_job __github_notifications "$(date +%s)"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e "$SENT" ]
    [ ! -e "$CRON_ERROR_GRACE_STATE" ]
    [ "$(jq -c . "$CRON_ERROR_NUDGE_STATE")" = '["__github_notifications"]' ]
}

@test "dry run reports grace without writing it" {
    seeded
    transient_job __github_notifications "$(date +%s)"
    run bash "$SCRIPT" --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"would grace __github_notifications"* ]]
    [ ! -e "$CRON_ERROR_GRACE_STATE" ]
    [ ! -e "$SENT" ]
    [ "$(jq -c . "$CRON_ERROR_NUDGE_STATE")" = '[]' ]
}

@test "dry run of a repeated failure preserves grace for live delivery" {
    seeded
    ts=$(date +%s)
    transient_job __github_notifications "$ts"
    run bash "$SCRIPT"
    transient_job __github_notifications "$((ts + 1))"
    run bash "$SCRIPT" --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"would deliver:"* ]]
    [ "$(jq -r '.__github_notifications' "$CRON_ERROR_GRACE_STATE")" = "$ts" ]
    [ "$(jq -c . "$CRON_ERROR_NUDGE_STATE")" = '[]' ]
    run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [ "$(wc -l <"$SENT")" -eq 1 ]
}

@test "grace checks only the last 20 log lines and honors custom settings" {
    seeded
    transient_job custom "$(date +%s)"
    { printf 'ERROR: old failure\n'; for _ in {1..20}; do printf 'temporary custom failure\n'; done; } >"$BATS_TEST_TMPDIR/custom.log"
    CRON_ERROR_GRACE_JOBS=custom CRON_ERROR_GRACE_RE='temporary custom failure' run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(jq 'has("custom")' "$CRON_ERROR_GRACE_STATE")" = true ]
    [ ! -e "$SENT" ]
}

@test "a different error without a transient signature is announced" {
    seeded
    transient_job __github_notifications "$(date +%s)"
    printf 'connection refused\n' >"$BATS_TEST_TMPDIR/__github_notifications.log"
    run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [ "$(wc -l <"$SENT")" -eq 1 ]
}

@test "a failed delivery after grace is retried on the next tick" {
    seeded
    ts=$(date +%s)
    transient_job __github_notifications "$ts"
    run bash "$SCRIPT"
    transient_job __github_notifications "$((ts + 1))"
    FAKE_SND_FAIL=1 run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(jq -r '.__github_notifications' "$CRON_ERROR_GRACE_STATE")" = "$ts" ]
    [ "$(jq -c . "$CRON_ERROR_NUDGE_STATE")" = '[]' ]
    run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [ "$(wc -l <"$SENT")" -eq 1 ]
    [ "$(jq -c . "$CRON_ERROR_GRACE_STATE")" = '{}' ]
}

@test "dry run recovery leaves existing grace state unchanged" {
    seeded
    transient_job __linear_feed "$(date +%s)"
    run bash "$SCRIPT"
    before=$(cat "$CRON_ERROR_GRACE_STATE")
    job __linear_feed no-hit 0
    run bash "$SCRIPT" --dry-run
    [ "$status" -eq 0 ]
    [ "$(cat "$CRON_ERROR_GRACE_STATE")" = "$before" ]
    run bash "$SCRIPT"
    [ "$(jq -c . "$CRON_ERROR_GRACE_STATE")" = '{}' ]
}

@test "counts status files written in the last 8 days, including zero and an unset count path" {
    export CRON_COUNT_FILE="$BATS_TEST_TMPDIR/count"
    seeded
    job alpha no-hit 0
    job beta no-hit 0
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(cat "$CRON_COUNT_FILE")" = 2 ]
    touch -d '9 days ago' "$CRON_STATE_DIR/beta.json"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(cat "$CRON_COUNT_FILE")" = 1 ]
    rm "$CRON_STATE_DIR/alpha.json" "$CRON_STATE_DIR/beta.json"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(cat "$CRON_COUNT_FILE")" = 0 ]
    rm "$CRON_COUNT_FILE"
    unset CRON_COUNT_FILE
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e "$BATS_TEST_TMPDIR/count" ]
}

@test "a failed run does not report a count" {
    export CRON_COUNT_FILE="$BATS_TEST_TMPDIR/count"
    seeded
    job alpha error 1
    FAKE_SND_FAIL=1 run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [ ! -e "$CRON_COUNT_FILE" ]
}

@test "timer stuck is emitted once, rearmed after recovery and relapse" {
    seeded
    timer_job stopped
    FAKE_EMIT_RC=0 run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [[ "$(cat "$EMITTED")" == *'--kind'$'\t''timer-stuck'$'\t''--title'$'\t''timer-stuck: backup.timer: timer is inactive; find why it stopped firing'* ]]
    FAKE_EMIT_RC=0 run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(wc -l <"$EMITTED")" -eq 1 ]
    timer_job ok
    FAKE_EMIT_RC=0 run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(jq -c . "$CRON_TIMER_NUDGE_STATE")" = '[]' ]
    timer_job overdue
    FAKE_EMIT_RC=0 run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [ "$(wc -l <"$EMITTED")" -eq 2 ]
}

@test "timer cold start seeds silently" {
    timer_job stopped
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e "$EMITTED" ]
    [ "$(jq -c . "$CRON_TIMER_NUDGE_STATE")" = '["backup.timer"]' ]
}

@test "timer failure still delivers other errors" {
    seeded
    job backup error
    TIMER_FAIL=1 FAKE_EMIT_RC=0 run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *'timer check failed: systemd unavailable'* ]]
    [[ "$output" != *'second line'* ]]
    [[ "$(cat "$EMITTED")" == *'cron-error: backup'* ]]
}

@test "timer dry run does not write state" {
    seeded
    timer_job stopped
    run bash "$SCRIPT" --dry-run
    [ "$status" -eq 2 ]
    [[ "$output" == *'would deliver: timer-stuck: backup.timer:'* ]]
    [ "$(jq -c . "$CRON_TIMER_NUDGE_STATE")" = '[]' ]
    rm "$CRON_TIMER_NUDGE_STATE"
    run bash "$SCRIPT" --dry-run
    [ "$status" -eq 0 ]
    [ ! -e "$CRON_TIMER_NUDGE_STATE" ]
}

@test "failed timer delivery is retried" {
    seeded
    timer_job overdue
    FAKE_EMIT_RC=1 FAKE_SND_FAIL=1 run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(jq -c . "$CRON_TIMER_NUDGE_STATE")" = '[]' ]
    FAKE_EMIT_RC=0 run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [ "$(jq -c . "$CRON_TIMER_NUDGE_STATE")" = '["backup.timer"]' ]
}

@test "invalid timer output fails without clearing state" {
    seeded
    printf '["backup.timer"]\n' >"$CRON_TIMER_NUDGE_STATE"
    printf '{}\n' >"$TIMER_DOCUMENT"
    run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *'timer check failed: invalid JSON document'* ]]
    [ "$(jq -c . "$CRON_TIMER_NUDGE_STATE")" = '["backup.timer"]' ]
}

# lost_timer <verdict>: a timer that lost its boot trigger. A fake systemctl
# records its argv; with HEAL_TAKES=1 it rewrites the document to a healed timer.
lost_timer() {
    jq -n --arg verdict "$1" '{timers:{"metrics.timer":{verdict:$verdict,detail:"no trigger for 11m against a 5m cadence; lost its boot trigger, no next elapse",service:"metrics.service",lost:true}}}' >"$TIMER_DOCUMENT"
    export CRON_SYSTEMCTL_BIN="$BATS_TEST_TMPDIR/bin/systemctl" CRON_TIMER_HEAL_SETTLE_S=0
    SYSTEMCTL_CALLS="$BATS_TEST_TMPDIR/systemctl_calls"
    export SYSTEMCTL_CALLS
    cat >"$CRON_SYSTEMCTL_BIN" <<'S'
#!/usr/bin/env bash
echo "$*" >>"$SYSTEMCTL_CALLS"
[ "${HEAL_FAIL:-0}" != 1 ] || exit 5
[ "${HEAL_TAKES:-0}" != 1 ] || jq -n '{timers:{"metrics.timer":{verdict:"ok",detail:"last ran 0s ago",service:"metrics.service"}}}' >"$TIMER_DOCUMENT"
S
    chmod +x "$CRON_SYSTEMCTL_BIN"
}

@test "lost timer is healed by starting its service, nothing announced" {
    seeded
    lost_timer overdue
    HEAL_TAKES=1 FAKE_EMIT_RC=0 run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [ "$(cat "$SYSTEMCTL_CALLS")" = '--user start --no-block metrics.service' ]
    [[ "$output" == *'healed: metrics.timer lost its boot trigger, started metrics.service'* ]]
    [[ "$output" == *'timers=0 healed=1'* ]]
    [ ! -e "$EMITTED" ]
    [ "$(jq -c . "$CRON_TIMER_NUDGE_STATE")" = '[]' ]
}

@test "lost timer the heal does not fix is announced with its cause" {
    seeded
    lost_timer overdue
    FAKE_EMIT_RC=0 run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [[ "$(cat "$EMITTED")" == *'timer-stuck: metrics.timer: no trigger for 11m against a 5m cadence; lost its boot trigger, no next elapse; find why'* ]]
    [ "$(jq -c . "$CRON_TIMER_NUDGE_STATE")" = '["metrics.timer"]' ]
}

@test "failed heal start is logged and the overdue timer announced" {
    seeded
    lost_timer overdue
    HEAL_FAIL=1 FAKE_EMIT_RC=0 run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [[ "$output" == *'ERROR: heal failed: metrics.timer, could not start metrics.service'* ]]
    [[ "$output" == *'healed=0'* ]]
    [[ "$(cat "$EMITTED")" == *'timer-stuck: metrics.timer:'* ]]
}

@test "lost timer not yet overdue is healed quietly; dry run starts nothing" {
    seeded
    lost_timer ok
    run bash "$SCRIPT" --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *'would heal: metrics.timer lost its boot trigger, start metrics.service'* ]]
    [ ! -e "$SYSTEMCTL_CALLS" ]
    HEAL_TAKES=1 run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [ "$(wc -l <"$SYSTEMCTL_CALLS")" -eq 1 ]
    [ ! -e "$EMITTED" ]
}
