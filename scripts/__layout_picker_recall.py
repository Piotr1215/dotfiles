"""Remember exact picker layouts while the desktop still matches them."""

import json

from __layout_picker_apps import app_key
from __layout_picker_model import Choice, Selection, frames


def describe(states):
    return [[xid, pid, *state.geometry] for xid, (pid, state) in states.items()]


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
        choices = [Choice(app_key(known[xid]), known[xid]) for xid in xids]
        if any(choice.key is None for choice in choices):
            return None
        geometry = frames(area, [choice.window for choice in choices], divider, center)
        states = live.visible_layout(xids)
        if describe(states) != saved["windows"]:
            return None
    except (OSError, ValueError, RuntimeError, TypeError, KeyError, IndexError):
        return None
    selection = Selection()
    selection.choices = choices
    selection.divider = divider
    selection.center = center and divider is None
    selection.target = xids.index(active_xid)
    live.adopt(states)
    return selection, [(xid, *rect) for xid, rect in zip(xids, geometry)]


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
