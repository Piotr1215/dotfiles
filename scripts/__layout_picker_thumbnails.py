"""Capture small, in-memory previews of X11 windows through Composite."""

from __future__ import annotations

try:
    from Xlib import X, display as xdisplay, error
    from Xlib.ext import composite
    import gi

    gi.require_version("GdkPixbuf", "2.0")
    from gi.repository import GdkPixbuf, GLib
except (ImportError, ValueError):  # Optional: the picker still works without previews.
    X = xdisplay = error = composite = GdkPixbuf = GLib = None


class WindowThumbnails:
    """Return bounded pixbuf previews without raising or activating windows.

    Mutter already redirects managed windows to backing pixmaps. Naming that
    pixmap gives this independent X connection an unobscured view, even when
    the picker itself overlaps the source window.
    """

    def __init__(self):
        self._display = None
        self._cache = {}
        if xdisplay is None:
            return
        try:
            self._display = xdisplay.Display()
            self._display.composite_query_version()
            screen = self._display.screen()
            self._visual = next(
                visual for depth in screen.allowed_depths
                for visual in depth.visuals if visual.visual_id == screen.root_visual
            )
            self._format = next(fmt for fmt in self._display.display.info.pixmap_formats
                                if fmt.depth == screen.root_depth)
            self._byte_order = self._display.display.info.image_byte_order
        except Exception:
            self.close()

    def close(self):
        if self._display is not None:
            try:
                self._display.close()
            except Exception:
                pass
        self._display = None
        self._cache.clear()

    def invalidate(self, xid: int | None = None):
        """Drop cached frames, globally or for one window after a UI refresh."""
        if xid is None:
            self._cache.clear()
        else:
            for key in tuple(self._cache):
                if key[0] == int(xid):
                    del self._cache[key]

    def get(self, xid: int, max_width: int, max_height: int):
        """Capture XID to a GdkPixbuf, or return None if it cannot be read."""
        if self._display is None or GdkPixbuf is None or max_width < 1 or max_height < 1:
            return None
        key = (int(xid), int(max_width), int(max_height))
        if key in self._cache:
            return self._cache[key]
        try:
            dpy = self._display
            window = dpy.create_resource_object("window", int(xid))
            geometry = window.get_geometry()
            width, height = int(geometry.width), int(geometry.height)
            if width < 1 or height < 1:
                return None
            name_failed = error.CatchError(error.BadMatch, error.BadWindow)
            pixmap = window.composite_name_window_pixmap(onerror=name_failed)
            try:
                dpy.sync()
                if name_failed.get_error():
                    return None
                image = pixmap.get_image(0, 0, width, height, X.ZPixmap, 0xffffffff)
            finally:
                pixmap.free(onerror=error.CatchError(error.BadPixmap))
            if image is None:
                return None
            pixbuf = self._to_pixbuf(image.data, width, height, max_width, max_height)
            if pixbuf is not None:
                self._cache[key] = pixbuf
            return pixbuf
        except Exception:
            # Windows may close, minimize, or be recreated between discovery
            # and capture. A missing preview must never break the picker.
            return None

    def _to_pixbuf(self, data, width, height, max_width, max_height):
        visual, fmt = self._visual, self._format
        bits = int(fmt.bits_per_pixel)
        if bits not in (16, 24, 32):
            return None
        bytes_per_pixel = (bits + 7) // 8
        stride = ((width * bits + fmt.scanline_pad - 1) // fmt.scanline_pad) * (fmt.scanline_pad // 8)
        scale = min(max_width / width, max_height / height, 1.0)
        out_w, out_h = max(1, round(width * scale)), max(1, round(height * scale))
        endian = "little" if self._byte_order == X.LSBFirst else "big"
        rm, gm, bm = int(visual.red_mask), int(visual.green_mask), int(visual.blue_mask)
        ro, go, bo = self._mask_shift(rm), self._mask_shift(gm), self._mask_shift(bm)
        rmax, gmax, bmax = rm >> ro, gm >> go, bm >> bo
        output = bytearray(out_w * out_h * 3)
        for oy in range(out_h):
            sy = min(height - 1, int(oy * height / out_h))
            row = sy * stride
            for ox in range(out_w):
                sx = min(width - 1, int(ox * width / out_w))
                offset = row + sx * bytes_per_pixel
                pixel = int.from_bytes(data[offset:offset + bytes_per_pixel], endian)
                dst = (oy * out_w + ox) * 3
                output[dst] = (((pixel & rm) >> ro) * 255 + rmax // 2) // rmax
                output[dst + 1] = (((pixel & gm) >> go) * 255 + gmax // 2) // gmax
                output[dst + 2] = (((pixel & bm) >> bo) * 255 + bmax // 2) // bmax
        return GdkPixbuf.Pixbuf.new_from_bytes(
            GLib.Bytes.new(bytes(output)), GdkPixbuf.Colorspace.RGB, False, 8,
            out_w, out_h, out_w * 3,
        )

    @staticmethod
    def _mask_shift(mask):
        shift = 0
        while mask and not (mask & 1):
            mask >>= 1
            shift += 1
        return shift
