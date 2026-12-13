"""Exercise the picker's keyboard controls in GTK under Xvfb."""

import shutil
import subprocess
from pathlib import Path

import pytest


ROOT = Path(__file__).resolve().parents[2]


def run_gtk(script, *args):
    """Run a picker script under Xvfb with the system PyGObject."""
    xvfb_run = shutil.which("xvfb-run")
    if not xvfb_run:
        pytest.skip("xvfb-run is unavailable")
    if subprocess.run(["/usr/bin/python3", "-c", "import gi"], capture_output=True).returncode:
        pytest.skip("system PyGObject is unavailable")
    result = subprocess.run([xvfb_run, "-a", "/usr/bin/python3", "-c", script, *args], cwd=ROOT,
                            capture_output=True, text=True, timeout=20)
    assert result.returncode == 0, result.stderr


@pytest.mark.parametrize("close_key", ["Return", "Escape", "Replace"])
def test_single_app_and_layout_editing_keys(close_key):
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
    assert picker.window_counts["z"].get_text() == ui.LAUNCH_SYMBOL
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
        assert set(picker.settler.fresh) == {7}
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
    run_gtk(script, close_key)


def test_empty_grid_strip_hints_help_and_saved_layouts():
    script = r'''import json
import sys
import tempfile
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock

sys.path.insert(0, "scripts")
import __layout_picker as ui
from __layout_picker_saved import SavedLayout, load
from __layout_picker_x11 import Window

live = Mock()
ui.LiveLayout = Mock(return_value=live)
ui.launch_app = Mock()
saved_path = Path(tempfile.mkdtemp()) / "layouts.json"
saved_path.write_text(json.dumps([{"keys": "acc", "divider": 1}]))
windows = [Window(1, "Alacritty", "dotfiles"), Window(2, "Chrome", "GTK docs - Google Chrome"),
           Window(3, "LibreWolf", "Video - LibreWolf"), Window(4, "Codex", "ChatGPT")]
picker = ui.Picker((0, 0, 1200, 900), 0, 1, windows, saved_path=saved_path)
picker.grab_keyboard = Mock(return_value=False)
picker.place_popup()
control = ui.Gdk.ModifierType.CONTROL_MASK
shift = ui.Gdk.ModifierType.SHIFT_MASK

def press(key, state=0):
    return picker.on_key(picker, SimpleNamespace(keyval=ui.Gdk.keyval_from_name(key), state=state, time=0))

def texts(widget):
    if isinstance(widget, ui.Gtk.Label):
        return [widget.get_text()]
    if isinstance(widget, ui.Gtk.Container):
        return [text for child in widget.get_children() for text in texts(child)]
    return []

def strip():
    return " ".join(texts(picker.strip))

def hints():
    return " ".join(texts(picker.hints))

def placed(*xids):
    assert tuple(placement[0] for placement in live.update.call_args.args[0]) == xids

def test_flow():
    # Empty: the app grid fills the preview; saved layouts take the bar slot.
    assert picker.bar.get_visible_child_name() == "layouts"
    grid = texts(picker.preview)
    assert "Alacritty" in grid and "Zoom" in grid and ui.LAUNCH_SYMBOL in grid and "1" in grid
    assert "a │ c c" in texts(picker.saved_row)
    assert "Add or launch an app" in hints() and "Open a saved layout" in hints()
    assert texts(picker.keep_hint) == ["Esc", "Close"]

    # ? lists every shortcut; Esc hides the list and keeps the picker open.
    assert press("question", shift) and picker.help_panel.get_visible()
    assert "Ctrl+H J K L" in " ".join(texts(picker.help_panel))
    assert press("Escape") and not picker.help_panel.get_visible() and picker.get_visible()
    live.finish.assert_not_called()

    # 1 places the saved layout and launches the second Chrome it lacks.
    assert press("1")
    ui.launch_app.assert_called_once_with("c")
    assert [choice.key for choice in picker.selection.choices] == ["a", "c", "c"]
    assert picker.bar.get_visible_child_name() == "apps"
    assert strip() == "a │ c c"
    chrome = Window(5, "Chrome", "Mail - Google Chrome")
    ui.snapshot = lambda: (0, 1, [*windows, chrome])
    ui.GLib.source_remove(picker.poll_source)
    picker.poll_launches()
    placed(1, 2, 5)
    tiles = texts(picker.preview)
    assert "dotfiles" in tiles and "GTK docs" in tiles and "Mail" in tiles
    assert "Google Chrome" not in " ".join(tiles)
    assert "Undo" in hints() and texts(picker.keep_hint) == ["Esc", "Keep layout"]
    assert "in-layout" in picker.chips["c"].get_style_context().list_classes()
    assert "in-layout" not in picker.chips["l"].get_style_context().list_classes()

    # Tab swaps; the tiles ease to their new frames instead of jumping.
    assert press("Tab") is not None
    placed(1, 5, 2)
    assert picker.animation_source
    picker.animation_start -= 1
    assert picker.animation_step() == ui.GLib.SOURCE_REMOVE
    assert all(picker.tile_rects[identity] == target
               for identity, (_, _, target) in picker.animation.items())

    # Ctrl+number on an empty picker forgets a saved layout.
    assert press("c", control) and picker.bar.get_visible_child_name() == "layouts"
    assert press("1", control) and load(saved_path) == []
    assert "Layouts you keep" in " ".join(texts(picker.saved_row))

    # a | l d reads as Alacritty left, LibreWolf over Codex right.
    assert press("a") and press("bar") and press("l") and press("d")
    assert strip() == "a │ l d"
    assert "Remove split" in hints()
    assert press("Left") and picker.selection.target == 0
    assert all(edge.get_visible() for edge in picker.outline.edges)
    assert "Swap with tile" in hints() and "Remove split" in hints()
    selected = [child for child in picker.strip.get_children()
                if "selected" in child.get_style_context().list_classes()]
    assert [child.get_text() for child in selected] == ["a"]
    assert press("Right") and picker.selection.target != 0
    assert "Move selected window left" in hints()

    # Ctrl+S names the layout; letters go to the name, not to the layout.
    assert press("s", control) and picker.naming
    assert picker.footer.get_visible_child_name() == "name"
    assert press("f") is False
    picker.name_entry.set_text("Focus")
    assert press("Return") and not picker.naming and picker.get_visible()
    assert load(saved_path) == [SavedLayout("ald", 1, "Focus")]
    assert press("Escape")
    live.finish.assert_called_once()
    assert load(saved_path) == [SavedLayout("ald", 1, "Focus")]

errors = []

def run_checks():
    try:
        test_flow()
    except Exception as error:
        errors.append(error)
    finally:
        if picker.get_visible():
            picker.destroy()
    return ui.GLib.SOURCE_REMOVE

ui.GLib.idle_add(run_checks)
ui.Gtk.main()
if errors:
    raise errors[0]
'''
    run_gtk(script)


def test_keeping_a_layout_records_it_as_recent():
    script = r'''import sys
import tempfile
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock

sys.path.insert(0, "scripts")
import __layout_picker as ui
from __layout_picker_saved import SavedLayout, load
from __layout_picker_x11 import Window

ui.LiveLayout = Mock(return_value=Mock())
saved_path = Path(tempfile.mkdtemp()) / "state" / "layouts.json"
picker = ui.Picker((0, 0, 1200, 900), 0, 1, [Window(1, "Alacritty", "a"), Window(2, "Chrome", "c")],
                   saved_path=saved_path)
picker.grab_keyboard = Mock(return_value=False)
picker.place_popup()

def press(key):
    return picker.on_key(picker, SimpleNamespace(keyval=ui.Gdk.keyval_from_name(key), state=0, time=0))

errors = []

def run_checks():
    try:
        assert press("c") and press("a") and press("Escape")
        assert load(saved_path) == [SavedLayout("ca", None)]
    except Exception as error:
        errors.append(error)
        picker.destroy()
    return ui.GLib.SOURCE_REMOVE

ui.GLib.idle_add(run_checks)
ui.Gtk.main()
if errors:
    raise errors[0]
'''
    run_gtk(script)


def test_settler_places_again_only_windows_that_moved_away():
    script = r'''import sys
import time
from types import SimpleNamespace
from unittest.mock import Mock

sys.path.insert(0, "scripts")
import __layout_picker as ui

calls = []
ui.tile_xid = lambda xid, *rect: calls.append((xid, *rect))
geometry = {7: (1920, 0, 1920, 2160), 8: (0, 0, 1920, 1080)}
after = Mock()
settler = ui.Settler(SimpleNamespace(geometry=geometry.get))
settler.watch({7, 9})
ui.GLib.source_remove(settler.source)

# Not placed yet: keep watching, touch nothing.
assert settler.step() == ui.GLib.SOURCE_CONTINUE and calls == []

# Launched into the bottom row, but the app reopened on the right half;
# window 9 closed before it settled.
settler.place([(7, 0, 1080, 3840, 1080), (8, 0, 0, 1920, 1080), (9, 1920, 0, 1920, 1080)],
              focus=8, after=after)
settler.step()
assert calls == [(7, 0, 1080, 3840, 1080), (8, 0, 0, 1920, 1080)]
after.assert_called_once()

# In place apart from a client-side shadow: leave it alone.
calls.clear()
geometry[7] = (-24, 1060, 3888, 1128)
settler.step()
assert calls == []

# The closed window was dropped; an expired watch ends the rest.
assert set(settler.fresh) == {7}
settler.fresh[7] = time.monotonic() - 1
assert settler.step() == ui.GLib.SOURCE_REMOVE and settler.fresh == {} and settler.source == 0
'''
    run_gtk(script)


def test_every_app_gets_a_distinct_icon_even_without_a_themed_one():
    script = r'''import sys
from unittest.mock import Mock

sys.path.insert(0, "scripts")
import __layout_picker as ui
from __layout_picker_x11 import Window

live = Mock()
ui.LiveLayout = Mock(return_value=live)
ui.icon_candidates = lambda key: (ui.Gio.ThemedIcon.new("no-such-icon-anywhere"),)
picker = ui.Picker((0, 0, 1200, 900), 0, 1, [Window(1, "Alacritty", "x")])

# A running window lends its own icon.
live.icon.return_value = ui.GdkPixbuf.Pixbuf.new(ui.GdkPixbuf.Colorspace.RGB, True, 8, 64, 64)
assert isinstance(picker.app_icon("a", 40), ui.Gtk.Image)
live.icon.assert_called_with(1)

# No window and no theme icon: a letter tile, each app in its own color.
live.icon.return_value = None
tiles = [picker.app_icon(key, 40) for key in ui.APPS]
assert all(isinstance(tile, ui.Gtk.Label) for tile in tiles)
assert [tile.get_text() for tile in tiles[:3]] == ["A", "C", "L"]
hues = [next(c for c in tile.get_style_context().list_classes() if c.startswith("hue-")) for tile in tiles]
assert hues[:ui.MONOGRAM_HUES] == [f"hue-{n}" for n in range(ui.MONOGRAM_HUES)]
picker.destroy()
'''
    run_gtk(script)


@pytest.mark.parametrize(("geometry", "expected"), [
    ((0, 1080, 3840, 1080), False),
    ((-24, 1060, 3888, 1128), False),
    ((1920, 0, 1920, 2160), True),
    ((0, 1080, 1920, 1080), True),
    ((60, 1080, 3840, 1080), True),
])
def test_drift_ignores_shadows_but_not_moves(geometry, expected):
    script = f"""import sys
sys.path.insert(0, "scripts")
import __layout_picker as ui
assert ui.drifted({geometry!r}, (0, 1080, 3840, 1080)) is {expected!r}
"""
    run_gtk(script)
