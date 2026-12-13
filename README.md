# Surface Laptop Ultra + NVIDIA N1X — Linux ARM64 Kernel, Drivers & Platform Bring-Up

Reproducible Linux ARM64 release package (`7.0.14-slu-n1x` + `nvidia-open 620.73.04`), ACPI hardware resource map, and Linux driver bring-up documentation for the **Microsoft Surface Laptop Ultra (`Surface_Laptop_Ultra_2115`)** powered by the **NVIDIA RTX Spark N1X** SoC (**MediaTek MT89xx / `MT8901` non-GPU SoC fabric** + **NVIDIA Blackwell GPU `PCI\VEN_10DE&DEV_2E03`** + **Surface SAM EC**).

---

## Start Here: Build a Bootable Linux System (`linux-release/`)

- **[linux-release/README.md](linux-release/README.md)** — **Complete, hardware-validated step-by-step guide** to build and install Ubuntu 26.04 ARM64 (`7.0.14-slu-n1x` + 22 active zero-fuzz patches `0001`–`0023` + dynamic IORT RMR carveout module + patched `nvidia-open 620.73.04` + standalone ARM64 GRUB + automated bring-up & S4 test suite) directly from Windows. Hardware-verified: Blackwell GB20B iGPU (`nvidia-smi` + `3270×2180` eDP), Surface SAM EC, **audible SoundWire Link 0 speakers/headphones**, **deep Standby-DRIPS `s2idle` (`32.14 s / 35 s` + keyboard/lid wake)**, **Hybrid Sleep (`disk=suspend` with `nvidia-drm`)**, and **full S4 Hibernation (both `disk=test_resume` and real cold-boot `disk=reboot` / `systemctl hibernate` through Surface UEFI → GRUB → `initramfs` with live `nvidia-drm` eDP + SoundWire + NVMe)**.

## Linux Driver Development & Architecture Guides (`docs/`)

1. **[docs/linux-bringup-overview.md](docs/linux-bringup-overview.md)** — SoC architecture (MediaTek MT89xx fabric + Blackwell GPU + Surface SAM), UEFI ARM64 ACPI boot chain (GICv4, PSCI SMC, 5× SMMUv3, TPM2 CRB-FF-A), Linux readiness matrix, and staged bring-up order.
2. **[docs/acpi-and-hardware-resources.md](docs/acpi-and-hardware-resources.md)** — Physical hardware map from the platform ACPI tables (`MCFG` 16 ECAM segments, `MADT` GICv4 + 20 CPUs, `GTDT`, `SPCR`/`DBG2`, `IORT` 5× SMMUv3 StreamIDs, `TPM2`, and `_HID` / MMIO / IRQ / I2C / SPI / UART / GPIO wiring for `NVDA*` and `MSHW*` devices).
3. **[docs/linux-subsystem-driver-guides.md](docs/linux-subsystem-driver-guides.md)** — Per-subsystem guides mapping N1X devices to upstream Linux drivers (`8250_mtk`, `i2c-mt65xx`, `spi-mt65xx`, `pinctrl-mediatek`, `arm_scmi`, `surface_aggregator`, `i2c-hid-acpi`, `open-gpu-kernel-modules`/`nova`, `mt7925e`, `btusb`, `xhci-plat`, `thunderbolt`, `sound/soc/sdca/` + `rt721`/`rt1320`, MediaTek ISP8/GCE).
4. **[docs/n1x-ubuntu-sleep-hibernation-root-cause.md](docs/n1x-ubuntu-sleep-hibernation-root-cause.md)** — Source-code-level root-cause analysis of Ubuntu 26.04 N1X `s2idle`/`deep` sleep and hibernation (S4) failures across `NVIDIA/NV-Kernels`, Canonical `ppa:canonical-nvidia/rtx-spark`, `NVIDIA/open-gpu-kernel-modules`, and community N1X patches, cross-checked against Surface Laptop Ultra hardware.
5. **[docs/linux-system-architecture-layers.md](docs/linux-system-architecture-layers.md)** — Layer-by-layer Linux system architecture mapping every Surface Laptop Ultra + N1X hardware block to core kernel (`=y`), loadable modules (`=m`), initramfs, `/lib/firmware`, `udev`/`systemd`, PipeWire/`libcamera`/compositor, and clarifying where `IBus` fits.
6. **[docs/ubuntu-desktop-scout-findings.md](docs/ubuntu-desktop-scout-findings.md)** — Live Ubuntu 26.04 Desktop hardware audit, closed desktop fixes (Elan `04F3:3358` haptic touchpad `libinput` quirk & `CONFIG_HID_HAPTIC`, `nvidia-persistenced` / `systemd-backlight` ordering cycle, mic capture gain), and root-cause handoff notes for remaining open items (`NVDA8100` USB4 platform NHI, `MSFW1111`/`SCP0` sensor hub, ISP8 cameras, ACPI thermal quirks).

---

## Repository Layout

| Directory | Contents | Index |
| --- | --- | --- |
| `linux-release/` | **Reproducible Linux ARM64 release package**: 23 kernel & `nvidia-open` patch files (`0001`–`0023`), `slu_n1x_carveout.c`, WSL2 builder, raw GPT flasher, ESP/GRUB installer, and automated bring-up + S4 hibernation test suite | [linux-release/README.md](linux-release/README.md) |
| `docs/` | Linux ARM64 bring-up, subsystem architecture, and sleep/hibernation root-cause guides | See links above |
| `hardware/acpi/` | Platform ACPI table metadata index (`DSDT`, 6 `SSDT`s, `FACP`, `FACS`, `XSDT`, `MCFG`, `APIC`, `PPTT`, `GTDT`, `IORT`, `CSRT`, `DBG2`, `SPCR`, `SDEV`, `TPM2`, `RMEM`, `FPDT`, `BGRT`, `RGRT`, `MISC`) | [acpi-tables.json](hardware/acpi/acpi-tables.json) · [static-tables.json](hardware/acpi/static-tables.json) |
