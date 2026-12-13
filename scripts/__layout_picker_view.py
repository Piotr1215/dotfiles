"""Text the layout picker shows: tile labels, the layout strip and key hints."""

import re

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


_SEPARATOR = re.compile(r"[/\\\s|:]+")
_TOKENS = re.compile(r"[/\\\s|:]+|[^/\\\s|:]+")


def distinct_details(details, rooms):
    """Lead each too-long detail with the part that differs from its siblings.

    Two terminals in ~/dev/platform/production-eu/... and .../production-us/...
    would ellipsize to the same text, so drop the shared start up to the path
    segment that differs: "…/production-eu/payments/…". Returns (text, trimmed)
    pairs; a trimmed text should be cut at its end, not its middle.
    """
    unique = [_TOKENS.findall(text) for text in dict.fromkeys(filter(None, details))]
    shared = 0
    if len(unique) > 1:
        while all(len(tokens) > shared for tokens in unique) and len({tokens[shared] for tokens in unique}) == 1:
            shared += 1
    result = []
    for text, room in zip(details, rooms):
        tokens = _TOKENS.findall(text)
        if not shared or len(text) <= room or shared >= len(tokens):
            result.append((text, False))
            continue
        lead = "…/" if _SEPARATOR.fullmatch(tokens[shared - 1]) and "/" in tokens[shared - 1] else "…"
        result.append((lead + "".join(tokens[shared:]).lstrip(), True))
    return result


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


def center_hint(count, center, target):
    """Label for _, matching what Selection.stage() will do."""
    if count == 0:
        return None
    if center and (target is None or target == 0):
        return "Back to grid"
    if count == 1:
        return "Center, then type the sides"
    return "Move selected window to the middle"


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
                  repeated=False, center=False):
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
        hints = [("Letter", "Add a window") if count < 4 else ("Shift+letter", "Replace")]
        if count == 2:
            hints.append(("Tab", "Swap windows"))
        elif repeated:
            hints.append(("Tab", "Next window"))
        if count >= 2:
            hints.append(("Arrows", "Select"))
    # Center stage shows its own key; otherwise | is the split on offer.
    if center:
        if (label := center_hint(count, center, target if selected else None)) is not None:
            hints.append(("_", label))
    elif (label := divider_hint(count, divider, target if selected else None)) is not None:
        hints.append(("|", label))
    if can_undo:
        hints.append(("Ctrl+Z", "Undo"))
    return hints


def every_hint_set():
    """Each set of footer hints the picker can show, for sizing the footer."""
    for count in range(5):
        for selected in (False, True):
            for divider in (None, 1):
                for target in (None, 0, 1):
                    for recalled in (False, True):
                        for repeated in (False, True):
                            for center in (False, True):
                                yield context_hints(count, selected, divider, target, True, 9,
                                                    recalled, repeated, center)


SHORTCUTS = (
    ("Letter", "Add that app, or launch it when it is closed"),
    ("Letter again", "Add its next window; with none left, remove it"),
    ("Shift+letter", "Replace the selected tile"),
    ("Arrows, Ctrl+H J K L", "Select a tile"),
    ("Number", "Swap the selected tile with that tile"),
    ("Ctrl+number", "Remove a tile"),
    ("Tab", "Swap two windows, or show an app's next window"),
    ("|", "Split around the selected window, or remove the split"),
    ("_", "Put the selected window in the middle, or back to grid"),
    ("Backspace", "Clear the selection, or remove the last tile"),
    ("Ctrl+Z", "Undo, including a forgotten layout"),
    ("Ctrl+C", "Clear every tile"),
    ("Ctrl+S", "Name this layout"),
    ("1-9", "Open a saved layout, when no tiles are placed"),
    ("Ctrl+1-9", "Forget a saved layout, when no tiles are placed"),
    ("Esc, Enter", "Keep and close from the layout"),
    ("?", "Show or hide this list"),
)
