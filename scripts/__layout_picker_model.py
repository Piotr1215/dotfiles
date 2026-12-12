"""Geometry, window assignment and hint keys for the layout picker."""

import string
from dataclasses import dataclass


@dataclass(frozen=True)
class Shape:
    key: str
    name: str
    # x, y, width, height on a 2×2 grid, with the primary tile first.
    cells: tuple[tuple[int, int, int, int], ...]

    def frames(self, work_area):
        x, y, width, height = work_area
        for col, row, cols, rows in self.cells:
            left, right = col * width // 2, (col + cols) * width // 2
            top, bottom = row * height // 2, (row + rows) * height // 2
            yield x + left, y + top, right - left, bottom - top


SHAPES = (
    Shape("1", "Split", ((0, 0, 1, 2), (1, 0, 1, 2))),
    Shape("2", "Stack", ((0, 0, 1, 2), (1, 0, 1, 1), (1, 1, 1, 1))),
    Shape("3", "Wide bottom", ((0, 1, 2, 1), (0, 0, 1, 1), (1, 0, 1, 1))),
    Shape("4", "Grid", ((0, 0, 1, 1), (1, 0, 1, 1), (0, 1, 1, 1), (1, 1, 1, 1))),
)


def arrange(shape, work_area, windows, active, requested, previous=()):
    """Return one complete assignment in tile order, or None if it can't fit."""
    frames = tuple(shape.frames(work_area))
    count = len(frames)
    if len(windows) < count or len(requested) > count:
        return None

    # Prefer the focused window in the primary tile when setting up a new
    # arrangement. Keep known positions when applying an arrangement again.
    order = dict.fromkeys((active, *requested, *(win.xid for win in windows)))
    ranks = {xid: len(order) - index for index, xid in enumerate(order)}
    full = (1 << count) - 1
    best = {0: ((0, 0, 0, 0, 0), (None,) * count)}
    for index, window in enumerate(windows):
        for mask, (score, placed) in tuple(best.items()):
            for slot, (_, _, width, height) in enumerate(frames):
                bit = 1 << slot
                if mask & bit or width < window.min_width or height < window.min_height:
                    continue
                priority = (
                    window.xid in requested,
                    window.xid == active,
                    1 << (len(windows) - index - 1),
                    slot < len(previous) and previous[slot] == (window.xid, window.wm_class),
                    ranks[window.xid] * (count - slot),
                )
                total = tuple(a + b for a, b in zip(score, priority))
                next_mask = mask | bit
                if next_mask not in best or total > best[next_mask][0]:
                    best[next_mask] = (total, placed[:slot] + (window,) + placed[slot + 1:])
    if full in best and best[full][0][0] == len(requested):
        return best[full][1]
    return None


MNEMONICS = {
    "codex": "c", "alacritty": "t", "terminal": "t", "slack": "s",
    "chrome": "b", "chromium": "b", "librewolf": "b", "firefox": "b",
    "obsidian": "o", "zed": "z",
}


def window_hints(windows):
    """Give each window a stable, prefix-free hint for this set of windows."""
    alphabet = string.ascii_lowercase
    free = set(alphabet)
    free.remove("x")  # Prefix for overflow hints when more than 25 windows are open.
    ordered = sorted(windows, key=lambda window: window.xid)
    hints = {}
    for window in ordered:
        key = MNEMONICS.get(window.app.casefold())
        if key in free:
            hints[window.xid] = key
            free.remove(key)
    remaining = [window for window in ordered if window.xid not in hints]
    for window in remaining[:len(free)]:
        key = next((letter for letter in window.app.casefold() if letter in free), min(free))
        hints[window.xid] = key
        free.remove(key)
    overflow = [window for window in remaining if window.xid not in hints]
    digits = 1
    while 26**digits < len(overflow):
        digits += 1
    for index, window in enumerate(overflow):
        suffix = "".join(alphabet[index // 26**i % 26] for i in reversed(range(digits)))
        hints[window.xid] = "x" + suffix
    return hints
