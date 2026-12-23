#!/usr/bin/env bats
load helpers/git_crypt
# Tests for restic_snapshot in scripts/__backup.sh: restic exit 3 caused only by
# files that vanished mid-scan is a warning, anything else stays a failure.
# The function is lifted out of the script and run against a stub restic.

SCRIPT="${BATS_TEST_DIRNAME}/../../scripts/__backup.sh"

setup() {
	skip_if_encrypted "$SCRIPT"
	mkdir -p "$BATS_TEST_TMPDIR/bin"
	export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
	eval "$(sed -n '/^restic_snapshot() {/,/^}/p' "$SCRIPT")"
	# Plain restic from PATH, the stub below; the read-all route has its own test.
	export BACKUP_RESTIC_READER=
	FAILED=()
	LOGGED=""
	log() { LOGGED+="[$1] $2"$'\n'; }
	record_failure() { FAILED+=("$1"); log ERROR "$1"; }
}

# Stub restic: prints the given stderr lines and exits with the given code.
stub_restic() {
	local rc="$1"
	shift
	{
		printf '#!/usr/bin/env bash\n'
		printf 'printf "snapshot abc saved\\n"\n'
		for line in "$@"; do printf 'printf "%%s\\n" %q >&2\n' "$line"; done
		printf 'exit %s\n' "$rc"
	} >"$BATS_TEST_TMPDIR/bin/restic"
	chmod +x "$BATS_TEST_TMPDIR/bin/restic"
}

@test "a clean snapshot records no failure" {
	stub_restic 0
	restic_snapshot "restic home" --tag home /x
	[ "${#FAILED[@]}" -eq 0 ]
}

@test "exit 3 with only vanished files is a warning, not a failure" {
	stub_restic 3 \
		'error: lstat /h/.local/state/wip-capture/out.Yb8ZLzwm: no such file or directory' \
		'error: lstat /h/.task/taskchampion.sqlite3-wal: no such file or directory' \
		'Warning: at least one source file could not be read'
	restic_snapshot "restic home" --tag home /x
	[ "${#FAILED[@]}" -eq 0 ]
	[[ "$LOGGED" == *'[WARNING] restic home: snapshot saved; 2 file(s) vanished during the scan'* ]]
}

@test "exit 3 with a permission error still fails" {
	stub_restic 3 \
		'error: lstat /h/.task/taskchampion.sqlite3-wal: no such file or directory' \
		'error: open /h/secret: permission denied' \
		'Warning: at least one source file could not be read'
	run restic_snapshot "restic home" --tag home /x
	[ "$status" -eq 1 ]
	[[ "$output" == *'permission denied'* ]]
}

@test "exit 3 with no error lines still fails" {
	stub_restic 3 'Warning: at least one source file could not be read'
	run restic_snapshot "restic home" --tag home /x
	[ "$status" -eq 1 ]
}

@test "any other non-zero exit fails and is recorded" {
	stub_restic 1 'Fatal: unable to open repository'
	restic_snapshot "restic Downloads" --tag downloads /x || true
	[ "${FAILED[0]}" = "restic Downloads" ]
}

@test "restic stderr is passed through for the log" {
	stub_restic 0 'some note'
	run restic_snapshot "restic home" /x
	[[ "$output" == *'some note'* ]]
}

# Stub sudo: records its arguments, one per line, and exits with the given code.
stub_sudo() {
	printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" >"%s/sudo-args"\nexit %s\n' "$BATS_TEST_TMPDIR" "$1" >"$BATS_TEST_TMPDIR/bin/sudo"
	chmod +x "$BATS_TEST_TMPDIR/bin/sudo"
}

@test "by default the snapshot runs the read-all copy under the backup-read group" {
	stub_sudo 0
	unset BACKUP_RESTIC_READER
	restic_snapshot "restic home" --tag home /x
	[ "${#FAILED[@]}" -eq 0 ]
	expected=$'-n\n-g\nbackup-read\n--preserve-env=RESTIC_REPOSITORY,RESTIC_PASSWORD_FILE,BACKUP_SOURCE_HOME\n/usr/local/lib/backup-restic/restic\nbackup\n--tag\nhome\n/x'
	[ "$(cat "$BATS_TEST_TMPDIR/sudo-args")" = "$expected" ]
}

@test "a refused sudo for the read-all copy is a failed snapshot" {
	stub_sudo 1
	BACKUP_RESTIC_READER=/opt/reader restic_snapshot "restic home" /x || true
	[ "${FAILED[0]}" = "restic home" ]
	[ "$(sed -n 5p "$BATS_TEST_TMPDIR/sudo-args")" = "/opt/reader" ]
}

# 23 Dec 2026: 2.7 GB of half-downloaded games held a slow NAS link for over an hour.
@test "real restic with the real exclude file skips Steam games and keeps their saves" {
  command -v restic >/dev/null || skip "restic is not installed"
  local home="$BATS_TEST_TMPDIR/steam-home" apps=.var/app/com.valvesoftware.Steam/.local/share/Steam/steamapps f
  local -a keep=("$apps/compatdata/19/pfx/save_0.sav" "$apps/appmanifest_19.acf" "${apps%/*}/userdata/7/config.vdf")
  local -a skip=("$apps/common/Game/data.pak" "$apps/downloading/19/part" "$apps/shadercache/19/c.foz" "$apps/temp/x")
  for f in "${keep[@]}" "${skip[@]}"; do mkdir -p "$home/${f%/*}"; echo x >"$home/$f"; done
  export RESTIC_REPOSITORY="$BATS_TEST_TMPDIR/steam-repo" RESTIC_PASSWORD=x RESTIC_CACHE_DIR="$BATS_TEST_TMPDIR/steam-cache"
  unset RESTIC_PASSWORD_FILE
  restic init -q
  BACKUP_SOURCE_HOME="$home" restic backup -q --exclude-file "$BATS_TEST_DIRNAME/../../.backup_restic_excludes" "$home/"
  run restic ls latest
  [ "$status" -eq 0 ]
  for f in "${keep[@]}"; do [[ "$output" == *"/$f"* ]]; done
  for f in "${skip[@]}"; do [[ "$output" != *"/$f"* ]]; done
}
