import os
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch


sys.path.insert(0, str(Path(__file__).parents[2] / "scripts"))
from __orchestrion_player import Music
from __side_b_playback import request


@unittest.skipUnless(shutil.which("mpv") and shutil.which("ffmpeg"), "mpv and ffmpeg required")
class OrchestrionTest(unittest.TestCase):
    def wait_for(self, condition):
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            result = condition()
            if result:
                return result
            time.sleep(.025)
        self.fail("mpv did not reach the expected state")

    @unittest.skipUnless(shutil.which("tmux"), "tmux required")
    def test_selecting_a_different_recording_starts_the_playback_helper(self):
        with tempfile.TemporaryDirectory(prefix="orc-") as root:
            directory = Path(root)
            directory.joinpath("bin").mkdir()
            tmux_path = shutil.which("tmux")
            server = [tmux_path, "-S", str(directory / "t.sock")]
            commands = {
                "mpv": [shutil.which("mpv"), "--no-config", "--ao=null"],
                "tmux": server,
            }
            for name, command in commands.items():
                wrapper = directory / "bin" / name
                wrapper.write_text(f'#!/bin/sh\nexec {shlex.join(command)} "$@"\n')
                wrapper.chmod(0o700)
            for name in ("First", "Second"):
                subprocess.run([
                    "ffmpeg", "-v", "error", "-f", "lavfi", "-i", "sine=frequency=220:duration=2",
                    str(directory / f"{name}.mp3"),
                ], check=True)
            try:
                env = {
                    "PATH": f"{directory / 'bin'}:{os.environ['PATH']}",
                    "MUSIC_DIR": root,
                    "PLAY_TRACK_STATE_DIR": root,
                    "PLAY_TRACK_SOCKET_DIR": str(directory / "s"),
                    "XDG_STATE_HOME": root,
                }
                with patch.dict(os.environ, env):
                    music = Music()
                    tracks = {track["title"]: track["id"] for track in music.library()}
                    self.assertTrue(music.choose(tracks["First"]))
                    self.wait_for(lambda: (music.playback() or {}).get("id") == tracks["First"])
                    self.assertTrue(music.choose(tracks["Second"]))
                    self.wait_for(lambda: (music.playback() or {}).get("id") == tracks["Second"])
            finally:
                subprocess.run([*server, "kill-server"], capture_output=True, check=False)

    def test_existing_mpv_queue_pause_seek_and_cancellation(self):
        with tempfile.TemporaryDirectory(prefix="orchestrion-test-") as root:
            directory = Path(root)
            for name, duration in (("First", 12), ("Second", 6)):
                subprocess.run([
                    "ffmpeg", "-v", "error", "-f", "lavfi", "-i", f"sine=frequency=220:duration={duration}",
                    str(directory / f"{name}.mp3"),
                ], check=True)
            home = directory / "home-mode"
            home.touch()
            endpoint = directory / "mpv.sock"
            player = subprocess.Popen([
                "mpv", "--no-config", "--ao=null", "--pause", "--loop-file=inf", "--no-video",
                f"--input-ipc-server={endpoint}", str(directory / "First.mp3"),
            ], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            try:
                with patch.dict(os.environ, {"MUSIC_DIR": root, "XDG_STATE_HOME": root, "TIMEOFF_MODE_FILE": str(home)}):
                    music = Music()
                    with patch.object(music, "endpoint", return_value=endpoint):
                        tracks = {track["title"]: track["id"] for track in music.library()}

                        def property_value(name):
                            return (request(endpoint, "get_property", name) or {}).get("data")

                        def playback_value(name):
                            return (music.playback() or {}).get(name)

                        self.wait_for(lambda: playback_value("duration"))
                        self.assertTrue(music.choose(tracks["First"]))
                        self.assertTrue(playback_value("paused"))
                        self.assertTrue(music.enqueue(tracks["Second"]))
                        self.wait_for(lambda: playback_value("queued") == tracks["Second"])
                        self.assertTrue(music.cancel_queue())
                        self.wait_for(lambda: not playback_value("queued") and property_value("loop-file") == "inf")
                        self.assertTrue(music.enqueue(tracks["Second"]))
                        self.wait_for(lambda: playback_value("queued") == tracks["Second"])
                        self.assertTrue(music.seek(11.8))
                        self.assertTrue(music.toggle())
                        self.wait_for(lambda: playback_value("id") == tracks["Second"] and property_value("loop-file") == "inf")
                        self.assertIsNone(player.poll())
                        self.assertTrue(music.enqueue(tracks["First"]))
                        self.wait_for(lambda: playback_value("queued") == tracks["First"])
                        (directory / "First.mp3").unlink()
                        self.wait_for(lambda: playback_value("queueError"))
                        self.assertEqual(playback_value("id"), tracks["Second"])
                        self.assertEqual(property_value("loop-file"), "inf")
                        home.unlink()
                        self.assertIsNone(music.discover())
            finally:
                if player.poll() is None:
                    player.terminate()
                player.wait(timeout=5)


if __name__ == "__main__":
    unittest.main()
