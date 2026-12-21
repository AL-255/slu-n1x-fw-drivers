# Surface Laptop Ultra (`2115`) + NVIDIA RTX Spark N1X — Complete Linux ARM64 Build & Bring-Up Guide

This directory contains everything needed to reproduce, from scratch, a **bootable, hardware-validated Ubuntu 26.04 ARM64 Linux system** (kernel **`7.0.14-slu-n1x`** + dynamic GPU carveout module + patched **`nvidia-open 620.73.04`** + standalone ARM64 GRUB + automated hardware/GPU/`s2idle`/Hybrid-Sleep/S4-Hibernation test suite) on a **Microsoft Surface Laptop Ultra (`Surface_Laptop_Ultra_2115`)** directly from Windows — **no USB installer and no Microsoft Store WSL Ubuntu app required**.

---

## 1. Hardware-Validated Bring-Up Matrix (Boots #5–#25 — `7.0.14-slu-n1x`)

Validated directly on real hardware (`Microsoft Surface Laptop Ultra`, UEFI `8.53.1`, `0` kernel oops / faults / SMMU errors / GPU Xids):

| Subsystem | Status | Verified Hardware & Driver Details |
| --- | --- | --- |
| **CPU & Topology** | **Working** | 20 ARM64 cores: 10× Cortex-X925 `r0p1` (1.38–4.00 GHz) + 10× Cortex-A725 `r0p1` (0.34–2.81 GHz), `cppc_cpufreq` (`schedutil`), hierarchical ACPI LPI |
| **Blackwell GB20B iGPU (`10de:2e03`, `1414:0109`)** | **Working** | Patched `nvidia-open 620.73.04` + `nvidia-modeset` + `nvidia-drm` + GSP firmware (`620.73.04`), `card0-eDP-1` connected & enabled (`3270×2180`), `fb0: nvidia-drmdrmfb`, `nvidia-smi` live (`41–47 °C` / `2–3 W` idle), **0 SMMU faults, 0 `vmap()` warnings** |
| **GPU Carveout (`IORT RMR`)** | **Working** | Out-of-tree [`modules/slu_n1x_carveout.c`](modules/slu_n1x_carveout.c) dynamically maps `16,384 MiB @ 0x200000000` + `362 MiB @ 0xa1600000` (`MEMORY_DEVICE_PRIVATE`, `pfn_valid=1`) for any UEFI carveout size |
| **Surface SAM EC (`MSHW0084` / `COM3`)** | **Working** | Patched `8250_mtk` (`52 MHz` + MT8901 `NEW_MAP` `EFR@0x98` + `power_wrap` `\_SB_.COM3`) -> **`SAM firmware 6.68.137`**, `MSHW0733` hub (6 SAM devices): **AC (`ADP1`)**, **Battery (`BAT1`, 97.15 Wh)**, **Fan (`surface_fan` RPM)**, **11 Surface Thermal Sensors (`surface_thermal`)**, platform profile |
| **Keyboard, Touchpad, Touchscreen, Lid, Power** | **Working** | All 7 MediaTek I2C buses (`/dev/i2c-0..6`): Built-in **Keyboard (`MSHW0794` `045E:0CC7`, `microsoft::kbd_backlight` LED + UPower D-Bus `0..3` + `KEY_MICMUTE`)**, **Elan Precision Touchpad (`MSHW0734` `04F3:3358`, `CONFIG_HID_HAPTIC=y`)**, **Touchscreen (`MSHW0735` `1FD2:4003`)**, **Lid Switch (`PNP0C0D`)**, **Power Button (`MSHW0040`, patched power-only)** |
| **SoC Power / Clocks / IOMMU / Security** | **Working** | `SSPM_CI` (`NVDA8400`) unmasked via `osi.c` DMI quirk, `mtk_pwrap` (`NVDA6210`, 76 DPMT devices, DVFSRC, BestPerf, LPS0 `0x3f8`), 5× ARM SMMUv3 + 26 PMCGs, ARM CRB-over-FF-A TPM2 (`/dev/tpm0`), SBSA watchdog (`sbsa-gwdt`) |
| **Storage, Wi-Fi 7, Bluetooth, USB4/Type-C/xHCI** | **Working** | SK hynix `HFS001TFM9X189N` 1 TB NVMe (`20/0/0` queues, ASPM L1 + PCI-PM L1.1/L1.2, simple suspend), **MediaTek MT7925 Wi-Fi 7 (`wlP9p1s0`)**, **Bluetooth (`hci0`)**, 4× xHCI (`ip-sleep`), **3× USB4 Host Routers (`NVDA8100:00..02`, `thunderbolt_platform`)**, **3× USB-C UCSI Ports (`/sys/class/typec/port0..2`, `ucsi_surface_hid` over SAM `045e:0c97`)**, 3× SPI (`SPI0/2/3`) |
| **Console / HiDPI Scaling** | **Working** | `CONFIG_FONT_TER16x32=y` + `fbcon=font:TER16x32` -> crisp 2× scaled `204×68` framebuffer console across `efifb` and `nvidia-drmdrmfb` |
| **SoundWire Audio (`NVDA9100` + `RT721` + `2× RT1320`)** | **Working (Audible)** | **Boot #7 verified audible speakers before & after `s2idle`!** Patch `0018` parses `SsdtAud.dsl` `PinFunction` `VendorData { 0x04, 0x08 }` to switch `GPIO 66`/`67` (`SDW0_CLK`/`SDW0_D0`) from `drv=0 (2 mA)` to `drv=3 (8 mA)` and re-applies pad config + AMP LDOs (`0x4A`/`0x2F`) in `mtk_sdw_resume()`. All 3 codecs attach cleanly (`MCP_SLAVESTAT=0x00000054`, zero clashes/parity errors): `sdw:0:0:025d:0721:01` (`RT721`), `sdw:0:0:025d:1320:01:{0,2}` (`2× RT1320`). |
| **Deep DRIPS `s2idle` Sleep (Lid + Keyboard Wake)** | **Working** | **Boots #7 & #9 verified!** Reaches hardware Standby-DRIPS **without** calling `PEPD.ELST(1)`: **`32.142951 s` DRIPS in 35 s wall sleep** (`+1` single entry, `abort=0x0/0x0`, well past the 17 s `sbsa_gwdt` watchdog window). Patch `0019` reports DRIPS residency directly into `/sys/power/suspend_stats/{last,max,total}_hw_sleep`. Spacebar (`MSHW0794`), lid reopen (`PNP0C0D`), and power button (`MSHW0040`) all wake cleanly with `nvidia-smi` (`Disp.A = On`), SoundWire 3/3 `Attached`, fan `0 RPM`, and CPPC preserved. |
| **Hybrid Sleep (`disk=suspend`: S4 Image + DRIPS `s2idle`)** | **Working** | **Boot #10 verified!** Froze all devices, offlined CPUs 1–19, wrote 432 MB LZO hibernation image to `/swapfile` (`244.65 MB/s`), entered hardware DRIPS `s2idle` (`+1` entry, `+3.128 s`, `abort=0x0/0x0`), woke cleanly on lid open, and restored `nvidia-smi` (`47 °C / 3 W / Disp.A = On`), SoundWire 3/3 `Attached`, and CPPC (`PM: hibernation: hibernation exit`). Enabled by Patch `0017` (`#1464` + GB20B `NV_PM_ACTION_HIBERNATE -> NV_PM_ACTION_STANDBY`). |
| **S4 Hibernation (`disk=test_resume` & Real Cold-Boot S4)** | **Working** | **Boot #25 verified end-to-end (`STAGE_3A_RESULT=PASS` & `STAGE_3B_RESULT=PASS`, `0` oops/faults)!** Both in-place `disk=test_resume` and real cold-reset `disk=reboot` / `systemctl hibernate` through **Surface UEFI → GRUB → `initramfs` (`resume=UUID=... resume_offset=...`) → `swsusp_arch_resume()`** restore all 20 CPUs, 5× SMMUv3 + PCIe ATS ATC (`0020`), GICv4.1 + ITS (`0021`), 4× `xhci-mtk-v2` (`0022`), ARM64 PoC cache coherency (`0023`), SoundWire `3/3 Attached` (`0018`), Wi-Fi (`mt7925e`), NVMe (`swapoff /swapfile` = `0`), and **live Blackwell GB20B eDP display (`card0-eDP-1` `connected/enabled`, `fb0: nvidia-drmdrmfb` `3270×2180`, `nvidia-smi` `38 °C / 2 W / Disp.A = On`)** via cold-S4 `nvidia_modeset_remove` park + `bootMode = 0` GSP re-bootstrap + PCI Vendor-Specific Cap `[9c]` (`0xa0 = 0x80100000`) restore (`0017`). |

---

## 2. Package Layout & Complete Patch Manifest (`patches/0001`–`0034`)

All 31 active kernel patches (`0001`–`0010`, `0012`–`0016`, `0018`–`0029`, `0031`–`0034`) and both NVIDIA patches (`0017`, `0030`) are verified to apply with **`patch -p1 --fuzz=0`** against clean upstream `NV-Kernels` (`26.04_linux-nvidia-bos`) and `/usr/src/nvidia-620.73.04`.

```text
linux-release/
├── README.md                          # This complete reproducible guide
├── build-ubuntu-desktop-in-wsl.sh     # Full Ubuntu 26.04 GNOME Wayland Desktop WSL2 ARM64 builder
├── deploy-ubuntu-and-grub.ps1         # Combined elevated raw GPT rootfs flasher + ESP/UEFI GRUB installer
├── update-partition-incremental.ps1   # Safe in-place NBD incremental kernel/module/initramfs updater (preserves user files)
├── update-partition-incremental-wsl.py
├── build-in-wsl.sh                    # Headless/autotest WSL2 ARM64 builder (kernel + carveout + nvidia-open + ext4 + GRUB)
├── flash-rootfs-to-partition5.ps1     # Initial raw partition flasher (verifies GPT Linux GUID + ext4 superblock)
├── install-esp-and-bootnext.ps1       # Copies GRUB/kernel/initrd to ESP & sets one-shot UEFI bootsequence
├── modules/
│   ├── slu_n1x_carveout.c             # Dynamic ACPI IORT RMR ZONE_DEVICE (MEMORY_DEVICE_PRIVATE) memmap module
│   └── Makefile
├── autotest/
│   ├── slu-n1x-autotest.sh            # Automated bring-up test (Base/SAM/Audio -> NVIDIA -> S4 Stage 3a & Real Cold-Boot Stage 3b)
│   └── slu-n1x-autotest.service
├── surface-app/                       # Native GNOME "Surface" GTK4/Libadwaita hardware & EC curve control app + D-Bus daemon
│   ├── install.sh                     # Idempotent installer (live Ubuntu & --root chroot)
│   ├── data/                          # .desktop launcher, SVG icon, D-Bus/Polkit/systemd/sleep-restore assets
│   └── slu_surface/                   # hardware.py, config.py, daemon.py, curve_editor.py, app.py
└── patches/                           # 34 kernel + NVIDIA open module patch files (33 active, all verified zero-fuzz)
```

### Kernel Patches (applied to `NVIDIA/NV-Kernels` branch `26.04_linux-nvidia-bos`)

| Patch | File(s) | Purpose |
| --- | --- | --- |
| `0001` | `drivers/acpi/processor_idle.c` | Adds `+6610 µs` N1X Standby-DRIPS `_LPI` wake latency floor |
| `0002` | `drivers/soc/mediatek/power_wrap/power_wrap.c` | Defaults `mem_sleep` to `s2idle` on MT8901/N1X |
| `0003` | `drivers/pci/quirks.c` | N1X NVMe PCI-PM L1.2 substates quirk |
| `0004` | `drivers/nvme/host/pci.c` | Adds `Microsoft Surface Laptop Ultra` `NVME_QUIRK_SIMPLE_SUSPEND` (fixes 0.503 s wake storm / 11–14 W sleep drain) |
| `0005` | `drivers/acpi/osi.c` | Enables DMI `_OSI` quirks on ARM64 + hides `_OSI("Windows 2022")` on `Microsoft Surface Laptop Ultra` so `\_SB_.SSPM` (`NVDA8400`) exposes `_STA = 0xF` |
| `0006` | `drivers/soundwire/mediatek/mtk-sdw-core.c` | Closes SoundWire Dev0 level-IRQ gate to avoid interrupt storms |
| `0007`–`0010` | `drivers/thunderbolt/*.c` | NVIDIA N1X USB4 (`0x0955:0x1372`) quirks: disable CL-states, keep routers awake across sleep, DP-IN retry after GPU bind, 100 ms DP teardown spacing |
| `0011` | `drivers/soc/mediatek/power_wrap/power_wrap.c` | Restricts DVFSRC SYSRAM flag to N1X laptops *(already superseded/present on newer `26.04_linux-nvidia-bos`; skipped by `build-in-wsl.sh`)* |
| `0012` | `drivers/iommu/arm/arm-smmu-v3/arm-smmu-v3.c` | Forces DMA domain for all N1X GB20B GPU PCI IDs (`0x2E03`, `0x2E06`, `0x2E12`, `0x2E13`) |
| `0013` | `drivers/platform/surface/surface_aggregator_registry.c` | Adds `MSHW0733` (`Microsoft Surface Laptop Ultra` N1X) SAM subsystem hub device table |
| `0014` | `drivers/tty/serial/8250/8250_mtk.c` | **Critical Surface SAM fix**: sets `NVDA0240` clock to **`52 MHz`** (exact match for `SAMPLE_COUNT=0x0C` @ 4 Mbps), enables `power_wrap` for `\_SB_.COM3`, clears `RATE_FIX`, and uses MT8901 **`NEW_MAP` mode** (`FEATURE_SEL @ 0x9C = 1`, `EFR @ 0x98 = 0xD0`, `MCR = 0x02`) for hardware RTS/CTS flow control |
| `0015` | `drivers/input/misc/soc_button_array.c` | Registers only `KEY_POWER` on `MSHW0040` for `Microsoft Surface Laptop Ultra` (eliminates continuous `^[[26~` auto-repeat spam from unpopulated tablet volume GPIOs `0x28`/`0x29`) |
| `0016` | `drivers/soundwire/mediatek/mtk-sdw-mach.c` | Adds Surface Laptop Ultra Link 0 SoundWire machine topology (`2× RT1320` UIDs `0x30`/`0x32` + `RT721` UID `0x30`) |
| `0018` | `include/linux/soc/mediatek/mtk-pinctrl.h`, `drivers/pinctrl/mediatek/pinctrl-mtk-common-v2.c`, `drivers/soundwire/mediatek/mtk-sdw*.{c,h}` | **Critical SoundWire Link 0 fix**: adds `mtk_pinctrl_program_pinfunc_by_gpio()` + `mtk_pinctrl_program_gpio_out_by_gpio()`, honors ACPI `PinFunction` `VendorData { 0x04, 0x08 }` (`8 mA` drive strength on `GPIO 66`/`67`), asserts AMP1/AMP2 LDO GPIOs (`0x4A`/`0x2F`) + `CNT0._PS0` on both probe and `mtk_sdw_resume()`, and adds `regs`/`delays` debugfs entries |
| `0019` | `drivers/soc/mediatek/power_wrap/power_wrap{,_lps0,_sysfs}.c` | Maps SPM SYSRAM (`0x0012F000`) to feed Standby-DRIPS residency (`0x12F1A0`/`0x12F1A8`) into Linux's native `pm_report_hw_sleep_time()` (`/sys/power/suspend_stats/*_hw_sleep`), adds `pwrap_drips_stats`/`pwrap_elst` sysfs, re-enables DVFSRC (`0x12FC00`) in `.restore_noirq`, and restricts S4 hibernation SCMI transitions to the 14 USB4/xHCI/tunneled-PCIe ACPI paths |
| `0020` | `drivers/iommu/arm/arm-smmu-v3/arm-smmu-v3.c`, `drivers/pci/ats.c` | Adds `arm_smmu_pm_restore_noirq()` under `CONFIG_HIBERNATION` to disable SMMU, ack `GERROR`, reprogram `CR1`/`CR2`/`STRTAB_BASE`, reset `CMDQ`/`EVTQ`/`PRIQ` `PROD`/`CONS` to `0`, issue `CFGI_ALL` + `TLBI`, and re-enable IRQs + `CR0_SMMUEN` after `swsusp_arch_resume()`, plus toggles `PCI_ATS_CTRL_ENABLE` (`1 -> 0 -> 1`) in `pci_restore_ats_state()` to flush stale endpoint ATC entries |
| `0021` | `drivers/irqchip/irq-gic-v3.c`, `drivers/irqchip/irq-gic-v3-its.c` | **Critical GICv4.1 / PCI MSI-X S4 fix**: registers syscore `.suspend`/`.resume` callbacks to reprogram GICv3 distributor, boot-CPU redistributor (`LPI` `PENDBASE`/`PROPBASE`), and GICv4.1 ITS `CBASER`/`CWRITER`/`BASER` tables + flush `INVALL` across S4 restore so NVMe/GPU/Wi-Fi MSI-X interrupts fire after `swsusp_arch_resume()` |
| `0022` | `drivers/usb/host/xhci-mtk-v2.c`, `drivers/usb/host/xhci-plat.c` | **Critical MT8901 xHCI S4 fix**: wakes IPPC (`usb3_ippc_exit_lps` clearing `ip-sleep` clock gating) before xHCI `restore`/`thaw` (`-110 -ETIMEDOUT` fix) and routes `.poweroff` properly during S4 hibernation |
| `0023` | `kernel/power/snapshot.c` | **Critical ARM64 S4 cache-coherency fix**: cleans and invalidates every restored hibernation image page (not only executable pages) to the ARM64 Point of Coherency (`dcache_clean_inval_poc`) so non-coherent DMA engines and GSP-RM RISC-V never read stale DRAM lines |
| `0024` | `sound/soc/codecs/rt1320-sdw.c`, `sound/soc/mediatek/mt8901/mt8901-sdw.c` | Syncs `RT1320` SoundWire amplifier register cache on attach and populates the MT8901 ASoC card subsystem ID from ACPI `_SUB` |
| `0025` | `drivers/acpi/thermal.c` | Skips `PSYS` and `PSOC` power-telemetry ACPI zones on `Microsoft Surface Laptop Ultra` so only real temperature zones register |
| `0026` | `drivers/platform/surface/*` | Fixes Surface SAM `platform_profile` tracking (`power-profiles-daemon`), AC unplug events, `0 K` unpopulated thermal channels, and battery `charge_control_end_threshold` |
| `0027` | `drivers/hid/hid-input.c`, `drivers/hid/hid-microsoft.c`, `include/linux/hid.h` | Exposes `microsoft::kbd_backlight` LED control (`045E:0CC7`, Feature `0xD5` levels `0/3/6/12`, Output `0xD5` via `hid_hw_output_report()`, hotkey Input `0xD5`, `HID_QUIRK_INPUT_PER_APP`) for UPower/GNOME and maps Call Mute Toggle (`0x00e1`) to `KEY_MICMUTE` |
| `0028` | `drivers/hid/spi-hid/*`, `include/linux/hid*.h` | Adds `BUS_SPI` and `spi-hid` / `spi-hid-acpi` (`PNP0C51` / `MSFW1111`), directly evaluates `\_SB_.SENH._RST` on the ACPI companion handle, and unmasks edge-triggered EINT `190` prior to reset deassertion |
| `0029` | `drivers/pci/*`, `drivers/iommu/iommu.c`, `drivers/usb/typec/ucsi/ucsi.c` | Hotplug bridge bus-number reservation, ACPI USB4 tunneled PCIe removable marking, untrusted IOMMU domain isolation on external-facing ports, and UCSI early-init/resume retry hardening |
| `0031` | `drivers/thunderbolt/*`, `drivers/soc/mediatek/power_wrap/power_wrap.c`, `include/linux/thunderbolt.h`, `include/linux/soc/mediatek/mtk-pwrap.h` | Adds `thunderbolt_platform.ko` (`ACPI0015` / `NVDA8100`) for NVIDIA N1X USB4 host routers, keeps SSPM USB4 resources powered by default on N1X laptops, reports SMMU DMA protection, holds tunneled Root Ports (`10de:22cf`) in `D0` during active PCIe tunnels, and preserves active tunnels across `s2idle` |
| `0032` | `drivers/usb/typec/ucsi/*` | Adds `ucsi_surface_hid.ko` (`045e:0c97`, 49-byte Feature Report `0x32` + 3-byte Input Report `0x32` doorbell triggering `GET_REPORT` CCI readback) for Surface SAM Type-C UCSI port status (`/sys/class/typec/port0..2`) and notifications |
| `0033` | `drivers/soc/mediatek/*` | Adds `mtk-scp-acpi` (`NVDA8200` `\_SB_.SCP0`) at `subsys_initcall` to service outbound SCP mailbox interrupts, perform non-exclusive IPC wake/sleep handshakes, and forward optional EFI sensor calibration variables |
| `0034` | `arch/arm64/kvm/*`, `arch/arm64/include/uapi/asm/kvm.h`, `include/kvm/arm_arch_timer.h` | Adds opt-in per-VM KVM virtual counter/timer frequency scaling (`KVM_ARM_VCPU_TIMER_FREQ`) so ARM64 guests expecting non-1 GHz timebases (e.g. 24 MHz macOS `vmapple`) run with accurate timers and zero overhead for unscaled VMs |

### Out-of-Tree NVIDIA Open Module Patch (`nvidia-kernel-source-620-open` `620.73.04`)

| Patch | File(s) | Purpose |
| --- | --- | --- |
| `0017` | `nvidia/nv.c`, `nvidia/nv-pci.c`, `nvidia/os-mlock.c` | Complete Blackwell Zero-FB `GB20B` (`0x2E03`/`0x2E06`/`0x2E12`/`0x2E13`) PM & S4 support: (1) bypasses `is_pm_unsupported` (`0x56`, `#1577`); (2) handles `PM_RESTORE_PREPARE`/`PM_POST_RESTORE` (`#1343`), balances `suspend_count` (`#1464`), and prevents `nv_pci_shutdown()` deadlock (`#1579`); (3) routes warm-DRAM transitions (`s2idle`, `disk=suspend` Hybrid Sleep, `disk=test_resume`) through `NV_PM_ACTION_STANDBY` (`bootMode = 3 / SR_WITH_WPR_IN_SYSMEM`) with ARM64 PoC cache flush (`dcache_clean_inval_poc`); (4) implements **`nv_gb20b_cold_s4_park()` / `nv_gb20b_cold_s4_unpark()`** for cold-reset S4 (`disk=reboot`, `disk=shutdown`, `disk=platform`), cleanly parking DRM/NVKMS + `RmShutdownAdapter` (clearing stale `msix_entries`) before snapshot, saving/restoring PCI Vendor-Specific Capability `[9c]` (`0xa0..0xac`, preserving `0xa0 = 0x80100000`), and cold-bootstrapping GSP-RM (`bootMode = 0`) + `nvidia_modeset_probe()` on Surface UEFI's freshly carved WPR2 after restore. |
| `0030` | `nvidia-drm/*` | Defers USB-C/DisplayPort hotplug connector changes cleanly and preserves eDP backlight brightness across modesets on `nvidia-open 620.73.04`. |

---

## 3. Step-by-Step Guide: Reproducing the Entire Linux System From Scratch

### Step 1 — Prepare Windows, UEFI, & Linux Partition

Run an elevated Windows PowerShell terminal:

1. **Enable WSL2 virtualization** (without installing any Store distro):
   ```powershell
   bcdedit /set hypervisorlaunchtype auto
   dism /online /enable-feature /featurename:VirtualMachinePlatform /all /norestart
   dism /online /enable-feature /featurename:Microsoft-Windows-Subsystem-Linux /all /norestart
   ```
2. **Suspend BitLocker on `C:`** (so disabling Secure Boot does not trigger a recovery key prompt):
   ```powershell
   manage-bde -protectors -disable C: -RebootCount 0
   ```
3. **Shrink `C:` and create a dedicated GPT Linux partition** (e.g., 50 GiB, GPT Type GUID `{0fc63daf-8483-4772-8e79-3d69d8477de4}`, **no drive letter**):
   ```powershell
   # Example: shrink C: by 50 GiB and create a raw Linux filesystem partition
   $c = Get-Partition -DriveLetter C
   Resize-Partition -DriveLetter C -Size ($c.Size - 50GB)
   New-Partition -DiskNumber 0 -Size 48.83GB -GptType '{0fc63daf-8483-4772-8e79-3d69d8477de4}'
   ```
   > **Note on GPT renumbering**: After rebooting, Windows renumbers partitions in physical disk-offset order (on Surface Laptop Ultra, the new Linux partition between `C:` and Recovery becomes **Partition 4** while Recovery moves to Partition 5). Our flash script locates the target partition strictly by GPT Type GUID `{0fc63daf-8483-4772-8e79-3d69d8477de4}` so it can never overwrite Windows or Recovery.
4. **Disable Secure Boot in Surface UEFI**:
   ```powershell
   shutdown /r /fw /t 0
   ```
   In Surface UEFI -> **Security -> Secure Boot -> Disabled**, then exit and reboot into Windows. Verify with `Confirm-SecureBootUEFI` (`False`).

---

### Step 2 — Create the Ephemeral ARM64 WSL2 Builder (No Store Ubuntu Needed)

Download the official Ubuntu 26.04.1 ARM64 base tarball and `NVIDIA/NV-Kernels` (`26.04_linux-nvidia-bos`) into a working directory (e.g., `C:\Users\<user>\github\n1x-ubuntu-src\`):

```powershell
$work = "C:\Users\$env:USERNAME\github\n1x-ubuntu-src"
New-Item -ItemType Directory -Path $work -Force | Out-Null

# 1. Official Ubuntu 26.04.1 ARM64 rootfs (~33 MB)
curl.exe -L -o "$work\ubuntu-base-26.04.1-base-arm64.tar.gz" `
  "https://cdimage.ubuntu.com/ubuntu-base/releases/26.04/release/ubuntu-base-26.04.1-base-arm64.tar.gz"

# 2. NVIDIA/NV-Kernels 26.04_linux-nvidia-bos source archive (~251 MB)
curl.exe -L -o "$work\nv-kernels-26.04-bos.tar.gz" `
  "https://github.com/NVIDIA/NV-Kernels/archive/refs/heads/26.04_linux-nvidia-bos.tar.gz"

# 3. Import ephemeral WSL2 ARM64 builder distro
wsl --import slu-n1x-builder "$work\wsl-builder" "$work\ubuntu-base-26.04.1-base-arm64.tar.gz" --version 2
```

*(You can remove this builder cleanly anytime after installation with `wsl --unregister slu-n1x-builder`.)*

---

### Step 3 — Run the Automated WSL2 Build (`build-in-wsl.sh`)

[`build-in-wsl.sh`](build-in-wsl.sh) automates the entire Linux build inside `slu-n1x-builder`:

1. Installs ARM64 toolchain (`gcc`, `make`, `bc`, `bison`, `flex`, `libssl-dev`, `libelf-dev`, `python3`, `cpio`, `e2fsprogs`, `grub-efi-arm64-bin`, `initramfs-tools`, `nvidia-kernel-source-620-open`, `nvidia-firmware-620-620.73.04`).
2. Extracts `nv-kernels-26.04-bos.tar.gz`, applies all 31 active kernel patches `0001`–`0034` (skipping superseded `0011`; `0005` already includes the `Microsoft Surface Laptop Ultra` DMI entry), and configures the kernel:
   - `CONFIG_LOCALVERSION="-slu-n1x"`, `CONFIG_ARM64_4K_PAGES=y`, `CONFIG_DEVICE_PRIVATE=y`
   - `CONFIG_PINCTRL_MT8901=y`, `CONFIG_MTK_SSPM_CI=y`, `CONFIG_MTK_POWER_WRAP=y`, `CONFIG_I2C_MT65XX=y`, `CONFIG_I2C_HID_ACPI=y`, `CONFIG_SERIAL_8250_MT6577=y`, `CONFIG_USB_XHCI_MTK=y`
   - `CONFIG_SURFACE_PLATFORMS=y`, `CONFIG_SURFACE_AGGREGATOR=m`, `CONFIG_SURFACE_AGGREGATOR_BUS=y`, `CONFIG_SURFACE_AGGREGATOR_REGISTRY=m`, `CONFIG_SURFACE_AGGREGATOR_HUB=m`, `CONFIG_BATTERY_SURFACE=m`, `CONFIG_CHARGER_SURFACE=m`, `CONFIG_SENSORS_SURFACE_FAN=m`, `CONFIG_SENSORS_SURFACE_TEMP=m`, `CONFIG_SURFACE_HID=m`, `CONFIG_SURFACE_KBD=m`, `CONFIG_SURFACE_PLATFORM_PROFILE=m`
   - `CONFIG_MT7925E=m`, `CONFIG_BT_HCIBTUSB=m`, `CONFIG_BT_MTK=m`, `CONFIG_SOUNDWIRE_MTK=m`, `CONFIG_SND_SOC_MT8901=m`, `CONFIG_SND_SOC_MT8901_LEGACY_SDW_MACH=m`, `CONFIG_SND_SOC_RT721_SDCA_SDW=m`, `CONFIG_SND_SOC_RT1320_SDW=m`, `CONFIG_TCG_CRB_FFA=y`, `CONFIG_ACPI_TAD=y`, `CONFIG_PM_DEBUG=y`
   - `CONFIG_FONTS=y` + `CONFIG_FONT_TER16x32=y` *(edited directly in `.config` because `scripts/config` ignores lowercase `x`!)*
   - `CONFIG_DRM_V3D=n` *(unused Raspberry Pi GPU driver fails to compile in this tree)*
3. Compiles `arch/arm64/boot/Image`, all kernel modules, [`modules/slu_n1x_carveout.ko`](modules/slu_n1x_carveout.c), and patched **`nvidia-open 620.73.04`** (`nvidia.ko`, `nvidia-modeset.ko`, `nvidia-drm.ko`, `nvidia-uvm.ko`, `nvidia-peermem.ko`).
4. Creates a **4 GiB `ext4` image** (`slu-rootfs.img`, formatted with `-O ^orphan_file,^metadata_csum_seed` and label `SLU-N1X-LINUX`), loop-mounts it (avoiding `wsl --mount`'s `ERROR_SHARING_VIOLATION` on the OS boot disk), populates Ubuntu 26.04.1 ARM64 + kernel + stripped modules + `slu_n1x_carveout.ko` + `nvidia*.ko` + `/lib/firmware/nvidia/620.73.04/*` + `nvidia-utils-620` (`nvidia-smi`) + `linux-firmware` + `network-manager` + `openssh-server` + `slu-n1x-resizefs.service` (auto-expands ext4 online to the full 48.83 GiB on first boot!) + `slu-n1x-autotest.service`.
5. Builds standalone ARM64 GRUB (`grubaa64.efi`, preserving `(memdisk)/boot/grub` as `$prefix`!) and stages `grubaa64.efi`, `grub.cfg`, `vmlinuz`, `initrd.img`, and `slu-rootfs.img` back to Windows.

Launch from PowerShell:
```powershell
wsl.exe -d slu-n1x-builder -- bash -c "sed -i 's/\r$//' /mnt/c/Users/$env:USERNAME/github/slu-n1x-fw-drivers/linux-release/build-in-wsl.sh && bash /mnt/c/Users/$env:USERNAME/github/slu-n1x-fw-drivers/linux-release/build-in-wsl.sh"
```

---

### Step 4 — Flash the `ext4` Rootfs Image & Deploy ESP + One-Shot `BootNext`

Run both elevated scripts via Windows `sudo` (or an Administrator PowerShell window):

```powershell
# 1. Safely flashes slu-rootfs.img (~1.2 seconds on SK hynix NVMe) to the unique Disk 0 GPT Linux partition
#    and read-back verifies the ext4 superblock magic (0xEF53), label, and 16-byte UUID:
sudo powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\linux-release\flash-rootfs-to-partition5.ps1

# 2. Copies grubaa64.efi, grub.cfg, vmlinuz, and initrd.img (~68 MB) to ESP \EFI\slu-n1x\,
#    creates \slu-n1x-logs\, registers UEFI entry "Surface Laptop Ultra Linux (N1X)",
#    and sets one-shot bootsequence (Windows Boot Manager remains permanent default):
sudo powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\linux-release\install-esp-and-bootnext.ps1
```

---

### Step 5 — Boot Linux & Inspect Automated Test Logs

1. Reboot Windows (`Restart-Computer`).
2. GRUB displays a 5-second menu and boots **`Surface Laptop Ultra Linux (7.0.14-slu-n1x)`** with 2× HiDPI `TER16x32` console scaling.
3. On first boot, `slu-n1x-resizefs.service` expands `/` online to the full partition size (~48.8 GiB), and `slu-n1x-autotest.service` runs its verified test sequence:
   - **Phase 1**: System, CPUs, I2C HID, Surface SAM (`BAT1`, `ADP1`, `surface_fan`, `surface_thermal`), SoundWire/ALSA (3/3 codecs attached), Wi-Fi 7, BT, and `slu_n1x_carveout` -> flushed to ESP `\slu-n1x-logs\<RUN_ID>\`.
   - **Phase 2**: Loads `nvidia` + `nvidia-modeset` + `nvidia-drm` (`card0-eDP-1`, `nvidia-smi`, `nvidia-drmdrmfb`) -> flushed to ESP.
   - **Phase 3a & 3b**: Hands-free **S4 Hibernation validation** — creates a 4 GiB `/swapfile`, updates `/boot/efi/EFI/slu-n1x/grub.cfg` with `resume=UUID=<ROOT_UUID> resume_offset=<OFFSET>`, runs **Phase 3a (`disk=test_resume`)** and **Phase 3b (real cold-boot `disk=reboot` through Surface UEFI → GRUB → `initramfs`)**, verifies live `nvidia-smi` (`Disp.A = On`) + `card0-eDP-1` (`connected/enabled`) + SoundWire (`3/3 Attached`) + NVMe `swapoff /swapfile`, mirrors all logs to ESP `\slu-n1x-logs\<RUN_ID>\`, and auto-reboots back into Windows after 8 s (login is `root` / `slu`; `touch /run/no-autoreboot` cancels auto-reboot if you want to stay in Linux).
4. Back in Windows, mount the ESP (`mountvol S: /S`) to inspect `S:\slu-n1x-logs\<RUN_ID>\SUMMARY.md` and full `dmesg`/hardware logs, then `mountvol S: /D`.

---

## 4. Converting to an Interactive Daily-Driver Ubuntu Desktop / Wayland System

Once your bring-up boot is verified, log in as `root` (password `slu`) — or `touch /run/no-autoreboot` during the post-test countdown — and run:

```bash
# 1. Disable the one-shot bring-up autotest and restore normal lid-suspend in systemd-logind
systemctl disable slu-n1x-autotest.service
rm -f /etc/systemd/logind.conf.d/10-slu-autotest.conf

# 2. Auto-load nvidia-open AFTER slu_n1x_carveout on every boot (never before carveout!)
rm -f /etc/modprobe.d/slu-n1x-nvidia-stage.conf
cat > /etc/modprobe.d/slu-n1x-nvidia-order.conf <<'EOF'
softdep nvidia pre: slu_n1x_carveout
options nvidia NVreg_OpenRmEnableUnsupportedGpus=1 NVreg_RegistryDwords="RMSkipACPIBattCap=1"
options nvidia_drm modeset=1 fbdev=1
EOF
printf "slu_n1x_carveout\nnvidia\nnvidia_modeset\nnvidia_drm\n" > /etc/modules-load.d/99-nvidia.conf

# 3. Connect Wi-Fi 7 (MT7925)
nmcli device wifi connect "<YOUR_SSID>" password "<YOUR_PASSWORD>"

# 4. Install full Ubuntu ARM64 Desktop + NVIDIA 620 Vulkan/EGL/VAAPI userspace + PipeWire + power-profiles-daemon
apt-get update
apt-get install -y ubuntu-desktop-minimal \
    libnvidia-gl-620 libnvidia-decode-620 libnvidia-encode-620 \
    libnvidia-extra-620 libnvidia-cfg1-620 \
    power-profiles-daemon

# 5. Create a normal user with sudo & regenerate initramfs
adduser <youruser>
usermod -aG sudo,video,render,audio,input,netdev <youruser>
update-initramfs -u -k 7.0.14-slu-n1x
```

To make GRUB your default dual-boot menu (with both Linux and Windows Boot Manager entries), promote the Linux UEFI entry above `{bootmgr}` from Windows with `bcdedit /set {fwbootmgr} displayorder <LINUX_GUID> {bootmgr}`.

### Enabling Speakers & Headphones (MT8901 AFE Crossbar)

Until ALSA UCM profiles for `mt8901soundwire` are packaged in Ubuntu, enable the verified MT8901 AFE crossbar routes once (then `alsactl store`):

```bash
# Built-in quad speakers (2x RT1320 on Link 0 -> plughw:0,0):
amixer -c 0 sset 'O150 I032' on
amixer -c 0 sset 'O151 I033' on
amixer -c 0 sset 'PDI2 Demux' 'DP2'
amixer -c 0 sset 'Speaker' on
amixer -c 0 sset 'rt1320-1 OT23 L' on
amixer -c 0 sset 'rt1320-1 OT23 R' on
amixer -c 0 sset 'rt1320-2 OT23 L' on
amixer -c 0 sset 'rt1320-2 OT23 R' on
amixer -c 0 sset 'rt1320-1 FU21' 75%
amixer -c 0 sset 'rt1320-2 FU21' 75%

# 3.5 mm headphones (RT721 on Link 0 -> plughw:0,1):
amixer -c 0 sset 'O156 I034' on
amixer -c 0 sset 'O157 I035' on
amixer -c 0 sset 'PDI5 Demux' 'DP3'
amixer -c 0 sset 'Headphone' on
amixer -c 0 sset 'rt721 FU05' 75%
```

---

## 5. Critical Bring-Up Lessons & Pitfalls (Solved During Boots #1–#25)

These real-hardware traps were hit and resolved during bring-up so you never have to debug them again:

1. **Never pass `earlycon=uart,mmio32,0x16a00000`**: Although `SPCR`/`DBG2` reference `COM1 @ 0x16A00000`, `\_SB_.COM1` has ACPI `_STA = 0` (power/clock-gated). Touching `0x16A00000` causes an immediate early hardware abort/power-off right after `fbcon` initializes.
2. **Never pass `acpi_osi="!Windows 2022"` in `grub.cfg`**: GRUB quote-escaping turns it into `"acpi_osi=\"!Windows 2022\""`, which sets `acpi_osi_cmdline = true` (disabling the kernel's DMI quirk table!) while failing to match `"Windows 2022"`. That leaves `\_SB_.SSPM` (`NVDA8400`) hidden (`_STA = 0`), breaking all 7 I2C buses, 3 SPI buses, SoundWire, and USB4 with `-19 (-ENODEV)`. Leave `acpi_osi=` off the command line so Patch `0005`'s DMI match (`Microsoft Corporation` / `Microsoft Surface Laptop Ultra`) triggers cleanly.
3. **Surface SAM (`COM3`) requires `52 MHz` + MT8901 `NEW_MAP` (`0x9C`/`0x98`)**: At 4 Mbps, `NVDA0240` requires a `52 MHz` source clock (`DLL=1, DLM=0, HIGHS=3, SAMPLE_COUNT=0x0C, SAMPLE_POINT=0x05`) plus MT8901 `NEW_MAP` mode (`FEATURE_SEL (0x9C) = 1` and `EFR (0x98) = 0xD0`) for hardware RTS/CTS flow control. Patch `0014` implements this sequence; without it, `surface_serial_hub` fails with `-ETIMEDOUT`.
4. **Preserve `(memdisk)/boot/grub` in standalone GRUB**: In `grub-mkstandalone`'s embedded bootstrap config, do **not** run `set prefix=($esp)/EFI/slu-n1x` before `configfile`, or GRUB will look for `arm64-efi/*.mod` on the ESP instead of inside its embedded memdisk.
5. **Load `slu_n1x_carveout.ko` strictly before `nvidia.ko`**: Surface Laptop Ultra's Project Mu UEFI omits the GPU carveout (`0x200000000` + `0xa1600000`) from the EFI Memory Map. In Linux 7.0, `MEMORY_DEVICE_PRIVATE` also requires `dev_pagemap_ops` (`.folio_free` + `.migrate_to_ram`) and `.owner = THIS_MODULE` to pass `mm/memremap.c:289`.
6. **Keep `nvidia-open` version matched to Ubuntu `nvidia-firmware` & `nvidia-utils`**: Ubuntu 26.04 `resolute` ships `620.73.04` (`nvidia-kernel-source-620-open`, `nvidia-firmware-620-620.73.04`, `nvidia-utils-620`). Patching `nv.c` + `nv-pci.c` (Patch `0017`) and gating `conftest.sh`'s `cxl_init_supported` produces matching `620.73.04` modules with working GB20B suspend, Hybrid Sleep, and `nvidia-smi`.
7. **Enable `CONFIG_FONT_TER16x32=y` via `sed`, not `scripts/config`**: `scripts/config --enable FONT_TER16x32` silently ignores the lowercase `x`. Edit `.config` directly and verify `CONFIG_FONT_TER16x32=y` after `make olddefconfig` so `fbcon=font:TER16x32` gives readable 2× `204×68` console scaling on the 3270×2180 panel.
8. **Use `pm_test=platform` (not `core`) for `s2idle`**: The Linux PM test framework rejects `core` for `s2idle` (`-EAGAIN`); use `platform` for automated suspend/resume testing, and `none` for real hardware lid-close/reopen `s2idle`.
9. **SoundWire Link 0 requires `8 mA` pad drive strength (`drv=3`) from `SsdtAud.dsl` `VendorData`**: Leaving `GPIO 66`/`67` (`SDW0_CLK`/`SDW0_D0`) at reset default `drv=0 (2 mA)` causes continuous SoundWire parity/bus-clash errors and zero peripheral attachment. Patch `0018` parses `VendorData { 0x04, 0x08 }` to program `8 mA` (`drv=3`) and restores both pad config and AMP LDO GPIOs (`0x4A`/`0x2F`) on `mtk_sdw_resume()`.
10. **Hybrid Sleep & S4 on GB20B hit `gpuResumeFromHibernate_IMPL()`**: Routing `NV_PM_ACTION_HIBERNATE` through `NV_PM_ACTION_STANDBY` on GB20B (Patch `0017`) bypasses `gpuResumeFromHibernate_IMPL()`'s missing `_gpuPollCFGAndCheckD3Hot()` and warm CBC SR scrub hang — making **Hybrid Sleep (`disk=suspend`) work 100% with `nvidia-drm` (`Disp.A = On`)**.
11. **Upstream `arm-smmu-v3` has no S4 `.restore_noirq` callback and PCIe ATS keeps stale endpoint ATC entries**: Without Patch `0020`, `swsusp_arch_resume()` leaves SMMUv3 hardware `CMDQ`/`EVTQ` `PROD`/`CONS` desynchronized from restored RAM and leaves stale translations in endpoint ATCs (unless `PCI_ATS_CTRL_ENABLE` is toggled `1 -> 0 -> 1`).
12. **S4 hibernation requires skipping non-USB4/xHCI SCMI transitions**: During S4 hibernation on N1X, SSPM SCMI device suspend/resume calls must be skipped for every ACPI device except the 14 USB4/xHCI/tunneled-PCIe paths (`\_SB.UBF0..3`, `\_SB.USB0..5`, `\_SB.PCI[B-E].RP0`). Patch `0019` enforces this allowlist in `power_wrap.c` (while keeping full SCMI for Hybrid Sleep `s2idle`).
13. **Upstream `irq-gic-v3` & `irq-gic-v3-its` lack syscore S4 restore**: After `swsusp_arch_resume()`, GICv3 distributor/redistributor LPI tables and GICv4.1 ITS command queues/device tables still point to the boot kernel's physical addresses, silencing all PCI MSI-X interrupts (causing `swapoff /swapfile` NVMe I/O deadlocks!). Patch `0021` restores GICv3 + ITS via syscore ops.
14. **MT8901 `xhci-mtk-v2` leaves USB3 IPPC in `ip-sleep` across S4**: Without calling `usb3_ippc_exit_lps()` before xHCI thaw/restore (Patch `0022`), all four `NVDA8000:00..04` host controllers hit `xHCI wait clocks timeout` (`-110`) and abort S4 image loading (`-108`).
15. **ARM64 `kernel/power/snapshot.c` only flushes executable pages to PoC**: Upstream ARM64 hibernation skips `dcache_clean_inval_poc()` on non-executable data pages, leaving restored kernel/driver DMA buffers dirty in CPU caches while non-coherent DMA engines and GSP-RM RISC-V read stale DRAM. Patch `0023` flushes all restored pages to PoC.
16. **Blackwell Zero-FB `GB20B` `GspRmFmc` only implements `bootMode = 0` and `bootMode = 3` (never `bootMode = 1`)**: In `open-gpu-kernel-modules`, `GB20B` sets `bGpuArchIsZeroFb = 1` and `PDB_PROP_GPU_SC7_SUPPORTED = 0`; attempting `bootMode = 1` (`SR_SUSPEND` / `SR_RESUME`) times out in `kgspBootstrap_GH100` (`0x65`), and across real cold-boot S4 Surface UEFI cold-resets `GB20B` and re-carves WPR2 fresh in DRAM. Patch `0017` handles cold S4 cleanly via `nv_gb20b_cold_s4_park()` (`nvidia_modeset_remove` + `RmShutdownAdapter` pre-snapshot) and `nv_gb20b_cold_s4_unpark()` (PCI Vendor-Specific Cap `[9c]` `0xa0 = 0x80100000` restore + `nvidia_modeset_probe` cold `bootMode = 0` GSP bootstrap post-restore).
