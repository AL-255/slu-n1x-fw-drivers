"""System D-Bus daemon (io.github.slu_n1x.SurfaceControl) & thermal curve loop."""

from __future__ import annotations

import json
import logging
import signal
import sys
import threading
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
        self.lock = threading.RLock()
        self.connection: Gio.DBusConnection | None = None
        self.registration_id = 0
        self.loop = GLib.MainLoop()
        self._timer_id: int = 0
        self._last_applied_curve_fan: int | None = None
        self._last_applied_curve_clk: int | None = None
        self.curve_status: dict[str, Any] = {
            "active": False,
            "sensor_temp_c": 0.0,
            "fan_tier": None,
            "fan_tier_name": "Linked",
            "clock_scale_pct": 100,
        }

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

    def apply_full_config(self, cfg: dict[str, Any], persist: bool = True) -> tuple[bool, str]:
        with self.lock:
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

            bat = clean["battery"]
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

            self._restart_curve_timer()
            if clean["curve"]["enabled"]:
                self._tick_curve()
            else:
                self.curve_status = {
                    "active": False,
                    "sensor_temp_c": 0.0,
                    "fan_tier": None,
                    "fan_tier_name": ec["fan_mode"].title(),
                    "clock_scale_pct": 100,
                }

            self._emit_config_changed()
            if errors:
                return (False, "Partial apply; failed: " + ", ".join(errors))
            return (True, "Applied successfully")

    def _emit_config_changed(self) -> None:
        if self.connection is None:
            return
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

    def _restart_curve_timer(self) -> None:
        if self._timer_id:
            GLib.source_remove(self._timer_id)
            self._timer_id = 0
        if self.cfg["curve"]["enabled"]:
            interval_ms = max(1000, int(self.cfg["curve"]["poll_interval_s"] * 1000))
            self._timer_id = GLib.timeout_add(interval_ms, self._on_curve_timer)

    def _select_sensor_temp(self, thermals: dict[str, Any], gpu: dict[str, Any], sensor: str) -> float:
        if sensor == "gpu" and gpu.get("available"):
            return float(gpu.get("temp_c", 0.0))
        if sensor == "chassis_max":
            return float(thermals.get("chassis_max_c", 0.0))
        return float(thermals.get("soc_max_c", 0.0))

    def _tick_curve(self) -> None:
        with self.lock:
            curve = self.cfg["curve"]
            if not curve["enabled"]:
                return
            thermals = self.hw.get_thermals_and_fan()
            gpu = self.hw.get_gpu() if curve["sensor"] == "gpu" else {}
            temp_c = self._select_sensor_temp(thermals, gpu, curve["sensor"])
            hyst = float(curve["hysteresis_c"])

            fan_tier = self.curve_eval.evaluate_fan_tier(curve["fan_points"], temp_c, hyst)
            if fan_tier != self._last_applied_curve_fan:
                if self.hw.set_ec_fan_tier(fan_tier):
                    self._last_applied_curve_fan = fan_tier
                    LOG.info("Curve: temp=%.1fC -> EC fan tier %d (%s)", temp_c, fan_tier, FAN_TIER_NAMES[fan_tier])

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

    def _on_curve_timer(self) -> bool:
        try:
            self._tick_curve()
        except Exception as exc:
            LOG.warning("Curve tick error: %s", exc)
        return self.cfg["curve"]["enabled"]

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
        try:
            if method_name == "GetTelemetry":
                snap = self.hw.snapshot()
                snap["curve_status"] = self.curve_status
                invocation.return_value(GLib.Variant("(s)", (json.dumps(snap),)))
                return

            if method_name == "GetConfig":
                with self.lock:
                    invocation.return_value(GLib.Variant("(s)", (json.dumps(self.cfg),)))
                return

            # All mutating operations require Polkit authorization
            if not self._check_polkit(connection, sender):
                invocation.return_dbus_error(
                    f"{BUS_NAME}.NotAuthorized",
                    "Not authorized to change Surface hardware settings.",
                )
                return

            if method_name == "ApplyConfig":
                raw = json.loads(parameters.unpack()[0])
                ok, msg = self.apply_full_config(raw, persist=True)
                invocation.return_value(GLib.Variant("(bs)", (ok, msg)))
            elif method_name == "ApplyPreset":
                preset_name = parameters.unpack()[0]
                new_cfg = apply_preset_to_config(self.cfg, preset_name)
                ok, msg = self.apply_full_config(new_cfg, persist=True)
                invocation.return_value(GLib.Variant("(bs)", (ok, msg)))
            elif method_name == "ResetDefaults":
                ok, msg = self.apply_full_config(DEFAULT_CONFIG, persist=True)
                invocation.return_value(GLib.Variant("(bs)", (ok, msg)))
            elif method_name == "ReapplyCurrent":
                ok, msg = self.apply_full_config(self.cfg, persist=False)
                invocation.return_value(GLib.Variant("(bs)", (ok, msg)))
            elif method_name == "SetKeyboardBacklight":
                level = int(parameters.unpack()[0])
                ok = self.hw.set_keyboard_backlight(level)
                invocation.return_value(GLib.Variant("(bs)", (ok, "OK" if ok else "Failed")))
            elif method_name == "SetDisplayBacklight":
                pct = int(parameters.unpack()[0])
                ok = self.hw.set_display_backlight(pct)
                invocation.return_value(GLib.Variant("(bs)", (ok, "OK" if ok else "Failed")))
            else:
                invocation.return_dbus_error(
                    f"{BUS_NAME}.UnknownMethod", f"Unknown method: {method_name}"
                )
        except Exception as exc:
            LOG.exception("D-Bus method %s failed", method_name)
            invocation.return_dbus_error(f"{BUS_NAME}.Error", str(exc))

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
        if self.cfg.get("apply_on_boot", True):
            ok, msg = self.apply_full_config(self.cfg, persist=False)
            LOG.info("Boot apply: ok=%s (%s)", ok, msg)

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
            if self._timer_id:
                GLib.source_remove(self._timer_id)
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
