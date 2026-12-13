import sys
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
from __layout_picker_model import Selection
from __layout_picker_recall import load_layout, save_layout
from __layout_picker_x11 import Window


class Desktop:
    def __init__(self):
        self.rectangles = {10: (0, 0, 600, 900), 11: (600, 0, 600, 900)}
        self.adopted = None

    def visible_layout(self, xids):
        return {xid: (123, SimpleNamespace(geometry=self.rectangles[xid])) for xid in xids}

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
