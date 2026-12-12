"""Window selection and geometry for the letter-driven layout picker."""

from dataclasses import dataclass, replace

from __layout_picker_x11 import Window


# Tile order is clockwise from the top left. For three windows the last
# window spans the bottom row.
CELLS = {
    1: ((0, 0, 2, 2),),
    2: ((0, 0, 1, 2), (1, 0, 1, 2)),
    3: ((0, 0, 1, 1), (1, 0, 1, 1), (0, 1, 2, 1)),
    4: ((0, 0, 1, 1), (1, 0, 1, 1), (1, 1, 1, 1), (0, 1, 1, 1)),
}



def _column_frames(work_area, windows, divider):
    x, y, width, height = work_area
    columns = (windows[:divider], windows[divider:])
    minima = [max(win.min_width if win else 1 for win in column) for column in columns]
    if sum(minima) > width:
        raise ValueError("These windows don’t fit side by side.")
    if len(columns[0]) == 1:
        ideal = width // 3
    elif len(columns[1]) == 1:
        ideal = width * 2 // 3
    else:
        ideal = width // 2
    split = max(minima[0], min(ideal, width - minima[1]))
    result = []
    for column, left, column_width in zip(columns, (x, x + split), (split, width - split)):
        row_minima = [win.min_height if win else 1 for win in column]
        if sum(row_minima) > height:
            raise ValueError("These windows don’t fit stacked on this screen.")
        remaining = height
        top = y
        for index, minimum in enumerate(row_minima):
            room = remaining - sum(row_minima[index + 1:])
            row_height = max(minimum, min(remaining // (len(column) - index), room))
            result.append((left, top, column_width, row_height))
            top += row_height
            remaining -= row_height
    return tuple(result)


def frames(work_area, windows, divider=None):
    """Split the work area in typing order, adjusting for minimum sizes."""
    if divider is not None and 0 < divider < len(windows):
        return _column_frames(work_area, windows, divider)
    cells = CELLS[len(windows)]
    x, y, width, height = work_area

    def split(size, axis, minima):
        bounds = [1, 1]
        for cell, minimum in zip(cells, minima):
            if cell[axis + 2] == 2:
                if minimum > size:
                    raise ValueError("A selected window is too large for this screen.")
            else:
                bounds[cell[axis]] = max(bounds[cell[axis]], minimum)
        if sum(bounds) > size:
            raise ValueError("These windows don’t fit this layout on this screen.")
        return (0, max(bounds[0], min(size // 2, size - bounds[1])), size)

    columns = split(width, 0, (win.min_width if win else 1 for win in windows))
    rows = split(height, 1, (win.min_height if win else 1 for win in windows))
    return tuple(
        (x + columns[col], y + rows[row],
         columns[col + cols] - columns[col], rows[row + count] - rows[row])
        for col, row, cols, count in cells
    )


def floating_frame(work_area, window):
    """Use the square size from the Super+Shift+R window size cycle."""
    x, y, width, height = work_area
    side = min(width // 3, height)
    float_width = max(side, window.min_width)
    float_height = max(side, window.min_height)
    if float_width > width or float_height > height:
        raise ValueError("The pinned window is too large for this screen.")
    return x + min(40, width - float_width), y + (height - float_height) // 2, float_width, float_height


@dataclass
class Choice:
    key: str
    window: Window | None = None
    pinned: bool = False


class Selection:
    def __init__(self):
        self.choices = []
        self.divider = None
        self.target = None

    def checkpoint(self):
        return tuple(replace(choice) for choice in self.choices), self.divider, self.target

    def restore(self, checkpoint):
        choices, self.divider, self.target = checkpoint
        self.choices = [replace(choice) for choice in choices]

    def grid_indices(self):
        return tuple(index for index, choice in enumerate(self.choices) if not choice.pinned)

    def highlighted_index(self):
        if self.target is not None:
            return self.target
        return len(self.choices) - 1 if self.choices else None

    def grid_divider(self):
        if self.divider is not None:
            return sum(index < self.divider for index in self.grid_indices()) or None
        return None

    def clockwise_indices(self):
        grid = self.grid_indices()
        divider = self.grid_divider()
        if divider is not None and divider < len(grid):
            return (grid[0], *grid[divider:], *reversed(grid[1:divider]))
        return grid

    def toggle_pin(self, index):
        choice = self.choices[index]
        if choice.pinned and len(self.grid_indices()) == 4:
            raise ValueError("Four windows selected. Remove a tile before unpinning.")
        choice.pinned = not choice.pinned

    def select_target(self, key):
        matches = [index for index, choice in reversed(list(enumerate(self.choices)))
                   if choice.key == key and choice.window is not None]
        if not matches:
            return False
        index = matches.index(self.target) + 1 if self.target in matches else 0
        self.target = matches[index % len(matches)]
        return True

    def _swap(self, left, right):
        first, second = self.choices[left], self.choices[right]
        first.key, second.key = second.key, first.key
        first.window, second.window = second.window, first.window

    def swap_target(self, key):
        if self.target is None:
            return False
        for index in reversed(range(len(self.choices))):
            choice = self.choices[index]
            if index != self.target and choice.key == key and choice.window is not None:
                self._swap(self.target, index)
                self.target = None
                return True
        return False

    def divide(self):
        if self.target is not None:
            if self.choices[self.target].pinned:
                self.toggle_pin(self.target)
            self.choices.insert(0, self.choices.pop(self.target))
            self.divider = 1
            self.target = None
            return
        if self.divider is not None:
            self.divider = None
            return
        if not 0 < len(self.grid_indices()) < 4:
            raise ValueError("Put | between the left and right window keys.")
        self.divider = len(self.choices)

    def remove(self, index):
        choice = self.choices.pop(index)
        if self.target == index:
            self.target = None
        elif self.target is not None and index < self.target:
            self.target -= 1
        if self.divider is not None and index < self.divider:
            self.divider = self.divider - 1 or None
        return choice

    def backspace(self):
        if self.target is not None:
            self.target = None
        elif self.divider is not None and self.grid_divider() == len(self.grid_indices()):
            self.divider = None
        elif self.choices:
            return self.remove(len(self.choices) - 1)
        return None

    def next_window(self, windows):
        taken = {choice.window.xid for choice in self.choices if choice.window}
        return next((win for win in sorted(windows, key=lambda win: win.xid) if win.xid not in taken), None)

    def toggle(self, key, windows, pinned=False):
        """Return the added choice, or None when the key removes a choice."""
        window = self.next_window(windows)
        full = not pinned and len(self.grid_indices()) == 4
        if window is None or full:
            for index in reversed(range(len(self.choices))):
                if self.choices[index].key == key:
                    if pinned:
                        self.toggle_pin(index)
                    else:
                        self.remove(index)
                    return None
        if full:
            raise ValueError("Four windows selected. Backspace removes the last.")
        if window is None:
            if windows:
                raise ValueError("No unused window for that key.")
        choice = Choice(key, window, pinned)
        self.choices.append(choice)
        return choice

    def resolve(self, window_groups):
        for choice in self.choices:
            if choice.window is None:
                choice.window = self.next_window(window_groups.get(choice.key, ()))

    def cycle(self, window_groups):
        """Swap a pair or rotate a repeated app, keeping each slot's flags."""
        if not self.choices:
            return False
        if len(self.choices) == 2:
            left, right = self.choices
            if left.window is None or right.window is None:
                return False
            self._swap(0, 1)
            return True

        by_key = {}
        for choice in self.choices:
            by_key.setdefault(choice.key, []).append(choice)
        key = next((choice.key for choice in reversed(self.choices)
                    if len(by_key[choice.key]) > 1), None)
        if key is None:
            grid = self.grid_indices()
            if len(grid) == 2 and all(self.choices[index].window for index in grid):
                self._swap(*grid)
                return True
            key = self.choices[-1].key
        slots = by_key[key]
        if any(choice.window is None for choice in slots):
            return False
        if len(slots) == 1:
            taken = {choice.window.xid for choice in self.choices if choice.window and choice is not slots[0]}
            available = sorted((window for window in window_groups.get(key, ()) if window.xid not in taken),
                               key=lambda window: window.xid)
            if len(available) < 2:
                return False
            index = next((index for index, win in enumerate(available)
                          if win.xid == slots[0].window.xid), -1)
            slots[0].window = available[(index + 1) % len(available)]
        else:
            selected = [choice.window for choice in slots]
            for slot, window in zip(slots, selected[1:] + selected[:1]):
                slot.window = window
        return True
