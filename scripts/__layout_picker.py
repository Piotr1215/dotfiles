#!/usr/bin/env python3
"""Arrange the desktop as app letters are typed into one GTK preview."""

import fcntl
import hashlib
import os
import subprocess
import sys
import time
from pathlib import Path

import gi

gi.require_version("Gtk", "3.0")
gi.require_version("Gdk", "3.0")
from gi.repository import Gdk, Gio, GLib, Gtk, Pango

from __layout_picker_apps import APPS, app_key, launch_app
from __layout_picker_live import LiveLayout
from __layout_picker_model import Selection, floating_frame, frames
from __layout_picker_x11 import snapshot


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
"""

LAUNCH_TIMEOUT = 30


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
    def __init__(self, area, desktop, active_xid, windows):
        super().__init__(title="Layout Picker", decorated=False, resizable=False)
        self.area, self.desktop = area, desktop
        self.active_xid = active_xid
        self.selection = Selection()
        self.history = []
        self.live = LiveLayout(desktop)
        self.windows = windows
        self.pin_next = False
        self.pending = {}
        self.poll_source = 0
        self.last_placements = []
        self.last_floating = []
        self.kept = False
        self.keep_time = 0
        self.chips = {}
        self.keyboard_seat = None
        self.grab_source = 0
        self.grab_attempts = 0

        style = Gtk.CssProvider()
        style.load_from_data(CSS)
        Gtk.StyleContext.add_provider_for_screen(self.get_screen(), style, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)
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
            chip.add(line)
            key_row.add(chip)
            self.chips[key] = chip
        contents.pack_start(key_row, False, False, 0)

        self.floating_status = label("", "muted")
        self.floating_status.set_no_show_all(True)
        contents.pack_start(self.floating_status, False, False, 0)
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
        grid_indices = self.selection.grid_indices()
        grid = [choices[index] for index in grid_indices]
        pinned = [(index, choice) for index, choice in enumerate(choices) if choice.pinned]
        divider = self.selection.grid_divider()
        for child in self.preview.get_children():
            self.preview.remove(child)
        width, height = self.preview_size
        geometry = ()
        fit_error = None
        highlighted = self.selection.highlighted_index()
        if grid:
            try:
                geometry = frames(self.area, [choice.window for choice in grid], divider)
            except ValueError as error:
                fit_error = str(error)
            visual = geometry or frames(self.area, [None] * len(grid), divider)
            slots = {index: slot for slot, index in enumerate(self.selection.clockwise_indices(), 1)}
            x, y, area_width, area_height = self.area
            for index, choice, rect in zip(grid_indices, grid, visual):
                rx, ry, rw, rh = rect
                left, top = (rx - x) * width // area_width, (ry - y) * height // area_height
                right = (rx + rw - x) * width // area_width
                bottom = (ry + rh - y) * height // area_height
                tile = self.tile(choice, slots[index], index == highlighted,
                                 max(1, right - left - 6), max(1, bottom - top - 6))
                self.preview.put(tile, left + 3, top + 3)
        else:
            hint = label("Type app letters to arrange windows" if not pinned else "", "muted")
            hint.set_size_request(width, height)
            self.preview.put(hint, 0, 0)
        self.preview.show_all()
        pinned_labels = []
        for index, choice in pinned:
            text = GLib.markup_escape_text(f"^{choice.key}  {APPS[choice.key].name}")
            pinned_labels.append(f"<b>{text}</b>" if index == highlighted else text)
        self.floating_status.set_markup("  ·  ".join(pinned_labels))
        self.floating_status.set_visible(bool(pinned))

        groups = self.groups()
        selected = {choice.key for choice in choices}
        for key, chip in self.chips.items():
            style = chip.get_style_context()
            (style.add_class if key in selected else style.remove_class)("selected")
            (style.remove_class if key in groups else style.add_class)("closed")
        self.help.set_text(
            "Shift+letter selects   ·   | divides   ·   ^ pins highlighted   ·   Tab swaps   ·   Enter / Esc keeps\n"
            "Ctrl+Z undoes   ·   Ctrl+C clears   ·   Ctrl+number removes a tile"
        )
        try:
            if fit_error:
                self.message(fit_error, error=True)
            else:
                pending = [choice for choice in choices if choice.window is None]
                placements = self.last_placements if any(choice.window is None for choice in grid) else [
                    (choice.window.xid, *rect) for choice, rect in zip(grid, geometry)
                ]
                floating = [(choice.window.xid, *floating_frame(self.area, choice.window))
                            for _, choice in pinned if choice.window is not None]
                # An unresolved grid entry can retain the old layout, including
                # an XID that has just been moved out of that grid.
                float_ids = {xid for xid, *_ in floating}
                placements = [placement for placement in placements if placement[0] not in float_ids]
                self.apply_preview(placements, floating)
                if pending:
                    names = ", ".join(APPS[choice.key].name for choice in pending)
                    self.message(f"Opening {names}…")
                elif self.selection.target is None:
                    self.message("")
                else:
                    key = choices[self.selection.target].key
                    self.message(f"{APPS[key].name} selected   ·   ^ toggles pin   ·   | moves left")
        except (ValueError, RuntimeError) as error:
            self.message(str(error), error=True)

    def apply_preview(self, placements, floating):
        if placements != self.last_placements or floating != self.last_floating:
            try:
                self.live.update(placements, floating)
            finally:
                # TileHelper raises each target, but key events still belong
                # to this popup. Return visual focus to it after the batch.
                self.present()
            self.last_placements = placements
            self.last_floating = floating

    def checkpoint(self):
        return self.selection.checkpoint(), self.pin_next

    def remember(self, before):
        if before != self.checkpoint():
            self.history.append(before)

    def select_chip(self, key):
        self.kept = False
        before = self.checkpoint()
        self.select(key)
        self.remember(before)

    def select(self, key):
        if self.selection.target is not None:
            if self.selection.swap_target(key):
                self.refresh()
            else:
                self.message(f"No other {APPS[key].name} tile to swap with.", error=True)
            return
        pinned, self.pin_next = self.pin_next, False
        try:
            choice = self.selection.toggle(key, self.groups().get(key, ()), pinned=pinned)
        except ValueError as error:
            self.message(str(error), error=True)
            return
        if choice is None:
            if not any(choice.key == key and choice.window is None for choice in self.selection.choices):
                self.pending.pop(key, None)
            self.refresh()
            return
        if choice.window is None:
            try:
                launch_app(key)
            except RuntimeError as error:
                self.selection.remove(len(self.selection.choices) - 1)
                self.message(str(error), error=True)
                return
            self.pending[key] = time.monotonic() + LAUNCH_TIMEOUT
            if not self.poll_source:
                self.poll_source = GLib.timeout_add(200, self.poll_launches)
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
                for index in reversed(range(len(self.selection.choices))):
                    choice = self.selection.choices[index]
                    if choice.key in expired and choice.window is None:
                        self.selection.remove(index)
            finished = waiting != set(self.pending) or bool(expired)
            self.pending = {key: deadline for key, deadline in self.pending.items()
                            if key in waiting and key not in expired}
        if finished:
            self.present()
            self.refresh()
        if expired:
            self.kept = False
            self.message("No window opened for " + ", ".join(APPS[key].name for key in expired),
                         error=True)
        if not self.pending:
            self.poll_source = 0
            if self.kept:
                self.hide()
                self.destroy()
            return GLib.SOURCE_REMOVE
        return GLib.SOURCE_CONTINUE

    def on_control(self, key):
        if key == "z":
            if not self.history:
                return True
            previous, self.pin_next = self.history.pop()
            self.selection.restore(previous)
            self.selection.resolve(self.groups())
        elif key == "c":
            before = self.checkpoint()
            self.selection = Selection()
            self.pin_next = False
            self.remember(before)
        elif (digit := key.removeprefix("kp_")) in ("1", "2", "3", "4"):
            slot = int(digit) - 1
            indices = self.selection.clockwise_indices()
            if slot >= len(indices):
                return True
            before = self.checkpoint()
            self.selection.remove(indices[slot])
            self.remember(before)
        else:
            return False
        self.kept = False
        deadline = time.monotonic() + LAUNCH_TIMEOUT
        self.pending = {choice.key: self.pending.get(choice.key, deadline)
                        for choice in self.selection.choices if choice.window is None}
        if self.pending and not self.poll_source:
            self.poll_source = GLib.timeout_add(200, self.poll_launches)
        elif not self.pending and self.poll_source:
            GLib.source_remove(self.poll_source)
            self.poll_source = 0
        self.refresh()
        return True

    def on_key(self, _widget, event):
        if event.state & (Gdk.ModifierType.MOD1_MASK | Gdk.ModifierType.SUPER_MASK):
            return False
        key = (Gdk.keyval_name(event.keyval) or "").lower()
        if event.state & Gdk.ModifierType.CONTROL_MASK:
            return self.on_control(key)
        before = self.checkpoint()
        if key in ("return", "kp_enter", "escape"):
            waiting = self.pending and not self.kept
            self.kept = True
            self.keep_time = event.time
            if not waiting:
                self.hide()
                self.destroy()
            return True
        elif key == "backspace":
            if self.pin_next:
                self.pin_next = False
            elif (removed := self.selection.backspace()) and removed.window is None:
                self.pending.pop(removed.key, None)
            self.refresh()
        elif key == "bar":
            try:
                self.selection.divide()
            except ValueError as error:
                self.message(str(error), error=True)
            else:
                self.refresh()
                if self.selection.grid_divider() == len(self.selection.grid_indices()):
                    self.message("Type the apps for the right side")
        elif key in ("asciicircum", "dead_circumflex"):
            highlighted = self.selection.highlighted_index()
            if highlighted is None:
                self.pin_next = not self.pin_next
                self.message("Float and pin the next window" if self.pin_next else "")
            else:
                try:
                    self.selection.toggle_pin(highlighted)
                except ValueError as error:
                    self.message(str(error), error=True)
                else:
                    self.refresh()
        elif key == "tab":
            if self.selection.cycle(self.groups()):
                self.refresh()
        elif key in APPS:
            if event.state & Gdk.ModifierType.SHIFT_MASK:
                self.pin_next = False
                if self.selection.select_target(key):
                    self.refresh()
                else:
                    self.message(f"No {APPS[key].name} tile to select.", error=True)
            else:
                self.select(key)
        else:
            return False
        self.kept = False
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
            selected = [xid for xid, *_ in (*self.last_placements, *self.last_floating)]
            focus = self.active_xid if self.active_xid in selected else next(iter(selected), None)
            self.live.finish(keep=self.kept, focus=focus, timestamp=self.keep_time)
        except RuntimeError as error:
            print(str(error), file=sys.stderr)
        finally:
            Gtk.main_quit()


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
            desktop, active_xid, windows = snapshot()
            picker = Picker(area, desktop, active_xid, windows)
        except RuntimeError as error:
            print(str(error), file=sys.stderr)
            subprocess.run(["notify-send", "Layout Picker", str(error)], check=False)
            return 1
        picker.place_popup()
        Gtk.main()
    return 0


if __name__ == "__main__":
    sys.exit(main(tuple(map(int, sys.argv[1].split()))))
