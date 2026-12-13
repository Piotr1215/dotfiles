import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
from __layout_picker_saved import (
    RECENT,
    SavedLayout,
    default_path,
    forget,
    load,
    name,
    put_back,
    remember,
)


def test_missing_or_broken_store_reads_as_empty(tmp_path):
    path = tmp_path / "layouts.json"
    assert load(path) == []
    path.write_text("{not json")
    assert load(path) == []
    path.write_text(json.dumps({"keys": "ac"}))
    assert load(path) == []


def test_invalid_rows_are_dropped(tmp_path):
    path = tmp_path / "layouts.json"
    path.write_text(json.dumps([
        {"keys": "ac", "divider": 1}, {"keys": "a?"}, {"keys": "acls+"}, {"keys": "ac", "divider": 2},
        {"keys": "ac", "divider": "1"}, {"divider": 1}, "ac", {"keys": "l", "name": "Solo"},
    ]))
    assert load(path) == [SavedLayout("l", None, "Solo"), SavedLayout("ac", 1)]


def test_remember_puts_the_newest_first_without_duplicates_and_caps_recents(tmp_path):
    path = tmp_path / "state" / "layouts.json"
    for keys in ("ac", "al", "ad", "as", "az", "ap"):
        remember(path, SavedLayout(keys))
    remember(path, SavedLayout("al"))
    layouts = load(path)
    assert [layout.keys for layout in layouts] == ["al", "ap", "az", "as", "ad"]
    assert len(layouts) == RECENT


def test_a_named_layout_stays_first_and_absorbs_its_recent_copy(tmp_path):
    path = tmp_path / "layouts.json"
    remember(path, SavedLayout("ac"))
    remember(path, SavedLayout("ald", 1))
    name(path, SavedLayout("ald", 1), "  Deep   work ")
    assert load(path) == [SavedLayout("ald", 1, "Deep work"), SavedLayout("ac")]
    remember(path, SavedLayout("ald", 1))
    assert load(path) == [SavedLayout("ald", 1, "Deep work"), SavedLayout("ac")]
    name(path, SavedLayout("ac"), "deep WORK")
    assert load(path) == [SavedLayout("ac", None, "deep WORK")]
    assert name(path, SavedLayout("as"), "   ") == load(path)


def test_forget_removes_by_position(tmp_path):
    path = tmp_path / "layouts.json"
    remember(path, SavedLayout("ac"))
    remember(path, SavedLayout("al"))
    assert forget(path, 5) == load(path)
    assert forget(path, 0) == [SavedLayout("ac")]


def test_put_back_restores_the_old_place_once(tmp_path):
    path = tmp_path / "layouts.json"
    for keys in ("as", "ac", "al"):
        remember(path, SavedLayout(keys))
    name(path, SavedLayout("ald", 1), "Deep work")
    kept = load(path)
    forget(path, 2)
    assert put_back(path, 2, kept[2]) == kept
    # A shape saved again meanwhile is not doubled.
    assert put_back(path, 0, kept[2]) == kept
    forget(path, 0)
    assert put_back(path, 0, kept[0]) == kept


def test_store_lives_under_xdg_state(monkeypatch, tmp_path):
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path))
    assert default_path() == tmp_path / "layout-picker" / "layouts.json"


def test_center_stage_is_its_own_shape(tmp_path):
    path = tmp_path / "layouts.json"
    remember(path, SavedLayout("cal", center=True))
    remember(path, SavedLayout("cal"))
    assert load(path) == [SavedLayout("cal"), SavedLayout("cal", center=True)]
    assert json.loads(path.read_text())[1]["center"] is True
    assert "center" not in json.loads(path.read_text())[0]
    name(path, SavedLayout("cal", center=True), "Focus")
    assert load(path)[0] == SavedLayout("cal", None, "Focus", True)
    # Center stage needs a side window and never comes with a split.
    for layout in (SavedLayout("c", center=True), SavedLayout("cal", 1, center=True),
                   SavedLayout("cal", center="yes")):
        assert remember(path, layout) == load(path) and layout not in load(path)
