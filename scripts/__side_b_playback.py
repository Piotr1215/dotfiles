#!/usr/bin/env python3
"""Start or stop the local mpv player without exposing the track in tmux."""

import datetime
import fcntl
import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path


def socket_directory():
    return Path(os.environ.get("PLAY_TRACK_SOCKET_DIR") or Path.home() / ".mpv_sockets")


# Send one mpv JSON command. An event can arrive before the command reply.
def request(endpoint, *command):
    try:
        with socket.socket(socket.AF_UNIX) as connection:
            connection.settimeout(0.15)
            connection.connect(str(endpoint))
            connection.sendall(json.dumps({"command": command, "request_id": 1}).encode() + b"\n")
            with connection.makefile("rb") as source:
                for line in source:
                    response = json.loads(line)
                    if response.get("request_id") == 1:
                        if response.get("error") == "success":
                            return response
                        return None
    except (OSError, ValueError):
        pass
    return None


# Replace each state file atomically so concurrent readers see complete values.
def write_state(path, value):
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as handle:
        temporary = handle.name
        try:
            handle.write(f"{value}\n")
            handle.flush()
            os.replace(temporary, path)
        finally:
            Path(temporary).unlink(missing_ok=True)


# Close a player we own and remove its public and staging socket names.
def close_player(socket_dir, session):
    if not session:
        return
    public = socket_dir / f"{session}.sock"
    private = socket_dir / f".{session}.sock"
    request(private if private.is_socket() else public, "quit")
    # The command normally tears down the detached tmux session itself.
    # If IPC was broken, target only the exact session recorded by the picker.
    subprocess.run(["tmux", "kill-session", "-t", f"={session}"], capture_output=True, check=False)
    public.unlink(missing_ok=True)
    private.unlink(missing_ok=True)


# Load the candidate while paused. Its socket stays hidden from global controls.
def prepare_player(track, session, endpoint):
    helper = Path(__file__).resolve()
    environment = [
        "-e", f"SIDE_B_PLAYBACK_HELPER={helper}",
        "-e", f"MUSIC_DIR={track.parent}",
        "-e", f"XDG_STATE_HOME={os.environ.get('XDG_STATE_HOME') or Path.home() / '.local/state'}",
    ]
    subprocess.run([
        "tmux", "new-session", "-d", "-s", session, "-n", "Music", *environment,
        "mpv", "--idle=once", "--pause", "--loop-file=inf", "--no-video",
        "--no-terminal", "--force-media-title=Music", f"--input-ipc-server={endpoint}",
        f"--script={helper.with_name('__side_b_listen.lua')}",
    ], capture_output=True, check=True)
    deadline = time.monotonic() + 2.0
    loaded = False
    while time.monotonic() < deadline:
        if endpoint.is_socket():
            if not loaded:
                loaded = request(endpoint, "loadfile", str(track), "replace") is not None
            elif request(endpoint, "get_property", "audio-params"):
                return
        time.sleep(0.02)
    raise OSError("mpv could not open the recording")


# Serialise selections from the popup and margin, preserving the old track on failure.
def select(track, state_dir, socket_dir):
    session_file = state_dir / "current_music_session.txt"
    path_file = state_dir / "current_music_path.txt"
    legacy_display = state_dir / "current_music_session_display.txt"
    try:
        previous = session_file.read_text().strip()
    except (OSError, UnicodeError):
        previous = ""
    if not re.fullmatch(r"[A-Za-z0-9_-]+", previous):
        previous = ""
    previous_socket = socket_dir / f"{previous}.sock"
    current = request(previous_socket, "get_property", "path") if previous else None
    if current and current.get("data") == str(track):
        close_player(socket_dir, previous)
        for path in (session_file, path_file, legacy_display):
            path.unlink(missing_ok=True)
        return "Stopped."

    session = f"side-b-{uuid.uuid4().hex[:12]}"
    endpoint = socket_dir / f".{session}.sock"
    public = socket_dir / f"{session}.sock"
    old_paused = False
    try:
        prepare_player(track, session, endpoint)
        if current:
            pause = request(previous_socket, "get_property", "pause")
            if pause is not None and pause.get("data") is False:
                old_paused = request(previous_socket, "set_property", "pause", True) is not None
                if not old_paused:
                    raise OSError("the previous player did not pause")
        if not request(endpoint, "set_property", "pause", False):
            raise OSError("the new player did not start")
        public.symlink_to(endpoint.name)
        write_state(path_file, track)
        write_state(session_file, session)
    except (OSError, subprocess.SubprocessError):
        close_player(socket_dir, session)
        if old_paused:
            request(previous_socket, "set_property", "pause", False)
        raise
    close_player(socket_dir, previous)
    legacy_display.unlink(missing_ok=True)
    return "Playing."


# Adopt the legacy live player in place while hiding its old title and socket name.
def conceal_legacy(state_dir, socket_dir):
    session_file = state_dir / "current_music_session.txt"
    try:
        old = session_file.read_text().strip()
    except (OSError, UnicodeError):
        return
    if not re.fullmatch(r"[A-Za-z0-9_-]+_[0-9a-f]{4}", old):
        return
    old_socket = socket_dir / f"{old}.sock"
    media = request(old_socket, "get_property", "path")
    if media is None or not isinstance(media.get("data"), str):
        return
    neutral = f"side-b-{uuid.uuid4().hex[:12]}"
    new_socket = socket_dir / f"{neutral}.sock"
    subprocess.run(["tmux", "rename-session", "-t", f"={old}", neutral], capture_output=True, check=True)
    try:
        # Renaming the directory entry preserves the bound Unix socket and PID.
        old_socket.rename(new_socket)
        write_state(state_dir / "current_music_path.txt", media["data"])
        write_state(session_file, neutral)
    except OSError:
        if new_socket.is_socket():
            new_socket.rename(old_socket)
        subprocess.run(["tmux", "rename-session", "-t", f"={neutral}", old], capture_output=True, check=False)
        raise
    request(new_socket, "set_property", "options/force-media-title", "Music")
    request(new_socket, "set_property", "options/terminal", False)
    target = f"={neutral}:"
    for arguments in (["rename-window", "-t", target, "Music"],
                      ["select-pane", "-t", target, "-T", "Music"],
                      ["send-keys", "-R", "-t", target],
                      ["clear-history", "-t", target]):
        subprocess.run(["tmux", *arguments], capture_output=True, check=True)
    (state_dir / "current_music_session_display.txt").unlink(missing_ok=True)


# Share the discovery index across the picker and the mpv listening hook.
def record_listen(track):
    from __side_b_library import atomic_json, music_state_dir

    history = music_state_dir() / "history.json"
    history.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with history.with_suffix(".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            contents = json.loads(history.read_text())
        except (OSError, ValueError):
            contents = {}
        if not isinstance(contents, dict):
            contents = {}
        played = contents.setdefault("played", {})
        if not isinstance(played, dict):
            played = contents["played"] = {}
        played[str(track)] = datetime.date.today().isoformat()
        atomic_json(history, contents)


# Accept a selection only from the same directory the picker lists.
def main():
    state_dir = Path(os.environ.get("PLAY_TRACK_STATE_DIR") or "/tmp")
    socket_dir = socket_directory()
    if sys.argv[1:] == ["--conceal"]:
        try:
            if (state_dir / "current_music_session.txt").is_file():
                with (state_dir / f"side-b-{os.getuid()}.lock").open("a") as lock:
                    fcntl.flock(lock, fcntl.LOCK_EX)
                    conceal_legacy(state_dir, socket_dir)
        except (OSError, subprocess.SubprocessError):
            return 1
        return 0
    library = Path(os.environ.get("MUSIC_DIR") or Path.home() / "music").resolve()
    heard = len(sys.argv) > 1 and sys.argv[1] == "--heard"
    try:
        track = Path(sys.argv[2 if heard else 1]).resolve(strict=True)
        if track.parent != library or track.suffix.casefold() != ".mp3" or not track.is_file():
            raise FileNotFoundError
    except (IndexError, OSError):
        print("File moved or removed. Choose another track.", file=sys.stderr)
        return 1
    try:
        if heard:
            record_listen(track)
            return 0
        state_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        socket_dir.mkdir(mode=0o700, exist_ok=True)
        with (state_dir / f"side-b-{os.getuid()}.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            result = select(track, state_dir, socket_dir)
    except (OSError, subprocess.SubprocessError):
        print("Could not play this file. Enter retries. Esc closes.", file=sys.stderr)
        return 1
    print(result)
    return 0


if __name__ == "__main__":
    sys.exit(main())
