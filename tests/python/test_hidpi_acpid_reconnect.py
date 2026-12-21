"""hidpi-daemon's acpid listener reconnects instead of spinning when acpid goes away.

21 Dec 2026: a power test stopped acpid, and Pop's hidpi-daemon held a full core
for 30 minutes reading EOF from the dead socket (52,000 empty recvfrom a second).
patches/hidpi-daemon/usercustomize.py replaces the listener; these tests run it
against a throwaway acpid socket and check the import hook on a fake module.
"""
import importlib.util
import os
import resource
import socket
import subprocess
import sys
import threading
import time
from pathlib import Path

import pytest

PATCH_DIR = Path(__file__).resolve().parents[2] / "patches" / "hidpi-daemon"
REAL_MODULE = Path("/usr/lib/python3/dist-packages/hidpidaemon/hidpidaemon2.py")


@pytest.fixture
def patch_module(monkeypatch):
    before = list(sys.meta_path)
    spec = importlib.util.spec_from_file_location("hidpi_acpid_patch", PATCH_DIR / "usercustomize.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    sys.meta_path[:] = before
    return module


class FakeDaemon:
    def __init__(self):
        self.lid_opens = 0

    def notification_update_scaling(self):
        self.lid_opens += 1


def serve(path):
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server.bind(str(path))
    server.listen(1)
    server.settimeout(5)
    return server


def wait_for(predicate, seconds=5.0):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if predicate():
            return True
        time.sleep(0.02)
    return predicate()


def test_listener_reconnects_after_acpid_restart_without_spinning(patch_module, tmp_path):
    sock_path = tmp_path / "acpid.socket"
    patch_module.ACPID_SOCKET = str(sock_path)
    patch_module.RETRY_SECONDS = 0.05
    daemon = FakeDaemon()

    server = serve(sock_path)
    threading.Thread(target=patch_module.acpid_listen, args=(daemon,), daemon=True).start()
    conn, _ = server.accept()
    conn.sendall(b"button/lid LID close\nbutton/lid LID open\n")
    assert wait_for(lambda: daemon.lid_opens == 1)

    # acpid stops: the connection closes and the socket file goes away.
    conn.close()
    server.close()
    sock_path.unlink()
    start = resource.getrusage(resource.RUSAGE_SELF)
    time.sleep(0.6)
    end = resource.getrusage(resource.RUSAGE_SELF)
    cpu = (end.ru_utime - start.ru_utime) + (end.ru_stime - start.ru_stime)
    assert cpu < 0.2, f"listener burned {cpu:.2f}s CPU in 0.6s while acpid was down"

    # acpid comes back: the listener connects again and still sees lid events.
    server = serve(sock_path)
    conn, _ = server.accept()
    conn.sendall(b"button/lid LID open\n")
    assert wait_for(lambda: daemon.lid_opens == 2)
    conn.close()
    server.close()


def test_listener_ignores_other_and_short_events(patch_module, tmp_path):
    sock_path = tmp_path / "acpid.socket"
    patch_module.ACPID_SOCKET = str(sock_path)
    patch_module.RETRY_SECONDS = 0.05
    daemon = FakeDaemon()
    server = serve(sock_path)
    threading.Thread(target=patch_module.acpid_listen, args=(daemon,), daemon=True).start()
    conn, _ = server.accept()
    conn.sendall(b"ac_adapter ACPI0003:00 00000080 00000001\nbutton/lid\n\nbutton/lid LID open\n")
    assert wait_for(lambda: daemon.lid_opens == 1)
    time.sleep(0.1)
    assert daemon.lid_opens == 1
    conn.close()
    server.close()


def run_with_patch(tmp_path, module_source, code):
    pkg = tmp_path / "fake" / "hidpidaemon"
    pkg.mkdir(parents=True)
    (pkg / "__init__.py").write_text("")
    (pkg / "hidpidaemon2.py").write_text(module_source)
    env = dict(os.environ, PYTHONPATH=f"{PATCH_DIR}{os.pathsep}{tmp_path / 'fake'}")
    env.pop("PYTHONNOUSERSITE", None)
    return subprocess.run([sys.executable, "-c", code], env=env, capture_output=True, text=True, timeout=30)


def test_usercustomize_patches_hidpidaemon2_on_import(tmp_path):
    result = run_with_patch(
        tmp_path,
        "class HiDPIAutoscaling:\n    def acpid_listen(self):\n        return 'pristine'\n",
        "import sys, usercustomize\n"
        "from hidpidaemon import hidpidaemon2 as m\n"
        "print(m.HiDPIAutoscaling.acpid_listen is usercustomize.acpid_listen)\n",
    )
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "True"


def test_missing_class_still_imports_and_warns(tmp_path):
    result = run_with_patch(tmp_path, "VALUE = 1\n", "from hidpidaemon import hidpidaemon2 as m\nprint(m.VALUE)\n")
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "1"
    assert "not applied" in result.stderr


@pytest.mark.skipif(not REAL_MODULE.exists(), reason="Pop hidpi-daemon not installed")
def test_patch_applies_to_installed_hidpidaemon2():
    env = dict(os.environ, PYTHONPATH=str(PATCH_DIR))
    env.pop("PYTHONNOUSERSITE", None)
    env.pop("DISPLAY", None)
    code = (
        "import usercustomize\n"
        "from hidpidaemon import hidpidaemon2 as m\n"
        "print(m.HiDPIAutoscaling.acpid_listen is usercustomize.acpid_listen)\n"
    )
    result = subprocess.run([sys.executable, "-c", code], env=env, capture_output=True, text=True, timeout=60)
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "True"
