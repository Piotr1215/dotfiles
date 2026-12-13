#!/usr/bin/env python3
"""Fast terminal music picker for __play_track.sh."""

from __future__ import annotations

import curses
import ctypes
import datetime
import fcntl
import hashlib
import json
import locale
import math
import os
import queue
import re
import shlex
import subprocess
import sys
import tempfile
import threading
import time
import unicodedata
from dataclasses import dataclass
from functools import lru_cache
from pathlib import Path
from typing import Iterable


@dataclass(frozen=True)
class Track:
    path: Path
    title: str
    mtime: float
    favourite: bool


def clean_title(path: Path) -> str:
    title = path.stem.replace("_", " ")
    return re.sub(r"\s+(?:Copyright Free|Full Album)$", "", title, flags=re.IGNORECASE)


@lru_cache(maxsize=64)
def engraving(path: Path, width: int, height: int) -> tuple[str, ...]:
    identity = hashlib.sha256(os.fsencode(str(path))).digest()
    dots = [[0] * width for _ in range(height)]
    bits = ((1, 8), (2, 16), (4, 32), (64, 128))
    for ring in range(1, 9):
        scale = ring / 8
        for step in range(96):
            angle = math.tau * step / 96
            if 5.38 < angle < 5.54 and ring >= 5:
                continue
            dx = math.cos(angle + identity[ring] / 2000) * (width - 2) * scale
            dy = math.sin(angle) * (height * 1.65) * scale
            px = int(width + dx)
            py = int(height * 2 + dy)
            dots[py // 4][px // 2] |= bits[py % 4][px % 2]
    return tuple("".join(chr(0x2800 + cell) if cell else " " for cell in row) for row in dots)


def fuzzy_score(query: str, title: str) -> tuple[int, tuple[int, ...]] | None:
    """Return a stable subsequence score and matched character positions."""
    needle = query.casefold()
    haystack = title.casefold()
    if not needle:
        return 0, ()
    positions: list[int] = []
    cursor = 0
    for char in needle:
        found = haystack.find(char, cursor)
        if found < 0:
            return None
        positions.append(found)
        cursor = found + 1
    if len(haystack) != len(title):
        source_positions = [index for index, character in enumerate(title) for _ in character.casefold()]
        positions = list(dict.fromkeys(source_positions[index] for index in positions))
    gaps = positions[-1] - positions[0] + 1 - len(positions)
    boundary_bonus = sum(
        5 for pos in positions
        if pos == 0 or not title[pos - 1].isalnum()
    )
    contiguous_bonus = sum(
        3 for left, right in zip(positions, positions[1:]) if right == left + 1
    )
    return (boundary_bonus + contiguous_bonus - gaps - positions[0], tuple(positions))


def sort_tracks(tracks: Iterable[Track]) -> list[Track]:
    favourites = sorted(
        (track for track in tracks if track.favourite),
        key=lambda track: (track.title.casefold(), os.fsencode(track.path.name)),
    )
    others = sorted(
        (track for track in tracks if not track.favourite),
        key=lambda track: (-track.mtime, os.fsencode(track.path.name)),
    )
    return favourites + others


def music_state_dir() -> Path:
    root = Path(os.environ.get("XDG_STATE_HOME", Path.home() / ".local/state"))
    key = hashlib.sha256(os.fsencode(str(music_dir().resolve()))).hexdigest()[:16]
    return root / "side-b" / key


def music_dir() -> Path:
    return Path(os.environ.get("MUSIC_DIR", Path.home() / "music"))


def mode_file() -> Path:
    if "TMUX_READING_MARGIN_TIMEOFF_FILE" in os.environ:
        return Path(os.environ["TMUX_READING_MARGIN_TIMEOFF_FILE"])
    return Path(os.environ.get("TIMEOFF_MODE_FILE", "/tmp/timeoff_mode"))


def probe_duration(path: Path) -> float | None:
    try:
        result = subprocess.run(
            ["ffprobe", "-v", "error", "-show_entries", "format=duration",
             "-of", "default=noprint_wrappers=1:nokey=1", "-i", str(path)],
            capture_output=True, text=True, timeout=0.5, check=True,
        )
        return float(result.stdout.strip())
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


def home_mode() -> bool:
    flag = mode_file()
    return flag.is_file() and os.access(flag, os.R_OK)


def refresh_work_margin() -> None:
    pane = os.environ.get("TMUX_PANE")
    if not pane or not re.fullmatch(r"%\d+", pane):
        return
    script = Path(__file__).with_name("__tmux_toggle_reading_margin.sh")
    command = f"{shlex.quote(str(script))} --sync-mode-window '#{{window_id}}'"
    try:
        subprocess.run(["tmux", "run-shell", "-b", "-t", pane, command],
                       capture_output=True, timeout=0.2, check=False)
    except (OSError, subprocess.SubprocessError):
        pass


def load_tracks() -> list[Track]:
    directory = music_dir()
    fav_file = directory / ".favourites"
    try:
        favourites = set(fav_file.read_text(encoding="utf-8").splitlines())
    except FileNotFoundError:
        favourites = set()
    except OSError:
        favourites = set()
    tracks: list[Track] = []
    try:
        paths = directory.iterdir()
        for path in paths:
            try:
                if path.is_file() and path.suffix.casefold() == ".mp3":
                    stat = path.stat()
                    tracks.append(Track(path.resolve(), clean_title(path), stat.st_mtime, path.name in favourites))
            except OSError:
                continue
    except OSError:
        return []
    return sort_tracks(tracks)


def read_current() -> tuple[Path | None, bool, float | None]:
    from __side_b_playback import request

    state_dir = Path(os.environ.get("PLAY_TRACK_STATE_DIR", "/tmp"))
    try:
        session_name = (state_dir / "current_music_session.txt").read_text().strip()
    except OSError:
        return None, False, None
    if not re.fullmatch(r"[A-Za-z0-9_-]+", session_name):
        return None, False, None
    socket_path = Path.home() / ".mpv_sockets" / f"{session_name}.sock"
    if not socket_path.is_socket():
        return None, False, None
    playing = request(socket_path, "get_property", "path")
    paused = request(socket_path, "get_property", "pause")
    if not playing or not paused or not isinstance(playing.get("data"), str):
        return None, False, None
    duration = request(socket_path, "get_property", "duration")
    seconds = duration.get("data") if duration else None
    return Path(playing["data"]).resolve(), bool(paused.get("data")), seconds


def atomic_json(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, temp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as target:
            json.dump(data, target, ensure_ascii=False, sort_keys=True)
            target.write("\n")
            target.flush()
            os.fsync(target.fileno())
        os.replace(temp_name, path)
    finally:
        try:
            os.unlink(temp_name)
        except FileNotFoundError:
            pass


def toggle_favourite(track: Track) -> bool:
    fav_path = music_dir() / ".favourites"
    fav_path.parent.mkdir(parents=True, exist_ok=True)
    lock_path = fav_path.with_name(".favourites.lock")
    try:
        with lock_path.open("a+", encoding="utf-8") as lock:
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
            try:
                existing = fav_path.read_text(encoding="utf-8").splitlines()
            except FileNotFoundError:
                existing = []
            if track.path.name in existing:
                existing = [name for name in existing if name != track.path.name]
                new_state = False
            else:
                existing.append(track.path.name)
                new_state = True
            fd, temp_name = tempfile.mkstemp(prefix=".favourites.", dir=fav_path.parent)
            try:
                with os.fdopen(fd, "w", encoding="utf-8") as target:
                    target.write("".join(f"{name}\n" for name in existing))
                    target.flush()
                    os.fsync(target.fileno())
                os.replace(temp_name, fav_path)
            finally:
                try:
                    os.unlink(temp_name)
                except FileNotFoundError:
                    pass
            return new_state
    except OSError:
        raise


def daily_pick(tracks: list[Track], current: Path | None, today: str | None = None) -> Track | None:
    today = today or time.strftime("%Y-%m-%d")
    state_path = music_state_dir() / "history.json"
    lock_path = state_path.with_suffix(".lock")
    try:
        state_path.parent.mkdir(parents=True, exist_ok=True)
        with lock_path.open("a+", encoding="utf-8") as lock:
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
            try:
                state = json.loads(state_path.read_text(encoding="utf-8"))
            except (OSError, ValueError):
                state = {}
            if not isinstance(state, dict):
                state = {}
            for key in ("featured", "played", "daily"):
                if not isinstance(state.get(key), dict):
                    state[key] = {}
            daily = state.setdefault("daily", {})
            prior = daily.get(today)
            if isinstance(prior, str) and prior:
                prior_path = Path(prior)
                match = next((track for track in tracks if track.path == prior_path), None)
                if match is not None:
                    return match
            featured = state.setdefault("featured", {})
            played = state.setdefault("played", {})
            today_date = datetime.date.fromisoformat(today)
            recent = set()
            for path, played_date in played.items():
                try:
                    age = (today_date - datetime.date.fromisoformat(played_date)).days
                except (TypeError, ValueError):
                    continue
                if 0 <= age < 7:
                    recent.add(path)
            candidates = [
                track for track in tracks
                if not track.favourite
                and track.path != current
                and str(track.path) not in recent
            ]
            if len(tracks) <= 1 or not candidates:
                return None
            def order(track: Track) -> tuple:
                last_featured = featured.get(str(track.path), "")
                last_played = played.get(str(track.path), "")
                return (
                    bool(last_featured), last_featured,
                    bool(last_played), last_played,
                    track.mtime,
                    os.fsencode(track.path.name),
                )
            winner = min(candidates, key=order)
            daily[today] = str(winner.path)
            featured[str(winner.path)] = today
            atomic_json(state_path, state)
            return winner
    except OSError:
        return None


class Picker:
    def __init__(self, run_mode: bool, stay_mode: bool):
        self.run_mode = run_mode
        self.stay_mode = stay_mode
        self.query = ""
        self.query_cursor = 0
        self.cursor = 0
        self.offset = 0
        self.scope = "library"
        self.side_selected = False
        self.overlay = ""
        self.overlay_offset = 0
        self.message = ""
        self.output = ""
        self.tracks: list[Track] = []
        self.current: Path | None = None
        self.paused = False
        self.duration = None
        self.durations = {}
        self.duration_results = queue.SimpleQueue()
        self.duration_candidate = None
        self.duration_candidate_since = 0.0
        self.duration_running = False
        self.side_b: Track | None = None
        self.last_refresh = 0.0
        self.loading = True
        self.at_home = False
        self.colored = False
        self.played: dict[str, str] = {}
        self.scan_result = queue.SimpleQueue()
        self.scanning = False
        self.library_selection: Path | None = None
        self.side_pin: Track | None = None
        self.visible_rows = 10
        self.focus_hidden = False

    @staticmethod
    def cell_width(text: str) -> int:
        return sum(0 if unicodedata.combining(ch) else (2 if unicodedata.east_asian_width(ch) in "WF" else 1) for ch in text)

    @classmethod
    def clip_cells(cls, text: str, width: int) -> str:
        out, used = [], 0
        for ch in text:
            cw = 0 if unicodedata.combining(ch) else (2 if unicodedata.east_asian_width(ch) in "WF" else 1)
            if used + cw > width:
                break
            out.append(ch)
            used += cw
        return "".join(out)

    @classmethod
    def wrap_cells(cls, text: str, width: int) -> list[str]:
        if width < 1:
            return [""]
        words, lines, line = text.split(), [], ""
        for word in words:
            if cls.cell_width(word) > width:
                if line:
                    lines.append(line)
                    line = ""
                while cls.cell_width(word) > width:
                    part = cls.clip_cells(word, width)
                    lines.append(part)
                    word = word[len(part):]
                line = word
            elif not line or cls.cell_width(line + " " + word) <= width:
                line = f"{line} {word}".strip()
            else:
                lines.append(line)
                line = word
        if line or not lines:
            lines.append(line)
        return lines

    def refresh(self) -> None:
        self.update_tracks(load_tracks(), *read_current())

    def update_tracks(self, tracks: list[Track], current: Path | None, paused: bool, duration=None) -> None:
        prior = self.selected()
        self.tracks = tracks
        self.current, self.paused = current, paused
        self.duration = duration
        next_side = daily_pick(self.tracks, self.current) if self.scope == "library" and not self.query else None
        if self.side_selected and self.side_pin:
            self.side_b = next((track for track in self.tracks if track.path == self.side_pin.path), self.side_pin)
        else:
            self.side_b = next_side
        try:
            history = json.loads((music_state_dir() / "history.json").read_text())
            self.played = history.get("played", {}) if isinstance(history, dict) else {}
        except (OSError, ValueError):
            self.played = {}
        self.last_refresh = time.monotonic()
        self.loading = False
        if prior:
            self.cursor = next((i for i, (track, _) in enumerate(self.matches()) if track.path == prior.path), self.cursor)
        self.clamp_selection()

    def scan(self) -> None:
        self.scanning = True
        threading.Thread(
            target=lambda: self.scan_result.put((load_tracks(), *read_current())),
            daemon=True,
        ).start()

    def matches(self) -> list[tuple[Track, tuple[int, ...]]]:
        candidates = [track for track in self.tracks if self.scope == "library" or track.favourite]
        if self.run_mode and self.current:
            candidates.sort(key=lambda track: track.path != self.current)
        if not self.query:
            return [(track, ()) for track in candidates]
        ranked = []
        for track in candidates:
            result = fuzzy_score(self.query, track.title)
            if result is not None:
                ranked.append((track, result[0], result[1]))
        ranked.sort(key=lambda item: -item[1])
        return [(track, positions) for track, _, positions in ranked]

    def clamp_selection(self) -> None:
        matches = self.matches()
        if not matches:
            self.cursor = 0
            self.side_selected = False
        elif self.cursor >= len(matches):
            self.cursor = len(matches) - 1

    def selected(self) -> Track | None:
        if self.side_selected:
            return self.side_b
        matches = self.matches()
        return matches[self.cursor][0] if matches and self.cursor < len(matches) else None

    def handle(self, key: int | str) -> bool:
        """Handle a curses key. Return False when the picker should close."""
        if isinstance(key, str):
            if key.isprintable():
                if not self.overlay and not self.focus_hidden:
                    self.insert_query(key)
                return True
            key = ord(key)
        if self.overlay:
            if key in (curses.KEY_F1, 27, 24, 15, getattr(curses, "KEY_RESIZE", -999)):
                self.overlay = ""
                self.overlay_offset = 0
            elif key == curses.KEY_UP:
                self.overlay_offset = max(0, self.overlay_offset - 1)
            elif key == curses.KEY_DOWN:
                self.overlay_offset += 1
            return True
        if self.focus_hidden:
            if key in (10, 13, curses.KEY_ENTER):
                self.focus_hidden = False
            return True
        if key in (27, 3):
            return False
        if key == curses.KEY_F1:
            self.overlay = "keys"
            return True
        if key == 15:
            self.message = ""
            self.overlay = "sleeve"
            return True
        if key in (21, 4):
            self.cursor = max(0, self.cursor + (-1 if key == 21 else 1) * max(1, self.visible_rows // 2))
            self.side_selected = False
            return True
        if key == 6:
            self.message = ""
            selected = self.selected()
            if selected:
                try:
                    new_state = toggle_favourite(selected)
                except OSError:
                    self.message = "Could not save favourite. Check folder permissions."
                else:
                    self.refresh()
                    if not new_state and self.scope == "favourites":
                        self.cursor = min(self.cursor, max(0, len(self.matches()) - 1))
                        self.side_selected = False
            return True
        if key == 19:
            self.message = ""
            previous = self.selected()
            if self.scope == "library" and not self.side_selected and previous:
                self.library_selection = previous.path
            self.scope = "favourites" if self.scope == "library" else "library"
            self.side_selected = False
            restore = self.library_selection if self.scope == "library" else (previous.path if previous else None)
            self.cursor = next((i for i, (track, _) in enumerate(self.matches()) if restore and track.path == restore), 0)
            self.side_b = None
            return True
        if key in (9, getattr(curses, "KEY_BTAB", -998)):
            if self.side_b and not self.query and self.scope == "library":
                previous = self.selected()
                self.side_selected = not self.side_selected
                if self.side_selected:
                    self.library_selection = previous.path if previous else self.library_selection
                    self.side_pin = self.side_b
                elif self.library_selection:
                    self.cursor = next((i for i, (track, _) in enumerate(self.matches()) if track.path == self.library_selection), 0)
                self.message = ""
            return True
        if key in (curses.KEY_UP, curses.KEY_DOWN):
            self.message = ""
            if not self.side_selected:
                matches = self.matches()
                if matches:
                    delta = -1 if key == curses.KEY_UP else 1
                    self.cursor = max(0, min(len(matches) - 1, self.cursor + delta))
            return True
        if key in (curses.KEY_LEFT, curses.KEY_RIGHT, curses.KEY_HOME, curses.KEY_END):
            self.message = ""
            if key == curses.KEY_HOME:
                self.query_cursor = 0
            elif key == curses.KEY_END:
                self.query_cursor = len(self.query)
            elif key == curses.KEY_LEFT:
                self.query_cursor = max(0, self.query_cursor - 1)
            elif key == curses.KEY_RIGHT:
                self.query_cursor = min(len(self.query), self.query_cursor + 1)
            return True
        if key in (curses.KEY_BACKSPACE, 127, 8):
            self.message = ""
            if self.query_cursor:
                self.query = self.query[: self.query_cursor - 1] + self.query[self.query_cursor :]
                self.query_cursor -= 1
                self.after_query_edit()
            return True
        if key == curses.KEY_DC:
            self.message = ""
            if self.query_cursor < len(self.query):
                self.query = self.query[: self.query_cursor] + self.query[self.query_cursor + 1 :]
                self.after_query_edit()
            return True
        if key in (10, 13, curses.KEY_ENTER):
            self.message = ""
            return self.activate()
        if isinstance(key, int) and 32 <= key < 0x110000:
            self.message = ""
            self.insert_query(chr(key))
        return True

    def insert_query(self, value: str) -> None:
        self.query = self.query[: self.query_cursor] + value + self.query[self.query_cursor :]
        self.query_cursor += len(value)
        self.after_query_edit()

    def after_query_edit(self) -> None:
        self.message = ""
        self.cursor = 0
        self.side_selected = False
        self.side_b = daily_pick(self.tracks, self.current) if not self.query and self.scope == "library" else None

    def activate(self) -> bool:
        track = self.selected()
        if not track or not track.path.is_file():
            self.message = "File moved or removed. Choose another track." if track else "No matches. Backspace to edit."
            self.refresh()
            return True
        script = Path(__file__).with_name("__play_track.sh")
        result = subprocess.run(
            [str(script), "__select", str(track.path)],
            text=True,
            capture_output=True,
            check=False,
        )
        if result.returncode:
            self.message = result.stderr.strip() or "Could not play this file. Enter retries. Esc closes."
            self.refresh()
            return True
        self.output = result.stdout.strip()
        self.message = ""
        if self.stay_mode:
            chosen_path = track.path
            self.query = ""
            self.query_cursor = 0
            self.scope = "library"
            self.side_selected = False
            self.cursor = 0
            self.refresh()
            self.cursor = next((i for i, (item, _) in enumerate(self.matches()) if item.path == chosen_path), 0)
            self.side_selected = False
            self.message = self.output
            return True
        return False

    def draw(self, screen) -> None:
        screen.erase()
        height, width = screen.getmaxyx()
        if width < 20 or height < 4:
            self.add(screen, 0, 0, "Enlarge music pane", max(1, width - 1), curses.A_DIM)
            screen.refresh()
            return
        wide = self.at_home and width >= 96 and height >= 18 and not self.stay_mode and self.scope == "library"
        side_cols = max(32, min(48, round(width * .38))) if wide else 0
        self.draw_query(screen, width, height)
        body_top = 2 if height >= 8 else 1
        if height >= 8:
            scope = "Favourites" if self.scope == "favourites" else "Library"
            self.add(screen, 1, 1, scope, width - 2, self.color(4) | curses.A_DIM)
        if wide:
            self.draw_list(screen, 1, body_top, width - side_cols - 3, height, include_side=True)
            screen.vline(body_top, width - side_cols - 2, ord("│"), max(1, height - body_top - 2))
            self.draw_sleeve(screen, width - side_cols - 1, body_top, side_cols, height - body_top - 2)
        else:
            self.draw_list(screen, 1, body_top, width - 2, height, include_side=True)
        self.draw_footer(screen, height, width)
        if self.overlay:
            self.draw_overlay(screen, height, width)
        if self.message:
            self.add(screen, max(0, height - 2), 1, self.message, width - 2, curses.A_BOLD)
        if not self.overlay and not self.focus_hidden:
            try:
                screen.move(0, min(width - 1, 2 + self.query_cursor))
            except curses.error:
                pass
        screen.refresh()

    def init_colors(self) -> None:
        if not curses.has_colors() or os.environ.get("NO_COLOR"):
            return
        try:
            curses.start_color()
            curses.use_default_colors()
            colors = (115, 179, 120, 253, 109) if curses.COLORS >= 256 else (
                curses.COLOR_CYAN, curses.COLOR_YELLOW, curses.COLOR_GREEN,
                curses.COLOR_WHITE, curses.COLOR_MAGENTA,
            )
            for index, color in enumerate(colors, start=1):
                curses.init_pair(index, color, -1)
            if curses.COLORS >= 256:
                curses.init_pair(6, colors[3], 237)
                curses.init_pair(7, colors[0], 237)
            else:
                curses.init_pair(6, curses.COLOR_WHITE, curses.COLOR_BLUE)
                curses.init_pair(7, curses.COLOR_CYAN, curses.COLOR_BLUE)
            self.colored = True
        except curses.error:
            pass

    def color(self, index: int) -> int:
        return curses.color_pair(index) if self.colored else 0

    @staticmethod
    def add(screen, y: int, x: int, text: str, limit: int, attr: int = 0) -> None:
        if limit <= 0 or y < 0:
            return
        height, width = screen.getmaxyx()
        if y >= height or x >= width:
            return
        text = Picker.clip_cells(text.replace("\n", " "), min(limit, width - x - 1))
        available = min(limit, width - x - 1)
        if available <= 0:
            return
        try:
            screen.addnstr(y, x, text, available, attr)
        except curses.error:
            pass

    def draw_query(self, screen, width: int, height: int) -> None:
        query_prefix = "♪ "
        if self.scope == "favourites" and height < 8:
            query_prefix += "★ "
        query = self.query
        count = len(self.matches())
        count_text = f"{count}/{len(self.tracks)}"
        count_space = len(count_text) + 1 if width > 40 else 0
        query_limit = max(1, width - len(query_prefix) - count_space - 3)
        prompt = query if query else "Find a track"
        self.add(screen, 0, 1, query_prefix + prompt, query_limit, self.color(1))
        if count_space:
            self.add(screen, 0, width - len(count_text) - 2, count_text, len(count_text), curses.A_DIM)

    def draw_list(self, screen, left: int, top: int, list_width: int, height: int, include_side: bool) -> None:
        body_bottom = height - 2
        list_top = top
        side_rows = 0
        if include_side and self.side_b and not self.query and self.scope == "library" and height >= 9:
            side_rows = 2 if list_width < 60 else 1
        visible_rows = max(1, body_bottom - list_top - side_rows)
        self.visible_rows = visible_rows
        matches = self.matches()
        if not matches:
            if self.loading:
                status = "Reading library…"
            elif self.query:
                status = "No matches. Backspace to edit."
            elif self.scope == "favourites":
                status = "No favourites. Ctrl+S for Library."
            else:
                status = f"No MP3s in {music_dir()}"
            self.add(screen, list_top, left, status, list_width, curses.A_DIM)
            if not self.loading and not self.query and self.scope == "library":
                self.add(screen, list_top + 1, left, "Add an MP3 here. Esc closes.", list_width, curses.A_DIM)
            return
        if self.cursor < self.offset:
            self.offset = self.cursor
        if self.cursor >= self.offset + visible_rows:
            self.offset = self.cursor - visible_rows + 1
        visible = matches[self.offset : self.offset + visible_rows]
        for row_index, (track, positions) in enumerate(visible):
            row = list_top + row_index
            selected = not self.side_selected and row_index + self.offset == self.cursor
            self.draw_track_row(screen, row, left, list_width, track, positions, selected)
        if side_rows:
            side_row = body_bottom - side_rows
            attr = self.selection_color() if self.side_selected else self.color(2)
            label = ("› " if self.side_selected else "") + "Tab  Side B"
            if list_width < 60:
                self.add(screen, side_row, left, label, list_width, attr)
                self.add(screen, side_row + 1, left, self.side_b.title, list_width, attr)
            else:
                self.add(screen, side_row, left, f"{label}   {self.side_b.title}", list_width, attr)

    def selection_color(self) -> int:
        return self.color(6) if self.colored else curses.A_REVERSE

    def draw_track_row(self, screen, row, left, width, track, positions, selected) -> None:
        selected_attr = self.selection_color() if selected else 0
        if selected:
            self.add(screen, row, left, " " * width, width, selected_attr)
            self.add(screen, row, left, "›", 1, selected_attr)
        transport = "Ⅱ" if self.current == track.path and self.paused else "►" if self.current == track.path else " "
        favourite = "★" if track.favourite else " "
        self.add(screen, row, left + 2, transport, 1, selected_attr or self.color(2 if self.paused else 3))
        self.add(screen, row, left + 4, favourite, 1, selected_attr or self.color(2))
        self.draw_title(screen, row, left + 6, width - 6, track, positions, selected)

    def draw_title(self, screen, row: int, x: int, limit: int, track: Track, positions: tuple[int, ...], selected: bool) -> None:
        if limit <= 0:
            return
        attr = self.selection_color() | curses.A_BOLD if selected else 0
        available = limit
        text = track.title
        if self.cell_width(text) > available:
            text = self.clip_cells(text, max(0, available - 1)) + "…"
        self.add(screen, row, x, text, limit, attr)
        if positions:
            for pos in positions:
                if pos < min(len(text), available - 1):
                    try:
                        highlight = self.color(7 if selected else 1) if self.colored else attr
                        screen.chgat(row, x + self.cell_width(text[:pos]), 1, curses.A_UNDERLINE | highlight)
                    except curses.error:
                        break

    def draw_sleeve(self, screen, x: int, top: int, width: int, height: int) -> None:
        track = self.selected()
        if not track or height < 4:
            return
        self.add(screen, top, x, "Selected track", width - 2, self.color(2) | curses.A_DIM)
        info_y = top + 1
        for line in self.wrap_cells(track.title, width - 3)[:2]:
            self.add(screen, info_y, x + 1, line, width - 3, curses.A_BOLD)
            info_y += 1
        if track.path == self.current:
            status = "Paused" if self.paused else "Playing now"
            self.add(screen, info_y, x + 1, f"{status} · {self.duration_label(track)}", width - 3, self.color(2))
        else:
            self.add(screen, info_y, x + 1, self.duration_label(track), width - 3, curses.A_DIM)
        played = self.played.get(str(track.path)) if isinstance(self.played, dict) else None
        note = f"Last heard {played}" if played else "No previous listen recorded"
        self.add(screen, info_y + 1, x + 1, note, width - 3, curses.A_DIM)
        art_width = min(30, width - 3)
        art_top = info_y + 3
        art_height = min(12, top + height - art_top)
        if art_height < 2:
            return
        art_x = x + (width - art_width) // 2
        for row, line in enumerate(engraving(track.path, art_width, art_height)):
            self.add(screen, art_top + row, art_x, line, art_width, self.color(1))
        self.add(screen, art_top + art_height // 2, art_x + art_width // 2, "◉", 1, self.color(2))

    def duration_label(self, track: Track) -> str:
        seconds = self.duration if track.path == self.current else self.durations.get((track.path, track.mtime))
        if not isinstance(seconds, (float, int)) or not math.isfinite(seconds) or seconds <= 0:
            return "Duration unknown"
        hours, remainder = divmod(round(seconds), 3600)
        minutes, seconds = divmod(remainder, 60)
        return f"{hours}:{minutes:02d}:{seconds:02d}" if hours else f"{minutes}:{seconds:02d}"

    def update_duration(self, screen) -> None:
        try:
            identity, seconds = self.duration_results.get_nowait()
        except queue.Empty:
            pass
        else:
            self.durations[identity] = seconds
            self.duration_running = False
        if not (self.overlay == "sleeve" or self.at_home and screen.getmaxyx()[1] >= 96 and not self.stay_mode):
            return
        track = self.selected()
        if not track or track.path == self.current:
            return
        candidate = (track.path, track.mtime)
        now = time.monotonic()
        if candidate != self.duration_candidate:
            self.duration_candidate = candidate
            self.duration_candidate_since = now
            return
        if self.duration_running or candidate in self.durations or now - self.duration_candidate_since < 0.2:
            return
        self.duration_running = True
        threading.Thread(
            target=lambda: self.duration_results.put((candidate, probe_duration(track.path))),
            daemon=True,
        ).start()

    def draw_footer(self, screen, height: int, width: int) -> None:
        selected = self.selected()
        if selected:
            action = "stop" if selected.path == self.current else "play"
            star = "unstar" if selected.favourite else "star"
            if width < 36:
                footer = f"Enter {action} · F1 keys"
            elif width < 62:
                footer = f"Enter {action} · Ctrl+F {star} · Ctrl+S fav · F1 keys"
            elif width < 96:
                footer = f"Enter {action} · Ctrl+F {star} · Ctrl+S favourites · F1 keys"
            else:
                footer = f"Enter {action}   Ctrl+F {star}   Ctrl+S favourites   F1 keys"
        else:
            footer = "F1 keys"
        if self.at_home and width >= 96 and not self.stay_mode:
            footer += "   Ctrl+O details"
        footer = self.clip_cells(footer, width - 2)
        self.add(screen, max(0, height - 1), 1, footer, width - 2, self.color(4) | curses.A_DIM)

    def draw_overlay(self, screen, height: int, width: int) -> None:
        screen.attron(curses.A_REVERSE)
        for y in range(1, height - 1):
            self.add(screen, y, 1, " " * (width - 2), width - 2, curses.A_REVERSE)
        screen.attroff(curses.A_REVERSE)
        if self.overlay == "keys":
            lines = [
                "Keys",
                "Type       Find a title",
                "↑ ↓        Move through tracks",
                "Enter      Play or stop selected track",
                "Tab        Select today’s Side B",
                "Ctrl+F     Star or unstar",
                "Ctrl+S     Switch Library / Favourites",
                "Ctrl+O     Track details / return",
                "Ctrl+U/D   Page up / down by half a screen",
                "F1         Show keys",
                "Esc        Return from details or close picker",
                "Ctrl+Alt+Shift+T   Pause / resume from any app",
            ]
        else:
            track = self.selected()
            lines = ["Track details"]
            if track:
                lines.extend(self.wrap_cells(track.title, width - 8))
                lines.extend(self.wrap_cells(track.path.name, width - 8))
                lines.append(self.duration_label(track))
                lines.append("Paused" if track.path == self.current and self.paused else "Playing now" if track.path == self.current else "Not playing")
                played = self.played.get(str(track.path)) if isinstance(self.played, dict) else None
                lines.append(f"Last heard {played}" if played else "No previous listen recorded")
            lines.append("Esc or Ctrl+O returns")
        self.overlay_offset = min(self.overlay_offset, max(0, len(lines) - max(1, height - 4)))
        start = 2
        for index, line in enumerate(lines[self.overlay_offset :]):
            if start + index >= height - 2:
                break
            self.add(screen, start + index, 3, line, width - 6, curses.A_BOLD if index == 0 else 0)

    def run(self, screen) -> int:
        try:
            curses.curs_set(1)
        except curses.error:
            pass
        screen.keypad(True)
        curses.raw()  # Ctrl+S is a picker key here; curses.wrapper restores termios.
        curses.set_escdelay(50)
        screen.timeout(20)
        focus_in, focus_out = curses.KEY_MAX + 1, curses.KEY_MAX + 2
        focused = True
        try:
            lib = ctypes.CDLL("libncursesw.so.6")
            lib.define_key.argtypes = [ctypes.c_char_p, ctypes.c_int]
            if lib.define_key(b"\x1b[I", focus_in) or lib.define_key(b"\x1b[O", focus_out):
                focus_in = focus_out = -1
        except (OSError, AttributeError):
            focus_in = focus_out = -1
        self.init_colors()
        locale.setlocale(locale.LC_ALL, "")
        launched_at_home = home_mode()
        reading_margin = os.environ.get("SIDE_B_READING_MARGIN") == "1"
        hidden_for_work = False
        self.scan()
        while True:
            self.at_home = home_mode()
            if launched_at_home and not self.at_home:
                if not reading_margin:
                    return 0
                if not hidden_for_work:
                    screen.erase()
                    screen.refresh()
                    hidden_for_work = True
                    refresh_work_margin()
                try:
                    screen.get_wch()
                except curses.error:
                    pass
                if home_mode():
                    hidden_for_work = False
                continue
            if self.focus_hidden:
                screen.erase()
                self.add(screen, 1, 1, "Music hidden · Enter to browse", max(1, screen.getmaxyx()[1] - 2), curses.A_DIM)
                screen.refresh()
                try:
                    key = screen.get_wch()
                except curses.error:
                    continue
                if key == focus_out:
                    focused = False
                    continue
                if key == focus_in:
                    focused = True
                    continue
                if key in (27, "\x1b", 3, "\x03"):
                    return 0
                if focused and key in ("\n", "\r", 10, 13, curses.KEY_ENTER):
                    self.focus_hidden = False
                continue
            try:
                tracks = self.scan_result.get_nowait()
            except queue.Empty:
                pass
            else:
                self.scanning = False
                screen.timeout(100)
                self.update_tracks(*tracks)
            now = time.monotonic()
            if not self.scanning and now - self.last_refresh > 1:
                self.scan()
            self.update_duration(screen)
            self.draw(screen)
            try:
                key = screen.get_wch()
            except curses.error:
                continue
            if key == -1:
                continue
            if key == focus_out:
                focused = False
                if self.at_home:
                    continue
                if self.stay_mode:
                    self.overlay = ""
                    self.focus_hidden = True
                else:
                    return 0
                continue
            if key == focus_in:
                focused = True
                continue
            if key == getattr(curses, "KEY_RESIZE", -999):
                self.offset = max(0, self.cursor - max(1, self.visible_rows - 1))
                continue
            if not self.handle(key):
                return 0


def help_text() -> str:
    import textwrap

    text = """Usage: __play_track.sh [--run] [--stay]
Find and play a local MP3 with mpv.
  --run    Put the active track first.
  --stay   Keep the picker open after Enter.
  --help   Show this help and exit.
Type to find. Enter plays or stops. Esc closes.
Tab selects Side B. F1 shows all keys.
Ctrl+Alt+Shift+T pauses or resumes from any app.

Music directory: ${MUSIC_DIR:-$HOME/music}
State directory: ${PLAY_TRACK_STATE_DIR:-/tmp}
"""
    try:
        width = max(24, int(os.environ.get("COLUMNS", "80")))
    except ValueError:
        width = 80
    return "\n".join(textwrap.fill(line, width=width, break_long_words=False) for line in text.splitlines()) + "\n"


def run_picker(picker: Picker) -> None:
    terminal = None
    original_input = original_output = None
    if not (sys.stdin.isatty() and sys.stdout.isatty()):
        terminal = open("/dev/tty", "rb+", buffering=0)
        original_input, original_output = os.dup(0), os.dup(1)
        os.dup2(terminal.fileno(), 0)
        os.dup2(terminal.fileno(), 1)
    try:
        try:
            os.write(1, b"\x1b[?1004h")
            curses.wrapper(picker.run)
        finally:
            os.write(1, b"\x1b[?1004l")
    finally:
        if original_input is not None:
            os.dup2(original_input, 0)
            os.dup2(original_output, 1)
            os.close(original_input)
            os.close(original_output)
            terminal.close()


def main(argv: list[str] | None = None) -> int:
    argv = list(sys.argv[1:] if argv is None else argv)
    run_mode = False
    stay_mode = False
    if any(arg in ("-h", "--help") for arg in argv):
        print(help_text(), end="")
        return 0
    for arg in argv:
        if arg == "--run":
            run_mode = True
        elif arg == "--stay":
            stay_mode = True
        else:
            import difflib

            similar = difflib.get_close_matches(arg, ("--help", "--run", "--stay"), n=1, cutoff=.75)
            suggested = similar[0] if similar else "--help"
            print(f"Unknown option: {arg}\nTry: __play_track.sh {suggested}", file=sys.stderr)
            return 2
    if not sys.stdin.isatty() or not sys.stdout.isatty():
        try:
            with open("/dev/tty", "rb+", buffering=0):
                pass
        except OSError:
            print("Music picker needs a terminal.\nTry: __play_track.sh --help", file=sys.stderr)
            return 2
    directory = music_dir()
    if not directory.is_dir():
        print(f"Music folder missing: {directory}\nSet MUSIC_DIR to your music folder.", file=sys.stderr)
        return 1
    try:
        locale.setlocale(locale.LC_ALL, "")
        picker = Picker(run_mode, stay_mode)
        run_picker(picker)
        if picker.output:
            print(picker.output)
    except curses.error as error:
        print(f"Music picker could not open: {error}\nTry: __play_track.sh --help", file=sys.stderr)
        return 2
    except KeyboardInterrupt:
        return 0
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
