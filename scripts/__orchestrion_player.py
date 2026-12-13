"""Use the existing mpv session and music library without launching a picker."""

import hashlib
import json
import os
import re
import subprocess
import sys
from pathlib import Path

from __side_b_library import clean_title, daily_pick, load_tracks, music_state_dir, probe_duration, toggle_favourite
import __side_b_playback as mpv

QUEUE_SCRIPT = Path(__file__).with_name("__orchestrion_queue.lua")


def track_id(path):
    return hashlib.sha256(os.fsencode(str(path))).hexdigest()[:20]


class Music:
    def __init__(self):
        self.tracks = {}
        self.durations = {}

    def endpoint(self):
        state_dir = Path(os.environ.get("PLAY_TRACK_STATE_DIR") or "/tmp")
        try:
            session = (state_dir / "current_music_session.txt").read_text().strip()
        except (OSError, UnicodeError):
            return None
        if not re.fullmatch(r"[A-Za-z0-9_-]+", session):
            return None
        endpoint = mpv.socket_directory() / f"{session}.sock"
        return endpoint if endpoint.is_socket() else None

    def playback(self):
        endpoint = self.endpoint()
        if not endpoint:
            return None
        name = mpv.request(endpoint, "get_property", "path")
        if not name or not isinstance(name.get("data"), str):
            return None
        path = Path(name["data"]).resolve()
        properties = {}
        for label, prop in (("position", "time-pos"), ("duration", "duration"), ("paused", "pause")):
            properties[label] = (mpv.request(endpoint, "get_property", prop) or {}).get("data")
        playlist = (mpv.request(endpoint, "get_property", "playlist") or {}).get("data") or []
        if len(playlist) == 2 and playlist[0].get("playing"):
            properties["queued"] = track_id(Path(playlist[1]["filename"]).resolve())
        else:
            properties["queued"] = None
        properties["queueError"] = (mpv.request(endpoint, "get_property", "user-data/orchestrion-queue-error") or {}).get("data")
        return {"id": track_id(path), "title": clean_title(path), **properties}

    def library(self):
        self.tracks = {track_id(track.path): track for track in load_tracks()}
        return [
            {"id": key, "title": track.title, "favourite": track.favourite, "filename": track.path.name}
            for key, track in self.tracks.items()
        ]

    def choose(self, key):
        track = self.tracks.get(key)
        if not track:
            return False
        endpoint = self.endpoint()
        current = (mpv.request(endpoint, "get_property", "path") or {}).get("data") if endpoint else None
        if isinstance(current, str) and Path(current).resolve() == track.path:
            return True
        result = subprocess.run([sys.executable, mpv.__file__, str(track.path)], capture_output=True)
        return result.returncode == 0

    def toggle(self):
        endpoint = self.endpoint()
        return bool(endpoint and mpv.request(endpoint, "cycle", "pause"))

    def seek(self, position):
        endpoint = self.endpoint()
        if not endpoint or type(position) not in (int, float) or not 0 <= position <= 604800:
            return False
        duration = (mpv.request(endpoint, "get_property", "duration") or {}).get("data")
        if duration and position >= duration:
            position = max(0, duration - .1)
        return bool(mpv.request(endpoint, "seek", position, "absolute", "exact"))

    def enqueue(self, key):
        track = self.tracks.get(key)
        endpoint = self.endpoint()
        if not (track and endpoint):
            return False
        # A player started by the existing picker can load this helper in place.
        if not mpv.request(endpoint, "script-message-to", QUEUE_SCRIPT.stem, "enqueue", str(track.path)):
            if not mpv.request(endpoint, "load-script", str(QUEUE_SCRIPT)):
                return False
            return bool(mpv.request(endpoint, "script-message-to", QUEUE_SCRIPT.stem, "enqueue", str(track.path)))
        return True

    def cancel_queue(self):
        endpoint = self.endpoint()
        return bool(endpoint and mpv.request(endpoint, "script-message-to", QUEUE_SCRIPT.stem, "cancel"))

    def favourite(self, key):
        if key not in self.tracks:
            return False
        return toggle_favourite(self.tracks[key])

    def detail(self, key):
        track = self.tracks.get(key)
        if track is None:
            return None
        if key not in self.durations or self.durations[key][0] != track.mtime:
            self.durations[key] = (track.mtime, probe_duration(track.path))
        return {"id": key, "duration": self.durations[key][1]}

    def discover(self):
        endpoint = self.endpoint()
        current = (mpv.request(endpoint, "get_property", "path") or {}).get("data") if endpoint else None
        history_file = music_state_dir() / "history.json"
        try:
            history = json.loads(history_file.read_text())
        except FileNotFoundError:
            history = {}
        except (OSError, ValueError):
            return None
        if not isinstance(history, dict) or not isinstance(history.get("played", {}), dict):
            return None
        candidate = daily_pick(list(self.tracks.values()), Path(current).resolve() if current else None)
        if not candidate or str(candidate.path) == current or not candidate.path.is_file():
            return None
        last_played = history.get("played", {}).get(str(candidate.path))
        return {"id": track_id(candidate.path), "lastPlayed": last_played}
