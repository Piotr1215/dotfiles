"""Exercise the picker's keyboard controls in GTK under Xvfb."""

import shutil
import subprocess
from pathlib import Path

import pytest


ROOT = Path(__file__).resolve().parents[2]


def test_single_app_and_layout_editing_keys():
    xvfb_run = shutil.which("xvfb-run")
    if not xvfb_run:
        pytest.skip("xvfb-run is unavailable")
    if subprocess.run(["/usr/bin/python3", "-c", "import gi"], capture_output=True).returncode:
        pytest.skip("system PyGObject is unavailable")
    script = r'''import sys
from types import SimpleNamespace
from unittest.mock import Mock

sys.path.insert(0, "scripts")
import __layout_picker as ui
from __layout_picker_x11 import Window

live = Mock()
ui.LiveLayout = Mock(return_value=live)
windows = [Window(1, "Alacritty", "Terminal"), Window(2, "Chrome", "Browser"),
           Window(3, "LibreWolf", "Video"), Window(4, "Slack", "Chat"),
           Window(6, "Chrome", "Second browser")]
picker = ui.Picker((0, 0, 1200, 900), 0, 1, windows)
picker.grab_keyboard = Mock(return_value=False)
picker.place_popup()
control = ui.Gdk.ModifierType.CONTROL_MASK

def press(key, state=0):
    return picker.on_key(picker, SimpleNamespace(keyval=ui.Gdk.keyval_from_name(key), state=state, time=0))

def placed(*xids):
    assert tuple(placement[0] for placement in live.update.call_args.args[0]) == xids

def test_keys():
    assert press("a")
    live.update.assert_called_once_with([(1, 0, 0, 1200, 900)], [])
    assert press("c") and press("Tab")
    placed(2, 1)
    assert press("z", control)
    placed(1, 2)
    assert press("bar") and press("l") and press("s")
    placed(1, 2, 3, 4)
    assert [tile.get_children()[1].get_text() for tile in picker.preview.get_children()] == ["1", "4", "2", "3"]
    assert not press("2")
    assert press("2", control)
    placed(1, 2, 4)
    assert press("z", control)
    placed(1, 2, 3, 4)
    assert press("c", control)
    placed()
    assert picker.get_visible()
    assert press("z", control)
    placed(1, 2, 3, 4)
    assert press("S", ui.Gdk.ModifierType.SHIFT_MASK) and press("asciicircum")
    placed(1, 2, 3)
    assert live.update.call_args.args[1] == [(4, 40, 250, 400, 400)]
    assert press("asciicircum")
    placed(1, 2, 3, 4)
    assert live.update.call_args.args[1] == []
    assert press("c", control)
    assert press("c") and press("c") and press("s")
    placed(2, 6, 4)
    assert press("asciicircum")
    placed(2, 6)
    assert live.update.call_args.args[1] == [(4, 40, 250, 400, 400)]
    assert picker.floating_status.get_label() == "<b>^s  Slack</b>"
    assert press("asciicircum")
    placed(2, 6, 4)
    assert press("c", control)
    ui.launch_app = Mock()
    assert press("asciicircum") and press("z")
    ui.launch_app.assert_called_once_with("z")
    assert press("a") and press("c") and press("l") and press("s")
    assert press("Return")
    live.finish.assert_not_called()
    zoom = Window(5, "Zoom", "Video call")
    ui.snapshot = lambda: (0, 1, [*windows, zoom])
    ui.GLib.source_remove(picker.poll_source)
    picker.poll_launches()
    placed(1, 2, 3, 4)
    assert live.update.call_args.args[1] == [(5, 40, 250, 400, 400)]
    live.finish.assert_called_once_with(keep=True, focus=1, timestamp=0)

errors = []

def run_checks():
    try:
        test_keys()
    except Exception as error:
        errors.append(error)
        picker.destroy()
    return ui.GLib.SOURCE_REMOVE

ui.GLib.idle_add(run_checks)
ui.Gtk.main()
if errors:
    raise errors[0]
'''
    result = subprocess.run([xvfb_run, "-a", "/usr/bin/python3", "-c", script], cwd=ROOT,
                            capture_output=True, text=True, timeout=20)
    assert result.returncode == 0, result.stderr
