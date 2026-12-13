# Linux System Architecture: Where Each Surface Laptop Ultra + N1X Hardware Component Belongs

When implementing support for the **Microsoft Surface Laptop Ultra (`Surface_Laptop_Ultra_2115`) + NVIDIA N1X** from scratch on Linux, every hardware block maps cleanly to a specific layer of the OS stack—from built-in core kernel (`vmlinux`) up through loadable kernel modules, initramfs, `/lib/firmware`, `udev`/`systemd`, and desktop/media daemons.

```text
+-------------------------------------------------------------------------+
| Desktop / Apps / Compute Runtimes                                       |
|   IBus / fcitx5 (text IME only — NO hardware drivers!)                  |
|   Wayland Compositor (Mutter/KWin), colord (ICC), CUDA / Vulkan / cuDLA |
+-------------------------------------------------------------------------+
| Media, Input & Hardware Userspace Daemons                               |
|   PipeWire / WirePlumber + alsa-ucm-conf | libcamera (ISP8 3A)          |
|   libinput (touchpad/touch) | iio-sensor-proxy (ALS/accel)              |
|   power-profiles-daemon (EPP + SAM profile) | thermald / fan policy     |
+-------------------------------------------------------------------------+
| System Plumbing & Lifecycle                                             |
|   udev (rules + hwdb) | systemd (logind, sleep.conf.d, system-sleep)    |
+-------------------------------------------------------------------------+
| /lib/firmware (read-only blobs loaded via request_firmware)             |
|   NVIDIA GSP/ucodes | MT7925 Wi-Fi/BT | nvCCU.img | HiFi DSP firmware   |
+-------------------------------------------------------------------------+
| Initramfs (pre-rootfs boot subset)                                      |
|   nvme | pinctrl-mt8901 + i2c-mt65xx + i2c-hid (LUKS keyboard)          |
|   n1x-carveout-memmap (+ optional early KMS)                            |
+-------------------------------------------------------------------------+
| Loadable Kernel Modules (=m, in-tree & out-of-tree DKMS)                |
|   SoC buses (I2C/SPI/UART/GPIO/SCMI/power_wrap) | Surface SAM EC        |
|   GPU (nvidia-open / nova) | USB/USB4 | Wi-Fi/BT | Audio | Camera/ISP8  |
+-------------------------------------------------------------------------+
| Built-In Core Kernel (=y, vmlinux)                                      |
|   ARM64 SMP/PSCI | GICv4 | Generic Timer | 5x SMMUv3 | PCIe ECAM/quirks |
|   ACPI _OSI + LPI s2idle/DRIPS | earlycon UART | ARM FF-A + TPM2 | WDT  |
+-------------------------------------------------------------------------+
| UEFI / Onboard Pre-Flashed Firmware (SurfaceUEFI, SAM, TCPM, TCON, ...) |
+-------------------------------------------------------------------------+
```

---

## 1. Built-In Core Kernel (`=y`, compiled into `vmlinux`)

Components wired directly into core kernel subsystems or required before modules/initramfs can run:

| Kernel Subsystem | Surface Laptop Ultra + N1X Hardware | Why Built-In |
| --- | --- | --- |
| **Boot, CPU, GIC, Timer, PSCI** (`arch/arm64`, `drivers/irqchip/irq-gic-v3*`, `drivers/firmware/psci`) | 10× Cortex-X925 + 10× Cortex-A725, **GICv4** (`0x06800000` + ITS `0x06840000`), ARM Generic Timer (`GTDT`), PSCI SMC (`FACP`) | Required to initialize SMP, interrupts, and timers at boot |
| **IOMMU** (`drivers/iommu/arm/arm-smmu-v3/`) | **5× ARM SMMUv3** (`IORT`: `0x13800000`, `0x35000000`, `0x13000000`, `0x33200000`, `0x14900000`) | Must initialize before PCIe, GPU, and platform DMA masters probe |
| **PCIe Host & Quirks** (`drivers/pci/controller/pci-host-generic.c`, `drivers/pci/quirks.c`) | 16 PCIe ECAM segments (`MCFG`, incl. Seg 15 Blackwell GPU `0x29000000`), NVMe L1.2 quirk, PCI Power Wrap coordination | Core PCI bus enumeration and link-level sleep quirks |
| **ACPI Core, `_OSI` & Idle** (`drivers/acpi/osi.c`, `drivers/acpi/processor_idle.c`) | `_OSI("!Windows 2022")` quirk (unhides `\_SB.SSPM`), LPI `->enter_s2idle` tick freeze + N1X Standby-DRIPS wake latency (`6610 µs`) | Runs during early ACPI and cpuidle initialization |
| **Early Console & Framebuffer** (`8250_early`, `simpledrm` / UEFI GOP) | `COM1` (`0x16A00000`, `SPCR`/`DBG2`), UEFI GOP on LG `LGD07CD` eDP panel | Pre-driver boot output and panic debugging |
| **ARM FF-A + TPM 2.0** (`drivers/firmware/arm_ffa/`, `drivers/char/tpm/tpm_crb_ffa.c`) | EL3 FF-A Secure Partitions, TPM 2.0 (`TPM2` `StartMethod=15`, `0x933C0040`) | Needed early for measured boot and TPM-backed disk unlock |
| **Watchdog Errata** (`drivers/watchdog/sbsa_gwdt.c`) | MediaTek SBSA watchdog (48-bit `WOR` parking + ping-worker stop across sleep) | Prevents ~17 s sleep/resume hardware resets |

---

## 2. Loadable Kernel Modules (`=m`, In-Tree Drivers & Out-of-Tree DKMS)

In Linux, "kernel drivers" and "kernel modules" are the same layer—hardware drivers built as `.ko` modules loaded automatically via ACPI/PCI/USB/HID modalias matching:

| Hardware Block | ACPI / PCI / USB ID | Kernel Module / Subsystem |
| --- | --- | --- |
| **SoC Power / Clocks / DVFS** | `NVDA6210` (`PEPD`), `NVDA8400` (`SSPM`) | `drivers/mailbox/` (SSPM/SCMI mailbox) + `drivers/soc/mediatek/power_wrap/` (LPS0 `_DSM` `11e00d56...`, default `s2idle`) + `drivers/firmware/arm_scmi/` + `cppc_cpufreq` |
| **SoC Buses (MediaTek MT89xx)** | `NVDA0240` (UART), `NVDA0200` (I2C0–6), `NVDA0210` (SPI0/2/3), `NVDA9221` (GPIO/EINT) | `8250_mtk`, `i2c-mt65xx`, `spi-mt65xx`, `pinctrl-mt8901` + `mtk-eint` (dynamic wake-event mask sync) |
| **Surface EC (SAM), Battery, Buttons, Thermal** | `MSHW0084` (`COM3` + `GPIOInt(20)`), `MSHW0733`, `MSHW0040`, `MSHW0800` (`TS01..12`) | `drivers/platform/surface/aggregator/` (`surface_aggregator`, `surface_battery`, `surface_ac`, `surface_platform_profile`, `surface_temp`), `soc_button_array`, ACPI thermal/hwmon |
| **Keyboard, Touchpad, Touchscreen, Sensor Hub** | `MSHW0794` & `MSHW0734` (`I2C3`), `MSHW0735` (`I2C1@0x34`), `MSFW1111` (`SPI3`) | `i2c-hid-acpi`, `hid-multitouch` (and `hid-haptic` for touchpad), `spi-hid` + `hid-sensor-hub` (IIO sensors) |
| **GPU, Display & NPU** | `PCI 10DE:2E03` (Seg 15), `NVDA200A` (`DLA0`) | Out-of-tree `nvidia-open` (`nvidia`, `nvidia-modeset`, `nvidia-drm`, `nvidia-uvm` + Surface carveout `ZONE_DEVICE` memmap & early-D3/hibernate fixes) or future `nova-core`; separate NPU/DLA driver for `NVDA200A` |
| **Storage, Card Reader, USB, USB4** | `1C5C:1069` NVMe, `10EC:525A` SD, `NVDA8000` xHCI, `NVDA8100` USB4 + `10DE:22CF` | `nvme` (with `NVME_QUIRK_SIMPLE_SUSPEND` for Surface Laptop Ultra), `rtsx_pci`, `xhci-plat` (ACPI `GpioInt` wake), `thunderbolt` (ACPI platform NHI + keep-routers-awake quirk), `ucsi_acpi` |
| **Wi-Fi 7 & Bluetooth** | `14C3:7925` (Seg 9), `USB 13D3:3609` | `mt7925e` (`mt76`), `btusb` + `btmtk` |
| **Audio** | `NVDA2014` (HDA), `NVDA9100` (SoundWire), `NVDA9022` (AFE), `NVDA8301..8303` (ADSP), Realtek `025D:0721` + `1320` | `snd-hda-tegra`/ACPI (HDMI/DP), `soundwire-mtk`, `snd-soc-mt8901-afe`, `snd-soc-rt721-sdca`, `snd-soc-rt1320-sdw`, optional `snd-sof-mt8901` |
| **Camera / ISP8** | `OVTI02C1` (`I2C0@0x36`), `SMO55F1` (`I2C4@0x10`), `NVDA2801..2860` (`ISP`/`SENI`/`GCE`/`CCU`) | V4L2 sensor drivers (`ov02c10`, `vd55g1`), `mtk-cmdq-mailbox` (`GCE0`), MediaTek ISP8 + CCU loader driver |

---

## 3. Initramfs (`dracut` / `initramfs-tools` / `mkinitcpio`)

Only the minimal subset of Layer 2 modules + Layer 4 firmware needed *before* rootfs mounts (e.g., to decrypt LUKS and display boot prompts):

- `nvme` (mounts rootfs on SK hynix `HFS001TFM9X189N`)
- `pinctrl-mt8901` + `i2c-mt65xx` + `i2c-hid-acpi` + `hid-generic` (enables the **I2C3 keyboard** at the LUKS passphrase prompt)
- `n1x-carveout-memmap` (must load *before* `nvidia-drm` if using early KMS on Surface Laptop Ultra)
- Optional: `nvidia-drm` + GSP firmware (leaving `nvidia` *out* of initramfs and relying on `simpledrm` until userspace also avoids `open-gpu-kernel-modules#1343` hibernation restore failures)

---

## 4. Firmware Blobs (`/lib/firmware/`, loaded via `request_firmware()`)

Read-only binary payloads loaded by kernel drivers at probe/resume time:

- **NVIDIA GPU**: official signed `gsp_gb10x` / `ucodes` from `linux-firmware/nvidia/` (hardware BROM-locked)
- **MediaTek MT7925**: upstream `linux-firmware/mediatek/mt7925/` Wi-Fi & BT RAM code
- **N1X Camera CCU & Audio DSPs** (if used): official hardware-signed CCU and HiFi DSP firmware images
- **Pre-flashed UEFI/Controller Firmwares**: UEFI, SAM, TCPM, Retimers, TCON, Touch, Touchpad, TPM, and SSD images live in on-board flash and are NOT loaded by Linux at boot; optional Linux-side updates belong in userspace **`fwupd`** (UEFI ESRT / Capsule / NVMe plugins).

---

## 5. Userspace System Plumbing (`udev`, `systemd`, `power-profiles-daemon`, `UPower`)

| Component | Surface Laptop Ultra + N1X Responsibilities |
| --- | --- |
| **`udev` (`/usr/lib/udev/rules.d/` & `hwdb`)** | Device permissions (`/dev/nvidia*`, `/dev/video*`, `/dev/hidraw*`); firing power-knob units on `cppc_cpufreq`/`btusb` bind; tagging Surface battery `CHARGE_LIMIT` for UPower; `libinput` pressure-pad / palm-rejection hwdb quirks for `MSHW0734`. |
| **`systemd` (`logind`, `sleep.conf.d`, `system-sleep`, units)** | Policy and sleep lifecycle: `MemorySleepMode=s2idle`, lid-close / `suspend-then-hibernate` policy; `nvidia-suspend`/`resume`/`hibernate` services; `post` sleep hooks to reapply CPPC `auto_select`/EPP and `btusb` `power/wakeup`; boot service keeping `/sys/devices/system/cpu/cpu0/online` bind-mounted read-only until CPU0 hotplug is safe. |
| **`power-profiles-daemon` (PPD)** | User-facing Performance / Balanced / Power-Saver switch over D-Bus: sets N1X **CPPC EPP** (`efficiency` / `performance` clusters, restored on `PrepareForSleep`) and **Surface SAM platform profile** (`surface_platform_profile`). |
| **Thermal Daemon (`thermald` / custom daemon)** | Closed-loop userspace thermal & fan policy across `TS01..TS12`, `NVDA0820` (`NPCF`), and SAM fan control (critical hardware safety trips stay in kernel thermal zones / firmware). |
| **`iio-sensor-proxy`** | Reads kernel IIO devices from `MSFW1111` (SPI3 sensor hub: ambient light sensor, accelerometer) and exposes them over D-Bus for auto-brightness and orientation. |

---

## 6. Media, Graphics, Input & Compute Userspace

| Component | Surface Laptop Ultra + N1X Responsibilities |
| --- | --- |
| **`alsa-ucm-conf` + `PipeWire` / `WirePlumber`** | ALSA UCM routing profiles for `mt8901` + Realtek `RT721` (headset/DMIC) + 2× `RT1320` (speakers); software EQ/crossover/limiter DSP chains; minimum quantum (`1024` frames) & jack-switch routing. |
| **`libcamera`** | Userspace 3A (AE/AWB/AF) and MediaTek ISP8 tuning pipelines on top of kernel V4L2 camera drivers. |
| **`libinput` + Wayland Compositor (`Mutter` / `KWin`) + `colord`** | Touchpad gesture/pressure thresholds, multi-touch touchscreen handling, eDP VRR (30–120 Hz) & backlight UI, and ICC display color profiles. |
| **Graphics & Compute Userspace (`NVIDIA GL/Vulkan/CUDA`, NPU runtime)** | `libcuda`, Vulkan/EGL/GBM, NVDEC/NVENC hardware video decode, and any custom userspace runtime interfacing with `DLA0` (`NVDA200A`). |

---

## 7. Where Does `IBus` Belong?

**No hardware driver or hardware key quirk belongs in `IBus`.**

The Linux keyboard input pipeline is strictly layered:
1. **`i2c-mt65xx` → `i2c-hid-acpi` → `hid-*` (Kernel)**: reads hardware HID reports over `I2C3` and translates physical keys (including Fn, brightness, mute, Copilot key) into standard Linux `KEY_*` evdev codes (with optional `udev` `hwdb` scancode remapping).
2. **`libinput` → Wayland Compositor + `XKB` (Userspace)**: handles keyboard layouts, shortcuts, and media/brightness key routing.
3. **`IBus` / `fcitx5` (High-Level Text Input Method)**: handles *only* text composition (CJK IMEs, emoji pickers, dead keys) after `XKB`, forwarding composed UTF-8 text to applications.

---

## Summary Design Principle

- **Kernel (`=y` / `=m`)** owns **hardware access, interrupts, DMA/IOMMU, safety trips, and standard Linux kernel ABIs** (`evdev`, `DRM/KMS`, `ALSA/ASoC`, `V4L2`, `IIO`, `hwmon`, `power_supply`, `netdev`, `thermal_zone`, `platform_profile`).
- **Userspace (`udev` / `systemd` / PPD / PipeWire / `libcamera` / compositor)** owns **policy, profiles, DSP/3A algorithms, color calibration, and sleep orchestration** on top of those standard ABIs.
