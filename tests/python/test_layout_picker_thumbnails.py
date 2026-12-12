"""Exercise Composite capture against disposable windows under Xvfb."""

import shutil
import subprocess
import sys
from pathlib import Path

import pytest


ROOT = Path(__file__).resolve().parents[2]


def test_composite_capture_reads_occluded_window_pixels():
    xvfb_run = shutil.which("xvfb-run")
    if not xvfb_run:
        pytest.skip("xvfb-run is unavailable")
    interpreters = [candidate for candidate in ("/usr/bin/python3", sys.executable)
                    if Path(candidate).exists()]
    python = next((candidate for candidate in interpreters if subprocess.run(
        [candidate, "-c", "import Xlib, gi"], capture_output=True,
    ).returncode == 0), None)
    if not python:
        pytest.skip("python-xlib or PyGObject is unavailable")
    script = r'''import importlib.util
from pathlib import Path
from Xlib import X, display
from Xlib.ext import composite

path = Path("scripts/__layout_picker_thumbnails.py")
spec = importlib.util.spec_from_file_location("picker_thumbnails", path)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
dpy = display.Display()
screen = dpy.screen()
root = screen.root
target = root.create_window(10, 10, 160, 100, 0, screen.root_depth,
                            X.InputOutput, X.CopyFromParent,
                            background_pixel=0xff0000, override_redirect=True)
target.map(); dpy.sync()
target.composite_redirect_window(composite.RedirectManual); dpy.sync()
cover = root.create_window(10, 10, 160, 100, 0, screen.root_depth,
                           X.InputOutput, X.CopyFromParent,
                           background_pixel=0x00ff00, override_redirect=True)
cover.map(); dpy.sync()
capture = module.WindowThumbnails()
pixbuf = capture.get(target.id, 80, 80)
assert pixbuf is not None, "Composite capture returned no preview"
assert (pixbuf.get_width(), pixbuf.get_height()) == (80, 50)
assert list(pixbuf.get_pixels()[:3]) == [255, 0, 0], "captured cover instead of target"
capture.close(); cover.destroy(); target.destroy(); dpy.close()
'''
    result = subprocess.run(
        [xvfb_run, "-a", python, "-c", script], cwd=ROOT,
        capture_output=True, text=True, timeout=20,
    )
    if result.returncode and any(
        message in result.stderr for message in (
            "No module named 'Xlib'", "No module named 'gi'", "cannot open display",
        )
    ):
        pytest.skip(f"optional X11 preview dependencies unavailable: {result.stderr.strip()}")
    assert result.returncode == 0, result.stderr
