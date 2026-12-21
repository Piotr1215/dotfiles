"""Reconnect hidpi-daemon's acpid listener instead of spinning on EOF.

Loaded only by hidpi-daemon, through PYTHONPATH in its autostart override
(.config/autostart/hidpi-daemon.desktop). Pop's hidpidaemon2 reads
/var/run/acpid.socket in a bare `while True: s.recv(4096)` loop. Once acpid
stops, recv returns b"" forever and the thread holds a full core: on 21 Dec
2026, 52,000 empty reads a second for 30 minutes after a power test stopped
acpid. The replacement below reconnects, pausing between tries, until acpid
is back. See README.md beside this file.
"""
import importlib.abc
import importlib.machinery
import logging
import socket
import sys
import time

TARGET = "hidpidaemon.hidpidaemon2"
ACPID_SOCKET = "/var/run/acpid.socket"
RETRY_SECONDS = 5

log = logging.getLogger("hidpi-acpid-reconnect")


def acpid_listen(self):
    """Rescale on lid open, as upstream does, and reconnect whenever acpid goes away."""
    while True:
        try:
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
                s.connect(ACPID_SOCKET)
                while True:
                    data = s.recv(4096)
                    if not data:
                        break
                    for line in data.decode("utf-8", "replace").split("\n"):
                        event = line.split(" ")
                        if event[0] == "button/lid" and len(event) > 2 and event[2] == "open":
                            self.notification_update_scaling()
        except OSError:
            pass
        time.sleep(RETRY_SECONDS)


def _patch(module):
    """Swap in the reconnecting listener, or warn and leave the module as it is."""
    cls = getattr(module, "HiDPIAutoscaling", None)
    if cls is None or not hasattr(cls, "acpid_listen"):
        log.warning("hidpidaemon2 has no HiDPIAutoscaling.acpid_listen; acpid reconnect patch not applied")
        return
    cls.acpid_listen = acpid_listen


class _PatchOnImport(importlib.abc.MetaPathFinder):
    """Patch hidpidaemon2 right after it loads, so the daemon keeps its own import order."""

    def find_spec(self, name, path, target=None):
        if name != TARGET:
            return None
        spec = importlib.machinery.PathFinder.find_spec(name, path)
        if spec is None or spec.loader is None:
            return spec
        load = spec.loader.exec_module

        def exec_module(module):
            load(module)
            _patch(module)

        spec.loader.exec_module = exec_module
        return spec


sys.meta_path.insert(0, _PatchOnImport())
