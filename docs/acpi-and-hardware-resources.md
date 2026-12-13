# ACPI Tables & Physical Hardware Resource Map

All hardware addresses, GIC SPI/PPI GSIV interrupts, PCIe ECAM segments, and SMMUv3 StreamIDs below come directly from the platform's standard UEFI ACPI tables ([acpi-tables.json](../hardware/acpi/acpi-tables.json) and [static-tables.json](../hardware/acpi/static-tables.json)):
- **ACPI Tables**: `DSDT`, 6 `SSDT` tables (`Tpm2Tabl`, `SsdtSurf`, `SsdtAud`, `SsdtPld`, `SsdtCam`, `RotSsdt`), and 18 static tables (`FACP`, `FACS`, `XSDT`, `MCFG`, `APIC`, `PPTT`, `GTDT`, `IORT`, `CSRT`, `DBG2`, `SPCR`, `SDEV`, `TPM2`, `RMEM`, `FPDT`, `BGRT`, `RGRT`, `MISC`).

---

## 1. System Core: FACP, MADT (GICv4), GTDT, TPM2, SPCR/DBG2

### `FACP` (FADT)
- `Flags = 0x00301020` -> **`HW_REDUCED_ACPI = true`**
- `ARM_BOOT_ARCH = 0x0001` -> **`PSCI_COMPLIANT = true`**, **`PSCI_USE_HVC = false`** (use **SMC** conduit)

### `APIC` (MADT — GICv4 & 20 CPUs)
- **GIC Distributor (`GICD`, Id=0)**: Base `0x0000_0680_0000`, Version **`4`**
- **GIC Redistributor (`GICR`)**: Discovery Base `0x0000_0688_0000`, Length `0x0050_0000` (5 MiB)
- **GIC ITS (`GIC_ITS`, Id=0)**: Base `0x0000_0684_0000`
- **CPU Topology (`20 GICC entries`)**:
  - Cluster 0 (UID `0..9`, `MPIDR 0x00000000..0x00000900`): 10 cores (`Cortex-X925` / `Cortex-A725`, check `PPTT.bin` for exact cluster/cache layout)
  - Cluster 1 (UID `10..19`, `MPIDR 0x00010000..0x00010900`): 10 cores

### `GTDT` (ARM Generic Timer)
- `SecEL1 GSIV = 29`, `NonSecEL1 GSIV = 30`, `Virtual GSIV = 27`, `EL2 GSIV = 26`
- `PlatformTimers = 2` (MMIO counter control/read bases are `0xFFFFFFFFFFFFFFFF` — standard sysreg generic timer).

### `TPM2`
- `StartMethod = 15` (**ARM CRB over FF-A** — Linux `CONFIG_ARM_FFA_TRANSPORT` + `CONFIG_TPM_CRB_FFA`)
- `ControlArea = 0x0000_933C_0040`

### `SPCR` & `DBG2` (Serial & USB Debug Ports)
- **`SPCR` Serial Console**: `InterfaceType = 0x01` (16550-compatible, 32-bit MMIO), Base `0x0000_16A0_0000`, GSIV `878`, BaudCode `7` (`115200 bps`) -> `\_SB.COM1`.
- **`DBG2` Debug Devices**:
  - `DBG2[0]`: UART (`0x8000 / 0x0001`) @ `0x16A0_0000` (`\_SB.COM1`)
  - `DBG2[1..4]`: NVIDIA USB debug (`0x8003 / 0x10DE`) @ `0x1DB6_5000` (`USB0`), `0x1DB9_5000` (`USB1`), `0x1DDE_5000` (`USB2`), `0x1DE1_5000` (`USB3`).

---

## 2. PCIe ECAM Map (`MCFG.bin` + Active PCIe Devices)

| PCIe Segment | ECAM Physical Base | Bus Range | SMMUv3 | Active Hardware on Surface Laptop Ultra |
| --- | --- | --- | --- | --- |
| `0`–`1` | `0x00F3_0000_0000` – `0x00F3_1000_0000` | `0..15` | SMMU `#1` (`0x13800000`) | Unused / unpopulated |
| `2` | `0x00F3_2000_0000` | `0..15` | SMMU `#1` (`0x13800000`) | **SK hynix `HFS001TFM9X189N` 1 TB NVMe** (`VEN_1C5C&DEV_1069`) |
| `3`–`5` | `0x00F3_3000_0000` – `0x00F3_5000_0000` | `0..15` | SMMU `#1` (`0x13800000`) | Unused |
| `6` | `0x00F3_6000_0000` | `0..15` | SMMU `#1` (`0x13800000`) | **Realtek RTS525A Card Reader** (`VEN_10EC&DEV_525A&SUBSYS_00811414`) |
| `7`–`8` | `0x00F3_7000_0000` – `0x00F3_8000_0000` | `0..15` | SMMU `#1` (`0x13800000`) | Unused |
| `9` | `0x00F3_9000_0000` | `0..15` | SMMU `#1` (`0x13800000`) | **MediaTek MT7925 Wi-Fi 7** (`VEN_14C3&DEV_7925&SUBSYS_63711A3B`) |
| `10` | `0x00F3_A000_0000` | `0..15` | SMMU `#1` (`0x13800000`) | Unused |
| `11`–`13` | `0x00F3_B000_0000` – `0x00F3_D000_0000` | `0..255` | SMMU `#1` (`0x13800000`) | **3× USB4 PCIe Tunneling Root Ports** (`VEN_10DE&DEV_22CF`) |
| `14` | `0x00F3_E000_0000` | `0..255` | SMMU `#1` (`0x13800000`) | Reserved USB4 RP |
| **`15`** | **`0x0000_2900_0000`** | **`0..1`** | **SMMU `#3` (`0x13000000`, `ATS=1`)** | **NVIDIA Blackwell iGPU** (`VEN_10DE&DEV_2E03&SUBSYS_01091414&REV_A1`) |

---

## 3. IOMMU Topology (`IORT.bin`, OEM `MEDTEK` / `MTKSGI`)

The N1X has **5 ARM SMMUv3 instances** (`Flags=0x1` = Coherent Table Walk), 1 GIC ITS (`Id=0`), 1 RMR node, and 26 PMCGs:

| SMMU | MMIO Base | GError / Sync GSIV | Connected DMA Masters & StreamIDs (`CCA`, DMA Width) |
| --- | --- | --- | --- |
| **SMMU `#1`** | `0x1380_0000` | `342` / `347` | PCIe Seg `0..14` (`0x10000..0xF0000`, `CCA=1, 40b`); `USB0..3` (`0x0..3` & `0x20..23`), `USB4..5` (`0x4..5`), `UBF0..3` (`0x6..9`) (`CCA=1, 40b`) |
| **SMMU `#2`** | `0x3500_0000` | `383` / `0` | `\_SB_.DLA0` NPU (`0x2B`, `CCA=1, 36b`); `\_SB_.SVP0` (`0x20`, `CCA=1, 36b`) |
| **SMMU `#3`** | `0x1300_0000` | `366` / `371` | **PCIe Seg `15` Blackwell GPU** (`0x0..0xFFFF`, `CCA=1, ATS=1, 40b`); `\_SB_.HDA0` (`0x500`, `CCA=0, 36b`) |
| **SMMU `#4`** | `0x3320_0000` | `359` / `0` | Camera/ISP8 domain (`CCA=1, 36b`): `ISP1` (`0x80`), `ISP2` (`0x81`), `MAE0` (`0x82`), `GCE0` (`0x85`), `ISP3` (`0x91`), `CCU0` (`0x94`), `GCE1` (`0x95`), `CMA0` (`0x99`) |
| **SMMU `#5`** | `0x1490_0000` | `397` / `0` | Peripheral/Audio/Security domain: `ROT0` (`0x1`, `CCA=0, 32b`), `ROT1` (`0x10`, `CCA=0, 32b`), `PMU0` (`0x51`, `CCA=0, 36b`), `SCP0` (`0x60`, `CCA=1, 32b`), `DSP1/2/3` (`0xA0/A1/A8`, `32b`), `CNT0` SoundWire (`0xA9`, `32b`), `ASD0` AFE (`0xAA`, `32b`), `SPI0/2/3` (`0xB0/B2/B3`, `36b`), `I2C0..6` (`0xC0..C4, C9, CA`, `36b`), `I3C0..2` (`0xC6..C8`, `36b`), `DMA0` (`0xD0`, `36b`) |

---

## 4. Platform ACPI Devices: MMIO, IRQ, & Bus Connections

Extracted directly from `DSDT_MSFT_00.aml`, `SSDT_SsdtSurf_05.aml`, `SSDT_SsdtAud_06.aml`, and `SSDT_SsdtCam_08.aml`:

### SoC Core, Power, Security & Buses (`DSDT_MSFT_00.aml`)

| ACPI Name | `_HID` | MMIO Regions (`Base (+Size)`) | GIC GSIV IRQs | Role / Silicon IP |
| --- | --- | --- | --- | --- |
| `PEPD` | `NVDA6210` | `0x1C8B0000 (+0x100)`, `0x1C8C0000 (+0x100)` | `948`, `950` | Power/Clock PEP (**SCMI over MediaTek Mailbox**) |
| `SSPM` | `NVDA8400` | `0x1C8B0000 (+0x20000)` | `948`, `950` | SSPM / MCUPM mailbox window (inactive stub on Win) |
| `SCP0` | `NVDA8200` | `0x10001000 (+0x1000)`, `0x1A800000 (+0x80000)`, `0x1AB20000 (+0x1000)`, `0x1AAA0000 (+0x1000)`, `0x1AAB0000 (+0x1000)` | `746`, `747`, `749`, `750` | MediaTek Sensor Co-Processor (512 KiB SRAM + IPC) |
| `ROT0` | `NVDA8600` | `0x18010000 (+0x1000)` | — | Security Root-of-Trust Mailbox (`nvsrootmbx`) |
| `ROT1` | `NVDA8601` | *(see `SSDT_RotSsdt_09.aml`)* | — | Microsoft Pluton security processor |
| `MTEL` | `NVDA8810` | `0x1C238000 (+0x1000)`, `0x1C870200 (+0x400)` | — | SoC Telemetry (`MeTelemetryKMD`) |
| `GIO0` | `NVDA9221` | `0x1002D000`, `0x12440000`, `0x12460000`, `0x12830000`, `0x12850000`, `0x12870000`, `0x12890000`, `0x128B0000` (`+0x1000` each, plus remaining IOCFG banks in DSDT) | `563` | MediaTek GPIO / IOCFG / EINT Controller |
| `COM1` | `NVDA0240` | `0x16A00000 (+0x1000)` | `878` | MediaTek UART (`SPCR` / `DBG2` serial console) |
| `COM3` | `NVDA0240` | `0x16A30000 (+0x1000)` | *(in DSDT)* | MediaTek UART -> **Surface SAM (`MSHW0084`)** |
| `I2C0` | `NVDA0200` | `0x12E60000 (+0x1000)`, `0x16A60000 (+0x80)` | `557` | MediaTek I2C + APDMA -> RGB Camera `OVTI02C1` |
| `I2C1` | `NVDA0200` | `0x16B80000 (+0x1000)`, `0x16A90000 (+0x80)` | `587` | MediaTek I2C + APDMA -> Touch Screen `MSHW0735` |
| `I2C2` | `NVDA0200` | `0x16BA0000 (+0x1000)`, `0x16AA0000 (+0x80)` | `590` | MediaTek I2C + APDMA |
| `I2C3` | `NVDA0200` | `0x16000000 (+0x1000)`, `0x16AB0000 (+0x80)` | `585` | MediaTek I2C + APDMA -> Touchpad `MSHW0734` & Keyboard `MSHW0794` |
| `I2C4` | `NVDA0200` | `0x16020000 (+0x1000)`, `0x16AC0000 (+0x80)` | `588` | MediaTek I2C + APDMA -> IR Camera `SMO55F1` |
| `I2C5` | `NVDA0200` | `0x16B40000 (+0x1000)`, `0x16A70000 (+0x80)` | `586` | MediaTek I2C + APDMA |
| `I2C6` | `NVDA0200` | `0x16B60000 (+0x1000)`, `0x16A80000 (+0x80)` | `589` | MediaTek I2C + APDMA |
| `SPI0/2/3` | `NVDA0210` | `0x16C10000`, `0x16C50000`, `0x16C70000` (`+0x1000`) | *(in DSDT)* | MediaTek SPI (`SPI3` -> `MSFW1111` Sensor Hub @ 48 MHz) |
| `USB0` | `NVDA8000` | `0x1DB60000 (+0x4000)`, `0x1DB64000`, `0x1DB68000`, `0x1DB70000`, `0x1DBD012C` | `687`, `702` | xHCI Host Controller #0 |
| `USB1` | `NVDA8000` | `0x1DB90000 (+0x4000)`, `0x1DB94000`, `0x1DB98000`, `0x1DBA0000`, `0x1DBD0144` | `690`, `705` | xHCI Host Controller #1 |
| `USB2` | `NVDA8000` | `0x1DDE0000 (+0x4000)`, `0x1DDE4000`, `0x1DDE8000`, `0x1DDF0000`, `0x1DE5012C` | `663`, `678` | xHCI Host Controller #2 |
| `USB3` | `NVDA8000` | `0x1DE10000 (+0x4000)`, `0x1DE14000`, `0x1DE18000`, `0x1DE20000`, `0x1DE50144` | `666`, `681` | xHCI Host Controller #3 |
| `USB4` | `NVDA8001` | `0x1D860000 (+0x4000)`, `0x1D864000`, `0x1D868000`, `0x1D880000`, `0x1D8E0560` | `583` | USB Controller #4 |
| `USB5` | `NVDA8000` | `0x1D870000 (+0x4000)`, `0x1D874000`, `0x1D878000`, `0x1D890000`, `0x1D8E0578` | `584` | xHCI Host Controller #5 (internal BT `13D3:3609`!) |
| `UBF0..2` | `NVDA8100` | `0x1DC40000`, `0x1DC80000`, `0x1DEC0000` (`+0x40000` NHI + 4 PHY/router windows each) | `703/702`, `706/705`, `679/678` | 3× USB4 Host Routers |
| `DLA0` | `NVDA200A` | `0x19000000 (+0x40000)`, `0x31380000 (+0x10000)` | `463`, `800` | NVIDIA NPU / Deep Learning Accelerator |
| `SVP0` | `NVDA3000` | `0x3E900000 (+0x10000)` | `476` | Video / Vision Processor |
| `HDA0` | `NVDA2014` | `0x36078000 (+0x8000)` | `542` | HDMI/DP High Definition Audio Controller |

### Audio (`SSDT_SsdtAud_06.aml`)

| ACPI Name | `_HID` | MMIO Regions | GIC GSIV IRQs | Role |
| --- | --- | --- | --- | --- |
| `DSP1` | `NVDA8301` | `0x1A000000`, `0x1A00F000`, `0x1A020000 (+0x60000)`, `0x1A080000 (+0x20000)`, `0x1A15C000 (+0x4000)`, `0x1A350000` | `502` | Xtensa HiFi5-0 DSP (`mt8901`) |
| `DSP2` | `NVDA8302` | `0x1A001000`, `0x1A010000`, `0x1A0A0000 (+0x60000)`, `0x1A100000 (+0x20000)`, `0x1A19C000 (+0x4000)`, `0x1A360000` | `503` | Xtensa HiFi5-1 DSP (`mt8901`) |
| `DSP3` | `NVDA8303` | `0x1A400000`, `0x1A40F000`, `0x1A420000 (+0x60000)`, `0x1A480000 (+0x40000)`, `0x1A5DC000 (+0x4000)`, `0x1A750000` | `714` | Xtensa HiFi1 DSP (`mt8901`) |
| `CNT0` | `NVDA9100` | `0x1A6A0000 (+0x10000)`, `0x1A6B0000 (+0x10000)` | `722`, `723` | SoundWire Master Controller -> Realtek SDCA `025D:0721` + 2× `025D:1320` |
| `ASD0` | `NVDA9022` | `0x1A690000 (+0x10000)` | `724` | Audio Front End (`mt8901_afe`) |

### Camera / ISP8 (`SSDT_SsdtCam_08.aml`)

| ACPI Name | `_HID` | MMIO / Bus Wiring | GIC GSIV IRQs | Role |
| --- | --- | --- | --- | --- |
| `CAMF` | `OVTI02C1` | `I2C0 @ 0x36` (400 kHz) + EEPROM `@ 0x50` | — | Front RGB Sensor (OmniVision OV02C10) |
| `CAMI` | `SMO55F1` | `I2C4 @ 0x10` (400 kHz) | — | Front IR Sensor (ST VD55G1) |
| `CCU0` | `NVDA2808` | `0x3C080000 (+0x50000)` | `405`, `533`, `535` | Camera Control Unit (`nvCCU.img` FreeRTOS) |
| `SENI` | `NVDA2820` | `0x3A300000..0x3A302000`, `0x3A100000..0x3A120000` (`+0x1000` banks) | `530`, `531` | MIPI CSI-2 Sensor Interface (`mt8991` / `mt6991`) |
| `ISP2` / `ISP3` | `NVDA2802` / `NVDA2803` | `0x34000000 (+0x790000)` / `0x34800000 (+0x1000)` | `805` | MediaTek ISP8 Pass 2 (Normal / Secure) |
| `GCE0` / `GCE1` | `NVDA2840` / `NVDA2841` | `0x33110000 (+0x8000)` / `0x33120000 (+0x8000)` | `451` | MediaTek GCE CMDQ (Normal / Secure) |
| `PDA_` | `NVDA2850` | `0x3A750000 (+0x1000)` | — | Phase-Distortion Accelerator |

### Surface Platform & Input (`SSDT_SsdtSurf_05.aml` + `DSDT_MSFT_00.aml`)

| ACPI Name | `_HID` | Bus & GPIO Wiring | Role |
| --- | --- | --- | --- |
| `SSH_` | `MSHW0084` | `UART(\_SB.COM3)` + `GPIOInt(20)` + `GPIOIo(20)` | Surface Serial Hub -> SAM EC (`surface_aggregator`) |
| `TPL0` | `MSHW0735` | `I2C(\_SB.I2C1 @ 0x34, 400 kHz)` + `GPIOInt(105)` | Surface Touch Screen (I2C-HID) |
| Touchpad / Kybd | `MSHW0734`, `MSHW0794` | `I2C(\_SB.I2C3)` | Surface Touchpad & Keyboard (I2C-HID) |
| `SENH` | `MSFW1111` | `SPI(\_SB.SPI3, 48 MHz)` | Surface Sensor Hub (SPI-HID) |
| `TS01..TS12` | `MSHW0800` | ACPI thermal sensors | 11 active platform temperature sensors |
| `SAPD` / `MSHW0733` / `MSHW0040` | `MSHW0299`, `MSHW0733`, `MSHW0040` | ACPI platform nodes | Surface PEP, Integration Hub, Power/Volume Buttons |
