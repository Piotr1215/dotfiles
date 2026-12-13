"""Local recordings, favourites, and listening history shared with mpv."""

import datetime
import fcntl
import hashlib
import json
import os
import re
import subprocess
import tempfile
import time
from dataclasses import dataclass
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
