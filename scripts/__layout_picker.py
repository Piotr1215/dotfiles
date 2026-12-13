#!/usr/bin/env python3
"""Arrange the desktop as app letters are typed into one GTK preview."""

import fcntl
import hashlib
import os
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from functools import cache, lru_cache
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
gi.require_version("GdkPixbuf", "2.0")
gi.require_version("GdkX11", "3.0")
from gi.repository import Gdk, GdkPixbuf, GdkX11, Gio, GLib, Gtk, Pango

from __layout_picker_apps import APPS, ApplicationKeys, app_definition, desktop_app, launch_app, window_app_key
from __layout_picker_live import LiveLayout
from __layout_picker_model import Selection, frames
from __layout_picker_recall import load_layout, save_layout
from __layout_picker_saved import SavedLayout, default_path, forget, load, name, put_back, remember
from __layout_picker_view import (SHORTCUTS, context_hints, distinct_details, every_hint_set,
                                  strip_text,
                                  strip_tokens, window_detail)
from __layout_picker_x11 import tile_xid


CSS = b"""
.picker { background: #1c1f27; color: #eef0f4; border: 1px solid #3a4253; }
.picker label { color: #eef0f4; }
.picker .preview { background: #13161c; border: 1px solid #272d38; border-radius: 10px; }
.picker .muted { color: #9aa3b4; }
.picker .heading { color: #c6ccd8; font-size: 1.05em; }
.picker .status { color: #a4dced; }
.picker .error { color: #ffafb6; }

.picker .keycap { font-family: monospace; font-weight: bold; color: #e6f3f8;
                  background: #2a303d; border: 1px solid #4b566c; border-bottom-width: 2px;
                  border-radius: 5px; padding: 0 6px; min-width: 9px; }
.picker .keycap.wide { font-family: sans-serif; font-size: 0.9em; padding: 0 6px; }

.picker .tile { background: #242a35; border: 1px solid #39424f; border-radius: 9px; }
.picker .tile.selected { background: #263646; border-color: #85d0e7;
                         box-shadow: inset 0 0 0 1px #85d0e7; }
.picker .tile.pending { border-style: dashed; background: #1d222b; }
.picker .tile-primary { font-weight: bold; font-size: 1.15em; }
.picker .tile-secondary { color: #9aa3b4; font-size: 0.92em; }
.picker .badge { font-weight: bold; font-size: 1.3em; color: #c3cad8; background: #1a1e26;
                 border: 1px solid #4b566c; border-radius: 7px; padding: 0 8px; min-width: 12px; }
.picker .badge.selected { background: #85d0e7; border-color: #85d0e7; color: #10141b; }

.picker button { background: transparent; background-image: none; box-shadow: none;
                 text-shadow: none; border: 1px solid transparent; min-height: 0; min-width: 0; }
.picker .app-card { background: #1f242e; border-color: #2f3746; border-radius: 10px;
                    padding: 14px 10px 10px 10px; }
.picker .app-card:hover { border-color: #85d0e7; }
.picker .app-card .name { color: #dfe3ea; }
.picker .count { color: #cfe9f3; background: #2c3a4c; border-radius: 9px; padding: 0 6px;
                 font-size: 0.85em; }
.picker .count.closed { color: #8f99ac; background: transparent; font-size: 1em; }
.picker .app-key { border-radius: 6px; padding: 3px 6px; }
.picker .app-key .name { font-size: 0.95em; }
.picker .app-key:hover { border-color: #85d0e7; }
.picker .app-key.closed .name { color: #8e97a9; }
.picker .app-key.in-layout { background: #222936; box-shadow: inset 0 -2px 0 0 #4f93a8; }
.picker .monogram { font-weight: bold; color: #10141b; border-radius: 10px; }
.picker .monogram.hue-0 { background: #85d0e7; }
.picker .monogram.hue-1 { background: #c3a6ff; }
.picker .monogram.hue-2 { background: #ffb38a; }
.picker .monogram.hue-3 { background: #9ee6a8; }
.picker .monogram.hue-4 { background: #ff9fb2; }
.picker .monogram.hue-5 { background: #f5d37a; }
.picker .saved-layout { border-color: #2f3746; border-radius: 6px; padding: 3px 9px; }
.picker .saved-layout:hover { border-color: #85d0e7; }

.picker .strip-key { font-family: monospace; font-weight: bold; color: #dfe3ea;
                     background: #262c38; border: 1px solid #4b566c; border-radius: 5px;
                     padding: 0 6px; }
.picker .strip-key.selected { background: #85d0e7; border-color: #85d0e7; color: #10141b; }
.picker .strip-key.pending { border-style: dashed; color: #8e97a9; }
.picker .strip-sep { color: #6b7488; font-weight: bold; }

.picker .hint { color: #aab2c2; }
.picker .fixed-hint { color: #dfe3ea; }
.picker .help-panel { background: #13161c; border: 1px solid #3a4253;
                      border-radius: 10px; padding: 18px 22px; }
.picker entry { background: #13161c; color: #eef0f4; border: 1px solid #85d0e7;
                border-radius: 6px; padding: 2px 8px; }
"""

LAUNCH_TIMEOUT = 30
ANIMATION_SECONDS = 0.12
OUTLINE_MS = 450
LAUNCH_SYMBOL = "↗"
SETTLE_SECONDS = 2.5
SETTLE_MS = 250
MONOGRAM_HUES = 6
TILE_DIRECTIONS = {"h": (0, -1), "j": (1, 1), "k": (1, -1), "l": (0, 1)}
ARROW_KEYS = {"left": "h", "down": "j", "up": "k", "right": "l"}
TILE_NUMBERS = ("1", "2", "3", "4")
MODIFIER_KEYS = {"shift_l", "shift_r", "control_l", "control_r", "alt_l", "alt_r", "meta_l",
                 "meta_r", "super_l", "super_r", "hyper_l", "hyper_r", "caps_lock",
                 "iso_level3_shift", "iso_level5_shift"}
SCREEN_MARGIN = 16
SAVED_COLUMNS = 3
SAVED_NUMBERS = tuple("123456789")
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


def keycap(text):
    return label(text, "keycap", *(("wide",) if len(text) > 1 else ()))


def hint(key, text, *classes):
    """A keycap followed by what the key does."""
    box = Gtk.Box(spacing=6, valign=Gtk.Align.CENTER, halign=Gtk.Align.CENTER)
    box.pack_start(keycap(key), False, False, 0)
    box.pack_start(label(text, "hint", *classes), False, False, 0)
    return box


@cache
def icon_candidates(key):
    """The app's configured icon, then its desktop entry's: Slack's Flatpak names com.slack.Slack."""
    app = app_definition(key)
    icons = [Gio.ThemedIcon.new(app.icon)] if app.icon else []
    entry = desktop_app(app.desktop_id) if app.desktop_id else None
    if entry is not None and entry.get_icon() is not None:
        icons.append(entry.get_icon())
    return tuple(icons)


def monogram(key, size):
    """A colored letter tile, so an app without any icon still looks like itself."""
    color = list(APPS).index(key) if key in APPS else sum(map(ord, key))
    hue = color % MONOGRAM_HUES
    tile = label(app_definition(key).name[:1].upper(), "monogram", f"hue-{hue}")
    tile.set_size_request(size, size)
    tile.set_halign(Gtk.Align.CENTER)
    tile.set_valign(Gtk.Align.CENTER)
    attributes = Pango.AttrList()
    attributes.insert(Pango.attr_size_new_absolute(int(size * 0.5 * Pango.SCALE)))
    tile.set_attributes(attributes)
    return tile


def drifted(geometry, target):
    """True when a window sits somewhere else, not just inside its shadow."""
    x, y, width, height = geometry
    tx, ty, twidth, theight = target
    shift = max(abs(2 * x + width - 2 * tx - twidth), abs(2 * y + height - 2 * ty - theight)) / 2
    resize = max(abs(width - twidth) / max(1, twidth), abs(height - theight) / max(1, theight))
    return shift > 48 or resize > 0.2


class Settler:
    """Place freshly launched windows again when they move right after appearing.

    The picker sees a new window as soon as it is listed, before Mutter first
    shows it; that first show, or the app sizing itself, can undo the tile.
    Each new window gets a short watch, which outlives the picker when the
    layout is kept.
    """

    def __init__(self, live):
        self.live = live
        self.fresh = {}
        self.targets = {}
        self.focus = None
        self.after = None
        self.source = 0

    def watch(self, xids):
        deadline = time.monotonic() + SETTLE_SECONDS
        for xid in xids:
            self.fresh[xid] = deadline
        if self.fresh and not self.source:
            self.source = GLib.timeout_add(SETTLE_MS, self.step)

    def place(self, placements, focus=None, after=None):
        self.targets = {xid: tuple(rect) for xid, *rect in placements}
        self.focus, self.after = focus, after

    def step(self):
        now = time.monotonic()
        self.fresh = {xid: deadline for xid, deadline in self.fresh.items() if deadline > now}
        moved = False
        for xid in list(self.fresh):
            target = self.targets.get(xid)
            if target is None:
                continue
            try:
                geometry = self.live.geometry(xid)
                if geometry is None:
                    del self.fresh[xid]
                elif drifted(geometry, target):
                    tile_xid(xid, *target)
                    moved = True
            except RuntimeError:
                self.fresh.pop(xid, None)
        if moved:
            # TileHelper activates what it places; hand focus back.
            if self.focus in self.targets:
                try:
                    tile_xid(self.focus, *self.targets[self.focus])
                except RuntimeError:
                    pass
            if self.after is not None:
                self.after()
        if self.fresh:
            return GLib.SOURCE_CONTINUE
        self.source = 0
        return GLib.SOURCE_REMOVE

    def stop(self):
        if self.source:
            GLib.source_remove(self.source)
            self.source = 0
        self.fresh.clear()


def natural_width(widget):
    widget.show_all()
    return widget.get_preferred_width()[1]


def tile_room(width, height):
    """Characters a tile's text lines get, and whether the tile drops its icon."""
    compact = height < 76 or width < 150
    return max(6, (width - (28 if compact else 76)) // 9), compact


def server_time(gdk_window):
    try:
        return GdkX11.x11_get_server_time(gdk_window)
    except (TypeError, AttributeError):
        return 0


@dataclass(frozen=True)
class Forgotten:
    """An undo step that puts a forgotten saved layout back in its place."""
    index: int
    layout: SavedLayout


def copied(selection):
    copy = Selection()
    copy.restore(selection.checkpoint())
    return copy


def count_text(count):
    return str(count) if count else LAUNCH_SYMBOL


def clear(container):
    for child in container.get_children():
        container.remove(child)


def subtract(rect, hole):
    """Parts of rect outside hole, as up to four (x, y, width, height) pieces."""
    x, y, width, height = rect
    hx, hy, hw, hh = hole
    left, top = max(x, hx), max(y, hy)
    right, bottom = min(x + width, hx + hw), min(y + height, hy + hh)
    if left >= right or top >= bottom:
        return [rect]
    pieces = [(x, y, width, top - y), (x, bottom, width, y + height - bottom),
              (x, top, left - x, bottom - top), (right, top, x + width - right, bottom - top)]
    return [piece for piece in pieces if piece[2] > 0 and piece[3] > 0]


def paint_accent(_widget, context):
    context.set_source_rgb(0x85 / 255, 0xd0 / 255, 0xe7 / 255)
    context.paint()
    return True


class Outline:
    """Briefly frame a desktop window without taking focus from the picker."""

    THICKNESS = 4

    def __init__(self):
        self.edges = []
        self.source = 0

    def edge(self, number):
        while len(self.edges) <= number:
            # Override-redirect popups never take focus. They paint the accent
            # themselves, so no theme or compositor decides their color.
            edge = Gtk.Window(type=Gtk.WindowType.POPUP)
            edge.set_accept_focus(False)
            edge.set_app_paintable(True)
            edge.connect("draw", paint_accent)
            self.edges.append(edge)
        return self.edges[number]

    def flash(self, rect, scale, hole=None):
        x, y, width, height = (value // scale for value in rect)
        thickness = min(self.THICKNESS, width, height)
        sides = ((x, y, width, thickness), (x, y + height - thickness, width, thickness),
                 (x, y, thickness, height), (x + width - thickness, y, thickness, height))
        # Popups stack above the picker; skip the parts it covers.
        pieces = [piece for side in sides for piece in (subtract(side, hole) if hole else [side])]
        for number, (left, top, edge_width, edge_height) in enumerate(pieces):
            edge = self.edge(number)
            edge.set_size_request(edge_width, edge_height)
            edge.resize(edge_width, edge_height)
            edge.move(left, top)
            edge.show()
        for edge in self.edges[len(pieces):]:
            edge.hide()
        if self.source:
            GLib.source_remove(self.source)
        self.source = GLib.timeout_add(OUTLINE_MS, self.hide)

    def hide(self):
        self.source = 0
        for edge in self.edges:
            edge.hide()
        return GLib.SOURCE_REMOVE

    def cancel(self):
        if self.source:
            GLib.source_remove(self.source)
        self.hide()

    def destroy(self):
        if self.source:
            GLib.source_remove(self.source)
            self.source = 0
        for edge in self.edges:
            edge.destroy()


class Picker(Gtk.Window):
    def __init__(self, area, desktop, active_xid, windows, on_close=Gtk.main_quit, recall_path=None,
                 saved_path=None, settler=None, app_keys=None):
        super().__init__(title="Layout Picker", decorated=False, resizable=False)
        self.area, self.desktop = area, desktop
        self.active_xid = active_xid
        self.on_close = on_close
        self.recall_path = recall_path
        self.saved_path = saved_path
        self.saved = load(saved_path) if saved_path is not None else []
        self.recalled = False
        # The layout last placed on the desktop, which recall and recents keep;
        # an arrangement that does not fit never replaces it.
        self.placed = Selection()
        self.selection = Selection()
        self.history = []
        self.live = LiveLayout(desktop)
        self.windows = windows
        self.app_keys = app_keys if app_keys is not None else ApplicationKeys()
        self.app_keys.update(self.groups())
        self.pending = {}
        self.poll_source = 0
        self.last_placements = []
        self.kept = False
        self.keep_time = 0
        self.background = False
        self.rescan_source = 0
        self.chips = {}
        self.window_counts = {}
        self.extra_chip_keys = ()
        self.keyboard_seat = None
        self.grab_source = 0
        self.grab_attempts = 0
        self.tile_frames = ()
        self.tile_rects = {}
        self.animation = {}
        self.animation_start = 0
        self.animation_source = 0
        self.placed_size = None
        self.naming = False
        self.outline = Outline()
        # The previous picker's settler may still watch a window it launched;
        # this picker takes it over, so a newer layout replaces its targets
        # instead of fighting them.
        self.settler = settler if settler is not None else Settler(self.live)
        self.settler.live = self.live
        self.watch_handlers = self.live.watch(self.on_windows_changed)
        if recall_path is not None:
            recalled = load_layout(recall_path, self.live, area, windows, active_xid)
            if recalled is not None:
                self.selection, self.last_placements = recalled
                self.placed = copied(self.selection)
                self.recalled = True

        install_css(self.get_screen())
        self.get_style_context().add_class("picker")
        self.set_keep_above(True)
        self.set_skip_taskbar_hint(True)
        self.set_skip_pager_hint(True)
        self.set_type_hint(Gdk.WindowTypeHint.DIALOG)
        self.connect("key-press-event", self.on_key)
        self.connect("grab-broken-event", self.on_grab_broken)
        self.connect("configure-event", self.on_configure)
        self.connect("destroy", self.on_destroy)

        self.realize()
        self.scale = self.get_scale_factor()
        available_width = area[2] // self.scale
        available_height = area[3] // self.scale
        # Keep 16 px of screen free on each side; the contents add a 16 px margin.
        content_limit = available_width - 4 * SCREEN_MARGIN
        width = min(1020, max(360, available_width * 71 // 100))
        height = min(500, max(220, available_height * 49 // 100))
        contents = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12, margin=16)
        self.add(contents)

        # The shortcut list covers everything above the footer, so it has room
        # even when the preview is small.
        body = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12)
        stage = Gtk.Overlay()
        stage.add(body)
        self.help_panel = self.shortcut_panel()
        stage.add_overlay(self.help_panel)
        contents.pack_start(stage, False, False, 0)

        # The preview stands for the screen: tiles in place, or the app grid
        # while nothing is placed.
        frame = Gtk.Box(halign=Gtk.Align.CENTER)
        frame.get_style_context().add_class("preview")
        self.preview = Gtk.Fixed()
        frame.pack_start(self.preview, True, True, 0)
        body.pack_start(frame, False, False, 0)

        strip_row = Gtk.Box(spacing=12)
        strip_row.set_size_request(-1, 26)
        self.strip = Gtk.Box(spacing=5)
        strip_row.pack_start(self.strip, False, False, 0)
        self.status = label("", "status")
        self.status.set_ellipsize(Pango.EllipsizeMode.END)
        self.status.set_max_width_chars(60)
        self.status.set_xalign(1)
        strip_row.pack_start(self.status, True, True, 0)
        body.pack_start(strip_row, False, False, 0)

        # The app bar and the saved layouts share one slot below the strip; the
        # preview gives or takes their difference in height, so the popup keeps
        # its size when the first letter collapses the grid into the bar.
        self.bar = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        self.key_row = key_row = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=4,
                          halign=Gtk.Align.CENTER, valign=Gtk.Align.CENTER)
        first_line = Gtk.Box(spacing=2, halign=Gtk.Align.CENTER)
        key_row.pack_start(first_line, False, False, 0)
        for key in APPS:
            chip = self.app_chip(key)
            first_line.pack_start(chip, False, False, 0)
        self.bar.pack_start(key_row, False, False, 0)
        self.saved_row = Gtk.Grid(column_spacing=8, row_spacing=6, halign=Gtk.Align.CENTER)
        self.bar.pack_start(self.saved_row, False, False, 0)
        body.pack_start(self.bar, False, False, 0)
        # A count and the launch arrow get the same width, so keys never shift.
        # Measured here, inside the popup, where the picker's styles apply, on
        # fresh labels: a class added to a label is not restyled until later.
        probes = [label("8", "count"), label(LAUNCH_SYMBOL, "count", "closed")]
        for probe in probes:
            first_line.pack_start(probe, False, False, 0)
        self.count_width = max(natural_width(probe) for probe in probes)
        for probe in probes:
            probe.destroy()
        for count in self.window_counts.values():
            count.set_size_request(self.count_width, -1)
        # On a narrow screen the bar takes two lines, in the same key order.
        if natural_width(key_row) > content_limit:
            chips = list(self.chips.values())
            second_line = Gtk.Box(spacing=2, halign=Gtk.Align.CENTER)
            for chip in chips[(len(chips) + 1) // 2:]:
                first_line.remove(chip)
                second_line.pack_start(chip, False, False, 0)
            key_row.pack_start(second_line, False, False, 0)

        # Widen the preview to the bar and the shortcut list, within the screen,
        # and make it tall enough that the list fits over it and the bar.
        # A hidden widget measures as nothing; show the list just to measure it.
        self.help_panel.show()
        _, help_size = self.help_panel.get_preferred_size()
        self.help_panel.hide()
        # A few pixels of slack: counts and underlines change the bar's width.
        width = max(width, min(content_limit, max(natural_width(key_row) + 8, help_size.width)))
        self.bar_height = key_row.get_preferred_height()[1]
        self.extra_chips = Gtk.Box(spacing=2, halign=Gtk.Align.CENTER)
        self.extra_bar = Gtk.ScrolledWindow(hscrollbar_policy=Gtk.PolicyType.AUTOMATIC,
                                            vscrollbar_policy=Gtk.PolicyType.NEVER,
                                            min_content_height=first_line.get_preferred_height()[1],
                                            no_show_all=True)
        self.extra_bar.add(self.extra_chips)
        self.key_row.pack_start(self.extra_bar, False, False, 0)
        height = max(height, min(available_height - 260, help_size.height - 12 - 26 - 12 - self.bar_height))
        self.preview_size = (width, height)
        self.preview.set_size_request(width, height)

        # Esc and ? never move; the hints between them follow the state and
        # wrap onto a second line rather than widen the popup.
        self.footer = Gtk.Stack()
        hints_row = Gtk.Box(spacing=16)
        self.keep_hint = Gtk.Box(spacing=6)
        hints_row.pack_start(self.keep_hint, False, False, 0)
        self.hints = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6,
                             halign=Gtk.Align.CENTER, valign=Gtk.Align.START)
        hints_row.pack_start(self.hints, True, True, 0)
        # When the hints take two lines, Esc and ? line up with the first.
        self.keep_hint.set_valign(Gtk.Align.START)
        help_hint = hint("?", "All shortcuts", "fixed-hint")
        help_hint.set_valign(Gtk.Align.START)
        hints_row.pack_end(help_hint, False, False, 0)
        self.footer.add_named(hints_row, "hints")
        name_row = Gtk.Box(spacing=10)
        name_row.pack_start(label("Name this layout", "fixed-hint"), False, False, 0)
        self.name_entry = Gtk.Entry(max_length=40, width_chars=28)
        name_row.pack_start(self.name_entry, False, False, 0)
        name_row.pack_end(hint("Esc", "Cancel", "fixed-hint"), False, False, 0)
        name_row.pack_end(hint("Enter", "Save", "fixed-hint"), False, False, 0)
        self.footer.add_named(name_row, "name")
        contents.pack_start(self.footer, False, False, 0)
        keep_width = 0
        for text in ("Keep layout", "Close", "Back to layout", "Back to apps"):
            clear(self.keep_hint)
            self.keep_hint.pack_start(hint("Esc", text, "fixed-hint"), False, False, 0)
            keep_width = max(keep_width, natural_width(self.keep_hint))
        self.keep_hint.set_size_request(keep_width, -1)
        # Where the screen allows, the popup is wide enough for the longest
        # hints on one line; measured in place, where the picker's styles apply.
        # A screen too narrow for that keeps its size and wraps the hints.
        sizes = {}
        for pairs in every_hint_set():
            for pair in pairs:
                if pair not in sizes:
                    probe = hint(*pair)
                    self.hints.pack_start(probe, False, False, 0)
                    sizes[pair] = natural_width(probe)
                    probe.destroy()
        longest = max(sum(sizes[pair] for pair in pairs) + 16 * (len(pairs) - 1)
                      for pairs in every_hint_set())
        ends = keep_width + natural_width(help_hint) + 2 * 16 - 2
        if width < longest + ends <= content_limit:
            width = longest + ends
            self.preview_size = (width, height)
            self.preview.set_size_request(width, height)
        self.hint_room = width - ends
        self.refresh()

    def shortcut_panel(self):
        panel = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        panel.get_style_context().add_class("help-panel")
        inner = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12,
                        halign=Gtk.Align.CENTER, valign=Gtk.Align.CENTER)
        panel.pack_start(inner, True, True, 0)
        inner.pack_start(label("Shortcuts", "heading"), False, False, 0)
        grid = Gtk.Grid(column_spacing=14, row_spacing=7)
        rows = (len(SHORTCUTS) + 1) // 2
        for number, (keys, text) in enumerate(SHORTCUTS):
            column, row = divmod(number, rows)
            cap = keycap(keys)
            cap.set_halign(Gtk.Align.END)
            grid.attach(cap, column * 3, row, 1, 1)
            description = label(text, "hint")
            description.set_xalign(0)
            grid.attach(description, column * 3 + 1, row, 1, 1)
            if column == 0:
                grid.attach(Gtk.Box(width_request=18), 2, row, 1, 1)
        inner.pack_start(grid, False, False, 0)
        panel.set_no_show_all(True)
        inner.show_all()
        return panel

    def place_popup(self):
        self.get_child().show_all()
        self.show_bar_row()
        _, size = self.get_child().get_preferred_size()
        self.center(size.width, size.height)
        self.present()
        if self.grab_keyboard():
            self.grab_source = GLib.timeout_add(30, self.grab_keyboard)

    def center(self, width, height):
        x, y, area_width, area_height = self.area
        self.placed_size = (width, height)
        self.move((x + area_width // 2) // self.scale - width // 2,
                  (y + area_height // 2) // self.scale - height // 2)

    def on_configure(self, _widget, event):
        # Hints can wrap to a second line; grow around the center, not downward.
        if self.placed_size is not None and (event.width, event.height) != self.placed_size:
            self.center(event.width, event.height)
        return False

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
        if event.keyboard and self.keyboard_seat is not None and not self.background:
            self.keyboard_seat = None
            self.grab_attempts = 0
            if not self.grab_source:
                self.grab_source = GLib.timeout_add(30, self.grab_keyboard)
        return False

    def groups(self):
        groups = {}
        for window in self.windows:
            groups.setdefault(window_app_key(window), []).append(window)
        return groups

    def app_chip(self, key):
        chip = Gtk.Button(can_focus=False)
        chip.get_style_context().add_class("app-key")
        chip.connect("clicked", lambda _button: self.select_chip(key))
        line = Gtk.Box(spacing=5)
        line.pack_start(keycap(self.app_keys.letters[key] or "·"), False, False, 0)
        name = label(app_definition(key).name, "name")
        name.set_ellipsize(Pango.EllipsizeMode.END)
        name.set_max_width_chars(20)
        line.pack_start(name, False, False, 0)
        count = label("", "count")
        count.set_width_chars(1)
        line.pack_start(count, False, False, 0)
        chip.add(line)
        self.chips[key] = chip
        self.window_counts[key] = count
        return chip

    def refresh_extra_chips(self):
        keys = tuple((key, letter) for key, letter in self.app_keys.letters.items() if key not in APPS)
        if keys != self.extra_chip_keys:
            clear(self.extra_chips)
            for key, _ in self.extra_chip_keys:
                del self.chips[key], self.window_counts[key]
            for key, _ in keys:
                self.extra_chips.pack_start(self.app_chip(key), False, False, 0)
                self.window_counts[key].set_size_request(self.count_width, -1)
            self.extra_chip_keys = keys
        if keys:
            self.extra_bar.get_child().show_all()
            self.extra_bar.show()
        else:
            self.extra_bar.hide()

    def app_icon(self, key, size):
        """Theme or desktop-entry icon, else the running window's own, else a letter tile."""
        theme = Gtk.IconTheme.get_default()
        for gicon in icon_candidates(key):
            if theme.lookup_by_gicon(gicon, size, 0) is not None:
                image = Gtk.Image.new_from_gicon(gicon, Gtk.IconSize.DIALOG)
                image.set_pixel_size(size)
                return image
        for window in self.groups().get(key, ()):
            try:
                pixbuf = self.live.icon(window.xid)
            except RuntimeError:
                pixbuf = None
            if isinstance(pixbuf, GdkPixbuf.Pixbuf):
                pixels = size * self.scale
                scaled = pixbuf.scale_simple(pixels, pixels, GdkPixbuf.InterpType.BILINEAR)
                return Gtk.Image.new_from_surface(Gdk.cairo_surface_create_from_pixbuf(scaled, self.scale, None))
        return monogram(key, size)

    @staticmethod
    def tile_details(choices, rooms):
        """Each tile's second line, as (text, trimmed), set apart within its app."""
        details = []
        for choice in choices:
            app = app_definition(choice.key)
            text = "Opening…" if choice.window is None else window_detail(app.name, app.aliases,
                                                                          choice.window.title)
            details.append((text, False))
        for key in {choice.key for choice in choices}:
            same = [index for index, choice in enumerate(choices)
                    if choice.key == key and choice.window is not None]
            if len(same) > 1:
                for index, value in zip(same, distinct_details([details[index][0] for index in same],
                                                               [rooms[index] for index in same])):
                    details[index] = value
        return details

    def tile(self, choice, slot, selected, width, height, detail=("", False)):
        """One placed window: icon, app name and the title part that tells it apart."""
        app = app_definition(choice.key)
        detail, trimmed = detail
        tile = Gtk.Box()
        style = tile.get_style_context()
        style.add_class("tile")
        if selected:
            style.add_class("selected")
        if choice.window is None:
            style.add_class("pending")
        group = Gtk.Box(spacing=12, halign=Gtk.Align.CENTER, valign=Gtk.Align.CENTER)
        group.set_margin_start(14)
        group.set_margin_end(14)
        room, compact = tile_room(width, height)
        if not compact:
            group.pack_start(self.app_icon(choice.key, 36 if height >= 120 else 24), False, False, 0)
        text = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2, valign=Gtk.Align.CENTER)
        name = label(app.name, "tile-secondary" if detail else "tile-primary")
        name.set_xalign(0)
        name.set_ellipsize(Pango.EllipsizeMode.END)
        name.set_max_width_chars(room)
        text.pack_start(name, False, False, 0)
        if detail:
            # The distinguishing part gets the larger type and keeps both ends
            # when the tile is narrow: "~/dev/dotfiles" stays readable. A detail
            # trimmed to where it differs keeps its start instead.
            line = label(detail, "tile-primary")
            line.set_xalign(0)
            line.set_ellipsize(Pango.EllipsizeMode.END if trimmed else Pango.EllipsizeMode.MIDDLE)
            line.set_max_width_chars(room)
            text.pack_start(line, False, False, 0)
        group.pack_start(text, False, False, 0)
        tile.pack_start(group, True, True, 0)
        numbered_tile = Gtk.Overlay()
        numbered_tile.add(tile)
        badge = label(str(slot), "badge", *(("selected",) if selected else ()))
        badge.set_halign(Gtk.Align.START)
        badge.set_valign(Gtk.Align.START)
        badge.set_margin_start(9)
        badge.set_margin_top(9)
        numbered_tile.add_overlay(badge)
        numbered_tile.set_size_request(width, height)
        return numbered_tile

    def show_bar_row(self):
        """The app bar once a tile is placed, the saved layouts before."""
        self.key_row.set_visible(bool(self.selection.choices))
        self.saved_row.set_visible(not self.selection.choices)

    def app_grid(self, groups, width, height):
        """Center the app cards and scroll only when their rows don't fit."""
        outer = Gtk.Box()
        outer.set_size_request(width, height)
        column = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=16,
                         halign=Gtk.Align.CENTER, valign=Gtk.Align.CENTER)
        heading = label("Type a letter to place its window", "heading")
        column.pack_start(heading, False, False, 0)
        compact = height < 280
        app_count = len(self.app_keys.letters)
        cards = Gtk.FlowBox(selection_mode=Gtk.SelectionMode.NONE, homogeneous=True,
                            column_spacing=10, row_spacing=10, min_children_per_line=3,
                            max_children_per_line=5 if not compact else min(9, app_count),
                            halign=Gtk.Align.CENTER, valign=Gtk.Align.START)
        self.cards = cards
        for key, letter in self.app_keys.letters.items():
            app = app_definition(key)
            card = Gtk.Button(can_focus=False)
            card.get_style_context().add_class("app-card")
            card.connect("clicked", lambda _button, app_key=key: self.select_chip(app_key))
            body = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
            if not compact:
                body.pack_start(self.app_icon(key, 40), False, False, 0)
            line = Gtk.Box(spacing=7, halign=Gtk.Align.CENTER)
            line.pack_start(keycap(letter or "·"), False, False, 0)
            name = label(app.name, "name")
            name.set_ellipsize(Pango.EllipsizeMode.END)
            name.set_max_width_chars(20)
            line.pack_start(name, False, False, 0)
            if compact:
                # The count sits in the corner, beside the name: keep it clear.
                line.set_margin_end(24)
            body.pack_start(line, False, False, 0)
            overlay = Gtk.Overlay()
            overlay.add(body)
            open_windows = len(groups.get(key, ()))
            count = label(count_text(open_windows), "count", *(() if open_windows else ("closed",)))
            count.set_halign(Gtk.Align.END)
            count.set_valign(Gtk.Align.START)
            overlay.add_overlay(count)
            card.add(overlay)
            cards.add(card)
        column.pack_start(cards, False, False, 0)
        outer.pack_start(column, True, True, 0)
        # Measure in the popup for its font and card padding. Leave room for a
        # scrollbar so the same columns fit if the rows turn out to overflow.
        self.preview.put(outer, 0, 0)
        outer.show_all()
        while cards.get_preferred_width()[1] > width - 24 and cards.get_max_children_per_line() > 3:
            cards.set_max_children_per_line(cards.get_max_children_per_line() - 1)
        # Without a fixed column count, GTK can request more rows at minimum width.
        cards.set_min_children_per_line(cards.get_max_children_per_line())
        space = max(1, height - heading.get_preferred_height()[1] - column.get_spacing())
        if cards.get_preferred_height()[1] > space:
            scroll = Gtk.ScrolledWindow(hscrollbar_policy=Gtk.PolicyType.NEVER,
                                        vscrollbar_policy=Gtk.PolicyType.AUTOMATIC,
                                        min_content_width=cards.get_preferred_width()[1],
                                        min_content_height=space)
            column.remove(cards)
            scroll.add(cards)
            column.pack_start(scroll, False, False, 0)

    def saved_layouts(self):
        """Saved layouts in up to three columns, each no wider than a third of the preview."""
        clear(self.saved_row)
        if not self.saved:
            self.saved_row.attach(label("Layouts you keep show up here with a number key", "muted"),
                                  0, 0, 1, 1)
            return
        cell = (self.preview_size[0] - 8 * (SAVED_COLUMNS - 1)) // SAVED_COLUMNS
        for number, layout in enumerate(self.saved, 1):
            button = Gtk.Button(can_focus=False)
            button.get_style_context().add_class("saved-layout")
            button.connect("clicked", lambda _button, index=number - 1: self.open_saved(index))
            line = Gtk.Box(spacing=7)
            line.pack_start(keycap(str(number)), False, False, 0)
            rects = frames(self.area, [None] * len(layout.keys), layout.divider, layout.center)
            keys = strip_text([self.app_keys.letters.get(key) or app_definition(key).name
                               for key in layout.keys], rects)
            if layout.name:
                title = label(layout.name, "fixed-hint")
                title.set_ellipsize(Pango.EllipsizeMode.END)
                title.set_max_width_chars(max(6, (cell - 76 - 9 * len(keys)) // 8))
                line.pack_start(title, False, False, 0)
            summary = label(keys, "muted")
            summary.set_ellipsize(Pango.EllipsizeMode.END)
            summary.set_max_width_chars(max(6, (cell - (110 if layout.name else 48)) // 8))
            line.pack_start(summary, False, False, 0)
            button.add(line)
            column, row = (number - 1) % SAVED_COLUMNS, (number - 1) // SAVED_COLUMNS
            self.saved_row.attach(button, column, row, 1, 1)

    def layout_strip(self, highlighted):
        """Keys in placement order: [a] │ [l] [d] is a left column and a stacked right one."""
        clear(self.strip)
        choices = self.selection.choices
        for kind, value in strip_tokens(self.tile_frames):
            if kind == "sep":
                if value != " ":
                    self.strip.pack_start(label(value, "strip-sep"), False, False, 0)
                continue
            classes = ["strip-key"]
            if value == highlighted:
                classes.append("selected")
            if choices[value].window is None:
                classes.append("pending")
            key = choices[value].key
            self.strip.pack_start(label(self.app_keys.letters.get(key) or "·", *classes), False, False, 0)
        self.strip.show_all()

    def message(self, message, error=False):
        style = self.status.get_style_context()
        (style.add_class if error else style.remove_class)("error")
        self.status.set_text(message)

    def refresh(self):
        choices = self.selection.choices
        count = len(choices)
        clear(self.preview)
        width, height = self.preview_size
        geometry = ()
        self.tile_frames = ()
        fit_error = None
        highlighted = self.selection.highlighted_index()
        groups = self.groups()
        self.refresh_extra_chips()
        bar_extra = self.extra_bar.get_preferred_height()[1] + 4 if self.extra_chip_keys else 0
        height -= bar_extra
        moves = {}
        if count:
            try:
                geometry = frames(self.area, [choice.window for choice in choices],
                                  self.selection.divider, self.selection.center)
            except ValueError as error:
                fit_error = str(error)
            self.tile_frames = geometry or frames(self.area, [None] * count, self.selection.divider,
                                                  self.selection.center)
            slots = {index: slot for slot, index in enumerate(self.selection.clockwise_indices(), 1)}
            x, y, area_width, area_height = self.area
            targets = []
            for rx, ry, rw, rh in self.tile_frames:
                left, top = (rx - x) * width // area_width, (ry - y) * height // area_height
                right = (rx + rw - x) * width // area_width
                bottom = (ry + rh - y) * height // area_height
                targets.append((left + 4, top + 4, max(1, right - left - 8), max(1, bottom - top - 8)))
            details = self.tile_details(choices, [tile_room(*target[2:])[0] for target in targets])
            for index, (choice, target) in enumerate(zip(choices, targets)):
                tile = self.tile(choice, slots[index], index == highlighted, *target[2:], details[index])
                identity = choice.window.xid if choice.window else ("pending", choice.key, index)
                start = self.tile_rects.get(identity, target)
                tile.set_size_request(*start[2:])
                self.preview.put(tile, *start[:2])
                moves[identity] = (tile, start, target)
            self.preview.set_size_request(width, height)
        else:
            self.saved_layouts()
            self.saved_row.show_all()
            height += self.bar_height + bar_extra - self.saved_row.get_preferred_height()[1]
            self.preview.set_size_request(width, height)
            self.app_grid(groups, width, height)
        self.show_bar_row()
        self.preview.show_all()
        self.animate(moves)
        self.layout_strip(highlighted)
        if self.outline.source:
            # A swap moves the selected window: the outline goes with it.
            self.flash_selected()

        selected = {choice.key for choice in choices}
        for key, chip in self.chips.items():
            open_windows = len(groups.get(key, ()))
            self.window_counts[key].set_text(count_text(open_windows))
            (self.window_counts[key].get_style_context().remove_class if open_windows
             else self.window_counts[key].get_style_context().add_class)("closed")
            style = chip.get_style_context()
            (style.add_class if key in selected else style.remove_class)("in-layout")
            (style.remove_class if open_windows else style.add_class)("closed")
        self.update_hints()
        try:
            if count == 0:
                self.apply_preview([])
                self.message("")
            elif any(choice.window is None for choice in choices):
                names = ", ".join(app_definition(choice.key).name for choice in choices if choice.window is None)
                self.message(f"Opening {names}…")
            elif fit_error:
                self.message(fit_error, error=True)
            else:
                windows = [choice.window for choice in choices]
                self.apply_preview([(window.xid, *rect) for window, rect in zip(windows, geometry)])
                self.message("")
        except (ValueError, RuntimeError) as error:
            self.message(str(error), error=True)

    def update_hints(self):
        choices = self.selection.choices
        keys = [choice.key for choice in choices]
        if self.help_panel.get_visible():
            keep = "Back to layout" if choices else "Back to apps"
        else:
            keep = "Keep layout" if choices else "Close"
        clear(self.keep_hint)
        self.keep_hint.pack_start(hint("Esc", keep, "fixed-hint"), False, False, 0)
        self.keep_hint.show_all()
        self.wrap_hints(context_hints(len(choices), self.selection.target is not None,
                                      self.selection.divider, self.selection.target,
                                      bool(self.history), len(self.saved),
                                      len(set(keys)) < len(keys), self.selection.center))

    def wrap_hints(self, pairs):
        """Lay the hints out in centered lines no wider than the room between Esc and ?."""
        clear(self.hints)
        line = Gtk.Box(spacing=16, halign=Gtk.Align.CENTER)
        self.hints.pack_start(line, False, False, 0)
        widgets = [hint(key, text) for key, text in pairs]
        for widget in widgets:
            line.pack_start(widget, False, False, 0)
        widths = [natural_width(widget) for widget in widgets]
        used = 0
        for widget, width in zip(widgets, widths):
            if used and used + 16 + width > self.hint_room:
                widget.get_parent().remove(widget)
                line = Gtk.Box(spacing=16, halign=Gtk.Align.CENTER)
                self.hints.pack_start(line, False, False, 0)
                line.pack_start(widget, False, False, 0)
                used = 0
            elif widget.get_parent() is not line:
                widget.get_parent().remove(widget)
                line.pack_start(widget, False, False, 0)
            used += (16 if used else 0) + width
        self.hints.show_all()

    def animate(self, moves):
        """Ease tiles from where they are shown to their new frames; keys never wait."""
        self.animation = moves
        self.animation_start = time.monotonic()
        self.tile_rects = {identity: start for identity, (_, start, _) in moves.items()}
        if any(start != target for _, start, target in moves.values()):
            if not self.animation_source:
                self.animation_source = GLib.timeout_add(15, self.animation_step)
        else:
            self.stop_animation()

    def animation_step(self):
        progress = min(1.0, (time.monotonic() - self.animation_start) / ANIMATION_SECONDS)
        eased = 1 - (1 - progress) ** 3
        for identity, (tile, start, target) in self.animation.items():
            rect = tuple(round(begin + (end - begin) * eased) for begin, end in zip(start, target))
            tile.set_size_request(*rect[2:])
            self.preview.move(tile, *rect[:2])
            self.tile_rects[identity] = rect
        if progress < 1:
            return GLib.SOURCE_CONTINUE
        self.animation_source = 0
        return GLib.SOURCE_REMOVE

    def stop_animation(self):
        if self.animation_source:
            GLib.source_remove(self.animation_source)
            self.animation_source = 0

    def flash_selected(self):
        index = self.selection.highlighted_index()
        if index is not None and self.selection.choices[index].window is not None and self.tile_frames:
            extents = self.get_window().get_frame_extents()
            self.outline.flash(self.tile_frames[index], self.scale,
                               (extents.x, extents.y, extents.width, extents.height))
        else:
            self.outline.cancel()

    def apply_preview(self, placements):
        if placements != self.last_placements:
            try:
                self.live.update(placements)
                self.settler.place(placements, after=self.reclaim)
            finally:
                # TileHelper raises each target, but key events still belong
                # to this popup. Return visual focus to it after the batch.
                self.reclaim()
            self.last_placements = placements
        self.placed = copied(self.selection)

    def remember(self, before):
        if before != self.selection.checkpoint():
            self.history.append(before)

    def select_chip(self, key):
        before = self.selection.checkpoint()
        self.select(key)
        self.remember(before)
        self.update_hints()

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
        before = self.selection.checkpoint()
        windows = self.groups().get(key, ())
        opens_new = app_definition(key).opens_new_window
        try:
            if self.recalled or (opens_new and any(tile.key == key for tile in self.selection.choices)):
                choice = self.selection.append(key, windows, can_open_another=opens_new)
            else:
                choice = self.selection.toggle(key, windows)
            if choice is not None and choice.window is None:
                self.wait_for_app(key)
        except (ValueError, RuntimeError) as error:
            self.selection.restore(before)
            self.message(str(error), error=True)
            return
        self.recalled = False
        if choice is None:
            self.sync_launches()
        if choice is None or choice.window is not None:
            self.selection.target = None
        self.refresh()

    def open_saved(self, index):
        """Place a saved layout, launching windows its keys still lack."""
        if not 0 <= index < len(self.saved):
            return False
        layout = self.saved[index]
        before = self.selection.checkpoint()
        self.selection = Selection.from_keys(layout.keys, layout.divider, self.groups(), layout.center)
        self.recalled = False
        failed = []
        for choice in list(self.selection.choices):
            if choice.window is None and choice.key not in failed:
                try:
                    launch_app(choice.key)
                except RuntimeError as error:
                    failed.append(choice.key)
                    self.message(str(error), error=True)
        for number in reversed(range(len(self.selection.choices))):
            choice = self.selection.choices[number]
            if choice.window is None and choice.key in failed:
                self.selection.remove(number)
        self.remember(before)
        self.sync_launches()
        self.refresh()
        if failed:
            self.message(f"Could not open {', '.join(app_definition(key).name for key in failed)}", error=True)
        return True

    def forget_saved(self, index):
        if not 0 <= index < len(self.saved) or self.saved_path is None:
            return False
        layout = self.saved[index]
        self.saved = forget(self.saved_path, index)
        # Ctrl+number also removes tiles, so a press too many lands here:
        # forgetting is an undo step like any other edit.
        self.history.append(Forgotten(index, layout))
        self.refresh()
        what = layout.name or ", ".join(app_definition(key).name for key in layout.keys)
        self.message(f"Forgot {what}. Ctrl+Z brings it back")
        return True

    def start_naming(self):
        choices = self.selection.choices
        if not choices or any(choice.window is None for choice in choices):
            self.message("Place every window before naming the layout", error=True)
            return
        if self.current_layout(self.placed) != self.current_layout():
            self.message("Name a layout once it fits on the screen", error=True)
            return
        if self.saved_path is None:
            return
        self.naming = True
        self.name_entry.set_text("")
        self.footer.set_visible_child_name("name")
        self.name_entry.grab_focus()

    def stop_naming(self, title=None):
        self.naming = False
        self.footer.set_visible_child_name("hints")
        self.set_focus(None)
        if title:
            self.saved = name(self.saved_path, self.current_layout(self.placed), title)
            self.message(f"Saved as {' '.join(title.split())}")

    def current_layout(self, selection=None):
        selection = selection or self.selection
        choices = selection.choices
        divider = selection.divider
        keys = tuple(choice.key for choice in choices)
        return SavedLayout("".join(keys) if all(key in APPS for key in keys) else keys,
                           divider if divider is not None and 0 < divider < len(choices) else None,
                           center=selection.center and len(choices) > 1)

    def show_help(self, visible):
        self.help_panel.set_visible(visible)
        self.update_hints()

    def reclaim(self):
        """Take the front back after TileHelper activates a window, unless closed."""
        if not self.background:
            self.present()

    def release_keyboard(self):
        if self.grab_source:
            GLib.source_remove(self.grab_source)
            self.grab_source = 0
        if self.keyboard_seat is not None:
            self.keyboard_seat.ungrab()
            self.keyboard_seat = None

    def resume(self, area):
        """Show a layout that still waits for a window again, as it was left.

        Returns False when the screen or workspace changed; the wait ends then,
        keeping what is placed."""
        try:
            same = tuple(area) == tuple(self.area) and snapshot()[0] == self.desktop
        except RuntimeError:
            same = False
        if not same:
            available = {window.xid for window in self.windows}
            for index in reversed(range(len(self.selection.choices))):
                if self.selection.choices[index].window is None:
                    self.selection.cancel_pending(index, available)
            self.keep_layout()
            return False
        self.background = False
        self.grab_attempts = 0
        self.place_popup()
        self.refresh()
        return True

    def take_inventory(self, windows):
        """Apply a new window list: closed windows first, then launched ones.

        Returns True when counts, titles or tiles changed."""
        changed = windows != self.windows
        self.windows = windows
        groups = self.groups()
        self.app_keys.update(groups)
        changed |= self.selection.sync_windows(windows, groups)
        known = {choice.window.xid for choice in self.selection.choices if choice.window}
        self.selection.resolve(groups)
        arrived = {choice.window.xid for choice in self.selection.choices if choice.window} - known
        if arrived:
            self.settler.watch(arrived)
        return changed or bool(arrived)

    def on_windows_changed(self):
        if not self.rescan_source:
            self.rescan_source = GLib.timeout_add(150, self.rescan)

    def rescan(self):
        """Keep counts and tiles in step with windows opening and closing."""
        self.rescan_source = 0
        try:
            desktop, _, windows = snapshot()
        except RuntimeError:
            return GLib.SOURCE_REMOVE
        if desktop == self.desktop and self.take_inventory(windows):
            self.refresh()
        return GLib.SOURCE_REMOVE

    def poll_launches(self):
        expired = []
        changed = False
        try:
            desktop, _, windows = snapshot()
            if desktop == self.desktop:
                changed = self.take_inventory(windows)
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
            finished = waiting != set(self.pending) or bool(expired) or changed
            self.pending = {key: deadline for key, deadline in self.pending.items()
                            if key in waiting and key not in expired}
        if finished:
            self.reclaim()
            self.refresh()
        if expired:
            text = "No window opened for " + ", ".join(app_definition(key).name for key in expired)
            if self.background:
                notify_error(text)
            else:
                self.message(text, error=True)
        if not self.pending:
            self.poll_source = 0
            if self.background:
                self.keep_layout()
            return GLib.SOURCE_REMOVE
        return GLib.SOURCE_CONTINUE

    def on_control(self, key):
        if key == "s":
            self.start_naming()
            return True
        if key == "z":
            if not self.history:
                return True
            current = self.selection.checkpoint()
            while self.history:
                step = self.history.pop()
                if isinstance(step, Forgotten):
                    self.saved = put_back(self.saved_path, step.index, step.layout)
                    break
                self.selection.restore(step)
                # History can hold a window that has closed since; a step that
                # changes nothing once it is gone is skipped.
                self.selection.sync_windows(self.windows, self.groups())
                self.selection.resolve(self.groups())
                if self.selection.checkpoint() != current:
                    break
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
        """Keep the layout. Windows still launching are placed once they appear,
        with the popup closed and the keyboard free in the meantime."""
        self.sync_launches()
        if self.pending:
            self.background = True
            self.outline.cancel()
            self.release_keyboard()
            self.hide()
            return
        if self.background:
            # The focus change below needs a current time, not the Esc press's.
            self.keep_time = server_time(self.get_window())
        self.kept = True
        self.hide()
        self.destroy()

    def on_key(self, _widget, event):
        if event.state & (Gdk.ModifierType.MOD1_MASK | Gdk.ModifierType.SUPER_MASK):
            return False
        key = (Gdk.keyval_name(event.keyval) or "").lower()
        if key in MODIFIER_KEYS:
            # Shift on its own is half of ?, not a key that closes the list.
            return False
        control = event.state & Gdk.ModifierType.CONTROL_MASK
        if self.naming:
            if key == "escape":
                self.stop_naming()
                return True
            if key in ("return", "kp_enter"):
                self.stop_naming(self.name_entry.get_text())
                return True
            return False
        if key == "question":
            self.show_help(not self.help_panel.get_visible())
            return True
        if self.help_panel.get_visible():
            self.show_help(False)
            if key == "escape":
                return True
        direction_key = ARROW_KEYS.get(key, key if control else None)
        if direction_key in TILE_DIRECTIONS:
            if self.selection.move_target(self.tile_frames, *TILE_DIRECTIONS[direction_key]):
                self.refresh()
                self.flash_selected()
            return True
        number = key.removeprefix("kp_")
        if number in SAVED_NUMBERS and not self.selection.choices:
            index = int(number) - 1
            return self.forget_saved(index) if control else self.open_saved(index)
        if number in TILE_NUMBERS:
            key = number
        if control:
            return self.on_control(key)
        before = self.selection.checkpoint()
        if key in ("return", "kp_enter", "escape"):
            self.keep_time = event.time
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
        elif key == "underscore":
            try:
                self.selection.stage()
            except ValueError as error:
                self.message(str(error), error=True)
            else:
                self.refresh()
                if self.selection.center and len(self.selection.choices) == 1:
                    self.message("Type the apps for the sides")
        elif key == "tab":
            if self.selection.cycle(self.groups()):
                self.refresh()
        elif key in TILE_NUMBERS:
            if self.selection.swap_target(int(key)):
                self.refresh()
        elif app_key := next((app for app, letter in self.app_keys.letters.items() if letter == key), None):
            if event.state & Gdk.ModifierType.SHIFT_MASK:
                self.replace_window(app_key)
            else:
                self.select(app_key)
        else:
            return False
        if before != self.selection.checkpoint():
            self.recalled = False
        self.remember(before)
        self.update_hints()
        return True

    def on_destroy(self, _widget):
        if self.poll_source:
            GLib.source_remove(self.poll_source)
        if self.rescan_source:
            GLib.source_remove(self.rescan_source)
        self.release_keyboard()
        self.stop_animation()
        self.outline.destroy()
        try:
            self.live.unwatch(self.watch_handlers)
            selected = [xid for xid, *_ in self.last_placements]
            focus = self.active_xid if self.active_xid in selected else next(iter(selected), None)
            highlighted = self.selection.highlighted_index()
            if highlighted is not None:
                window = self.selection.choices[highlighted].window
                if window and window.xid in selected:
                    focus = window.xid
            self.live.finish(keep=self.kept, focus=focus, timestamp=self.keep_time)
            if self.kept:
                self.settler.place(self.last_placements, focus=focus)
            else:
                self.settler.stop()
            # Recall and recents keep what was placed: a split that did not fit
            # or a window that never took its tile leaves them as they were.
            if self.kept and self.recall_path is not None:
                save_layout(self.recall_path, self.live, self.placed, self.last_placements)
            if self.kept and self.saved_path is not None and self.placed.choices:
                remember(self.saved_path, self.current_layout(self.placed))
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
        self.settler = None
        self.app_keys = ApplicationKeys()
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
        self.picker = Picker(area, desktop, active_xid, windows, on_close=self.on_close, recall_path=recall_path,
                             saved_path=default_path(), settler=self.settler, app_keys=self.app_keys)
        if self.expiry:
            GLib.source_remove(self.expiry)
            self.expiry = 0
        self.picker.place_popup()

    def open_on_bus(self, _bus, _sender, _path, _interface, _method, parameters, invocation):
        area = parameters.unpack()
        accepted = area[2] > 0 and area[3] > 0
        if accepted and self.picker is not None and self.picker.background and self.picker.resume(area):
            invocation.return_value(GLib.Variant("(b)", (True,)))
            return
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
        if self.picker is not None:
            self.settler = self.picker.settler
        settling = self.settler is not None and self.settler.source
        self.picker = None
        if self.bus is None and settling:
            # A kept layout's new windows are still watched; let that finish.
            GLib.timeout_add(int(SETTLE_SECONDS * 1000) + SETTLE_MS,
                             lambda: Gtk.main_quit() or GLib.SOURCE_REMOVE)
        elif self.bus is None:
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
