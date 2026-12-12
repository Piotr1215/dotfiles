#!/usr/bin/env python3
"""A keyboard-first preview of the layouts for this workspace."""

import fcntl
import hashlib
import json
import os
import subprocess
import sys
import tempfile
from collections import Counter
from pathlib import Path

import gi

gi.require_version("Gtk", "3.0")
gi.require_version("Gdk", "3.0")
from gi.repository import Gdk, Gio, GLib, Gtk, Pango

from __layout_picker_model import SHAPES, arrange, window_hints
from __layout_picker_x11 import apply_layout, snapshot


CSS = b"""
.picker { background: #282a36; color: #f8f8f2; border: 1px solid #4b5068; }
.picker button { background: #303342; color: #f8f8f2; border-color: #494e64;
                 background-image: none; box-shadow: none; text-shadow: none; }
.picker .layout-card { border-radius: 8px; padding: 8px; }
.picker .hint { background: transparent; border-color: transparent; border-radius: 5px;
                padding: 3px 7px; min-height: 0; min-width: 0; }
.picker .hint:hover { background: #303342; }
.picker button:hover, .picker button:focus { border-color: #bd93f9; }
.picker button:disabled { opacity: 0.48; }
.picker button.pinned { background: #40415c; border-color: #bd93f9; }
.picker .tile { background: #222431; border: 1px solid transparent; border-radius: 4px; }
.picker .active { border-color: #6272a4; }
.picker .tile.pinned { background: #3a3453; border-color: #bd93f9; }
.picker .key { color: #bd93f9; font-family: monospace; font-weight: bold; }
.picker .help { color: #c4c6d4; font-size: 0.9em; }
.picker .error { color: #ffb1b8; }
"""

DESKTOP_IDS = {
    "Alacritty": "Alacritty", "ChatGPT": "chatgpt", "Chrome": "google-chrome",
    "Codex": "chatgpt", "Firefox": "firefox", "LibreWolf": "io.gitlab.librewolf-community",
    "Obsidian": "obsidian", "Slack": "com.slack.Slack", "Zed": "dev.zed.Zed",
}


def app_icons(windows):
    icons = {}
    # Prefer the icon from the window itself. The desktop entry lookup also
    # works on installations without libwnck.
    try:
        gi.require_version("Wnck", "3.0")
    except ValueError:
        wnck = None
    else:
        from gi.repository import Wnck
        wnck = Wnck.Screen.get_default()
        if wnck:
            wnck.force_update()
    desktop_apps = [info for info in Gio.AppInfo.get_all() if isinstance(info, Gio.DesktopAppInfo)]
    by_id = {info.get_id().removesuffix(".desktop").casefold(): info for info in desktop_apps}
    by_class = {
        info.get_startup_wm_class().casefold(): info
        for info in desktop_apps if info.get_startup_wm_class()
    }
    for window in windows:
        actual = wnck and Wnck.Window.get(window.xid)
        if actual and not actual.get_icon_is_fallback():
            icons[window.xid] = actual.get_icon()
            continue
        info = next(
            (entry for desktop_id in (DESKTOP_IDS.get(window.app), window.wm_class, window.app)
             if desktop_id and (entry := by_id.get(desktop_id.casefold()))),
            None,
        ) or by_class.get(window.wm_class.casefold())
        icons[window.xid] = (info and info.get_icon()) or Gio.ThemedIcon.new("application-x-executable")
    return icons


def label(text="", css_class=None):
    widget = Gtk.Label(label=text)
    if css_class:
        widget.get_style_context().add_class(css_class)
    return widget


class LayoutHistory:
    def __init__(self, path, desktop):
        self.path = path
        self.desktop = desktop
        try:
            data = json.loads(path.read_text())
        except (OSError, ValueError):
            data = {}
        self.data = data if isinstance(data, dict) else {}

    def get(self, shape):
        entries = self.data.get(f"{self.desktop}/{shape.key}", [])
        if isinstance(entries, list):
            return tuple(tuple(entry) if isinstance(entry, list) else () for entry in entries)
        return ()

    def remember(self, shape, windows):
        self.data[f"{self.desktop}/{shape.key}"] = [(win.xid, win.wm_class) for win in windows]
        with tempfile.NamedTemporaryFile(mode="w", dir=self.path.parent, delete=False) as handle:
            temporary = Path(handle.name)
        try:
            temporary.write_text(json.dumps(self.data))
            temporary.replace(self.path)
        finally:
            temporary.unlink(missing_ok=True)


class Picker(Gtk.Window):
    def __init__(self, area, desktop, active, windows, history):
        super().__init__(title="Layout Picker", decorated=False, resizable=False)
        self.area, self.desktop, self.active = area, desktop, active
        self.windows, self.history = windows, history
        self.requested = []
        self.prefix = ""
        self.hints = window_hints(windows)
        self.icons = app_icons(windows)
        self.hint_buttons, self.cards, self.preview_grids = {}, {}, {}
        self.suggestions = {}
        self.received_focus = False

        style = Gtk.CssProvider()
        style.load_from_data(CSS)
        Gtk.StyleContext.add_provider_for_screen(self.get_screen(), style, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)
        self.get_style_context().add_class("picker")
        self.set_keep_above(True)
        self.set_skip_taskbar_hint(True)
        self.set_skip_pager_hint(True)
        self.set_type_hint(Gdk.WindowTypeHint.DIALOG)
        self.connect("key-press-event", self.on_key)
        self.connect("notify::is-active", self.on_focus_changed)

        # GTK positions use logical pixels, while TileHelper takes X11 pixels.
        self.realize()
        self.scale = self.get_scale_factor()
        width = area[2] // self.scale
        container = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10, margin=12)
        self.add(container)
        cards = Gtk.Grid(column_homogeneous=True, column_spacing=8, row_spacing=8)
        container.pack_start(cards, False, False, 0)
        columns = 4 if width >= 820 else 2
        for index, shape in enumerate(SHAPES):
            card = self.make_card(shape, min(164, max(110, (width - 72) // columns)))
            cards.attach(card, index % columns, index // columns, 1, 1)

        chips = Gtk.FlowBox(selection_mode=Gtk.SelectionMode.NONE, column_spacing=4,
                            row_spacing=2, max_children_per_line=columns * 2, valign=Gtk.Align.START)
        duplicates = Counter(win.app for win in windows)
        for win in windows:
            chip = Gtk.Button(can_focus=False)
            chip.get_style_context().add_class("hint")
            chip.set_tooltip_text(win.title or win.app)
            chip.connect("clicked", lambda _button, xid=win.xid: self.toggle(xid))
            contents = Gtk.Box(spacing=5)
            contents.pack_start(label(self.hints[win.xid], "key"), False, False, 0)
            contents.pack_start(self.icon(win, 16), False, False, 0)
            text = label(win.app if duplicates[win.app] == 1 else win.title or win.app)
            text.set_ellipsize(Pango.EllipsizeMode.END)
            text.set_max_width_chars(17)
            contents.pack_start(text, False, False, 0)
            chip.add(contents)
            chips.add(chip)
            self.hint_buttons[win.xid] = chip

        if len(windows) <= columns * 3:
            container.pack_start(chips, False, False, 0)
        else:
            scroll = Gtk.ScrolledWindow(hscrollbar_policy=Gtk.PolicyType.NEVER,
                                        vscrollbar_policy=Gtk.PolicyType.AUTOMATIC,
                                        min_content_height=88)
            scroll.add(chips)
            container.pack_start(scroll, False, False, 0)
        self.help = label(css_class="help")
        container.pack_start(self.help, False, False, 0)
        self.refresh()

    def place_popup(self):
        self.get_child().show_all()
        _, size = self.get_child().get_preferred_size()
        x, y, area_width, area_height = self.area
        self.move((x + area_width // 2) // self.scale - size.width // 2,
                  (y + area_height // 2) // self.scale - size.height // 2)
        self.present()

    def make_card(self, shape, width):
        button = Gtk.Button()
        button.get_style_context().add_class("layout-card")
        button.connect("clicked", lambda _button: self.accept(shape))
        contents = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=7)
        title = Gtk.Box(spacing=7, halign=Gtk.Align.CENTER)
        title.pack_start(label(shape.key, "key"), False, False, 0)
        title.pack_start(label(shape.name), False, False, 0)
        contents.pack_start(title, False, False, 0)
        grid = Gtk.Grid(column_homogeneous=True, row_homogeneous=True, column_spacing=2, row_spacing=2)
        grid.set_size_request(width, 92)
        contents.pack_start(grid, True, True, 0)
        button.add(contents)
        self.cards[shape.key] = button
        self.preview_grids[shape.key] = grid
        return button

    def icon(self, window, size):
        image = Gtk.Image.new_from_gicon(self.icons[window.xid], Gtk.IconSize.MENU)
        image.set_pixel_size(size)
        return image

    def refresh(self):
        for xid, button in self.hint_buttons.items():
            style = button.get_style_context()
            if xid in self.requested:
                style.add_class("pinned")
            else:
                style.remove_class("pinned")
            button.set_opacity(1 if self.hints[xid].startswith(self.prefix) else 0.45)

        for shape in SHAPES:
            selected = arrange(shape, self.area, self.windows, self.active,
                               self.requested, self.history.get(shape))
            self.suggestions[shape.key] = selected
            self.cards[shape.key].set_sensitive(selected is not None)
            grid = self.preview_grids[shape.key]
            for child in grid.get_children():
                grid.remove(child)
            for index, cell in enumerate(shape.cells):
                tile = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, valign=Gtk.Align.FILL)
                tile.get_style_context().add_class("tile")
                if selected:
                    win = selected[index]
                    if win.xid == self.active:
                        tile.get_style_context().add_class("active")
                    if win.xid in self.requested:
                        tile.get_style_context().add_class("pinned")
                    contents = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, valign=Gtk.Align.CENTER)
                    contents.pack_start(self.icon(win, 16), False, False, 0)
                    name = label(self.hints[win.xid] + " " + win.app)
                    name.set_ellipsize(Pango.EllipsizeMode.END)
                    name.set_max_width_chars(10)
                    contents.pack_start(name, False, False, 0)
                    tile.pack_start(contents, True, True, 0)
                    tile.set_tooltip_text(win.title or win.app)
                grid.attach(tile, *cell)
            grid.show_all()

        self.help.get_style_context().remove_class("error")
        if not any(self.suggestions.values()):
            self.message("These windows don’t fit the available layouts.")
        elif self.prefix:
            self.help.set_text(f"Window hint  {self.prefix}…")
        else:
            self.help.set_text("1–4 apply   ·   Letters include windows   ·   Esc closes")

    def message(self, text):
        self.help.set_text(text)
        self.help.get_style_context().add_class("error")

    def toggle(self, xid):
        self.prefix = ""
        if xid in self.requested:
            self.requested.remove(xid)
        elif len(self.requested) < 4:
            self.requested.append(xid)
        else:
            self.message("Four windows selected. Toggle a window off to include another.")
            return
        self.refresh()

    def on_key(self, _widget, event):
        if event.state & (Gdk.ModifierType.CONTROL_MASK | Gdk.ModifierType.MOD1_MASK |
                          Gdk.ModifierType.SUPER_MASK):
            return False
        key = Gdk.keyval_name(event.keyval) or ""
        if key == "Escape":
            self.destroy()
        elif key == "BackSpace":
            if not self.prefix and self.requested:
                self.requested.pop()
            self.prefix = ""
            self.refresh()
        elif key.removeprefix("KP_") in self.cards:
            number = key.removeprefix("KP_")
            self.accept(SHAPES[int(number) - 1])
        elif key in ("Return", "KP_Enter") and self.get_focus() not in self.cards.values():
            shape = next((item for item in SHAPES if self.suggestions[item.key]), None)
            if shape:
                self.accept(shape)
        elif len(key) == 1 and key.isascii() and key.isalpha():
            hint = self.prefix + key.lower()
            for xid, value in self.hints.items():
                if value == hint:
                    self.toggle(xid)
                    break
            else:
                self.prefix = hint if any(value.startswith(hint) for value in self.hints.values()) else ""
                self.refresh()
        else:
            return False
        return True

    def on_focus_changed(self, _widget, _property):
        if self.is_active():
            self.received_focus = True
        elif self.received_focus:
            GLib.idle_add(self.dismiss_if_unfocused)

    def dismiss_if_unfocused(self):
        if self.get_visible() and not self.is_active():
            self.destroy()
        return GLib.SOURCE_REMOVE

    def accept(self, shape):
        if not (selected := self.suggestions[shape.key]):
            self.message("This layout can’t fit the selected windows.")
            return
        placements = [(win.xid, *frame) for win, frame in zip(selected, shape.frames(self.area))]
        # TileHelper activates each window, so take the popup off screen first.
        self.hide()
        try:
            apply_layout(self.desktop, placements, self.active)
        except RuntimeError as error:
            notify(str(error))
        else:
            try:
                self.history.remember(shape, selected)
            except OSError as error:
                print(f"Could not remember the layout: {error}", file=sys.stderr)
        self.destroy()


def notify(message):
    print(message, file=sys.stderr)
    subprocess.run(["notify-send", "Layout Picker", message], check=False)


def main(area):
    if not Gtk.init_check()[0]:
        print("Could not open the display for Layout Picker.", file=sys.stderr)
        return 1
    tag = hashlib.sha256(os.environ.get("DISPLAY", "").encode()).hexdigest()[:12]
    directory = Path(GLib.get_user_runtime_dir())
    with (directory / f"dotfiles-layout-picker-{tag}.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return 0
        try:
            desktop, active, windows = snapshot()
        except RuntimeError as error:
            notify(str(error))
            return 1
        if len(windows) < 2:
            notify("Open two windows on this workspace to arrange a layout.")
            return 0
        history = LayoutHistory(directory / f"dotfiles-layout-picker-{tag}.json", desktop)
        picker = Picker(area, desktop, active, windows, history)
        picker.connect("destroy", Gtk.main_quit)
        picker.place_popup()
        Gtk.main()
    return 0


if __name__ == "__main__":
    sys.exit(main(tuple(map(int, sys.argv[1].split()))))
