#!/usr/bin/env bats

# __system_backup_rsync.sh must refuse to run when the NAS is not mounted, and off
# LAN it must send rsync over ssh to the nomad relay instead of the slow NFS path.
# The preflight used `findmnt -T`, which resolves any path to the mount that
# contains it: an unmounted /mnt/nas-backup answered with / and passed (#181).

setup() {
  SCRIPT="${BATS_TEST_DIRNAME}/../../scripts/__system_backup_rsync.sh"
  WORK="$(mktemp -d)"
  CALLS="${WORK}/rsync-calls"

  # sudo runs the command unprivileged. rsync records each call and prints the
  # stats lines the retry loop reads back; the transport preflight (-n -d) exits
  # with $RSYNC_PREFLIGHT_RC so a test can play the relay not answering.
  mkdir -p "${WORK}/bin"
  cat >"${WORK}/bin/sudo" <<'EOF'
#!/usr/bin/env bash
[ "$1" = -n ] && shift
exec "$@"
EOF
  cat >"${WORK}/bin/rsync" <<EOF
#!/usr/bin/env bash
echo "rsync \$*" >>"${CALLS}"
case " \$* " in
  *" -n -d "*) exit "\${RSYNC_PREFLIGHT_RC:-0}" ;;
esac
# Go silent the way one large file in flight does: no output until it lands.
sleep "\${RSYNC_SILENT_SECONDS:-0}"
echo "Number of files: \${RSYNC_FILES_LINE:-33,876 (reg: 28,939, dir: 4,937)}"
echo "Number of regular files transferred: 0"
echo "Total transferred file size: 0 bytes"
if [ "\${RSYNC_FAIL_FIRST:-0}" -eq 1 ] && [ "\$(grep -c 'rsync -a' "${CALLS}" 2>/dev/null || true)" -eq 1 ]; then exit 12; fi
exit "\${RSYNC_RUN_RC:-0}"
EOF
  chmod +x "${WORK}/bin/sudo" "${WORK}/bin/rsync"
  export PATH="${WORK}/bin:${PATH}"

  export SYSTEM_BACKUP_PREFLIGHT_TIMEOUT=5
  export SYSTEM_BACKUP_RELAY_TARGET="relay.test:system-backup"
  export SYSTEM_BACKUP_RELAY_SSH="ssh-stub"
  # Off LAN unless a test calls on_lan: nothing listens on port 1.
  export SYSTEM_BACKUP_LAN_PROBE="127.0.0.1/1"
}

teardown() {
  [ -z "${LISTENER_PID:-}" ] || kill "$LISTENER_PID" 2>/dev/null || true
  [ -z "${SHM_DEST:-}" ] || rm -rf "$SHM_DEST"
  rm -rf "$WORK"
}

# on_lan: listen on a local port and point the LAN probe at it.
on_lan() {
  python3 -c 'import socket,time; s=socket.socket(); s.bind(("127.0.0.1",0)); s.listen(8); print(s.getsockname()[1], flush=True); time.sleep(120)' >"${WORK}/port" 3>&- &
  LISTENER_PID=$!
  for _ in $(seq 50); do [ -s "${WORK}/port" ] && break; sleep 0.1; done
  export SYSTEM_BACKUP_LAN_PROBE="127.0.0.1/$(cat "${WORK}/port")"
}

@test "on LAN a directory that is not a mount point fails preflight and never reaches rsync" {
  on_lan
  mkdir -p "${WORK}/nas"

  SYSTEM_BACKUP_MOUNT="${WORK}/nas" SYSTEM_BACKUP_DEST="${WORK}/nas/system-backup" run "$SCRIPT"

  [ "$status" -eq 1 ]
  [[ "$output" == *"transport: on LAN"* ]]
  [[ "$output" == *"preflight: ${WORK}/nas is not a mount point"* ]]
  [ ! -e "$CALLS" ]
  [ ! -e "${WORK}/nas/system-backup" ]
}

@test "on LAN a writable mount point passes preflight and rsync writes to the local destination" {
  on_lan
  SHM_DEST="$(mktemp -d /dev/shm/system-backup-test.XXXXXX)"

  SYSTEM_BACKUP_MOUNT=/dev/shm SYSTEM_BACKUP_DEST="$SHM_DEST" run "$SCRIPT"

  [ "$status" -eq 0 ]
  [[ "$output" == *"preflight: /dev/shm is writable"* ]]
  [[ "$output" == *"SUMMARY: backup complete"* ]]
  [ "$(wc -l <"$CALLS")" -eq 1 ]
  grep -q -- "--chmod=D-t .* / ${SHM_DEST}\$" "$CALLS"
  [ "$(grep -c -- "-e ssh-stub" "$CALLS")" -eq 0 ]
}

@test "off LAN with the relay answering, rsync goes over ssh to the relay and skips the NFS preflight" {
  mkdir -p "${WORK}/nas"

  SYSTEM_BACKUP_MOUNT="${WORK}/nas" SYSTEM_BACKUP_DEST="${WORK}/nas/system-backup" run "$SCRIPT"

  [ "$status" -eq 0 ]
  [[ "$output" == *"transport: off LAN, rsync goes over ssh to the nomad relay"* ]]
  [[ "$output" != *"preflight:"* ]]
  [[ "$output" == *"SUMMARY: backup complete"* ]]
  grep -q -- "-n -d .* relay.test:system-backup/\$" "$CALLS"
  grep -q -- "--chmod=D-t .* -e ssh-stub / relay.test:system-backup\$" "$CALLS"
  [ ! -e "${WORK}/nas/system-backup" ]
}

@test "off LAN with the relay not answering, it falls back to the NFS path and its preflight" {
  mkdir -p "${WORK}/nas"

  RSYNC_PREFLIGHT_RC=12 SYSTEM_BACKUP_MOUNT="${WORK}/nas" SYSTEM_BACKUP_DEST="${WORK}/nas/system-backup" run "$SCRIPT"

  [ "$status" -eq 1 ]
  [[ "$output" == *"transport: off LAN and the nomad relay did not answer (rsync exit 12)"* ]]
  [[ "$output" == *"preflight: ${WORK}/nas is not a mount point"* ]]
  [ "$(wc -l <"$CALLS")" -eq 1 ]
}

# The jam watchdog kills an rsync that prints nothing for JAM_SECONDS, which is
# how a writer wedged on the NAS mount shows itself. Over ssh the same silence is
# one large file in flight: on 2026-09-26 it killed a 242M plocate.db transfer
# three times running and failed the run having moved nothing.
@test "on LAN the jam watchdog still trips when rsync goes silent" {
  on_lan
  SHM_DEST="$(mktemp -d /dev/shm/system-backup-test.XXXXXX)"

  RSYNC_SILENT_SECONDS=5 SYSTEM_BACKUP_JAM_SECONDS=2 SYSTEM_BACKUP_JAM_POLL=1 \
    SYSTEM_BACKUP_MOUNT=/dev/shm SYSTEM_BACKUP_DEST="$SHM_DEST" run "$SCRIPT"

  [[ "$output" == *"JAMMED: rsync produced no output"* ]]
}

@test "off LAN over ssh a long silent transfer is left to finish, not killed as jammed" {
  mkdir -p "${WORK}/nas"

  RSYNC_SILENT_SECONDS=5 SYSTEM_BACKUP_JAM_SECONDS=2 SYSTEM_BACKUP_JAM_POLL=1 \
    SYSTEM_BACKUP_MOUNT="${WORK}/nas" SYSTEM_BACKUP_DEST="${WORK}/nas/system-backup" run "$SCRIPT"

  [ "$status" -eq 0 ]
  [[ "$output" == *"transport: off LAN, rsync goes over ssh to the nomad relay"* ]]
  [[ "$output" != *"JAMMED"* ]]
  [[ "$output" == *"SUMMARY: backup complete"* ]]
}

@test "writes the first Number of files value with commas removed" {
  mkdir -p "${WORK}/nas"
  count_file="${WORK}/count"

  CRON_COUNT_FILE="$count_file" SYSTEM_BACKUP_MOUNT="${WORK}/nas" SYSTEM_BACKUP_DEST="${WORK}/nas/system-backup" run "$SCRIPT"

  [ "$status" -eq 0 ]
  [ "$(cat "$count_file")" = "33876" ]
}

@test "writes zero when rsync reports an empty source tree" {
  mkdir -p "${WORK}/nas"
  count_file="${WORK}/count"

  RSYNC_FILES_LINE="0 (reg: 0, dir: 0)" CRON_COUNT_FILE="$count_file" SYSTEM_BACKUP_MOUNT="${WORK}/nas" SYSTEM_BACKUP_DEST="${WORK}/nas/system-backup" run "$SCRIPT"

  [ "$status" -eq 0 ]
  [ "$(cat "$count_file")" = "0" ]
}

@test "does not write a count when CRON_COUNT_FILE is unset" {
  mkdir -p "${WORK}/nas"
  unset CRON_COUNT_FILE

  SYSTEM_BACKUP_MOUNT="${WORK}/nas" SYSTEM_BACKUP_DEST="${WORK}/nas/system-backup" run "$SCRIPT"

  [ "$status" -eq 0 ]
}

@test "does not write a count when rsync fails" {
  mkdir -p "${WORK}/nas"
  count_file="${WORK}/count"

  RSYNC_RUN_RC=12 CRON_COUNT_FILE="$count_file" SYSTEM_BACKUP_MOUNT="${WORK}/nas" SYSTEM_BACKUP_DEST="${WORK}/nas/system-backup" SYSTEM_BACKUP_MAX_ATTEMPTS=1 SYSTEM_BACKUP_BARREN_LIMIT=1 run "$SCRIPT"

  [ "$status" -eq 1 ]
  [ ! -e "$count_file" ]
}

@test "writes the sum of rsync counts across a retry" {
  mkdir -p "${WORK}/nas"
  count_file="${WORK}/count"

  RSYNC_FAIL_FIRST=1 CRON_COUNT_FILE="$count_file" SYSTEM_BACKUP_MOUNT="${WORK}/nas" SYSTEM_BACKUP_DEST="${WORK}/nas/system-backup" SYSTEM_BACKUP_MAX_ATTEMPTS=2 SYSTEM_BACKUP_BARREN_LIMIT=2 SYSTEM_BACKUP_RETRY_DELAY=0 run "$SCRIPT"

  [ "$status" -eq 0 ]
  [ "$(cat "$count_file")" = "67752" ]
}

@test "writes a count when rsync exits 24" {
  mkdir -p "${WORK}/nas"
  count_file="${WORK}/count"

  RSYNC_RUN_RC=24 CRON_COUNT_FILE="$count_file" SYSTEM_BACKUP_MOUNT="${WORK}/nas" SYSTEM_BACKUP_DEST="${WORK}/nas/system-backup" run "$SCRIPT"

  [ "$status" -eq 0 ]
  [ "$(cat "$count_file")" = "33876" ]
}
