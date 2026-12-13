import importlib.util
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch


SCRIPT = Path(__file__).parents[2] / "scripts" / "__side_b.py"
SPEC = importlib.util.spec_from_file_location("side_b", SCRIPT)
side_b = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = side_b
SPEC.loader.exec_module(side_b)


class SideBTests(unittest.TestCase):
    def test_fuzzy_search_is_case_insensitive_and_returns_positions(self):
        score = side_b.fuzzy_score("wltz", "Furnace Waltz")
        self.assertIsNotNone(score)
        self.assertEqual(score[1], (8, 10, 11, 12))
        self.assertIsNone(side_b.fuzzy_score("xyz", "Furnace Waltz"))

    def test_sort_keeps_favourites_then_newest_regular_tracks(self):
        a = side_b.Track(Path("/music/a.mp3"), "A", 1, True)
        b = side_b.Track(Path("/music/b.mp3"), "B", 1, False)
        c = side_b.Track(Path("/music/c.mp3"), "C", 3, False)
        self.assertEqual(side_b.sort_tracks([b, c, a]), [a, c, b])

    def test_daily_pick_is_stable_and_skips_recent_history(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            music = root / "music"
            state = root / "state"
            music.mkdir()
            tracks = []
            for name, mtime in (("old.mp3", 1), ("new.mp3", 2)):
                path = music / name
                path.touch()
                os.utime(path, (mtime, mtime))
                tracks.append(side_b.Track(path, name[:-4], mtime, False))
            with patch.dict(os.environ, {"MUSIC_DIR": str(music), "XDG_STATE_HOME": str(state)}):
                first = side_b.daily_pick(tracks, None, "2026-12-13")
                self.assertEqual(first.path.name, "old.mp3")
                self.assertEqual(side_b.daily_pick(tracks, None, "2026-12-13"), first)
                state_file = side_b.music_state_dir() / "history.json"
                data = side_b.json.loads(state_file.read_text())
                data["played"][str(first.path)] = "2026-12-13"
                side_b.atomic_json(state_file, data)
                next_pick = side_b.daily_pick(tracks, None, "2026-12-14")
                self.assertEqual(next_pick.path.name, "new.mp3")

    def test_favourite_toggle_updates_plain_filename_file(self):
        with tempfile.TemporaryDirectory() as temp:
            music = Path(temp) / "music"
            music.mkdir()
            track_path = music / "song.mp3"
            track_path.touch()
            track = side_b.Track(track_path, "song", 0, False)
            with patch.dict(os.environ, {"MUSIC_DIR": str(music)}):
                self.assertTrue(side_b.toggle_favourite(track))
                self.assertEqual((music / ".favourites").read_text(), "song.mp3\n")
                self.assertFalse(side_b.toggle_favourite(track))
                self.assertEqual((music / ".favourites").read_text(), "")

    def test_query_typing_and_escape_are_safe(self):
        picker = side_b.Picker(False, False)
        picker.insert_query("abc")
        self.assertEqual(picker.query, "abc")
        self.assertEqual(picker.query_cursor, 3)
        self.assertFalse(picker.handle(27))


if __name__ == "__main__":
    unittest.main()
