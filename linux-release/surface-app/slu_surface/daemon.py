"""System D-Bus daemon (io.github.slu_n1x.SurfaceControl) & thermal curve loop."""

from __future__ import annotations

import json
import logging
import signal
import sys
import threading
import time
from typing import Any

import gi

gi.require_version("Gio", "2.0")
gi.require_version("GLib", "2.0")
from gi.repository import Gio, GLib  # noqa: E402

from . import BUS_NAME, OBJECT_PATH, POLKIT_ACTION
from .config import (
    DEFAULT_CONFIG,
    FAN_TIER_NAMES,
    ThermalCurveEvaluator,
    apply_preset_to_config,
    load_config,
    save_config,
    validate_config,
)
from .hardware import SurfaceHardware

LOG = logging.getLogger("slu-surface-daemon")

INTROSPECTION_XML = f"""
<node>
  <interface name="{BUS_NAME}">
    <method name="GetTelemetry">
      <arg type="s" name="telemetry_json" direction="out"/>
    </method>
    <method name="GetConfig">
      <arg type="s" name="config_json" direction="out"/>
    </method>
    <method name="ApplyConfig">
      <arg type="s" name="config_json" direction="in"/>
      <arg type="b" name="ok" direction="out"/>
      <arg type="s" name="message" direction="out"/>
    </method>
    <method name="ApplyPreset">
      <arg type="s" name="preset_name" direction="in"/>
      <arg type="b" name="ok" direction="out"/>
      <arg type="s" name="message" direction="out"/>
    </method>
    <method name="ResetDefaults">
      <arg type="b" name="ok" direction="out"/>
      <arg type="s" name="message" direction="out"/>
    </method>
    <method name="ReapplyCurrent">
      <arg type="b" name="ok" direction="out"/>
      <arg type="s" name="message" direction="out"/>
    </method>
    <method name="SetKeyboardBacklight">
      <arg type="i" name="level" direction="in"/>
      <arg type="b" name="ok" direction="out"/>
      <arg type="s" name="message" direction="out"/>
    </method>
    <method name="SetDisplayBacklight">
      <arg type="i" name="percent" direction="in"/>
      <arg type="b" name="ok" direction="out"/>
      <arg type="s" name="message" direction="out"/>
    </method>
    <signal name="ConfigChanged">
      <arg type="s" name="config_json"/>
    </signal>
  </interface>
</node>
"""


class SurfaceControlDaemon:
    def __init__(self) -> None:
        self.hw = SurfaceHardware()
        self.cfg = load_config()
        self.curve_eval = ThermalCurveEvaluator()
        self.hw_lock = threading.RLock()
        self.cache_lock = threading.Lock()
        self.connection: Gio.DBusConnection | None = None
        self.registration_id = 0
        self.loop = GLib.MainLoop()
        self._stop_event = threading.Event()
        self._wake_event = threading.Event()
        self._worker_thread: threading.Thread | None = None
        self._last_applied_curve_fan: int | None = None
        self._last_applied_curve_clk: int | None = None
        self.curve_status: dict[str, Any] = {
            "active": False,
            "sensor_temp_c": 0.0,
            "fan_tier": None,
            "fan_tier_name": "Linked",
            "clock_scale_pct": 100,
        }
        self._cached_telemetry: dict[str, Any] = {}
        self._cached_telemetry_json: str = "{}"
        self._last_client_poll_ts: float = 0.0

    def _check_polkit(self, connection: Gio.DBusConnection, sender: str) -> bool:
        """Verify caller is authorized via Polkit (or is root UID 0)."""
        try:
            uid_var = connection.call_sync(
                "org.freedesktop.DBus",
                "/org/freedesktop/DBus",
                "org.freedesktop.DBus",
                "GetConnectionUnixUser",
                GLib.Variant("(s)", (sender,)),
                GLib.VariantType("(u)"),
                Gio.DBusCallFlags.NONE,
                2000,
                None,
            )
            if uid_var.unpack()[0] == 0:
                return True
        except Exception:
            pass

        try:
            subject = ("system-bus-name", {"name": GLib.Variant("s", sender)})
            res = connection.call_sync(
                "org.freedesktop.PolicyKit1",
                "/org/freedesktop/PolicyKit1/Authority",
                "org.freedesktop.PolicyKit1.Authority",
                "CheckAuthorization",
                GLib.Variant(
                    "((sa{sv})sa{ss}us)",
                    (subject, POLKIT_ACTION, {}, 1, ""),
                ),
                GLib.VariantType("((bba{ss}))"),
                Gio.DBusCallFlags.NONE,
                30000,
                None,
            )
            is_authorized, _is_challenge, _details = res.unpack()[0]
            return bool(is_authorized)
        except Exception as exc:
            LOG.warning("Polkit authorization check failed for %s: %s", sender, exc)
            return False

    def _select_sensor_temp(self, thermals: dict[str, Any], gpu: dict[str, Any], sensor: str) -> float:
        if sensor == "gpu" and gpu.get("available"):
            return float(gpu.get("temp_c", 0.0))
        if sensor == "chassis_max":
            return float(thermals.get("chassis_max_c", 0.0))
        return float(thermals.get("soc_max_c", 0.0))

    def _evaluate_curve_with_snapshot(self, snap: dict[str, Any]) -> None:
        curve = self.cfg["curve"]
        if not curve["enabled"]:
            self.curve_status = {
                "active": False,
                "sensor_temp_c": 0.0,
                "fan_tier": None,
                "fan_tier_name": self.cfg["ec"]["fan_mode"].title(),
                "clock_scale_pct": 100,
            }
            return

        thermals = snap.get("thermals", {})
        gpu = snap.get("gpu", {})
        temp_c = self._select_sensor_temp(thermals, gpu, curve["sensor"])
        hyst = float(curve["hysteresis_c"])

        fan_tier = self.curve_eval.evaluate_fan_tier(curve["fan_points"], temp_c, hyst)
        if fan_tier != self._last_applied_curve_fan:
            if self.hw.set_ec_fan_tier(fan_tier):
                self._last_applied_curve_fan = fan_tier
                LOG.info(
                    "Curve: temp=%.1fC -> EC fan tier %d (%s)",
                    temp_c,
                    fan_tier,
                    FAN_TIER_NAMES[fan_tier],
                )

        clk_pct = 100
        if curve["clock_curve_enabled"]:
            clk_pct = self.curve_eval.evaluate_clock_pct(curve["clock_points"], temp_c, hyst)
            if clk_pct != self._last_applied_curve_clk:
                cpu = self.cfg["cpu"]
                gpu_cfg = self.cfg["gpu"]
                self.hw.set_cpu(
                    governor=cpu["governor"],
                    auto_select=cpu["auto_select"],
                    epp=cpu["epp"],
                    pcore_min_mhz=cpu["pcore_min_mhz"],
                    pcore_max_mhz=cpu["pcore_max_mhz"],
                    ecore_min_mhz=cpu["ecore_min_mhz"],
                    ecore_max_mhz=cpu["ecore_max_mhz"],
                    clock_scale_pct=clk_pct,
                )
                self.hw.set_gpu(
                    clock_lock_enabled=gpu_cfg["clock_lock_enabled"],
                    min_mhz=gpu_cfg["min_mhz"],
                    max_mhz=gpu_cfg["max_mhz"],
                    runtime_pm=gpu_cfg["runtime_pm"],
                    clock_scale_pct=clk_pct,
                )
                self._last_applied_curve_clk = clk_pct
                LOG.info("Curve: temp=%.1fC -> clock scale %d%%", temp_c, clk_pct)

        self.curve_status = {
            "active": True,
            "sensor_temp_c": round(temp_c, 1),
            "fan_tier": fan_tier,
            "fan_tier_name": FAN_TIER_NAMES.get(fan_tier, str(fan_tier)),
            "clock_scale_pct": clk_pct,
        }

    def _refresh_snapshot_once(self) -> None:
        include_chassis = (
            (time.monotonic() - self._last_client_poll_ts) <= 15.0
            or self.cfg["curve"].get("sensor") == "chassis_max"
        )
        snap = self.hw.snapshot(include_sam_chassis=include_chassis)
        with self.hw_lock:
            self._evaluate_curve_with_snapshot(snap)
            snap["curve_status"] = dict(self.curve_status)
        encoded = json.dumps(snap)
        with self.cache_lock:
            self._cached_telemetry = snap
            self._cached_telemetry_json = encoded

    def _background_loop(self) -> None:
        while not self._stop_event.is_set():
            client_active = (time.monotonic() - self._last_client_poll_ts) <= 12.0
            curve_enabled = bool(self.cfg["curve"].get("enabled", False))
            if client_active or curve_enabled or not self._cached_telemetry:
                try:
                    self._refresh_snapshot_once()
                except Exception as exc:
                    LOG.warning("Background telemetry/curve tick error: %s", exc)
            interval = float(self.cfg["curve"].get("poll_interval_s", 2.0))
            interval = max(2.0, min(10.0, interval)) if (client_active or curve_enabled) else 5.0
            self._wake_event.wait(timeout=interval)
            self._wake_event.clear()

    def apply_full_config(
        self, cfg: dict[str, Any], persist: bool = True, force_all: bool = False
    ) -> tuple[bool, str]:
        with self.hw_lock:
            prev_cfg = self.cfg
            clean = save_config(cfg) if persist else validate_config(cfg)
            self.cfg = clean
            self.curve_eval.reset()
            self._last_applied_curve_fan = None
            self._last_applied_curve_clk = None

            errors: list[str] = []
            ec = clean["ec"]
            if not self.hw.set_platform_profile(ec["platform_profile"]):
                errors.append("platform_profile")
            if not clean["curve"]["enabled"]:
                if not self.hw.set_ec_fan_mode(ec["fan_mode"], ec["platform_profile"]):
                    errors.append("ec_fan_mode")

            # Only touch SAM battery UCM when charge mode/limit actually changed (or forced)
            bat = clean["battery"]
            prev_bat = prev_cfg.get("battery", {})
            if (
                force_all
                or bat["charge_mode"] != prev_bat.get("charge_mode")
                or bat["charge_limit"] != prev_bat.get("charge_limit")
            ):
                if not self.hw.set_battery_charging(bat["charge_mode"], bat["charge_limit"]):
                    errors.append("battery_charge_limit")

            cpu = clean["cpu"]
            if not self.hw.set_cpu(
                governor=cpu["governor"],
                auto_select=cpu["auto_select"],
                epp=cpu["epp"],
                pcore_min_mhz=cpu["pcore_min_mhz"],
                pcore_max_mhz=cpu["pcore_max_mhz"],
                ecore_min_mhz=cpu["ecore_min_mhz"],
                ecore_max_mhz=cpu["ecore_max_mhz"],
                clock_scale_pct=100,
            ):
                errors.append("cpu_cppc")

            gpu = clean["gpu"]
            if not self.hw.set_gpu(
                clock_lock_enabled=gpu["clock_lock_enabled"],
                min_mhz=gpu["min_mhz"],
                max_mhz=gpu["max_mhz"],
                runtime_pm=gpu["runtime_pm"],
                clock_scale_pct=100,
            ):
                errors.append("gpu_clocks")

            # Update curve state & cached telemetry immediately without blocking on slow SAM reads
            with self.cache_lock:
                snap = dict(self._cached_telemetry) if self._cached_telemetry else {}
            if snap:
                self._evaluate_curve_with_snapshot(snap)
                if "ec" in snap:
                    snap["ec"] = dict(snap["ec"], current=ec["platform_profile"])
                snap["curve_status"] = dict(self.curve_status)
                encoded = json.dumps(snap)
                with self.cache_lock:
                    self._cached_telemetry = snap
                    self._cached_telemetry_json = encoded
            elif not clean["curve"]["enabled"]:
                self.curve_status = {
                    "active": False,
                    "sensor_temp_c": 0.0,
                    "fan_tier": None,
                    "fan_tier_name": ec["fan_mode"].title(),
                    "clock_scale_pct": 100,
                }

            self._wake_event.set()
            GLib.idle_add(self._emit_config_changed)

            if errors:
                return (False, "Partial apply; failed: " + ", ".join(errors))
            return (True, "Applied successfully")

    def _emit_config_changed(self) -> bool:
        if self.connection is None:
            return False
        try:
            self.connection.emit_signal(
                None,
                OBJECT_PATH,
                BUS_NAME,
                "ConfigChanged",
                GLib.Variant("(s)", (json.dumps(self.cfg),)),
            )
        except Exception:
            pass
        return False

    def _run_mutating_async(
        self,
        connection: Gio.DBusConnection,
        sender: str,
        method_name: str,
        parameters: GLib.Variant,
        invocation: Gio.DBusMethodInvocation,
    ) -> None:
        def _worker() -> None:
            try:
                if not self._check_polkit(connection, sender):
                    GLib.idle_add(
                        invocation.return_dbus_error,
                        f"{BUS_NAME}.NotAuthorized",
                        "Not authorized to change Surface hardware settings.",
                    )
                    return

                if method_name == "ApplyConfig":
                    raw = json.loads(parameters.unpack()[0])
                    ok, msg = self.apply_full_config(raw, persist=True)
                elif method_name == "ApplyPreset":
                    preset_name = parameters.unpack()[0]
                    new_cfg = apply_preset_to_config(self.cfg, preset_name)
                    ok, msg = self.apply_full_config(new_cfg, persist=True)
                elif method_name == "ResetDefaults":
                    ok, msg = self.apply_full_config(DEFAULT_CONFIG, persist=True, force_all=True)
                elif method_name == "ReapplyCurrent":
                    ok, msg = self.apply_full_config(self.cfg, persist=False, force_all=True)
                elif method_name == "SetKeyboardBacklight":
                    level = int(parameters.unpack()[0])
                    with self.hw_lock:
                        ok = self.hw.set_keyboard_backlight(level)
                    self._wake_event.set()
                    msg = "OK" if ok else "Failed"
                elif method_name == "SetDisplayBacklight":
                    pct = int(parameters.unpack()[0])
                    with self.hw_lock:
                        ok = self.hw.set_display_backlight(pct)
                    self._wake_event.set()
                    msg = "OK" if ok else "Failed"
                else:
                    GLib.idle_add(
                        invocation.return_dbus_error,
                        f"{BUS_NAME}.UnknownMethod",
                        f"Unknown method: {method_name}",
                    )
                    return

                GLib.idle_add(invocation.return_value, GLib.Variant("(bs)", (ok, msg)))
            except Exception as exc:
                LOG.exception("D-Bus method %s failed", method_name)
                GLib.idle_add(invocation.return_dbus_error, f"{BUS_NAME}.Error", str(exc))

        threading.Thread(target=_worker, daemon=True).start()

    def _handle_method_call(
        self,
        connection: Gio.DBusConnection,
        sender: str,
        _object_path: str,
        _interface_name: str,
        method_name: str,
        parameters: GLib.Variant,
        invocation: Gio.DBusMethodInvocation,
    ) -> None:
        if method_name == "GetTelemetry":
            was_idle = (time.monotonic() - self._last_client_poll_ts) > 12.0
            self._last_client_poll_ts = time.monotonic()
            if was_idle:
                self._wake_event.set()
            with self.cache_lock:
                payload = self._cached_telemetry_json
            invocation.return_value(GLib.Variant("(s)", (payload,)))
            return

        if method_name == "GetConfig":
            invocation.return_value(GLib.Variant("(s)", (json.dumps(self.cfg),)))
            return

        self._run_mutating_async(connection, sender, method_name, parameters, invocation)

    def _on_bus_acquired(self, connection: Gio.DBusConnection, _name: str) -> None:
        self.connection = connection
        node_info = Gio.DBusNodeInfo.new_for_xml(INTROSPECTION_XML)
        self.registration_id = connection.register_object(
            OBJECT_PATH,
            node_info.interfaces[0],
            self._handle_method_call,
            None,
            None,
        )
        LOG.info("Registered D-Bus object %s", OBJECT_PATH)

    def _on_name_acquired(self, _connection: Gio.DBusConnection, name: str) -> None:
        LOG.info("Acquired system D-Bus name %s", name)

        def _boot_init() -> None:
            if self.cfg.get("apply_on_boot", True):
                ok, msg = self.apply_full_config(self.cfg, persist=False, force_all=True)
                LOG.info("Boot apply: ok=%s (%s)", ok, msg)
            self._refresh_snapshot_once()
            self._worker_thread = threading.Thread(target=self._background_loop, daemon=True)
            self._worker_thread.start()

        threading.Thread(target=_boot_init, daemon=True).start()

    def _on_name_lost(self, _connection: Gio.DBusConnection, name: str) -> None:
        LOG.error("Lost or failed to acquire D-Bus name %s", name)
        self.loop.quit()

    def run(self) -> int:
        owner_id = Gio.bus_own_name(
            Gio.BusType.SYSTEM,
            BUS_NAME,
            Gio.BusNameOwnerFlags.NONE,
            self._on_bus_acquired,
            self._on_name_acquired,
            self._on_name_lost,
        )
        GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, signal.SIGINT, self.loop.quit)
        GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, signal.SIGTERM, self.loop.quit)
        try:
            self.loop.run()
        finally:
            self._stop_event.set()
            self._wake_event.set()
            Gio.bus_unown_name(owner_id)
        return 0


def main() -> int:
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
    )
    return SurfaceControlDaemon().run()


if __name__ == "__main__":
    sys.exit(main())
