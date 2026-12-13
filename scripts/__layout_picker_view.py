"""Text the layout picker shows: tile labels, the layout strip and key hints."""

# Firefox-based browsers separate the page from their name with an em dash.
SEPARATORS = (" - ", " \N{EM DASH} ", " \N{EN DASH} ", " | ")


def _names(app_name, aliases):
    return {app_name.casefold(), *(alias.casefold() for alias in aliases)}


def _is_app(text, names):
    text = text.strip().casefold()
    return text in names or any(name in text for name in names if len(name) > 3)


def window_detail(app_name, aliases, title):
    """Return the part of a title that tells a window apart, or "" when it adds nothing.

    Browsers and chat apps put their own name at one end of the title, so drop
    it there: "GTK docs - LibreWolf" becomes "GTK docs".
    """
    names = _names(app_name, aliases)
    text = " ".join(title.split())
    for separator in SEPARATORS:
        head, found, tail = text.rpartition(separator)
        if found and head and _is_app(tail, names):
            text = head.strip()
            break
    for separator in SEPARATORS:
        head, found, tail = text.partition(separator)
        if found and tail and _is_app(head, names):
            text = tail.strip()
            break
    return "" if not text or text.casefold() in names else text


def _groups(indices, rects, axis):
    """Split tiles at gaps along one axis, or return None when no cut exists."""
    spans = sorted(indices, key=lambda index: (rects[index][axis], rects[index][1 - axis]))
    groups, end = [], None
    for index in spans:
        start, stop = rects[index][axis], rects[index][axis] + rects[index][axis + 2]
        if end is None or start >= end:
            groups.append([])
            end = stop
        else:
            end = max(end, stop)
        groups[-1].append(index)
    return groups if len(groups) > 1 else None


def strip_tokens(rects, nested=False, indices=None):
    """Describe tile placement as ("key", index) and ("sep", text) tokens.

    "│" separates side-by-side columns, tiles stacked in a column follow each
    other, and "─" separates full-width rows: [a] │ [l] [d] is Alacritty on
    the left with LibreWolf over Codex on the right.
    """
    if indices is None:
        indices = list(range(len(rects)))
    if len(indices) <= 1:
        return [("key", index) for index in indices]
    for axis, separator in ((0, "│"), (1, " " if nested else "─")):
        groups = _groups(indices, rects, axis)
        if groups:
            tokens = []
            for number, group in enumerate(groups):
                if number:
                    tokens.append(("sep", separator))
                tokens += strip_tokens(rects, nested or axis == 0, group)
            return tokens
    return [("key", index) for index in indices]


def strip_text(keys, rects):
    """Plain-text strip such as "a │ l d" for listing saved layouts."""
    return " ".join(keys[value] if kind == "key" else value
                    for kind, value in strip_tokens(rects) if value != " ")


def divider_hint(count, divider, target):
    """Label for |, matching what Selection.divide() will do."""
    if count == 0:
        return None
    if divider is not None and (target is None or target == 0):
        return "Remove split"
    if count == 1:
        return "Split, then type the right side"
    return "Move selected window left"


def number_range(count):
    return "1" if count == 1 else f"1-{count}"


def context_hints(count, selected, divider, target, can_undo, saved=0, recalled=False,
                  repeated=False):
    """Shortcuts that act on the current state, as (key, label) pairs."""
    if count == 0:
        hints = [("Letter", "Add or launch an app")]
        if saved:
            hints.append((number_range(saved), "Open a saved layout"))
    elif selected:
        hints = [("Number", "Swap with tile"), ("Shift+letter", "Replace"),
                 ("Ctrl+number", "Remove")]
        if recalled:
            hints.insert(0, ("Letter", "Start over"))
    else:
        hints = [("Letter", "Add a window")]
        if count == 2:
            hints.append(("Tab", "Swap windows"))
        elif repeated:
            hints.append(("Tab", "Next window"))
        if count >= 2:
            hints.append(("Arrows", "Select"))
    if (label := divider_hint(count, divider, target if selected else None)) is not None:
        hints.append(("|", label))
    if can_undo:
        hints.append(("Ctrl+Z", "Undo"))
    return hints


SHORTCUTS = (
    ("Letter", "Add or launch that app; again removes it"),
    ("Shift+letter", "Replace the selected tile"),
    ("Arrows, Ctrl+H J K L", "Select a tile"),
    ("Number", "Swap the selected tile with that tile"),
    ("Ctrl+number", "Remove a tile"),
    ("Tab", "Swap two windows, or show an app's next window"),
    ("|", "Split around the selected window, or remove the split"),
    ("Backspace", "Clear the selection, or remove the last tile"),
    ("Ctrl+Z", "Undo"),
    ("Ctrl+C", "Clear every tile"),
    ("Ctrl+S", "Name this layout"),
    ("1-9", "Open a saved layout, when no tiles are placed"),
    ("Ctrl+1-9", "Forget a saved layout, when no tiles are placed"),
    ("Esc, Enter", "Keep the layout and close"),
    ("?", "Show or hide this list"),
)
