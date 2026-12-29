# gnome-keyring fixes

Two local patches to Ubuntu's gnome-keyring 46.1 (`46.1-2ubuntu0.2`): `fix-missing-client-crash.patch` and `fix-multiline-secret.patch`. Upstream main has the crash code too, with no fix.

## The crash

The daemon died with SIGTRAP on 5 Dec, and twice on 10 Dec, each time on a Secret Service `OpenSession` call:

```
gkd_secret_service_get_pkcs11_session: assertion 'client' failed
aes_negotiate: assertion 'session' failed
gkd_secret_service_publish_dispatch: assertion 'client' failed
g_variant_new: expected GVariant of type 'v' but received value has type '(null)'
```

The service keeps a record per D-Bus caller. When the caller's record is missing, the key negotiation gives up without setting an error, and `service_method_open_session` completes the call with a NULL output variant, which `g_variant_new` treats as fatal. All three crashes were dh sessions, the algorithm Codex's MCP credential lookups use, and for those clients `OpenSession` is the first call on a new connection. How the record goes missing is not proven. The patch does not depend on it: it recreates the record for a live caller, and never completes `OpenSession` without output.

## The unreadable keyring

A plain-text keyring wrote every UTF-8 secret raw. On 28 Dec Aeri (ytm-rs) stored its Last.fm login, two lines in one secret, and the daemon could no longer read `Default_keyring.keyring`. It kept the logins in memory and logged `keyring was in an invalid or unrecognized format` until the next boot, when every login in the file was missing and Bitwarden signed itself out. The patch stores a secret with a control character, a backslash or outer spaces as hex, which the daemon already reads.

To repair a broken file, first copy it, then remove the `[N]` and `[N:attributeM]` sections of the entry with the stray line, put the file back, and run `systemctl --user restart gnome-keyring-daemon.service`. Then call `Unlock` on both collections and run `gnome-keyring-daemon --start --components=ssh`, since the restart locks them and drops the SSH socket.

## Build, test, install

```sh
scripts/__build_gnome_keyring.sh            # build in ubuntu:24.04, output in ~/.cache/gnome-keyring-build
scripts/__build_gnome_keyring.sh --install  # build, run the regression test, then sudo apt install
systemctl --user restart gnome-keyring-daemon.service
```

The package version is `46.1-2ubuntu0.2+serval2`. It sorts above the stock build, so a newer Ubuntu update replaces it. If that update lacks the fix, rerun the script.

`tests/shell/gnome_keyring_missing_client_test.sh` runs the pristine and patched daemons under gdb on a private bus with a temporary HOME. At the entry to `gkd_secret_service_get_pkcs11_session` it empties the client table. The pristine daemon must die with SIGTRAP, and the patched one must answer and stay up.

`tests/shell/gnome_keyring_multiline_secret_test.sh` stores five secrets, restarts the daemon and reads them back. The pristine daemon must lose them, and the patched one must return them unchanged.
