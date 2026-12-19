#!/usr/bin/env bats
# Tests for scripts/__cron_at_work.sh, alone and inside the real cron wrapper.

SCRIPTS="${BATS_TEST_DIRNAME}/../../scripts"
PAUSED="away (ufp home): runs again at ufp work"

setup() {
	export HOME="$BATS_TEST_TMPDIR/home"
	export CRON_STATE_DIR="$BATS_TEST_TMPDIR/cron" CRON_EVERY_STAMP_DIR="$BATS_TEST_TMPDIR/stamps"
	export KENDRA_FN_TIMEOFF_FLAG="$BATS_TEST_TMPDIR/timeoff_mode" RAN="$BATS_TEST_TMPDIR/ran"
	unset CRON_PACED CRON_NEEDS CRON_LOCK
	mkdir -p "$HOME" "$CRON_STATE_DIR"
}

state() { jq -r ".$1" "$CRON_STATE_DIR/j.json"; }
tick() { run "$SCRIPTS/__cron_run.sh" j -- "$SCRIPTS/__cron_at_work.sh" touch "$RAN"; }

@test "away: the job does not start, reads as skipped, and its stamp stays" {
	touch "$KENDRA_FN_TIMEOFF_FLAG"
	run "$SCRIPTS/__cron_every.sh" s 86400 -- "$SCRIPTS/__cron_run.sh" j -- "$SCRIPTS/__cron_at_work.sh" touch "$RAN"
	[ "$status" -eq 75 ]
	[ ! -e "$RAN" ]
	[ ! -e "$CRON_EVERY_STAMP_DIR/s" ]
	[ "$(state state)" = skipped ]
	[ "$(state message)" = "$PAUSED" ]
	[ "$(state exit_code)" = 75 ]
}

@test "away: the gate alone skips too" {
	touch "$KENDRA_FN_TIMEOFF_FLAG"
	run "$SCRIPTS/__cron_at_work.sh" touch "$RAN"
	[ "$status" -eq 75 ]
	[ "$output" = "$PAUSED" ]
	[ ! -e "$RAN" ]
}

@test "away: a tick starts neither the pacer nor the probes, and only the first one writes" {
	touch "$KENDRA_FN_TIMEOFF_FLAG"
	mkdir "$BATS_TEST_TMPDIR/bin"
	for c in python3 jq timeout flock; do
		printf '#!/bin/sh\necho %s >>"%s/calls"\nexit 1\n' "$c" "$BATS_TEST_TMPDIR" >"$BATS_TEST_TMPDIR/bin/$c"
	done
	chmod +x "$BATS_TEST_TMPDIR/bin/"*
	for _ in 1 2 3; do
		PATH="$BATS_TEST_TMPDIR/bin:$PATH" CRON_PACED=1 CRON_LOCK=nas CRON_NEEDS=tcp:127.0.0.1:1 tick
		[ "$status" -eq 75 ]
	done
	[ ! -e "$BATS_TEST_TMPDIR/calls" ]
	[ "$(wc -l <"$CRON_STATE_DIR/j.log")" -eq 1 ]
}

@test "away: a failure from before the pause stays on record" {
	touch "$KENDRA_FN_TIMEOFF_FLAG"
	echo '{"job": "j", "state": "error", "message": "broke"}' >"$CRON_STATE_DIR/j.json"
	tick
	[ "$status" -eq 75 ]
	[ "$(state message)" = broke ]
}

@test "away: a live run keeps its marker, a dead one is replaced" {
	touch "$KENDRA_FN_TIMEOFF_FLAG"
	echo "{\"job\": \"j\", \"state\": \"running\", \"pid\": $$}" >"$CRON_STATE_DIR/j.json"
	tick
	[ "$(state state)" = running ]
	echo '{"job": "j", "state": "running", "pid": 99999999}' >"$CRON_STATE_DIR/j.json"
	tick
	[ "$(state state)" = skipped ]
}

@test "back at work: the next tick runs the job" {
	touch "$KENDRA_FN_TIMEOFF_FLAG"
	tick
	rm "$KENDRA_FN_TIMEOFF_FLAG"
	tick
	[ "$status" -eq 0 ]
	[ -e "$RAN" ]
	[ "$(state state)" = no-hit ]
}

@test "away: a job without the gate still runs" {
	touch "$KENDRA_FN_TIMEOFF_FLAG"
	run "$SCRIPTS/__cron_run.sh" j -- touch "$RAN"
	[ "$status" -eq 0 ]
	[ -e "$RAN" ]
}

@test "at work: the job runs with its arguments and its exit code passes through" {
	run "$SCRIPTS/__cron_at_work.sh" sh -c 'echo "$1" >"$RAN"; exit 2' _ "two words"
	[ "$status" -eq 2 ]
	[ "$(cat "$RAN")" = "two words" ]
}
