"""Application keys and launchers for the live layout picker."""

from dataclasses import dataclass
from functools import lru_cache
from pathlib import Path
import os
import re
import shutil
from string import ascii_lowercase
import subprocess


@dataclass(frozen=True)
class App:
    name: str
    desktop_id: str | None
    aliases: tuple[str, ...]
    icon: str | None = None
    command: tuple[str, ...] = ()


# Register an app here with a letter, window-class aliases, and its desktop
# entry or an argv tuple. The picker builds its key row from this map.
APPS = {
    "a": App("Alacritty", "Alacritty.desktop", ("alacritty",), "Alacritty", ("alacritty",)),
    "c": App("Chrome", "google-chrome.desktop",
             ("google-chrome", "google-chrome-stable", "google-chrome.Google-chrome"),
             "google-chrome"),
    "l": App("LibreWolf", "io.gitlab.librewolf-community.desktop", ("librewolf", "navigator"),
             "io.gitlab.librewolf-community", ("librewolf",)),
    "d": App("Codex", None, ("codex",), "chatgpt",
             ("chatgpt", f"--user-data-dir={Path.home() / '.config/Codex'}")),
    "s": App("Slack", "com.slack.Slack.desktop",
             ("slack", "com.slack.slack", "com.slack.slack.com.slack.slack"), "slack"),
    "z": App("Zoom", "Zoom.desktop", ("zoom",), "Zoom"),
    "p": App("1Password", "1password.desktop", ("1password", "com.onepassword.onepassword"),
             "1password", ("1password",)),
    "b": App("Bitwarden", "bitwarden.desktop", ("bitwarden",), "bitwarden"),
    "r": App("Reply Desk", None, ("reply-desk",), "mail-reply-sender",
             ("~/.claude/scripts/__reply_desk.py",)),
    "x": App("Claude", "com.anthropic.Claude.desktop", ("com.anthropic.claude",), "claude-desktop",
             ("claude-desktop",)),
}


def app_key(window):
    """Map one live window to its exact assigned application key."""
    wm_class = window.wm_class.casefold()
    app = window.app.casefold()
    for key, definition in APPS.items():
        if wm_class in definition.aliases or app in {
            definition.name.casefold(), *(alias.casefold() for alias in definition.aliases)
        }:
            return key
    if "chatgpt" in wm_class and "/codex)" in wm_class:
        return "d"
    return None


def is_app_key(key):
    """Keys in saved layouts identify an app independently of its hotkey."""
    return isinstance(key, str) and (
        key in APPS or re.fullmatch(r"desktop:[\w.+-]+\.desktop", key) is not None
        or key.startswith("wm:") and len(key) > 3
    )


@lru_cache(maxsize=1)
def desktop_ids_by_class():
    try:
        from gi.repository import Gio
    except ImportError:
        return {}
    entries = [app for app in Gio.AppInfo.get_all() if isinstance(app, Gio.DesktopAppInfo)
               and app.get_id() and app.should_show()]
    ids = {app.get_id().removesuffix(".desktop").casefold(): app.get_id() for app in entries}
    for app in entries:
        if wm_class := app.get_startup_wm_class():
            ids.setdefault(wm_class.casefold(), app.get_id())
    return ids


def window_app_key(window):
    if key := app_key(window):
        return key
    wm_class = (window.wm_class or window.app).strip().casefold()
    if desktop_id := desktop_ids_by_class().get(wm_class):
        return f"desktop:{desktop_id}"
    return f"wm:{wm_class or 'window'}"


@lru_cache(maxsize=256)
def app_definition(key):
    if key in APPS:
        return APPS[key]
    if not is_app_key(key):
        return None
    kind, identity = key.split(":", 1)
    if kind == "desktop":
        if entry := desktop_app(identity):
            aliases = tuple(filter(None, (entry.get_startup_wm_class(), identity.removesuffix(".desktop"))))
            return App(entry.get_display_name(), identity, aliases)
    name = identity.removesuffix(".desktop").replace("-", " ").replace("_", " ").title()
    return App(name, identity if kind == "desktop" else None, (identity,))


class ApplicationKeys:
    """Keep live apps on the same letters until their last window goes away."""

    def __init__(self):
        self.letters = {key: key for key in APPS}

    def update(self, groups):
        extras = sorted(set(groups) - APPS.keys())
        self.letters = {key: letter for key, letter in self.letters.items() if key in APPS or key in groups}
        occupied = set(self.letters.values())
        for key in extras:
            if self.letters.get(key):
                continue
            name = app_definition(key).name
            initials = "".join(word[0] for word in name.split())
            choices = (initials + name).casefold() + ascii_lowercase
            letter = next((letter for letter in choices if letter in ascii_lowercase and letter not in occupied),
                          None)
            self.letters[key] = letter
            occupied.add(letter)


def launch_app(key):
    """Request launch through the desktop entry or a known executable."""
    definition = app_definition(key)
    if definition is None:
        raise RuntimeError(f"No application is assigned to {key!r}.")

    desktop = desktop_app(definition.desktop_id) if definition.desktop_id else None
    try:
        if desktop is not None and desktop.launch([], None):
            return
        if definition.command:
            executable = shutil.which(os.path.expanduser(definition.command[0]))
            if executable:
                subprocess.Popen([executable, *definition.command[1:]], start_new_session=True,
                                 stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                return
    except Exception as error:
        # Gio reports desktop launch errors through GLib.Error, which is not
        # available on machines without PyGObject.
        raise RuntimeError(f"Could not open {definition.name}: {error}") from error

    raise RuntimeError(f"{definition.name} is not installed or has no desktop launcher.")


def desktop_app(desktop_id):
    try:
        import gi
        gi.require_version("Gio", "2.0")
        from gi.repository import Gio
    except (ImportError, ValueError):
        return None
    try:
        return Gio.DesktopAppInfo.new(desktop_id)
    except TypeError:
        pass
    for data_dir in (Path.home() / ".local/share/flatpak",
                     Path("/var/lib/flatpak")):
        path = data_dir / "exports/share/applications" / desktop_id
        if path.is_file():
            return Gio.DesktopAppInfo.new_from_filename(str(path))
    return None
