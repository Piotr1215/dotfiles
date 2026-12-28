#!/usr/bin/env bash
# sna sends one broadcast to every live group except human, and nothing reaches the live bus here.
set -euo pipefail

SNA="$(dirname "$(readlink -f "$0")")/../../scripts/__sna.sh"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
printf '#!/bin/sh\n[ "$1" = --groups ] && cat %s/groups\n' "$T" >"$T/helper"
cat >"$T/snd" <<'EOF'
#!/usr/bin/env bash
IFS='|'; echo "$#|$*"; [[ "$*" != *broken* ]]
EOF
chmod +x "$T/helper" "$T/snd"

sna() { AGENTS_PRESENCE_HELPER="$T/helper" SNA_SND="$T/snd" "$SNA" "$@"; }
check() { [[ "$2" == "$3" ]] && echo "PASS: $1" || { echo "FAIL: $1"; printf 'want: %s\ngot:  %s\n' "$2" "$3"; exit 1; }; }

printf 'adhoc\nhuman\ntasks\n' >"$T/groups"
check 'every group but human, words kept apart' $'4|-g|adhoc|two words|*\n4|-g|tasks|two words|*' "$(sna 'two words' '*')"

check 'a caller that knows he typed it can say so' $'4|--human|-g|adhoc|hi\n4|--human|-g|tasks|hi' "$(sna --human hi)"

printf 'broken\ntasks\n' >"$T/groups"
rc=0; out=$(sna hi) || rc=$?
check 'a failed group does not stop the rest, and shows in the exit code' $'3|-g|broken|hi\n3|-g|tasks|hi|1' "$out|$rc"

printf 'human\n' >"$T/groups"
rc=0; out=$(sna hi 2>&1) || rc=$?
check 'nobody there is an error' 'sna: no live groups on the bus|1' "$out|$rc"

rc=0; out=$(sna 2>&1) || rc=$?
check 'no message is an error' 'usage: sna <message...>|1' "$out|$rc"
