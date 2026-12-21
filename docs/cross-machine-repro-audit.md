# Cross-Machine Reproduction Audit: Root Causes of Audio Silence, Desktop Stutter & Peripheral Gaps (`b88c1d0`)

When [`linux-release/build-ubuntu-desktop-in-wsl.sh`](../linux-release/build-ubuntu-desktop-in-wsl.sh) and [`linux-release/deploy-ubuntu-and-grub.ps1`](../linux-release/deploy-ubuntu-and-grub.ps1) (commit `b88c1d0`) were tested from a fresh clone on a second **Microsoft Surface Laptop Ultra (`Surface_Laptop_Ultra_2115`, NVIDIA RTX Spark N1X)**, the system booted into GNOME Desktop but exhibited:

1. **No working audio** (speakers, headphones, internal studio microphones, and USB-C/DisplayPort audio silent or missing in PipeWire),
2. **Periodic UI / compositor stutter and frame hitching**, and
3. **Missing desktop hardware integrations** (power profiles, keyboard backlight, AC unplug state, battery charge threshold, USB4/Type-C docks, SPI sensor hub, bogus `339–860 °C` ACPI thermal zones, and unconfigured S4 `/swapfile`).

Auditing `b88c1d0` line-by-line against the hardware-validated live desktop environment reveals the exact root cause of every symptom. All fixes below have now been committed into [`linux-release/patches/`](../linux-release/patches/) (`0024`–`0033`, all verified zero-fuzz) and folded directly into [`linux-release/build-ubuntu-desktop-in-wsl.sh`](../linux-release/build-ubuntu-desktop-in-wsl.sh).

---

## 1. Why Sound Did Not Work

Four independent layers are required for working audio on Surface Laptop Ultra + N1X; `b88c1d0` included only the first (SoundWire Link 0 8 mA bus attachment via patches `0016` and `0018`) and omitted the remaining three:

### 1.1 Missing ALSA UCM2 Profile & Disconnected MT8901 AFE Digital Crossbar (Primary Cause)
- **What happened**: All three SoundWire Link 0 peripherals (`2× RT1320` smart amplifiers + `RT721` jack/DMIC codec) attached on the bus, and `snd_soc_mt8901_sdw` registered the ALSA card, **but every playback and capture path remained disconnected inside the SoC**.
- **Root cause**:
  1. Upstream `alsa-ucm-conf` in Ubuntu 26.04 ships **no UCM2 profile** for `mt8901-soundwire` (whose 15-character ALSA `driver` field is also truncated by ASoC to **`mt8901-soundwir`**).
  2. On MediaTek `MT8901`, the SoundWire ports (`PDI2`, `PDI3`, `PDI7`, `PDI8`) sit behind the **MT8901 AFE digital audio crossbar**, whose routing switches all power up to `0` (disconnected):
     - **Quad Speakers (`DL0`, `hw:Card,0`)** require: `O150 I032 Switch = 1`, `O151 I033 Switch = 1`, `PDI2 Demux = DP2`, `Speaker Switch = 1`, `rt1320-1/2 OT23 L/R Switch = 1`, `rt1320-1 RX Channel Select = L,L`, `rt1320-2 RX Channel Select = R,R`, and `rt1320-1/2 FU21 Playback Volume`.
     - **3.5 mm Headphones (`DL0`, `hw:Card,0`)** require: `O152 I032 Switch = 1`, `O153 I033 Switch = 1`, `PDI3 Demux = DP3`, `Headphone Switch = 1`, and `rt721 FU05 Playback Volume`.
     - **Internal Studio Microphones (`UL0`, `hw:Card,7`)** require: `PDI8 Mux = DP8`, `O018 I170 Switch = 1`, `O019 I171 Switch = 1`, `rt721 ADC 08 L/R Mux = DMIC1 RE / DMIC1 FE`, `rt721 FU15 Boost Volume = 1`, `rt721 FU1E Capture Switch = 1`, and calibrated `rt721 FU1E Capture Volume = 45/63` (default `63/63` = `+30 dB` clips heavily).
     - **Headset Jack Mic (`UL1`, `hw:Card,8`)** requires: `PDI7 Mux = DP7`, `O020 I168 Switch = 1`, `O021 I169 Switch = 1`, `rt721 ADC 09 Mux = MIC2`, `Headset Mic Switch = 1`.
  3. `b88c1d0` wrote **zero files** under `/usr/share/alsa/ucm2/` and installed `apt-get install --no-install-recommends` before `ubuntu-desktop-minimal` without explicitly ensuring `alsa-ucm-conf`, `pipewire-audio`, and `wireplumber` had a `mt8901-soundwir` UCM profile. Without UCM2 + initial mixer programming (`slu-n1x-audio-init.service`), PipeWire either probes unrouted front-end PCMs (`UL1_FE: ASoC: no backend DAIs enabled`) or sends audio into an open crossbar.

### 1.2 Missing `RT1320` Regcache Sync on SoundWire Attach (`0024`)
- **What happened**: Even if mixer controls are written early during boot while SoundWire Link 0 is still completing enumeration, the `RT1320` amplifiers stay silent.
- **Root cause**: Patch [`0024-audio-rt1320-regcache-and-mt8901-ssid.patch`](../linux-release/patches/0024-audio-rt1320-regcache-and-mt8901-ssid.patch) was uncommitted at `b88c1d0`. Without `0024`, `rt1320-sdw` does not flush cached mixer writes (`regcache_sync`) to hardware upon peripheral attach, and `mt8901-sdw` does not populate the card's ACPI `_SUB` subsystem ID (`1414:0109`).

### 1.3 Missing NVIDIA DisplayPort / USB-C HDA Audio (`SND_HDA_ACPI`)
- **Root cause**: `b88c1d0` enabled `CONFIG_SND_HDA_TEGRA=m` but omitted `CONFIG_SND_HDA_INTEL=m`, `CONFIG_SND_HDA_ACPI=m`, `CONFIG_SND_HDA_CODEC_HDMI=m`, `CONFIG_SND_HDA_CODEC_HDMI_NVIDIA=m`, `CONFIG_SND_HDA_GENERIC=m`, and the `/usr/share/alsa/ucm2/conf.d/hda-acpi/hda-acpi.conf` UCM symlink needed for `\_SB_.HDA0` (`NVDA0320`) HDMI/DP audio over USB-C monitors.

---

## 2. Why Desktop Stutter & Frame Hitching Occurred

Six distinct GPU, CPU frequency, kernel command-line, and Wayland/EGL configuration omissions in `b88c1d0` combined to produce visible desktop stutter:

### 2.1 Blackwell GB20B PCI Runtime PM Left on `"auto"` (`10de:2e03`)
- **Root cause**: `b88c1d0` installed **no `/etc/udev/rules.d/` rules**. Without `SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{device}=="0x2e03", TEST=="power/control", ATTR{power/control}="on"`, Linux runtime PM repeatedly attempts idle power transitions on the Zero-FB Blackwell iGPU (`000f:01:00.0`) between desktop frames.

### 2.2 Constrained CPPC CPU Frequencies & Broken `power-profiles-daemon` (`0026`)
- **Root cause**:
  1. `b88c1d0` omitted `slu-n1x-power-knobs.service`, which unlocks the full CPPC frequency envelope (`1.38–4.00 GHz` across the 10× Cortex-X925 cores and `0.34–2.81 GHz` across the 10× Cortex-A725 cores) and enables hardware autonomous frequency selection (`auto_select=1`) on boot and after suspend/hibernate.
  2. `b88c1d0` lacked Patch [`0026-surface-sam-profile-charger-temp-battery.patch`](../linux-release/patches/0026-surface-sam-profile-charger-temp-battery.patch). Surface Laptop Ultra's SAM firmware returns profile `0` on initial `TMP` profile reads, causing unpatched `surface_platform_profile` to fail initialization and preventing `power-profiles-daemon` from managing performance states.

### 2.3 Missing Lock-Free NVKMS DRM Event Patch on `nvidia-open 620.73.04` (`0030`)
- **Root cause**: `b88c1d0` applied [`0017-nvidia-620-gb20b-suspend-and-shutdown.patch`](../linux-release/patches/0017-nvidia-620-gb20b-suspend-and-shutdown.patch) to `nvidia-open 620.73.04` but did **not** apply [`0030-nvidia-620-drm-usbc-dp-hotplug-and-oled-backlight.patch`](../linux-release/patches/0030-nvidia-620-drm-usbc-dp-hotplug-and-oled-backlight.patch). Without `0030`, `nvidia-drm` acquires `dev->mode_config.mutex` on the NVKMS event kthread during connector/topology/content-protection events, stalling atomic page-flip completion in Mutter/Wayland (as well as omitting eDP 1.5 DPCD AUX OLED luminance control and reporting USB-C DP connectors as `DRM_MODE_CONNECTOR_Unknown`).

### 2.4 Missing Wayland/XWayland NVIDIA Userspace Libraries, `UDMABUF`, `nvidia_uvm`, & Mixed-Coherency Profile
- **Root cause**:
  - `b88c1d0` ran `apt-get install --no-install-recommends` for NVIDIA packages without `libnvidia-egl-wayland1`, `libnvidia-fbc1-620`, or `xserver-xorg-video-nvidia-620`, degrading EGL Wayland / XWayland client acceleration.
  - `b88c1d0` omitted `/etc/nvidia/nvidia-application-profiles-rc` (`UseNonATSGpuInMixedCoherencySystems` for `libGLX.so.0`), which is required on N1X's mixed-coherency non-ATS SMMU setup.
  - `b88c1d0` omitted `CONFIG_UDMABUF=y` in Kconfig (used by GTK4/Wayland/PipeWire shared-memory dmabuf zero-copy paths) and omitted `nvidia_uvm` + `NVreg_UseKernelSuspendNotifiers=1 NVreg_PreserveVideoMemoryAllocations=1` in `/etc/modules-load.d/` and `/etc/modprobe.d/`.

### 2.5 Missing GDM3 / `nvidia_drm` Seat & Startup Ordering
- **Root cause**: `b88c1d0` omitted `SUBSYSTEM=="drm", KERNEL=="card[0-9]*", TAG+="seat", TAG+="master-of-seat"` and `/etc/systemd/system/gdm.service.d/10-slu-after-nvidia.conf` (`After=systemd-modules-load.service slu-n1x-audio-init.service`), allowing GDM3/Mutter to race against the `simpledrm` → `nvidia_drm` framebuffer handover.

### 2.6 Verbose `loglevel=7` Synchronous Framebuffer Console Rendering in `grub.cfg`
- **Root cause**: `b88c1d0` booted the normal desktop entry with `printk.always_kmsg_dump=1 pstore.compress=none loglevel=7` on `console=tty0`. Synchronous `fbcon` glyph rendering across a `3270×2180` panel on every `KERN_INFO`/`KERN_DEBUG` message introduces multi-millisecond CPU latency spikes during runtime Wi-Fi, I2C-HID, or ACPI activity (`loglevel=4` eliminates runtime console stalls while keeping warnings/errors).

---

## 3. Additional Missing Hardware & Desktop Features ("etc.") in `b88c1d0`

Because patches `0024`–`0033` had not yet been committed to `origin/main` when `b88c1d0` was tested on the second machine, the following platform subsystems were also missing or degraded:

| Subsystem | Symptom on `b88c1d0` | Root Cause & Fix Now Integrated |
| --- | --- | --- |
| **USB4 / Thunderbolt Host Routers (`NVDA8100:00..02`)** | USB4/TB docks, PCIe tunnels, and USB4 DP monitors inactive; `/sys/bus/thunderbolt/devices/` empty | `NV-Kernels` 7.0 only built PCI `nhi.c` and `mtk_pwrap` released SSPM USB4 resources at boot. Fixed by [`0029`](../linux-release/patches/0029-usb-typec-pci-usb4-and-pwrap-fixes.patch) + [`0031-thunderbolt-acpi-platform-nhi-n1x.patch`](../linux-release/patches/0031-thunderbolt-acpi-platform-nhi-n1x.patch) (`thunderbolt_platform.ko`, SSPM USB4 retention on N1X laptops, SMMU DMA protection reporting, tunneled Root Port `D0` hold). |
| **USB Type-C UCSI Port Status (`045e:0c97`)** | `/sys/class/typec/` empty; no Type-C power/role/altmode telemetry | Surface Laptop Ultra exposes UCSI over Surface SAM HID `045e:0c97` (49-byte Feature Report `0x32` + 3-byte Input Report `0x32` doorbell) instead of ACPI `PNP0CA0`. Fixed by [`0032-usb-typec-ucsi-surface-hid.patch`](../linux-release/patches/0032-usb-typec-ucsi-surface-hid.patch) (`ucsi_surface_hid.ko`, `CONFIG_HIDRAW=y`), populating `/sys/class/typec/port0..2`. |
| **SPI Sensor Hub (`SENH` `MSFW1111` + `SCP0` `NVDA8200`)** | `/sys/bus/iio/devices/` empty (no ambient light or orientation sensors) | Missing `spi-hid` / `spi-hid-acpi` (`PNP0C51`), `SENH._RST` direct evaluation, edge EINT `190` pre-unmask, and `NVDA8200` `SCP0` IPC/mailbox driver. Fixed by [`0028`](../linux-release/patches/0028-hid-spi-hid-acpi-sensor-hub.patch) + [`0033-soc-mediatek-scp-acpi-nvda8200.patch`](../linux-release/patches/0033-soc-mediatek-scp-acpi-nvda8200.patch) + `iio-sensor-proxy`. |
| **Keyboard Backlight & Mic-Mute Key (`045E:0CC7`)** | No keyboard backlight slider/key control; mic-mute hotkey dead | Missing [`0027-hid-microsoft-slu-kbd-backlight-and-micmute.patch`](../linux-release/patches/0027-hid-microsoft-slu-kbd-backlight-and-micmute.patch) (`drivers/hid/hid-microsoft.c` `microsoft::kbd_backlight` LED class using Feature `0xD5` levels `0/3/6/12` + `hid_hw_output_report()` Output `0xD5` + `HID_QUIRK_INPUT_PER_APP`, plus `0x00e1` → `KEY_MICMUTE`). |
| **AC Unplug, Battery 80% Limit, & `0 K` Thermal Sensors** | Battery stayed "Charging" on unplug; no charge limit; `-273.1 °C` hwmon channels | Missing [`0026-surface-sam-profile-charger-temp-battery.patch`](../linux-release/patches/0026-surface-sam-profile-charger-temp-battery.patch). |
| **ACPI `PSYS` / `PSOC` Thermal Zones** | `sensors` reported `339–860 °C` on `acpitz` `temp2`/`temp3` | `PSYS`/`PSOC` expose milliwatt power telemetry rather than temperatures. Filtered by [`0025-acpi-thermal-skip-slu-power-telemetry.patch`](../linux-release/patches/0025-acpi-thermal-skip-slu-power-telemetry.patch). |
| **S4 Hibernation Out-of-the-Box** | `systemctl hibernate` unavailable without manual swapfile & GRUB offset edits | Replaced `slu-n1x-resizefs.service` with `slu-n1x-firstboot-storage.service` (expands `ext4` online, allocates a 16 GiB `/swapfile`, computes physical `filefrag` `resume_offset`, and updates `/boot/efi/EFI/slu-n1x/grub.cfg`) + post-hibernate DRM hotplug refresh in `10-slu-n1x-sleep`. |
| **Lid / Keyboard / Touchpad Wake & Touchpad Defaults** | Lid/keyboard wake not armed via udev; tap-to-click disabled by default | Added `/etc/udev/rules.d/99-slu-n1x-desktop.rules` wake rules (`PNP0C0D`, `MSHW0040`, `MSHW0794`, `MSHW0734`, BT `13d3:3609`), `/usr/share/glib-2.0/schemas/99_slu_peripherals.gschema.override`, `/etc/bluetooth` `0555` mode, and `gnome-initial-setup-done`. |

---

## 4. Verification of Unified Repository State

[`linux-release/build-ubuntu-desktop-in-wsl.sh`](../linux-release/build-ubuntu-desktop-in-wsl.sh) now combines:
- All **30 active kernel patches** (`0001`–`0010`, `0012`–`0016`, `0018`–`0029`, `0031`–`0033`, all verified `patch -p1 --fuzz=0`) + **both `nvidia-open 620.73.04` patches** (`0017` and `0030`),
- The full Ubuntu 26.04 baseline networking/netfilter/container/VPN/filesystem Kconfig from `b88c1d0` **plus** `CONFIG_UDMABUF=y`, `CONFIG_HIDRAW=y`, `CONFIG_HID_HAPTIC=y`, `CONFIG_HID_MICROSOFT=m`, `CONFIG_MTK_SCP_ACPI=y`, `CONFIG_USB4_PLATFORM_NHI=m`, `CONFIG_UCSI_SURFACE_HID=m`, `CONFIG_SPI_HID_ACPI=m`, `CONFIG_SND_HDA_ACPI=m`, and `CONFIG_HID_SENSOR_*=m`,
- Complete MT8901 SoundWire Link 0 ALSA UCM2 profiles (`mt8901-soundwir` + `hda-acpi`) and `slu-n1x-audio-init.service`, and
- All GPU/CPPC/Wayland/GDM/udev stutter and power-management configurations, alongside [`linux-release/update-partition-incremental.ps1`](../linux-release/update-partition-incremental.ps1) for non-destructive in-place updates on already-deployed machines.
