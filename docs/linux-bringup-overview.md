# Linux ARM64 Bring-Up Overview: Surface Laptop Ultra + NVIDIA N1X

This guide summarizes the hardware topology, standard UEFI/ACPI tables, and upstream driver mappings on a **Microsoft Surface Laptop Ultra (`Surface_Laptop_Ultra_2115`)** powered by the **NVIDIA RTX Spark N1X** SoC, specifically framed for writing and porting **Linux (`arch/arm64`) kernel drivers** that interoperate cleanly with the platform's UEFI/ACPI firmware stack.

---

## 1. Key Architectural Discovery: What the N1X Actually Is

The platform ACPI tables (`IORT` OEM ID `MEDTEK` / `MTKSGI`, `DSDT`, and `SSDT`s) and upstream N1X Linux patches reveal the silicon composition of the **NVIDIA N1X**:

- **CPU Complex**: 20 ARM64 cores in 2 clusters of 10 (`MPIDR 0x00000000..0x00000900` and `0x00010000..0x00010900`):
  - **10× Arm Cortex-X925** (`MIDR 0x410FD871`)
  - **10× Arm Cortex-A725** (`MIDR 0x410FD851`)
- **Non-GPU SoC Peripheral & Co-Processor Fabric — MediaTek MT89xx (`MT8901` / `MT8971` / `MT8991`)**:
  - I2C (`NVDA0200`), SPI (`NVDA0210`), UART (`NVDA0240`), GPIO/EINT (`NVDA9221`), Power/Clock PEP (`NVDA6210`, SCMI over Mailbox), Sensor Co-Processor (`NVDA8200` SCP), Audio AFE/SoundWire (`NVDA9100`/`NVDA9022`, `mt8901_afe` / `mt8195_afe` lineage), 3× Audio HiFi DSPs (`NVDA8301..8303`, `mt8901`), and Camera ISP8 (`NVDA28xx`, `mt8991` / `mt8971` / `mt6991` lineage + GCE CMDQ) are **MediaTek silicon IP blocks exposed under `ACPI\NVDA*` HIDs**.
  - **Why this matters for Linux**: You do **not** have to write most bus controller drivers from scratch — mainline Linux already has mature MediaTek drivers (`i2c-mt65xx`, `spi-mt65xx`, `8250_mtk`, `pinctrl-mediatek`, `arm_scmi`, `mtk-cmdq-mailbox`, `sound/soc/mediatek/`) that primarily need **ACPI match tables (`acpi_device_id`), clock/power/DMA glue, and MT89xx register configuration**.
- **GPU & NPU — NVIDIA Blackwell**:
  - **iGPU**: `PCI\VEN_10DE&DEV_2E03&SUBSYS_01091414&REV_A1` on **PCIe Segment 15** (`ECAM 0x000029000000`, SMMUv3 `#3` @ `0x13000000` with `CCA=1`, `ATS=1`, 40-bit DMA). Uses NVIDIA's signed RISC-V GSP firmware (`gsp_ga10x.bin` / `nvidia/620.73.04/`).
  - **NPU / DLA**: `ACPI\NVDA200A` (`\_SB.DLA0`, MMIO `0x19000000` + `0x31380000`, IRQs `463, 800`, SMMUv3 `#2` @ `0x35000000`, StreamID `0x2B`).
- **Platform Embedded Controller — Microsoft Surface System Aggregator (SAM)**:
  - `ACPI\MSHW0084` (`\_SB.SSH_`) wired to `\_SB.COM3` (`NVDA0240`, `0x16A30000`) + `GPIOInt(20)` — the exact same Surface Serial Hub architecture already supported upstream in Linux `drivers/platform/surface/aggregator/`!

---

## 2. Boot Chain & Firmware Contract (What Linux Boots Into)

Linux on this machine boots as a standard **UEFI ARM64 ACPI** system (no Device Tree required — all hardware discovery comes from UEFI + ACPI tables indexed in `hardware/acpi/`):

1. **Early Boot / Root of Trust (Immutable, Pre-OS)**:
   - On-die BootROM verifies hardware-signed early SoC/Pluton/OSRoot firmware, initializes DRAM, **TF-A / EL3**, and **ARM FF-A Secure Partitions** (`StandaloneMm`, `Flash Service`, `eSPI Service`), and launches UEFI DXE (`SurfaceUEFI 8.53.1.0`).
2. **PSCI & Runtime Services**:
   - `FACP` declares `HW_REDUCED=1`, `PSCI_COMPLIANT=1`, `PSCI_USE_HVC=0` (**SMC conduit**). Standard Linux ARM64 PSCI (`cpu_on`, `cpu_suspend`, `system_off`, `system_reset`) works natively.
3. **Interrupts, Timers, & IOMMU**:
   - **GICv4**: `GICD @ 0x06800000`, `GICR @ 0x06880000` (`5 MiB`), `GIC ITS @ 0x06840000` — standard Linux `irq-gic-v3` + `irq-gic-v3-its`.
   - **ARM Generic Timer**: Standard `GTDT` (`SecEL1=29`, `NonSecEL1=30`, `Virt=27`, `EL2=26`) — works out of the box.
   - **5× ARM SMMUv3**: Declared in `IORT.bin` (`0x13800000`, `0x35000000`, `0x13000000`, `0x33200000`, `0x14900000`) — standard Linux `arm-smmu-v3` with ACPI IORT support!
   - **TPM 2.0**: `TPM2.bin` uses `StartMethod = 15` (**CRB over ARM FF-A**) at `0x933C0040` — supported in modern Linux (`tpm_crb` + `tpm_crb_ffa` + `arm_ffa`).
4. **Early Debug Console**:
   - `SPCR.bin` and `DBG2.bin` expose `\_SB.COM1` (`NVDA0240`) as a **16550-compatible 32-bit MMIO UART** at `0x16A00000` (GSIV `878`, 115200 bps).
   - Kernel boot parameter: `earlycon=uart,mmio32,0x16a00000 console=ttyS0,115200n8` (or `earlycon=spcr`).

---

## 3. Linux Driver Readiness Matrix

| Subsystem | Hardware / ACPI or PCI ID | Firmware Constraint | Linux Strategy & Closest Upstream Driver |
| --- | --- | --- | --- |
| **Boot / CPU / GIC / Timer / SMMU / PCIe** | `FACP`, `MADT`, `GTDT`, `IORT`, `MCFG`, `PPTT` | UEFI pre-initialized | **Works mostly OOTB** on Linux 6.12+ ARM64 (`irq-gic-v3`, `arm-smmu-v3`, `pci-host-generic` ACPI ECAM, `tpm_crb_ffa`) |
| **NVMe SSD** | `PCI\VEN_1C5C&DEV_1069` (Seg 2, SK hynix 1 TB) | Self-contained SSD FW | **OOTB**: `drivers/nvme/host/pci.c` |
| **SD Card Reader** | `PCI\VEN_10EC&DEV_525A` (Seg 6, Realtek RTS525A) | None | **OOTB**: `drivers/misc/cardreader/rtsx_pcr.c` |
| **Wi-Fi 7** | `PCI\VEN_14C3&DEV_7925` (Seg 9, MediaTek MT7925) | Standard `linux-firmware` MT7925 RAM/patch blobs | **OOTB / Minor quirks**: `drivers/net/wireless/mediatek/mt76/mt7925/` |
| **Bluetooth** | `USB\VID_13D3&PID_3609` (MediaTek MT7925 BT) | Standard `linux-firmware` MT7925 BT patch (`BT_RAM_CODE_MT6639_*`) | **OOTB / Add VID:PID**: `drivers/bluetooth/btusb.c` + `btmtk.c` |
| **USB 3.2 (xHCI)** | `ACPI\NVDA8000` (`USB0,1,2,3,5`), `NVDA8001` (`USB4`) | MT8901 IPPC `ip-sleep` power/clock wrapper (`xhci-mtk-v2`) | **Port / Add ACPI ID**: `drivers/usb/host/xhci-plat.c` + `xhci-mtk-v2.c` |
| **USB4 / Thunderbolt** | `ACPI\NVDA8100` (`UBF0..2`) + Seg 11–13 `DEV_22CF` | Retimers (`SurfaceRetimer0..2`) & TCPM flashed via UEFI | **Port / Add ACPI ID**: `drivers/thunderbolt/nhi.c` (check ACPI NHI probe vs PCIe) |
| **UART (`COM1`, `COM3`)** | `ACPI\NVDA0240` (`0x16A00000`, `0x16A30000`) | None | **Port (easy)**: Add `NVDA0240` ACPI match to `drivers/tty/serial/8250/8250_mtk.c` (required for `COM3` -> SAM!) |
| **I2C (`I2C0..6`)** | `ACPI\NVDA0200` (MediaTek I2C + APDMA pair) | None | **Port (easy–medium)**: Add `NVDA0200` ACPI match + clock/APDMA handling to `drivers/i2c/busses/i2c-mt65xx.c` |
| **SPI (`SPI0,2,3`)** | `ACPI\NVDA0210` (`0x16C1/C5/C70000`) | None | **Port (easy–medium)**: Add `NVDA0210` ACPI match to `drivers/spi/spi-mt65xx.c` |
| **GPIO / Pinctrl** | `ACPI\NVDA9221` (`GIO0`, multi-bank + EINT IRQ `563`) | None | **Port (medium)**: MediaTek pinctrl/EINT ACPI driver modeled on `drivers/pinctrl/mediatek/pinctrl-paris.c` |
| **Power / Clocks / DVFS** | `ACPI\NVDA6210` (`PEPD`) / `NVDA8400` (`SSPM`) | Talks **SCMI over Mailbox** (`0x1C8B0000`/`0x1C8C0000`, IRQs `948, 950`) | **Custom glue (medium)**: Mailbox driver + standard Linux `drivers/firmware/arm_scmi/` (clocks, power domains, perf!) |
| **Surface SAM / EC / Battery / Buttons / UCSI** | `ACPI\MSHW0084` (`COM3` + `GPIOInt(20)`), `MSHW0733`, `MSHW0040`, `MSHW0800` | `SurfaceSAM` flashed via UEFI; standard SSH UART framing | **Port / Add IDs (easy once UART+GPIO work)**: Upstream `drivers/platform/surface/aggregator/` (`surface_aggregator`, `surface_hid`, `surface_battery`, `surface_acpi_notify`) |
| **Touchpad, Keyboard, Touch Screen, Sensor Hub** | `MSHW0734`/`0794` (`I2C3`), `MSHW0735` (`I2C1@0x34`), `MSFW1111` (`SPI3`) | Controller FW flashed via UEFI | **OOTB once I2C/SPI/GPIO work**: `i2c-hid-acpi` + `hid-multitouch` + `spi-hid` (`hid-spi`) |
| **GPU & Display** | `PCI\VEN_10DE&DEV_2E03` (Seg 15, Blackwell) + `LGD07CD` eDP | **HW-signed GSP** (`gsp_ga10x.bin`) + signed ucodes | **Use NVIDIA open-gpu-kernel-modules (620+ ARM64)** or upstream **Nova/Nouveau** with official signed GSP firmware |
| **Audio (SoundWire + SDCA + HDA)** | `NVDA9100` (SoundWire), `NVDA9022` (AFE `mt8901`), Realtek `025D:0721` + `1320`, `NVDA2014` (HDA) | Hardware-signed ADSP firmware if using DSP offload; host-DMA SoundWire works directly | **Medium–Hard**: HDMI/DP HDA (`snd-hda-tegra`); speakers/headset via `mt8901` SoundWire master + upstream `sound/soc/sdca/` (`rt721`, `rt1320`) |
| **Camera / ISP** | `OVTI02C1` (`I2C0@0x36`), `SMO55F1` (`I2C4@0x10`), `NVDA28xx` (MediaTek ISP8 + GCE), `nvCCU.img` | `nvCCU.img` is **hardware-signed**; `NVDA2803`/`2841` are secure companion nodes | **Hardest**: Standard V4L2 sensor drivers (`ov02c10`, `vd55g1`) exist, but ISP8 (`mt8991`) + CCU privacy switch require custom MediaTek ISP8 + official signed CCU loader |

---

## 4. Recommended Bring-Up Order for a Custom Linux Kernel

1. **Stage 1 — Serial Console & Minimal Boot**:
   - Boot mainline Linux ARM64 kernel (6.12+) via UEFI stub / GRUB with `earlycon=uart,mmio32,0x16a00000` (verify GICv4, 20 CPUs, SMMUv3, NVMe rootfs, and PCIe Seg 2/6/9 enumeration).
   - Enable `CONFIG_TPM_CRB_FFA` and `CONFIG_ARM_FFA_TRANSPORT` so TPM2 (`StartMethod=15`) initializes cleanly.
2. **Stage 2 — Core MediaTek-on-N1X Bus Drivers (Unlocks Input, SAM, Sensors)**:
   - Add ACPI bindings to `8250_mtk` (`NVDA0240`), `i2c-mt65xx` (`NVDA0200`), `spi-mt65xx` (`NVDA0210`), and write/adapt the `NVDA9221` MediaTek GPIO/EINT ACPI driver.
   - Immediately unlocks: **Touchscreen (`I2C1`), Touchpad & Keyboard (`I2C3`), Sensor Hub (`SPI3`), and Surface SAM EC (`COM3` + `GPIOInt(20)`)**!
3. **Stage 3 — Surface Platform & Power/Thermal**:
   - Bind upstream `surface_aggregator` to `MSHW0084` (battery, AC, lid, UCSI USB-C, thermal profile, fan control).
   - Implement the `NVDA6210`/`NVDA8400` mailbox transport for `arm_scmi` to get CPU DVFS, clocks, and power domains.
   - Configure thermal management across the 11 Surface ACPI thermal zones (`TS01`–`TS12`) and SAM fan control (`surface_fan` / `surface_temp`).
4. **Stage 4 — Networking, USB, Display/GPU, Audio**:
   - Bring up `mt7925e` / `btusb` (using upstream `linux-firmware` blobs), `NVDA8000` xHCI (`xhci-plat`), and `NVDA8100` USB4.
   - Bring up Blackwell `DEV_2E03` via NVIDIA's open-source kernel modules (ARM64 + GSP `620.73.02`) or Nova/Nouveau; bring up HDMI HDA (`NVDA2014`) first, then SoundWire/SDCA (`NVDA9100` + `rt721`/`rt1320`).
