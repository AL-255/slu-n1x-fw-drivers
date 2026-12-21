# GNOME "Surface" Hardware Control App (Surface Laptop Ultra N1X)

Native **GTK4 + Libadwaita** desktop control center (`io.github.slu_n1x.Surface`) and Polkit-protected system D-Bus daemon (`slu-surface-daemon.service`) built specifically for the **Microsoft Surface Laptop Ultra (`2115`) + NVIDIA RTX Spark N1X**.

## Features

- **Overview & One-Click Presets**: Live telemetry KPI cards (SoC peak temp, Blackwell GB20B GPU temp/W/MHz, SAM EC Fan RPM, Battery status/limit), rolling 60-sample sparklines, one-click presets (`Silent`, `Balanced`, `Performance`, `Max Cooling`), and quick toggles for 80% battery health limit and keyboard backlight.
- **Surface SAM EC & Interactive Thermal Curves**:
  - Switch EC performance profiles (`low-power`, `balanced`, `balanced-performance`, `performance`) synced with `power-profiles-daemon`.
  - Decouple the SAM EC Fan profile (`Quiet / Normal / High / Max`, `SSAM_SSH_TC_FAN 0x05/0x0e`) via `/dev/surface/aggregator` (`surface_aggregator_cdev`).
  - **Draggable Cairo Thermal Curve Editor**: shape custom **Temperature → EC Fan Tier** and **Temperature → CPU/GPU Clock Scale (40–100%)** curves with live temperature needle, configurable cooldown hysteresis (`0.5–10 °C`), and sensor selection (`SoC Peak`, `Blackwell GPU`, or `Surface Chassis I_RTS/I_VTS`).
  - Live readout of all 11 SAM chassis/VRM sensors (`surface_thermal`), 8 SoC `acpitz` zones, MT7925 Wi-Fi temp, and `surface_fan` RPM.
- **NVIDIA N1X CPU & Blackwell GB20B GPU**:
  - Separate min/max frequency bounds for the **10× Cortex-X925 P-Cores** (`1378–4004 MHz`) and **10× Cortex-A725 E-Cores** (`338–2808 MHz`), CPPC governor, `auto_select`, and CPPC Energy Performance Preference (`0–255`).
  - Blackwell GB20B GPU clock range lock (`nvidia-smi -lgc` / `-rgc`, `300–3003 MHz`), PCI Runtime PM (`Always On` vs `Auto`), and `NVDA6210` Standby-DRIPS residency stats.
- **Battery & USB-C UCSI / USB4**:
  - Surface SAM Smart Charging (`Adaptive` vs `Custom` end threshold `50–100%`), health/cycle/power telemetry, live status for all 3 USB-C UCSI ports (`/sys/class/typec/port0..2` + negotiated PD V/A/W), and active USB4 domains (`NVDA8100`).
- **Peripherals & System**:
  - Keyboard backlight (`045E:0CC7`, 4 levels), OLED eDP backlight (`nvidia_0`), SPI Sensor Hub ALS illuminance, Elan haptic touchpad GNOME settings, PipeWire speaker/studio mic sliders, boot/resume persistence (`/etc/slu-surface/config.json` + `/lib/systemd/system-sleep/20-slu-surface-restore`), and JSON diagnostics export.

## Installation

### On an Existing Live Ubuntu 26.04 System
```bash
sudo bash linux-release/surface-app/install.sh
```
Then open **Surface** from the GNOME App Grid (or run `slu-surface`).

### Fresh Builds
[`linux-release/build-ubuntu-desktop-in-wsl.sh`](../build-ubuntu-desktop-in-wsl.sh) automatically installs the app, daemon, Polkit/D-Bus policies, and `surface_aggregator_cdev` module load entry into every newly built Ubuntu Desktop image.
