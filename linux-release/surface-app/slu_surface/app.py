"""Native GNOME GTK4 + Libadwaita Surface Control Application."""

from __future__ import annotations

import copy
import json
import shutil
import subprocess
import sys
import threading
from typing import Any, Callable

import gi

gi.require_version("Adw", "1")
gi.require_version("Gtk", "4.0")
gi.require_version("Gio", "2.0")
gi.require_version("GLib", "2.0")
from gi.repository import Adw, Gdk, Gio, GLib, Gtk  # noqa: E402

from . import APP_ID, BUS_NAME, OBJECT_PATH, __version__
from .config import (
    DEFAULT_CONFIG,
    ECORE_HW_MAX_MHZ,
    ECORE_HW_MIN_MHZ,
    GPU_HW_MAX_MHZ,
    GPU_HW_MIN_MHZ,
    PCORE_HW_MAX_MHZ,
    PCORE_HW_MIN_MHZ,
    PRESETS,
    VALID_CURVE_SENSORS,
    VALID_FAN_MODES,
    VALID_GOVERNORS,
    VALID_PROFILES,
)
from .curve_editor import CurveEditorWidget, SparklineWidget

APP_CSS = """
.kpi-card {
    background-color: alpha(@card_bg_color, 0.95);
    border-radius: 12px;
    padding: 14px 16px;
    border: 1px solid alpha(@borders, 0.7);
}
.kpi-title {
    font-size: 0.82em;
    font-weight: 600;
    opacity: 0.72;
}
.kpi-value {
    font-size: 1.55em;
    font-weight: 800;
    font-feature-settings: "tnum";
}
.kpi-sub {
    font-size: 0.80em;
    opacity: 0.70;
}
.pill-badge {
    border-radius: 999px;
    padding: 3px 10px;
    font-size: 0.82em;
    font-weight: 700;
}
.pill-ok {
    background-color: alpha(#2ec27e, 0.20);
    color: #26a269;
}
.pill-warn {
    background-color: alpha(#e5a50a, 0.22);
    color: #c68600;
}
.pill-hot {
    background-color: alpha(#e01b24, 0.22);
    color: #e01b24;
}
.pill-accent {
    background-color: alpha(@accent_bg_color, 0.18);
    color: @accent_color;
}
.mono-num {
    font-family: monospace;
    font-feature-settings: "tnum";
}
"""

PROFILE_LABELS = [
    ("low-power", "Low Power (Battery Saver)"),
    ("balanced", "Balanced (Normal)"),
    ("balanced-performance", "Better Performance"),
    ("performance", "Best Performance"),
]

FAN_MODE_LABELS = [
    ("linked", "Linked to EC Profile"),
    ("quiet", "Quiet (EC Tier 1)"),
    ("normal", "Normal (EC Tier 2)"),
    ("high", "High (EC Tier 3)"),
    ("max", "Max (EC Tier 4)"),
]

SENSOR_LABELS = [
    ("soc_max", "SoC Peak Temperature (acpitz)"),
    ("gpu", "Blackwell GB20B GPU Temperature"),
    ("chassis_max", "Surface Chassis Peak (SAM I_RTS/I_VTS)"),
]


class SurfaceWindow(Adw.ApplicationWindow):
    def __init__(self, app: Adw.Application) -> None:
        super().__init__(application=app, title="Surface")
        self.set_default_size(1100, 760)
        self.set_size_request(760, 560)

        self.proxy: Gio.DBusProxy | None = None
        self.cfg: dict[str, Any] = copy.deepcopy(DEFAULT_CONFIG)
        self.last_telemetry: dict[str, Any] = {}
        self._syncing = False
        self._dirty = False
        self._poll_in_flight = False
        self._oled_timer_id: int = 0
        self._pending_oled_pct: int | None = None

        self._build_ui()
        self._connect_daemon_async()

        # Poll telemetry every 2 seconds (strictly async, never blocks GTK main loop)
        GLib.timeout_add(2000, self._on_poll_timer)

    def _connect_daemon_async(self) -> None:
        Gio.DBusProxy.new_for_bus(
            Gio.BusType.SYSTEM,
            Gio.DBusProxyFlags.NONE,
            None,
            BUS_NAME,
            OBJECT_PATH,
            BUS_NAME,
            None,
            self._on_proxy_ready,
        )

    def _on_proxy_ready(self, _source: Any, result: Gio.AsyncResult) -> None:
        try:
            proxy = Gio.DBusProxy.new_for_bus_finish(result)
            if proxy.get_name_owner() is not None:
                self.proxy = proxy
                self._load_initial_state()
                return
        except Exception:
            pass
        self.proxy = None
        self._set_connection_badge(False)

    def _call_daemon_async(
        self,
        method: str,
        params: GLib.Variant | None = None,
        callback: Callable[[Any, str | None], None] | None = None,
        timeout_ms: int = 10000,
    ) -> None:
        if self.proxy is None:
            if callback:
                callback(None, "Daemon offline")
            return

        def _done(proxy: Gio.DBusProxy, res: Gio.AsyncResult) -> None:
            try:
                val = proxy.call_finish(res).unpack()
                if callback:
                    callback(val, None)
            except Exception as exc:
                if callback:
                    callback(None, str(exc))

        self.proxy.call(
            method,
            params,
            Gio.DBusCallFlags.NONE,
            timeout_ms,
            None,
            _done,
        )

    def _show_toast(self, text: str) -> None:
        toast = Adw.Toast.new(text)
        toast.set_timeout(3)
        self.toast_overlay.add_toast(toast)

    # ---------------- UI Construction ----------------

    def _build_ui(self) -> None:
        self.toast_overlay = Adw.ToastOverlay()
        self.set_content(self.toast_overlay)

        self.split = Adw.NavigationSplitView()
        self.toast_overlay.set_child(self.split)

        # ---- Sidebar ----
        sidebar_toolbar = Adw.ToolbarView()
        sidebar_hdr = Adw.HeaderBar()
        sidebar_hdr.set_title_widget(Adw.WindowTitle.new("Surface", "Laptop Ultra N1X"))
        sidebar_toolbar.add_top_bar(sidebar_hdr)

        self.nav_list = Gtk.ListBox()
        self.nav_list.add_css_class("navigation-sidebar")
        self.nav_list.set_selection_mode(Gtk.SelectionMode.SINGLE)

        self.nav_items = [
            ("overview", "Overview", "computer-symbolic"),
            ("ec_curves", "EC & Curves", "weather-windy-symbolic"),
            ("cpu_gpu", "CPU & GPU", "applications-engineering-symbolic"),
            ("battery_typec", "Battery & Type-C", "battery-good-symbolic"),
            ("peripherals", "Peripherals", "input-keyboard-symbolic"),
            ("system", "System", "emblem-system-symbolic"),
        ]
        for key, label, icon_name in self.nav_items:
            row = Gtk.ListBoxRow()
            row.page_key = key  # type: ignore[attr-defined]
            box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=12)
            box.set_margin_top(10)
            box.set_margin_bottom(10)
            box.set_margin_start(10)
            box.set_margin_end(10)
            img = Gtk.Image.new_from_icon_name(icon_name)
            lbl = Gtk.Label(label=label, xalign=0)
            box.append(img)
            box.append(lbl)
            row.set_child(box)
            self.nav_list.append(row)

        self.nav_list.connect("row-selected", self._on_nav_selected)
        sidebar_scroll = Gtk.ScrolledWindow()
        sidebar_scroll.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        sidebar_scroll.set_child(self.nav_list)
        sidebar_toolbar.set_content(sidebar_scroll)

        sidebar_page = Adw.NavigationPage.new(sidebar_toolbar, "Surface")
        self.split.set_sidebar(sidebar_page)

        # ---- Content Area ----
        content_toolbar = Adw.ToolbarView()
        self.content_hdr = Adw.HeaderBar()
        self.content_title = Adw.WindowTitle.new("Overview", "Live hardware telemetry & presets")
        self.content_hdr.set_title_widget(self.content_title)

        # Status pill + Apply button in header bar
        self.status_badge = Gtk.Label(label="Connecting…")
        self.status_badge.add_css_class("pill-badge")
        self.status_badge.add_css_class("pill-accent")
        self.content_hdr.pack_start(self.status_badge)

        self.apply_btn = Gtk.Button(label="Apply Changes")
        self.apply_btn.add_css_class("suggested-action")
        self.apply_btn.set_sensitive(False)
        self.apply_btn.connect("clicked", self._on_apply_clicked)
        self.content_hdr.pack_end(self.apply_btn)

        self.reset_hdr_btn = Gtk.Button(label="Reset to Default")
        self.reset_hdr_btn.set_tooltip_text(
            "Restore stock Surface Laptop Ultra N1X defaults (Balanced profile, 80% battery limit, unlocked clocks)"
        )
        self.reset_hdr_btn.connect("clicked", self._on_reset_defaults_clicked)
        self.content_hdr.pack_end(self.reset_hdr_btn)

        content_toolbar.add_top_bar(self.content_hdr)

        self.stack = Gtk.Stack()
        self.stack.set_transition_type(Gtk.StackTransitionType.CROSSFADE)
        self.stack.set_transition_duration(150)

        self.stack.add_named(self._build_overview_page(), "overview")
        self.stack.add_named(self._build_ec_curves_page(), "ec_curves")
        self.stack.add_named(self._build_cpu_gpu_page(), "cpu_gpu")
        self.stack.add_named(self._build_battery_typec_page(), "battery_typec")
        self.stack.add_named(self._build_peripherals_page(), "peripherals")
        self.stack.add_named(self._build_system_page(), "system")

        content_toolbar.set_content(self.stack)
        content_page = Adw.NavigationPage.new(content_toolbar, "Overview")
        self.split.set_content(content_page)

        # Select Overview by default
        first_row = self.nav_list.get_row_at_index(0)
        if first_row:
            self.nav_list.select_row(first_row)

    def _on_nav_selected(self, _listbox: Gtk.ListBox, row: Gtk.ListBoxRow | None) -> None:
        if row is None:
            return
        key = getattr(row, "page_key", "overview")
        subtitles = {
            "overview": ("Overview", "Live hardware telemetry & one-click presets"),
            "ec_curves": ("EC & Thermal Curves", "Surface SAM EC profile, fan tiers & custom curves"),
            "cpu_gpu": ("CPU & GPU (N1X)", "Cortex-X925/A725 CPPC & Blackwell GB20B clocks"),
            "battery_typec": ("Battery & Type-C", "SAM Smart Charging, UCSI PD ports & USB4"),
            "peripherals": ("Peripherals", "Keyboard backlight, OLED, ALS, touchpad & audio"),
            "system": ("System", "Boot persistence, defaults & hardware diagnostics"),
        }
        title, sub = subtitles.get(key, ("Surface", ""))
        self.content_title.set_title(title)
        self.content_title.set_subtitle(sub)
        self.stack.set_visible_child_name(key)

    def _mark_dirty(self, dirty: bool = True) -> None:
        self._dirty = dirty
        self.apply_btn.set_sensitive(dirty)

    # ---------------- Page 1: Overview ----------------

    def _make_kpi_card(self, title: str) -> tuple[Gtk.Box, Gtk.Label, Gtk.Label]:
        card = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=4)
        card.add_css_class("kpi-card")
        card.set_hexpand(True)

        t_lbl = Gtk.Label(label=title, xalign=0)
        t_lbl.add_css_class("kpi-title")
        v_lbl = Gtk.Label(label="—", xalign=0)
        v_lbl.add_css_class("kpi-value")
        s_lbl = Gtk.Label(label=" ", xalign=0)
        s_lbl.add_css_class("kpi-sub")
        s_lbl.set_ellipsize(3)  # Pango.EllipsizeMode.END

        card.append(t_lbl)
        card.append(v_lbl)
        card.append(s_lbl)
        return card, v_lbl, s_lbl

    def _build_overview_page(self) -> Gtk.Widget:
        page = Adw.PreferencesPage()

        # Hero hardware strip
        hero_group = Adw.PreferencesGroup()
        self.hero_row = Adw.ActionRow(
            title="Microsoft Surface Laptop Ultra",
            subtitle="SAM EC Firmware: —  •  Kernel: —",
        )
        self.hero_profile_badge = Gtk.Label(label="Balanced")
        self.hero_profile_badge.add_css_class("pill-badge")
        self.hero_profile_badge.add_css_class("pill-accent")
        self.hero_profile_badge.set_valign(Gtk.Align.CENTER)
        self.hero_row.add_suffix(self.hero_profile_badge)
        hero_group.add(self.hero_row)
        page.add(hero_group)

        # KPI Cards grid
        kpi_group = Adw.PreferencesGroup(title="Live Telemetry")
        kpi_grid = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10)
        kpi_grid.set_homogeneous(True)

        c1, self.kpi_soc_val, self.kpi_soc_sub = self._make_kpi_card("SoC Peak Temp")
        c2, self.kpi_gpu_val, self.kpi_gpu_sub = self._make_kpi_card("Blackwell GPU")
        c3, self.kpi_fan_val, self.kpi_fan_sub = self._make_kpi_card("SAM EC Fan")
        c4, self.kpi_bat_val, self.kpi_bat_sub = self._make_kpi_card("Battery")
        for c in (c1, c2, c3, c4):
            kpi_grid.append(c)
        kpi_group.add(kpi_grid)

        # Dual Sparklines
        spark_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10)
        spark_box.set_homogeneous(True)
        spark_box.set_margin_top(10)

        s1_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=4)
        s1_lbl = Gtk.Label(label="SoC Peak Temperature History", xalign=0)
        s1_lbl.add_css_class("kpi-title")
        self.spark_temp = SparklineWidget(unit="°C", color=(0.90, 0.38, 0.18), y_min=25.0, y_max=90.0)
        s1_box.append(s1_lbl)
        s1_box.append(self.spark_temp)

        s2_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=4)
        s2_lbl = Gtk.Label(label="Blackwell GPU Power Draw", xalign=0)
        s2_lbl.add_css_class("kpi-title")
        self.spark_gpu_w = SparklineWidget(unit="W", color=(0.18, 0.68, 0.48), y_min=0.0, y_max=45.0)
        s2_box.append(s2_lbl)
        s2_box.append(self.spark_gpu_w)

        spark_box.append(s1_box)
        spark_box.append(s2_box)
        kpi_group.add(spark_box)
        page.add(kpi_group)

        # Presets group
        preset_group = Adw.PreferencesGroup(
            title="Hardware Performance Presets",
            description="Applies EC thermal profile, fan curve, CPPC EPP/clocks, and GPU limits in one click.",
        )
        preset_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        preset_box.set_homogeneous(True)
        self.preset_buttons: dict[str, Gtk.Button] = {}
        for key in ("silent", "balanced", "performance", "max_cooling"):
            meta = PRESETS[key]
            btn = Gtk.Button()
            b_inner = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2)
            b_inner.set_margin_top(6)
            b_inner.set_margin_bottom(6)
            lbl = Gtk.Label(label=meta["label"])
            lbl.add_css_class("heading")
            b_inner.append(lbl)
            btn.set_child(b_inner)
            btn.set_tooltip_text(meta["description"])
            btn.connect("clicked", self._on_preset_clicked, key)
            self.preset_buttons[key] = btn
            preset_box.append(btn)
        preset_group.add(preset_box)
        page.add(preset_group)

        # Quick toggles
        quick_group = Adw.PreferencesGroup(title="Quick Controls")

        self.quick_bat80_row = Adw.SwitchRow(
            title="80% Battery Health Limit",
            subtitle="Caps Surface SAM charging at 80% to extend Li-ion lifespan",
        )
        self.quick_bat80_row.connect("notify::active", self._on_quick_bat80_toggled)
        quick_group.add(self.quick_bat80_row)

        kbd_row = Adw.ActionRow(
            title="Keyboard Backlight",
            subtitle="Surface I2C-HID keyboard illumination (045E:0CC7)",
        )
        self.quick_kbd_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL)
        self.quick_kbd_box.add_css_class("linked")
        self.quick_kbd_box.set_valign(Gtk.Align.CENTER)
        self.quick_kbd_btns: list[Gtk.ToggleButton] = []
        grp_head: Gtk.ToggleButton | None = None
        for idx, name in enumerate(("Off", "Low", "Med", "High")):
            tb = Gtk.ToggleButton(label=name)
            if grp_head is not None:
                tb.set_group(grp_head)
            else:
                grp_head = tb
            tb.connect("toggled", self._on_kbd_bl_toggled, idx)
            self.quick_kbd_btns.append(tb)
            self.quick_kbd_box.append(tb)
        kbd_row.add_suffix(self.quick_kbd_box)
        quick_group.add(kbd_row)

        page.add(quick_group)
        return page

    # ---------------- Page 2: EC & Curves ----------------

    def _build_ec_curves_page(self) -> Gtk.Widget:
        page = Adw.PreferencesPage()

        # EC Profile group
        ec_group = Adw.PreferencesGroup(
            title="Surface SAM Embedded Controller (EC)",
            description="Controls the SAM TMP performance envelope (0x03/0x03) and FAN tier (0x05/0x0e).",
        )
        self.ec_profile_row = Adw.ComboRow(
            title="EC Thermal &amp; Performance Profile",
            subtitle="Writes /sys/firmware/acpi/platform_profile (synced with power-profiles-daemon)",
        )
        self.ec_profile_row.set_model(Gtk.StringList.new([lbl for _, lbl in PROFILE_LABELS]))
        self.ec_profile_row.connect("notify::selected", self._on_ec_widget_changed)
        ec_group.add(self.ec_profile_row)

        self.ec_fan_row = Adw.ComboRow(
            title="EC Fan Profile Override",
            subtitle="Decouple SAM FAN tier via /dev/surface/aggregator (used when custom curve is off)",
        )
        self.ec_fan_row.set_model(Gtk.StringList.new([lbl for _, lbl in FAN_MODE_LABELS]))
        self.ec_fan_row.connect("notify::selected", self._on_ec_widget_changed)
        ec_group.add(self.ec_fan_row)
        page.add(ec_group)

        # Curve automation settings
        curve_group = Adw.PreferencesGroup(
            title="Dynamic Thermal &amp; Fan Curve Controller",
            description="Closed-loop daemon controller: drag points to shape response, double-click to add, right-click to remove.",
        )
        self.curve_enable_row = Adw.SwitchRow(
            title="Enable Custom Thermal Curve",
            subtitle="Dynamically steps SAM EC fan tier based on live temperature",
        )
        self.curve_enable_row.connect("notify::active", self._on_curve_setting_changed)
        curve_group.add(self.curve_enable_row)

        self.curve_sensor_row = Adw.ComboRow(
            title="Temperature Sensor Source",
            subtitle="Sensor driving both fan and clock thermal curves",
        )
        self.curve_sensor_row.set_model(Gtk.StringList.new([lbl for _, lbl in SENSOR_LABELS]))
        self.curve_sensor_row.connect("notify::selected", self._on_curve_setting_changed)
        curve_group.add(self.curve_sensor_row)

        self.curve_hyst_row = Adw.SpinRow.new_with_range(0.5, 10.0, 0.5)
        self.curve_hyst_row.set_digits(1)
        self.curve_hyst_row.set_title("Cooldown Hysteresis (°C)")
        self.curve_hyst_row.set_subtitle("Prevents fan hunting when temperature hovers near a tier threshold")
        self.curve_hyst_row.connect("notify::value", self._on_curve_setting_changed)
        curve_group.add(self.curve_hyst_row)

        self.curve_status_row = Adw.ActionRow(
            title="Active Curve State",
            subtitle="Custom curve inactive — using static EC fan setting",
        )
        self.curve_status_pill = Gtk.Label(label="Inactive")
        self.curve_status_pill.add_css_class("pill-badge")
        self.curve_status_pill.set_valign(Gtk.Align.CENTER)
        self.curve_status_row.add_suffix(self.curve_status_pill)
        curve_group.add(self.curve_status_row)

        # Fan curve canvas
        fan_curve_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
        fan_curve_box.set_margin_top(8)
        fc_hdr = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        fc_lbl = Gtk.Label(label="EC Fan Tier Curve (Temperature °C → Quiet / Normal / High / Max)", xalign=0)
        fc_lbl.add_css_class("heading")
        fc_lbl.set_hexpand(True)
        fc_reset = Gtk.Button(label="Reset Curve")
        fc_reset.connect("clicked", self._on_reset_fan_curve)
        fc_hdr.append(fc_lbl)
        fc_hdr.append(fc_reset)
        self.fan_curve_editor = CurveEditorWidget(mode="fan")
        self.fan_curve_editor.connect("curve-changed", self._on_curve_points_changed)
        fan_curve_box.append(fc_hdr)
        fan_curve_box.append(self.fan_curve_editor)
        curve_group.add(fan_curve_box)

        # Clock scaling curve
        self.clock_curve_enable_row = Adw.SwitchRow(
            title="Enable Thermal Clock-Scaling Curve",
            subtitle="Smoothly scales CPU &amp; GPU max frequency caps under high sustained temperatures",
        )
        self.clock_curve_enable_row.connect("notify::active", self._on_curve_setting_changed)
        curve_group.add(self.clock_curve_enable_row)

        clk_curve_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
        clk_curve_box.set_margin_top(6)
        cc_hdr = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        cc_lbl = Gtk.Label(label="CPU / GPU Clock Scale Curve (Temperature °C → 40%–100% Envelope)", xalign=0)
        cc_lbl.add_css_class("heading")
        cc_lbl.set_hexpand(True)
        cc_reset = Gtk.Button(label="Reset Curve")
        cc_reset.connect("clicked", self._on_reset_clock_curve)
        cc_hdr.append(cc_lbl)
        cc_hdr.append(cc_reset)
        self.clock_curve_editor = CurveEditorWidget(mode="clock")
        self.clock_curve_editor.connect("curve-changed", self._on_curve_points_changed)
        clk_curve_box.append(cc_hdr)
        clk_curve_box.append(self.clock_curve_editor)
        curve_group.add(clk_curve_box)

        page.add(curve_group)

        # Live Thermal Sensors Table
        self.sensors_group = Adw.PreferencesGroup(
            title="Live Thermal &amp; Fan Telemetry",
            description="11 Surface SAM chassis/VRM sensors (surface_thermal), 8 SoC zones (acpitz), and Wi-Fi.",
        )
        self.sensor_rows: dict[str, tuple[Adw.ActionRow, Gtk.Label]] = {}
        page.add(self.sensors_group)

        return page

    # ---------------- Page 3: CPU & GPU ----------------

    def _build_cpu_gpu_page(self) -> Gtk.Widget:
        page = Adw.PreferencesPage()

        # CPU CPPC general
        cpu_gen = Adw.PreferencesGroup(
            title="NVIDIA N1X CPU — ACPI CPPC Control",
            description="20 ARM64 cores: 10× Cortex-X925 P-Cores (1.38–4.00 GHz) + 10× Cortex-A725 E-Cores (0.34–2.81 GHz).",
        )
        self.cpu_gov_row = Adw.ComboRow(
            title="Frequency Governor",
            subtitle="Applied across all 20 CPPC policies",
        )
        self.cpu_gov_row.set_model(Gtk.StringList.new(list(VALID_GOVERNORS)))
        self.cpu_gov_row.connect("notify::selected", self._on_cpu_widget_changed)
        cpu_gen.add(self.cpu_gov_row)

        self.cpu_auto_row = Adw.SwitchRow(
            title="CPPC Autonomous Selection (auto_select)",
            subtitle="Allows hardware firmware P-state selection within your Min/Max bounds",
        )
        self.cpu_auto_row.connect("notify::active", self._on_cpu_widget_changed)
        cpu_gen.add(self.cpu_auto_row)

        epp_row = Adw.ActionRow(
            title="Energy Performance Preference (EPP)",
            subtitle="0 = Maximum Performance  •  127 = Balanced  •  255 = Maximum Efficiency",
        )
        epp_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        epp_box.set_valign(Gtk.Align.CENTER)
        self.cpu_epp_scale = Gtk.Scale.new_with_range(Gtk.Orientation.HORIZONTAL, 0, 255, 1)
        self.cpu_epp_scale.set_size_request(200, -1)
        self.cpu_epp_scale.set_draw_value(False)
        self.cpu_epp_scale.connect("value-changed", self._on_cpu_epp_changed)
        self.cpu_epp_val_lbl = Gtk.Label(label="127")
        self.cpu_epp_val_lbl.add_css_class("mono-num")
        self.cpu_epp_val_lbl.set_width_chars(4)
        epp_box.append(self.cpu_epp_scale)
        epp_box.append(self.cpu_epp_val_lbl)
        epp_row.add_suffix(epp_box)
        cpu_gen.add(epp_row)
        page.add(cpu_gen)

        # P-Core cluster
        p_group = Adw.PreferencesGroup(title="Cortex-X925 Performance Cluster (10 Cores)")
        self.pcore_live_row = Adw.ActionRow(title="Current Frequency", subtitle="Avg — MHz  •  Peak — MHz")
        p_group.add(self.pcore_live_row)

        self.pcore_min_row = Adw.SpinRow.new_with_range(PCORE_HW_MIN_MHZ, PCORE_HW_MAX_MHZ, 50)
        self.pcore_min_row.set_title("Minimum Frequency (MHz)")
        self.pcore_min_row.connect("notify::value", self._on_cpu_widget_changed)
        p_group.add(self.pcore_min_row)

        self.pcore_max_row = Adw.SpinRow.new_with_range(PCORE_HW_MIN_MHZ, PCORE_HW_MAX_MHZ, 50)
        self.pcore_max_row.set_title("Maximum Frequency Cap (MHz)")
        self.pcore_max_row.connect("notify::value", self._on_cpu_widget_changed)
        p_group.add(self.pcore_max_row)
        page.add(p_group)

        # E-Core cluster
        e_group = Adw.PreferencesGroup(title="Cortex-A725 Efficiency Cluster (10 Cores)")
        self.ecore_live_row = Adw.ActionRow(title="Current Frequency", subtitle="Avg — MHz  •  Peak — MHz")
        e_group.add(self.ecore_live_row)

        self.ecore_min_row = Adw.SpinRow.new_with_range(ECORE_HW_MIN_MHZ, ECORE_HW_MAX_MHZ, 50)
        self.ecore_min_row.set_title("Minimum Frequency (MHz)")
        self.ecore_min_row.connect("notify::value", self._on_cpu_widget_changed)
        e_group.add(self.ecore_min_row)

        self.ecore_max_row = Adw.SpinRow.new_with_range(ECORE_HW_MIN_MHZ, ECORE_HW_MAX_MHZ, 50)
        self.ecore_max_row.set_title("Maximum Frequency Cap (MHz)")
        self.ecore_max_row.connect("notify::value", self._on_cpu_widget_changed)
        e_group.add(self.ecore_max_row)
        page.add(e_group)

        # Blackwell GB20B GPU
        gpu_group = Adw.PreferencesGroup(
            title="NVIDIA Blackwell GB20B iGPU (10de:2e03)",
            description="6144-core unified-memory RTX GPU (300–3003 MHz).",
        )
        self.gpu_live_row = Adw.ActionRow(title="Live GPU State", subtitle="—")
        gpu_group.add(self.gpu_live_row)

        self.gpu_lock_row = Adw.SwitchRow(
            title="Lock GPU Graphics Clock Range",
            subtitle="Applies nvidia-smi -lgc min,max (disable to restore dynamic full range)",
        )
        self.gpu_lock_row.connect("notify::active", self._on_gpu_widget_changed)
        gpu_group.add(self.gpu_lock_row)

        self.gpu_min_row = Adw.SpinRow.new_with_range(GPU_HW_MIN_MHZ, GPU_HW_MAX_MHZ, 50)
        self.gpu_min_row.set_title("GPU Min Clock (MHz)")
        self.gpu_min_row.connect("notify::value", self._on_gpu_widget_changed)
        gpu_group.add(self.gpu_min_row)

        self.gpu_max_row = Adw.SpinRow.new_with_range(GPU_HW_MIN_MHZ, GPU_HW_MAX_MHZ, 50)
        self.gpu_max_row.set_title("GPU Max Clock (MHz)")
        self.gpu_max_row.connect("notify::value", self._on_gpu_widget_changed)
        gpu_group.add(self.gpu_max_row)

        self.gpu_pm_row = Adw.ComboRow(
            title="PCI Runtime Power Management",
            subtitle="'Always On' prevents Wayland frame hitching on Zero-FB GB20B",
        )
        self.gpu_pm_row.set_model(Gtk.StringList.new(["Always On (Recommended)", "Auto (Runtime PM)"]))
        self.gpu_pm_row.connect("notify::selected", self._on_gpu_widget_changed)
        gpu_group.add(self.gpu_pm_row)
        page.add(gpu_group)

        # DRIPS stats
        drips_group = Adw.PreferencesGroup(title="SoC Deep Sleep Telemetry (NVDA6210 mtk_pwrap)")
        self.drips_row = Adw.ActionRow(title="Standby-DRIPS Residency", subtitle="—")
        drips_group.add(self.drips_row)
        page.add(drips_group)

        return page

    # ---------------- Page 4: Battery & Type-C ----------------

    def _build_battery_typec_page(self) -> Gtk.Widget:
        page = Adw.PreferencesPage()

        bat_group = Adw.PreferencesGroup(
            title="Surface SAM Smart Charging (BAT1)",
            description="Hardware-enforced charge threshold stored in the Surface System Aggregator Module.",
        )
        self.bat_mode_row = Adw.ComboRow(
            title="Charging Mode",
            subtitle="Adaptive charges to 100% with SAM health optimization; Custom stops at your threshold",
        )
        self.bat_mode_row.set_model(Gtk.StringList.new(["Adaptive (100%)", "Custom Limit"]))
        self.bat_mode_row.connect("notify::selected", self._on_bat_widget_changed)
        bat_group.add(self.bat_mode_row)

        lim_row = Adw.ActionRow(
            title="Charge End Threshold",
            subtitle="Stops charging once battery reaches this percentage",
        )
        lim_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        lim_box.set_valign(Gtk.Align.CENTER)
        self.bat_limit_scale = Gtk.Scale.new_with_range(Gtk.Orientation.HORIZONTAL, 50, 100, 5)
        self.bat_limit_scale.set_size_request(180, -1)
        self.bat_limit_scale.set_draw_value(False)
        self.bat_limit_scale.connect("value-changed", self._on_bat_limit_changed)
        self.bat_limit_lbl = Gtk.Label(label="80%")
        self.bat_limit_lbl.add_css_class("mono-num")
        self.bat_limit_lbl.set_width_chars(5)
        b80 = Gtk.Button(label="80%")
        b80.connect("clicked", lambda _b: self._set_bat_quick(80))
        b100 = Gtk.Button(label="100%")
        b100.connect("clicked", lambda _b: self._set_bat_quick(100))
        lim_box.append(self.bat_limit_scale)
        lim_box.append(self.bat_limit_lbl)
        lim_box.append(b80)
        lim_box.append(b100)
        lim_row.add_suffix(lim_box)
        bat_group.add(lim_row)

        self.bat_health_row = Adw.ActionRow(title="Battery Health &amp; Telemetry", subtitle="—")
        bat_group.add(self.bat_health_row)
        page.add(bat_group)

        # Type-C UCSI ports
        self.typec_group = Adw.PreferencesGroup(
            title="USB Type-C UCSI Ports (SAM HID 045e:0c97) &amp; USB4",
            description="Live power delivery negotiation and host router status.",
        )
        self.typec_rows: dict[str, tuple[Adw.ActionRow, Gtk.Label]] = {}
        self.usb4_row = Adw.ActionRow(title="USB4 / Thunderbolt Host Routers (NVDA8100)", subtitle="—")
        self.typec_group.add(self.usb4_row)
        page.add(self.typec_group)

        return page

    # ---------------- Page 5: Peripherals ----------------

    def _build_peripherals_page(self) -> Gtk.Widget:
        page = Adw.PreferencesPage()

        # Keyboard & Display Illumination
        illum_group = Adw.PreferencesGroup(title="Illumination &amp; Ambient Light")

        kbd_row = Adw.ActionRow(
            title="Keyboard Backlight (045E:0CC7)",
            subtitle="4 hardware brightness levels (0 / 3 / 6 / 12 via Output Report 0xD5)",
        )
        kbd_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL)
        kbd_box.add_css_class("linked")
        kbd_box.set_valign(Gtk.Align.CENTER)
        self.periph_kbd_btns: list[Gtk.ToggleButton] = []
        head: Gtk.ToggleButton | None = None
        for idx, name in enumerate(("Off", "Low", "Med", "High")):
            tb = Gtk.ToggleButton(label=name)
            if head is not None:
                tb.set_group(head)
            else:
                head = tb
            tb.connect("toggled", self._on_kbd_bl_toggled, idx)
            self.periph_kbd_btns.append(tb)
            kbd_box.append(tb)
        kbd_row.add_suffix(kbd_box)
        illum_group.add(kbd_row)

        oled_row = Adw.ActionRow(
            title="OLED Display Backlight (nvidia_0)",
            subtitle="eDP 1.5 DPCD luminance control",
        )
        oled_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        oled_box.set_valign(Gtk.Align.CENTER)
        self.oled_scale = Gtk.Scale.new_with_range(Gtk.Orientation.HORIZONTAL, 5, 100, 1)
        self.oled_scale.set_size_request(200, -1)
        self.oled_scale.set_draw_value(False)
        self.oled_scale.connect("value-changed", self._on_oled_changed)
        self.oled_val_lbl = Gtk.Label(label="40%")
        self.oled_val_lbl.add_css_class("mono-num")
        self.oled_val_lbl.set_width_chars(5)
        oled_box.append(self.oled_scale)
        oled_box.append(self.oled_val_lbl)
        oled_row.add_suffix(oled_box)
        illum_group.add(oled_row)

        self.als_row = Adw.ActionRow(
            title="Ambient Light Sensor (SPI Sensor Hub MSFW1111)",
            subtitle="Reading IIO ALS…",
        )
        illum_group.add(self.als_row)
        page.add(illum_group)

        # Touchpad settings via GSettings
        tp_group = Adw.PreferencesGroup(
            title="Elan Haptic Precision Touchpad (04F3:3358)",
            description="GNOME libinput touchpad preferences (paired with internal keyboard 045E:0CC7 for DWT).",
        )
        self._tp_settings: Gio.Settings | None = None
        try:
            self._tp_settings = Gio.Settings.new("org.gnome.desktop.peripherals.touchpad")
        except Exception:
            self._tp_settings = None

        self.tp_tap_row = Adw.SwitchRow(title="Tap to Click")
        self.tp_nat_row = Adw.SwitchRow(title="Natural Scrolling")
        self.tp_dwt_row = Adw.SwitchRow(title="Disable While Typing")
        if self._tp_settings is not None:
            self._tp_settings.bind("tap-to-click", self.tp_tap_row, "active", Gio.SettingsBindFlags.DEFAULT)
            self._tp_settings.bind("natural-scroll", self.tp_nat_row, "active", Gio.SettingsBindFlags.DEFAULT)
            self._tp_settings.bind(
                "disable-while-typing", self.tp_dwt_row, "active", Gio.SettingsBindFlags.DEFAULT
            )
        else:
            for r in (self.tp_tap_row, self.tp_nat_row, self.tp_dwt_row):
                r.set_sensitive(False)
        tp_group.add(self.tp_tap_row)
        tp_group.add(self.tp_nat_row)
        tp_group.add(self.tp_dwt_row)
        page.add(tp_group)

        # Audio quick controls (PipeWire wpctl)
        aud_group = Adw.PreferencesGroup(
            title="SoundWire Audio (MT8901 + 2× RT1320 + RT721)",
            description="Quick PipeWire levels for Quad Speakers and Internal Studio Microphones.",
        )
        self.spk_scale = self._add_audio_slider(aud_group, "Speaker Volume", "@DEFAULT_AUDIO_SINK@")
        self.mic_scale = self._add_audio_slider(aud_group, "Studio Microphone Gain", "@DEFAULT_AUDIO_SOURCE@")
        page.add(aud_group)

        return page

    def _add_audio_slider(
        self, group: Adw.PreferencesGroup, title: str, target: str
    ) -> Gtk.Scale:
        row = Adw.ActionRow(title=title)
        box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        box.set_valign(Gtk.Align.CENTER)
        scale = Gtk.Scale.new_with_range(Gtk.Orientation.HORIZONTAL, 0, 100, 2)
        scale.set_size_request(200, -1)
        scale.set_draw_value(False)
        lbl = Gtk.Label(label="—%")
        lbl.add_css_class("mono-num")
        lbl.set_width_chars(5)
        wpctl = shutil.which("wpctl")
        if wpctl:
            def _load_vol() -> None:
                try:
                    out = subprocess.run(
                        [wpctl, "get-volume", target], capture_output=True, text=True, timeout=1.5
                    ).stdout
                    for tok in out.split():
                        try:
                            pct = max(0, min(100, int(round(float(tok) * 100))))

                            def _apply_initial(p: int = pct) -> bool:
                                prev = self._syncing
                                self._syncing = True
                                scale.set_value(p)
                                lbl.set_text(f"{p}%")
                                self._syncing = prev
                                return False

                            GLib.idle_add(_apply_initial)
                            break
                        except ValueError:
                            continue
                except Exception:
                    pass

            threading.Thread(target=_load_vol, daemon=True).start()

            def _on_val(s: Gtk.Scale) -> None:
                v = int(round(s.get_value()))
                lbl.set_text(f"{v}%")
                if not self._syncing:
                    subprocess.Popen([wpctl, "set-volume", target, f"{v}%"])

            scale.connect("value-changed", _on_val)
        else:
            scale.set_sensitive(False)
        box.append(scale)
        box.append(lbl)
        row.add_suffix(box)
        group.add(row)
        return scale

    # ---------------- Page 6: System ----------------

    def _build_system_page(self) -> Gtk.Widget:
        page = Adw.PreferencesPage()

        persist_group = Adw.PreferencesGroup(
            title="Persistence &amp; Daemon",
            description=f"Surface Control v{__version__} • /etc/slu-surface/config.json • slu-surface-daemon.service",
        )
        self.boot_apply_row = Adw.SwitchRow(
            title="Apply Settings on Boot &amp; Resume",
            subtitle="Re-applies EC profile, curves, CPPC bounds, and GPU settings automatically",
        )
        self.boot_apply_row.connect("notify::active", self._on_generic_setting_changed)
        persist_group.add(self.boot_apply_row)

        reapply_row = Adw.ActionRow(
            title="Re-Apply Active Configuration Now",
            subtitle="Forces an immediate hardware sync across SAM EC, CPPC, and GPU",
        )
        reapply_btn = Gtk.Button(label="Re-Apply")
        reapply_btn.set_valign(Gtk.Align.CENTER)
        reapply_btn.connect("clicked", self._on_reapply_clicked)
        reapply_row.add_suffix(reapply_btn)
        persist_group.add(reapply_row)

        reset_row = Adw.ActionRow(
            title="Reset to Stock N1X Defaults",
            subtitle="Restores Balanced EC profile, 80% battery limit, full CPPC envelope, and disables custom curves",
        )
        reset_btn = Gtk.Button(label="Reset Defaults")
        reset_btn.add_css_class("destructive-action")
        reset_btn.set_valign(Gtk.Align.CENTER)
        reset_btn.connect("clicked", self._on_reset_defaults_clicked)
        reset_row.add_suffix(reset_btn)
        persist_group.add(reset_row)
        page.add(persist_group)

        diag_group = Adw.PreferencesGroup(title="Hardware Diagnostics")
        copy_row = Adw.ActionRow(
            title="Copy Live Diagnostics JSON",
            subtitle="Copies full SAM EC, thermal, CPPC, GPU, battery, and UCSI telemetry to clipboard",
        )
        copy_btn = Gtk.Button(label="Copy JSON")
        copy_btn.set_valign(Gtk.Align.CENTER)
        copy_btn.connect("clicked", self._on_copy_diag_clicked)
        copy_row.add_suffix(copy_btn)
        diag_group.add(copy_row)
        page.add(diag_group)

        return page

    # ---------------- State Sync & Event Handlers ----------------

    def _load_initial_state(self) -> None:
        def _on_cfg(res: Any, _err: str | None) -> None:
            if res is not None:
                try:
                    self.cfg = json.loads(res[0])
                except Exception:
                    pass
                self._apply_cfg_to_widgets()
            self._refresh_telemetry()

        self._call_daemon_async("GetConfig", None, _on_cfg)

    def _apply_cfg_to_widgets(self) -> None:
        self._syncing = True
        try:
            ec = self.cfg["ec"]
            if ec["platform_profile"] in VALID_PROFILES:
                self.ec_profile_row.set_selected(VALID_PROFILES.index(ec["platform_profile"]))
            if ec["fan_mode"] in VALID_FAN_MODES:
                self.ec_fan_row.set_selected(VALID_FAN_MODES.index(ec["fan_mode"]))

            curve = self.cfg["curve"]
            self.curve_enable_row.set_active(bool(curve["enabled"]))
            if curve["sensor"] in VALID_CURVE_SENSORS:
                self.curve_sensor_row.set_selected(VALID_CURVE_SENSORS.index(curve["sensor"]))
            self.curve_hyst_row.set_value(float(curve["hysteresis_c"]))
            self.fan_curve_editor.set_points(curve["fan_points"])
            self.fan_curve_editor.set_interactive(True)
            self.ec_fan_row.set_sensitive(not curve["enabled"])

            self.clock_curve_enable_row.set_active(bool(curve["clock_curve_enabled"]))
            self.clock_curve_editor.set_points(curve["clock_points"])
            self.clock_curve_editor.set_interactive(True)

            cpu = self.cfg["cpu"]
            if cpu["governor"] in VALID_GOVERNORS:
                self.cpu_gov_row.set_selected(VALID_GOVERNORS.index(cpu["governor"]))
            self.cpu_auto_row.set_active(bool(cpu["auto_select"]))
            self.cpu_epp_scale.set_value(int(cpu["epp"]))
            self.cpu_epp_val_lbl.set_text(str(int(cpu["epp"])))
            self.pcore_min_row.set_value(int(cpu["pcore_min_mhz"]))
            self.pcore_max_row.set_value(int(cpu["pcore_max_mhz"]))
            self.ecore_min_row.set_value(int(cpu["ecore_min_mhz"]))
            self.ecore_max_row.set_value(int(cpu["ecore_max_mhz"]))

            gpu = self.cfg["gpu"]
            self.gpu_lock_row.set_active(bool(gpu["clock_lock_enabled"]))
            self.gpu_min_row.set_value(int(gpu["min_mhz"]))
            self.gpu_max_row.set_value(int(gpu["max_mhz"]))
            self.gpu_min_row.set_sensitive(bool(gpu["clock_lock_enabled"]))
            self.gpu_max_row.set_sensitive(bool(gpu["clock_lock_enabled"]))
            self.gpu_pm_row.set_selected(0 if gpu["runtime_pm"] == "on" else 1)

            bat = self.cfg["battery"]
            is_custom = bat["charge_mode"] == "custom" and int(bat["charge_limit"]) < 100
            self.bat_mode_row.set_selected(1 if is_custom else 0)
            self.bat_limit_scale.set_value(int(bat["charge_limit"]))
            self.bat_limit_lbl.set_text(f"{int(bat['charge_limit'])}%")
            self.quick_bat80_row.set_active(is_custom and int(bat["charge_limit"]) == 80)

            self.boot_apply_row.set_active(bool(self.cfg.get("apply_on_boot", True)))

            # Highlight active preset button
            active_preset = self.cfg.get("preset", "custom")
            for k, btn in self.preset_buttons.items():
                if k == active_preset:
                    btn.add_css_class("suggested-action")
                else:
                    btn.remove_css_class("suggested-action")
            self._mark_dirty(False)
        finally:
            self._syncing = False

    def _collect_cfg_from_widgets(self) -> dict[str, Any]:
        cfg = copy.deepcopy(self.cfg)
        cfg["apply_on_boot"] = self.boot_apply_row.get_active()
        cfg["ec"]["platform_profile"] = VALID_PROFILES[self.ec_profile_row.get_selected()]
        cfg["ec"]["fan_mode"] = VALID_FAN_MODES[self.ec_fan_row.get_selected()]

        cfg["curve"]["enabled"] = self.curve_enable_row.get_active()
        cfg["curve"]["sensor"] = VALID_CURVE_SENSORS[self.curve_sensor_row.get_selected()]
        cfg["curve"]["hysteresis_c"] = round(self.curve_hyst_row.get_value(), 1)
        cfg["curve"]["fan_points"] = self.fan_curve_editor.get_points()
        cfg["curve"]["clock_curve_enabled"] = self.clock_curve_enable_row.get_active()
        cfg["curve"]["clock_points"] = self.clock_curve_editor.get_points()

        cfg["cpu"]["governor"] = VALID_GOVERNORS[self.cpu_gov_row.get_selected()]
        cfg["cpu"]["auto_select"] = self.cpu_auto_row.get_active()
        cfg["cpu"]["epp"] = int(round(self.cpu_epp_scale.get_value()))
        pmin = int(round(self.pcore_min_row.get_value()))
        pmax = int(round(self.pcore_max_row.get_value()))
        cfg["cpu"]["pcore_min_mhz"] = min(pmin, pmax)
        cfg["cpu"]["pcore_max_mhz"] = max(pmin, pmax)
        emin = int(round(self.ecore_min_row.get_value()))
        emax = int(round(self.ecore_max_row.get_value()))
        cfg["cpu"]["ecore_min_mhz"] = min(emin, emax)
        cfg["cpu"]["ecore_max_mhz"] = max(emin, emax)

        cfg["gpu"]["clock_lock_enabled"] = self.gpu_lock_row.get_active()
        gmin = int(round(self.gpu_min_row.get_value()))
        gmax = int(round(self.gpu_max_row.get_value()))
        cfg["gpu"]["min_mhz"] = min(gmin, gmax)
        cfg["gpu"]["max_mhz"] = max(gmin, gmax)
        cfg["gpu"]["runtime_pm"] = "on" if self.gpu_pm_row.get_selected() == 0 else "auto"

        lim = int(round(self.bat_limit_scale.get_value()))
        mode = "custom" if (self.bat_mode_row.get_selected() == 1 and lim < 100) else "adaptive"
        cfg["battery"]["charge_mode"] = mode
        cfg["battery"]["charge_limit"] = 100 if mode == "adaptive" else lim

        return cfg

    def _on_ec_widget_changed(self, *_args: Any) -> None:
        if self._syncing:
            return
        self.cfg["preset"] = "custom"
        self._mark_dirty(True)

    def _on_curve_setting_changed(self, *_args: Any) -> None:
        if self._syncing:
            return
        self.ec_fan_row.set_sensitive(not self.curve_enable_row.get_active())
        self.cfg["preset"] = "custom"
        self._mark_dirty(True)

    def _on_curve_points_changed(self, *_args: Any) -> None:
        if self._syncing:
            return
        self.cfg["preset"] = "custom"
        self._mark_dirty(True)

    def _on_reset_fan_curve(self, _btn: Gtk.Button) -> None:
        self.fan_curve_editor.set_points(DEFAULT_CONFIG["curve"]["fan_points"])
        self._mark_dirty(True)

    def _on_reset_clock_curve(self, _btn: Gtk.Button) -> None:
        self.clock_curve_editor.set_points(DEFAULT_CONFIG["curve"]["clock_points"])
        self._mark_dirty(True)

    def _on_cpu_widget_changed(self, *_args: Any) -> None:
        if self._syncing:
            return
        self.cfg["preset"] = "custom"
        self._mark_dirty(True)

    def _on_cpu_epp_changed(self, scale: Gtk.Scale) -> None:
        self.cpu_epp_val_lbl.set_text(str(int(round(scale.get_value()))))
        if not self._syncing:
            self.cfg["preset"] = "custom"
            self._mark_dirty(True)

    def _on_gpu_widget_changed(self, *_args: Any) -> None:
        if self._syncing:
            return
        locked = self.gpu_lock_row.get_active()
        self.gpu_min_row.set_sensitive(locked)
        self.gpu_max_row.set_sensitive(locked)
        self.cfg["preset"] = "custom"
        self._mark_dirty(True)

    def _on_bat_widget_changed(self, *_args: Any) -> None:
        if self._syncing:
            return
        self._mark_dirty(True)

    def _on_bat_limit_changed(self, scale: Gtk.Scale) -> None:
        val = int(round(scale.get_value()))
        self.bat_limit_lbl.set_text(f"{val}%")
        if not self._syncing:
            self._syncing = True
            self.bat_mode_row.set_selected(0 if val >= 100 else 1)
            self._syncing = False
            self._mark_dirty(True)

    def _set_bat_quick(self, pct: int) -> None:
        cfg = self._collect_cfg_from_widgets()
        cfg["battery"]["charge_limit"] = pct
        cfg["battery"]["charge_mode"] = "adaptive" if pct >= 100 else "custom"
        self._submit_config(cfg, f"Battery charge limit set to {pct}%")

    def _on_quick_bat80_toggled(self, row: Adw.SwitchRow, _pspec: Any) -> None:
        if self._syncing:
            return
        self._set_bat_quick(80 if row.get_active() else 100)

    def _on_generic_setting_changed(self, *_args: Any) -> None:
        if not self._syncing:
            self._mark_dirty(True)

    def _on_kbd_bl_toggled(self, btn: Gtk.ToggleButton, level: int) -> None:
        if self._syncing or not btn.get_active():
            return

        def _done(res: Any, err: str | None) -> None:
            if res and res[0]:
                self._sync_kbd_buttons(level)
            else:
                self._show_toast(f"Could not set keyboard backlight ({err or 'daemon offline'})")

        self._call_daemon_async("SetKeyboardBacklight", GLib.Variant("(i)", (level,)), _done)

    def _sync_kbd_buttons(self, level: int) -> None:
        self._syncing = True
        try:
            for group in (self.quick_kbd_btns, self.periph_kbd_btns):
                if 0 <= level < len(group):
                    group[level].set_active(True)
        finally:
            self._syncing = False

    def _on_oled_changed(self, scale: Gtk.Scale) -> None:
        val = int(round(scale.get_value()))
        self.oled_val_lbl.set_text(f"{val}%")
        if self._syncing:
            return
        self._pending_oled_pct = val
        if self._oled_timer_id:
            GLib.source_remove(self._oled_timer_id)
        self._oled_timer_id = GLib.timeout_add(80, self._flush_oled_backlight)

    def _flush_oled_backlight(self) -> bool:
        self._oled_timer_id = 0
        if self._pending_oled_pct is not None:
            pct = self._pending_oled_pct
            self._pending_oled_pct = None
            self._call_daemon_async("SetDisplayBacklight", GLib.Variant("(i)", (pct,)))
        return False

    def _reload_config_and_telemetry(self, toast_msg: str) -> None:
        def _on_cfg(cfg_res: Any, _err: str | None) -> None:
            if cfg_res:
                try:
                    self.cfg = json.loads(cfg_res[0])
                    self._apply_cfg_to_widgets()
                except Exception:
                    pass
            self._refresh_telemetry()
            self._show_toast(toast_msg)

        self._call_daemon_async("GetConfig", None, _on_cfg)

    def _on_preset_clicked(self, _btn: Gtk.Button, preset_key: str) -> None:
        label = PRESETS.get(preset_key, {}).get("label", preset_key)
        self._show_toast(f"Applying {label} preset…")

        def _done(res: Any, err: str | None) -> None:
            if res is None:
                self._show_toast(f"Preset failed: {err or 'daemon offline'}")
                return
            ok, msg = res
            self._reload_config_and_telemetry(
                f"Applied {label} preset" if ok else f"Preset warning: {msg}"
            )

        self._call_daemon_async("ApplyPreset", GLib.Variant("(s)", (preset_key,)), _done, timeout_ms=20000)

    def _submit_config(self, cfg: dict[str, Any], ok_msg: str = "Settings applied") -> None:
        self.apply_btn.set_sensitive(False)

        def _done(res: Any, err: str | None) -> None:
            if res is None:
                self._mark_dirty(True)
                self._show_toast(f"Cannot apply: {err or 'daemon offline'}")
                return
            ok, msg = res
            self._reload_config_and_telemetry(ok_msg if ok else f"Warning: {msg}")

        self._call_daemon_async("ApplyConfig", GLib.Variant("(s)", (json.dumps(cfg),)), _done, timeout_ms=20000)

    def _on_apply_clicked(self, _btn: Gtk.Button) -> None:
        cfg = self._collect_cfg_from_widgets()
        self._submit_config(cfg, "Hardware configuration saved & applied")

    def _on_reapply_clicked(self, _btn: Gtk.Button) -> None:
        def _done(res: Any, err: str | None) -> None:
            if res and res[0]:
                self._show_toast("Re-applied hardware configuration")
                self._refresh_telemetry()
            else:
                self._show_toast(f"Re-apply failed ({err or 'daemon offline'})")

        self._call_daemon_async("ReapplyCurrent", None, _done, timeout_ms=20000)

    def _on_reset_defaults_clicked(self, _btn: Gtk.Button) -> None:
        dlg = Adw.AlertDialog.new(
            "Reset to Stock N1X Defaults?",
            "This restores Balanced EC profile, 80% battery limit, unlocked CPPC/GPU clocks, and disables custom curves.",
        )
        dlg.add_response("cancel", "Cancel")
        dlg.add_response("reset", "Reset Defaults")
        dlg.set_response_appearance("reset", Adw.ResponseAppearance.DESTRUCTIVE)
        dlg.connect("response", self._on_reset_confirm)
        dlg.present(self)

    def _on_reset_confirm(self, _dlg: Adw.AlertDialog, response: str) -> None:
        if response != "reset":
            return

        def _done(res: Any, err: str | None) -> None:
            if res and res[0]:
                self._reload_config_and_telemetry("Restored stock Surface Laptop Ultra N1X defaults")
            else:
                self._show_toast(f"Reset failed ({err or 'daemon offline'})")

        self._call_daemon_async("ResetDefaults", None, _done, timeout_ms=20000)

    def _on_copy_diag_clicked(self, _btn: Gtk.Button) -> None:
        payload = json.dumps({"config": self.cfg, "telemetry": self.last_telemetry}, indent=2)
        cb = self.get_clipboard()
        cb.set(payload)
        self._show_toast("Copied hardware diagnostics JSON to clipboard")

    # ---------------- Live Telemetry Refresh ----------------

    def _set_connection_badge(self, daemon_ok: bool) -> None:
        for cls in ("pill-ok", "pill-warn", "pill-accent"):
            self.status_badge.remove_css_class(cls)
        if daemon_ok:
            self.status_badge.set_text("SAM EC Connected")
            self.status_badge.add_css_class("pill-ok")
        else:
            self.status_badge.set_text("Daemon Offline")
            self.status_badge.add_css_class("pill-warn")

    def _on_poll_timer(self) -> bool:
        self._refresh_telemetry()
        return True

    def _refresh_telemetry(self) -> None:
        if self._poll_in_flight:
            return
        if self.proxy is None:
            self._connect_daemon_async()
            return
        self._poll_in_flight = True

        def _on_tel(res: Any, _err: str | None) -> None:
            self._poll_in_flight = False
            if res is None:
                self._set_connection_badge(False)
                return
            try:
                data = json.loads(res[0])
            except Exception:
                return
            if not data:
                return
            self._apply_telemetry(data)

        self._call_daemon_async("GetTelemetry", None, _on_tel, timeout_ms=4000)

    def _apply_telemetry(self, data: dict[str, Any]) -> None:
        self.last_telemetry = data
        self._set_connection_badge(True)

        # Hero
        sysinfo = data.get("system", {})
        ec = data.get("ec", {})
        self.hero_row.set_title(sysinfo.get("product_name", "Microsoft Surface Laptop Ultra"))
        self.hero_row.set_subtitle(
            f"SAM EC FW {sysinfo.get('sam_firmware', '—')}  •  UEFI {sysinfo.get('bios_version', '—')}  •  Kernel {sysinfo.get('kernel', '—')}"
        )
        self.hero_profile_badge.set_text(ec.get("current", "unknown").replace("-", " ").title())

        # KPIs
        thermals = data.get("thermals", {})
        gpu = data.get("gpu", {})
        bat = data.get("battery", {})
        c_stat = data.get("curve_status", {})

        soc_max = float(thermals.get("soc_max_c", 0.0))
        chassis_max = float(thermals.get("chassis_max_c", 0.0))
        self.kpi_soc_val.set_text(f"{soc_max:.1f} °C")
        self.kpi_soc_sub.set_text(f"Chassis max {chassis_max:.1f} °C")
        self.spark_temp.push(soc_max)

        if gpu.get("available"):
            self.kpi_gpu_val.set_text(f"{gpu['temp_c']:.1f} °C")
            self.kpi_gpu_sub.set_text(f"{gpu['power_w']:.1f} W  •  {gpu['gfx_mhz']} MHz ({gpu['pstate']})")
            self.spark_gpu_w.push(float(gpu["power_w"]))
            self.gpu_live_row.set_subtitle(
                f"{gpu['temp_c']:.1f} °C  •  {gpu['power_w']:.2f} W  •  {gpu['gfx_mhz']} MHz  •  Util {gpu['util_pct']}%  •  {gpu['pstate']}  •  PM: {gpu['runtime_pm']}"
            )
        else:
            self.kpi_gpu_val.set_text("Idle")
            self.kpi_gpu_sub.set_text("nvidia-smi unavailable")

        fan_rpm = int(thermals.get("fan_rpm", 0))
        self.kpi_fan_val.set_text(f"{fan_rpm} RPM")
        self.kpi_fan_sub.set_text(
            f"Curve: {c_stat.get('fan_tier_name', 'Linked')}"
            if c_stat.get("active")
            else f"Mode: {self.cfg['ec']['fan_mode'].title()}"
        )

        if bat.get("present"):
            self.kpi_bat_val.set_text(f"{bat['capacity']}%")
            ac_txt = "AC" if bat.get("ac_online") else "Battery"
            self.kpi_bat_sub.set_text(f"{bat['status']} ({ac_txt}) • Limit {bat['charge_limit']}%")
            self.bat_health_row.set_subtitle(
                f"Health {bat['health_pct']}% ({bat['energy_full_wh']} / {bat['energy_design_wh']} Wh)  •  "
                f"Now {bat['energy_now_wh']} Wh  •  {bat['voltage_v']} V  •  {bat['power_w']} W  •  Cycles: {bat['cycle_count']}"
            )

        # Curve live cursor
        sensor = self.cfg["curve"]["sensor"]
        curve_temp = (
            float(gpu.get("temp_c", soc_max))
            if (sensor == "gpu" and gpu.get("available"))
            else (chassis_max if sensor == "chassis_max" else soc_max)
        )
        self.fan_curve_editor.set_live_temp(curve_temp)
        self.clock_curve_editor.set_live_temp(curve_temp)

        if c_stat.get("active"):
            self.curve_status_row.set_subtitle(
                f"Sensor {curve_temp:.1f} °C → EC Fan Tier {c_stat.get('fan_tier')} ({c_stat.get('fan_tier_name')})  •  Clock Scale {c_stat.get('clock_scale_pct', 100)}%"
            )
            self.curve_status_pill.set_text("Active")
            self.curve_status_pill.remove_css_class("pill-warn")
            self.curve_status_pill.add_css_class("pill-ok")
        else:
            self.curve_status_row.set_subtitle("Custom curve inactive — EC controls fan directly")
            self.curve_status_pill.set_text("Inactive")
            self.curve_status_pill.remove_css_class("pill-ok")

        # Thermal sensor list (update in place)
        all_sensors: list[tuple[str, str, str, float]] = [
            ("fan", "Surface SAM Fan", "surface_fan (hwmon)", float(fan_rpm))
        ]
        for s in thermals.get("surface_sensors", []):
            all_sensors.append((f"sam_{s['id']}", f"SAM {s['label']}", "surface_thermal", float(s["temp_c"])))
        for z in thermals.get("soc_zones", []):
            all_sensors.append((f"soc_{z['id']}", z["label"], "acpitz (MT8901/N1X)", float(z["temp_c"])))
        if thermals.get("wifi_temp_c") is not None:
            all_sensors.append(("wifi", "MediaTek MT7925 Wi-Fi 7", "mt7925_phy0", float(thermals["wifi_temp_c"])))

        for key, title, sub, val in all_sensors:
            if key not in self.sensor_rows:
                row = Adw.ActionRow(title=title, subtitle=sub)
                pill = Gtk.Label()
                pill.add_css_class("pill-badge")
                pill.add_css_class("mono-num")
                pill.set_valign(Gtk.Align.CENTER)
                row.add_suffix(pill)
                self.sensors_group.add(row)
                self.sensor_rows[key] = (row, pill)
            _, pill = self.sensor_rows[key]
            for c in ("pill-ok", "pill-warn", "pill-hot", "pill-accent"):
                pill.remove_css_class(c)
            if key == "fan":
                pill.set_text(f"{int(val)} RPM")
                pill.add_css_class("pill-accent" if val == 0 else "pill-ok")
            else:
                pill.set_text(f"{val:.1f} °C")
                if val >= 78.0:
                    pill.add_css_class("pill-hot")
                elif val >= 60.0:
                    pill.add_css_class("pill-warn")
                else:
                    pill.add_css_class("pill-ok")

        # CPU live clocks
        cpu = data.get("cpu", {})
        pc = cpu.get("pcores", {})
        ec_c = cpu.get("ecores", {})
        if pc:
            self.pcore_live_row.set_subtitle(
                f"Avg {pc.get('cur_avg_mhz', 0)} MHz  •  Peak {pc.get('cur_max_mhz', 0)} MHz  •  "
                f"Bounds {pc.get('min_mhz', 0)}–{pc.get('max_mhz', 0)} MHz  •  EPP {pc.get('epp', 127)}"
            )
        if ec_c:
            self.ecore_live_row.set_subtitle(
                f"Avg {ec_c.get('cur_avg_mhz', 0)} MHz  •  Peak {ec_c.get('cur_max_mhz', 0)} MHz  •  "
                f"Bounds {ec_c.get('min_mhz', 0)}–{ec_c.get('max_mhz', 0)} MHz  •  EPP {ec_c.get('epp', 127)}"
            )

        # DRIPS stats
        drips = data.get("drips", {})
        self.drips_row.set_subtitle(
            f"Suspends: {drips.get('suspend_success', '0')}  •  "
            f"Total HW DRIPS: {drips.get('total_hw_sleep_us', '0')} µs\n{drips.get('raw', '')}"
        )

        # Type-C & USB4
        typec = data.get("typec", {})
        usb4 = typec.get("usb4_domains", [])
        self.usb4_row.set_subtitle(
            f"{len(usb4)} active host routers: {', '.join(usb4)}" if usb4 else "No USB4 domains detected"
        )
        for p in typec.get("ports", []):
            pkey = p["name"]
            if pkey not in self.typec_rows:
                row = Adw.ActionRow(title=f"USB-C {pkey.upper()}")
                pill = Gtk.Label()
                pill.add_css_class("pill-badge")
                pill.set_valign(Gtk.Align.CENTER)
                row.add_suffix(pill)
                self.typec_group.add(row)
                self.typec_rows[pkey] = (row, pill)
            row, pill = self.typec_rows[pkey]
            pd_txt = f"  •  Up to {p['max_v']}V / {p['max_a']}A ({p['max_w']}W)" if p["online"] else ""
            row.set_subtitle(
                f"Mode: {p['power_mode']}  •  Role: {p['power_role']}  •  Type-C {p['usb_typec_rev']} / PD {p['pd_rev']}{pd_txt}"
            )
            pill.remove_css_class("pill-ok")
            pill.remove_css_class("pill-accent")
            if p["connected"]:
                pill.set_text("Connected" + (" (PD)" if p["online"] else ""))
                pill.add_css_class("pill-ok")
            else:
                pill.set_text("Empty")
                pill.add_css_class("pill-accent")

        # Peripherals sync
        periph = data.get("peripherals", {})
        kbd = periph.get("kbd_backlight", {})
        if kbd.get("available"):
            self._sync_kbd_buttons(int(kbd.get("brightness", 0)))
        oled = periph.get("oled_backlight", {})
        if oled.get("available"):
            max_b = max(1, int(oled.get("max_brightness", 100)))
            pct = int(round((int(oled.get("brightness", 0)) / max_b) * 100))
            self._syncing = True
            self.oled_scale.set_value(pct)
            self.oled_val_lbl.set_text(f"{pct}%")
            self._syncing = False
        als = periph.get("als_lux")
        self.als_row.set_subtitle(
            f"Current Ambient Illuminance: {als:.1f} lux" if als is not None else "Sensor unavailable"
        )


class SurfaceApp(Adw.Application):
    def __init__(self) -> None:
        super().__init__(application_id=APP_ID, flags=Gio.ApplicationFlags.DEFAULT_FLAGS)

    def do_startup(self) -> None:
        Adw.Application.do_startup(self)
        provider = Gtk.CssProvider()
        provider.load_from_string(APP_CSS)
        display = Gdk.Display.get_default()
        if display is not None:
            Gtk.StyleContext.add_provider_for_display(
                display, provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION
            )

    def do_activate(self) -> None:
        win = self.props.active_window
        if win is None:
            win = SurfaceWindow(self)
        win.present()


def main() -> int:
    app = SurfaceApp()
    return app.run(sys.argv)


if __name__ == "__main__":
    sys.exit(main())
