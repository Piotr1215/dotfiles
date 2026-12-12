import sys
from pathlib import Path

import pytest

pytest.importorskip("gi")
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import __layout_picker_live as live

if live.Wnck is None:
    pytest.skip("Wnck 3 introspection is unavailable", allow_module_level=True)


class FakeWindow:
    def __init__(self, xid, geometry, state=0, workspace=1):
        self.xid = xid
        self.geometry = geometry
        self.state = state
        self.workspace = workspace
        self.calls = []

    def get_xid(self):
        return self.xid

    def get_window_type(self):
        return live.Wnck.WindowType.NORMAL

    def is_sticky(self):
        return False

    def is_pinned(self):
        return False

    def get_workspace(self):
        return FakeWorkspace()

    def get_geometry(self):
        return self.geometry

    def get_state(self):
        return self.state

    def is_fullscreen(self):
        return bool(self.state & live.Wnck.WindowState.FULLSCREEN)

    def is_maximized(self):
        return bool(self.state & (
            live.Wnck.WindowState.MAXIMIZED_HORIZONTALLY |
            live.Wnck.WindowState.MAXIMIZED_VERTICALLY
        ))

    def is_minimized(self):
        return bool(self.state & live.Wnck.WindowState.MINIMIZED)

    def __getattr__(self, name):
        if name in {
            "set_fullscreen", "unmaximize", "unminimize", "set_shaded", "unshade", "shade",
            "maximize", "maximize_horizontally", "maximize_vertically",
            "make_above", "unmake_above", "make_below", "minimize", "pin", "unpin",
        }:
            return lambda *args: self.calls.append((name, *args))
        if name == "is_shaded":
            return lambda: False
        raise AttributeError(name)

    def set_geometry(self, gravity, mask, x, y, width, height):
        self.calls.append(("set_geometry", x, y, width, height))
        self.geometry = (x, y, width, height)


class FakeWorkspace:
    def get_number(self):
        return 1

    def __eq__(self, other):
        return isinstance(other, FakeWorkspace)


class FakeScreen:
    def __init__(self, windows):
        self.windows = windows

    def force_update(self):
        pass

    def get_active_workspace(self):
        return FakeWorkspace()

    def get_windows(self):
        return self.windows


@pytest.fixture
def transaction(monkeypatch):
    windows = {
        10: FakeWindow(10, (40, 50, 900, 700)),
        11: FakeWindow(11, (120, 130, 800, 600)),
        12: FakeWindow(12, (300, 240, 700, 500)),
    }
    monkeypatch.setattr(live.Wnck.Screen, "get_default", lambda: FakeScreen(list(windows.values())))
    def tile(xid, x, y, width, height):
        windows[xid].set_geometry(None, None, x, y, width, height)
    monkeypatch.setattr(live, "tile_xid", tile)
    return live.LiveLayout(1), windows


def test_preview_moves_exact_xids(transaction):
    layout, windows = transaction
    layout.update([(10, 0, 30, 960, 1000), (12, 960, 30, 960, 1000)])
    assert windows[10].calls == [("set_geometry", 0, 30, 960, 1000)]
    assert windows[11].calls == []
    assert windows[12].calls == [("set_geometry", 960, 30, 960, 1000)]


def test_empty_update_restores_current_preview_but_allows_another(transaction):
    layout, windows = transaction
    layout.update([(10, 0, 0, 960, 1000)])
    layout.update([])
    assert windows[10].geometry == (40, 50, 900, 700)
    layout.update([(11, 0, 0, 960, 1000)])
    assert windows[11].geometry == (0, 0, 960, 1000)


def test_float_stays_in_place_when_grid_changes_and_clear_restores_flags(transaction):
    layout, windows = transaction
    floating = [(10, 40, 180, 640, 640)]
    layout.update([(11, 0, 0, 1920, 1000)], floating)
    assert windows[10].calls == [("set_geometry", 40, 180, 640, 640), ("pin",), ("make_above",)]
    layout.update([(12, 0, 0, 1920, 1000)], floating)
    assert len(windows[10].calls) == 3
    layout.update([])
    assert windows[10].calls[-3:] == [("unmake_above",), ("unpin",), ("set_geometry", 40, 50, 900, 700)]


def test_unpin_returns_window_to_grid(transaction):
    layout, windows = transaction
    layout.update([], [(10, 40, 180, 640, 640)])
    layout.update([(10, 0, 0, 1920, 1000)])
    assert windows[10].calls[-3:] == [("unmake_above",), ("unpin",), ("set_geometry", 0, 0, 1920, 1000)]


def test_escape_restores_and_enter_keeps_preview(transaction, monkeypatch):
    layout, windows = transaction
    layout.update([(10, 0, 0, 960, 1000)])
    layout.finish(keep=False)
    assert windows[10].geometry == (40, 50, 900, 700)

    other_windows = {
        10: FakeWindow(10, (40, 50, 900, 700)),
        11: FakeWindow(11, (120, 130, 800, 600)),
    }
    screen = FakeScreen(list(other_windows.values()))
    monkeypatch.setattr(
        live.Wnck.Screen, "get_default",
        lambda: screen,
    )
    keep = live.LiveLayout(1)
    monkeypatch.setattr(live, "tile_xid", lambda xid, *frame:
                        other_windows[xid].set_geometry(None, None, *frame))
    keep.update([(11, 960, 0, 960, 1000)])
    keep.finish(keep=True)
    assert other_windows[11].geometry == (960, 0, 960, 1000)
    assert keep.original == {}


def test_fullscreen_minimized_maximized_window_state_is_restored(transaction):
    layout, windows = transaction
    windows[10].state = (
        live.Wnck.WindowState.FULLSCREEN | live.Wnck.WindowState.MINIMIZED
        | live.Wnck.WindowState.MAXIMIZED_HORIZONTALLY
        | live.Wnck.WindowState.MAXIMIZED_VERTICALLY
    )
    layout.update([(10, 10, 20, 900, 800)])
    assert ("set_fullscreen", False) in windows[10].calls
    layout.finish(keep=False)
    assert ("maximize",) in windows[10].calls
    assert ("set_fullscreen", True) in windows[10].calls
    assert ("minimize",) in windows[10].calls


def test_removed_window_is_restored_before_new_preview(transaction, monkeypatch):
    layout, windows = transaction
    layout.update([(10, 0, 0, 900, 700)])
    raised = []
    def record_tile(xid, *frame):
        assert windows[10].geometry == (40, 50, 900, 700)
        raised.append(xid)
        windows[xid].set_geometry(None, None, *frame)
    monkeypatch.setattr(live, "tile_xid", record_tile)
    layout.update([(11, 900, 0, 900, 700)])
    assert windows[10].geometry == (40, 50, 900, 700)
    assert windows[11].geometry == (900, 0, 900, 700)
    assert raised == [11]


@pytest.mark.parametrize("placements", [
    [(1, 0, 0, 10, 10), (1, 10, 0, 10, 10)],
    [(1, 0, 0, 10, 10)] * 5,
    [(1, 0, 0, 0, 10)],
])
def test_invalid_placements_fail_before_any_move(transaction, placements):
    layout, windows = transaction
    with pytest.raises(RuntimeError):
        layout.update(placements)
    assert not any(window.calls for window in windows.values())


def test_lost_window_fails_before_moving_other_windows(transaction, monkeypatch):
    layout, windows = transaction
    screen = layout.screen
    screen.windows.remove(windows[12])
    with pytest.raises(RuntimeError, match="closed or changed workspace"):
        layout.update([(10, 0, 0, 900, 700), (12, 900, 0, 900, 700)])
    assert not any(window.calls for window in windows.values())
