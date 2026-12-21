# Ubuntu 26.04 Desktop Live Environment Scout & Open Issues (`7.0.14-slu-n1x`)

Hardware and runtime audit captured directly from a live **Ubuntu 26.04.1 LTS (Resolute Raccoon) GNOME/Wayland** boot on the **Microsoft Surface Laptop Ultra (`Surface_Laptop_Ultra_2115`, UEFI `8.53.1`)** powered by the **NVIDIA RTX Spark N1X** SoC.

This document records:
1. Issues **diagnosed and closed** on the live Ubuntu installation (and persisted into [`linux-release/build-in-wsl.sh`](../linux-release/build-in-wsl.sh)),
2. **Remaining kernel / driver / firmware items** with exact ACPI definitions, MMIO/IRQ/HID evidence, and concrete next steps for follow-up fixes, and
3. The **verified working desktop hardware matrix**.

---

## 1. Audited Runtime Baseline

| Property | Value |
| --- | --- |
| **Hardware / DMI** | `Microsoft Corporation` / `Microsoft Surface Laptop Ultra` / BIOS `8.53.1` |
| **OS / Desktop** | Ubuntu 26.04.1 LTS (`aarch64`), GNOME Shell on Wayland (`gdm3`), `libinput 1.31.1-1ubuntu1.2`, PipeWire `1.6.2` |
| **Kernel** | `Linux 7.0.14-slu-n1x #25 SMP PREEMPT aarch64` (`slu_n1x_carveout` loaded) |
| **GPU Driver** | `nvidia-open 620.73.04` (CUDA `13.5`, OpenGL `4.6.0`, OpenGL ES `3.2`, Vulkan `1.4.341`) |
| **CPU / Memory** | 20 cores (`10× Cortex-X925` + `10× Cortex-A725`), `30 GiB` RAM + `16 GiB` `/swapfile` (`resume_offset=2658304`) |
| **Storage** | SK hynix `PCB01` 1 TB NVMe (`nvme0n1p4` `ext4` root `48 GiB`, `nvme0n1p1` `/boot/efi`) |
| **Systemd Health** | `0` failed units |

---

## 2. Issues Diagnosed & Fixed (Live System + `build-in-wsl.sh`)

### 2.1 Touchpad Unresponsive in GNOME/Wayland (`MSHW0734:00 04F3:3358`)

- **Symptom**: Built-in touchpad did not move the cursor or register touches in Ubuntu Desktop.
- **Evidence**:
  - Kernel transport and drivers are healthy: `i2c_hid_acpi` + `hid-multitouch` bound on `\_SB_.I2C3` (`NVDA0200:03`, `i2c-3`, address `0x15`, `GpioInt` pin `0x1F`/31 Level ActiveLow), exposing `/dev/input/event5` (`136×89 mm`, `4226×2783`, 5-finger MT) and `/dev/hidraw1`.
  - IRQ 79 (`mt-eint 31`) actively increments on touch (`1135 → 1245`), and MT slot coordinates update (`ABS_MT_POSITION_X/Y`), with `ABS_MT_PRESSURE` reporting low single-digit values (e.g. `4`) on an axis range of `0..2048`.
  - Decoding `/sys/bus/hid/devices/0018:04F3:3358.0001/report_descriptor` (`1129` bytes) shows `04F3:3358` is an **Elan haptic pressurepad**:
    - Digitizer Touch Pad (`Report ID 0x52`) with `HID_DG_TIPPRESSURE` (`Usage 0x30`, `Logical Max 2048`, `Unit 0x0101` = `HID_UNIT_GRAM`) and Sensors Force (`Usage Page 0x20`, `Usage 0x0494`).
    - Simple Haptic Controller (`Usage Page 0x0e`, `Usage 0x01`): `Report ID 0x41` (Auto Trigger), `Report ID 0x43` (Manual Trigger), `Report ID 0x42` (Waveform list: `0x1008`, `0x1012`, `0x1013`, `0x1014`, `0x1015`), and `Report ID 0x40` (click force sensitivity, currently `0x02`).
    - Input Mode (`Feature 0x03`) is `0x03` (Windows Precision Touchpad mode).
  - **Exact Root Cause**:
    1. `# CONFIG_HID_HAPTIC is not set` in the running `7.0.14-slu-n1x` kernel config, so `hid-multitouch` did not set `INPUT_PROP_PRESSUREPAD`.
    2. `/usr/share/libinput/30-vendor-elantech.quirks` in `libinput 1.31.1` lists sibling Elan haptic pad `04F3:3355` with `AttrInputProp=+INPUT_PROP_PRESSUREPAD`, **not** `04F3:3358`.
    3. Without `INPUT_PROP_PRESSUREPAD`, `libinput` computed default pressure thresholds from the `0..2048` axis:
       ```text
       event5 - using pressure-based touch detection (204:245)
       event5 - palm: pressure threshold is 130
       ```
       Because touch-down required `>= 245` while palm rejection discarded anything `>= 130`, **no touch could ever register** (normal touches `~4` failed the `245` floor; hard presses `>= 245` were immediately dropped as palms).
- **Fix Applied**:
  - Installed `/etc/libinput/local-overrides.quirks` (and added it to [`linux-release/build-in-wsl.sh`](../linux-release/build-in-wsl.sh)):
    ```ini
    [Elan Haptic Touchpad (04F3:3358)]
    MatchBus=i2c
    MatchVendor=0x04F3
    MatchProduct=0x3358
    MatchUdevType=touchpad
    AttrInputProp=+INPUT_PROP_PRESSUREPAD

    [Microsoft Surface Laptop Ultra Keyboard (045E:0CC7)]
    MatchBus=i2c
    MatchVendor=0x045E
    MatchProduct=0x0CC7
    MatchUdevType=keyboard
    AttrKeyboardIntegration=internal
    ```
  - Verified with `libinput quirks list /dev/input/event5`, `libinput quirks list /dev/input/event8`, and `libinput.so.10` debug logs: `INPUT_PROP_PRESSUREPAD` enabled, pressure/palm deadlock eliminated, and Disable-While-Typing paired (`MSHW0734 <-> MSHW0794`).
  - Enabled `--enable HID_HAPTIC` in [`linux-release/build-in-wsl.sh`](../linux-release/build-in-wsl.sh) for future kernel builds: `drivers/hid/hid-haptic.c` in `NVIDIA/NV-Kernels` (`26.04_linux-nvidia-bos`) checks `HID_UNIT_GRAM` (`0x0101`) + auto/manual trigger reports and automatically sets `INPUT_PROP_PRESSUREPAD` and creates the force-feedback haptic device.
- **Follow-up for Fixer**:
  - Rebuild and deploy kernel with `CONFIG_HID_HAPTIC=y` to enable native Linux force-feedback haptic click control (beyond the userspace `libinput` quirk).
  - Consider upstreaming `04F3:3358` to `libinput` (`quirks/30-vendor-elantech.quirks`) and `045E:0CC7` to `30-vendor-microsoft.quirks`.

### 2.2 `systemd-backlight@backlight:nvidia_0.service` Boot Ordering Cycle

- **Symptom**: `journalctl -b -p err` reported an unbreakable systemd ordering cycle on boot, preventing screen brightness save/restore across reboots:
  ```text
  systemd-backlight@backlight:nvidia_0.service: Found ordering cycle:
    nvidia-persistenced.service/start after basic.target/start after sockets.target/start
    after systemd-hostnamed.socket/start after sysinit.target/start
    after systemd-backlight@backlight:nvidia_0.service/start - after nvidia-persistenced.service
  ```
- **Root Cause**: `/usr/lib/systemd/system/nvidia-persistenced.service` includes `Before=systemd-backlight@backlight:nvidia_0.service` while having `DefaultDependencies=yes` (`After=basic.target`). The existing drop-in `/etc/systemd/system/nvidia-persistenced.service.d/10-fix-backlight-cycle.conf` attempted `Before=`, which systemd does **not** treat as a resettable directive in drop-ins.
- **Fix Applied**: Replaced the drop-in with a full unit override at `/etc/systemd/system/nvidia-persistenced.service` omitting `Before=systemd-backlight@backlight:nvidia_0.service` (also added to [`linux-release/build-in-wsl.sh`](../linux-release/build-in-wsl.sh)). Verified with `systemctl daemon-reload`, `systemctl show`, and `systemctl start systemd-backlight@backlight:nvidia_0.service` (`active (exited)`).

### 2.3 Internal Microphone (`rt721` DMIC1) Default Capture Clipping

- **Symptom**: PipeWire defaulted `@DEFAULT_AUDIO_SOURCE@` to `1.00` (`rt721 FU1E Capture Volume = 63/63` = `+30 dB` on top of `FU15 Boost Volume = 1` = `+10 dB`), causing heavy ambient clipping (`RMS=17699.2`, `peak=32767` on `arecord -D plughw:1,7`).
- **Fix Applied**: Adjusted live PipeWire source volume to `0.68` (`FU1E = 49/63`); verified clean capture (`RMS=412.6`, `peak=1382`, `48 kHz` stereo).
- **Follow-up for Fixer**: Set a sane initial WirePlumber/UCM capture default (around `65–70%` / `FU1E ~43–49`) so fresh desktop installs don't clip out of the box.

---

## 3. Open Items for the Fixer (Kernel / Driver / Firmware Gaps)

### 3.1 USB4 Host Routers Unbound (`NVDA8100:00..02` / `ACPI0015`) — **High Priority**

- **Current State**:
  - `\_SB_.UBF0`, `\_SB_.UBF1`, `\_SB_.UBF2` (`NVDA8100:00..02`, `MODALIAS=acpi:NVDA8100:ACPI0015:`, `_STA = 0xF`) are enumerated as platform devices in IOMMU groups `1`, `3`, `5`, and `mtk_pwrap` tracks them (`SCMI dev_id=0x6, 0x7, 0x8`) and reports `USB4: SSPM released usb4 resources`.
  - Tunneled PCIe Root Ports (`000b:00:00.0`, `000c:00:00.0`, `000d:00:00.0`, `10de:22cf`) and xHCI controllers (`NVDA8000`) are bound and active.
  - **However, `/sys/bus/thunderbolt/devices/` is completely empty and `NVDA8100:00..02` have NO driver bound!**
- **Root Cause**:
  - Although `CONFIG_USB4=y` is enabled and patches `0007`–`0010` (which reference `thunderbolt-platform NVDA8100:02`) are applied, `NVIDIA/NV-Kernels` branch `26.04_linux-nvidia-bos` only builds PCI `nhi.c` (`drivers/thunderbolt/Makefile` has no platform NHI driver, and `/proc/kallsyms` has no `thunderbolt-platform` / `ACPI0015` platform driver).
- **Hardware Resources (from live `DSDT.dsl`)**:
  - `UBF0` (`NVDA8100:00`): MMIO `0x1DC40000 (+0x40000)`, `0x1D282000 (+0x2000)`, `0x1D200000 (+0x20000)`, `0x1D100000 (+0x40000)`, `0x1DCC0000 (+0x10000)`; GSIV IRQs `0x2BF` (`703`), `0x2BE` (`702`).
  - `UBF1` (`NVDA8100:01`) and `UBF2` (`NVDA8100:02`): analogous NHI + PHY windows (`0x1DC80000`, `0x1DEC0000`).
- **Action for Fixer**:
  - Port/add the `thunderbolt-platform` (`ACPI0015` / `NVDA8100`) platform NHI driver patch (from Canonical's `ppa:canonical-nvidia/rtx-spark` / community N1X tree where patches `0007`–`0010` originated) into `linux-release/patches/` so `NVDA8100:00..02` bind and USB4 DisplayPort/PCIe tunneling & docks work.
  - Also check whether Type-C/UCSI (`CONFIG_UCSI_ACPI` / SAM UCSI) needs wiring so `/sys/class/typec/` is populated.

### 3.2 SPI Sensor Hub Inactive (`MSFW1111` / `\_SB_.SENH` on `SPI3` + `SCP0` `NVDA8200`) — **Medium Priority**

- **Current State**:
  - `spi_hid_acpi` binds cleanly to `spi-MSFW1111:00` (`modalias=acpi:MSFW1111:PNP0C51:`) on `NVDA0210:02` (`\_SB_.SPI3`, `mtk-spi`).
  - `hid_sensor_hub` and all `hid_sensor_*` modules (`als`, `accel_3d`, `gyro_3d`, `magn_3d`, `incl_3d`, `rotation`, `custom`) are loaded, and `iio-sensor-proxy` is installed.
  - **However, `/sys/bus/iio/devices/` is empty**: `spi-MSFW1111:00` records `0` SPI transfers, `0` bytes, `0` errors, and `0` interrupts on IRQ 231 (`mt-eint 190 Edge`), even after unbind/rebind.
- **Root Cause (from live `DSDT.dsl` lines `16753–16868` & `15690–15750`)**:
  - `\_SB_.SENH` (`MSFW1111`) is **not** a standalone external SPI chip — it is backed by the **MediaTek Sensor Co-Processor `\_SB_.SCP0` (`NVDA8200`)**:
    - `SENH._RST` writes `1` to `0x1AB20008` (`SCP0`'s IPC interrupt register window `0x1AB20000 + 0x08`).
    - `SENH` signals host ready via virtual/internal EINT pin `0x00BE` (`190`, `GpioInt(Edge, ActiveLow, SharedAndWake, PullUp)` — `/sys/kernel/debug/gpio` shows `gpio-190 (|SENH GpioInt(0)) in ? IRQ ACTIVE LOW`, same internal EINT range `182..208` as USB wakeup EINTs).
  - `NVDA8200:00` (`\_SB_.SCP0`, `_STA = 0xF`, IOMMU group `34`, MMIO `0x10001000`, `0x1A800000 +0x80000` SRAM, `0x1AB20000`, `0x1AAA0000`, `0x1AAB0000`, IRQs `746, 747, 749, 750, 408`) has **no driver bound**:
    - `mtk_scp.ko` only has OF/Device-Tree match tables (`mediatek,mt8183..mt8195-scp`), no ACPI `NVDA8200` match.
    - No MediaTek SCP firmware image exists in `/lib/firmware/mediatek/`.
- **Action for Fixer**:
  - Verify whether UEFI leaves `SCP0` halted (requiring Windows-extracted/signed SCP firmware + ACPI `NVDA8200` remoteproc loader) or if `SCP0` is already running and only missing clock/power-domain enable or EINT `190` routing in `pinctrl-mt8901`.

### 3.3 Front RGB & IR Cameras (`OVTI02C1` / `SMO55F1` / MediaTek ISP8 `NVDA28xx`) — **Low/Hard Priority**

- **Current State**:
  - `i2c-OVTI02C1:00` (`\_SB_.CAMF`, OmniVision OV02C10 on `I2C0`) fails deferred probe: `ov02c10: failed to get imaging clock`.
  - `i2c-SMO55F1:00` (ST VD55G1 IR on `I2C4`) is unbound (`vd55g1.ko` present as module, no ACPI match/clock/ISP graph).
  - All MediaTek ISP8 / GCE / CCU platform devices (`NVDA2801`, `NVDA2802`, `NVDA2803`, `NVDA2808`, `NVDA2820`, `NVDA2830`, `NVDA2840`, `NVDA2841`, `NVDA2850`, `NVDA2860`) are unbound; no `/dev/video*` nodes exist.
- **Root Cause**: Requires a Linux MediaTek ISP8 (`mt8991`/`mt8971`) V4L2/CSI-2 + GCE CMDQ driver and signed `nvCCU.img` loader for `CCU0` (`NVDA2808`).

### 3.4 ACPI Thermal Zones (`PSYS` / `PSOC`) Bogus Temperatures — **Cosmetic / Optional Cleanup**

- **Current State**:
  - `thermal_zone0` (`TSOC`) and `thermal_zone3..9` (`TS0E`, `TS0P`, `TS1E`, `TS1P`, `TGPU`, `TDLA`) report valid temperatures (`43–47 °C`).
  - `thermal_zone1` (`PSYS`, `0x1C23880C`) and `thermal_zone2` (`PSOC`, `0x1C238800`) report `339–860 °C` (and `-95 °C` at early boot).
  - All 10 `acpitz` zones log `[Firmware Bug]: Invalid critical threshold (-274000)` / `No valid trip points!` at boot.
- **Root Cause (from live `DSDT.dsl` lines `16871–16925`)**:
  - `PSYS` and `PSOC` read `MTEL` **power telemetry** registers (`0x1C23880C`, `0x1C238800`) rather than temperatures, and all `_TZ` zones set `Name (TCRT, 0x7FFFFFFF)` (which overflows to `-274000 mC`, so Linux safely ignores `_CRT` and never triggers false thermal shutdown).
  - `thermald` is inactive, and real chassis/SoC temperatures are exposed cleanly via `surface_thermal` (`hwmon4`, 11 sensors `30–43 °C`).
- **Action for Fixer**: Optional — either keep as-is (safe), suppress `PSYS`/`PSOC` in `drivers/acpi/thermal.c`, or use `thermal.off=1` if monitoring tools complain about `hwmon0` `temp2`/`temp3`.

### 3.5 Unbound Platform / I2C Devices (Informational)

- `\_SB_.I2C2.FINK` (`MSHW0380` on `I2C2`): `SSDT3.dsl` (`SsdtSurf`) defines GPIO `0x2D` (`IoRestrictionOutputOnly`) and four I2C2 addresses (`0x60`, `0x62`, `0x6C`, `0x40`). No upstream Linux driver; no observed functional impact.
- `NVDA200A` (`DLA0` NPU), `NVDA3000`/`300A`/`300B` (`SVP0`), `NVDA8301..8303` (Audio HiFi DSPs — host-DMA SoundWire works without DSP offload), `NVDA8600`/`8601` (`ROT0`/Pluton), `NVDA8810` (`MTEL`), `MSHW0299` (`SAPD`), `MSHW0731`, `MSHW0800:00..0a` (ACPI thermal proxies already covered by `surface_temp`).
- Minor boot log noise:
  - `UL1_FE: ASoC: no backend DAIs enabled for UL1_FE` — harmless probe of unused headset mic PCM (`hw:1,8`) by PipeWire when no headset is plugged in.
  - `mtk_sdw_mc: ASoC: driver name too long 'mt8901-soundwire' -> 'mt8901-soundwir'` — cosmetic 15-char truncation (UCM already matches `mt8901-soundwir`).
  - `i2c_hid_acpi i2c-MSHW0734:00: i2c_hid_get_input: IRQ triggered but there's no data` — occasional benign spurious I2C-HID IRQ.
  - `GICv3: [Firmware Bug]: Illegal GSI2 translation request` and `mtk_pwrap NVDA6210:00: Not find device config data` — benign boot messages.

---

## 4. Verified Working Desktop Hardware Matrix

| Subsystem | Status | Verified Details |
| --- | --- | --- |
| **Blackwell GB20B iGPU & Display** | Working | `nvidia-open 620.73.04`, `3270×2180` `eDP-1`, OpenGL 4.6 / Vulkan 1.4 / GNOME Wayland accelerated, `44 °C` / `1 W` idle, backlight `nvidia_0` (persistence cycle fixed) |
| **SoundWire Speakers & Internal Mic** | Working | `mt8901-soundwire` (`2× RT1320` + `RT721`), PipeWire `Built-in Audio Speakers` & `Built-in Audio Internal Microphone` (`hw:1,7` verified live; default source volume tuned to `68%`) + NVIDIA HDMI audio |
| **Wi-Fi 7 & Bluetooth** | Working | MediaTek `MT7925` (`wlP9p1s0` connected) & USB BT (`13d3:3609`, `hci0` powered & unblocked) |
| **Touchpad (`MSHW0734` `04F3:3358`)** | Fixed (needs re-login) | `INPUT_PROP_PRESSUREPAD` quirk installed & verified in `libinput`; `CONFIG_HID_HAPTIC=y` added to `build-in-wsl.sh` for next kernel build |
| **Keyboard & Touchscreen** | Working | `MSHW0794` (`045E:0CC7`, `event8`, DWT paired, `microsoft::kbd_backlight` `2/3`) & `MSHW0735` (`1FD2:4003`, `event11`) |
| **Surface SAM EC** | Working | `BAT1` (`50%`, `charge_control_end_threshold=80`), `ADP1`, `surface_fan`, 11× `surface_thermal`, `power-profiles-daemon` (`low-power`/`balanced`/`balanced-performance`/`performance`), Lid Switch, Power Button |
| **CPUFreq / Sleep / Hibernation** | Ready | `cppc_cpufreq` (`schedutil`, all 20 cores), `s2idle` default, `/swapfile` `16 GiB` with matching `resume_offset=2658304` in `grub.cfg`, `10-slu-n1x-sleep` hook, `/dev/tpm0` |
| **Storage / Card Reader / USB 3** | Working | SK hynix NVMe, Realtek `RTS525A` (`rtsx_pci_sdmmc`), 4× `NVDA8000` xHCI controllers |

---

## 5. Incremental Follow-Up Fixes Deployed (In-Place Update to Partition 4 & ESP)

All remaining actionable kernel and driver items from Sections 2 and 3 have been implemented in [`linux-release/patches/`](../linux-release/patches/), synced into [`linux-release/build-ubuntu-desktop-in-wsl.sh`](../linux-release/build-ubuntu-desktop-in-wsl.sh) and [`linux-release/build-in-wsl.sh`](../linux-release/build-in-wsl.sh), and deployed **incrementally in-place** to Disk 0 Partition 4 (`e2fsck -fn` clean, preserving all user customizations and `/swapfile` `resume_offset=2658304`) and ESP (`\EFI\slu-n1x\vmlinuz` + `initrd.img`, preserving `grub.cfg`):

1. **USB4 Host Routers (`NVDA8100:00..02` / `ACPI0015`) — [`0031-thunderbolt-acpi-platform-nhi-n1x.patch`](../linux-release/patches/0031-thunderbolt-acpi-platform-nhi-n1x.patch)**:
   - Decoupled the `7.0.14` Thunderbolt/USB4 NHI core from PCI-only device/PM assumptions and added `thunderbolt_platform.ko` (`CONFIG_USB4_PLATFORM_NHI=m`) matching `ACPI` `NVDA8100`.
   - Updated `mtk_pwrap` (`power_wrap.c`) to retain SSPM USB4 resources by default on N1X laptops (`NVDA0200` present) and expose `mtk_pwrap_usb4_released()`.
   - Reports SMMU DMA protection across external-facing tunneled PCIe Root Ports (`10de:22cf`), holds tunneled Root Ports in `D0` while a PCIe tunnel is active so `pciehp` detects hotplugged PCIe endpoints, and preserves active DP/USB3/PCIe tunnels across `s2idle` when `QUIRK_NO_SYSTEM_SLEEP` keeps the routers powered.
2. **Surface SAM HID Type-C UCSI (`0019:045E:0C97`) — [`0032-usb-typec-ucsi-surface-hid.patch`](../linux-release/patches/0032-usb-typec-ucsi-surface-hid.patch)**:
   - Added `ucsi_surface_hid.ko` (`CONFIG_UCSI_SURFACE_HID=m`, `CONFIG_HIDRAW=y`) binding Surface SAM HID device `045e:0c97` and wiring its 49-byte Feature Report `0x32` (`VERSION`, `CCI`, `CONTROL`, `MESSAGE_IN`, `MESSAGE_OUT`) into the Linux UCSI core.
   - Hardware validation revealed that SAM `045e:0c97` sends a **3-byte Input Report `0x32` doorbell (`[0x32, u16]`)** rather than an inline 49-byte report; `ucsi_surface_hid_raw_event()` now accepts short `0x32` doorbells and reads CCI via `GET_REPORT` in `notify_work`, populating `/sys/class/typec/port0..2` (`USB Type-C 1.3`, `PD 3.0`) and partner/cable nodes cleanly.
3. **MediaTek `SCP0` (`NVDA8200`) & `SENH` (`MSFW1111`) SPI-HID Sensor Hub — [`0033-soc-mediatek-scp-acpi-nvda8200.patch`](../linux-release/patches/0033-soc-mediatek-scp-acpi-nvda8200.patch) & updated [`0028-hid-spi-hid-acpi-sensor-hub.patch`](../linux-release/patches/0028-hid-spi-hid-acpi-sensor-hub.patch)**:
   - Diagnosed why `spi-MSFW1111:00` saw `0` IRQs and `0` SPI transfers:
     1. `spi_hid_acpi_deassert_reset()` previously called `device_reset(&conf->adev->dev)`, where `adev->dev.fwnode` is `NULL` on `struct acpi_device`, causing `__device_reset()` to return `-EINVAL` without ever evaluating `\_SB_.SENH._RST` (`SETI = One` at `0x1AB20008`). Fixed `spi_hid_acpi_deassert_reset()` to evaluate `_RST` directly via `acpi_evaluate_object(acpi_device_handle(conf->adev), "_RST", ...)` and unmasked edge-triggered virtual EINT `190` (`enable_irq`) **before** deasserting reset on both initial probe and resume.
     2. Added `mtk-scp-acpi` (`CONFIG_MTK_SCP_ACPI=y`, registered at `subsys_initcall` ahead of `spi_hid_acpi`) to bind `NVDA8200` using non-exclusive `devm_ioremap()` (avoiding conflicts with `SENH._RST`'s `SystemMemory` `OperationRegion` at `0x1AB20008`), drain/acknowledge outbound `MBOX0`/`MBOX1` interrupts (`+0x104` → `+0x10c`), perform the `SCP0` IPC wake/sleep-release handshake (`BIT(8)` / `BIT(12)` at `0x1AB20008`), and forward any factory sensor calibration variables stored in EFI NVRAM (`SCPCaliResult` + `NvSCPVar_0..9`).
4. **Native Haptic Pressurepad Support (`04F3:3358`)**:
   - Enabled `CONFIG_HID_HAPTIC=y` in the deployed `7.0.14-slu-n1x` kernel alongside `/etc/libinput/local-overrides.quirks`, enabling kernel-level `INPUT_PROP_PRESSUREPAD` and HID Simple Haptic Controller support.
5. **ACPI Thermal Power-Telemetry Filtering (`PSYS` / `PSOC`) & Initial Mic Gain**:
   - Updated [`0025-acpi-thermal-skip-slu-power-telemetry.patch`](../linux-release/patches/0025-acpi-thermal-skip-slu-power-telemetry.patch) to include `Microsoft Corporation` / `Microsoft Surface Laptop Ultra` in `acpi_thermal_power_telemetry_dmi[]` so `PSYS` and `PSOC` power-telemetry registers are no longer exposed as bogus `339–860 °C` thermal zones while preserving all 8 real SoC temperature zones and 11 `surface_thermal` sensors.
   - Tuned the UCM template initial `rt721 FU1E Capture Volume` to `45/63` (`~68%`), complementing [`0004-nvme-pci-surface-laptop-ultra-simple-suspend.patch`](../linux-release/patches/0004-nvme-pci-surface-laptop-ultra-simple-suspend.patch) (`NVME_QUIRK_SIMPLE_SUSPEND`).
6. **Surface Laptop Ultra Keyboard Backlight (`0018:045E:0CC7`) — [`0027-hid-microsoft-slu-kbd-backlight-and-micmute.patch`](../linux-release/patches/0027-hid-microsoft-slu-kbd-backlight-and-micmute.patch)**:
   - Completed `drivers/hid/hid-microsoft.c` (`CONFIG_HID_MICROSOFT=m`) alongside `hid-input.c` (`KEY_MICMUTE`), keeping `HID_QUIRK_INPUT_PER_APP` so all 4 input nodes remain separate for libinput Disable-While-Typing.
   - Reads the 4 discrete brightness levels (`0, 3, 6, 12`) from Feature Report `0xD5`, writes levels via **`hid_hw_output_report()`** (I2C-HID Output register, matching Windows `hidi2c.sys`; firmware ignores `HID_REQ_SET_REPORT` over the Command register), handles hotkey Input Report `0xD5` notifications, and exposes `/sys/class/leds/microsoft::kbd_backlight` + UPower `/org/freedesktop/UPower/KbdBacklight` (`0..3`, verified live against hardware Feature `0xD6`).
