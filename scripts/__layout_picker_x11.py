"""X11 window discovery and exact placement for the layout picker."""

import re
import subprocess
from dataclasses import dataclass


@dataclass(frozen=True)
class Window:
    xid: int
    app: str
    title: str
    min_width: int = 1
    min_height: int = 1
    wm_class: str = ""


def _run(*args):
    try:
        return subprocess.run(args, capture_output=True, text=True, errors="replace", timeout=3)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise RuntimeError(f"Could not run {args[0]} for Layout Picker: {error}") from error


def _property(properties, name):
    return next((line for line in properties.splitlines() if line.startswith(name)), "")


def _window_name(wm_class):
    values = re.findall(r'"((?:[^"\\]|\\.)*)"', wm_class)
    instance, cls = (values + ["", ""])[:2]
    names = {instance.casefold(), cls.casefold()}
    if "codex" in names or (cls.casefold() == "chatgpt" and instance.casefold().endswith("/codex)")):
        return "Codex"
    for matches, app in (
        ({"alacritty"}, "Alacritty"),
        ({"slack", "com.slack.slack"}, "Slack"),
        ({"google-chrome"}, "Chrome"),
        ({"librewolf"}, "LibreWolf"),
        ({"chatgpt"}, "ChatGPT"),
    ):
        if names & matches:
            return app
    return cls or instance or "Window"


def _normal_window(properties):
    kind = _property(properties, "_NET_WM_WINDOW_TYPE(")
    if kind and "_NET_WM_WINDOW_TYPE_NORMAL" not in kind:
        return False
    return not _property(properties, "WM_TRANSIENT_FOR(")


def _minimum_size(properties):
    # xprop prints WM_NORMAL_HINTS over several lines.
    match = re.search(r"minimum size: (\d+) by (\d+)", properties)
    if not match:
        return 1, 1
    min_width, min_height = map(int, match.groups())
    extents = _property(properties, "_NET_FRAME_EXTENTS(")
    frame = re.search(r"= (\d+), (\d+), (\d+), (\d+)", extents)
    if frame:
        left, right, top, bottom = map(int, frame.groups())
        min_width += left + right
        min_height += top + bottom
    return min_width, min_height


def snapshot():
    """Return current desktop, active XID, and eligible windows, topmost first."""
    desktop_result = _run("xdotool", "get_desktop")
    if desktop_result.returncode or not desktop_result.stdout.strip().isdigit():
        raise RuntimeError("Could not read the current workspace.")
    desktop = int(desktop_result.stdout.strip())

    active_result = _run("xdotool", "getactivewindow")
    try:
        active_xid = int(active_result.stdout.strip()) if active_result.returncode == 0 else None
    except ValueError:
        active_xid = None

    stacking = _run("xprop", "-root", "_NET_CLIENT_LIST_STACKING")
    stack_ids = []
    if stacking.returncode == 0:
        stack_ids = [int(xid, 16) for xid in re.findall(r"0x[0-9a-fA-F]+", stacking.stdout)]

    listed = _run("wmctrl", "-l")
    if listed.returncode:
        raise RuntimeError("Could not list windows on the current workspace.")
    managed = {}
    for line in listed.stdout.splitlines():
        fields = line.split(maxsplit=3)
        if len(fields) < 3 or fields[1] not in {str(desktop), "-1"}:
            continue
        try:
            xid = int(fields[0], 16)
        except ValueError:
            continue
        properties = _run("xprop", "-id", hex(xid), "WM_CLASS", "WM_NORMAL_HINTS",
                          "_NET_FRAME_EXTENTS", "_NET_WM_WINDOW_TYPE", "WM_TRANSIENT_FOR")
        if properties.returncode or not _normal_window(properties.stdout):
            continue
        class_property = _property(properties.stdout, "WM_CLASS(")
        classes = re.findall(r'"((?:[^"\\]|\\.)*)"', class_property)
        wm_class = classes[-1] if classes else ""
        min_width, min_height = _minimum_size(properties.stdout)
        title = fields[3] if len(fields) > 3 else ""
        managed[xid] = Window(xid, _window_name(class_property), title, min_width,
                              min_height, wm_class)

    # EWMH stacking order is bottom to top. Unreported windows are appended
    # deterministically so the list remains complete if a WM omits an entry.
    ordered_ids = list(reversed(stack_ids))
    ordered_ids.extend(sorted(set(managed) - set(ordered_ids)))
    windows = tuple(managed[xid] for xid in ordered_ids if xid in managed)
    return desktop, active_xid, windows


def tile_xid(xid, x, y, width, height):
    """Place and raise an exact managed window through Mutter's TileHelper."""
    result = _run("gdbus", "call", "--session", "-d", "org.gnome.Shell",
                  "-o", "/org/gnome/Shell/Extensions/TileHelper", "-m",
                  "org.gnome.Shell.Extensions.TileHelper.TileXid", str(xid),
                  str(x), str(y), str(width), str(height))
    if result.returncode or result.stdout.strip() != "(true,)":
        raise RuntimeError(f"Could not place {xid:x}. The layout may be incomplete.")


def apply_layout(desktop: int, placements: list[tuple[int, int, int, int, int]],
                 active_xid: int | None):
    """Validate the whole selection, tile it, and restore useful focus."""
    if not 2 <= len(placements) <= 4:
        raise RuntimeError("Choose a layout with two to four windows.")
    if len({placement[0] for placement in placements}) != len(placements):
        raise RuntimeError("The layout contains the same window more than once.")

    current, _, windows = snapshot()
    if current != desktop:
        raise RuntimeError("The workspace changed while the layout picker was open.")
    available = {window.xid: window for window in windows}
    if any(xid not in available for xid, *_ in placements):
        raise RuntimeError("A selected window closed or moved workspace. Open the picker again.")
    if any(width < available[xid].min_width or height < available[xid].min_height
           for xid, _, _, width, height in placements):
        raise RuntimeError("A selected window no longer fits. Open the picker again.")

    # The helper activates each tile; place the window we want focused last.
    focus = active_xid if any(p[0] == active_xid for p in placements) else placements[0][0]
    for placement in sorted(placements, key=lambda tile: tile[0] == focus):
        tile_xid(*placement)
