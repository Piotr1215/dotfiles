import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
from __layout_picker_apps import APPS
from __layout_picker_model import Selection, frames
from __layout_picker_view import (context_hints, distinct_details, divider_hint, strip_text,
                                  window_detail)
from __layout_picker_x11 import Window

AREA = (0, 0, 1200, 900)


def detail(key, title):
    return window_detail(APPS[key].name, APPS[key].aliases, title)


@pytest.mark.parametrize(("key", "title", "expected"), [
    ("a", "Alacritty", ""),
    ("a", "dotfiles", "dotfiles"),
    ("l", "GTK docs - LibreWolf", "GTK docs"),
    ("l", "GTK docs \N{EM DASH} LibreWolf", "GTK docs"),
    ("d", "ChatGPT", "ChatGPT"),
    ("c", "Inbox (3) - Google Chrome", "Inbox (3)"),
    ("s", "Slack | general | Loft", "general | Loft"),
    ("a", "  ~/dev/dotfiles:   nvim ", "~/dev/dotfiles: nvim"),
    ("c", "", ""),
])
def test_window_detail_keeps_only_the_part_that_tells_windows_apart(key, title, expected):
    assert detail(key, title) == expected


def strip(keys, divider=None):
    return strip_text(keys, frames(AREA, [None] * len(keys), divider))


@pytest.mark.parametrize(("keys", "divider", "expected"), [
    ("a", None, "a"),
    ("ac", None, "a │ c"),
    ("acl", None, "a │ c ─ l"),
    ("acls", None, "a s │ c l"),
    ("ald", 1, "a │ l d"),
    ("alds", 2, "a l │ d s"),
    ("alds", 3, "a l d │ s"),
])
def test_strip_reads_columns_left_to_right_and_stacks_top_to_bottom(keys, divider, expected):
    assert strip(keys, divider) == expected


def test_divider_hint_names_what_bar_will_do():
    assert divider_hint(0, None, None) is None
    assert divider_hint(1, None, None) == "Split, then type the right side"
    assert divider_hint(3, None, None) == "Move selected window left"
    assert divider_hint(3, 1, None) == "Remove split"
    assert divider_hint(3, 1, 0) == "Remove split"
    assert divider_hint(3, 1, 2) == "Move selected window left"


def test_divider_hint_matches_selection_divide():
    windows = [Window(index, "App", "") for index in range(3)]
    for divider, target in ((None, None), (1, None), (1, 0), (1, 2), (None, 1)):
        selection = Selection()
        selection.choices = Selection.from_keys("acl", None, {"a": windows[:1], "c": windows[1:2],
                                                              "l": windows[2:]}).choices
        selection.divider, selection.target = divider, target
        label = divider_hint(3, divider, target)
        selection.divide()
        assert (selection.divider is None) == (label == "Remove split")


def test_context_hints_follow_the_state():
    def keys(*args, **kwargs):
        return dict(context_hints(*args, **kwargs))

    assert keys(0, False, None, None, False) == {"Letter": "Add or launch an app"}
    assert keys(0, False, None, None, False, saved=3)["1-3"] == "Open a saved layout"
    assert keys(0, False, None, None, False, saved=1)["1"] == "Open a saved layout"
    assert keys(2, False, None, None, False)["Tab"] == "Swap windows"
    assert keys(3, False, None, None, False, repeated=True)["Tab"] == "Next window"
    assert "Tab" not in keys(3, False, None, None, False)
    selected = keys(3, True, None, 1, True)
    assert selected["Number"] == "Swap with tile"
    assert selected["Shift+letter"] == "Replace"
    assert selected["Ctrl+number"] == "Remove"
    assert selected["Ctrl+Z"] == "Undo"
    assert "Arrows" not in selected
    assert keys(3, True, None, 1, False, recalled=True)["Letter"] == "Start over"
    assert "Ctrl+Z" not in keys(1, False, None, None, False)


def test_from_keys_takes_open_windows_and_leaves_the_rest_to_launch():
    chrome = Window(2, "Chrome", "")
    selection = Selection.from_keys("acc", 1, {"a": [Window(1, "Alacritty", "")], "c": [chrome]})
    assert [choice.window and choice.window.xid for choice in selection.choices] == [1, 2, None]
    assert selection.divider == 1
    assert Selection.from_keys("ac", 2, {}).divider is None


def test_distinct_details_lead_with_the_segment_that_differs():
    eu = "decoder@serval: ~/dev/platform/production-eu/payments/overlays/staging | zsh"
    us = eu.replace("-eu/", "-us/")
    assert distinct_details([eu, us], [30, 30]) == [
        ("…/production-eu/payments/overlays/staging | zsh", True),
        ("…/production-us/payments/overlays/staging | zsh", True)]
    # Room enough, identical titles, or a difference at the start: unchanged.
    assert distinct_details([eu, us], [200, 200]) == [(eu, False), (us, False)]
    assert distinct_details([eu, eu], [30, 30]) == [(eu, False), (eu, False)]
    assert distinct_details(["dotfiles", "claude"], [3, 3]) == [("dotfiles", False), ("claude", False)]


def test_four_tiles_offer_replace_instead_of_add():
    hints = dict(context_hints(4, False, None, None, False))
    assert hints.get("Shift+letter") == "Replace" and "Letter" not in hints


def test_center_hint_matches_selection_stage():
    from __layout_picker_view import center_hint
    windows = [Window(index, "Chrome", "") for index in range(3)]
    for center, target in ((True, 0), (True, None), (True, 2), (False, 1), (False, None)):
        selection = Selection()
        for window in windows:
            selection.toggle("c", [window])
        selection.center, selection.target = center, target
        label = center_hint(3, center, target)
        selection.stage()
        assert (not selection.center) == (label == "Back to grid")
    assert center_hint(1, False, None) == "Center, then type the sides"
    hints = dict(context_hints(3, True, None, 0, False, center=True))
    assert hints["_"] == "Back to grid" and "|" not in hints
    assert "_" not in dict(context_hints(3, True, None, 0, False))
