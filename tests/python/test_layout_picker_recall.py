import sys
from pathlib import Path
from types import SimpleNamespace

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
from __layout_picker_model import Selection
from __layout_picker_recall import detect_tiled_layout, load_layout, save_layout
from __layout_picker_x11 import Window


class Desktop:
    def __init__(self):
        self.rectangles = {10: (0, 0, 600, 900), 11: (600, 0, 600, 900)}
        self.adopted = None

    def visible_layout(self, xids, *, require_all=True):
        if require_all and any(xid not in self.rectangles for xid in xids):
            return {}
        return {xid: (123, SimpleNamespace(geometry=self.rectangles[xid]))
                for xid in xids if xid in self.rectangles}

    def adopt(self, states):
        self.adopted = states


def test_recall_requires_both_windows_to_still_match(tmp_path):
    path = tmp_path / "layout.json"
    area = (0, 0, 1200, 900)
    windows = [Window(10, "Chrome", "First"), Window(11, "Chrome", "Second")]
    desktop = Desktop()
    selection = Selection()
    selection.toggle("c", windows)
    selection.toggle("c", windows)
    placements = [(xid, *rect) for xid, rect in desktop.rectangles.items()]
    desktop.rectangles[10] = (5, 0, 600, 900)
    save_layout(path, desktop, selection, placements)
    desktop.rectangles[10] = (0, 0, 600, 900)

    recalled, recalled_placements = load_layout(path, desktop, area, windows, 10)
    assert recalled_placements == placements
    assert recalled.highlighted_index() == 0
    assert [choice.window for choice in recalled.choices] == windows
    assert set(desktop.adopted) == {10, 11}
    assert load_layout(path, desktop, area, windows[:1], 10) is None
    assert load_layout(path, desktop, area, windows, 99) is None
    desktop.rectangles[10] = (5, 0, 600, 900)
    assert load_layout(path, desktop, area, windows, 10) is None


def test_recall_keeps_center_stage(tmp_path):
    path = tmp_path / "layout.json"
    area = (0, 0, 1200, 900)
    windows = [Window(10, "Chrome", "First"), Window(11, "Alacritty", "")]
    desktop = Desktop()
    desktop.rectangles = {10: (300, 0, 900, 900), 11: (0, 0, 300, 900)}
    selection = Selection()
    selection.toggle("c", windows[:1])
    selection.toggle("a", windows[1:])
    selection.target = 0
    selection.stage()
    placements = [(xid, *rect) for xid, rect in desktop.rectangles.items()]
    save_layout(path, desktop, selection, placements)

    recalled, recalled_placements = load_layout(path, desktop, area, windows, 10)
    assert recalled.center and recalled_placements == placements


@pytest.mark.parametrize(("keys", "rectangles"), [
    ("a", ((0, 32, 1201, 900),)),
    ("c", ((0, 32, 1201, 900),)),
    ("s", ((0, 32, 1201, 900),)),
    ("ca", ((0, 32, 600, 900), (600, 32, 600, 900))),
    ("cl", ((0, 32, 600, 900), (600, 32, 600, 900))),
    ("sc", ((0, 32, 600, 900), (600, 32, 600, 900))),
    ("sa", ((0, 32, 600, 900), (600, 32, 600, 900))),
    ("aa", ((0, 32, 600, 900), (600, 32, 600, 900))),
    ("cca", ((0, 32, 600, 450), (600, 32, 600, 450), (0, 482, 1201, 450))),
])
def test_detects_the_numbered_shortcut_shapes_with_zoom_on_top(keys, rectangles):
    names = {"a": "Alacritty", "c": "Chrome", "s": "Slack", "l": "LibreWolf"}
    arranged = [Window(10 + index, names[key], "") for index, key in enumerate(keys)]
    overlay = Window(20, "Zoom", "Meeting")
    behind = Window(21, "Chrome", "Old layout")
    other_monitor = Window(22, "Chrome", "Secondary")
    minimized = Window(23, "Chrome", "Minimized")
    desktop = Desktop()
    desktop.rectangles = {window.xid: rect for window, rect in zip(arranged, rectangles)}
    desktop.rectangles.update({20: (400, 200, 400, 300), 21: (0, 32, 1201, 900),
                               22: (1201, 32, 1280, 900)})
    windows = [overlay, minimized, other_monitor, *reversed(arranged), behind]
    selection, placements = detect_tiled_layout(desktop, (0, 32, 1201, 900), windows, overlay.xid)
    assert [choice.key for choice in selection.choices] == list(keys)
    assert [choice.window for choice in selection.choices] == arranged
    assert [xid for xid, *_ in placements] == [window.xid for window in arranged]
    assert set(desktop.adopted) == {window.xid for window in arranged}


def test_does_not_detect_a_tiled_pair_behind_a_floating_window():
    desktop = Desktop()
    desktop.rectangles[12] = (300, 210, 600, 600)
    windows = [Window(12, "Alacritty", ""), Window(11, "Chrome", ""), Window(10, "LibreWolf", "")]
    assert detect_tiled_layout(desktop, (0, 0, 1200, 900), windows, 12) is None
    assert desktop.adopted is None
