#!/usr/bin/env bats

# __backup_watchdog.sh is the dead-man's switch for the nightly backup. Its alert
# paths must exit 2 with the reason on stdout: the cron wrapper records exit 2 as
# a hit and lifts the last stdout line onto the dashboard. They used to exit 0
# with no output, so a 62h-old stamp painted green on 09-13 and 09-14 (#181).

setup() {
  WATCHDOG="${BATS_TEST_DIRNAME}/../../scripts/__backup_watchdog.sh"
  CRON_RUN="${BATS_TEST_DIRNAME}/../../scripts/__cron_run.sh"
  WORK="$(mktemp -d)"
  CALLS="${WORK}/alert-calls"

  export BACKUP_SUCCESS_STAMP="${WORK}/backup-last-success"
  export BACKUP_HOLD_FILE="${WORK}/backup-hold"
  export CRON_STATE_DIR="${WORK}/state"
  export BACKUP_NET_PLACE=/bin/true
  # The cron wrapper expands Taskwarrior recurrence first (cac3271); the real
  # task binary hung for 33 min in the test cage on 14 Dec, so it is a no-op here.
  export TASKWARRIOR_BIN=/bin/true
  unset MAX_AGE_HOURS

  # Stand-ins for the alert channels, so a test never mails or pops up anything.
  mkdir -p "${WORK}/bin"
  cat >"${WORK}/bin/msmtp" <<EOF
#!/usr/bin/env bash
cat >/dev/null
echo msmtp >>"${CALLS}"
EOF
  cat >"${WORK}/bin/notify-send" <<EOF
#!/usr/bin/env bash
echo notify-send >>"${CALLS}"
EOF
  printf '#!/bin/sh\n[ ! -e "%s/nas-gone" ]\n' "$WORK" >"${WORK}/bin/mountpoint"
  chmod +x "${WORK}/bin/"*
  export PATH="${WORK}/bin:${PATH}"
  mkdir -p "$CRON_STATE_DIR"
  synced_hours_ago 0
}

synced_hours_ago() {
  printf '[%s] [INFO] run end: exit=0 state=no-hit duration=1s count=none\n' \
    "$(date -d "$1 hours ago" '+%F %T')" >"$CRON_STATE_DIR/__task_sync.log"
}

teardown() {
  rm -rf "$WORK"
}

stamp_hours_ago() {
  echo $(($(date +%s) - $1 * 3600)) >"$BACKUP_SUCCESS_STAMP"
}

@test "a fresh stamp exits 0 with an OK line and sends no alert" {
  stamp_hours_ago 0

  run "$WATCHDOG"

  [ "$status" -eq 0 ]
  [ "$output" = "OK: last successful backup 0h ago, task list synced 0h ago" ]
  [ ! -e "$CALLS" ]
}

@test "away from the home LAN an old backup is no alert" {
  echo 0 >"$BACKUP_SUCCESS_STAMP"
  BACKUP_NET_PLACE=/bin/false PATH="${WORK}/bin:$PATH" run bash "$WATCHDOG"
  [ "$status" -eq 0 ]
  [ ! -e "$CALLS" ]
}

@test "a missing stamp exits 2, says why on stdout, and alerts both channels" {
  run "$WATCHDOG"

  [ "$status" -eq 2 ]
  [[ "$output" == "ALERT: No successful backup on record"* ]]
  grep -qx msmtp "$CALLS"
  grep -qx notify-send "$CALLS"
}

@test "a stamp past the threshold exits 2 and names its age" {
  stamp_hours_ago 30

  run "$WATCHDOG"

  [ "$status" -eq 2 ]
  [[ "$output" == "ALERT: Last successful backup was 30h ago (threshold 25h)"* ]]
  grep -qx msmtp "$CALLS"
}

@test "MAX_AGE_HOURS moves the threshold" {
  stamp_hours_ago 30

  MAX_AGE_HOURS=48 run "$WATCHDOG"

  [ "$status" -eq 0 ]
  [ "$output" = "OK: last successful backup 30h ago, task list synced 0h ago" ]
  [ ! -e "$CALLS" ]
}

@test "through the cron wrapper a stale stamp is recorded as a hit with the alert as its message" {
  stamp_hours_ago 62

  run "$CRON_RUN" backup-watchdog-test -- "$WATCHDOG"

  state="${CRON_STATE_DIR}/backup-watchdog-test.json"
  [ "$(jq -r .state "$state")" = "hit" ]
  [ "$(jq -r .exit_code "$state")" = "2" ]
  [[ "$(jq -r .message "$state")" == *"ALERT: Last successful backup was 62h ago"* ]]
}

@test "through the cron wrapper a fresh stamp is recorded as no-hit" {
  stamp_hours_ago 1

  run "$CRON_RUN" backup-watchdog-test -- "$WATCHDOG"

  state="${CRON_STATE_DIR}/backup-watchdog-test.json"
  [ "$(jq -r .state "$state")" = "no-hit" ]
  [[ "$(jq -r .message "$state")" == *"OK: last successful backup 1h ago"* ]]
}

@test "a hold left in place pages every morning, even with a fresh stamp" {
  stamp_hours_ago 0
  echo "restore in progress" >"$BACKUP_HOLD_FILE"

  run "$WATCHDOG"

  [ "$status" -eq 2 ]
  [[ "$output" == "ALERT: Backup hold in place since "*"restore in progress"*"rm $BACKUP_HOLD_FILE" ]]
  grep -q notify-send "$CALLS"
}

@test "a NAS gone on a short trip is quiet, one gone for three days alerts" {
  touch "$WORK/nas-gone"
  stamp_hours_ago 50
  run "$WATCHDOG"
  [ "$status" -eq 0 ]
  [ ! -e "$CALLS" ]
  stamp_hours_ago 73
  run "$WATCHDOG"
  [ "$status" -eq 2 ]
  [[ "$output" == "ALERT: Last successful backup was 73h ago"* ]]
}

@test "a task list that stopped syncing alerts, also right after the log rotated" {
  stamp_hours_ago 1
  synced_hours_ago 30
  run "$WATCHDOG"
  [ "$status" -eq 2 ]
  [[ "$output" == "ALERT: The task list last reached the sync server"* ]]
  synced_hours_ago 2
  mv "$CRON_STATE_DIR/__task_sync.log" "$CRON_STATE_DIR/__task_sync.log.1"
  run "$WATCHDOG"
  [ "$status" -eq 0 ]
  rm "$CRON_STATE_DIR/__task_sync.log.1"
  run "$WATCHDOG"
  [ "$status" -eq 2 ]
  [[ "$output" == *"never, as far as the log shows"* ]]
}
