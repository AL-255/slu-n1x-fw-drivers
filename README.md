# Surface Laptop Ultra + NVIDIA N1X — Linux ARM64 Kernel, Drivers & Platform Bring-Up

Reproducible Linux ARM64 release package (`7.0.14-slu-n1x` + `nvidia-open 620.73.04`), ACPI hardware resource map, and Linux driver bring-up documentation for the **Microsoft Surface Laptop Ultra (`Surface_Laptop_Ultra_2115`)** powered by the **NVIDIA RTX Spark N1X** SoC (**MediaTek MT89xx / `MT8901` non-GPU SoC fabric** + **NVIDIA Blackwell GPU `PCI\VEN_10DE&DEV_2E03`** + **Surface SAM EC**).

---

## Quick Start: Build & Flash Dual-Boot Ubuntu 26.04 Desktop from Windows

You can build and install a ready-to-boot **Ubuntu 26.04.1 ARM64 Desktop (GNOME/Wayland)** system — complete with kernel **`7.0.14-slu-n1x`** (all 31 active N1X/Surface kernel patches + Ubuntu 26.04 baseline kernel features including `iptables`/`ip6tables`/`nftables`/conntrack/NAT, containers, WireGuard, AppArmor, KVM + per-VM vtimer frequency scaling, `CONFIG_HID_HAPTIC=y`, `CONFIG_UDMABUF=y`, USB4 platform NHI, SAM HID UCSI, SCP0/SPI-HID sensor hub), `slu_n1x_carveout.ko`, patched **`nvidia-open 620.73.04`** (`0017` + `0030`), MT8901 SoundWire Link 0 ALSA UCM2 audio routing, and **dual-boot ARM64 GRUB** alongside Windows Boot Manager — directly from Windows using WSL2 (**no USB stick and no Microsoft Store WSL app required**).

### 1. Prepare Windows, WSL2, & Empty GPT Linux Partition (Elevated PowerShell)

```powershell
# Enable WSL2 virtualization & install WSL runtime (no Store distro needed)
bcdedit /set hypervisorlaunchtype auto
dism /online /enable-feature /featurename:VirtualMachinePlatform /all /norestart
dism /online /enable-feature /featurename:Microsoft-Windows-Subsystem-Linux /all /norestart
wsl.exe --install --no-distribution

# If BitLocker is enabled on C:, suspend it before disabling Secure Boot
manage-bde -protectors -disable C: -RebootCount 0

# Create a GPT Linux filesystem partition in unallocated Disk 0 space (no drive letter)
# (If you haven't shrunk C: yet, shrink C: first via Disk Management or Resize-Partition.)
New-Partition -DiskNumber 0 -UseMaximumSize -GptType '{0fc63daf-8483-4772-8e79-3d69d8477de4}'
```

Reboot once into Surface UEFI (`shutdown /r /fw /t 0`), set **Security → Secure Boot → Disabled**, and boot back into Windows so WSL2 activates.

### 2. Download Sources & Import Ephemeral WSL2 Builder

```powershell
$work = "C:\Users\$env:USERNAME\github\n1x-ubuntu-src"
New-Item -ItemType Directory -Path $work -Force | Out-Null

# Official Ubuntu 26.04.1 ARM64 base tarball (~35 MB)
curl.exe -fL -o "$work\ubuntu-base-26.04.1-base-arm64.tar.gz" `
  "https://cdimage.ubuntu.com/ubuntu-base/releases/26.04/release/ubuntu-base-26.04.1-base-arm64.tar.gz"

# NVIDIA/NV-Kernels 26.04_linux-nvidia-bos source archive (~264 MB)
curl.exe -fL -o "$work\nv-kernels-26.04-bos.tar.gz" `
  "https://github.com/NVIDIA/NV-Kernels/archive/refs/heads/26.04_linux-nvidia-bos.tar.gz"

# Import ephemeral ARM64 WSL2 builder
New-Item -ItemType Directory -Path "$work\wsl-builder" -Force | Out-Null
wsl.exe --import slu-n1x-builder "$work\wsl-builder" "$work\ubuntu-base-26.04.1-base-arm64.tar.gz" --version 2
```

### 3. Build Kernel, Drivers, Ubuntu 26.04 Desktop Rootfs, & Standalone GRUB in WSL2

[`linux-release/build-ubuntu-desktop-in-wsl.sh`](linux-release/build-ubuntu-desktop-in-wsl.sh) compiles `7.0.14-slu-n1x` (with Ubuntu 26.04 baseline features + all 31 active kernel patches `0001`–`0034`), `slu_n1x_carveout.ko`, and patched `nvidia-open 620.73.04` (`0017` + `0030`), installs the MT8901 SoundWire Link 0 ALSA UCM2 profile + GB20B Wayland/CPPC anti-stutter & power configuration, populates a 12 GiB `ext4` Ubuntu 26.04 Desktop image (`slu-rootfs.img`, which auto-expands online and configures `/swapfile` S4 hibernation on first boot via `slu-n1x-firstboot-storage.service`), and stages standalone ARM64 GRUB (`grubaa64.efi`, `grub.cfg`, `vmlinuz`, `initrd.img`) to Windows:

```powershell
wsl.exe -d slu-n1x-builder -- bash -c "sed -i 's/\r$//' /mnt/c/Users/$env:USERNAME/github/slu-n1x-fw-drivers/linux-release/build-ubuntu-desktop-in-wsl.sh && LINUX_USER=myuser LINUX_PASS='MyPassword' bash /mnt/c/Users/$env:USERNAME/github/slu-n1x-fw-drivers/linux-release/build-ubuntu-desktop-in-wsl.sh"
```

### 4. Flash the `ext4` Partition & Install Dual-Boot GRUB to the ESP (Elevated PowerShell)

[`linux-release/deploy-ubuntu-and-grub.ps1`](linux-release/deploy-ubuntu-and-grub.ps1) locates the unique Disk 0 GPT Linux partition (`{0fc63daf-8483-4772-8e79-3d69d8477de4}`), flashes `slu-rootfs.img` with write-through + `ext4` superblock/UUID read-back verification (~4 s on NVMe), copies GRUB/kernel/initrd to `\EFI\slu-n1x\`, and registers GRUB ahead of Windows Boot Manager in `{fwbootmgr}` (pass `-OneShot` to test with a one-time `bootsequence` instead):

```powershell
sudo powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\linux-release\deploy-ubuntu-and-grub.ps1
```

Reboot to enter the GRUB dual-boot menu (`Ubuntu 26.04 (Linux 7.0.14-slu-n1x)`, `Safe / No NVIDIA`, and `Windows Boot Manager`).

> **Hardware-Validated Gotchas Handled by These Scripts:**
> - **Do not pass `quiet splash` in `grub.cfg`**: Plymouth holds `simpledrm` from `initramfs` and causes a kernel stack-trace/hang during `nvidia_drm` modesetting handover. Booting with `console=tty0 fbcon=font:TER16x32` boots cleanly straight into GDM3/Wayland.
> - **Use `exit` (not `chainloader`) for Windows Boot Manager in GRUB**: Surface Laptop Ultra's ARM64 UEFI returns `unknown error` on GRUB `chainloader` of `bootmgfw.efi`; `exit` cleanly falls through to `{bootmgr}` in `{fwbootmgr}` `displayorder`.
> - **Ubuntu 26 baseline Kconfig fixes on `NV-Kernels` 7.0**: Enabling AppArmor requires `CONFIG_SECURITY_NETWORK=y` + `CONFIG_NETWORK_SECMARK=y`; IPv6 must be built-in (`CONFIG_IPV6=y`, not `=m`) to avoid a `rt6_uncached_list_flush_dev` header collision; unused `CONFIG_DRM_MEDIATEK` and `CONFIG_DRM_V3D` must be disabled.
> - **Dynamic GPU carveout sizing**: `slu_n1x_carveout.ko` reads UEFI's `IORT` RMR table dynamically at boot (validated on both 16 GiB and 32 GiB carveout SKUs).

---

## Full Bring-Up Guide, Patch Manifest, GNOME Surface App & Automated S4 Test Suite (`linux-release/`)

- **[linux-release/README.md](linux-release/README.md)** — **Complete, hardware-validated bring-up guide** covering all 34 patch files (`0001`–`0034`), [`build-ubuntu-desktop-in-wsl.sh`](linux-release/build-ubuntu-desktop-in-wsl.sh) (full Ubuntu Desktop builder), [`update-partition-incremental.ps1`](linux-release/update-partition-incremental.ps1) (non-destructive in-place kernel/module updater), [`build-in-wsl.sh`](linux-release/build-in-wsl.sh) (headless bring-up + automated `s2idle`/Hybrid-Sleep/S4-Hibernation test image), ALSA SoundWire UCM2 speaker/headphone/mic routing, and critical bring-up lessons from Boots #1–#25.
- **[linux-release/surface-app/README.md](linux-release/surface-app/README.md)** — **Native GNOME "Surface" Hardware Control App (GTK4 + Libadwaita)** + Polkit-protected D-Bus daemon (`slu-surface-daemon.service`) for Surface SAM EC profiles, independent EC fan tiers (`/dev/surface/aggregator`), interactive draggable thermal/fan & clock-scaling curves, N1X CPPC P-Core/E-Core & Blackwell GB20B GPU clock controls, SAM Smart Charging, USB-C UCSI / USB4 status, and peripherals (installed automatically by `build-ubuntu-desktop-in-wsl.sh` or live via `sudo bash linux-release/surface-app/install.sh`).

## Linux Driver Development & Architecture Guides (`docs/`)

1. **[docs/linux-bringup-overview.md](docs/linux-bringup-overview.md)** — SoC architecture (MediaTek MT89xx fabric + Blackwell GPU + Surface SAM), UEFI ARM64 ACPI boot chain (GICv4, PSCI SMC, 5× SMMUv3, TPM2 CRB-FF-A), Linux readiness matrix, and staged bring-up order.
2. **[docs/acpi-and-hardware-resources.md](docs/acpi-and-hardware-resources.md)** — Physical hardware map from the platform ACPI tables (`MCFG` 16 ECAM segments, `MADT` GICv4 + 20 CPUs, `GTDT`, `SPCR`/`DBG2`, `IORT` 5× SMMUv3 StreamIDs, `TPM2`, and `_HID` / MMIO / IRQ / I2C / SPI / UART / GPIO wiring for `NVDA*` and `MSHW*` devices).
3. **[docs/linux-subsystem-driver-guides.md](docs/linux-subsystem-driver-guides.md)** — Per-subsystem guides mapping N1X devices to upstream Linux drivers (`8250_mtk`, `i2c-mt65xx`, `spi-mt65xx`, `pinctrl-mediatek`, `arm_scmi`, `surface_aggregator`, `i2c-hid-acpi`, `open-gpu-kernel-modules`/`nova`, `mt7925e`, `btusb`, `xhci-plat`, `thunderbolt`, `sound/soc/sdca/` + `rt721`/`rt1320`, MediaTek ISP8/GCE).
4. **[docs/n1x-ubuntu-sleep-hibernation-root-cause.md](docs/n1x-ubuntu-sleep-hibernation-root-cause.md)** — Source-code-level root-cause analysis of Ubuntu 26.04 N1X `s2idle`/`deep` sleep and hibernation (S4) failures across `NVIDIA/NV-Kernels`, Canonical `ppa:canonical-nvidia/rtx-spark`, `NVIDIA/open-gpu-kernel-modules`, and community N1X patches, cross-checked against Surface Laptop Ultra hardware.
5. **[docs/linux-system-architecture-layers.md](docs/linux-system-architecture-layers.md)** — Layer-by-layer Linux system architecture mapping every Surface Laptop Ultra + N1X hardware block to core kernel (`=y`), loadable modules (`=m`), initramfs, `/lib/firmware`, `udev`/`systemd`, PipeWire/`libcamera`/compositor, and clarifying where `IBus` fits.
6. **[docs/ubuntu-desktop-scout-findings.md](docs/ubuntu-desktop-scout-findings.md)** — Live Ubuntu 26.04 Desktop hardware audit, closed desktop fixes (Elan `04F3:3358` haptic touchpad `libinput` quirk & `CONFIG_HID_HAPTIC`, `nvidia-persistenced` / `systemd-backlight` ordering cycle, mic capture gain), and follow-up patches (`NVDA8100` USB4 platform NHI, `045e:0c97` SAM HID UCSI, `MSFW1111`/`SCP0` sensor hub, ACPI `PSYS`/`PSOC` thermal filter).
7. **[docs/cross-machine-repro-audit.md](docs/cross-machine-repro-audit.md)** — Root-cause audit of cross-machine reproduction issues on `b88c1d0` (why SoundWire audio was silent without MT8901 AFE crossbar UCM2 + `0024` `rt1320` regcache sync + `SND_HDA_ACPI`, why desktop stutter occurred without GB20B `power/control=on` + CPPC full-range unlock + `0030` lock-free NVKMS DRM events + `UDMABUF`/Wayland EGL + `loglevel=4`, and all peripheral fixes integrated).

---

## Repository Layout

| Directory | Contents | Index |
| --- | --- | --- |
| `linux-release/` | **Reproducible Linux ARM64 release package**: 34 kernel & `nvidia-open` patch files (`0001`–`0034`), `slu_n1x_carveout.c`, **GNOME "Surface" GTK4/Libadwaita hardware & curve control app (`surface-app/`)**, Ubuntu Desktop & headless WSL2 builders, raw GPT flasher, in-place incremental partition updater, ESP/GRUB installer, and automated bring-up + S4 hibernation test suite | [linux-release/README.md](linux-release/README.md) · [surface-app](linux-release/surface-app/README.md) |
| `docs/` | Linux ARM64 bring-up, subsystem architecture, and sleep/hibernation root-cause guides | See links above |
| `hardware/acpi/` | Platform ACPI table metadata index (`DSDT`, 6 `SSDT`s, `FACP`, `FACS`, `XSDT`, `MCFG`, `APIC`, `PPTT`, `GTDT`, `IORT`, `CSRT`, `DBG2`, `SPCR`, `SDEV`, `TPM2`, `RMEM`, `FPDT`, `BGRT`, `RGRT`, `MISC`) | [acpi-tables.json](hardware/acpi/acpi-tables.json) · [static-tables.json](hardware/acpi/static-tables.json) |
