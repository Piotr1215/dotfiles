#!/usr/bin/env bats
# Tests for scripts/__taskwarrior_backup.sh. The NAS, the staging dir and the
# restic repo are temp dirs; mountpoint, curl and notify-send are stubs that
# log their calls. restic is real (a throwaway repo) except in the check tests.

SCRIPT="${BATS_TEST_DIRNAME}/../../scripts/__taskwarrior_backup.sh"

setup() {
	T="$BATS_TEST_TMPDIR"
	export HOME="$T/home"
	export TASK_DB="$T/task/taskchampion.sqlite3"
	export TASK_BACKUP_NAS="$T/nas"
	export TASK_BACKUP_STAGE="$T/stage"
	export TASK_BACKUP_DIRS="$T/briefs:$T/gordon"
	export TASK_BACKUP_NTFY="http://ntfy.invalid/topic"
	export TASK_BACKUP_UPTIME=100000
	export CRON_STATE_DIR="$T/cron"
	export RESTIC_REPOSITORY="$T/repo" RESTIC_PASSWORD=test
	unset RESTIC_PASSWORD_FILE
	M="$T/nas/taskwarrior-mirror"
	mkdir -p "$HOME" "$T/task" "$T/nas" "$T/briefs" "$T/gordon/cases" "$T/stubs" "$T/cron"
	echo brief >"$T/briefs/b1.md"
	echo case >"$T/gordon/cases/c1.json"
	for c in mountpoint curl notify-send; do
		printf '#!/usr/bin/env bash\necho "%s $*" >>"%s/calls"\n' "$c" "$T" >"$T/stubs/$c"
		chmod +x "$T/stubs/$c"
	done
	export PATH="$T/stubs:$PATH"
	make_tasks "$TASK_DB" 40
	fake_sync "$(date '+%F %T')"
}

# A real wrapper end line, without including job output in the freshness signal.
fake_sync() {
	printf '[%s] [INFO] run end: exit=0 state=no-hit duration=1s count=none\n' "$1" >"$CRON_STATE_DIR/__task_sync.log"
}

make_tasks() { : >"$1"; }

@test "mirror copies state directories without copying the task database" {
	run bash "$SCRIPT" mirror
	[ "$status" -eq 0 ]
	[ ! -e "$M/taskchampion.sqlite3" ]
	[ ! -e "$M/.ok-at" ]
	[ -s "$M/.dirs-ok-at" ]
	[ "$(cat "$M/state$T/briefs/b1.md")" = brief ]
	[ -f "$M/state$T/gordon/cases/c1.json" ]
}

@test "files deleted from a state dir stay on the NAS; a missing state dir stops the mirror" {
	bash "$SCRIPT" mirror
	command rm -f "$T/briefs/b1.md"
	bash "$SCRIPT" mirror
	[ -f "$M/state$T/briefs/b1.md" ]
	mv "$T/gordon" "$T/gordon.away"
	run bash "$SCRIPT" mirror
	[ "$status" -eq 1 ]
	grep -q "gordon is missing" "$M/.dirs-error"
	[ ! -e "$M/.last-error" ]
	[ -f "$M/state$T/gordon/cases/c1.json" ]
}

# fake_restic <iso time>: restic stub whose snapshot list has one at that time.
fake_restic() {
	printf '#!/usr/bin/env bash\necho %q\n' "[{\"time\":\"$1\"}]" >"$T/stubs/restic"
	chmod +x "$T/stubs/restic"
}

@test "check is quiet while sync, state mirror and snapshots are current" {
	bash "$SCRIPT" mirror
	fake_restic "$(date -Iseconds)"
	run bash "$SCRIPT" check
	[ "$status" -eq 0 ]
	[[ "$output" == ok:* ]]
	! grep -q '^curl' "$T/calls"
}

@test "check pages once for stale sync and a day-old snapshot, then once on recovery" {
	bash "$SCRIPT" mirror
	fake_sync "$(date -d '-20 minutes' '+%F %T')"
	fake_restic "$(date -Iseconds -d '-30 hours')"
	run bash "$SCRIPT" check
	[ "$status" -eq 2 ]
	[[ "$output" == *"TaskChampion sync last succeeded 20 min ago"* ]]
	[[ "$output" == *"task DB is 30 h old"* ]]
	run bash "$SCRIPT" check
	[ "$status" -eq 2 ]
	[ "$(grep -c '^curl' "$T/calls")" = 1 ]
	bash "$SCRIPT" mirror
	fake_sync "$(date '+%F %T')"
	fake_restic "$(date -Iseconds)"
	run bash "$SCRIPT" check
	[ "$status" -eq 0 ]
	[ "$(grep -c '^curl' "$T/calls")" = 2 ]
	grep -q 'recovered' "$T/calls"
}

@test "check pages when the NAS is not mounted" {
	printf '#!/usr/bin/env bash\nexit 1\n' >"$T/stubs/mountpoint"
	run bash "$SCRIPT" check
	[ "$status" -eq 2 ]
	[[ "$output" == *"is not mounted"* ]]
	grep -q '^curl.*Priority: high' "$T/calls"
}

@test "right after boot, old stamps do not page" {
	bash "$SCRIPT" mirror
	rm "$CRON_STATE_DIR/__task_sync.log"
	fake_restic "$(date -Iseconds -d '-12 hours')"
	TASK_BACKUP_UPTIME=60 run bash "$SCRIPT" check
	[ "$status" -eq 0 ]
}

@test "a day-old snapshot waits out the first hour after boot, then pages" {
	bash "$SCRIPT" mirror
	fake_restic "$(date -Iseconds -d '-27 hours')"
	TASK_BACKUP_UPTIME=840 run bash "$SCRIPT" check
	[ "$status" -eq 0 ]
	! grep -q '^curl' "$T/calls"
	TASK_BACKUP_UPTIME=3700 run bash "$SCRIPT" check
	[ "$status" -eq 2 ]
	[[ "$output" == *"task DB is 27 h old"* ]]
	grep -q '^curl.*Priority: high' "$T/calls"
}

@test "a new kind of problem pages at once, inside the re-page window" {
	bash "$SCRIPT" mirror
	fake_sync "$(date -d '-20 minutes' '+%F %T')"
	fake_restic "$(date -Iseconds)"
	run bash "$SCRIPT" check
	[ "$status" -eq 2 ]
	[ "$(grep -c '^curl' "$T/calls")" = 1 ]
	fake_restic "$(date -Iseconds -d '-30 hours')"
	run bash "$SCRIPT" check
	[ "$status" -eq 2 ]
	[ "$(grep -c '^curl' "$T/calls")" = 2 ]
}

@test "failed sync after a success does not refresh the success timestamp or expose output" {
	bash "$SCRIPT" mirror
	fake_sync "$(date -d '-20 minutes' '+%F %T')"
	printf '[%s] [ERROR] run end: exit=1 state=error duration=1s count=none\n    secret-marker\n' "$(date '+%F %T')" >>"$CRON_STATE_DIR/__task_sync.log"
	fake_restic "$(date -Iseconds)"
	run bash "$SCRIPT" check
	[ "$status" -eq 2 ]
	[[ "$output" == *"TaskChampion sync last succeeded 20 min ago"* ]]
	[[ "$output" != *secret-marker* ]]
	! grep -q secret-marker "$T/calls"
}

@test "check pages when briefs and Gordon state stop mirroring" {
	bash "$SCRIPT" mirror
	echo "$(($(date +%s) - 7200))" >"$M/.dirs-ok-at"
	echo "2026-11-08 01:00:00 rsync of /x failed (exit 23)" >"$M/.dirs-error"
	fake_restic "$(date -Iseconds)"
	run bash "$SCRIPT" check
	[ "$status" -eq 2 ]
	[[ "$output" == *"Gordon state last mirrored 120 min ago"*"exit 23"* ]]
	[[ "$output" != *"mirror last succeeded"* ]]
}

@test "back from ufp home, an old mirror does not page until its first run ends" {
	bash "$SCRIPT" mirror
	echo "$(($(date +%s) - 3 * 86400))" >"$M/.dirs-ok-at"
	fake_restic "$(date -Iseconds)"
	echo '{"state": "skipped", "message": "away (ufp home): runs again at ufp work"}' >"$CRON_STATE_DIR/__task_mirror.json"
	run bash "$SCRIPT" check
	[ "$status" -eq 0 ]
	printf '{"state": "running", "ts": %s}' "$(date +%s)" >"$CRON_STATE_DIR/__task_mirror.json"
	run bash "$SCRIPT" check
	[ "$status" -eq 0 ]
	echo '{"state": "error", "message": "rsync failed"}' >"$CRON_STATE_DIR/__task_mirror.json"
	run bash "$SCRIPT" check
	[ "$status" -eq 2 ]
}

# fake_relay: an ssh stub that runs the remote rsync inside $T/share, the way
# rrsync on nomad confines it to the NAS share. Like nomad's rsync 3.1.2 it
# refuses --mkpath, which the first nomad run hit on 18 Nov.
fake_relay() {
	mkdir -p "$T/share"
	printf '#!/usr/bin/env bash\nshift\ncase "$*" in *--mkpath*) echo "rsync: on remote machine: --mkpath: unknown option" >&2; exit 1 ;; esac\ncd %q && exec sh -c "$*"\n' "$T/share" >"$T/stubs/fake-ssh"
	chmod +x "$T/stubs/fake-ssh"
	export TASK_BACKUP_RELAY="fakehost:" TASK_BACKUP_RELAY_SSH="$T/stubs/fake-ssh"
	export TASK_BACKUP_LAN_PROBE="127.0.0.1/1"
}

@test "off LAN the mirror writes through the relay, paths relative to the share" {
	fake_relay
	run bash "$SCRIPT" mirror
	[ "$status" -eq 0 ]
	[[ "$output" == *"through the nomad relay"* ]]
	[ "$(cat "$T/share/taskwarrior-mirror/state$T/briefs/b1.md")" = brief ]
	[ -f "$T/share/taskwarrior-mirror/state$T/gordon/cases/c1.json" ]
	[ ! -e "$M/state" ]
	[ -s "$T/share/taskwarrior-mirror/.dirs-ok-at" ]
	[ -e "$T/share/taskwarrior-mirror/.dirs-error" ]
	[ ! -s "$T/share/taskwarrior-mirror/.dirs-error" ]
}

@test "off LAN the relay route does not wait on the NFS mount" {
	fake_relay
	printf '#!/usr/bin/env bash\nexit 1\n' >"$T/stubs/mountpoint"
	run bash "$SCRIPT" mirror
	[ "$status" -eq 0 ]
	[ -f "$T/share/taskwarrior-mirror/state$T/briefs/b1.md" ]
}

@test "an empty error file reads as no error recorded" {
	bash "$SCRIPT" mirror
	echo "$(($(date +%s) - 7200))" >"$M/.dirs-ok-at"
	: >"$M/.dirs-error"
	fake_restic "$(date -Iseconds)"
	run bash "$SCRIPT" check
	[ "$status" -eq 2 ]
	[[ "$output" == *"120 min ago: no error recorded"* ]]
}

@test "off LAN with a dead relay the mirror falls back to the NFS mount" {
	fake_relay
	printf '#!/usr/bin/env bash\nexit 255\n' >"$T/stubs/fake-ssh"
	run bash "$SCRIPT" mirror
	[ "$status" -eq 0 ]
	[[ "$output" == *"relay did not answer"* ]]
	[ "$(cat "$M/state$T/briefs/b1.md")" = brief ]
}

@test "on LAN the mirror writes to the NFS mount even with a relay set" {
	fake_relay
	exec 7< <(python3 -I -c 'import socket,time;s=socket.socket();s.bind(("127.0.0.1",0));s.listen();print(s.getsockname()[1],flush=True);time.sleep(30)')
	read -r port <&7
	TASK_BACKUP_LAN_PROBE="127.0.0.1/$port" run bash "$SCRIPT" mirror
	[ "$status" -eq 0 ]
	[[ "$output" == *"route: NFS mount"* ]]
	[ "$(cat "$M/state$T/briefs/b1.md")" = brief ]
	[ ! -e "$T/share/taskwarrior-mirror" ]
}

@test "off LAN a relay that drops the first connect is retried" {
	fake_relay
	mv "$T/stubs/fake-ssh" "$T/stubs/real-fake-ssh"
	printf '#!/usr/bin/env bash\nif [ ! -e %q ]; then : >%q; exit 255; fi\nexec %q "$@"\n' "$T/dropped" "$T/dropped" "$T/stubs/real-fake-ssh" >"$T/stubs/fake-ssh"
	chmod +x "$T/stubs/fake-ssh"
	run bash "$SCRIPT" mirror
	[ "$status" -eq 0 ]
	[[ "$output" == *"through the nomad relay (try 2)"* ]]
	[ -f "$T/share/taskwarrior-mirror/state$T/briefs/b1.md" ]
}

@test "off LAN a transfer whose ssh connect drops after the preflight is retried" {
	fake_relay
	mv "$T/stubs/fake-ssh" "$T/stubs/real-fake-ssh"
	printf '#!/usr/bin/env bash\necho x >>%q\nif [ "$(wc -l <%q)" -eq 2 ]; then exit 255; fi\nexec %q "$@"\n' "$T/ssh-calls" "$T/ssh-calls" "$T/stubs/real-fake-ssh" >"$T/stubs/fake-ssh"
	chmod +x "$T/stubs/fake-ssh"
	run bash "$SCRIPT" mirror
	[ "$status" -eq 0 ]
	[ -f "$T/share/taskwarrior-mirror/state$T/briefs/b1.md" ]
	[ -s "$T/share/taskwarrior-mirror/.dirs-ok-at" ]
}

@test "off LAN a relay lock conflict during transfer is retried" {
	fake_relay
	mv "$T/stubs/fake-ssh" "$T/stubs/real-fake-ssh"
	printf '#!/usr/bin/env bash\necho x >>%q\nif [ "$(wc -l <%q)" -eq 2 ]; then echo "rrsync: Another instance is already accessing this directory" >&2; exit 1; fi\nexec %q "$@"\n' "$T/ssh-calls" "$T/ssh-calls" "$T/stubs/real-fake-ssh" >"$T/stubs/fake-ssh"
	printf '#!/usr/bin/env bash\necho "$*" >>%q\n' "$T/sleeps" >"$T/stubs/sleep"
	chmod +x "$T/stubs/fake-ssh" "$T/stubs/sleep"
	run bash "$SCRIPT" mirror
	[ "$status" -eq 0 ]
	[ "$(cat "$T/sleeps")" = 15 ]
	[ -f "$T/share/taskwarrior-mirror/state$T/briefs/b1.md" ]
	[ -s "$T/share/taskwarrior-mirror/.dirs-ok-at" ]
}

# Install an rsync fake that returns per-source stats without touching the NAS.
fake_rsync_stats() {
	cat >"$T/stubs/rsync" <<'STUB'
#!/usr/bin/env bash
case "$*" in
	*briefs*) count=${RSYNC_BRIEFS_COUNT:-1}; rc=${RSYNC_BRIEFS_EXIT:-0} ;;
	*gordon*) count=${RSYNC_GORDON_COUNT:-1}; rc=${RSYNC_GORDON_EXIT:-0} ;;
	*) exit 99 ;;
esac
printf 'sending incremental file list\none\n\nNumber of files: %s (reg: 1, dir: 1)\n' "$count"
exit "$rc"
STUB
	chmod +x "$T/stubs/rsync"
}

@test "mirror records the summed first rsync stats fields without changing stdout" {
	fake_rsync_stats
	export CRON_COUNT_FILE="$T/count" RSYNC_BRIEFS_COUNT=1,234 RSYNC_GORDON_COUNT=9
	run bash "$SCRIPT" mirror
	[ "$status" -eq 0 ]
	[ "$(cat "$CRON_COUNT_FILE")" = 1243 ]
	[[ "$output" == $'route: NFS mount\nsending incremental file list\none\nsending incremental file list\none' ]]
}

@test "mirror records zero for empty source directories" {
	fake_rsync_stats
	export CRON_COUNT_FILE="$T/count" RSYNC_BRIEFS_COUNT=0 RSYNC_GORDON_COUNT=0
	rm -f "$T/briefs/b1.md" "$T/gordon/cases/c1.json"
	run bash "$SCRIPT" mirror
	[ "$status" -eq 0 ]
	[ "$(cat "$CRON_COUNT_FILE")" = 0 ]
}

@test "mirror leaves the count unset after rsync skips or errors" {
	fake_rsync_stats
	export CRON_COUNT_FILE="$T/count" RSYNC_BRIEFS_EXIT=24
	run bash "$SCRIPT" mirror
	[ "$status" -eq 0 ]
	[ "$(cat "$CRON_COUNT_FILE")" = 2 ]
	rm -f "$CRON_COUNT_FILE"
	export RSYNC_BRIEFS_EXIT=23
	run bash "$SCRIPT" mirror
	[ "$status" -eq 1 ]
	[ ! -e "$CRON_COUNT_FILE" ]
}

@test "mirror works when cron counting is unset" {
	fake_rsync_stats
	unset CRON_COUNT_FILE
	run bash "$SCRIPT" mirror
	[ "$status" -eq 0 ]
}
