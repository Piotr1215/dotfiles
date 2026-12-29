#!/usr/bin/env bash
# Regression test for patches/gnome-keyring/fix-multiline-secret.patch.
#
# Stores secrets a key file cannot hold raw (a line break, a backslash, outer
# spaces) in a plain-text keyring, restarts the daemon and reads them back.
# Everything runs on a private dbus-run-session bus with a temporary HOME.
# A pristine build must lose the keyring; the patched build must return every
# secret unchanged.
#
# Usage: gnome_keyring_multiline_secret_test.sh <pristine-daemon> <patched-daemon>
set -eo pipefail

pristine=$1
patched=$2

# run_case prints "intact" when all secrets survive a daemon restart, else "lost".
run_case() {
  env -u DISPLAY -u WAYLAND_DISPLAY dbus-run-session -- bash -s "$1" <<'CASE'
set -eo pipefail
bin=$1
tmp=$(mktemp -d)
trap 'find "$tmp" -mindepth 1 -delete 2>/dev/null; rmdir "$tmp" 2>/dev/null' EXIT
keyrings=$tmp/home/data/keyrings
mkdir -p "$keyrings" "$tmp/ctl"
printf 'test' >"$keyrings/default"
printf '[keyring]\ndisplay-name=test\nctime=0\nmtime=0\nlock-on-idle=false\nlock-after=false\n' >"$keyrings/test.keyring"
chmod 600 "$keyrings/test.keyring"
export HOME=$tmp/home XDG_DATA_HOME=$tmp/home/data XDG_CONFIG_HOME=$tmp/home/config XDG_CACHE_HOME=$tmp/home/cache

start_daemon() {
  "$bin" --foreground --components=secrets --control-directory="$tmp/ctl" </dev/null >"$tmp/daemon.log" 2>&1 &
  daemon=$!
  for _ in $(seq 100); do
    gdbus call --session --dest org.freedesktop.DBus --object-path /org/freedesktop/DBus \
      --method org.freedesktop.DBus.NameHasOwner org.freedesktop.secrets 2>/dev/null | grep -q true && return
    sleep 0.1
  done
  echo "daemon did not start" >&2
  return 1
}

client() {
  timeout 20 python3 -I - "$1" <<'PY'
import sys
import gi
gi.require_version("Secret", "1")
from gi.repository import Gio, GLib, Secret
PATH = "/org/freedesktop/secrets/collection/test"
CASES = {"plain": "abc", "newline": "user\nkey", "backslash": "a\\b\\n", "spaces": " x ", "utf8": "zażółć=1"}
schema = Secret.Schema.new("test.Multiline", Secret.SchemaFlags.NONE, {"case": Secret.SchemaAttributeType.STRING})
bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
try:
    bus.call_sync("org.freedesktop.secrets", "/org/freedesktop/secrets", "org.freedesktop.Secret.Service",
                  "Unlock", GLib.Variant("(ao)", ([PATH],)), None, Gio.DBusCallFlags.NONE, 5000, None)
    if sys.argv[1] == "store":
        for name, value in CASES.items():
            Secret.password_store_sync(schema, {"case": name}, PATH, name, value, None)
        print("stored")
    else:
        got = {name: Secret.password_lookup_sync(schema, {"case": name}, None) for name in CASES}
        print("intact" if got == CASES else "lost")
except GLib.Error as error:
    print("lost" if sys.argv[1] == "read" else f"store failed: {error.message}")
PY
}

start_daemon
stored=$(client store)
[[ "$stored" == stored ]] || { echo "$stored"; kill "$daemon"; exit 0; }
sleep 1
kill "$daemon"; wait "$daemon" 2>/dev/null || true
start_daemon
client read
kill "$daemon"; wait "$daemon" 2>/dev/null || true
CASE
}

main() {
  [[ -x "$pristine" && -x "$patched" ]] || { echo "usage: $0 <pristine-daemon> <patched-daemon>" >&2; exit 2; }
  local before after
  before=$(run_case "$pristine")
  after=$(run_case "$patched")
  echo "pristine: $before"
  echo "patched: $after"
  [[ "$before" == lost && "$after" == intact ]] || { echo "FAIL: expected lost, then intact" >&2; exit 1; }
  echo "ok"
}

main "$@"
