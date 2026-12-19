#!/usr/bin/env bash
# PROJECT: cron-manager
#
# Boot-time entry point: heal every stale `running` marker under
# ~/.local/state/cron-jobs/.
#
# __cron_run.sh publishes a `running` marker (job, ts, pid) before a wrapped
# command starts, and only overwrites it with a final state (no-hit/hit/
# error/interrupted) once that command exits. A job killed outright, most
# often by the nightly poweroff's SIGKILL, never reaches that final write: its
# marker is left saying "running" against a pid that no longer exists. Nothing
# else clears it. The job's own next scheduled run heals its own marker on
# start, but for a weekly job that is up to a week away, and the dashboard
# would show it in-flight the whole time.
#
# This is that missing beat. It runs once at boot, after the crash that would
# have caused the staleness, and sweeps every marker: each one whose pid is no
# longer that job's wrapper gets rewritten as `interrupted` (see
# __cron_run.sh's cron_run_heal_stale_marker for the healing logic itself;
# --sweep-stale is its batch entry point, kept in the wrapper because that is
# where the per-marker logic already lives).
#
# Healing a marker is routine work, not a finding: each healed job already
# shows its own amber `interrupted` state. So the batch exit 2 ("swept one or
# more") becomes 0 here, and a SUMMARY line names the count for the wrapper.
#
# It also drops the state and logs of retired packets. Each packet runs as its
# own remind-<id> job and leaves its files behind when it settles: by 19 Dec
# 2026 there were 2,487 of them, and this sweep read every one at boot. A live
# packet rewrites its state on every run, so 14 days untouched means gone; its
# history stays in ~/.local/state/reminders.
#
# Usage (crontab, wrapped so the run has state like every other job):
#   @reboot /path/__cron_run.sh __sweep_stale_cronjobs -- /path/__sweep_stale_cronjobs.sh
set -eo pipefail

STATE_DIR="${CRON_STATE_DIR:-$HOME/.local/state/cron-jobs}"
pruned=$(find "$STATE_DIR" -maxdepth 1 -type f -name 'remind-*' -mtime +14 -print -delete | wc -l)

rc=0
out=$("$(dirname "${BASH_SOURCE[0]}")/__cron_run.sh" --sweep-stale) || rc=$?
[ -n "$out" ] && printf '%s\n' "$out"
case "$rc" in
    0|2) ;;
    *) echo "SUMMARY: sweep failed (exit ${rc})"; exit "$rc" ;;
esac
swept=0
[ -n "$out" ] && swept=$(grep -c '^swept stale running marker:' <<<"$out" || true)
echo "SUMMARY: healed=${swept} stale running marker(s) pruned=${pruned} retired packet file(s)"
