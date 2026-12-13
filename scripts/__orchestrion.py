#!/usr/bin/python3
"""Desktop host for the local Orchestrion scene."""

import json
import os
import re
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import gi

# Keep Skia off NVIDIA EGL, where Orchestrion has crashed while painting.
os.environ.setdefault("WEBKIT_SKIA_ENABLE_CPU_RENDERING", "1")
gi.require_version("Gtk", "4.0")
gi.require_version("Gdk", "4.0")
gi.require_version("WebKit", "6.0")
from gi.repository import Gdk, Gio, GLib, Gtk, WebKit

from __orchestrion_player import Music


def load_artwork(surface):
    """Read the packaged artwork and index safe local assets by playback ID."""
    directory = surface.parent / "assets/track-art"
    try:
        tracks = json.loads((directory / "tracks.json").read_text(encoding="utf-8"))["tracks"]
    except (OSError, ValueError, TypeError, KeyError):
        return {}
    if not isinstance(tracks, list):
        return {}
    artwork = {}
    for track in tracks:
        if not isinstance(track, dict):
            continue
        key, image, position = (track.get(field) for field in ("trackId", "display", "backgroundPosition"))
        if not all(isinstance(value, str) for value in (key, image, position)):
            continue
        if (re.fullmatch(r"[0-9a-f]{20}", key)
                and re.fullmatch(r"display/[a-z0-9-]+\.webp", image)
                and re.fullmatch(r"(?:100|[0-9]{1,2})% (?:100|[0-9]{1,2})%", position)
                and (directory / image).is_file()):
            artwork[key] = {"image": f"assets/track-art/{image}", "position": position}
    return artwork


class Orchestrion(Gtk.Application):
    def __init__(self, surface):
        super().__init__(application_id="io.dotfiles.Orchestrion", flags=Gio.ApplicationFlags.HANDLES_COMMAND_LINE)
        self.add_main_option("search", 0, GLib.OptionFlags.NONE, GLib.OptionArg.NONE, "Open the library", None)
        self.search_requested = False
        self.surface = surface
        self.uri = surface.as_uri()
        self.music = Music()
        self.jobs = ThreadPoolExecutor(max_workers=1)
        self.window = None
        self.ready = False
        self.polling = False
        self.typeahead = ""

    def do_command_line(self, command):
        self.search_requested = command.get_options_dict().contains("search")
        self.activate()
        return 0

    def do_startup(self):
        Gtk.Application.do_startup(self)
        for name in ("room", "search"):
            action = Gio.SimpleAction.new(name, None)
            action.connect("activate", self.open_action)
            self.add_action(action)
        quit_action = Gio.SimpleAction.new("quit", None)
        quit_action.connect("activate", lambda *_: self.quit())
        self.add_action(quit_action)
        self.set_accels_for_action("app.quit", ["<Control>q"])

    def open_action(self, action, _parameter):
        self.search_requested = action.get_name() == "search"
        self.activate()

    def do_activate(self):
        if self.window is None:
            self.window = Gtk.ApplicationWindow(application=self, title="Orchestrion")
            self.window.set_default_size(1200, 780)
            keys = Gtk.EventControllerKey()
            keys.set_propagation_phase(Gtk.PropagationPhase.CAPTURE)
            keys.connect("key-pressed", self.before_ready)
            self.window.add_controller(keys)
            manager = WebKit.UserContentManager()
            manager.connect("script-message-received::music", self.on_message)
            manager.register_script_message_handler("music", None)
            self.view = WebKit.WebView(
                user_content_manager=manager, network_session=WebKit.NetworkSession.new_ephemeral()
            )
            background = Gdk.RGBA()
            background.parse("#111712")
            self.view.set_background_color(background)
            self.view.connect("decide-policy", self.on_navigation)
            self.view.connect("load-changed", self.on_load)
            self.window.set_child(self.view)
            self.view.load_uri(self.uri)
            GLib.timeout_add(450, self.check_playback)
        self.window.present()
        self.view.grab_focus()
        if self.ready:
            self.deliver({"opening": True, "search": self.search_requested})
            self.run_async(self.music.library, "library")
            self.check_playback()

    def on_navigation(self, _view, decision, kind):
        if kind in (WebKit.PolicyDecisionType.NAVIGATION_ACTION, WebKit.PolicyDecisionType.NEW_WINDOW_ACTION):
            target = decision.get_navigation_action().get_request().get_uri()
            if target != self.uri or kind == WebKit.PolicyDecisionType.NEW_WINDOW_ACTION:
                decision.ignore()
                return True
        return False

    def on_load(self, _view, load_event):
        if load_event != WebKit.LoadEvent.FINISHED:
            return
        self.ready = True
        self.deliver({
            "opening": True, "search": self.search_requested, "typeahead": self.typeahead,
            "artwork": load_artwork(self.surface),
        })
        self.typeahead = ""
        self.run_async(self.music.library, "library")
        self.check_playback()

    def hide(self, *_):
        self.window.set_visible(False)
        self.typeahead = ""
        return True

    def before_ready(self, _keys, keyval, _keycode, modifiers):
        if self.ready or modifiers & (Gdk.ModifierType.CONTROL_MASK | Gdk.ModifierType.ALT_MASK | Gdk.ModifierType.SUPER_MASK):
            return False
        if keyval == Gdk.KEY_Escape:
            return self.hide()
        if keyval == Gdk.KEY_BackSpace:
            self.typeahead = self.typeahead[:-1]
            return True
        value = Gdk.keyval_to_unicode(keyval)
        if value and chr(value).isprintable() and len(self.typeahead) < 120:
            self.typeahead += chr(value)
            return True
        return False

    def check_playback(self):
        if self.ready and self.window.get_visible() and not self.polling:
            self.polling = True
            self.run_async(self.music.playback, "playback")
        return GLib.SOURCE_CONTINUE

    def on_message(self, _manager, body):
        if self.view.get_uri() != self.uri or not self.window.get_visible():
            return
        try:
            message = json.loads(body.to_json(0))
        except (ValueError, TypeError):
            return
        if not isinstance(message, dict):
            return
        action, value = message.get("action"), message.get("value")
        if action == "hide":
            self.hide()
        elif action == "quit":
            self.quit()
        elif action == "play" and isinstance(value, str):
            self.run_async(lambda: self.music.choose(value), "chosen")
        elif action == "toggle":
            self.run_async(self.music.toggle, "transport")
        elif action == "seek":
            self.run_async(lambda: self.music.seek(value), "transport")
        elif action == "favourite" and isinstance(value, str):
            self.run_async(lambda: self.music.favourite(value), "favourite")
        elif action == "detail" and isinstance(value, str):
            self.run_async(lambda: self.music.detail(value), "detail")
        elif action == "enqueue" and isinstance(value, str):
            self.run_async(lambda: self.music.enqueue(value), "transport")
        elif action == "cancel-queue":
            self.run_async(self.music.cancel_queue, "transport")

    def run_async(self, work, event):
        future = self.jobs.submit(work)
        future.add_done_callback(lambda result: GLib.idle_add(self.completed, event, result))

    def completed(self, event, result):
        if event == "playback":
            self.polling = False
        try:
            value = result.result()
        except (ValueError, OSError):
            value = None
        if event == "favourite":
            self.run_async(self.music.library, "library")
        if event == "library":
            self.run_async(self.music.discover, "suggestion")
        if event in ("transport", "chosen"):
            self.check_playback()
        if event == "transport":
            self.deliver({"transportError": "" if value else "mpv did not accept that action."})
        self.deliver({event: value})
        return GLib.SOURCE_REMOVE

    def deliver(self, state):
        if self.ready:
            data = json.dumps(state)
            self.view.evaluate_javascript(f"window.orchestrionUpdate?.({data})", -1, None, None, None)


if __name__ == "__main__":
    scene = Path(__file__).resolve().parents[1] / ".local/share/orchestrion/room.html"
    raise SystemExit(Orchestrion(scene).run(sys.argv))
