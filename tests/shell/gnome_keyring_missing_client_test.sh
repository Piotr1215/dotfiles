#!/usr/bin/env bash
# Regression test for patches/gnome-keyring/fix-missing-client-crash.patch.
#
# Runs a throwaway gnome-keyring-daemon on a private dbus-run-session bus,
# with a temporary HOME, under gdb. At the entry of
# gkd_secret_service_get_pkcs11_session gdb empties the service's client
# table, which is the state behind the live crash (assertion 'client' failed,
# then g_variant_new aborting on a NULL 'v'). A pristine build must die with
# SIGTRAP; the patched build must answer OpenSession and stay up.
#
# Usage: gnome_keyring_missing_client_test.sh <pristine-daemon> <patched-daemon>
# Both binaries need debug info (the unstripped builds that
# scripts/__build_gnome_keyring.sh leaves in its build dir).
set -eo pipefail

pristine=$1
patched=$2
failures=0

# fail records a failed assertion.
fail() {
  echo "FAIL: $*" >&2
  failures=$((failures + 1))
}

# run_case runs one daemon binary with one OpenSession algorithm and prints
# "<client result> <daemon verdict>", e.g. "replied alive" or "noreply trapped".
run_case() {
  local bin=$1 algo=$2
  env -u DISPLAY -u WAYLAND_DISPLAY dbus-run-session -- bash -s "$bin" "$algo" <<'EOF'
set -eo pipefail
bin=$1 algo=$2
tmp=$(mktemp -d)
cmds=$tmp/gdb.cmds
cat >"$cmds" <<'GDB'
set pagination off
set confirm off
set debuginfod enabled off
handle SIGPIPE nostop noprint pass
handle SIGTERM nostop noprint pass
tbreak *gkd_secret_service_get_pkcs11_session
run
call (void) g_hash_table_remove_all(((GkdSecretService *) $rdi)->clients)
continue
GDB
mkdir -p "$tmp/home/data" "$tmp/ctl"
HOME=$tmp/home XDG_DATA_HOME=$tmp/home/data XDG_CONFIG_HOME=$tmp/home/config XDG_CACHE_HOME=$tmp/home/cache \
  gdb -q -batch -x "$cmds" --args "$bin" --foreground --components=secrets --control-directory="$tmp/ctl" \
  </dev/null >"$tmp/gdb.log" 2>&1 &
gdb_pid=$!
for _ in $(seq 100); do
  gdbus call --session --dest org.freedesktop.DBus --object-path /org/freedesktop/DBus \
    --method org.freedesktop.DBus.NameHasOwner org.freedesktop.secrets 2>/dev/null | grep -q true && break
  sleep 0.1
done
result=$(python3 -I - "$algo" <<'PY'
import sys
import gi
gi.require_version("Gio", "2.0")
from gi.repository import Gio, GLib
algo = sys.argv[1]
conn = Gio.bus_get_sync(Gio.BusType.SESSION, None)
payload = GLib.Variant("ay", bytes(128)) if algo.startswith("dh") else GLib.Variant("s", "")
try:
    conn.call_sync("org.freedesktop.secrets", "/org/freedesktop/secrets",
                   "org.freedesktop.Secret.Service", "OpenSession",
                   GLib.Variant("(sv)", (algo, payload)), None,
                   Gio.DBusCallFlags.NONE, 10000, None)
    print("replied")
except GLib.Error as e:
    remote = Gio.DBusError.get_remote_error(e) or ""
    print("dbus-error" if remote.startswith("org.freedesktop.DBus.Error.Failed") or "InvalidArgs" in remote else "noreply")
PY
)
sleep 0.5
if grep -q "SIGTRAP" "$tmp/gdb.log"; then
  verdict=trapped
elif pgrep -f -- "^$bin .*--control-directory=$tmp/ctl" >/dev/null; then
  verdict=alive
else
  verdict=gone
fi
pkill -TERM -f -- "^$bin .*--control-directory=$tmp/ctl" 2>/dev/null || true
wait "$gdb_pid" 2>/dev/null || true
echo "$result $verdict"
find "$tmp" -mindepth 1 -delete 2>/dev/null || true
rmdir "$tmp" 2>/dev/null || true
EOF
}

# test_pristine_crashes proves the test reaches the live crash path.
test_pristine_crashes() {
  local out
  out=$(run_case "$pristine" dh-ietf1024-sha256-aes128-cbc-pkcs7)
  [[ "$out" == *trapped ]] || fail "pristine dh: expected trapped, got '$out'"
  echo "pristine dh: $out"
}

# test_patched_survives proves the patch answers both algorithms and stays up.
test_patched_survives() {
  local out
  # dh with an all-zero peer key may be refused with a D-Bus error; either
  # answer is fine as long as the daemon stays up. plain must open a session.
  out=$(run_case "$patched" dh-ietf1024-sha256-aes128-cbc-pkcs7)
  [[ "$out" == "replied alive" || "$out" == "dbus-error alive" ]] \
    || fail "patched dh: expected an answer and a live daemon, got '$out'"
  echo "patched dh: $out"
  out=$(run_case "$patched" plain)
  [[ "$out" == "replied alive" ]] || fail "patched plain: expected a session, got '$out'"
  echo "patched plain: $out"
}

main() {
  [[ -x "$pristine" && -x "$patched" ]] || { echo "usage: $0 <pristine-daemon> <patched-daemon>" >&2; exit 2; }
  command -v gdb >/dev/null || { echo "gdb is required" >&2; exit 2; }
  test_pristine_crashes
  test_patched_survives
  if ((failures)); then
    echo "$failures failure(s)" >&2
    exit 1
  fi
  echo "ok"
}

main "$@"
