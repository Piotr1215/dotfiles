import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
from __layout_picker_model import Selection, frames
from __layout_picker_x11 import Window


CHROME_1 = Window(1, "Chrome", "First")
CHROME_2 = Window(2, "Chrome", "Second")
ALACRITTY = Window(3, "Alacritty", "")
LIBREWOLF = Window(4, "LibreWolf", "")
SLACK = Window(5, "Slack", "")
AREA = (0, 30, 1200, 900)


def test_repeated_letter_picks_next_unused_window_in_stable_order():
    selection = Selection()
    assert selection.toggle("c", [CHROME_2, CHROME_1]).window == CHROME_1
    assert selection.toggle("c", [CHROME_1, CHROME_2]).window == CHROME_2
    assert selection.toggle("c", [CHROME_1, CHROME_2]) is None
    assert [choice.window for choice in selection.choices] == [CHROME_1]


def test_tapping_selected_app_removes_its_tile_and_keeps_remaining_order():
    selection = Selection()
    selection.toggle("c", [CHROME_1])
    selection.toggle("a", [ALACRITTY])
    selection.toggle("l", [LIBREWOLF])
    assert selection.toggle("a", [ALACRITTY]) is None
    assert [choice.window for choice in selection.choices] == [CHROME_1, LIBREWOLF]


def test_tapping_pending_app_removes_its_reserved_tile():
    selection = Selection()
    assert selection.toggle("l", []).window is None
    assert selection.toggle("l", []) is None
    selection.resolve({"l": [LIBREWOLF]})
    assert selection.choices == []


def test_app_startup_preserves_typing_order_even_when_apps_open_out_of_order():
    selection = Selection()
    assert selection.toggle("l", []).window is None
    assert selection.toggle("c", []).window is None
    selection.toggle("a", [ALACRITTY])
    selection.resolve({"c": [CHROME_1]})
    assert [choice.window for choice in selection.choices] == [None, CHROME_1, ALACRITTY]
    selection.resolve({"l": [LIBREWOLF]})
    assert [choice.window for choice in selection.choices] == [LIBREWOLF, CHROME_1, ALACRITTY]


def test_split_follows_typing_order():
    assert frames(AREA, [ALACRITTY, CHROME_1]) == ((0, 30, 600, 900), (600, 30, 600, 900))


def test_three_windows_use_wide_bottom_or_a_visual_divider():
    windows = [CHROME_1, CHROME_2, ALACRITTY]
    assert frames(AREA, windows) == ((0, 30, 600, 450), (600, 30, 600, 450), (0, 480, 1200, 450))
    assert frames(AREA, windows, divider=1) == (
        (0, 30, 400, 900), (400, 30, 800, 450), (400, 480, 800, 450),
    )
    assert frames(AREA, windows, divider=2) == (
        (0, 30, 800, 450), (0, 480, 800, 450), (800, 30, 400, 900),
    )


def test_divider_stays_on_screen_boundary_as_right_column_grows():
    selection = Selection()
    selection.toggle("a", [ALACRITTY])
    selection.divide()
    selection.toggle("c", [CHROME_2, CHROME_1])
    assert frames(AREA, [choice.window for choice in selection.choices], selection.divider) == (
        (0, 30, 400, 900), (400, 30, 800, 900),
    )
    selection.toggle("c", [CHROME_2, CHROME_1])
    assert frames(AREA, [choice.window for choice in selection.choices], selection.divider) == (
        (0, 30, 400, 900), (400, 30, 800, 450), (400, 480, 800, 450),
    )
    selection.toggle("a", [ALACRITTY])
    assert selection.divider is None


@pytest.mark.parametrize("extra_windows", [[], [("s", SLACK)]])
def test_second_bar_clears_an_active_divider_without_reordering_tiles(extra_windows):
    selection = Selection()
    selection.toggle("a", [ALACRITTY])
    selection.toggle("c", [CHROME_1])
    selection.divide()
    selection.toggle("l", [LIBREWOLF])
    for key, window in extra_windows:
        selection.toggle(key, [window])
    windows = [choice.window for choice in selection.choices]
    assert frames(AREA, windows, selection.divider) != frames(AREA, windows)

    selection.divide()

    assert selection.divider is None
    assert [choice.window for choice in selection.choices] == windows


def test_tab_swaps_actual_chrome_windows_in_divided_layout():
    selection = Selection()
    selection.toggle("a", [ALACRITTY])
    selection.divide()
    selection.toggle("c", [CHROME_1, CHROME_2])
    selection.toggle("c", [CHROME_1, CHROME_2])
    assert selection.cycle({"c": [CHROME_1, CHROME_2]})
    assert [choice.window for choice in selection.choices] == [ALACRITTY, CHROME_2, CHROME_1]


def test_tab_swaps_two_different_apps():
    selection = Selection()
    selection.toggle("c", [CHROME_1, CHROME_2])
    selection.toggle("s", [SLACK])
    assert selection.cycle({"c": [CHROME_1, CHROME_2], "s": [SLACK]})
    assert [(choice.key, choice.window) for choice in selection.choices] == [("s", SLACK), ("c", CHROME_1)]


def test_tab_swaps_chrome_pair_even_when_slack_was_selected_last():
    selection = Selection()
    selection.toggle("c", [CHROME_1, CHROME_2])
    selection.toggle("c", [CHROME_1, CHROME_2])
    selection.toggle("s", [SLACK])
    assert selection.cycle({"c": [CHROME_1, CHROME_2], "s": [SLACK]})
    assert [choice.window for choice in selection.choices] == [CHROME_2, CHROME_1, SLACK]


def test_tab_leaves_a_pending_split_in_typing_order():
    selection = Selection()
    selection.toggle("c", [CHROME_1, CHROME_2])
    selection.toggle("s", [])
    assert not selection.cycle({"c": [CHROME_1, CHROME_2]})
    assert [choice.key for choice in selection.choices] == ["c", "s"]


def test_move_selects_the_tiled_chrome_even_if_another_window_is_open():
    selection = Selection()
    selection.toggle("c", [CHROME_1, CHROME_2])
    selection.toggle("s", [SLACK])
    selection.toggle("l", [LIBREWOLF])
    assert selection.move_target(frames(AREA, [CHROME_1, SLACK, LIBREWOLF]), 1, -1)
    assert selection.target == 0
    assert selection.swap_target(2)
    assert selection.target == 1
    assert [choice.window for choice in selection.choices] == [SLACK, CHROME_1, LIBREWOLF]


def test_move_selects_between_tiled_instances_without_wrapping():
    selection = Selection()
    selection.toggle("c", [CHROME_1, CHROME_2])
    selection.toggle("c", [CHROME_1, CHROME_2])
    selection.toggle("s", [SLACK])
    rectangles = frames(AREA, [CHROME_1, CHROME_2, SLACK])
    assert selection.move_target(rectangles, 1, -1) and selection.target == 0
    assert selection.move_target(rectangles, 0, 1) and selection.target == 1
    assert not selection.move_target(rectangles, 0, 1) and selection.target == 1
    assert selection.move_target(rectangles, 0, -1) and selection.target == 0
    assert selection.swap_target(3)
    assert [choice.window for choice in selection.choices] == [SLACK, CHROME_2, CHROME_1]


def test_bar_moves_selected_tile_left_and_stacks_others_in_order():
    selection = Selection()
    selection.toggle("a", [ALACRITTY])
    selection.toggle("c", [CHROME_1])
    selection.toggle("l", [LIBREWOLF])
    rectangles = frames(AREA, [ALACRITTY, CHROME_1, LIBREWOLF])
    assert selection.move_target(rectangles, 1, -1)
    assert selection.move_target(rectangles, 0, 1) and selection.target == 1
    selection.divide()
    assert selection.target == 0
    assert [choice.window for choice in selection.choices] == [CHROME_1, ALACRITTY, LIBREWOLF]
    assert frames(AREA, [choice.window for choice in selection.choices], selection.divider) == (
        (0, 30, 400, 900), (400, 30, 800, 450), (400, 480, 800, 450),
    )


def test_unknown_swap_target_changes_nothing_and_backspace_cancels_selection():
    selection = Selection()
    selection.toggle("c", [CHROME_1])
    selection.toggle("s", [SLACK])
    assert selection.move_target(frames(AREA, [CHROME_1, SLACK]), 0, -1)
    assert not selection.swap_target(4)
    assert selection.target == 0
    assert selection.backspace() is None
    assert selection.target is None
    assert [choice.window for choice in selection.choices] == [CHROME_1, SLACK]


def test_missing_replacement_reserves_the_slot_and_can_restore_it():
    selection = Selection()
    selection.toggle("a", [ALACRITTY])
    selection.toggle("c", [CHROME_1])
    selection.move_target(frames(AREA, [ALACRITTY, CHROME_1]), 0, -1)
    replacement = selection.replace_highlighted("s", [])
    assert selection.choices[0] is replacement
    assert replacement.previous == ("a", ALACRITTY)
    assert selection.next_window([ALACRITTY]) is None
    selection.cancel_pending(0, {ALACRITTY.xid, CHROME_1.xid})
    assert [choice.window for choice in selection.choices] == [ALACRITTY, CHROME_1]


def test_four_windows_go_clockwise_and_share_edges_on_odd_sized_monitor():
    assert frames((1920, 33, 1001, 1003), [CHROME_1, CHROME_2, ALACRITTY, LIBREWOLF]) == (
        (1920, 33, 500, 501), (2420, 33, 501, 501),
        (2420, 534, 501, 502), (1920, 534, 500, 502),
    )


def test_minimum_size_shifts_boundary_without_swapping_windows():
    codex = Window(5, "Codex", "", 480, 600)
    assert frames((0, 30, 1920, 1000), [codex, CHROME_1, ALACRITTY]) == (
        (0, 30, 960, 600), (960, 30, 960, 600), (0, 630, 1920, 400),
    )
    with pytest.raises(ValueError, match="fit"):
        frames((0, 30, 1920, 600), [codex, CHROME_1, ALACRITTY])


def test_closed_window_hands_its_tile_to_the_next_one_or_drops_it():
    selection = Selection()
    selection.toggle("c", [CHROME_1, CHROME_2])
    selection.toggle("a", [ALACRITTY])
    renamed = Window(2, "Chrome", "Renamed")
    assert selection.sync_windows([renamed, ALACRITTY], {"c": [renamed], "a": [ALACRITTY]})
    assert [choice.window for choice in selection.choices] == [renamed, ALACRITTY]
    assert selection.choices[0].window.title == "Renamed"
    assert selection.sync_windows([renamed], {"c": [renamed]})
    assert [choice.key for choice in selection.choices] == ["c"]
    assert not selection.sync_windows([renamed], {"c": [renamed]})


def test_center_stage_puts_the_selected_window_in_the_middle():
    area = (0, 0, 3840, 2160)
    selection = Selection()
    for key, window in (("c", CHROME_1), ("a", ALACRITTY), ("l", LIBREWOLF)):
        selection.toggle(key, [window])
    selection.target = 0
    selection.stage()
    assert selection.center and selection.target == 0
    windows = [choice.window for choice in selection.choices]
    # Alacritty takes the left quarter, Chrome the middle half, LibreWolf the right.
    assert frames(area, windows, None, True) == (
        (960, 0, 1920, 2160), (0, 0, 960, 2160), (2880, 0, 960, 2160))
    assert selection.clockwise_indices() == (1, 0, 2)
    assert selection.numbered_index(1) == 1 and selection.numbered_index(2) == 0

    # A fourth window stacks under the right one; two leave the middle wider.
    selection.toggle("s", [SLACK])
    windows = [choice.window for choice in selection.choices]
    assert frames(area, windows, None, True)[2:] == ((2880, 0, 960, 1080), (2880, 1080, 960, 1080))
    assert selection.clockwise_indices() == (1, 0, 2, 3)
    assert frames(area, windows[:2], None, True) == ((960, 0, 2880, 2160), (0, 0, 960, 2160))

    # _ on the middle window goes back to the grid; on another it takes the middle.
    assert selection.checkpoint()[3] is True
    selection.stage()
    assert not selection.center and [choice.key for choice in selection.choices] == list("cals")
    selection.target = 2
    selection.stage()
    assert selection.center and [choice.key for choice in selection.choices] == list("lcas")
    selection.divide()
    assert not selection.center and selection.divider == 1
    selection.stage()
    assert selection.center and selection.divider is None
    before = selection.checkpoint()
    while selection.choices:
        selection.remove(0)
    assert not selection.center
    selection.restore(before)
    assert selection.center


def test_center_stage_gives_side_room_to_a_wide_middle_window():
    area = (0, 0, 3840, 2160)
    wide = Window(9, "Chrome", "Wide", 2600, 1)
    windows = [wide, ALACRITTY, LIBREWOLF]
    assert frames(area, windows, None, True) == (
        (280, 0, 2600, 2160), (0, 0, 280, 2160), (2880, 0, 960, 2160))
    with pytest.raises(ValueError, match="side by side"):
        frames(area, [Window(9, "Chrome", "", 3000, 1), Window(3, "Alacritty", "", 900, 1)], None, True)
    # One window has no sides yet: it fills the screen.
    assert frames(area, [wide], None, True) == ((0, 0, 3840, 2160),)
