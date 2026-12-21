"""Persistent configuration, presets, validation, and thermal curve engine."""

from __future__ import annotations

import copy
import json
import os
from pathlib import Path
from typing import Any

CONFIG_DIR = Path("/etc/slu-surface")
CONFIG_PATH = CONFIG_DIR / "config.json"

VALID_PROFILES = (
    "low-power",
    "balanced",
    "balanced-performance",
    "performance",
)

# SAM EC Fan profile tiers (SSAM_SSH_TC_FAN cmd 0x0e):
# 0 = Linked to EC platform_profile, 1..4 = independent EC fan curve tier
VALID_FAN_MODES = ("linked", "quiet", "normal", "high", "max")
FAN_MODE_TO_SSAM = {
    "quiet": 1,
    "normal": 2,
    "high": 3,
    "max": 4,
}
FAN_TIER_NAMES = {
    1: "Quiet",
    2: "Normal",
    3: "High",
    4: "Max",
}

VALID_GOVERNORS = ("schedutil", "performance", "ondemand", "userspace")
VALID_CHARGE_MODES = ("adaptive", "custom")
VALID_GPU_PM = ("on", "auto")
VALID_CURVE_SENSORS = ("soc_max", "gpu", "chassis_max")

# Hardware envelope for NVIDIA RTX Spark N1X (Surface Laptop Ultra 2115)
PCORE_HW_MIN_MHZ = 1378
PCORE_HW_MAX_MHZ = 4004
ECORE_HW_MIN_MHZ = 338
ECORE_HW_MAX_MHZ = 2808
GPU_HW_MIN_MHZ = 300
GPU_HW_MAX_MHZ = 3003

DEFAULT_CONFIG: dict[str, Any] = {
    "version": 1,
    "preset": "balanced",
    "apply_on_boot": True,
    "ec": {
        "platform_profile": "balanced",
        "fan_mode": "linked",
    },
    "battery": {
        "charge_mode": "custom",
        "charge_limit": 80,
    },
    "cpu": {
        "governor": "schedutil",
        "auto_select": True,
        "epp": 127,
        "pcore_min_mhz": PCORE_HW_MIN_MHZ,
        "pcore_max_mhz": PCORE_HW_MAX_MHZ,
        "ecore_min_mhz": ECORE_HW_MIN_MHZ,
        "ecore_max_mhz": ECORE_HW_MAX_MHZ,
    },
    "gpu": {
        "clock_lock_enabled": False,
        "min_mhz": GPU_HW_MIN_MHZ,
        "max_mhz": GPU_HW_MAX_MHZ,
        "runtime_pm": "on",
    },
    "curve": {
        "enabled": False,
        "sensor": "soc_max",
        "hysteresis_c": 3.0,
        "poll_interval_s": 2.0,
        # Control points: [temp_c, fan_tier (1..4)]
        "fan_points": [
            [40, 1],
            [55, 2],
            [70, 3],
            [82, 4],
        ],
        # Control points: [temp_c, clock_scale_pct (40..100)]
        "clock_curve_enabled": False,
        "clock_points": [
            [50, 100],
            [72, 100],
            [82, 85],
            [90, 65],
        ],
    },
}

PRESETS: dict[str, dict[str, Any]] = {
    "silent": {
        "label": "Silent",
        "description": "Low-noise EC fan, power-saving CPPC EPP, gentle clock caps.",
        "ec": {"platform_profile": "low-power", "fan_mode": "quiet"},
        "cpu": {
            "governor": "schedutil",
            "auto_select": True,
            "epp": 200,
            "pcore_min_mhz": PCORE_HW_MIN_MHZ,
            "pcore_max_mhz": 2600,
            "ecore_min_mhz": ECORE_HW_MIN_MHZ,
            "ecore_max_mhz": 2000,
        },
        "gpu": {
            "clock_lock_enabled": True,
            "min_mhz": GPU_HW_MIN_MHZ,
            "max_mhz": 1600,
            "runtime_pm": "on",
        },
        "curve": {
            "enabled": True,
            "sensor": "soc_max",
            "hysteresis_c": 4.0,
            "fan_points": [[45, 1], [65, 2], [78, 3], [88, 4]],
            "clock_curve_enabled": True,
            "clock_points": [[50, 100], [70, 90], [80, 75], [88, 55]],
        },
    },
    "balanced": {
        "label": "Balanced",
        "description": "Full N1X frequency range with adaptive SAM EC thermal management.",
        "ec": {"platform_profile": "balanced", "fan_mode": "linked"},
        "cpu": {
            "governor": "schedutil",
            "auto_select": True,
            "epp": 127,
            "pcore_min_mhz": PCORE_HW_MIN_MHZ,
            "pcore_max_mhz": PCORE_HW_MAX_MHZ,
            "ecore_min_mhz": ECORE_HW_MIN_MHZ,
            "ecore_max_mhz": ECORE_HW_MAX_MHZ,
        },
        "gpu": {
            "clock_lock_enabled": False,
            "min_mhz": GPU_HW_MIN_MHZ,
            "max_mhz": GPU_HW_MAX_MHZ,
            "runtime_pm": "on",
        },
        "curve": {
            "enabled": False,
            "sensor": "soc_max",
            "hysteresis_c": 3.0,
            "fan_points": [[40, 1], [55, 2], [70, 3], [82, 4]],
            "clock_curve_enabled": False,
            "clock_points": [[50, 100], [72, 100], [82, 85], [90, 65]],
        },
    },
    "performance": {
        "label": "Performance",
        "description": "High-responsiveness EC thermal envelope and aggressive CPPC boost.",
        "ec": {"platform_profile": "performance", "fan_mode": "linked"},
        "cpu": {
            "governor": "schedutil",
            "auto_select": True,
            "epp": 32,
            "pcore_min_mhz": PCORE_HW_MIN_MHZ,
            "pcore_max_mhz": PCORE_HW_MAX_MHZ,
            "ecore_min_mhz": ECORE_HW_MIN_MHZ,
            "ecore_max_mhz": ECORE_HW_MAX_MHZ,
        },
        "gpu": {
            "clock_lock_enabled": False,
            "min_mhz": GPU_HW_MIN_MHZ,
            "max_mhz": GPU_HW_MAX_MHZ,
            "runtime_pm": "on",
        },
        "curve": {
            "enabled": True,
            "sensor": "soc_max",
            "hysteresis_c": 2.5,
            "fan_points": [[38, 1], [50, 2], [62, 3], [74, 4]],
            "clock_curve_enabled": False,
            "clock_points": [[50, 100], [80, 100], [88, 90], [94, 75]],
        },
    },
    "max_cooling": {
        "label": "Max Cooling",
        "description": "Performance profile with maximum EC fan tier and unlocked clocks.",
        "ec": {"platform_profile": "performance", "fan_mode": "max"},
        "cpu": {
            "governor": "performance",
            "auto_select": True,
            "epp": 0,
            "pcore_min_mhz": PCORE_HW_MIN_MHZ,
            "pcore_max_mhz": PCORE_HW_MAX_MHZ,
            "ecore_min_mhz": ECORE_HW_MIN_MHZ,
            "ecore_max_mhz": ECORE_HW_MAX_MHZ,
        },
        "gpu": {
            "clock_lock_enabled": False,
            "min_mhz": GPU_HW_MIN_MHZ,
            "max_mhz": GPU_HW_MAX_MHZ,
            "runtime_pm": "on",
        },
        "curve": {
            "enabled": False,
            "sensor": "soc_max",
            "hysteresis_c": 2.0,
            "fan_points": [[35, 2], [48, 3], [60, 4], [75, 4]],
            "clock_curve_enabled": False,
            "clock_points": [[50, 100], [85, 100], [92, 90], [95, 80]],
        },
    },
}


def _clamp(val: float, lo: float, hi: float) -> float:
    return max(lo, min(hi, val))


def _sanitize_points(
    raw_points: Any,
    y_min: float,
    y_max: float,
    default_pts: list[list[int]],
    is_int: bool = True,
) -> list[list[int]]:
    if not isinstance(raw_points, list) or len(raw_points) < 2:
        return copy.deepcopy(default_pts)
    cleaned: list[tuple[int, int]] = []
    for item in raw_points[:8]:
        if not isinstance(item, (list, tuple)) or len(item) != 2:
            continue
        try:
            t = int(round(_clamp(float(item[0]), 30, 95)))
            y = int(round(_clamp(float(item[1]), y_min, y_max))) if is_int else int(round(_clamp(float(item[1]), y_min, y_max)))
            cleaned.append((t, y))
        except (TypeError, ValueError):
            continue
    if len(cleaned) < 2:
        return copy.deepcopy(default_pts)
    cleaned.sort(key=lambda p: p[0])
    # Ensure strictly increasing X spacing by at least 2 C
    dedup: list[list[int]] = []
    for t, y in cleaned:
        if dedup and t <= dedup[-1][0]:
            t = min(95, dedup[-1][0] + 2)
        if dedup and t <= dedup[-1][0]:
            dedup[-1][1] = y
        else:
            dedup.append([t, y])
    return dedup if len(dedup) >= 2 else copy.deepcopy(default_pts)


def validate_config(raw: dict[str, Any] | None) -> dict[str, Any]:
    cfg = copy.deepcopy(DEFAULT_CONFIG)
    if not isinstance(raw, dict):
        return cfg

    if isinstance(raw.get("preset"), str):
        cfg["preset"] = raw["preset"]
    if isinstance(raw.get("apply_on_boot"), bool):
        cfg["apply_on_boot"] = raw["apply_on_boot"]

    ec = raw.get("ec")
    if isinstance(ec, dict):
        prof = ec.get("platform_profile")
        if prof in VALID_PROFILES:
            cfg["ec"]["platform_profile"] = prof
        fm = ec.get("fan_mode")
        if fm in VALID_FAN_MODES:
            cfg["ec"]["fan_mode"] = fm

    bat = raw.get("battery")
    if isinstance(bat, dict):
        cm = bat.get("charge_mode")
        if cm in VALID_CHARGE_MODES:
            cfg["battery"]["charge_mode"] = cm
        try:
            lim = int(_clamp(int(bat.get("charge_limit", 80)), 20, 100))
            cfg["battery"]["charge_limit"] = lim
        except (TypeError, ValueError):
            pass

    cpu = raw.get("cpu")
    if isinstance(cpu, dict):
        gov = cpu.get("governor")
        if gov in VALID_GOVERNORS:
            cfg["cpu"]["governor"] = gov
        if isinstance(cpu.get("auto_select"), bool):
            cfg["cpu"]["auto_select"] = cpu["auto_select"]
        try:
            cfg["cpu"]["epp"] = int(_clamp(int(cpu.get("epp", 127)), 0, 255))
        except (TypeError, ValueError):
            pass
        try:
            pmin = int(_clamp(int(cpu.get("pcore_min_mhz", PCORE_HW_MIN_MHZ)), PCORE_HW_MIN_MHZ, PCORE_HW_MAX_MHZ))
            pmax = int(_clamp(int(cpu.get("pcore_max_mhz", PCORE_HW_MAX_MHZ)), PCORE_HW_MIN_MHZ, PCORE_HW_MAX_MHZ))
            if pmin > pmax:
                pmin = pmax
            cfg["cpu"]["pcore_min_mhz"] = pmin
            cfg["cpu"]["pcore_max_mhz"] = pmax
        except (TypeError, ValueError):
            pass
        try:
            emin = int(_clamp(int(cpu.get("ecore_min_mhz", ECORE_HW_MIN_MHZ)), ECORE_HW_MIN_MHZ, ECORE_HW_MAX_MHZ))
            emax = int(_clamp(int(cpu.get("ecore_max_mhz", ECORE_HW_MAX_MHZ)), ECORE_HW_MIN_MHZ, ECORE_HW_MAX_MHZ))
            if emin > emax:
                emin = emax
            cfg["cpu"]["ecore_min_mhz"] = emin
            cfg["cpu"]["ecore_max_mhz"] = emax
        except (TypeError, ValueError):
            pass

    gpu = raw.get("gpu")
    if isinstance(gpu, dict):
        if isinstance(gpu.get("clock_lock_enabled"), bool):
            cfg["gpu"]["clock_lock_enabled"] = gpu["clock_lock_enabled"]
        try:
            gmin = int(_clamp(int(gpu.get("min_mhz", GPU_HW_MIN_MHZ)), GPU_HW_MIN_MHZ, GPU_HW_MAX_MHZ))
            gmax = int(_clamp(int(gpu.get("max_mhz", GPU_HW_MAX_MHZ)), GPU_HW_MIN_MHZ, GPU_HW_MAX_MHZ))
            if gmin > gmax:
                gmin = gmax
            cfg["gpu"]["min_mhz"] = gmin
            cfg["gpu"]["max_mhz"] = gmax
        except (TypeError, ValueError):
            pass
        rpm = gpu.get("runtime_pm")
        if rpm in VALID_GPU_PM:
            cfg["gpu"]["runtime_pm"] = rpm

    curve = raw.get("curve")
    if isinstance(curve, dict):
        if isinstance(curve.get("enabled"), bool):
            cfg["curve"]["enabled"] = curve["enabled"]
        if isinstance(curve.get("clock_curve_enabled"), bool):
            cfg["curve"]["clock_curve_enabled"] = curve["clock_curve_enabled"]
        if curve.get("sensor") in VALID_CURVE_SENSORS:
            cfg["curve"]["sensor"] = curve["sensor"]
        try:
            cfg["curve"]["hysteresis_c"] = round(_clamp(float(curve.get("hysteresis_c", 3.0)), 0.5, 10.0), 1)
        except (TypeError, ValueError):
            pass
        try:
            cfg["curve"]["poll_interval_s"] = round(_clamp(float(curve.get("poll_interval_s", 2.0)), 1.0, 10.0), 1)
        except (TypeError, ValueError):
            pass
        cfg["curve"]["fan_points"] = _sanitize_points(
            curve.get("fan_points"), 1, 4, DEFAULT_CONFIG["curve"]["fan_points"]
        )
        cfg["curve"]["clock_points"] = _sanitize_points(
            curve.get("clock_points"), 40, 100, DEFAULT_CONFIG["curve"]["clock_points"]
        )

    return cfg


def load_config(path: Path = CONFIG_PATH) -> dict[str, Any]:
    try:
        if path.exists():
            data = json.loads(path.read_text(encoding="utf-8"))
            return validate_config(data)
    except Exception:
        pass
    return copy.deepcopy(DEFAULT_CONFIG)


def save_config(cfg: dict[str, Any], path: Path = CONFIG_PATH) -> dict[str, Any]:
    clean = validate_config(cfg)
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(clean, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp, path)
    return clean


def apply_preset_to_config(cfg: dict[str, Any], preset_name: str) -> dict[str, Any]:
    if preset_name == "stock":
        new_cfg = copy.deepcopy(DEFAULT_CONFIG)
        new_cfg["battery"] = copy.deepcopy(cfg.get("battery", DEFAULT_CONFIG["battery"]))
        return validate_config(new_cfg)
    if preset_name not in PRESETS:
        raise ValueError(f"Unknown preset: {preset_name}")
    p = PRESETS[preset_name]
    new_cfg = copy.deepcopy(cfg)
    new_cfg["preset"] = preset_name
    for section in ("ec", "cpu", "gpu", "curve"):
        if section in p:
            new_cfg[section].update(copy.deepcopy(p[section]))
    return validate_config(new_cfg)


def interpolate_curve(points: list[list[int]], temp_c: float) -> float:
    """Piecewise-linear interpolation on sorted [temp_c, value] points."""
    if not points:
        return 0.0
    if temp_c <= points[0][0]:
        return float(points[0][1])
    if temp_c >= points[-1][0]:
        return float(points[-1][1])
    for i in range(len(points) - 1):
        t0, y0 = points[i]
        t1, y1 = points[i + 1]
        if t0 <= temp_c <= t1:
            if t1 == t0:
                return float(y1)
            frac = (temp_c - t0) / float(t1 - t0)
            return y0 + frac * (y1 - y0)
    return float(points[-1][1])


class ThermalCurveEvaluator:
    """Stateful evaluator with temperature hysteresis to prevent fan/clock hunting."""

    def __init__(self) -> None:
        self.last_fan_tier: int | None = None
        self.last_fan_temp: float | None = None
        self.last_clock_pct: int | None = None
        self.last_clock_temp: float | None = None

    def reset(self) -> None:
        self.last_fan_tier = None
        self.last_fan_temp = None
        self.last_clock_pct = None
        self.last_clock_temp = None

    def evaluate_fan_tier(self, points: list[list[int]], temp_c: float, hysteresis_c: float) -> int:
        raw_tier = int(round(_clamp(interpolate_curve(points, temp_c), 1.0, 4.0)))
        if self.last_fan_tier is None:
            self.last_fan_tier = raw_tier
            self.last_fan_temp = temp_c
            return raw_tier
        if raw_tier > self.last_fan_tier:
            # Always ramp UP promptly when temperature rises
            self.last_fan_tier = raw_tier
            self.last_fan_temp = temp_c
            return raw_tier
        if raw_tier < self.last_fan_tier:
            # Require cooling past hysteresis band before stepping DOWN
            adj_tier = int(round(_clamp(interpolate_curve(points, temp_c + hysteresis_c), 1.0, 4.0)))
            if adj_tier < self.last_fan_tier:
                self.last_fan_tier = adj_tier
                self.last_fan_temp = temp_c
        return self.last_fan_tier

    def evaluate_clock_pct(self, points: list[list[int]], temp_c: float, hysteresis_c: float) -> int:
        # Round to 5% steps to avoid constant sysfs churn
        raw_pct = int(round(interpolate_curve(points, temp_c) / 5.0) * 5)
        raw_pct = int(_clamp(raw_pct, 40, 100))
        if self.last_clock_pct is None:
            self.last_clock_pct = raw_pct
            self.last_clock_temp = temp_c
            return raw_pct
        if raw_pct < self.last_clock_pct:
            # Throttle down promptly
            self.last_clock_pct = raw_pct
            self.last_clock_temp = temp_c
            return raw_pct
        if raw_pct > self.last_clock_pct:
            # Recover clocks only once cooled past hysteresis
            adj_pct = int(round(interpolate_curve(points, temp_c + hysteresis_c) / 5.0) * 5)
            adj_pct = int(_clamp(adj_pct, 40, 100))
            if adj_pct > self.last_clock_pct:
                self.last_clock_pct = adj_pct
                self.last_clock_temp = temp_c
        return self.last_clock_pct
