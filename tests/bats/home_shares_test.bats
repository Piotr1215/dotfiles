#!/usr/bin/env bats

# Away from home /mnt/nas-vids kept LibreWolf from starting (23 Dec 2026).

setup() {
	S="$BATS_TEST_DIRNAME/../../scripts/__home_shares.sh"
	B="$BATS_TEST_TMPDIR/bin"; CALLS="$BATS_TEST_TMPDIR/calls"
	mkdir -p "$B"; : >"$CALLS"
	export CALLS HOME_SHARES_FLAG="$BATS_TEST_TMPDIR/home-lan" HOME_SHARES_PATH="$B:/usr/bin:/bin"
	export HOME_NOW=1 ACTIVE=1 MOUNTED=""
	printf '#!/bin/sh\necho "runuser $*" >>"$CALLS"; exit "$HOME_NOW"\n' >"$B/runuser"
	printf '#!/bin/sh\necho "systemctl $*" >>"$CALLS"; [ "$1" != is-active ] || exit "$ACTIVE"\n' >"$B/systemctl"
	printf '#!/bin/sh\necho "$MOUNTED"\n' >"$B/findmnt"
	printf '#!/bin/sh\necho "umount $*" >>"$CALLS"\n' >"$B/umount"
	printf '#!/bin/sh\n' >"$B/logger"
	chmod +x "$B"/*
}

@test "joining the home LAN brings the folder back, once" {
	HOME_NOW=0 run bash "$S" wlp1 up
	[ "$status" -eq 0 ]
	[ -e "$HOME_SHARES_FLAG" ]
	grep -qF 'systemctl start mnt-nas\x2dvids.automount' "$CALLS"
	: >"$CALLS"
	HOME_NOW=0 run bash "$S" enp1 up
	! grep -q 'systemctl start' "$CALLS"
}

@test "leaving the home LAN switches it off without waiting for the server" {
	: >"$HOME_SHARES_FLAG"
	ACTIVE=0 MOUNTED="/mnt/nas-vids nfs" run bash "$S" enp1 down
	[ "$status" -eq 0 ]
	[ ! -e "$HOME_SHARES_FLAG" ]
	[ "$(grep -nF 'umount -l /mnt/nas-vids' "$CALLS" | cut -d: -f1)" -lt "$(grep -nF 'systemctl stop' "$CALLS" | cut -d: -f1)" ]
}

@test "elsewhere it stays off, and the home check never runs as root" {
	run bash "$S" wlp1 up
	[ "$status" -eq 0 ]
	! grep -Eq 'systemctl (start|stop)' "$CALLS"
	grep -q '^runuser -u decoder -- ' "$CALLS"
}

@test "other interfaces and events change nothing" {
	run bash "$S" tailscale0 up
	run bash "$S" wlp1 dhcp4-change
	[ ! -s "$CALLS" ]
}
