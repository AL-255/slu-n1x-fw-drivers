"""Interactive GTK4 + Cairo thermal curve editor and live sparkline widgets."""

from __future__ import annotations

import math
from typing import Callable

import cairo
import gi

gi.require_version("Adw", "1")
gi.require_version("Gtk", "4.0")
from gi.repository import Adw, Gdk, GObject, Gtk  # noqa: E402

from .config import FAN_TIER_NAMES, interpolate_curve


def _is_dark() -> bool:
    return Adw.StyleManager.get_default().get_dark()


class CurveEditorWidget(Gtk.DrawingArea):
    """Draggable 2D curve widget mapping Temperature (30..95 C) to Fan Tier or Clock %."""

    __gsignals__ = {
        "curve-changed": (GObject.SignalFlags.RUN_FIRST, None, ()),
    }

    X_MIN = 30.0
    X_MAX = 95.0

    def __init__(self, mode: str = "fan") -> None:
        super().__init__()
        self.mode = mode  # "fan" (1..4) or "clock" (40..100)
        self.y_min = 1.0 if mode == "fan" else 40.0
        self.y_max = 4.0 if mode == "fan" else 100.0
        self.points: list[list[int]] = (
            [[40, 1], [55, 2], [70, 3], [82, 4]]
            if mode == "fan"
            else [[50, 100], [72, 100], [82, 85], [90, 65]]
        )
        self.live_temp_c: float | None = None
        self.interactive_enabled: bool = True
        self._drag_idx: int | None = None
        self._drag_start_x = 0.0
        self._drag_start_y = 0.0
        self._hover_idx: int | None = None

        self.set_size_request(460, 220)
        self.set_hexpand(True)
        self.set_draw_func(self._on_draw)

        # Drag gesture for moving control points
        drag = Gtk.GestureDrag.new()
        drag.set_button(1)
        drag.connect("drag-begin", self._on_drag_begin)
        drag.connect("drag-update", self._on_drag_update)
        drag.connect("drag-end", self._on_drag_end)
        self.add_controller(drag)

        # Double-click to add a point
        click_left = Gtk.GestureClick.new()
        click_left.set_button(1)
        click_left.connect("pressed", self._on_left_press)
        self.add_controller(click_left)

        # Right-click to delete a point
        click_right = Gtk.GestureClick.new()
        click_right.set_button(3)
        click_right.connect("pressed", self._on_right_press)
        self.add_controller(click_right)

        # Motion controller for hover feedback
        motion = Gtk.EventControllerMotion.new()
        motion.connect("motion", self._on_motion)
        motion.connect("leave", self._on_leave)
        self.add_controller(motion)

    def set_points(self, points: list[list[int]]) -> None:
        self.points = [[int(p[0]), int(p[1])] for p in points]
        self.queue_draw()

    def get_points(self) -> list[list[int]]:
        return [[int(p[0]), int(p[1])] for p in self.points]

    def set_live_temp(self, temp_c: float | None) -> None:
        self.live_temp_c = temp_c
        self.queue_draw()

    def set_interactive(self, enabled: bool) -> None:
        self.interactive_enabled = enabled
        self.queue_draw()

    def _plot_rect(self, width: int, height: int) -> tuple[float, float, float, float]:
        left = 68.0
        right = 18.0
        top = 18.0
        bottom = 34.0
        return (left, top, max(40.0, width - left - right), max(40.0, height - top - bottom))

    def _data_to_px(self, temp_c: float, y_val: float, w: int, h: int) -> tuple[float, float]:
        rx, ry, rw, rh = self._plot_rect(w, h)
        nx = (temp_c - self.X_MIN) / (self.X_MAX - self.X_MIN)
        ny = (y_val - self.y_min) / (self.y_max - self.y_min)
        return (rx + nx * rw, ry + (1.0 - ny) * rh)

    def _px_to_data(self, px: float, py: float, w: int, h: int) -> tuple[float, float]:
        rx, ry, rw, rh = self._plot_rect(w, h)
        nx = max(0.0, min(1.0, (px - rx) / rw))
        ny = max(0.0, min(1.0, 1.0 - (py - ry) / rh))
        return (
            self.X_MIN + nx * (self.X_MAX - self.X_MIN),
            self.y_min + ny * (self.y_max - self.y_min),
        )

    def _find_nearest_point(self, px: float, py: float, radius: float = 16.0) -> int | None:
        w, h = self.get_width(), self.get_height()
        best_idx = None
        best_dist = radius
        for i, (t, y) in enumerate(self.points):
            cx, cy = self._data_to_px(t, y, w, h)
            dist = math.hypot(px - cx, py - cy)
            if dist <= best_dist:
                best_dist = dist
                best_idx = i
        return best_idx

    def _on_motion(self, _ctrl: Gtk.EventControllerMotion, x: float, y: float) -> None:
        if not self.interactive_enabled:
            return
        idx = self._find_nearest_point(x, y)
        if idx != self._hover_idx:
            self._hover_idx = idx
            self.set_cursor(
                Gdk.Cursor.new_from_name("grab") if idx is not None else None
            )
            self.queue_draw()

    def _on_leave(self, _ctrl: Gtk.EventControllerMotion) -> None:
        if self._hover_idx is not None:
            self._hover_idx = None
            self.set_cursor(None)
            self.queue_draw()

    def _on_drag_begin(self, _gesture: Gtk.GestureDrag, start_x: float, start_y: float) -> None:
        if not self.interactive_enabled:
            return
        self._drag_start_x = start_x
        self._drag_start_y = start_y
        self._drag_idx = self._find_nearest_point(start_x, start_y, radius=18.0)
        if self._drag_idx is not None:
            self.set_cursor(Gdk.Cursor.new_from_name("grabbing"))

    def _on_drag_update(self, _gesture: Gtk.GestureDrag, offset_x: float, offset_y: float) -> None:
        if self._drag_idx is None or not self.interactive_enabled:
            return
        w, h = self.get_width(), self.get_height()
        t_raw, y_raw = self._px_to_data(
            self._drag_start_x + offset_x,
            self._drag_start_y + offset_y,
            w,
            h,
        )
        i = self._drag_idx
        lo_t = self.X_MIN if i == 0 else self.points[i - 1][0] + 2
        hi_t = self.X_MAX if i == len(self.points) - 1 else self.points[i + 1][0] - 2
        new_t = int(round(max(lo_t, min(hi_t, t_raw))))
        if self.mode == "fan":
            new_y = int(round(max(1.0, min(4.0, y_raw))))
        else:
            new_y = int(round(max(40.0, min(100.0, y_raw)) / 5.0) * 5)

        if self.points[i][0] != new_t or self.points[i][1] != new_y:
            self.points[i] = [new_t, new_y]
            self.queue_draw()

    def _on_drag_end(self, _gesture: Gtk.GestureDrag, _ox: float, _oy: float) -> None:
        if self._drag_idx is not None:
            self._drag_idx = None
            self.set_cursor(None)
            self.emit("curve-changed")
            self.queue_draw()

    def _on_left_press(
        self, _gesture: Gtk.GestureClick, n_press: int, x: float, y: float
    ) -> None:
        if not self.interactive_enabled or n_press != 2:
            return
        if len(self.points) >= 7:
            return
        if self._find_nearest_point(x, y, radius=16.0) is not None:
            return
        w, h = self.get_width(), self.get_height()
        t_raw, y_raw = self._px_to_data(x, y, w, h)
        new_t = int(round(max(self.X_MIN, min(self.X_MAX, t_raw))))
        if any(abs(p[0] - new_t) < 2 for p in self.points):
            return
        new_y = (
            int(round(max(1.0, min(4.0, y_raw))))
            if self.mode == "fan"
            else int(round(max(40.0, min(100.0, y_raw)) / 5.0) * 5)
        )
        self.points.append([new_t, new_y])
        self.points.sort(key=lambda p: p[0])
        self.emit("curve-changed")
        self.queue_draw()

    def _on_right_press(
        self, _gesture: Gtk.GestureClick, _n_press: int, x: float, y: float
    ) -> None:
        if not self.interactive_enabled or len(self.points) <= 2:
            return
        idx = self._find_nearest_point(x, y, radius=18.0)
        if idx is not None:
            self.points.pop(idx)
            self._hover_idx = None
            self.emit("curve-changed")
            self.queue_draw()

    def _on_draw(self, _area: Gtk.DrawingArea, cr: cairo.Context, w: int, h: int) -> None:
        dark = _is_dark()
        rx, ry, rw, rh = self._plot_rect(w, h)

        # Palette
        bg = (0.14, 0.14, 0.16, 1.0) if dark else (0.96, 0.96, 0.98, 1.0)
        grid = (1.0, 1.0, 1.0, 0.09) if dark else (0.0, 0.0, 0.0, 0.09)
        border = (1.0, 1.0, 1.0, 0.16) if dark else (0.0, 0.0, 0.0, 0.16)
        label_col = (0.82, 0.84, 0.88, 0.85) if dark else (0.22, 0.24, 0.28, 0.9)
        accent = (0.21, 0.52, 0.89) if self.mode == "fan" else (0.18, 0.72, 0.52)
        if not self.interactive_enabled:
            accent = (0.55, 0.57, 0.62)

        # Rounded plot background
        radius = 8.0
        cr.new_sub_path()
        cr.arc(rx + rw - radius, ry + radius, radius, -math.pi / 2, 0)
        cr.arc(rx + rw - radius, ry + rh - radius, radius, 0, math.pi / 2)
        cr.arc(rx + radius, ry + rh - radius, radius, math.pi / 2, math.pi)
        cr.arc(rx + radius, ry + radius, radius, math.pi, 3 * math.pi / 2)
        cr.close_path()
        cr.set_source_rgba(*bg)
        cr.fill_preserve()
        cr.set_source_rgba(*border)
        cr.set_line_width(1.0)
        cr.stroke()

        cr.select_font_face("Sans", cairo.FONT_SLANT_NORMAL, cairo.FONT_WEIGHT_NORMAL)
        cr.set_font_size(11.0)

        # Vertical grid (Temperature 30..90 step 10)
        for temp in range(30, 100, 10):
            gx, _ = self._data_to_px(temp, self.y_min, w, h)
            cr.set_source_rgba(*grid)
            cr.set_line_width(1.0)
            cr.move_to(gx, ry)
            cr.line_to(gx, ry + rh)
            cr.stroke()

            txt = f"{temp}°C"
            ext = cr.text_extents(txt)
            cr.set_source_rgba(*label_col)
            cr.move_to(gx - ext.width / 2.0, ry + rh + 18.0)
            cr.show_text(txt)

        # Horizontal grid
        y_ticks = (
            [(1, "Quiet"), (2, "Normal"), (3, "High"), (4, "Max")]
            if self.mode == "fan"
            else [(40, "40%"), (60, "60%"), (80, "80%"), (100, "100%")]
        )
        for yv, ylbl in y_ticks:
            _, gy = self._data_to_px(self.X_MIN, yv, w, h)
            cr.set_source_rgba(*grid)
            cr.set_line_width(1.0)
            cr.move_to(rx, gy)
            cr.line_to(rx + rw, gy)
            cr.stroke()

            ext = cr.text_extents(ylbl)
            cr.set_source_rgba(*label_col)
            cr.move_to(rx - ext.width - 10.0, gy + ext.height / 2.0)
            cr.show_text(ylbl)

        if not self.points:
            return

        # Build curve polyline from X_MIN to X_MAX
        coords: list[tuple[float, float]] = []
        first_x, first_y = self._data_to_px(self.X_MIN, self.points[0][1], w, h)
        coords.append((first_x, first_y))
        for t, yv in self.points:
            coords.append(self._data_to_px(t, yv, w, h))
        last_x, last_y = self._data_to_px(self.X_MAX, self.points[-1][1], w, h)
        coords.append((last_x, last_y))

        # Clip inside plot box for fill & curve
        cr.save()
        cr.rectangle(rx, ry, rw, rh)
        cr.clip()

        # Gradient fill under curve
        pat = cairo.LinearGradient(0, ry, 0, ry + rh)
        pat.add_color_stop_rgba(0.0, accent[0], accent[1], accent[2], 0.30)
        pat.add_color_stop_rgba(1.0, accent[0], accent[1], accent[2], 0.03)
        cr.move_to(coords[0][0], ry + rh)
        for cx, cy in coords:
            cr.line_to(cx, cy)
        cr.line_to(coords[-1][0], ry + rh)
        cr.close_path()
        cr.set_source(pat)
        cr.fill()

        # Curve stroke
        cr.set_source_rgba(accent[0], accent[1], accent[2], 0.95)
        cr.set_line_width(2.5)
        cr.move_to(*coords[0])
        for cx, cy in coords[1:]:
            cr.line_to(cx, cy)
        cr.stroke()

        # Live temperature vertical needle + operating point
        if self.live_temp_c is not None and self.live_temp_c > 0:
            ct = max(self.X_MIN, min(self.X_MAX, self.live_temp_c))
            cy_val = interpolate_curve(self.points, ct)
            if self.mode == "fan":
                cy_val = round(cy_val)
            lx, ly = self._data_to_px(ct, cy_val, w, h)

            cr.set_source_rgba(0.95, 0.45, 0.22, 0.75)
            cr.set_line_width(1.5)
            cr.set_dash([4.0, 4.0])
            cr.move_to(lx, ry)
            cr.line_to(lx, ry + rh)
            cr.stroke()
            cr.set_dash([])

            # Operating point marker
            cr.arc(lx, ly, 5.5, 0, 2 * math.pi)
            cr.set_source_rgba(0.95, 0.45, 0.22, 1.0)
            cr.fill()
            cr.arc(lx, ly, 2.5, 0, 2 * math.pi)
            cr.set_source_rgba(1.0, 1.0, 1.0, 1.0)
            cr.fill()

        cr.restore()

        # Control points + hover/drag tooltip
        for i, (t, yv) in enumerate(self.points):
            px, py = self._data_to_px(t, yv, w, h)
            active = i in (self._hover_idx, self._drag_idx)
            r = 7.5 if active else 5.5

            if active:
                cr.arc(px, py, r + 4.0, 0, 2 * math.pi)
                cr.set_source_rgba(accent[0], accent[1], accent[2], 0.25)
                cr.fill()

            cr.arc(px, py, r, 0, 2 * math.pi)
            cr.set_source_rgba(accent[0], accent[1], accent[2], 1.0)
            cr.fill()
            cr.arc(px, py, r - 2.2, 0, 2 * math.pi)
            cr.set_source_rgba(1.0, 1.0, 1.0, 0.95)
            cr.fill()

            if active:
                val_txt = FAN_TIER_NAMES.get(yv, str(yv)) if self.mode == "fan" else f"{yv}%"
                tip = f"{t}°C → {val_txt}"
                ext = cr.text_extents(tip)
                bx = min(w - ext.width - 14.0, max(rx + 4.0, px - ext.width / 2.0 - 6.0))
                by = max(4.0, py - 28.0)
                cr.set_source_rgba(0.1, 0.1, 0.12, 0.88)
                cr.rectangle(bx, by, ext.width + 12.0, 20.0)
                cr.fill()
                cr.set_source_rgba(1.0, 1.0, 1.0, 0.96)
                cr.move_to(bx + 6.0, by + 14.0)
                cr.show_text(tip)


class SparklineWidget(Gtk.DrawingArea):
    """Compact rolling live telemetry sparkline (last 60 samples)."""

    def __init__(
        self,
        unit: str = "°C",
        color: tuple[float, float, float] = (0.21, 0.52, 0.89),
        y_min: float = 20.0,
        y_max: float = 95.0,
        max_samples: int = 60,
    ) -> None:
        super().__init__()
        self.unit = unit
        self.color = color
        self.y_min = y_min
        self.y_max = y_max
        self.max_samples = max_samples
        self.samples: list[float] = []
        self.set_size_request(240, 86)
        self.set_hexpand(True)
        self.set_draw_func(self._on_draw)

    def push(self, value: float) -> None:
        self.samples.append(float(value))
        if len(self.samples) > self.max_samples:
            self.samples = self.samples[-self.max_samples :]
        self.queue_draw()

    def _on_draw(self, _area: Gtk.DrawingArea, cr: cairo.Context, w: int, h: int) -> None:
        dark = _is_dark()
        bg = (0.14, 0.14, 0.16, 1.0) if dark else (0.96, 0.96, 0.98, 1.0)
        border = (1.0, 1.0, 1.0, 0.12) if dark else (0.0, 0.0, 0.0, 0.12)
        text_col = (0.80, 0.82, 0.86, 0.78) if dark else (0.25, 0.27, 0.31, 0.8)

        pad = 6.0
        rw, rh = max(10.0, w - 2 * pad), max(10.0, h - 2 * pad)

        cr.rectangle(pad, pad, rw, rh)
        cr.set_source_rgba(*bg)
        cr.fill_preserve()
        cr.set_source_rgba(*border)
        cr.set_line_width(1.0)
        cr.stroke()

        if len(self.samples) < 2:
            return

        lo = min(self.y_min, min(self.samples))
        hi = max(self.y_max, max(self.samples))
        if hi - lo < 1.0:
            hi = lo + 1.0

        pts: list[tuple[float, float]] = []
        n = len(self.samples)
        for i, val in enumerate(self.samples):
            x = pad + (i / max(1, self.max_samples - 1)) * rw
            # Right-align recent samples
            offset = (self.max_samples - n) / max(1, self.max_samples - 1) * rw
            x = pad + offset + (i / max(1, self.max_samples - 1)) * rw
            ny = (val - lo) / (hi - lo)
            y = pad + (1.0 - max(0.0, min(1.0, ny))) * (rh - 8.0) + 4.0
            pts.append((x, y))

        r, g, b = self.color
        pat = cairo.LinearGradient(0, pad, 0, pad + rh)
        pat.add_color_stop_rgba(0.0, r, g, b, 0.28)
        pat.add_color_stop_rgba(1.0, r, g, b, 0.02)

        cr.move_to(pts[0][0], pad + rh)
        for px, py in pts:
            cr.line_to(px, py)
        cr.line_to(pts[-1][0], pad + rh)
        cr.close_path()
        cr.set_source(pat)
        cr.fill()

        cr.set_source_rgba(r, g, b, 0.95)
        cr.set_line_width(2.0)
        cr.move_to(*pts[0])
        for px, py in pts[1:]:
            cr.line_to(px, py)
        cr.stroke()

        # Current value badge in top-left
        cr.select_font_face("Sans", cairo.FONT_SLANT_NORMAL, cairo.FONT_WEIGHT_BOLD)
        cr.set_font_size(11.0)
        cr.set_source_rgba(*text_col)
        cur_txt = f"Now: {self.samples[-1]:.1f} {self.unit}  (Peak: {max(self.samples):.1f})"
        cr.move_to(pad + 8.0, pad + 16.0)
        cr.show_text(cur_txt)
