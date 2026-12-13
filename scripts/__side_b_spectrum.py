#!/usr/bin/env python3
"""Gate the reading-margin spectrum on Side B playback, mode, and motion."""

import os
import select
import signal
import subprocess
import sys
import termios
import time
import shutil
from concurrent.futures import ThreadPoolExecutor, wait
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))
from __side_b_playback import request  # noqa: E402

_IPC_WORKERS = ThreadPoolExecutor(max_workers=2, thread_name_prefix="side-b-ipc")

MODE_INTERVAL = 0.05
PLAYER_INTERVAL = 0.25
PANE_INTERVAL = 0.1


def baseline_frame():
    """Draw one quiet, width-safe line in the visualizer pane."""
    columns = shutil.get_terminal_size((80, 24)).columns
    width = max(3, min(40, columns - 4))
    indent = max(0, (columns - width) // 2)
    return f"\033[2J\033[H\033[2m{' ' * indent}{'─' * width}\033[0m\n"


def playback_state(state_dir, socket_dir):
    """Return true only when the exact state-file player is actively unpaused."""
    try:
        session = (state_dir / "current_music_session.txt").read_text().strip()
    except (OSError, UnicodeError):
        return False
    if not session or "/" in session or ".." in session:
        return False
    endpoint = socket_dir / f"{session}.sock"
    try:
        track = (state_dir / "current_music_path.txt").read_text().strip()
    except (OSError, UnicodeError):
        track = ""  # Legacy players have a session file but no path companion.
    path_request = _IPC_WORKERS.submit(request, endpoint, "get_property", "path")
    pause_request = _IPC_WORKERS.submit(request, endpoint, "get_property", "pause")
    completed, _pending = wait((path_request, pause_request), timeout=0.16)
    if len(completed) != 2:
        return False
    current, paused = path_request.result(), pause_request.result()
    return bool(current and current.get("data") and
                (not track or current.get("data") == track) and
                paused and paused.get("data") is False)


def animations_enabled():
    """Read the GNOME motion preference, defaulting to motion enabled if unavailable."""
    override = os.environ.get("SIDE_B_REDUCED_MOTION")
    if override is not None:
        return override not in {"1", "true", "yes"}
    try:
        result = subprocess.run(
            ["gsettings", "get", "org.gnome.desktop.interface", "enable-animations"],
            check=False,
            capture_output=True,
            text=True,
            timeout=0.1,
        )
    except (OSError, subprocess.SubprocessError):
        return True
    return result.returncode != 0 or result.stdout.strip() != "false"


def start_motion_watch():
    """Listen for a changed GNOME animation preference without repeated subprocesses."""
    try:
        return subprocess.Popen(
            ["gsettings", "monitor", "org.gnome.desktop.interface", "enable-animations"],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            bufsize=1,
        )
    except OSError:
        return None


def margin_exists(pane_id):
    """Check that the parent margin pane is still mounted in tmux."""
    if not pane_id:
        return False
    result = subprocess.run(
        ["tmux", "display-message", "-p", "-t", pane_id, "#{pane_id}"],
        check=False,
        capture_output=True,
        text=True,
        timeout=0.15,
    )
    return result.returncode == 0 and result.stdout.strip() == pane_id


def stop_player(player):
    """Stop CAVA and let it restore the terminal before drawing the static state."""
    if not player:
        return
    try:
        player.terminate()
    except ProcessLookupError:
        pass
    try:
        player.wait(timeout=0.05)
    except subprocess.TimeoutExpired:
        player.kill()
        player.wait(timeout=0.05)


def restore_terminal(original_terminal):
    """Undo CAVA's raw mode so the resting pane stays a normal tmux client."""
    if original_terminal is not None:
        try:
            termios.tcsetattr(sys.stdin.fileno(), termios.TCSADRAIN, original_terminal)
        except termios.error:
            pass


def main():
    if len(sys.argv) != 2:
        print(f"usage: {Path(sys.argv[0]).name} margin-pane-id", file=sys.stderr)
        return 2
    pane_id = sys.argv[1]
    mode_file = Path(os.environ.get("TMUX_READING_MARGIN_TIMEOFF_FILE") or
                     os.environ.get("TIMEOFF_MODE_FILE") or "/tmp/timeoff_mode")
    if not os.access(mode_file, os.R_OK) or not mode_file.is_file():
        return 0
    state_dir = Path(os.environ.get("PLAY_TRACK_STATE_DIR") or "/tmp")
    socket_dir = Path.home() / ".mpv_sockets"
    visualizer = os.environ.get("TMUX_READING_MARGIN_VISUALIZER")
    # Explicit non-CAVA visualizers are test/user adapters and remain mounted
    # exactly as before. The stock CAVA path is gated on playback and motion.
    passthrough = bool(visualizer and Path(visualizer).name != "cava")
    visualizer = visualizer or "cava"
    animations = animations_enabled()
    motion_watch = None if "SIDE_B_REDUCED_MOTION" in os.environ else start_motion_watch()
    motion_fd = motion_watch.stdout.fileno() if motion_watch and motion_watch.stdout else None
    player = None
    last_playing = None
    cava_suppressed = False
    next_player_check = 0.0
    next_pane_check = 0.0
    next_mode_check = 0.0
    margin_live = True
    original_terminal = termios.tcgetattr(sys.stdin.fileno()) if sys.stdin.isatty() else None
    def exit_on_term(_signal_number, _frame):
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, exit_on_term)

    try:
        while True:
            now = time.monotonic()
            if now >= next_mode_check:
                # The marker is the runtime privacy boundary. An absent or
                # unreadable marker means Work and ends this pane immediately.
                if not os.access(mode_file, os.R_OK) or not mode_file.is_file():
                    return 0
                next_mode_check = now + MODE_INTERVAL

            if now >= next_pane_check:
                margin_live = margin_exists(pane_id)
                if not margin_live:
                    return 0
                next_pane_check = now + PANE_INTERVAL
                if not os.access(mode_file, os.R_OK) or not mode_file.is_file():
                    return 0

            if motion_fd is not None:
                ready, _, _ = select.select([motion_fd], [], [], 0)
                if ready:
                    line = motion_watch.stdout.readline().strip()
                    if line.endswith(": false"):
                        animations = False
                    elif line.endswith(": true"):
                        animations = True

            if passthrough:
                playing = True
            elif now >= next_player_check:
                active = playback_state(state_dir, socket_dir)
                if not active:
                    cava_suppressed = False
                playing = active and animations and not cava_suppressed
                next_player_check = now + PLAYER_INTERVAL
            else:
                playing = last_playing

            if not os.access(mode_file, os.R_OK) or not mode_file.is_file():
                return 0

            if playing != last_playing:
                stop_player(player)
                player = None
                if playing:
                    try:
                        player = subprocess.Popen([visualizer], stdin=sys.stdin,
                                                  stdout=sys.stdout, stderr=sys.stderr)
                    except OSError as error:
                        print(f"{Path(visualizer).name}: {error}", file=sys.stderr)
                else:
                    restore_terminal(original_terminal)
                    sys.stdout.write(baseline_frame())
                    sys.stdout.flush()
                last_playing = playing

            if player and player.poll() is not None:
                player = None
                restore_terminal(original_terminal)
                last_playing = False
                cava_suppressed = True
                sys.stdout.write(baseline_frame())
                sys.stdout.flush()
            if not player and sys.stdin.isatty():
                readable, _, _ = select.select([sys.stdin], [], [], 0)
                if readable:
                    os.read(sys.stdin.fileno(), 4096)
            time.sleep(0.025)
    except KeyboardInterrupt:
        return 0
    finally:
        stop_player(player)
        if motion_watch:
            motion_watch.terminate()
            try:
                motion_watch.wait(timeout=0.04)
            except subprocess.TimeoutExpired:
                motion_watch.kill()
        _IPC_WORKERS.shutdown(wait=False, cancel_futures=True)
        # CAVA can change terminal modes. Restore the original pane settings.
        restore_terminal(original_terminal)


if __name__ == "__main__":
    sys.exit(main())
