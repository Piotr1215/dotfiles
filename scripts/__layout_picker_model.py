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


@dataclass
class Choice:
    key: str
    window: Window | None = None
    previous: tuple[str, Window] | None = None


class Selection:
    def __init__(self):
        self.choices = []
        self.divider = None
        self.target = None

    @classmethod
    def from_keys(cls, keys, divider, window_groups):
        """Build a layout from app keys; keys past the open windows wait for a launch."""
        selection = cls()
        for key in keys:
            window = selection.next_window(window_groups.get(key, ()))
            selection.choices.append(Choice(key, window))
        if divider is not None and 0 < divider < len(selection.choices):
            selection.divider = divider
        return selection

    def checkpoint(self):
        return tuple(replace(choice) for choice in self.choices), self.divider, self.target

    def restore(self, checkpoint):
        choices, self.divider, self.target = checkpoint
        self.choices = [replace(choice) for choice in choices]

    def clockwise_indices(self):
        count = len(self.choices)
        if self.divider is not None and 0 < self.divider < count:
            return (0, *range(self.divider, count), *range(self.divider - 1, 0, -1))
        return tuple(range(count))

    def highlighted_index(self):
        if self.target is not None:
            return self.target
        return len(self.choices) - 1 if self.choices else None

    def numbered_index(self, number):
        order = self.clockwise_indices()
        return order[number - 1] if 1 <= number <= len(order) else None

    def move_target(self, rectangles, axis, step):
        """Select the nearest tile across an edge, starting from the highlight."""
        if not rectangles:
            return False
        current = self.highlighted_index()
        origin = rectangles[current]
        cross = 1 - axis
        edge = origin[axis] + (origin[axis + 2] if step > 0 else 0)
        center = 2 * origin[cross] + origin[cross + 2]
        candidates = []
        for index in self.clockwise_indices():
            other = rectangles[index]
            other_edge = other[axis] + (other[axis + 2] if step < 0 else 0)
            distance = step * (other_edge - edge)
            overlap = (min(origin[cross] + origin[cross + 2], other[cross] + other[cross + 2])
                       - max(origin[cross], other[cross]))
            if distance >= 0 and overlap > 0:
                alignment = abs(2 * other[cross] + other[cross + 2] - center)
                candidates.append((distance, alignment, index))
        nearest = min(candidates, key=lambda tile: (tile[0], tile[1]), default=None)
        target = nearest[2] if nearest else current
        changed = target != self.target
        self.target = target
        return changed

    def _swap(self, left, right):
        self.choices[left], self.choices[right] = self.choices[right], self.choices[left]

    def swap_target(self, number):
        source = self.highlighted_index()
        destination = self.numbered_index(number)
        if source is None or destination is None or source == destination:
            return False
        self._swap(source, destination)
        self.target = destination
        return True

    def divide(self):
        highlighted = self.highlighted_index()
        if highlighted is None:
            raise ValueError("Select a window before pressing |.")
        if self.divider is not None and (self.target is None or self.target == 0):
            self.divider = None
            return
        for index in range(highlighted, 0, -1):
            self._swap(index, index - 1)
        self.divider = 1
        if len(self.choices) > 1:
            self.target = 0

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
        elif self.divider == len(self.choices):
            self.divider = None
        elif self.choices:
            return self.remove(len(self.choices) - 1)
        return None

    def next_window(self, windows):
        taken = {choice.window.xid for choice in self.choices if choice.window}
        taken.update(choice.previous[1].xid for choice in self.choices if choice.previous)
        return next((win for win in sorted(windows, key=lambda win: win.xid) if win.xid not in taken), None)

    def replace_highlighted(self, key, windows):
        index = self.highlighted_index()
        if index is None:
            raise ValueError("Select a tile to replace first.")
        window = self.next_window(windows)
        if window is None and (windows or any(choice.key == key for choice in self.choices)):
            raise ValueError("No unused window for that key.")
        current = self.choices[index]
        previous = (current.key, current.window) if current.window else current.previous
        choice = Choice(key, window, previous if window is None else None)
        self.choices[index] = choice
        self.target = index
        return choice

    def cancel_pending(self, index, available):
        previous = self.choices[index].previous
        if previous is not None and previous[1].xid in available:
            self.choices[index] = Choice(*previous)
        else:
            self.remove(index)

    def toggle(self, key, windows):
        """Return the added choice, or None when the key removes a choice."""
        window = self.next_window(windows)
        full = len(self.choices) == 4
        if window is None or full:
            for index in reversed(range(len(self.choices))):
                if self.choices[index].key == key:
                    self.remove(index)
                    return None
        if full:
            raise ValueError("Four windows selected. Backspace removes the last.")
        if window is None:
            if windows:
                raise ValueError("No unused window for that key.")
        choice = Choice(key, window)
        self.choices.append(choice)
        return choice

    def resolve(self, window_groups):
        for choice in self.choices:
            if choice.window is None:
                choice.window = self.next_window(window_groups.get(choice.key, ()))
                if choice.window is not None:
                    choice.previous = None

    def sync_windows(self, windows, window_groups):
        """Follow the desktop: fresh titles, and a closed window's tile takes the
        app's next free window or goes away. Returns True when a tile changed."""
        current = {window.xid: window for window in windows}
        changed = False
        for index in reversed(range(len(self.choices))):
            choice = self.choices[index]
            if choice.previous and choice.previous[1].xid not in current:
                choice.previous = None
            if choice.window is None:
                continue
            if choice.window.xid in current:
                choice.window = current[choice.window.xid]
                continue
            changed = True
            choice.window = None
            choice.window = self.next_window(window_groups.get(choice.key, ()))
            if choice.window is None:
                self.remove(index)
        return changed

    def cycle(self, window_groups):
        """Swap a pair or rotate a repeated app."""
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
                    if len(by_key[choice.key]) > 1), self.choices[-1].key)
        slots = by_key[key]
        if any(choice.window is None for choice in slots):
            return False
        if len(slots) == 1:
            available = sorted(window_groups.get(key, ()), key=lambda window: window.xid)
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
