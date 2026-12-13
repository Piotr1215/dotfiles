"""Exercise the picker's keyboard controls in GTK under Xvfb."""

import shutil
import subprocess
from pathlib import Path

import pytest


ROOT = Path(__file__).resolve().parents[2]


def run_gtk(script, *args, screen=None):
    """Run a picker script under Xvfb with the system PyGObject."""
    xvfb_run = shutil.which("xvfb-run")
    if not xvfb_run:
        pytest.skip("xvfb-run is unavailable")
    if subprocess.run(["/usr/bin/python3", "-c", "import gi"], capture_output=True).returncode:
        pytest.skip("system PyGObject is unavailable")
    display = ["-s", f"-screen 0 {screen}"] if screen else []
    result = subprocess.run([xvfb_run, "-a", *display, "/usr/bin/python3", "-c", script, *args], cwd=ROOT,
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
    assert [tile.get_children()[-1].get_text() for tile in picker.preview.get_children()] == ["1", "2", "3", "4"]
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
        # Return closes the popup at once; Codex is placed when it shows up.
        assert press("Return") and not picker.get_visible() and picker.background
        live.finish.assert_not_called()
        codex = Window(7, "Codex", "Codex")
        ui.snapshot = lambda: (0, 1, [*windows, codex])
        ui.GLib.source_remove(picker.poll_source)
        picker.poll_launches()
        placed(7, 5, 3)
        assert set(picker.settler.fresh) == {7}
        assert not picker.get_visible()
        kept = live.finish.call_args.kwargs
        assert kept["keep"] and kept["focus"] == 7 and kept["timestamp"] > 0
        return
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
    assert picker.saved_row.get_visible() and not picker.key_row.get_visible()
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
    assert picker.key_row.get_visible() and not picker.saved_row.get_visible()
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
    assert press("c", control) and picker.saved_row.get_visible() and not picker.key_row.get_visible()
    kept = load(saved_path)
    assert press("1", control) and load(saved_path) == []
    assert "Layouts you keep" in " ".join(texts(picker.saved_row))
    # A press too many is undone like any edit: Ctrl+Z puts the layout back.
    assert "Ctrl+Z brings it back" in picker.status.get_text()
    assert "Undo" in hints()
    assert press("z", control) and load(saved_path) == kept and picker.saved == kept
    assert "Layouts you keep" not in " ".join(texts(picker.saved_row))
    assert press("1", control) and load(saved_path) == []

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


def test_unregistered_windows_get_a_key_and_saved_layouts_use_the_app_identity():
    script = r"""
import os
from pathlib import Path
from tempfile import TemporaryDirectory

data = TemporaryDirectory()
os.environ["XDG_DATA_HOME"] = data.name
app_dir = Path(data.name) / "applications"
app_dir.mkdir()
(app_dir / "org.example.Sheet.desktop").write_text(
    "[Desktop Entry]\nType=Application\nName=Office Sheet\nExec=/bin/true\nStartupWMClass=test-sheet\n")
""" + PICKER_HARNESS + r"""
from __layout_picker_apps import ApplicationKeys
from __layout_picker_saved import load

terminal = Window(1, "Alacritty", "dotfiles")
sheets = [Window(2, "test-sheet", "First", wm_class="test-sheet"),
          Window(3, "test-sheet", "Second", wm_class="test-sheet")]
key = "desktop:org.example.Sheet.desktop"
saved_path = Path(data.name) / "layouts.json"

def check():
    picker = make([terminal], saved_path=saved_path, on_close=lambda: None)
    ui.snapshot = lambda: (0, 1, [terminal, *sheets])
    picker.rescan()
    letter = picker.app_keys.letters[key]
    assert letter not in ui.APPS
    assert "Office Sheet" in texts(picker.cards)
    assert picker.window_counts[key].get_text() == "2"
    assert press(picker, "a") and press(picker, letter) and press(picker, letter)
    placed(1, 2, 3)
    assert [choice.key for choice in picker.selection.choices] == ["a", key, key]
    assert press(picker, "Escape")
    assert load(saved_path)[0].keys == ("a", key, key)

    assigned = ApplicationKeys()
    assigned.update({"wm:office": [Window(4, "Office", "Unrelated")]})
    picker = make([terminal, *sheets, Window(4, "Office", "Unrelated")],
                  saved_path=saved_path, app_keys=assigned)
    assert picker.app_keys.letters[key] != letter
    assert press(picker, "1")
    placed(1, 2, 3)
    ui.launch_app.assert_not_called()
    ui.snapshot = lambda: (0, 1, [terminal])
    picker.rescan()
    placed(1)
    assert key not in picker.chips and key not in picker.app_keys.letters
    picker.destroy()

run(check)
"""
    run_gtk(script)


@pytest.mark.parametrize("with_calc", ["yes", "no"])
def test_app_cards_show_full_names_without_stretching(with_calc):
    script = PICKER_HARNESS + r"""
import time

windows = [Window(1, "Alacritty", "dotfiles")]
if sys.argv[1] == "yes":
    windows.append(Window(2, "LibreOffice Calc", "Budget", wm_class="libreoffice-calc"))

def names(widget):
    if isinstance(widget, ui.Gtk.Label) and widget.get_style_context().has_class("name"):
        yield widget
    elif isinstance(widget, ui.Gtk.Container):
        for child in widget.get_children():
            yield from names(child)

def check():
    picker = make(windows, area=(0, 0, 3840, 2160))
    end = time.monotonic() + 0.3
    while time.monotonic() < end:
        ui.Gtk.main_iteration_do(False)
        time.sleep(0.005)
    cards = picker.cards.get_children()
    labels = list(names(picker.cards))
    assert len(cards) == len(labels) == (11 if sys.argv[1] == "yes" else 10)
    assert {label.get_text() for label in labels} >= {"Alacritty", "Chrome", "LibreWolf", "Reply Desk"}
    assert all(not label.get_layout().is_ellipsized() for label in labels), [
        (label.get_text(), label.get_allocated_width()) for label in labels
        if label.get_layout().is_ellipsized()
    ]
    for card in cards:
        size = card.get_allocation()
        assert size.height <= size.width, (size.width, size.height)
    picker.destroy()

run(check)
"""
    run_gtk(script, with_calc)


def test_excess_running_apps_are_clickable_within_a_small_popup():
    script = PICKER_HARNESS + r"""
area = (0, 0, 1024, 640)
windows = [Window(1, "Alacritty", "dotfiles")]
windows += [Window(number, "extra-wide-viewer-application-" + str(number), "Notes")
            for number in range(2, 32)]

def check():
    picker = make(windows, area=area)
    preferred = picker.get_preferred_size()[1]
    assert preferred.width <= area[2] - 2 * ui.SCREEN_MARGIN
    assert preferred.height <= area[3] - 2 * ui.SCREEN_MARGIN
    assert len(picker.cards.get_children()) == 40
    key = next(key for key, letter in picker.app_keys.letters.items() if letter is None)
    index = tuple(picker.app_keys.letters).index(key)
    picker.cards.get_children()[index].get_child().clicked()
    assert picker.selection.choices[0].key == key
    assert picker.get_preferred_width()[1] <= area[2] - 2 * ui.SCREEN_MARGIN
    picker.destroy()

run(check)
"""
    run_gtk(script)


def test_long_window_title_cannot_widen_the_preview():
    script = PICKER_HARNESS + r"""
import time

css = ui.Gtk.CssProvider()
css.load_from_data(b".picker .tile-primary { font-size: 23px; }")
ui.Gtk.StyleContext.add_provider_for_screen(ui.Gdk.Screen.get_default(), css,
                                            ui.Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION + 1)
title = "Review " + "Large lettering " * 25 + "- Google Chrome"
windows = [Window(1, "Alacritty", "Alacritty"), Window(2, "Chrome", title),
           Window(3, "LibreOffice Calc", "Budget", wm_class="libreoffice-calc")]

def title_label(widget):
    if isinstance(widget, ui.Gtk.Label) and widget.get_style_context().has_class("tile-primary"):
        return widget
    if isinstance(widget, ui.Gtk.Container):
        for child in widget.get_children():
            if found := title_label(child):
                return found

def check():
    picker = make(windows, area=(0, 0, 3840, 2160))
    assert press(picker, "a") and press(picker, "c")
    end = time.monotonic() + 0.3
    while time.monotonic() < end:
        ui.Gtk.main_iteration_do(False)
        time.sleep(0.005)

    left, right = picker.preview.get_children()
    left_x, _ = left.translate_coordinates(picker.preview, 0, 0)
    right_x, _ = right.translate_coordinates(picker.preview, 0, 0)
    gap = picker.preview.get_allocated_width() - right_x - right.get_allocated_width()
    assert gap == left_x == 4, (gap, left_x)
    detail = title_label(right)
    x, _ = detail.translate_coordinates(right, 0, 0)
    assert 0 < x < x + detail.get_allocated_width() <= right.get_allocated_width()
    assert detail.get_layout().is_ellipsized()

    def background(tile):
        x, y = tile.translate_coordinates(picker, 8, 90)
        pixel = ui.Gdk.pixbuf_get_from_window(picker.get_window(), x, y, 1, 1)
        return pixel.get_pixels()

    assert background(left) != background(right)
    picker.destroy()

run(check)
"""
    run_gtk(script, screen="3840x2160x24")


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


PICKER_HARNESS = r"""import json
import sys
import tempfile
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock

sys.path.insert(0, "scripts")
import __layout_picker as ui
from __layout_picker_x11 import Window

live = Mock()
ui.LiveLayout = Mock(return_value=live)
ui.launch_app = Mock()
shift = ui.Gdk.ModifierType.SHIFT_MASK

def make(windows, area=(0, 0, 1200, 900), **options):
    picker = ui.Picker(area, 0, windows[0].xid, windows, **options)
    picker.grab_keyboard = Mock(return_value=False)
    picker.place_popup()
    return picker

def press(picker, key, state=0):
    return picker.on_key(picker, SimpleNamespace(keyval=ui.Gdk.keyval_from_name(key), state=state, time=0))

def placed(*xids):
    assert tuple(placement[0] for placement in live.update.call_args.args[0]) == xids

def texts(widget):
    if isinstance(widget, ui.Gtk.Label):
        return [widget.get_text()]
    if isinstance(widget, ui.Gtk.Container):
        return [text for child in widget.get_children() for text in texts(child)]
    return []

errors = []

def run(check):
    def step():
        try:
            check()
        except Exception as error:
            errors.append(error)
        finally:
            ui.Gtk.main_quit()
        return ui.GLib.SOURCE_REMOVE
    ui.GLib.idle_add(step)
    ui.Gtk.main()
    if errors:
        raise errors[0]
"""


def test_esc_while_an_app_launches_closes_now_and_places_it_later():
    script = PICKER_HARNESS + r"""
windows = [Window(1, "Chrome", "Inbox")]

def check():
    picker = make(windows, on_close=lambda: None)
    assert press(picker, "c") and press(picker, "z")
    placed(1)
    # Esc frees the keyboard and hides the popup; Zoom is still on its way.
    seat = Mock()
    picker.keyboard_seat = seat
    assert press(picker, "Escape") and not picker.get_visible() and picker.background
    seat.ungrab.assert_called_once()
    live.finish.assert_not_called()
    # Opening the picker again brings the same layout back, still waiting.
    ui.snapshot = lambda: (0, 1, windows)
    assert picker.resume((0, 0, 1200, 900)) and picker.get_visible() and not picker.background
    assert "Opening…" in texts(picker.preview)
    assert press(picker, "Escape") and not picker.get_visible()
    # Zoom shows up: both windows take their tiles and the layout is kept.
    zoom = Window(2, "Zoom", "Design call")
    ui.snapshot = lambda: (0, 1, [*windows, zoom])
    ui.GLib.source_remove(picker.poll_source)
    picker.poll_launches()
    placed(1, 2)
    assert live.finish.call_args.kwargs["focus"] == 2 and picker.kept

def check_other_screen():
    live.reset_mock()
    picker = make(windows, on_close=lambda: None)
    assert press(picker, "c") and press(picker, "z") and press(picker, "Escape")
    # The picker opens on another screen: keep what is placed, stop waiting.
    assert not picker.resume((1200, 0, 1200, 900))
    assert picker.kept and [choice.key for choice in picker.selection.choices] == ["c"]
    live.finish.assert_called_once()

run(check)
run(check_other_screen)
"""
    run_gtk(script)


def test_a_failed_launch_keeps_the_recalled_layout_editable():
    script = PICKER_HARNESS + r"""
windows = [Window(1, "LibreWolf", "GTK docs - LibreWolf"), Window(2, "Zoom", "Design call"),
           Window(3, "Alacritty", "dotfiles")]

def check():
    picker = make(windows)
    picker.selection = ui.Selection.from_keys("lz", 1, picker.groups())
    picker.selection.target = 1
    picker.refresh()
    ui.launch_app = Mock(side_effect=RuntimeError("Reply Desk is not installed."))
    assert press(picker, "r")
    assert [choice.key for choice in picker.selection.choices] == ["l", "z"]
    assert picker.selection.target == 1
    assert "Add a window" in texts(picker.hints) and texts(picker.keep_hint) == ["Esc", "Keep layout"]
    assert press(picker, "A", shift)
    placed(1, 3)
    picker.destroy()

run(check)
"""
    run_gtk(script)


def test_counts_and_tiles_follow_windows_closing():
    script = PICKER_HARNESS + r"""
windows = [Window(1, "Alacritty", "one"), Window(2, "Alacritty", "two"), Window(3, "Alacritty", "three"),
           Window(4, "Chrome", "Inbox")]

def check():
    picker = make(windows)
    assert picker.window_counts["a"].get_text() == "3"
    assert press(picker, "a") and press(picker, "c")
    placed(1, 4)
    # The placed terminal exits: its tile takes the next free terminal.
    ui.snapshot = lambda: (0, 1, [windows[1], windows[2], windows[3]])
    picker.on_windows_changed()
    assert picker.rescan_source
    ui.GLib.source_remove(picker.rescan_source)
    picker.rescan()
    assert picker.window_counts["a"].get_text() == "2"
    placed(2, 4)
    # Chrome closes with no other window: its tile goes away.
    ui.snapshot = lambda: (0, 1, [windows[1], windows[2]])
    picker.rescan()
    assert picker.window_counts["c"].get_text() == ui.LAUNCH_SYMBOL
    placed(2)
    picker.destroy()
    live.unwatch.assert_called_once()

run(check)
"""
    run_gtk(script)


def test_help_toggles_with_shift_and_the_outline_follows_a_swap():
    script = PICKER_HARNESS + r"""
windows = [Window(1, "Chrome", "Inbox"), Window(2, "LibreWolf", "Docs")]

def check():
    picker = make(windows)
    assert press(picker, "c") and press(picker, "l")
    # Shift pressed on its own between two ? presses leaves the list toggling.
    assert press(picker, "question", shift) and picker.help_panel.get_visible()
    assert texts(picker.keep_hint) == ["Esc", "Back to layout"]
    assert press(picker, "Shift_L", shift) is False and picker.help_panel.get_visible()
    assert press(picker, "question", shift) and not picker.help_panel.get_visible()
    assert texts(picker.keep_hint) == ["Esc", "Keep layout"]
    # The outline frames LibreWolf on the right, then follows it to the left.
    picker.outline.flash = Mock(side_effect=lambda *args: setattr(picker.outline, "source", 1))
    assert press(picker, "Right")
    assert picker.outline.flash.call_args.args[0] == picker.tile_frames[1]
    assert press(picker, "1") and picker.selection.target == 0
    assert picker.outline.flash.call_args.args[0] == picker.tile_frames[0]
    picker.outline.source = 0
    picker.destroy()

run(check)
"""
    run_gtk(script)


@pytest.mark.parametrize("area", [(0, 0, 1024, 640), (0, 0, 1366, 768), (0, 0, 1920, 1080)])
def test_popup_fits_the_screen_with_nine_saved_layouts(area):
    script = PICKER_HARNESS + r"""
area = tuple(map(int, sys.argv[1:5]))
saved_path = Path(tempfile.mkdtemp()) / "layouts.json"
names = ["Morning triage and follow up", "Documentation and terminal", "Code review and issue tracker",
         "Research and writing", "Inbox and calendar", "Docs with coding assistant",
         "Pairing with two shells", "Release verification", "Workshop rehearsal"]
saved_path.write_text(json.dumps([{"keys": "acl", "divider": 1, "name": name} for name in names]))
windows = [Window(1, "Alacritty", "decoder@serval: ~/dev/platform/production-eu/payments/kubernetes | zsh"),
           Window(2, "Alacritty", "decoder@serval: ~/dev/platform/production-us/payments/kubernetes | zsh"),
           Window(3, "Chrome", "Inbox")]

def width():
    return picker.get_preferred_width()[1]

def check():
    global picker
    picker = make(windows, area=area, saved_path=saved_path)
    room = area[2] - 2 * ui.SCREEN_MARGIN
    assert width() <= room, (width(), room)
    assert texts(picker.saved_row).count("a │ c l") == 9
    # The longest hints wrap between Esc and ? instead of widening the popup.
    assert press(picker, "a") and press(picker, "a") and press(picker, "c")
    assert press(picker, "Left") and press(picker, "Up")
    assert width() <= room, (width(), room)
    lines = picker.hints.get_children()
    assert all(line.get_preferred_width()[1] <= picker.hint_room for line in lines)
    # Two terminals in different paths keep the part that tells them apart.
    shown = " ".join(texts(picker.preview))
    assert "production-eu" in shown and "production-us" in shown
    # The shortcut list fits over the preview and the bar.
    picker.show_help(True)
    stage = picker.help_panel.get_parent()
    assert picker.help_panel.get_preferred_width()[1] <= stage.get_preferred_width()[1]
    assert picker.help_panel.get_preferred_height()[1] <= stage.get_preferred_height()[1]
    picker.destroy()

run(check)
"""
    run_gtk(script, *map(str, area))


def test_session_resumes_a_waiting_layout_and_lets_a_settle_finish():
    script = r'''import sys
from types import SimpleNamespace
from unittest.mock import Mock

sys.path.insert(0, "scripts")
import __layout_picker as ui

session = ui.PickerSession(None)
session.version = session.source_version()
session.open = Mock()
invocation = Mock()
area = (0, 0, 1200, 900)
# A layout still waiting for a window comes back instead of a new picker.
session.picker = Mock(background=True, resume=Mock(return_value=True))
session.open_on_bus(None, None, None, None, None, ui.GLib.Variant("(iiii)", area), invocation)
session.picker.resume.assert_called_once_with(area)
session.open.assert_not_called()
assert invocation.return_value.call_args.args[0].unpack() == (True,)
# On another screen the old wait ends and a new picker opens.
def end_wait(_area):
    session.picker = None
    return False
session.picker = Mock(background=True, resume=Mock(side_effect=end_wait))
session.open_on_bus(None, None, None, None, None, ui.GLib.Variant("(iiii)", area), invocation)
session.open.assert_called_once_with(area)

# Without the bus, closing waits for a settle in progress before quitting.
ui.Gtk.main_quit = Mock()
ui.GLib.timeout_add = Mock()
session.picker = SimpleNamespace(settler=SimpleNamespace(source=7))
session.on_close()
ui.Gtk.main_quit.assert_not_called()
assert ui.GLib.timeout_add.call_args.args[0] == int(ui.SETTLE_SECONDS * 1000) + ui.SETTLE_MS
session.picker = SimpleNamespace(settler=SimpleNamespace(source=0))
session.on_close()
ui.Gtk.main_quit.assert_called_once()
'''
    run_gtk(script)


def test_a_newer_layout_takes_over_the_settle_of_a_fresh_window():
    script = PICKER_HARNESS + r"""
calls = []
ui.tile_xid = lambda xid, *rect: calls.append((xid, *rect))
chrome, zoom = Window(1, "Chrome", "Inbox"), Window(2, "Zoom", "Design call")

def check():
    first = make([chrome], on_close=lambda: None)
    assert press(first, "c") and press(first, "z") and press(first, "Escape")
    ui.snapshot = lambda: (0, 1, [chrome, zoom])
    ui.GLib.source_remove(first.poll_source)
    first.poll_launches()
    placed(1, 2)
    settler = first.settler
    assert set(settler.fresh) == {2} and settler.source
    # Reopened at once: the new picker swaps Zoom to the left.
    second = make([chrome, zoom], settler=settler)
    assert second.settler is settler
    assert press(second, "c") and press(second, "z") and press(second, "Tab")
    placed(2, 1)
    left, right = (tuple(rect) for _, *rect in live.update.call_args.args[0])
    # Zoom sits where the newer layout put it: the old target is gone.
    live.geometry = lambda xid: {2: left, 1: right}[xid]
    calls.clear()
    settler.step()
    assert calls == []
    # Zoom drifting from the newer target is still corrected.
    live.geometry = lambda xid: {2: right, 1: right}[xid]
    settler.step()
    assert calls[0] == (2, *left)
    settler.stop()
    second.destroy()

run(check)
"""
    run_gtk(script)


def test_session_hands_the_settler_to_the_next_picker():
    script = r'''import sys
from types import SimpleNamespace
from unittest.mock import Mock

sys.path.insert(0, "scripts")
import __layout_picker as ui

ui.Picker = Mock()
session = ui.PickerSession(None)
settler = SimpleNamespace(source=0)
session.picker = SimpleNamespace(settler=settler)
ui.Gtk.main_quit = Mock()
session.on_close()
assert session.settler is settler
session.open((0, 0, 1200, 900), get_inventory=lambda: (0, 1, []))
assert ui.Picker.call_args.kwargs["settler"] is settler
'''
    run_gtk(script)


def test_a_launch_that_never_opens_leaves_the_recalled_tiles_in_place():
    script = PICKER_HARNESS + r"""
import time
windows = [Window(1, "LibreWolf", "GTK docs - LibreWolf"), Window(2, "Chrome", "Inbox"),
           Window(3, "Alacritty", "dotfiles")]

def check():
    picker = make(windows)
    picker.selection = ui.Selection.from_keys("lc", 1, picker.groups())
    picker.selection.target = 1
    picker.last_placements = [(1, 0, 0, 600, 900), (2, 600, 0, 600, 900)]
    picker.refresh()
    assert press(picker, "z") and [choice.key for choice in picker.selection.choices] == ["l", "c", "z"]
    ui.snapshot = lambda: (0, 1, windows)
    ui.GLib.source_remove(picker.poll_source)
    picker.pending["z"] = time.monotonic() - 1
    picker.poll_launches()
    assert [choice.key for choice in picker.selection.choices] == ["l", "c"]
    assert picker.selection.divider == 1 and picker.selection.target == 1
    assert "No window opened for Zoom" in picker.status.get_text()
    assert press(picker, "A", shift)
    placed(1, 3)
    picker.destroy()

run(check)
"""
    run_gtk(script)


@pytest.mark.parametrize("terminal_open", ["yes", "no"])
def test_reopen_and_toggle_alacritty_without_launching_another(terminal_open):
    script = PICKER_HARNESS + r"""
import tempfile
from pathlib import Path
terminal = Window(1, "Alacritty", "dotfiles")
browser = Window(2, "LibreWolf", "Video")
extra = Window(3, "Alacritty", "notes")
already_open = sys.argv[1] == "yes"
windows = [terminal, browser] + ([extra] if already_open else [])
screen = {}
live.update.side_effect = lambda positions: screen.update({xid: tuple(rect) for xid, *rect in positions})
live.visible_layout = lambda xids, **_: {
    xid: (100 + xid, SimpleNamespace(geometry=screen[xid])) for xid in xids if xid in screen}

def check(path):
    picker = make(windows, recall_path=path, on_close=lambda: None)
    assert press(picker, "a") and press(picker, "l")
    placed(1, 2)
    assert press(picker, "Escape")
    picker = make(windows, recall_path=path)
    assert [choice.window.xid for choice in picker.selection.choices] == [1, 2]
    ui.launch_app = Mock()
    assert press(picker, "a")
    if already_open:
        assert live.update.call_args.args[0] == [
            (1, 0, 0, 600, 450), (2, 600, 0, 600, 450), (3, 0, 450, 1200, 450),
        ]
    else:
        placed(2)
    ui.launch_app.assert_not_called()
    assert press(picker, "z", ui.Gdk.ModifierType.CONTROL_MASK)
    placed(1, 2)
    picker.destroy()

with tempfile.TemporaryDirectory() as folder:
    run(lambda: check(Path(folder) / "recall.json"))
"""
    run_gtk(script, terminal_open)


@pytest.mark.parametrize("split", ["below", "left"])
def test_fresh_picker_extends_a_pair_already_tiled_on_screen(split):
    script = PICKER_HARNESS + r"""
area = (0, 0, 1200, 900)
browser = Window(1, "Chrome", "Inbox")
calc = Window(2, "LibreOffice Calc", "Budget", wm_class="libreoffice-calc")
terminal = Window(3, "Alacritty", "dotfiles")
overlay = Window(4, "Zoom", "Meeting")
existing = {1: (0, 0, 600, 900), 2: (600, 0, 600, 900),
            3: (200, 200, 500, 300), 4: (650, 200, 300, 240)}
live.visible_layout = lambda xids, **_: {
    xid: (100 + xid, SimpleNamespace(geometry=existing[xid])) for xid in xids}

def check(path):
    picker = make([overlay, calc, browser, terminal], area=area, recall_path=path)
    assert [choice.window.xid for choice in picker.selection.choices] == [1, 2]
    live.update.assert_not_called()
    if sys.argv[1] == "left":
        assert press(picker, "Right") and press(picker, "bar") and press(picker, "a")
        expected = [(2, 0, 0, 400, 900), (1, 400, 0, 800, 450), (3, 400, 450, 800, 450)]
    else:
        assert press(picker, "a")
        expected = [(1, 0, 0, 600, 450), (2, 600, 0, 600, 450), (3, 0, 450, 1200, 450)]
    assert live.update.call_args.args[0] == expected
    ui.launch_app.assert_not_called()
    picker.destroy()

with tempfile.TemporaryDirectory() as folder:
    run(lambda: check(Path(folder) / "never-kept.json"))
"""
    run_gtk(script, split)


def test_a_window_closing_while_another_launches_keeps_counts_and_recents_true():
    script = PICKER_HARNESS + r"""
saved_path = Path(tempfile.mkdtemp()) / "layouts.json"
chrome, tiled, spare = Window(1, "Chrome", "Inbox"), Window(2, "Alacritty", "one"), Window(3, "Alacritty", "two")
zoom = Window(4, "Zoom", "Design call")
from __layout_picker_saved import load

def check():
    picker = make([chrome, tiled, spare], saved_path=saved_path, on_close=lambda: None)
    assert press(picker, "c") and press(picker, "a") and press(picker, "z")
    # The tiled terminal exits while Zoom starts: the poll sees it first.
    ui.snapshot = lambda: (0, 1, [chrome, spare])
    ui.GLib.source_remove(picker.poll_source)
    picker.poll_launches()
    assert picker.window_counts["a"].get_text() == "1"
    assert [choice.window.xid if choice.window else None for choice in picker.selection.choices] == [1, 3, None]
    # A rescan of the same list finds nothing new to do.
    picker.rescan()
    ui.snapshot = lambda: (0, 1, [chrome, spare, zoom])
    picker.poll_launches()
    placed(1, 3, 4)
    assert press(picker, "Escape")
    assert [layout.keys for layout in load(saved_path)] == ["caz"]

def check_failed_placement():
    picker = make([chrome, tiled], saved_path=saved_path, on_close=lambda: None)
    assert press(picker, "c") and press(picker, "a")
    # TileHelper refuses the swap: the pair still on screen is the recent one.
    live.update.side_effect = RuntimeError("A selected window closed or changed workspace.")
    assert press(picker, "Tab")
    live.update.side_effect = None
    assert press(picker, "Escape")
    assert [layout.keys for layout in load(saved_path)] == ["ca", "caz"]

run(check)
run(check_failed_placement)
"""
    run_gtk(script)


def test_undo_never_brings_back_a_closed_window_and_counts_keep_their_width():
    script = PICKER_HARNESS + r"""
chrome, one, two = Window(1, "Chrome", "Inbox"), Window(2, "Alacritty", "one"), Window(3, "Alacritty", "two")

def check():
    picker = make([chrome, one, two])
    widths = {count.get_size_request()[0] for count in picker.window_counts.values()}
    assert len(widths) == 1 and widths.pop() > 0
    assert press(picker, "c") and press(picker, "a")
    ui.snapshot = lambda: (0, 1, [chrome])
    picker.rescan()
    assert [choice.key for choice in picker.selection.choices] == ["c"]
    # The step before a was "c" alone, which is what remains: undo skips it.
    control = ui.Gdk.ModifierType.CONTROL_MASK
    assert press(picker, "z", control) and picker.selection.choices == []
    # A closed window never comes back through history.
    from __layout_picker_model import Choice
    assert press(picker, "c")
    picker.history = [((Choice("a", one), Choice("c", chrome)), None, None, False)]
    assert press(picker, "z", control)
    assert [choice.window.xid for choice in picker.selection.choices] == [1]
    picker.destroy()

run(check)
"""
    run_gtk(script)


@pytest.mark.parametrize(("area", "saved"), [((0, 0, 1280, 720), 0), ((0, 0, 1024, 640), 9),
                                             ((0, 0, 1920, 1080), 4)])
def test_first_letter_keeps_the_popup_size(area, saved):
    script = PICKER_HARNESS + r"""
area = tuple(map(int, sys.argv[1:5]))
saved_path = Path(tempfile.mkdtemp()) / "layouts.json"
saved_path.write_text(json.dumps([{"keys": "ac", "name": f"Layout {n}"} for n in range(int(sys.argv[5]))]))

def check():
    picker = make([Window(1, "Alacritty", "x"), Window(2, "Chrome", "y")], area=area, saved_path=saved_path)
    before = picker.get_preferred_size()[1]
    assert press(picker, "a")
    after = picker.get_preferred_size()[1]
    assert (before.width, before.height) == (after.width, after.height), (before, after)
    picker.destroy()

run(check)
"""
    run_gtk(script, *map(str, area), str(saved))


def test_a_split_that_does_not_fit_leaves_recall_and_recents_on_the_placed_grid():
    script = PICKER_HARNESS + r"""
from __layout_picker_saved import SavedLayout, load
area = (0, 0, 1280, 688)
windows = [Window(xid, app, "x", 1, 265) for xid, app in
           ((1, "Chrome"), (2, "LibreWolf"), (3, "Alacritty"), (4, "Slack"))]
folder = Path(tempfile.mkdtemp())
saved_path, recall_path = folder / "layouts.json", folder / "recall.json"
screen = {}
def update(placements):
    screen.update({xid: tuple(rect) for xid, *rect in placements})
live.update.side_effect = update
live.visible_layout = lambda xids, **_: {
    xid: (100 + xid, SimpleNamespace(geometry=screen[xid])) for xid in xids if xid in screen}

def keep_after_split(close_key, recalled=False):
    picker = make(windows, area=area, saved_path=saved_path, recall_path=recall_path,
                  on_close=lambda: None)
    if recalled:
        assert [choice.key for choice in picker.selection.choices] == list("clas")
    else:
        assert press(picker, "c") and press(picker, "l") and press(picker, "a") and press(picker, "s")
    grid = list(picker.last_placements)
    assert press(picker, "Up") and press(picker, "Up")
    assert press(picker, "bar")
    assert "fit" in picker.status.get_text()
    assert picker.last_placements == grid
    # Naming refuses the arrangement that is not on the screen.
    control = ui.Gdk.ModifierType.CONTROL_MASK
    assert press(picker, "s", control) and not picker.naming
    assert press(picker, close_key)
    record = json.loads(recall_path.read_text())
    assert record["divider"] is None
    assert [row[2:] for row in record["windows"]] == [list(rect) for _, *rect in grid]
    assert load(saved_path) == [SavedLayout("clas", None)]

def check():
    keep_after_split("Escape")
    # Reopened on the recalled grid, the same split fails and Enter keeps the grid.
    keep_after_split("Return", recalled=True)

run(check)
"""
    run_gtk(script)


def test_bar_keys_stay_put_as_a_count_turns_into_the_launch_arrow():
    script = PICKER_HARNESS + r"""
chrome, terminal = Window(1, "Chrome", "Inbox"), Window(2, "Alacritty", "x")

def settle():
    # Layout runs on the frame clock, not only on pending events.
    import time
    end = time.monotonic() + 0.3
    while time.monotonic() < end:
        ui.Gtk.main_iteration_do(False)
        time.sleep(0.005)

def positions(picker):
    settle()
    return [chip.translate_coordinates(picker, 0, 0) for chip in picker.chips.values()]

def check():
    picker = make([chrome], area=(0, 0, 1920, 1080))
    assert press(picker, "c")
    closed = positions(picker)
    for windows in ([chrome, terminal], [chrome]):
        ui.snapshot = lambda windows=windows: (0, 1, windows)
        picker.rescan()
        assert positions(picker) == closed
    picker.destroy()

run(check)
"""
    run_gtk(script)


def test_underscore_puts_the_selected_window_center_stage():
    script = PICKER_HARNESS + r"""
from __layout_picker_saved import SavedLayout, load
windows = [Window(1, "Chrome", "Inbox"), Window(2, "Alacritty", "x"), Window(3, "LibreWolf", "docs")]
folder = Path(tempfile.mkdtemp())
saved_path = folder / "layouts.json"

def strip(picker):
    return " ".join(text for text in texts(picker.strip) if text.strip())

def hints(picker):
    return " ".join(texts(picker.hints))

def check():
    picker = make(windows, area=(0, 0, 3840, 2160), saved_path=saved_path, on_close=lambda: None)
    assert press(picker, "c") and press(picker, "a") and press(picker, "l")
    # LibreWolf, selected last, takes the middle; the strip reads left to right.
    assert press(picker, "underscore")
    assert picker.selection.center and strip(picker) == "c │ l │ a"
    middle = picker.last_placements[0]
    assert middle[0] == 3 and middle[1:] == (960, 0, 1920, 2160)
    assert "Back to grid" in hints(picker) and "Remove split" not in hints(picker)
    assert press(picker, "underscore") and not picker.selection.center
    assert press(picker, "underscore") and picker.selection.center
    assert press(picker, "Escape")
    assert load(saved_path) == [SavedLayout("lca", center=True)]

    picker = make(windows[:1], area=(0, 0, 3840, 2160), on_close=lambda: None)
    assert press(picker, "c") and press(picker, "underscore")
    assert picker.status.get_text() == "Type the apps for the sides"
    picker.destroy()

run(check)
"""
    run_gtk(script)


def test_footer_fits_one_line_on_a_wide_screen_and_lines_up_when_it_wraps():
    script = PICKER_HARNESS + r"""
import time
from __layout_picker_view import every_hint_set
windows = [Window(1, "LibreWolf", "LibreWolf"), Window(2, "Alacritty", "Alacritty")]

def settle():
    end = time.monotonic() + 0.3
    while time.monotonic() < end:
        ui.Gtk.main_iteration_do(False)
        time.sleep(0.005)

def check():
    wide = make(windows, area=(0, 0, 1920, 1080))
    for pairs in every_hint_set():
        wide.wrap_hints(pairs)
        assert len(wide.hints.get_children()) == 1, pairs
    wide.destroy()
    narrow = make(windows, area=(0, 0, 1024, 640))
    width = narrow.preview_size[0]
    narrow.wrap_hints(max(every_hint_set(), key=len))
    settle()
    first = narrow.hints.get_children()[0]
    assert len(narrow.hints.get_children()) == 2 and narrow.preview_size[0] == width
    top = first.translate_coordinates(narrow, 0, 0)[1]
    ends = [narrow.keep_hint.get_children()[0], narrow.hints.get_parent().get_children()[-1]]
    assert [end.translate_coordinates(narrow, 0, 0)[1] for end in ends] == [top, top]
    narrow.destroy()

run(check)
"""
    run_gtk(script)
