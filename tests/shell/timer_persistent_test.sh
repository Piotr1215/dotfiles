#!/usr/bin/env bash
# Persistent=true belongs only on OnCalendar timers (man systemd.timer: it "only has an effect on timers
# configured with OnCalendar="). On a monotonic timer it stores a stamp, and on systemd 255 a daemon-reload
# inside the boot delay loaded it as the last trigger and dropped OnBootSec: tripwire never fired for the
# 16 Dec 2026 boot. The same check for ~/.claude units is tests/python/test_timer_persistent.py there.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fail=0
checked=0

# check_timer <file>: fails when the file sets Persistent=true without any OnCalendar= line.
check_timer() {
	local timer="$1"
	checked=$((checked + 1))
	if grep -Eqi '^[[:space:]]*Persistent[[:space:]]*=[[:space:]]*(true|yes|1|on)[[:space:]]*$' "$timer" &&
		! grep -Eq '^[[:space:]]*OnCalendar[[:space:]]*=' "$timer"; then
		printf 'FAIL: %s sets Persistent=true with no OnCalendar=\n' "${timer#"$repo_root"/}" >&2
		fail=1
	fi
}

for timer in "$repo_root"/.config/systemd/user/*.timer "$repo_root"/install/systemd/*.timer; do
	[[ -f "$timer" ]] && check_timer "$timer"
done

# The check itself must catch the shape that broke.
probe="$(mktemp)"
trap 'rm -f "$probe"' EXIT
printf '[Timer]\nOnBootSec=5min\nOnUnitActiveSec=5min\nPersistent=true\n' >"$probe"
if (fail=0; check_timer "$probe" 2>/dev/null; ((fail == 1))); then :; else
	printf 'FAIL: the check missed a monotonic timer with Persistent=true\n' >&2
	fail=1
fi

((checked > 1)) || { printf 'FAIL: no timers found under %s\n' "$repo_root" >&2; exit 1; }
((fail == 0)) && printf 'PASS: %d timers, Persistent only with OnCalendar\n' "$((checked - 1))"
exit "$fail"
