import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
from __layout_picker_model import SHAPES, arrange, window_hints
from __layout_picker_x11 import Window


CODEX = Window(1, "Codex", "", 480, 600, "Chatgpt")
TERMINAL = Window(2, "Alacritty", "", wm_class="Alacritty")
BROWSER = Window(3, "LibreWolf", "", wm_class="librewolf")
SLACK = Window(4, "Slack", "", wm_class="com.slack.Slack")
OBSIDIAN = Window(5, "Obsidian", "", wm_class="obsidian")
ZED = Window(6, "Zed", "", wm_class="Zed")
WINDOWS = (CODEX, TERMINAL, BROWSER, SLACK, OBSIDIAN, ZED)
SCREEN = (0, 32, 3840, 2128)
SPLIT, STACK, WIDE, GRID = SHAPES


@pytest.mark.parametrize(("shape", "pinned", "expected"), [
    (SPLIT, [], (CODEX, TERMINAL)),
    (SPLIT, [SLACK.xid], (CODEX, SLACK)),
    (SPLIT, [OBSIDIAN.xid, ZED.xid], (OBSIDIAN, ZED)),
    (STACK, [OBSIDIAN.xid, BROWSER.xid], (CODEX, OBSIDIAN, BROWSER)),
    (GRID, [OBSIDIAN.xid, ZED.xid], (CODEX, OBSIDIAN, ZED, TERMINAL)),
])
def test_one_layout_per_shape_with_exact_pins(shape, pinned, expected):
    assert arrange(shape, SCREEN, WINDOWS, CODEX.xid, pinned) == expected


def test_focus_change_keeps_accepted_positions():
    previous = ((CODEX.xid, CODEX.wm_class), (TERMINAL.xid, TERMINAL.wm_class))
    recent = (TERMINAL, CODEX, *WINDOWS[2:])
    assert arrange(SPLIT, SCREEN, recent, TERMINAL.xid, [], previous) == (CODEX, TERMINAL)


def test_oversubscribed_layout_does_not_drop_pinned_windows():
    assert arrange(SPLIT, SCREEN, WINDOWS, CODEX.xid, [1, 2, 3]) is None


def test_codex_goes_in_full_height_tile_on_short_screen():
    screen = (0, 28, 1920, 1052)
    pinned = [CODEX.xid]
    assert arrange(STACK, screen, WINDOWS, CODEX.xid, pinned)[0] == CODEX
    assert arrange(WIDE, screen, WINDOWS, CODEX.xid, pinned) is None
    assert arrange(GRID, screen, WINDOWS, CODEX.xid, pinned) is None


def test_frames_share_edges_on_odd_sized_secondary_work_area():
    assert tuple(GRID.frames((1920, 33, 1001, 1003))) == (
        (1920, 33, 500, 501), (2420, 33, 501, 501),
        (1920, 534, 500, 502), (2420, 534, 501, 502),
    )


def test_hints_are_stable_across_focus_changes_and_prefix_free_with_duplicates():
    windows = (*WINDOWS, *(Window(xid, "Alacritty", "Shell") for xid in range(10, 70)))
    hints = window_hints(windows)
    assert hints == window_hints(tuple(reversed(windows)))
    assert [hints[win.xid] for win in WINDOWS] == ["c", "t", "b", "s", "o", "z"]
    assert len(set(hints.values())) == len(windows)
    assert all(not other.startswith(key)
               for key in hints.values() for other in hints.values() if other != key)
