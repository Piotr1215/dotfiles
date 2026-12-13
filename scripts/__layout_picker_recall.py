"""Recall picker layouts and detect simple tiling already on the desktop."""

from itertools import islice, permutations
import json

from __layout_picker_apps import app_key, window_app_key
from __layout_picker_model import CELLS, Choice, Selection, frames


def describe(states):
    return [[xid, pid, *state.geometry] for xid, (pid, state) in states.items()]


def adopt_layout(live, windows, states, geometry, active_xid, divider=None, center=False):
    selection = Selection()
    selection.choices = [Choice(window_app_key(window), window) for window in windows]
    selection.divider = divider
    selection.center = center and divider is None
    selection.target = next((index for index, window in enumerate(windows) if window.xid == active_xid), 0)
    live.adopt({window.xid: states[window.xid] for window in windows})
    return selection, [(window.xid, *rect) for window, rect in zip(windows, geometry)]


def load_layout(path, live, area, windows, active_xid):
    try:
        saved = json.loads(path.read_text())
        xids = [row[0] for row in saved["windows"]]
        divider = saved["divider"]
        center = saved.get("center", False)
        known = {window.xid: window for window in windows}
        if not (1 <= len(xids) <= 4 and len(set(xids)) == len(xids) and active_xid in xids):
            return None
        if divider is not None and (type(divider) is not int or not 1 <= divider <= len(xids)):
            return None
        if center not in (False, True):
            return None
        selected = [known[xid] for xid in xids]
        geometry = frames(area, selected, divider, center)
        states = live.visible_layout(xids)
        if describe(states) != saved["windows"]:
            return None
    except (OSError, ValueError, RuntimeError, TypeError, KeyError, IndexError):
        return None
    return adopt_layout(live, selected, states, geometry, active_xid, divider, center)


def on_monitor(rect, area):
    x, y, width, height = rect
    left, top, area_width, area_height = area
    return (left <= x + width // 2 < left + area_width
            and top <= y + height // 2 < top + area_height)


def detect_tiled_layout(live, area, windows, active_xid):
    """Adopt the front windows when their frames match a standard tile grid."""
    zoom = {window.xid for window in windows if app_key(window) == "z"}
    try:
        states = live.visible_layout([window.xid for window in windows if window.xid not in zoom],
                                     require_all=False)
    except RuntimeError:
        return None

    def rectangle(window):
        return states[window.xid][1].geometry

    # Only the front windows on this monitor can define the current layout.
    # Minimized and always-on-top windows are absent from states.
    front = list(islice((window for window in windows
                         if window.xid in states and on_monitor(rectangle(window), area)), max(CELLS)))
    for count in range(1, len(front) + 1):
        candidates = front[:count]
        if active_xid not in zoom and all(window.xid != active_xid for window in candidates):
            continue
        # Stacking order identifies the visible set. Try its possible slot
        # orders so the focused window can be anywhere in the tiled layout.
        for selected in permutations(candidates):
            try:
                geometry = frames(area, selected)
            except ValueError:
                continue
            # Numbered splits can leave one pixel unused on an odd-sized area.
            if all(all(abs(actual - expected) <= 2 for actual, expected in zip(rectangle(window), rect))
                   for window, rect in zip(selected, geometry)):
                return adopt_layout(live, selected, states, geometry, active_xid)
    return None


def save_layout(path, live, selection, placements):
    try:
        if not selection.choices:
            path.unlink(missing_ok=True)
            return
        xids = [xid for xid, *_ in placements]
        if xids != [choice.window.xid if choice.window else None for choice in selection.choices]:
            return
        states = live.visible_layout(xids)
        if states:
            temporary = path.with_suffix(".tmp")
            # GTK clients can still be resizing when Enter closes the picker.
            recorded = [[xid, states[xid][0], *rect] for xid, *rect in placements]
            temporary.write_text(json.dumps({"windows": recorded, "divider": selection.divider,
                                              "center": selection.center}))
            temporary.replace(path)
    except (OSError, RuntimeError):
        return
