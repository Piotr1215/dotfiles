"""Exercise the picker's keyboard controls in GTK under Xvfb."""

import shutil
import subprocess
from pathlib import Path

import pytest


ROOT = Path(__file__).resolve().parents[2]


@pytest.mark.parametrize("close_key", ["Return", "Escape", "Replace"])
def test_single_app_and_layout_editing_keys(close_key):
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
           Window(5, "Chrome", "Second browser"), Window(6, "Chrome", "Third browser")]
picker = ui.Picker((0, 0, 1200, 900), 0, 1, windows)
picker.grab_keyboard = Mock(return_value=False)
picker.place_popup()
control = ui.Gdk.ModifierType.CONTROL_MASK
shift = ui.Gdk.ModifierType.SHIFT_MASK

def press(key, state=0):
    return picker.on_key(picker, SimpleNamespace(keyval=ui.Gdk.keyval_from_name(key), state=state, time=0))

def placed(*xids):
    assert tuple(placement[0] for placement in live.update.call_args.args[0]) == xids

def test_keys():
    assert picker.window_counts["c"].get_text() == "3"
    assert picker.window_counts["a"].get_text() == "1"
    assert picker.window_counts["z"].get_text() == "0"
    assert press("a")
    live.update.assert_called_once_with([(1, 0, 0, 1200, 900)])
    assert press("c") and press("Tab")
    placed(2, 1)
    assert press("z", control)
    placed(1, 2)
    assert press("c", control)
    assert press("a") and press("bar") and press("c") and press("l") and press("s")
    placed(1, 2, 3, 4)
    assert [tile.get_children()[1].get_text() for tile in picker.preview.get_children()] == ["1", "2", "3", "4"]
    assert not press("9")
    assert press("2", control)
    placed(1, 3, 4)
    assert press("z", control)
    placed(1, 2, 3, 4)
    assert press("c", control)
    placed()
    assert picker.get_visible()
    assert press("z", control)
    placed(1, 2, 3, 4)
    assert not press("asciicircum")
    assert press("k", control) and picker.selection.target == 2
    assert press("1")
    placed(3, 2, 1, 4)
    assert press("C", shift)
    placed(5, 2, 1, 4)
    assert picker.selection.target == 0
    assert press("z", control)
    placed(3, 2, 1, 4)
    assert press("c", control)
    assert press("c") and press("c") and press("h", control) and press("l")
    placed(2, 5, 3)
    close_key = sys.argv[1]
    focus = 3
    if close_key == "Return":
        assert press("bar")
        placed(3, 2, 5)
        assert picker.selection.target == 0
        assert live.update.call_args.args[0][0] == (3, 0, 0, 400, 900)
        assert press("bar") and picker.selection.divider is None
    elif close_key == "Escape":
        count = live.update.call_count
        assert press("Up") and picker.selection.target == 0
        assert press("Right") and picker.selection.target == 1
        assert press("Left") and picker.selection.target == 0
        assert press("Down") and picker.selection.target == 2
        assert press("Up") and press("l", control)
        assert live.update.call_count == count
        assert press("1")
        placed(5, 2, 3)
        focus = 5
    if close_key == "Replace":
        assert press("Up") and picker.selection.target == 0
        ui.launch_app = Mock()
        assert press("D", shift)
        placed(2, 5, 3)
        ui.launch_app.assert_called_once_with("d")
        assert press("Return") and picker.get_visible()
        codex = Window(7, "Codex", "Codex")
        ui.snapshot = lambda: (0, 1, [*windows, codex])
        ui.GLib.source_remove(picker.poll_source)
        picker.poll_launches()
        placed(7, 5, 3)
        focus = 7
    else:
        assert press(close_key)
    live.finish.assert_called_once_with(keep=True, focus=focus, timestamp=0)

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
    result = subprocess.run([xvfb_run, "-a", "/usr/bin/python3", "-c", script, close_key], cwd=ROOT,
                            capture_output=True, text=True, timeout=20)
    assert result.returncode == 0, result.stderr
