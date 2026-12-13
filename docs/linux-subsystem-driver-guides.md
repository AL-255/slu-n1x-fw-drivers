# Linux Subsystem Driver Writing Guides (Surface Laptop Ultra + NVIDIA N1X)

This guide translates the N1X ACPI tables (`hardware/acpi/`) and upstream Linux / MediaTek MT89xx driver architecture into concrete implementation guidance for Linux `arch/arm64` kernel drivers.

---

## 1. SoC Serial Buses (`UART`, `I2C`, `SPI`) — MediaTek MT89xx Heritage

The ACPI resource layout (`Memory32Fixed` + APDMA pairs, EINT banks) and `NVIDIA/NV-Kernels` patches confirm that UART (`NVDA0240`), I2C (`NVDA0200`), and SPI (`NVDA0210`) are **MediaTek MT89xx IP blocks** exposed under `ACPI\NVDA*` HIDs instead of Device Tree.

### UART (`ACPI\NVDA0240`: `COM1 @ 0x16A00000`, `COM3 @ 0x16A30000`)
- **Upstream Linux match**: `drivers/tty/serial/8250/8250_mtk.c` (16550-compatible 32-bit MMIO + MediaTek `HIGHSPEED` / `FRACDIV` baud registers).
- **What to do**:
  1. `SPCR` already marks `COM1` (`0x16A00000`, GSIV `878`) as standard 16550 MMIO32 (`InterfaceType=0x01`), so `earlycon=uart,mmio32,0x16a00000` works immediately.
  2. Add an `acpi_device_id` entry for `"NVDA0240"` to `8250_mtk.c` (handling ACPI-provided clock rate or fixed fallback clock when DT `clocks` are absent; check `_DSD` in `DSDT_MSFT_00.aml`).
  3. **`COM3` (`0x16A30000`) is mission-critical**: it is the UART backing `ACPI\MSHW0084` (**Surface SAM EC**). Once `NVDA0240` registers as a `serdev` controller, Linux's upstream `surface_aggregator` driver can attach directly to `MSHW0084`!

### I2C (`ACPI\NVDA0200`: `I2C0..I2C6`)
- **Upstream Linux match**: `drivers/i2c/busses/i2c-mt65xx.c`.
- **Hardware layout from `DSDT_MSFT_00.aml`**: Every `NVDA0200` node exposes **two** `Memory32Fixed` regions + one GIC GSIV:
  - Resource 0 (`+0x1000`): MediaTek I2C controller registers (e.g., `I2C1 @ 0x16B80000`, `I2C3 @ 0x16000000`).
  - Resource 1 (`+0x80`): MediaTek **APDMA** channel registers (e.g., `0x16A90000` for `I2C1`, `0x16AB0000` for `I2C3`).
  - SMMUv3 `#5` (`0x14900000`) covers `I2C0..6` with `CCA=1` and 36-bit DMA (`StreamID 0xC0..C4, C9, CA`).
- **What to do**:
  1. Add an `acpi_device_id` table for `"NVDA0200"` to `i2c-mt65xx.c` (using modern `mt8195`/`mt6989` `v2` / `v3` register layout).
  2. Support ACPI probe without DT `clocks` (either fixed source clock frequency from `_DSD` / SCMI clock or leaving UEFI-configured clock active).
  3. **Immediate payoff**: Bringing up `I2C1` (`0x16B80000`) and `I2C3` (`0x16000000`) immediately unlocks **Surface Touch Screen (`MSHW0735` @ `0x34`)**, **Surface Touchpad (`MSHW0734`)**, and **Keyboard (`MSHW0794`)** via mainline `i2c-hid-acpi`!

### SPI (`ACPI\NVDA0210`: `SPI0 @ 0x16C10000`, `SPI2 @ 0x16C50000`, `SPI3 @ 0x16C70000`)
- **Upstream Linux match**: `drivers/spi/spi-mt65xx.c`.
- **What to do**: Add `"NVDA0210"` ACPI probe support with `mtk_spi_compatible` ACPI quirk flags. `SPI3` connects to `MSFW1111` (Surface Sensor Hub @ 48 MHz, `drivers/hid/spi-hid/`).

---

## 2. GPIO / Pinctrl (`ACPI\NVDA9221`) — MediaTek Multi-Bank GPIO + EINT

- **Upstream Linux match**: `drivers/pinctrl/mediatek/pinctrl-paris.c` + `mtk-eint.c`.
- **Hardware layout**: `GIO0` (`NVDA9221`) exposes multiple `+0x1000` MMIO banks (`0x1002D000` GPIO base + `0x12440000`, `0x12460000`, `0x12830000`, `0x12850000`, `0x12870000`, `0x12890000`, `0x128B0000`, ... IOCFG/EINT banks) and parent EINT GSIV `563`.
- **Why it is required early**:
  - `MSHW0084` (SAM EC) uses `GPIOInt(20)` and `GPIOIo(20)`.
  - `MSHW0735` (Touch Screen) uses `GPIOInt(105)`.
  - Touchpad, Keyboard, and Camera sensors also rely on `GIO0` pins for interrupts and power/reset.
- **How to build it**: Use the MT8901 pin-to-bank table and EINT register offsets (`drivers/pinctrl/mediatek/pinctrl-mt8901.c`), exposing a standard Linux `gpio_chip` + `irq_chip` registered via `acpi_gpiochip_request_interrupts()`.

---

## 3. Power, Clocks & DVFS (`ACPI\NVDA6210` / `NVDA8400`) — ARM SCMI over Mailbox

- **Architecture**: `NVDA6210` (`power_wrap`) and `NVDA8400` (`sspm_ci`) coordinate power and clock domains with SSPM over an ARM SCMI mailbox transport.
- **Hardware layout**: `PEPD` (`NVDA6210`) / `SSPM` (`NVDA8400`) map `0x1C8B0000` and `0x1C8C0000` with GIC GSIVs `948` and `950`.
- **Linux architecture**:
  - Implement a Linux mailbox / shared-memory transport (`sspm_ci`) for the `0x1C8B0000`/`0x1C8C0000` doorbell + `RMEM` shared memory region.
  - Bind Linux's standard **`drivers/firmware/arm_scmi/`** (SCMI Base, Clock, Power Domain, Performance/CPUFreq, Sensor protocols) on top of that mailbox!
  - Note: For early bring-up, UEFI leaves CPU/bus clocks enabled so you can bring up UART/I2C/SPI/GPIO first before implementing SCMI DVFS.

---

## 4. Surface Embedded Controller (SAM), Input, & Thermal

- **Upstream Linux match**: **`drivers/platform/surface/aggregator/`** (`surface_aggregator`, `surface_hid`, `surface_battery`, `surface_ac`, `surface_acpi_notify`, `surface_platform_profile`, `surface_temp`).
- **How it hooks up on Surface Laptop Ultra (`2115`)**:
  - `ACPI\MSHW0084` (`\_SB.SSH_`) -> `UART(\_SB.COM3)` + `GPIOInt(20)` + `GPIOIo(20)` — **exact same `_HID` (`MSHW0084`) already matched by upstream `drivers/platform/surface/aggregator/core.c`!**
  - `ACPI\MSHW0040` -> Power/volume buttons (`drivers/platform/surface/surface3_button.c` / `soc_button_array`).
  - `ACPI\MSHW0800` (`TS01..TS12`) -> 11 ACPI temperature sensors exposed alongside `surface_temp` and `surface_fan`.
  - `ACPI\MSHW0734` (Touchpad), `ACPI\MSHW0735` (Touch Screen), `ACPI\MSHW0794` (Keyboard) -> Standard `i2c-hid-acpi` + `hid-multitouch`.
  - Surface SAM firmware (`6.68.137`) lives in on-board EC flash and speaks the standard Surface Serial Hub protocol over `COM3`; no firmware upload from Linux is needed.

---

## 5. GPU, Display, & NPU (`PCI\VEN_10DE&DEV_2E03`, `ACPI\NVDA200A`)

- **GPU Hardware**: Blackwell iGPU `PCI\VEN_10DE&DEV_2E03&SUBSYS_01091414&REV_A1` on **PCIe Segment 15** (`ECAM 0x29000000`), behind **SMMUv3 `#3` (`0x13000000`, `CCA=1`, `ATS=1`, 40-bit)**.
- **Firmware Constraint**:
  - Blackwell GSP-RM firmware (`gsp_ga10x.bin` / `/lib/firmware/nvidia/620.73.04/`) and ucode blobs are hardware-signed and verified by the GPU BootROM.
  - Any Linux GPU driver must load NVIDIA's official signed GSP firmware from `nvidia-firmware` / `linux-firmware`.
- **Linux Driver Path**:
  1. **Boot-time framebuffer**: Standard UEFI GOP (`CONFIG_SYSFB_SIMPLEFB` / `simpledrm`) works immediately without any GPU driver.
  2. **Accelerated GPU**: Target NVIDIA's official ARM64 **`open-gpu-kernel-modules`** (`620+` with Blackwell `GB20B` GSP support) or upstream Rust **`nova-core` / `nouveau`** GSP support using official `linux-firmware` GSP blobs.
  3. **Panel / TCON**: Internal panel is `DISPLAY\LGD07CD` (LG `LP150UD171878`, `3270×2180` eDP), pre-initialized by UEFI.
  4. **NPU (`ACPI\NVDA200A`, `\_SB.DLA0`)**: MMIO `0x19000000 (+0x40000)` & `0x31380000 (+0x10000)`, IRQs `463, 800`, SMMUv3 `#2` (`0x35000000`, StreamID `0x2B`).

---

## 6. USB 3.2, USB4, Wireless, Storage & Card Reader

- **NVMe (`PCI\VEN_1C5C&DEV_1069`, Seg 2)**: Mainline `nvme` works OOTB.
- **Card Reader (`PCI\VEN_10EC&DEV_525A`, Seg 6)**: Mainline `rtsx_pci` (`rtsx_pcr.c`) works OOTB.
- **Wi-Fi 7 (`PCI\VEN_14C3&DEV_7925`, Seg 9)**: Mainline **`mt7925e`** (`drivers/net/wireless/mediatek/mt76/mt7925/`) with upstream `linux-firmware` `mediatek/mt7925/WIFI_RAM_CODE_MT7925_1_1.bin` & `WIFI_MT7925_PATCH_MCU_1_1_hdr.bin`.
- **Bluetooth (`USB\VID_13D3&PID_3609`, on internal `USB5`)**: Mainline **`btusb`** + `btmtk` (`13d3:3609` as `BTUSB_MEDIATEK | BTUSB_WIDEBAND_SPEECH`) with upstream `linux-firmware` MT7925 BT firmware (`BT_RAM_CODE_MT6639_2_1_hdr.bin`).
- **USB 3.2 (`ACPI\NVDA8000` / `NVDA8001`)**: Supported by `drivers/usb/host/xhci-plat.c` + `xhci-mtk-v2.c` (note the 5th MMIO window `0x1DBD012C`/`0x1DE5012C` controls the MediaTek IPPC `ip-sleep` wrapper).
- **USB4 (`ACPI\NVDA8100`, `UBF0..2`)**: Standard USB4 NHI at `0x1DC40000`, `0x1DC80000`, `0x1DEC0000` (+0x40000), paired with PCIe tunneling Root Ports on Seg 11–13 (`DEV_22CF`). Retimers and TCPM are pre-flashed by UEFI and managed via UCSI over SAM (`MSHW0084`).

---

## 7. Audio (`NVDA2014` HDA, `NVDA9100` SoundWire/SDCA, `NVDA8301..8303` ADSP)

- **Easiest target — HDMI/DP Audio (`ACPI\NVDA2014`, `HDA0 @ 0x36078000`, IRQ `542`, SMMU `#3` StreamID `0x500`, `CCA=0`)**: Standard HDA controller with NVIDIA codec `DEV_0033` — `sound/pci/hda/hda_tegra.c` (`NVDA2014`).
- **Speakers / Mics / Jack (SoundWire + SDCA)**:
  - `NVDA9100` (`CNT0 @ 0x1A6A0000`, `0x1A6B0000`, IRQs `722, 723`) + `NVDA9022` (`ASD0 @ 0x1A690000`, IRQ `724`) are **MediaTek `mt8901_afe` + SoundWire Master** (`mt8195_afe` lineage).
  - Attached SoundWire/SDCA codecs (DisCo topology in `SSDT_SsdtAud`): Realtek **`MAN_025D:PART_0721`** (RT721 headset/DMIC) + **2× `MAN_025D:PART_1320`** (RT1320 smart amps) — **both codecs have upstream Linux SDCA/ASoC drivers (`sound/soc/codecs/rt721-sdca.c`, `rt1320-sdw.c`)!**
  - **Firmware notes**:
    - The 3 Xtensa HiFi DSPs (`NVDA8301..8303`) require hardware-signed firmware images if DSP offload is used, or you can drive the AFE (`NVDA9022`) + SoundWire (`NVDA9100`) directly from the ARM64 CPU in host-DMA mode without DSP offload.
    - Linux's upstream `rt721-sdca` / `rt1320-sdw` drivers configure the codecs directly over SoundWire/SDCA registers using the ACPI DisCo properties in `SSDT_SsdtAud`.

---

## 8. Camera & ISP (`OVTI02C1`, `SMO55F1`, `NVDA28xx`, `nvCCU.img`)

- **Sensors**: Standard MIPI CSI-2 sensors wired to MediaTek I2C buses:
  - Front RGB: `OVTI02C1` (OmniVision **OV02C10**, upstream `drivers/media/i2c/ov02c10.c`!) on `I2C0 @ 0x36` (+ EEPROM `@ 0x50`).
  - Front IR: `SMO55F1` (ST **VD55G1**, upstream `drivers/media/i2c/vd55g1.c`!) on `I2C4 @ 0x10`.
- **ISP Pipeline**: `NVDA28xx` implements **MediaTek ISP8** (`mt8991` / `mt8971` / `mt6991` lineage) driven by MediaTek GCE (`GCE0 @ 0x33110000`, IRQ `451`, `drivers/mailbox/mtk-cmdq-mailbox.c`).
- **Firmware & Security Caveats**:
  - `CCU0` (`NVDA2808 @ 0x3C080000`) runs hardware-signed `nvCCU.img` firmware and enforces camera privacy/kill-switch gating.
  - `NVDA2803` (`ISP3`) and `NVDA2841` (`GCE1`) are secure companion nodes (`SDEV` `ISPESS`). A Linux V4L2 camera driver should target the **non-secure** path (`SENI` + `ISP1`/`ISP2` + `GCE0` + official signed `nvCCU.img`).
