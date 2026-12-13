"""Preview through Mutter's TileHelper and restore displaced windows with Wnck."""

import warnings
from dataclasses import dataclass

import gi

try:
    gi.require_version("Wnck", "3.0")
    from gi.repository import Wnck
except ValueError:
    Wnck = None
else:
    # Window icons stand in for apps the theme has no icon for, such as a
    # cargo-installed Alacritty; Wnck's default 32 px blurs in a 40 px card.
    with warnings.catch_warnings():
        warnings.simplefilter("ignore")
        Wnck.set_default_icon_size(64)

from __layout_picker_x11 import tile_xid


@dataclass(frozen=True)
class WindowState:
    geometry: tuple[int, int, int, int]
    minimized: bool
    maximized_horizontally: bool
    maximized_vertically: bool
    fullscreen: bool
    above: bool
    below: bool
    shaded: bool


class LiveLayout:
    """Keep a live preview reversible until finish(keep=True)."""

    def __init__(self, desktop: int):
        self.desktop = desktop
        if Wnck is None:
            raise RuntimeError("The live layout picker needs Wnck 3 introspection.")
        self.screen = Wnck.Screen.get_default()
        if self.screen is None:
            raise RuntimeError("Could not connect to the window manager.")
        self.original = {}
        self.current = set()
        self.closed = False

    def _windows(self):
        self.screen.force_update()
        workspace = self.screen.get_active_workspace()
        if workspace is None or workspace.get_number() != self.desktop:
            raise RuntimeError("The workspace changed while the layout preview was open.")
        return self._all_windows(workspace)

    def _all_windows(self, workspace=None):
        self.screen.force_update()
        return {
            window.get_xid(): window
            for window in self.screen.get_windows()
            if window.get_window_type() == Wnck.WindowType.NORMAL
            and (workspace is None or window.is_sticky() or window.get_workspace() == workspace)
        }

    def visible_layout(self, xids, *, require_all=True):
        available = self._windows()
        states = {}
        for xid in xids:
            window = available.get(xid)
            if window is None or window.is_minimized() or window.is_above() or window.is_pinned():
                if require_all:
                    return {}
                continue
            states[xid] = (window.get_pid(), self._save(window))
        return states

    def _window(self, xid):
        window = Wnck.Window.get(xid)
        if window is None:
            self.screen.force_update()
            window = Wnck.Window.get(xid)
        return window

    def icon(self, xid):
        """The window's own icon, or None when Wnck only has a fallback."""
        window = self._window(xid)
        if window is None or window.get_icon_is_fallback():
            return None
        return window.get_icon()

    def geometry(self, xid):
        window = self._window(xid)
        return tuple(window.get_geometry()) if window is not None else None

    def watch(self, callback):
        """Call back when a window opens or closes; returns what unwatch takes."""
        return [self.screen.connect(signal, lambda *_: callback())
                for signal in ("window-opened", "window-closed")]

    def unwatch(self, handlers):
        for handler in handlers:
            self.screen.disconnect(handler)

    def adopt(self, states):
        self.original = {xid: state for xid, (_, state) in states.items()}
        self.current = set(states)

    @staticmethod
    def _save(window):
        state = window.get_state()
        return WindowState(
            tuple(window.get_geometry()),
            bool(state & Wnck.WindowState.MINIMIZED),
            bool(state & Wnck.WindowState.MAXIMIZED_HORIZONTALLY),
            bool(state & Wnck.WindowState.MAXIMIZED_VERTICALLY),
            bool(state & Wnck.WindowState.FULLSCREEN),
            bool(state & Wnck.WindowState.ABOVE),
            bool(state & Wnck.WindowState.BELOW),
            bool(state & Wnck.WindowState.SHADED),
        )

    def _restore(self, xid, window):
        original = self.original[xid]
        if window.is_fullscreen():
            window.set_fullscreen(False)
        if window.is_maximized():
            window.unmaximize()
        if window.is_minimized():
            window.unminimize(0)
        if window.is_shaded():
            window.unshade()
        x, y, width, height = original.geometry
        window.set_geometry(
            Wnck.WindowGravity.STATIC,
            (Wnck.WindowMoveResizeMask.X | Wnck.WindowMoveResizeMask.Y
             | Wnck.WindowMoveResizeMask.WIDTH | Wnck.WindowMoveResizeMask.HEIGHT),
            x, y, width, height,
        )
        if original.maximized_horizontally and original.maximized_vertically:
            window.maximize()
        else:
            if original.maximized_horizontally:
                window.maximize_horizontally()
            if original.maximized_vertically:
                window.maximize_vertically()
        if original.fullscreen:
            window.set_fullscreen(True)
        if original.above:
            window.make_above()
        elif original.below:
            window.make_below()
        if original.shaded:
            window.shade()
        if original.minimized:
            window.minimize()

    def update(self, placements: list[tuple[int, int, int, int, int]]) -> None:
        if self.closed:
            raise RuntimeError("The layout preview has already ended.")
        xids = [placement[0] for placement in placements]
        if len(xids) > 4 or len(set(xids)) != len(xids):
            raise RuntimeError("Choose up to four different windows.")
        if any(width <= 0 or height <= 0 for _, _, _, width, height in placements):
            raise RuntimeError("The selected layout has an invalid window size.")

        available = self._windows()
        if any(xid not in available for xid in xids):
            raise RuntimeError("A selected window closed or changed workspace.")
        for xid in xids:
            if xid not in self.original:
                self.original[xid] = self._save(available[xid])

        removed = self.current - set(xids)
        for xid in removed:
            if xid in available:
                self._restore(xid, available[xid])

        self.current.difference_update(removed)
        # TileHelper moves and activates each window synchronously in Mutter.
        # A plain X11 raise request can leave it behind another application's
        # focused window. The popup holds a keyboard grab during this batch.
        for placement in placements:
            xid = placement[0]
            window = available[xid]
            if window.is_fullscreen():
                window.set_fullscreen(False)
            self.current.add(xid)
            tile_xid(*placement)

    def finish(self, keep: bool, focus=None, timestamp=0) -> None:
        if self.closed:
            return
        if keep and focus in self.current:
            windows = self._windows()
            if window := windows.get(focus):
                # When the popup goes away Mutter can raise its previously
                # focused app, even if it was removed from the layout.
                window.activate(timestamp)
        elif not keep:
            available = self._all_windows()
            for xid in self.current:
                if xid in available:
                    self._restore(xid, available[xid])
        self.current.clear()
        self.original.clear()
        self.closed = True
