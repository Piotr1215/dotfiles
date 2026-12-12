#!/usr/bin/env python3
"""Arrange the desktop as app letters are typed into one GTK preview."""

import fcntl
import hashlib
import os
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from functools import lru_cache
from pathlib import Path

from __layout_picker_x11 import snapshot

if __name__ == "__main__":
    # Window discovery only reads X11 state and can finish during GTK startup.
    startup = ThreadPoolExecutor(max_workers=1)
    initial_inventory = startup.submit(snapshot)
    startup.shutdown(wait=False)

import gi

gi.require_version("Gtk", "3.0")
gi.require_version("Gdk", "3.0")
from gi.repository import Gdk, Gio, GLib, Gtk, Pango

from __layout_picker_apps import APPS, app_key, launch_app
from __layout_picker_live import LiveLayout
from __layout_picker_model import Selection, frames
from __layout_picker_recall import load_layout, save_layout


CSS = b"""
.picker { background: #232630; color: #f0f1f5; border: 1px solid #495268; }
.picker label { color: #f0f1f5; }
.picker .preview { background: #171a22; border-radius: 9px; }
.picker .tile { background: #2e3544; border: 1px solid #505e75; border-radius: 7px; }
.picker .tile.last { background: #35485a; border-color: #85d0e7; }
.picker .slot { background: #232630; border-radius: 4px; padding: 2px 6px; }
.picker .key { font-family: monospace; font-weight: bold; color: #a4dced; }
.picker .app-name { font-weight: bold; font-size: 1.12em; }
.picker .muted { color: #b6becd; }
.picker .status { color: #a4dced; }
.picker .error { color: #ffafb6; }
.picker .app-key { background: transparent; background-image: none; box-shadow: none;
                   text-shadow: none; border: 1px solid transparent; border-radius: 5px;
                   padding: 3px 7px; min-height: 0; min-width: 0; }
.picker .app-key:hover, .picker .app-key:focus { border-color: #85d0e7; }
.picker .app-key.selected { background: #35485a; }
.picker .app-key.closed label:not(.key) { color: #a4acbd; }
.picker .count { color: #b6becd; font-size: 0.85em; }
"""

LAUNCH_TIMEOUT = 30
TILE_DIRECTIONS = {"h": (0, -1), "j": (1, 1), "k": (1, -1), "l": (0, 1)}
ARROW_KEYS = {"left": "h", "down": "j", "up": "k", "right": "l"}
TILE_NUMBERS = ("1", "2", "3", "4")
IDLE_TIMEOUT = 600
BUS_PATH = "/org/dotfiles/LayoutPicker"
BUS_INTERFACE = Gio.DBusNodeInfo.new_for_xml("""
<node><interface name="org.dotfiles.LayoutPicker">
  <method name="Open">
    <arg type="i" direction="in"/><arg type="i" direction="in"/>
    <arg type="i" direction="in"/><arg type="i" direction="in"/>
    <arg type="b" direction="out"/>
  </method>
</interface></node>
""").interfaces[0]


def label(text="", *classes):
    widget = Gtk.Label(label=text)
    for css_class in classes:
        widget.get_style_context().add_class(css_class)
    return widget


def icon(key, size):
    name = APPS[key].icon or "application-x-executable"
    theme = Gtk.IconTheme.get_default()
    if not theme.has_icon(name):
        name = "application-x-executable"
    widget = Gtk.Image.new_from_gicon(Gio.ThemedIcon.new(name), Gtk.IconSize.DIALOG)
    widget.set_pixel_size(size)
    return widget


class Picker(Gtk.Window):
    def __init__(self, area, desktop, active_xid, windows, on_close=Gtk.main_quit, recall_path=None):
        super().__init__(title="Layout Picker", decorated=False, resizable=False)
        self.area, self.desktop = area, desktop
        self.active_xid = active_xid
        self.on_close = on_close
        self.recall_path = recall_path
        self.recalled = False
        self.selection = Selection()
        self.history = []
        self.live = LiveLayout(desktop)
        self.windows = windows
        self.pending = {}
        self.poll_source = 0
        self.last_placements = []
        self.kept = False
        self.keep_time = 0
        self.keep_after_launch = False
        self.chips = {}
        self.window_counts = {}
        self.keyboard_seat = None
        self.grab_source = 0
        self.grab_attempts = 0
        if recall_path is not None:
            recalled = load_layout(recall_path, self.live, area, windows, active_xid)
            if recalled is not None:
                self.selection, self.last_placements = recalled
                self.recalled = True

        install_css(self.get_screen())
        self.get_style_context().add_class("picker")
        self.set_keep_above(True)
        self.set_skip_taskbar_hint(True)
        self.set_skip_pager_hint(True)
        self.set_type_hint(Gdk.WindowTypeHint.DIALOG)
        self.connect("key-press-event", self.on_key)
        self.connect("grab-broken-event", self.on_grab_broken)
        self.connect("destroy", self.on_destroy)

        self.realize()
        self.scale = self.get_scale_factor()
        available_width = area[2] // self.scale
        available_height = area[3] // self.scale
        width = min(1020, max(360, available_width * 71 // 100))
        height = min(500, max(220, available_height * 49 // 100))
        self.preview_size = (width, height)
        contents = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12, margin=16)
        self.add(contents)
        self.preview = Gtk.Fixed(halign=Gtk.Align.CENTER)
        self.preview.get_style_context().add_class("preview")
        self.preview.set_size_request(width, height)
        contents.pack_start(self.preview, True, True, 0)

        key_row = Gtk.FlowBox(selection_mode=Gtk.SelectionMode.NONE, column_spacing=3,
                              row_spacing=3, max_children_per_line=len(APPS), valign=Gtk.Align.START)
        for key, app in APPS.items():
            chip = Gtk.Button(can_focus=False)
            chip.get_style_context().add_class("app-key")
            chip.connect("clicked", lambda _button, app_key=key: self.select_chip(app_key))
            line = Gtk.Box(spacing=5)
            line.pack_start(label(key, "key"), False, False, 0)
            line.pack_start(label(app.name), False, False, 0)
            count = label("0", "count")
            line.pack_start(count, False, False, 0)
            self.window_counts[key] = count
            chip.add(line)
            key_row.add(chip)
            self.chips[key] = chip
        contents.pack_start(key_row, False, False, 0)

        self.status = label("", "status")
        self.status.set_ellipsize(Pango.EllipsizeMode.END)
        contents.pack_start(self.status, False, False, 0)
        self.help = label("", "muted")
        contents.pack_start(self.help, False, False, 0)
        self.refresh()

    def place_popup(self):
        self.get_child().show_all()
        _, size = self.get_child().get_preferred_size()
        x, y, width, height = self.area
        self.move((x + width // 2) // self.scale - size.width // 2,
                  (y + height // 2) // self.scale - size.height // 2)
        self.present()
        if self.grab_keyboard():
            self.grab_source = GLib.timeout_add(30, self.grab_keyboard)

    def grab_keyboard(self):
        seat = self.get_display().get_default_seat()
        result = seat.grab(self.get_window(), Gdk.SeatCapabilities.KEYBOARD, False)
        if result == Gdk.GrabStatus.SUCCESS:
            self.keyboard_seat = seat
            self.grab_source = 0
            return GLib.SOURCE_REMOVE
        self.grab_attempts += 1
        if self.grab_attempts < 12:
            return GLib.SOURCE_CONTINUE
        self.grab_source = 0
        self.destroy()
        subprocess.run(["notify-send", "Layout Picker", "Keyboard is busy. Open the picker again."],
                       check=False)
        return GLib.SOURCE_REMOVE

    def on_grab_broken(self, _widget, event):
        if event.keyboard and self.keyboard_seat is not None:
            self.keyboard_seat = None
            self.grab_attempts = 0
            if not self.grab_source:
                self.grab_source = GLib.timeout_add(30, self.grab_keyboard)
        return False

    def groups(self):
        groups = {}
        for window in self.windows:
            if key := app_key(window):
                groups.setdefault(key, []).append(window)
        return groups

    def tile(self, choice, slot, last, width, height):
        tile = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=3)
        tile.set_size_request(width, height)
        image = icon(choice.key, 22)
        tile.pack_start(image, True, True, 0)
        name = APPS[choice.key].name
        heading = label(f"{choice.key}  {name}", "app-name")
        tile.pack_start(heading, False, False, 0)
        title = label(choice.window.title if choice.window else "Opening…", "muted")
        title.set_ellipsize(Pango.EllipsizeMode.END)
        title.set_max_width_chars(29)
        title.set_margin_bottom(6)
        tile.pack_start(title, False, False, 0)
        style = tile.get_style_context()
        style.add_class("tile")
        if last:
            style.add_class("last")
        numbered_tile = Gtk.Overlay()
        numbered_tile.add(tile)
        badge = label(str(slot), "slot")
        badge.set_halign(Gtk.Align.START)
        badge.set_valign(Gtk.Align.START)
        badge.set_margin_start(7)
        badge.set_margin_top(7)
        numbered_tile.add_overlay(badge)
        return numbered_tile

    def message(self, message, error=False):
        style = self.status.get_style_context()
        (style.add_class if error else style.remove_class)("error")
        self.status.set_text(message)

    def refresh(self):
        choices = self.selection.choices
        count = len(choices)
        for child in self.preview.get_children():
            self.preview.remove(child)
        width, height = self.preview_size
        geometry = ()
        self.tile_frames = ()
        fit_error = None
        highlighted = self.selection.highlighted_index()
        if count:
            try:
                geometry = frames(self.area, [choice.window for choice in choices], self.selection.divider)
            except ValueError as error:
                fit_error = str(error)
            self.tile_frames = geometry or frames(self.area, [None] * count, self.selection.divider)
            slots = {index: slot for slot, index in enumerate(self.selection.clockwise_indices(), 1)}
            x, y, area_width, area_height = self.area
            for index, (choice, rect) in enumerate(zip(choices, self.tile_frames)):
                rx, ry, rw, rh = rect
                left, top = (rx - x) * width // area_width, (ry - y) * height // area_height
                right = (rx + rw - x) * width // area_width
                bottom = (ry + rh - y) * height // area_height
                tile = self.tile(choice, slots[index], index == highlighted,
                                 max(1, right - left - 6), max(1, bottom - top - 6))
                self.preview.put(tile, left + 3, top + 3)
        else:
            hint = label("Type app letters to arrange windows", "muted")
            hint.set_size_request(width, height)
            self.preview.put(hint, 0, 0)
        self.preview.show_all()

        groups = self.groups()
        selected = {choice.key for choice in choices}
        for key, chip in self.chips.items():
            self.window_counts[key].set_text(str(len(groups.get(key, ()))))
            style = chip.get_style_context()
            (style.add_class if key in selected else style.remove_class)("selected")
            (style.remove_class if key in groups else style.add_class)("closed")
        self.help.set_text(
            "Arrows / Ctrl+HJKL selects   ·   Number swaps   ·   | divides   ·   Tab swaps   ·   Enter / Esc keeps\n"
            "Shift+letter replaces   ·   Ctrl+Z undoes   ·   Ctrl+C clears   ·   Ctrl+number removes a tile"
        )
        try:
            if count == 0:
                self.apply_preview([])
                self.message("")
            elif any(choice.window is None for choice in choices):
                names = ", ".join(APPS[choice.key].name for choice in choices if choice.window is None)
                self.message(f"Opening {names}…")
            elif fit_error:
                self.message(fit_error, error=True)
            else:
                windows = [choice.window for choice in choices]
                self.apply_preview([(window.xid, *rect) for window, rect in zip(windows, geometry)])
                if self.selection.target is None:
                    self.message("")
                else:
                    key = choices[self.selection.target].key
                    self.message(f"{APPS[key].name} selected   ·   Number swaps   ·   | moves left")
        except (ValueError, RuntimeError) as error:
            self.message(str(error), error=True)

    def apply_preview(self, placements):
        if placements != self.last_placements:
            try:
                self.live.update(placements)
            finally:
                # TileHelper raises each target, but key events still belong
                # to this popup. Return visual focus to it after the batch.
                self.present()
            self.last_placements = placements

    def remember(self, before):
        if before != self.selection.checkpoint():
            self.history.append(before)

    def select_chip(self, key):
        before = self.selection.checkpoint()
        self.select(key)
        self.remember(before)

    def wait_for_app(self, key):
        launch_app(key)
        self.pending[key] = time.monotonic() + LAUNCH_TIMEOUT
        if not self.poll_source:
            self.poll_source = GLib.timeout_add(200, self.poll_launches)

    def replace_window(self, key):
        before = self.selection.checkpoint()
        try:
            choice = self.selection.replace_highlighted(key, self.groups().get(key, ()))
            if choice.window is None:
                self.wait_for_app(key)
        except (ValueError, RuntimeError) as error:
            self.selection.restore(before)
            self.message(str(error), error=True)
            return
        self.sync_launches()
        self.refresh()

    def select(self, key):
        if self.recalled:
            self.selection = Selection()
            self.recalled = False
        try:
            choice = self.selection.toggle(key, self.groups().get(key, ()))
        except ValueError as error:
            self.message(str(error), error=True)
            return
        self.selection.target = None
        if choice is None:
            self.pending.pop(key, None)
            self.refresh()
            return
        if choice.window is None:
            try:
                self.wait_for_app(key)
            except RuntimeError as error:
                self.selection.remove(len(self.selection.choices) - 1)
                self.message(str(error), error=True)
                return
        self.refresh()
        if choice.window is None:
            self.message(f"Opening {APPS[key].name}…")

    def poll_launches(self):
        expired = []
        try:
            desktop, _, windows = snapshot()
            if desktop == self.desktop:
                self.windows = windows
                self.selection.resolve(self.groups())
        except RuntimeError:
            pass
        finally:
            waiting = {choice.key for choice in self.selection.choices if choice.window is None}
            expired = [key for key, deadline in self.pending.items()
                       if key in waiting and time.monotonic() >= deadline]
            if expired:
                available = {window.xid for window in self.windows}
                for index in reversed(range(len(self.selection.choices))):
                    choice = self.selection.choices[index]
                    if choice.key in expired and choice.window is None:
                        self.selection.cancel_pending(index, available)
            finished = waiting != set(self.pending) or bool(expired)
            self.pending = {key: deadline for key, deadline in self.pending.items()
                            if key in waiting and key not in expired}
        if finished:
            self.present()
            self.refresh()
        if expired:
            self.keep_after_launch = False
            self.message("No window opened for " + ", ".join(APPS[key].name for key in expired),
                         error=True)
        if not self.pending:
            self.poll_source = 0
            if self.keep_after_launch:
                self.keep_layout()
            return GLib.SOURCE_REMOVE
        return GLib.SOURCE_CONTINUE

    def on_control(self, key):
        if key == "z":
            if not self.history:
                return True
            self.selection.restore(self.history.pop())
            self.selection.resolve(self.groups())
        elif key == "c":
            before = self.selection.checkpoint()
            self.selection = Selection()
            self.remember(before)
        elif key in TILE_NUMBERS:
            index = self.selection.numbered_index(int(key))
            if index is None:
                return True
            before = self.selection.checkpoint()
            self.selection.remove(index)
            self.remember(before)
        else:
            return False
        self.keep_after_launch = False
        self.recalled = False
        self.sync_launches()
        self.refresh()
        return True

    def sync_launches(self):
        deadline = time.monotonic() + LAUNCH_TIMEOUT
        self.pending = {choice.key: self.pending.get(choice.key, deadline)
                        for choice in self.selection.choices if choice.window is None}
        if self.pending and not self.poll_source:
            self.poll_source = GLib.timeout_add(200, self.poll_launches)
        elif not self.pending and self.poll_source:
            GLib.source_remove(self.poll_source)
            self.poll_source = 0

    def keep_layout(self):
        self.kept = True
        self.hide()
        self.destroy()

    def on_key(self, _widget, event):
        if event.state & (Gdk.ModifierType.MOD1_MASK | Gdk.ModifierType.SUPER_MASK):
            return False
        key = (Gdk.keyval_name(event.keyval) or "").lower()
        control = event.state & Gdk.ModifierType.CONTROL_MASK
        direction_key = ARROW_KEYS.get(key, key if control else None)
        if direction_key in TILE_DIRECTIONS:
            self.recalled = False
            if self.selection.move_target(self.tile_frames, *TILE_DIRECTIONS[direction_key]):
                self.refresh()
            return True
        number = key.removeprefix("kp_")
        if number in TILE_NUMBERS:
            key = number
        if control:
            return self.on_control(key)
        before = self.selection.checkpoint()
        if key in ("return", "kp_enter", "escape"):
            self.keep_time = event.time
            if any(choice.previous for choice in self.selection.choices):
                self.keep_after_launch = True
            else:
                self.keep_layout()
            return True
        elif key == "backspace":
            if (removed := self.selection.backspace()) and removed.window is None:
                self.pending.pop(removed.key, None)
            self.refresh()
        elif key == "bar":
            try:
                self.selection.divide()
            except ValueError as error:
                self.message(str(error), error=True)
            else:
                self.refresh()
                if self.selection.divider == len(self.selection.choices):
                    self.message("Type the apps for the right side")
        elif key == "tab":
            if self.selection.cycle(self.groups()):
                self.refresh()
        elif key in TILE_NUMBERS:
            if self.selection.swap_target(int(key)):
                self.refresh()
        elif key in APPS:
            if event.state & Gdk.ModifierType.SHIFT_MASK:
                self.replace_window(key)
            else:
                self.select(key)
        else:
            return False
        self.keep_after_launch = False
        self.recalled = False
        self.remember(before)
        return True

    def on_destroy(self, _widget):
        if self.poll_source:
            GLib.source_remove(self.poll_source)
        if self.grab_source:
            GLib.source_remove(self.grab_source)
        if self.keyboard_seat is not None:
            self.keyboard_seat.ungrab()
            self.keyboard_seat = None
        try:
            selected = [xid for xid, *_ in self.last_placements]
            focus = self.active_xid if self.active_xid in selected else next(iter(selected), None)
            highlighted = self.selection.highlighted_index()
            if highlighted is not None:
                window = self.selection.choices[highlighted].window
                if window and window.xid in selected:
                    focus = window.xid
            self.live.finish(keep=self.kept, focus=focus, timestamp=self.keep_time)
            if self.kept and self.recall_path is not None:
                save_layout(self.recall_path, self.live, self.selection, self.last_placements)
        except RuntimeError as error:
            print(str(error), file=sys.stderr)
        finally:
            self.on_close()


@lru_cache(maxsize=1)
def install_css(screen):
    style = Gtk.CssProvider()
    style.load_from_data(CSS)
    Gtk.StyleContext.add_provider_for_screen(screen, style, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)


def notify_error(error):
    subprocess.run(["notify-send", "Layout Picker", str(error)], check=False)


class PickerSession:
    """Keep GTK initialized between opens, with a new window for every layout."""

    def __init__(self, bus_name):
        self.picker = None
        self.expiry = 0
        self.bus = None
        if bus_name is None:
            return
        self.version = self.source_version()
        try:
            bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
            reply = bus.call_sync(
                "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "RequestName",
                GLib.Variant("(su)", (bus_name, 4)), GLib.VariantType.new("(u)"), Gio.DBusCallFlags.NONE, 1000, None,
            )
            if reply.unpack() == (1,):
                bus.register_object(BUS_PATH, BUS_INTERFACE, self.open_on_bus, None, None)
                self.bus = bus
        except GLib.Error:
            pass

    @staticmethod
    def source_version():
        try:
            directory = Path(__file__).parent
            return tuple((path.name, path.stat().st_mtime_ns) for path in sorted(directory.glob("__layout_picker*")))
        except OSError:
            return None

    def open(self, area, get_inventory=snapshot):
        desktop, active_xid, windows = get_inventory()
        context = (os.environ.get("DISPLAY", ""), desktop, area)
        tag = hashlib.sha256(repr(context).encode()).hexdigest()[:16]
        recall_path = Path(GLib.get_user_runtime_dir()) / f"dotfiles-layout-picker-{tag}.json"
        self.picker = Picker(area, desktop, active_xid, windows, on_close=self.on_close, recall_path=recall_path)
        if self.expiry:
            GLib.source_remove(self.expiry)
            self.expiry = 0
        self.picker.place_popup()

    def open_on_bus(self, _bus, _sender, _path, _interface, _method, parameters, invocation):
        area = parameters.unpack()
        accepted = area[2] > 0 and area[3] > 0
        if accepted and self.picker is None:
            if self.version is None or self.source_version() != self.version:
                invocation.return_value(GLib.Variant("(b)", (False,)))
                Gtk.main_quit()
                return
            try:
                self.open(area)
            except RuntimeError as error:
                notify_error(error)
        invocation.return_value(GLib.Variant("(b)", (accepted,)))

    def on_close(self):
        self.picker = None
        if self.bus is None:
            Gtk.main_quit()
        else:
            self.expiry = GLib.timeout_add_seconds(IDLE_TIMEOUT, self.expire)

    def expire(self):
        Gtk.main_quit()
        return GLib.SOURCE_REMOVE


def main(area, get_inventory=snapshot, bus_name=None):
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
        session = PickerSession(bus_name)
        try:
            session.open(area, get_inventory)
        except RuntimeError as error:
            print(str(error), file=sys.stderr)
            notify_error(error)
            return 1
        Gtk.main()
    return 0


def read_work_area(args):
    try:
        value = Path(args[1]).read_text() if args[0] == "--area-file" else args[0]
        x, y, width, height = map(int, value.split())
    except (OSError, IndexError, ValueError):
        raise RuntimeError("Could not determine the screen work area.") from None
    if width <= 0 or height <= 0:
        raise RuntimeError("Could not determine the screen work area.")
    return x, y, width, height


if __name__ == "__main__":
    args = sys.argv[1:]
    try:
        area = read_work_area(args)
    except RuntimeError as error:
        notify_error(error)
        sys.exit(1)
    bus_name = args[2] if args[0] == "--area-file" and len(args) == 3 else None
    sys.exit(main(area, initial_inventory.result, bus_name))
