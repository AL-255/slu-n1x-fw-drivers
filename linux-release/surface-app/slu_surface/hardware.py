"""Hardware backend for Microsoft Surface Laptop Ultra (2115) + NVIDIA RTX Spark N1X."""

from __future__ import annotations

import array
import ctypes
import fcntl
import glob
import os
import platform
import shutil
import struct
import subprocess
import threading
import time
from pathlib import Path
from typing import Any

from .config import (
    ECORE_HW_MAX_MHZ,
    ECORE_HW_MIN_MHZ,
    FAN_MODE_TO_SSAM,
    GPU_HW_MAX_MHZ,
    GPU_HW_MIN_MHZ,
    PCORE_HW_MAX_MHZ,
    PCORE_HW_MIN_MHZ,
)

# _IOWR(0xA5, 1, struct ssam_cdev_request[40 bytes])
_SSAM_CDEV_PATH = "/dev/surface/aggregator"
_SSAM_CDEV_REQUEST = (3 << 30) | (40 << 16) | (0xA5 << 8) | 1
_SSAM_REQ_HAS_RESPONSE = 0x01
_SSAM_REQ_FMT = "<BBBBHhQH6xQH6x"


def _read_text(path: Path | str, default: str = "") -> str:
    try:
        return Path(path).read_text(encoding="utf-8").strip()
    except OSError:
        return default


def _read_int(path: Path | str, default: int | None = None) -> int | None:
    txt = _read_text(path)
    if not txt:
        return default
    try:
        return int(txt)
    except ValueError:
        return default


def _write_text(path: Path | str, value: str) -> bool:
    try:
        Path(path).write_text(value, encoding="utf-8")
        return True
    except OSError:
        return False


def _ssam_ioctl(
    tc: int,
    tid: int,
    cid: int,
    iid: int,
    payload: bytes = b"",
    expect_resp_len: int = 0,
) -> tuple[int, bytes]:
    """Issue a raw SSAM request through /dev/surface/aggregator."""
    if not os.path.exists(_SSAM_CDEV_PATH):
        return (-19, b"")

    p_arr = array.array("B", payload) if payload else None
    r_arr = array.array("B", b"\x00" * expect_resp_len) if expect_resp_len > 0 else None
    p_addr = p_arr.buffer_info()[0] if p_arr is not None else 0
    r_addr = r_arr.buffer_info()[0] if r_arr is not None else 0
    flags = _SSAM_REQ_HAS_RESPONSE if expect_resp_len > 0 else 0

    req_buf = bytearray(
        struct.pack(
            _SSAM_REQ_FMT,
            tc,
            tid,
            cid,
            iid,
            flags,
            0,
            p_addr,
            len(payload),
            r_addr,
            expect_resp_len,
        )
    )
    try:
        fd = os.open(_SSAM_CDEV_PATH, os.O_RDWR)
    except OSError as exc:
        return (-abs(exc.errno or 1), b"")
    try:
        fcntl.ioctl(fd, _SSAM_CDEV_REQUEST, req_buf)
    except OSError as exc:
        return (-abs(exc.errno or 1), b"")
    finally:
        os.close(fd)

    _, _, _, _, _, status, _, _, _, rlen = struct.unpack(_SSAM_REQ_FMT, req_buf)
    data = bytes(r_arr[:rlen]) if (r_arr is not None and rlen > 0) else b""
    return (status, data)


class SurfaceHardware:
    """Reads telemetry and applies hardware knobs on Surface Laptop Ultra N1X."""

    def __init__(self) -> None:
        self._sam_lock = threading.Lock()
        self._sam_fw_cache: str | None = None
        self._sysinfo_cache: dict[str, Any] | None = None
        self._bat_slow_cache: dict[str, Any] | None = None
        self._bat_slow_ts: float = 0.0
        self._fan_cache: int = 0
        self._fan_ts: float = 0.0
        self._sam_sensors_cache: list[dict[str, Any]] = []
        self._sam_sensors_ts: float = 0.0
        self._gpu_pci_path: Path | None = self._find_gpu_pci_path()
        self._last_gpu_lock: tuple[bool, int, int] | None = None

    @staticmethod
    def _find_gpu_pci_path() -> Path | None:
        for dev in sorted(Path("/sys/bus/pci/devices").glob("*")):
            if _read_text(dev / "vendor") == "0x10de" and _read_text(dev / "device") in {
                "0x2e03",
                "0x2e06",
                "0x2e12",
                "0x2e13",
            }:
                return dev
        return None

    # ---- SAM EC ----

    def get_sam_firmware_version(self) -> str:
        if self._sam_fw_cache:
            return self._sam_fw_cache
        status, data = _ssam_ioctl(0x01, 0x01, 0x13, 0x00, expect_resp_len=8)
        if status == 0 and len(data) >= 4:
            val = int.from_bytes(data[:4], "little")
            major = (val >> 24) & 0xFF
            minor = (val >> 8) & 0xFFFF
            patch = val & 0xFF
            self._sam_fw_cache = f"{major}.{minor}.{patch}"
            return self._sam_fw_cache
        return "Unavailable"

    def get_platform_profile(self) -> dict[str, Any]:
        return {
            "current": _read_text("/sys/firmware/acpi/platform_profile", "unknown"),
            "choices": _read_text("/sys/firmware/acpi/platform_profile_choices").split(),
            "cdev_available": os.path.exists(_SSAM_CDEV_PATH),
        }

    def set_platform_profile(self, profile: str, force: bool = False) -> bool:
        # Skip redundant SAM TMP+FAN write if already active (avoids unnecessary COM3 traffic)
        if not force and _read_text("/sys/firmware/acpi/platform_profile") == profile:
            return True

        # Sync power-profiles-daemon when profile maps cleanly to PPD modes
        ppd_map = {
            "low-power": "power-saver",
            "balanced": "balanced",
            "performance": "performance",
        }
        ppd_bin = shutil.which("powerprofilesctl")
        if ppd_bin and profile in ppd_map:
            try:
                with self._sam_lock:
                    res = subprocess.run(
                        [ppd_bin, "set", ppd_map[profile]],
                        capture_output=True,
                        text=True,
                        timeout=8,
                    )
                if res.returncode == 0:
                    return True
            except Exception:
                pass
        with self._sam_lock:
            return _write_text("/sys/firmware/acpi/platform_profile", profile)

    def set_ec_fan_tier(self, tier: int) -> bool:
        """Directly send SSAM FAN profile (1=Quiet, 2=Normal, 3=High, 4=Max)."""
        tier = max(1, min(4, int(tier)))
        for attempt in range(2):
            with self._sam_lock:
                status, _ = _ssam_ioctl(
                    0x05, 0x01, 0x0E, 0x01, payload=bytes([tier]), expect_resp_len=0
                )
            if status == 0:
                return True
            if attempt == 0:
                time.sleep(0.15)
        return False

    def set_ec_fan_mode(self, fan_mode: str, linked_profile: str) -> bool:
        if fan_mode == "linked":
            # Force platform_profile write so SAM TMP + FAN tiers re-sync
            return self.set_platform_profile(linked_profile, force=True)
        tier = FAN_MODE_TO_SSAM.get(fan_mode)
        if tier is None:
            return False
        return self.set_ec_fan_tier(tier)

    # ---- Thermal & Fan Telemetry ----

    def get_thermals_and_fan(self, include_sam_chassis: bool = True) -> dict[str, Any]:
        now = time.monotonic()
        soc_zones: list[dict[str, Any]] = []
        wifi_temp_c: float | None = None

        fan_hw: Path | None = None
        sam_hw: Path | None = None

        for hw in sorted(Path("/sys/class/hwmon").glob("hwmon*")):
            name = _read_text(hw / "name")
            if name == "surface_fan":
                fan_hw = hw
            elif name == "surface_thermal":
                sam_hw = hw
            elif name == "acpitz":
                for inp in sorted(hw.glob("temp*_input"), key=lambda p: int(p.name[4:-6])):
                    idx = inp.name[4:-6]
                    val = _read_int(inp)
                    if val is None or val <= 0 or val > 150000:
                        continue
                    soc_zones.append({
                        "id": f"tz{idx}",
                        "label": f"SoC Zone {idx}",
                        "temp_c": round(val / 1000.0, 1),
                    })
            elif name.startswith("mt7925"):
                val = _read_int(hw / "temp1_input")
                if val is not None and 0 < val < 150000:
                    wifi_temp_c = round(val / 1000.0, 1)

        # Throttle SAM UART fan RPM reads to every 4s to avoid saturating COM3 under heavy load
        if fan_hw is not None and (self._fan_ts == 0.0 or (now - self._fan_ts) >= 4.0):
            with self._sam_lock:
                rpm = _read_int(fan_hw / "fan1_input")
            if rpm is not None:
                self._fan_cache = rpm
            self._fan_ts = now

        # Throttle the 11 SAM chassis thermal reads to every 10s
        if (
            include_sam_chassis
            and sam_hw is not None
            and (self._sam_sensors_ts == 0.0 or (now - self._sam_sensors_ts) >= 10.0)
        ):
            sensors: list[dict[str, Any]] = []
            for inp in sorted(sam_hw.glob("temp*_input"), key=lambda p: int(p.name[4:-6])):
                idx = inp.name[4:-6]
                with self._sam_lock:
                    val = _read_int(inp)
                if val is None or val <= -200000:
                    continue
                label = _read_text(sam_hw / f"temp{idx}_label", f"Sensor {idx}")
                sensors.append({
                    "id": f"temp{idx}",
                    "label": label,
                    "temp_c": round(val / 1000.0, 1),
                })
            if sensors:
                self._sam_sensors_cache = sensors
            self._sam_sensors_ts = now

        soc_max = max((z["temp_c"] for z in soc_zones), default=0.0)
        chassis_max = max((s["temp_c"] for s in self._sam_sensors_cache), default=0.0)
        return {
            "fan_rpm": self._fan_cache,
            "soc_max_c": soc_max,
            "chassis_max_c": chassis_max,
            "wifi_temp_c": wifi_temp_c,
            "soc_zones": soc_zones,
            "surface_sensors": list(self._sam_sensors_cache),
        }

    # ---- Battery & Power Supply ----

    def get_battery(self, force_ucm: bool = False) -> dict[str, Any]:
        bat = Path("/sys/class/power_supply/BAT1")
        adp = Path("/sys/class/power_supply/ADP1")
        if not bat.exists():
            return {"present": False}

        en_now = _read_int(bat / "energy_now", 0) or 0
        en_full = _read_int(bat / "energy_full", 0) or 0
        pwr_now = _read_int(bat / "power_now", 0) or 0
        volt_now = _read_int(bat / "voltage_now", 0) or 0
        cap = _read_int(bat / "capacity", 0) or 0

        # charge_control_end_threshold / charge_types trigger SAM UART UCM queries
        # that can block ~1s on retry; cache them for 30s and refresh on write.
        now = time.monotonic()
        if force_ucm or self._bat_slow_cache is None or (now - self._bat_slow_ts) >= 30.0:
            en_design = _read_int(bat / "energy_full_design", 0) or 0
            limit = _read_int(bat / "charge_control_end_threshold", 100) or 100
            cycles = _read_int(bat / "cycle_count", 0) or 0
            raw_ct = _read_text(bat / "charge_types", "")
            charge_mode = "custom" if "[Custom]" in raw_ct else "adaptive"
            self._bat_slow_cache = {
                "energy_design": en_design,
                "charge_limit": limit,
                "cycle_count": cycles,
                "charge_mode": charge_mode,
                "manufacturer": _read_text(bat / "manufacturer", ""),
                "model": _read_text(bat / "model_name", ""),
            }
            self._bat_slow_ts = now

        slow = self._bat_slow_cache
        en_design = slow["energy_design"]
        health_pct = round((en_full / en_design) * 100.0, 1) if en_design > 0 else 100.0

        return {
            "present": True,
            "ac_online": _read_int(adp / "online", 0) == 1,
            "status": _read_text(bat / "status", "Unknown"),
            "capacity": cap,
            "charge_mode": slow["charge_mode"],
            "charge_limit": slow["charge_limit"],
            "power_w": round(pwr_now / 1_000_000.0, 2),
            "voltage_v": round(volt_now / 1_000_000.0, 2),
            "energy_now_wh": round(en_now / 1_000_000.0, 2),
            "energy_full_wh": round(en_full / 1_000_000.0, 2),
            "energy_design_wh": round(en_design / 1_000_000.0, 2),
            "health_pct": health_pct,
            "cycle_count": slow["cycle_count"],
            "manufacturer": slow["manufacturer"],
            "model": slow["model"],
        }

    def set_battery_charging(self, mode: str, limit: int) -> bool:
        bat = Path("/sys/class/power_supply/BAT1")
        if not bat.exists():
            return False
        limit = max(20, min(100, int(limit)))
        if mode == "adaptive" or limit >= 100:
            # 100% switches surface_battery back to SAM_BATTERY_UCM_ADAPTIVE
            ok1 = _write_text(bat / "charge_control_end_threshold", "100")
            ok2 = _write_text(bat / "charge_types", "Adaptive")
            ok = ok1 or ok2
        else:
            # Writing < 100 sets SAM_BATTERY_UCM_USER_LIMIT directly
            ok = _write_text(bat / "charge_control_end_threshold", str(limit))
        # Immediately invalidate UCM cache so next snapshot reflects the new limit
        self._bat_slow_cache = None
        return ok

    # ---- Type-C UCSI & USB4 ----

    def get_typec_and_usb4(self) -> dict[str, Any]:
        ports: list[dict[str, Any]] = []
        psy_map: dict[int, Path] = {}
        for psy in sorted(Path("/sys/class/power_supply").glob("ucsi-source-psy-*")):
            suffix = psy.name[-1]
            if suffix.isdigit():
                psy_map[int(suffix) - 1] = psy

        for port in sorted(Path("/sys/class/typec").glob("port[0-9]")):
            idx = int(port.name[4:])
            partner = port / f"{port.name}-partner"
            psy = psy_map.get(idx)
            v_max = (_read_int(psy / "voltage_max", 0) or 0) / 1_000_000.0 if psy else 0.0
            i_max = (_read_int(psy / "current_max", 0) or 0) / 1_000_000.0 if psy else 0.0
            online = (_read_int(psy / "online", 0) == 1) if psy else False
            ports.append({
                "name": port.name,
                "connected": partner.exists() or online,
                "power_mode": _read_text(port / "power_operation_mode", "default"),
                "power_role": _read_text(port / "power_role", ""),
                "data_role": _read_text(port / "data_role", ""),
                "usb_typec_rev": _read_text(port / "usb_typec_revision", ""),
                "pd_rev": _read_text(port / "usb_power_delivery_revision", ""),
                "online": online,
                "max_v": round(v_max, 1),
                "max_a": round(i_max, 2),
                "max_w": round(v_max * i_max, 1),
            })

        usb4_domains = [
            d.name for d in sorted(Path("/sys/bus/thunderbolt/devices").glob("domain*"))
        ]
        return {"ports": ports, "usb4_domains": usb4_domains}

    # ---- CPU CPPC (10x Cortex-A725 + 10x Cortex-X925) ----

    @staticmethod
    def _iter_policies() -> tuple[list[Path], list[Path]]:
        ecores: list[Path] = []
        pcores: list[Path] = []
        for p in sorted(
            Path("/sys/devices/system/cpu/cpufreq").glob("policy*"),
            key=lambda x: int(x.name[6:]),
        ):
            hwmax = _read_int(p / "cpuinfo_max_freq", 0) or 0
            if hwmax >= 3_500_000:
                pcores.append(p)
            else:
                ecores.append(p)
        return (pcores, ecores)

    def get_cpu(self) -> dict[str, Any]:
        pcores, ecores = self._iter_policies()

        def _cluster_info(policies: list[Path]) -> dict[str, Any]:
            if not policies:
                return {}
            p0 = policies[0]
            curs = [(_read_int(p / "scaling_cur_freq", 0) or 0) / 1000.0 for p in policies]
            return {
                "count": len(policies),
                "cur_avg_mhz": round(sum(curs) / len(curs)) if curs else 0,
                "cur_max_mhz": round(max(curs)) if curs else 0,
                "min_mhz": round((_read_int(p0 / "scaling_min_freq", 0) or 0) / 1000.0),
                "max_mhz": round((_read_int(p0 / "scaling_max_freq", 0) or 0) / 1000.0),
                "hw_min_mhz": round((_read_int(p0 / "cpuinfo_min_freq", 0) or 0) / 1000.0),
                "hw_max_mhz": round((_read_int(p0 / "cpuinfo_max_freq", 0) or 0) / 1000.0),
                "governor": _read_text(p0 / "scaling_governor", "schedutil"),
                "auto_select": _read_int(p0 / "auto_select", 1) == 1,
                "epp": _read_int(p0 / "energy_performance_preference_val", 127) or 0,
            }

        return {
            "pcores": _cluster_info(pcores),
            "ecores": _cluster_info(ecores),
            "available_governors": _read_text(
                "/sys/devices/system/cpu/cpufreq/policy0/scaling_available_governors"
            ).split(),
        }

    def set_cpu(
        self,
        governor: str,
        auto_select: bool,
        epp: int,
        pcore_min_mhz: int,
        pcore_max_mhz: int,
        ecore_min_mhz: int,
        ecore_max_mhz: int,
        clock_scale_pct: int = 100,
    ) -> bool:
        pcores, ecores = self._iter_policies()
        scale = max(40, min(100, int(clock_scale_pct))) / 100.0

        eff_pmax = max(pcore_min_mhz, int(round(PCORE_HW_MIN_MHZ + (pcore_max_mhz - PCORE_HW_MIN_MHZ) * scale)))
        eff_emax = max(ecore_min_mhz, int(round(ECORE_HW_MIN_MHZ + (ecore_max_mhz - ECORE_HW_MIN_MHZ) * scale)))

        ok = True
        for group, lo_mhz, hi_mhz in (
            (pcores, pcore_min_mhz, eff_pmax),
            (ecores, ecore_min_mhz, eff_emax),
        ):
            lo_khz = str(int(lo_mhz) * 1000)
            hi_khz = str(int(hi_mhz) * 1000)
            for p in group:
                _write_text(p / "auto_select", "0")
                ok &= _write_text(p / "scaling_governor", governor)
                # Write max before min if raising, min before max if lowering
                cur_max = _read_int(p / "scaling_max_freq", 0) or 0
                if int(hi_khz) >= cur_max:
                    ok &= _write_text(p / "scaling_max_freq", hi_khz)
                    ok &= _write_text(p / "scaling_min_freq", lo_khz)
                else:
                    ok &= _write_text(p / "scaling_min_freq", lo_khz)
                    ok &= _write_text(p / "scaling_max_freq", hi_khz)
                _write_text(p / "energy_performance_preference_val", str(max(0, min(255, int(epp)))))
                _write_text(p / "auto_select", "1" if auto_select else "0")
        return ok

    # ---- Blackwell GB20B GPU ----

    def get_gpu(self) -> dict[str, Any]:
        info: dict[str, Any] = {
            "available": False,
            "name": "NVIDIA RTX Spark N1X (GB20B)",
            "temp_c": 0.0,
            "power_w": 0.0,
            "gfx_mhz": 0,
            "util_pct": 0,
            "pstate": "N/A",
            "runtime_pm": _read_text(self._gpu_pci_path / "power/control", "on")
            if self._gpu_pci_path
            else "on",
            "hw_min_mhz": GPU_HW_MIN_MHZ,
            "hw_max_mhz": GPU_HW_MAX_MHZ,
        }
        smi = shutil.which("nvidia-smi")
        if not smi:
            return info
        try:
            res = subprocess.run(
                [
                    smi,
                    "--query-gpu=name,temperature.gpu,power.draw,clocks.current.graphics,utilization.gpu,pstate",
                    "--format=csv,noheader,nounits",
                ],
                capture_output=True,
                text=True,
                timeout=2.5,
            )
            if res.returncode == 0 and res.stdout.strip():
                parts = [p.strip() for p in res.stdout.strip().splitlines()[0].split(",")]
                if len(parts) >= 6:
                    info["available"] = True
                    info["name"] = parts[0]
                    try:
                        info["temp_c"] = round(float(parts[1]), 1)
                    except ValueError:
                        pass
                    try:
                        info["power_w"] = round(float(parts[2]), 2)
                    except ValueError:
                        pass
                    try:
                        info["gfx_mhz"] = int(float(parts[3]))
                    except ValueError:
                        pass
                    try:
                        info["util_pct"] = int(float(parts[4]))
                    except ValueError:
                        pass
                    info["pstate"] = parts[5]
        except Exception:
            pass
        return info

    def set_gpu(
        self,
        clock_lock_enabled: bool,
        min_mhz: int,
        max_mhz: int,
        runtime_pm: str,
        clock_scale_pct: int = 100,
    ) -> bool:
        ok = True
        if self._gpu_pci_path and runtime_pm in ("on", "auto"):
            ok &= _write_text(self._gpu_pci_path / "power/control", runtime_pm)

        smi = shutil.which("nvidia-smi")
        if not smi:
            return ok

        scale = max(40, min(100, int(clock_scale_pct))) / 100.0
        eff_lock = clock_lock_enabled or (clock_scale_pct < 100)
        eff_min = max(GPU_HW_MIN_MHZ, min(GPU_HW_MAX_MHZ, int(min_mhz)))
        base_max = max(eff_min, min(GPU_HW_MAX_MHZ, int(max_mhz))) if clock_lock_enabled else GPU_HW_MAX_MHZ
        eff_max = max(eff_min, int(round(GPU_HW_MIN_MHZ + (base_max - GPU_HW_MIN_MHZ) * scale)))

        desired = (eff_lock, eff_min, eff_max)
        if desired == self._last_gpu_lock:
            return ok

        try:
            if eff_lock:
                res = subprocess.run(
                    [smi, "-lgc", f"{eff_min},{eff_max}"],
                    capture_output=True,
                    text=True,
                    timeout=3,
                )
            else:
                res = subprocess.run(
                    [smi, "-rgc"],
                    capture_output=True,
                    text=True,
                    timeout=3,
                )
            if res.returncode == 0:
                self._last_gpu_lock = desired
            else:
                ok = False
        except Exception:
            ok = False
        return ok

    # ---- Peripherals & SoC Power Stats ----

    def get_peripherals(self) -> dict[str, Any]:
        kbd_path = Path("/sys/class/leds/microsoft::kbd_backlight")
        oled_path = Path("/sys/class/backlight/nvidia_0")

        als_lux: float | None = None
        for iio in sorted(Path("/sys/bus/iio/devices").glob("iio:device*")):
            if _read_text(iio / "name") == "als":
                raw = _read_int(iio / "in_illuminance_raw")
                scale_txt = _read_text(iio / "in_illuminance_scale", "1.0")
                if raw is not None:
                    try:
                        als_lux = round(raw * float(scale_txt), 1)
                    except ValueError:
                        als_lux = float(raw)
                break

        return {
            "kbd_backlight": {
                "available": kbd_path.exists(),
                "brightness": _read_int(kbd_path / "brightness", 0) or 0,
                "max_brightness": _read_int(kbd_path / "max_brightness", 3) or 3,
            },
            "oled_backlight": {
                "available": oled_path.exists(),
                "brightness": _read_int(oled_path / "brightness", 0) or 0,
                "max_brightness": _read_int(oled_path / "max_brightness", 100) or 100,
            },
            "als_lux": als_lux,
        }

    def set_keyboard_backlight(self, level: int) -> bool:
        kbd_path = Path("/sys/class/leds/microsoft::kbd_backlight")
        if not kbd_path.exists():
            return False
        max_b = _read_int(kbd_path / "max_brightness", 3) or 3
        val = max(0, min(max_b, int(level)))
        return _write_text(kbd_path / "brightness", str(val))

    def set_display_backlight(self, pct: int) -> bool:
        oled_path = Path("/sys/class/backlight/nvidia_0")
        if not oled_path.exists():
            return False
        max_b = _read_int(oled_path / "max_brightness", 100) or 100
        val = max(1, min(max_b, int(round((max(1, min(100, pct)) / 100.0) * max_b))))
        return _write_text(oled_path / "brightness", str(val))

    def get_drips_stats(self) -> dict[str, Any]:
        raw = _read_text("/sys/devices/platform/NVDA6210:00/pwrap_drips_stats")
        s_total = _read_text("/sys/power/suspend_stats/total_hw_sleep", "0")
        s_last = _read_text("/sys/power/suspend_stats/last_hw_sleep", "0")
        s_ok = _read_text("/sys/power/suspend_stats/success", "0")
        return {
            "raw": raw,
            "suspend_success": s_ok,
            "last_hw_sleep_us": s_last,
            "total_hw_sleep_us": s_total,
        }

    def get_system_info(self) -> dict[str, Any]:
        if self._sysinfo_cache is None:
            self._sysinfo_cache = {
                "product_name": _read_text("/sys/class/dmi/id/product_name", "Surface Laptop Ultra"),
                "bios_version": _read_text("/sys/class/dmi/id/bios_version", "Unknown"),
                "kernel": platform.release(),
                "sam_firmware": self.get_sam_firmware_version(),
            }
        return self._sysinfo_cache

    def snapshot(self, include_sam_chassis: bool = True) -> dict[str, Any]:
        thermals = self.get_thermals_and_fan(include_sam_chassis=include_sam_chassis)
        gpu = self.get_gpu()
        return {
            "system": self.get_system_info(),
            "ec": self.get_platform_profile(),
            "thermals": thermals,
            "battery": self.get_battery(),
            "typec": self.get_typec_and_usb4(),
            "cpu": self.get_cpu(),
            "gpu": gpu,
            "peripherals": self.get_peripherals(),
            "drips": self.get_drips_stats(),
        }
