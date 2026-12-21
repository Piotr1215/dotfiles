# hidpi-daemon: reconnect to acpid

Pop's `hidpi-daemon` (package `hidpi-daemon`, `/usr/lib/python3/dist-packages/hidpidaemon/hidpidaemon2.py`) listens for lid events on `/var/run/acpid.socket` in a thread that loops on `recv` with no end-of-file check. When acpid stops or restarts, that thread reads empty data forever and holds a full core. On 21 Dec 2026 a power test stopped acpid at 19:47; the daemon then made about 52,000 empty `recvfrom` calls a second for 30 minutes, until it was restarted. Restarting acpid does not help: the daemon never reconnects.

`usercustomize.py` replaces `HiDPIAutoscaling.acpid_listen` with a listener that reconnects every 5 seconds until acpid is back, and otherwise handles lid events as upstream does. Python imports `usercustomize` from `PYTHONPATH` at start, and the file only hooks the import of `hidpidaemon.hidpidaemon2`, so it touches nothing else. If upstream renames the class or method, the daemon starts unpatched and logs `acpid reconnect patch not applied`.

`.config/autostart/hidpi-daemon.desktop` (linked into `~/.config/autostart`) overrides `/etc/xdg/autostart/hidpi-daemon.desktop` with the same entry plus `PYTHONPATH`. No package file changes, so package upgrades still land.

Test: `python3 -m pytest -q tests/python/test_hidpi_acpid_reconnect.py`. To check the running daemon, `tr '\0' '\n' < /proc/$(pgrep -f hidpi-daemon/hidpi-daemon)/environ | rg PYTHONPATH`, then `sudo systemctl restart acpid.service` and confirm with `pidstat -u -p <pid> 5 1` that it stays near 0% and reconnects (`ss -xp` shows its socket paired with `/run/acpid.socket`).
