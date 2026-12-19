#!/usr/bin/env bats
# Tests for scripts/__sweep_stale_cronjobs.sh against a scratch state dir.

SCRIPT="${BATS_TEST_DIRNAME}/../../scripts/__sweep_stale_cronjobs.sh"

setup() {
	export HOME="$BATS_TEST_TMPDIR/home"
	export CRON_STATE_DIR="$BATS_TEST_TMPDIR/cron"
	mkdir -p "$HOME" "$CRON_STATE_DIR"
}

# job_state <job> <age in days>: a finished job's state file and log.
job_state() {
	printf '{"job":"%s","ts":1,"state":"no-hit","exit_code":0}\n' "$1" >"$CRON_STATE_DIR/$1.json"
	echo log >"$CRON_STATE_DIR/$1.log"
	touch -d "-$2 days" "$CRON_STATE_DIR/$1.json" "$CRON_STATE_DIR/$1.log"
}

@test "files of packets untouched for over 14 days go, live packets and other jobs stay" {
	job_state remind-aaaa1111 20
	job_state remind-bbbb2222 3
	job_state __backup_drill 20
	run bash "$SCRIPT"
	[ "$status" -eq 0 ]
	[[ "$output" == *"SUMMARY: healed=0 stale running marker(s) pruned=2 retired packet file(s)"* ]]
	[ ! -e "$CRON_STATE_DIR/remind-aaaa1111.json" ]
	[ ! -e "$CRON_STATE_DIR/remind-aaaa1111.log" ]
	[ -e "$CRON_STATE_DIR/remind-bbbb2222.json" ]
	[ -e "$CRON_STATE_DIR/__backup_drill.json" ]
}

@test "a marker left by a dead run is healed and counted" {
	printf '{"job":"dead","ts":1,"state":"running","pid":999999999}\n' >"$CRON_STATE_DIR/dead.json"
	run bash "$SCRIPT"
	[ "$status" -eq 0 ]
	[[ "$output" == *"SUMMARY: healed=1 stale running marker(s) pruned=0 retired packet file(s)"* ]]
	[ "$(jq -r .state "$CRON_STATE_DIR/dead.json")" = interrupted ]
}
