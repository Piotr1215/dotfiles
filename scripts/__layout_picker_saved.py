"""Recent and named layouts, stored by app identity so they outlive window ids."""

import json
import os
from dataclasses import dataclass
from pathlib import Path

from __layout_picker_apps import is_app_key

LIMIT = 9
RECENT = 5


@dataclass(frozen=True)
class SavedLayout:
    keys: str | tuple[str, ...]
    divider: int | None = None
    name: str = ""
    center: bool = False

    def same_shape(self, other):
        return (self.keys, self.divider, self.center) == (other.keys, other.divider, other.center)


def default_path():
    state = os.environ.get("XDG_STATE_HOME") or str(Path.home() / ".local/state")
    return Path(state) / "layout-picker" / "layouts.json"


def valid(layout):
    return (1 <= len(layout.keys) <= 4 and all(is_app_key(key) for key in layout.keys)
            and layout.center in (False, True)
            and not (layout.center and (layout.divider is not None or len(layout.keys) < 2))
            and (layout.divider is None
                 or (type(layout.divider) is int and 0 < layout.divider < len(layout.keys))))


def load(path):
    """Named layouts first, then recent ones, newest first; [] when unreadable."""
    try:
        rows = json.loads(Path(path).read_text())
    except (OSError, ValueError):
        return []
    if not isinstance(rows, list):
        return []
    layouts = []
    for row in rows:
        # One bad row costs only itself, not every saved layout.
        try:
            keys = row["keys"]
            if isinstance(keys, list):
                keys = tuple(keys)
            if not isinstance(keys, (str, tuple)):
                continue
            layout = SavedLayout(keys, row.get("divider"), str(row.get("name", "")),
                                 row.get("center", False))
        except (TypeError, KeyError, AttributeError):
            continue
        if valid(layout):
            layouts.append(layout)
    named = [layout for layout in layouts if layout.name]
    recent = [layout for layout in layouts if not layout.name]
    return (named + recent)[:LIMIT]


def write(path, layouts):
    path = Path(path)
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        temporary = path.with_suffix(".tmp")
        temporary.write_text(json.dumps([
            {"keys": layout.keys, "divider": layout.divider,
             **({"name": layout.name} if layout.name else {}),
             **({"center": True} if layout.center else {})}
            for layout in layouts
        ], indent=1))
        temporary.replace(path)
    except OSError:
        pass


def remember(path, layout):
    """Put a kept layout first among the recent ones, unless a name already covers it."""
    if not valid(layout):
        return load(path)
    layouts = load(path)
    named = [saved for saved in layouts if saved.name]
    if any(saved.same_shape(layout) for saved in named):
        return layouts
    recent = [saved for saved in layouts if not saved.name and not saved.same_shape(layout)]
    layouts = (named + [SavedLayout(layout.keys, layout.divider, center=layout.center)]
               + recent[:RECENT - 1])[:LIMIT]
    write(path, layouts)
    return layouts


def name(path, layout, title):
    """Name a layout, replacing any saved entry of the same shape or the same name."""
    title = " ".join(title.split())
    if not valid(layout) or not title:
        return load(path)
    layouts = [saved for saved in load(path)
               if not saved.same_shape(layout) and saved.name.casefold() != title.casefold()]
    named = [saved for saved in layouts if saved.name]
    recent = [saved for saved in layouts if not saved.name]
    layouts = (named + [SavedLayout(layout.keys, layout.divider, title, layout.center)] + recent)[:LIMIT]
    write(path, layouts)
    return layouts


def forget(path, index):
    layouts = load(path)
    if 0 <= index < len(layouts):
        del layouts[index]
        write(path, layouts)
    return layouts


def put_back(path, index, layout):
    """Return a forgotten layout to its old place, unless that shape is saved again."""
    layouts = load(path)
    if not valid(layout) or any(saved.same_shape(layout) for saved in layouts):
        return layouts
    layouts.insert(min(index, len(layouts)), layout)
    write(path, layouts[:LIMIT])
    return load(path)
