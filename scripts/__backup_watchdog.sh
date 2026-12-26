#!/usr/bin/env bash
set -eo pipefail

# =============================================================================
# Backup dead-man's switch.
#
# __backup.sh writes a unix-timestamp to $SUCCESS_STAMP after every fully clean
# run. This watchdog runs from its own cron entry and alerts if that stamp is
# missing or older than $MAX_AGE_HOURS. It catches the failure class the main
# script CANNOT report on: the backup never running at all (NAS unmounted, cron
# disabled, machine asleep at 20:00), which is exactly what hid the months-long
# gap that motivated this.
# =============================================================================

NOTIFY_EMAIL="piotrzan@gmail.com"
SUCCESS_STAMP="${BACKUP_SUCCESS_STAMP:-$HOME/.local/state/backup-last-success}"
MAX_AGE_HOURS="${MAX_AGE_HOURS:-25}"

host=$(hostname)
now=$(date +%s)

# Best-effort alert via email + desktop. Never fails the script.
alert() {
	local summary="$1"
	printf 'Subject: [backup] WATCHDOG: %s\nFrom: %s\nTo: %s\n\n%s\n' \
		"$summary" "$NOTIFY_EMAIL" "$NOTIFY_EMAIL" "$summary" |
		msmtp "$NOTIFY_EMAIL" 2>/dev/null || true
	# notify-send, NOT dunstify: GNOME Shell holds org.freedesktop.Notifications
	# exclusively, so dunst cannot start here (it exits with "Name is acquired by
	# 'gnome-shell'") and every dunstify call was a silent no-op behind `|| true`.
	# This alert path had never once fired. notify-send reaches GNOME and is
	# captured durably by notification-logger.service.
	notify-send --urgency=critical --icon=dialog-warning \
		"Backup watchdog on $host" "$summary" 2>/dev/null || true
}

# Terminal status is the cron wrapper's state channel: 0 no-hit, 2 hit,
# anything else error. An alert is a hit and must say so on stdout too: the
# alert paths used to exit 0 silently, so the wrapper recorded no-hit with
# "(no output)" on 09-13 and 09-14 while the stamp was 62h old (#181).
stale() {
	alert "$1"
	echo "ALERT: $1"
	exit 2
}

# Off the home LAN no backup runs, so an old one is no fault.
if ! "${BACKUP_NET_PLACE:-$HOME/.claude/scripts/__net_place.sh}" has home-lan; then
	echo "OK: not on the home LAN, backups are suspended"
	exit 0
fi

# A hold skips the nightly NAS mirrors without failing anything, so it pages
# every morning it is left in place, before the next 20:00 run skips again.
# Piotr, 8 Nov, after a hold sat unnoticed: "what if I would have forgotten".
HOLD_FILE="${BACKUP_HOLD_FILE:-$HOME/.local/state/backup-hold}"
if [[ -e "$HOLD_FILE" ]]; then
	stale "Backup hold in place since $(date -r "$HOLD_FILE" '+%F %H:%M'): the 20:00 run skips the NAS mirrors. Reason: $(head -c 300 "$HOLD_FILE" 2>/dev/null) Lift it with: rm $HOLD_FILE"
fi

if [[ ! -f "$SUCCESS_STAMP" ]]; then
	stale "No successful backup on record (stamp $SUCCESS_STAMP missing). Backup may never have completed since the watchdog was installed."
fi

# Without the NAS the alert waits three days: a trip is normal (Piotr, 18 Nov
# 2026), a NAS gone for longer is not. The crontab line used to skip this check
# whenever the NAS was away, so the one failure it exists for stayed silent.
if ! timeout 10 mountpoint -q "${BACKUP_NAS_MOUNT:-/mnt/nas-backup}"; then
	MAX_AGE_HOURS=$((MAX_AGE_HOURS > 72 ? MAX_AGE_HOURS : 72))
fi

last=$(cat "$SUCCESS_STAMP" 2>/dev/null || echo 0)
age_hours=$(((now - last) / 3600))

if ((age_hours >= MAX_AGE_HOURS)); then
	stale "Last successful backup was ${age_hours}h ago (threshold ${MAX_AGE_HOURS}h). Nightly backup has not completed cleanly. Check ~/backup.log and whether /mnt/nas-backup is mounted."
fi

# The task list leaves this machine through __task_sync alone. Its own 5-minute
# check (__task_backup_check) pauses in ufp home, so this daily look covers it.
sync_log="${CRON_STATE_DIR:-$HOME/.local/state/cron-jobs}/__task_sync.log"
synced=$({ cat "$sync_log.1" "$sync_log" 2>/dev/null || true; } |
	sed -nE 's/^\[([^]]+)\] \[INFO\] run end: exit=0 state=no-hit .*$/\1/p' | tail -n 1)
sync_hours=$(((now - $(date -d "${synced:-1970-01-01}" +%s)) / 3600))
if ((sync_hours >= MAX_AGE_HOURS)); then
	stale "The task list last reached the sync server ${synced:-never, as far as the log shows} (threshold ${MAX_AGE_HOURS}h). Check ~/.local/state/cron-jobs/__task_sync.log."
fi

echo "OK: last successful backup ${age_hours}h ago, task list synced ${sync_hours}h ago"
exit 0
