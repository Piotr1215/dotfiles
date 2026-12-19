#!/usr/bin/env bats
# Tests for scripts/__cron_at_work.sh, alone and inside the real cron wrapper.

SCRIPTS="${BATS_TEST_DIRNAME}/../../scripts"

setup() {
	export HOME="$BATS_TEST_TMPDIR/home"
	export CRON_STATE_DIR="$BATS_TEST_TMPDIR/cron" CRON_EVERY_STAMP_DIR="$BATS_TEST_TMPDIR/stamps"
	export AWAY_BIN="$BATS_TEST_TMPDIR/away" RAN="$BATS_TEST_TMPDIR/ran"
	unset CRON_PACED CRON_NEEDS CRON_LOCK
	mkdir -p "$HOME" "$CRON_STATE_DIR"
}

# away_says <exit code> [reason]: a stub for __kendra_fn.py away.
away_says() {
	printf '#!/bin/sh\n[ "$1" = away ] || exit 9\necho "%s"\nexit %s\n' "$2" "$1" >"$AWAY_BIN"
	chmod +x "$AWAY_BIN"
}

@test "away: the job does not start, reads as skipped, and its stamp stays" {
	away_says 0 "ufp home"
	run "$SCRIPTS/__cron_every.sh" s 86400 -- "$SCRIPTS/__cron_run.sh" j -- "$SCRIPTS/__cron_at_work.sh" touch "$RAN"
	[ "$status" -eq 75 ]
	[ ! -e "$RAN" ]
	[ ! -e "$CRON_EVERY_STAMP_DIR/s" ]
	[ "$(jq -r .state "$CRON_STATE_DIR/j.json")" = skipped ]
	[ "$(jq -r .message "$CRON_STATE_DIR/j.json")" = "away (ufp home): runs again once ufp and pto-mode are at work" ]
}

@test "at work: the job runs with its arguments and its exit code passes through" {
	away_says 1
	run "$SCRIPTS/__cron_at_work.sh" sh -c 'echo "$1" >"$RAN"; exit 2' _ "two words"
	[ "$status" -eq 2 ]
	[ "$(cat "$RAN")" = "two words" ]
}

@test "a broken away check does not stop the job" {
	export AWAY_BIN="$BATS_TEST_TMPDIR/missing"
	run "$SCRIPTS/__cron_at_work.sh" touch "$RAN"
	[ "$status" -eq 0 ]
	[ -e "$RAN" ]
}
