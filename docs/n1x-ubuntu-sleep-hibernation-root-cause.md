# Root-Cause Analysis: Ubuntu N1X Sleep (`s2idle` / S2 / `deep`) & Hibernation (S4) Problems

This document compiles a source-code-level root-cause analysis of the sleep, suspend-to-idle (`s2idle` / S0ix), `deep` (PSCI `SYSTEM_SUSPEND`), and hibernation (S4) failures reported on **Ubuntu 26.04 (`resolute`)** and community Linux builds for **NVIDIA RTX Spark N1X** laptops — cross-checked directly against this machine's **Surface Laptop Ultra (`Surface_Laptop_Ultra_2115`)** ACPI tables (`hardware/acpi/`).

---

## 1. Source Code Repositories Inspected (Saved Locally)

All upstream, Canonical, NVIDIA, and community source code inspected for this analysis is saved locally outside this repo under `~/github/n1x-ubuntu-src/`:

| Local Path (`~/github/n1x-ubuntu-src/...`) | Upstream Source | Contents Audited |
| --- | --- | --- |
| `nv-kernels-bos/` | `NVIDIA/NV-Kernels` (`26.04_linux-nvidia-bos` `bca97c9300`, `26.04_linux-nvidia-7.3-next`) | Ubuntu 26.04 `linux-nvidia-bos` commit history + C sources (`power_wrap.c`, `sspm_ci.c`, `pci-mtk-pwrap.c`, `processor_idle.c`, `sbsa_gwdt.c`, `pinctrl-mt8901.c`, `mtk-eint.c`, `nvme/host/pci.c`) |
| `canonical-ppa/` | Canonical `ppa:canonical-nvidia/rtx-spark` (`resolute`) | `dgx-desktop-defaults` (`1.3ubuntu~26.04.2~rtxspark2`, which builds `hwe-rtx-spark-meta`, `dgx-desktop-power-knobs`, `dgx-desktop-pcie-aspm-supersave`, `dgx-desktop-no-systemd-suspend`) & `power-profiles-daemon` (`0.30-2ubuntu0.1~rtxspark1`) |
| `open-gpu-kernel-modules/` | `NVIDIA/open-gpu-kernel-modules` (`main`, `620.73.04`, `620.85.02`) | `src/nvidia/arch/nvalloc/unix/src/dynamic-power.c`, `kernel-open/nvidia/nv.c`, plus issues/PRs `#1577`, `#1458`, `#1669`, `#1343`, `#1412`, `#1464`, `#1579`, `#1226`, `#1640`, `#1521` |
| `omarchy-n1x/` | `omacom/omarchy-pkgs` (`pkgbuilds/linux-omarchy-aarch64`) | Full N1X patch queue (`1000`–`1119`, `nvidia-0003`–`0011`), `README.md`, `UPGRADING-7.3.md` |
| `asus-proart-p16-rtx-spark-linux/` & `proart-p16-linux/` & `awesome-rtx-spark/` | Community N1X Ubuntu/Linux enablement repos | Field measurements, sleep/audio/battery/poweroff debugging notes (`docs/technical-notes.md`, `docs/linux.md`) |

---

## 2. Executive Summary: Why There Isn't Just One Bug

"Sleep/hibernation is broken on Ubuntu N1X" is actually a **stack of ~12 independent bugs** spanning **4 layers**:
1. **NVIDIA GPU Open Kernel Modules (`620.x` / `615.x`)** — refuses suspend on `GB20B` (`0x56`), deadlocks on hibernate power-off (`nv_pci_shutdown`), breaks initramfs hibernation restore (`PM_RESTORE_PREPARE`), miscounts `suspend_count` on thaw/hybrid-sleep, and triggers early D3 / carveout faults on Surface Laptop Ultra.
2. **Ubuntu `26.04_linux-nvidia-bos` Kernel (`NV-Kernels`)** — still missing several critical N1X `s2idle` fixes (still defaults to broken `deep`/PSCI instead of `s2idle`, lacks the DRIPS `_LPI` wake-latency fix, lacks the Surface Laptop Ultra / ProArt P16 `NVME_QUIRK_SIMPLE_SUSPEND` fix, and lacks `_OSI("Windows 2022")` DMI quirks).
3. **Canonical `ppa:canonical-nvidia/rtx-spark` Packaging (`hwe-rtx-spark-meta`)** — ships `pcie_aspm.policy=powersupersave` (which hangs long `s2idle` resumes on N1X laptops!), relies on fragile `system-sleep` scripts for CPPC/BT wakeup loss, and had to bind-mount `cpu0/online` read-only because offlining CPU0 crashes/breaks the platform.
4. **N1X / MT8901 SoC & OEM Firmware Quirks** — MediaTek SBSA watchdog ignores `WCS.EN = 0`, firmware hides `\_SB.SSPM` under `_OSI("Windows 2022")`, `_LPI` hides Standby-DRIPS unless `PEPD.ELST(1)` is called, Surface Laptop Ultra sets `StorageD3Enable = 0` on NVMe, USB4 host routers cannot be powered back on by SSPM, and audio power domains lose boot-time state across long sleeps.

---

## 3. Root Causes: S2 / `deep` / `s2idle` Sleep Failures

### Root Cause 1 — ARM64 Defaults to Broken `deep` (PSCI `SYSTEM_SUSPEND`) Instead of `s2idle`
- **Mechanism**: The N1X ACPI FADT (`hardware/acpi/FACP_OVMFEDK2_02.bin` on this Surface Laptop Ultra has `Flags = 0x00301020`, setting both `HW_REDUCED_ACPI` and `ACPI_FADT_LOW_POWER_S0`) declares Modern Standby (`s2idle`). However, N1X firmware **also advertises PSCI `SYSTEM_SUSPEND`**, so ARM64 Linux defaults `/sys/power/mem_sleep` to `[deep]` (unlike x86, ARM64 did not switch the default to `s2idle` on `LOW_POWER_S0`).
- **Symptom**: `systemctl suspend` invokes PSCI `SYSTEM_SUSPEND`, which immediately returns on ProArt P14, hangs permanently on ProArt P16, or wedges HDMI audio on Dell XPS 16.
- **Status in Ubuntu `26.04_linux-nvidia-bos`**: `drivers/soc/mediatek/power_wrap/power_wrap.c` **still lacks** the `pwrap_default_s2idle()` fix (`1113-power_wrap-use-suspend-to-idle-by-default-on-MT8901.patch`), so Ubuntu boots with `[deep]` unless the user sets `mem_sleep_default=s2idle`.

### Root Cause 2 — NVIDIA `620.73.04` Flags GB20B (N1X iGPU) as PM-Unsupported (`0x56`)
- **Source**: `open-gpu-kernel-modules/src/nvidia/arch/nvalloc/unix/src/dynamic-power.c:3201` (`NVIDIA/open-gpu-kernel-modules#1577`).
- **Mechanism**: In `620.73.04`, `RmInitPowerManagement()` switched to:
  ```c
  nv->is_pm_unsupported = gpuIsPowerManagementUnsupported(pGpu);
  ```
  The generated HAL (`g_gpu_nvoc.c`) inadvertently returned `NV_TRUE` for **GB20B** (`PMC_BOOT_42 = 0x1bba1000`, N1X PCI IDs `10de:2e03`/`2e06`/`2e13`) and GB20C. Consequently, `nv_suspend_devices()` aborts inside the PM notifier before any device suspends:
  ```text
  NVRM: PM suspend notifier failed: 0x56
  systemd-sleep: Failed to put system to sleep. System resumed again: Operation not permitted
  ```
- **Fix**: Exclude GB20B (`!IsGB20B(pGpu)`, `nvidia-0010-allow-suspend-on-gb20b.patch`) or upgrade to **`620.85.02+`** (NVIDIA bug `7182973`).

### Root Cause 3 — `_OSI("Windows 2022")` Hides `\_SB.SSPM` (`NVDA8400`)
- **Mechanism**: Firmware on N1X laptops (verified in our own `DSDT_MSFT_00.aml` — 3 occurrences of `"Windows 2022"` and 9 of `SSPM` — as well as ProArt P14/P16 and Lenovo Pro 9) gates `\_SB.SSPM._STA` on `!_OSI("Windows 2022")`. Because Linux answers true to all Windows `_OSI` strings by default, `SSPM` disappears, SCMI returns `-ENODEV` (`-19`), and `power_wrap` (`NVDA6210`) cannot power-manage I2C, SPI, USB, audio, or sleep states.
- **Fix**: `acpi_osi="!Windows 2022"` (or `acpi_osi=!` on ASUS ProArt) and DMI quirks in `drivers/acpi/osi.c` (`1106`, which enables DMI `_OSI` quirks outside x86).

### Root Cause 4 — MediaTek SBSA Watchdog (`sbsa_gwdt`) Fires Mid-Sleep or ~17 s After Resume
- **Source**: Ubuntu Launchpad `#2169002`; commits `05fc603fc3` & `b3a16b09a9` in `26.04_linux-nvidia-bos` (`drivers/watchdog/sbsa_gwdt.c`).
- **Mechanism**: Hardware measurements on MT8901/N1X revealed three silicon errata in the MediaTek SBSA watchdog:
  1. Compare logic **ignores `WCS.EN = 0`** — once refreshed, a "disabled" watchdog still fires when its period expires.
  2. `WOR` writes are only latched while `WCS.EN = 1` and commit asynchronously on a slow tens-of-kHz clock.
  3. Firmware disables and re-enables the watchdog around WFI/sleep, re-latching stale periods.
  - Worse, in `action=1` mode (which Canonical's `dgx-desktop-sbsa-gwdt-options` explicitly sets in `/usr/lib/modprobe.d/sbsa_gwdt.conf`!), the watchdog core's keepalive `SYS_TIMER` stayed armed and woke the SoC from sleep.
- **Symptom**: Intermittent spurious wakes or **hard system resets ~17 seconds into sleep or shortly after resume**.
- **Fix**: Fixed in Ubuntu `26.04_linux-nvidia-bos` (`05fc603fc3` parks `WOR` to 48-bit max high-half-first while enabled; `b3a16b09a9` stops the core ping worker during suspend in `action=1` mode). Older Ubuntu 7.0 kernels (`< 2022.23`) and unpatched upstream kernels hit this constantly.

### Root Cause 5 — ARM64 ACPI LPI States Never Froze `CLOCK_MONOTONIC` & Never Reached Standby-DRIPS
- **Two distinct bugs in `drivers/acpi/processor_idle.c`**:
  1. **Missing `->enter_s2idle` on LPI states (`1021`)**: Upstream ARM64 ACPI LPI states did not set `->enter_s2idle`, so `s2idle` fell back to plain idle without calling `timekeeping_suspend()`. `CLOCK_MONOTONIC` kept advancing during sleep; on any sleep **> 3 minutes**, `systemd` immediately killed `systemd-logind`, `systemd-journald`, and `boltd` on wake for missed watchdog pings — killing the desktop session and stranding `NetworkManager` offline.
     - *Ubuntu `26.04_linux-nvidia-bos` status*: Added `acpi_idle_lpi_enter_s2idle` at `processor_idle.c:2458` **only when `coordinated == true`** (hierarchical LPI), and needed `29a55d74f9` (LP `#2167301`) to fix an LPI runtime-PM refcount underflow/leak across CPU hotplug that kept parent power domains pinned awake.
  2. **SoC never enters Standby-DRIPS (`1023`)**: Verified directly in our `DSDT_MSFT_00.aml` (`ELST`, `MPEL`, `DRIPS`, `_LPI`): N1X `_LPI` advertises Standby-DRIPS with `min_residency = 0xFFFFFFFF` and exit latency `966 µs` vs. package state `967 µs` until Windows' PEP calls `\_SB.PEPD.ELST(1)` (setting `MPEL`). Linux `s2idle` selects the deepest state by strictly increasing exit latency, so it stops at package-idle and **never enters DRIPS** (leaving DRAM out of self-refresh). Calling `ELST(1)` directly hangs Linux at boot because Linux idle governors enter DRIPS while active devices are running.
     - *Ubuntu `26.04_linux-nvidia-bos` status*: **Still missing** `1023` (`ACPI_N1X_DRIPS_WAKE_LATENCY_US = 6610`).

### Root Cause 6 — The NVMe + PCIe ASPM Triple-Trap (60 ms Wakes, 0.5 s Surface Wakes, and `powersupersave` Resume Hang)
This is the #1 cause of **6–15 W overnight battery drain** and **long-sleep hangs**:
1. **60 ms PCIe Wakes (`1024`)**: N1X UEFI leaves ASPM/L1 substates off on every PCIe link. With NVMe in D3hot but PCI-PM L1.2 off, `CLKREQ#` stays asserted and the SoC PM wakes every ~60 ms (burning 6–15 W instead of ~0.77 W).
2. **0.5 s DRIPS Wake Storm on Surface Laptop Ultra & ProArt P16 (`1119`)**: Verified in our own `DSDT_MSFT_00.aml` / `SSDT_SsdtSurf_05.aml` — **`\_SB.PCI2.RP0.NVME` has `StorageD3Enable = 0`!** When Linux `nvme_suspend()` leaves the SSD in host-managed APST (default in `s2idle` once `pm_suspend_via_firmware()` became false in 7.3.6), the SoC PM wakes every **0.503 s** (`wake reason bit 29`, 32 wakes in 20 s, **no Linux IRQ**), burning **11–14 W asleep** instead of `< 2 W`.
   - **Fix**: `1119` sets `NVME_QUIRK_SIMPLE_SUSPEND` for `"Microsoft Surface Laptop Ultra"` and `"ProArt P16"` so the NVMe drive shuts down cleanly during `s2idle`. **Missing from Ubuntu `26.04_linux-nvidia-bos`!**
3. **Canonical's `pcie_aspm.policy=powersupersave` Hangs Long Sleeps**: `hwe-rtx-spark-meta` installs `dgx-desktop-pcie-aspm-supersave` (`/etc/default/grub.d/enable-pcie-aspm-supersave.cfg`), forcing global `pcie_aspm.policy=powersupersave`. On N1X laptops, this causes `nvme` to stay in D0 + APST + L1.2 across suspend and **hangs resume on any `s2idle` sleep longer than a few minutes** (leaving only `PM: suspend entry` in the journal).

### Root Cause 7 — Missing ARM64 LPS0 `_DSM` Notifications & EINT / USB Wake-Mask Bugs
- **Missing LPS0 `_DSM` on ARM64**: Both our `DSDT_MSFT_00.aml` and `SSDT_SsdtSurf_05.aml` expose platform-agnostic LPS0 UUID `11e00d56-ce64-47ce-837b-1f898f9aa461`. Because Linux only evaluates LPS0 `_DSM` in `drivers/acpi/x86/s2idle.c`, ARM64 never sent Display-Off / Standby-Entry / Sleep-Entry notifications to the EC.
  - **Symptoms**: Lid-open fails to wake the laptop (LP `#2171427`), fans keep spinning at ~11 W during sleep, or EC fires an immediate wake event 3 seconds into sleep (`omacom/omarchy#18755`).
  - **Status**: Fixed in Ubuntu `26.04_linux-nvidia-bos` (`10e489d244` on 2026-11-13) and `1111-power_wrap-send-the-LPS0-notifications-on-MT8901.patch`.
- **MT8901 EINT & xHCI Wake-Mask Bugs**: Fixed late in Ubuntu `26.04_linux-nvidia-bos` (`a9aca83a90`, LP `#2170130` — MT8901 EINT has a separate hardware event mask not cleared by `irq_set_wake()` and lost across sleep; `71f756a26b` — `xhci-plat` ignored ACPI `GpioInt` wake IRQs, breaking USB keyboard/mouse wake).

### Root Cause 8 — Peripheral Resume Breakage & Firmware State Loss
- **USB4 / Thunderbolt (`NVDA8100`, `1080`/`1081`/`1085`)**: SSPM cannot power a host router back on after power-down, so standard `thunderbolt` router sleep leaves all docked devices/monitors dead on resume (`timeout writing config space 2 to 0x1`) until double-unplugging.
- **PCI Power Wrap Races (`024550ca5a`, LP `#2167887`)**: `pci-mtk-pwrap.c` gated whole PCI host segments while PME IRQs or runtime PM were active, causing fatal config-space/BAR faults on resume.
- **Audio Domain Loss Across Long Sleeps**: After > a few minutes in `s2idle`, the SoC audio power domain loses firmware boot-time state; mics stop producing data and speakers crackle until reboot (`proart-p16-linux` open issue; `1034`/`1035` address SoundWire interrupt-gate & `rt1320` regcache sync).
- **CPPC & Bluetooth Wakeup Reset Across Sleep**: Firmware resets CPPC `auto_select` / EPP (`energy_performance_preference_val`) and USB BT `power/wakeup` on resume — proven directly by Canonical's `dgx-desktop-power-knobs` `system-sleep` hooks and `power-profiles-daemon` `PrepareForSleep` patch in `ppa:canonical-nvidia/rtx-spark`.
- **Surface Laptop Ultra Specific GPU Bugs (`#1458`, `#1669`)**:
  - `#1458`: Surface Laptop Ultra UEFI omits the GPU carveout (`0x200000000-0x2ffffffff`, `0xa1600000-0xb7ffffff`) from the EFI memory map, causing `vmap()` WARN → LUT allocation failure → NULL deref oops in `nvSetupOutputLUT5` → machine reset (needs `n1x-carveout-memmap` `ZONE_DEVICE` memmap before `nvidia-drm` loads).
  - `#1669`: Early GPU runtime D3 on Surface Laptop Ultra (`10de:2e03`, `1414:0109`) triggers two SMMU translation faults writing `0x6850040` before MSI-X setup.

---

## 4. Root Causes: Hibernation (S4) Failures

Hibernation on Ubuntu N1X fails even when `s2idle` is patched, due to **four bugs in `NVIDIA/open-gpu-kernel-modules`** compounded by **four ARM64/N1X platform constraints**:

### A. Four Open Bugs in `NVIDIA/open-gpu-kernel-modules` (`kernel-open/nvidia/nv.c`)
Verified directly in our cloned `open-gpu-kernel-modules/kernel-open/nvidia/nv.c`:

1. **Hibernate Never Powers Off — Deadlock in `nv_pci_shutdown()` (`#1579`, PR `#1412`)**:
   - `nvidia-hibernate.service` writes `hibernate` to `/proc/driver/nvidia/suspend` → `nv_set_system_power_state()` takes `nv_system_pm_lock` for write and sets `NV_FLAG_SUSPENDED` (`nv.c:4877`).
   - Kernel freezes devices, snapshots RAM, and calls `nv_pmops_thaw()` (`nv.c:5259`), which is an **empty no-op**, so the GPU remains `NV_FLAG_SUSPENDED` and `nv_system_pm_lock` stays write-held while the image writes to swap.
   - Then `kernel_power_off()` → `device_shutdown()` → `nv_pci_shutdown()` attempts a full `nvidia_modeset_remove()` teardown against the already-suspended GPU with the PM lock still write-held → **hangs forever at `[nvidia-drm] Unloading driver`!**
2. **Resume From Hibernation Fails 100% When `nvidia` Is in Initramfs (`#1343`)**:
   - Ubuntu packages `nvidia` in the initramfs for early KMS. When the boot kernel loads the hibernation image and prepares to jump to it, `nv_pm_notifier` **does not handle `PM_RESTORE_PREPARE`**, causing `nv_pmops_freeze()` to fail with `-EIO` right after the image is read back from disk.
3. **Hybrid Sleep (`suspend` + `hibernate`) Leaves GPU Stuck Suspended / Oopses (`#1464`, `#1640`)**:
   - Because `nv_pmops_freeze()` increments `nvl->suspend_count` (`nv.c:4857`) while `nv_pmops_thaw()` (`nv.c:5259`) and `nv_pmops_poweroff()` (`nv.c:5276`) are empty no-ops, `suspend_count` becomes unbalanced whenever the kernel continues running after `thaw` (hybrid sleep, failed `swsusp_write`, restore rollback). The subsequent resume only decrements `suspend_count` without resuming the GPU, causing a dead display or an oops in `nvEvoIsChannelMethodPendingC3`.
4. **Hibernate Entry Oops & `620.73.04` `0x56` Refusal (`#1226`, `#1577`)**:
   - `620.73.04` blocks hibernate outright with `0x56` (`is_pm_unsupported` on `GB20B`); additionally `#1226` hits a NULL page fault in `nvEvoDisableVblankSemControl` on hibernate entry.

### B. Four ARM64 / N1X Platform Hibernation Constraints
5. **CPU0 Offline Hazard (`nvidia-spark-power-knobs-cpu0-online.sh`)**:
   - Canonical's own `hwe-rtx-spark-meta` ships a udev rule + script that **bind-mounts `/sys/devices/system/cpu/cpu0/online` read-only** (`"Protect CPU0 before an OS policy can enter its unsafe offline path"`). Hibernation snapshot/restore relies heavily on CPU hotplug (`freeze_secondary_cpus`), and any teardown/restore sequence touching CPU0 or LPI hotplug states (`29a55d74f9`) is fragile.
6. **PSCI `SYSTEM_OFF` vs. UEFI `ResetSystem(EfiResetShutdown)`**:
   - On N1X laptops (verified on ProArt P16), ARM64 Linux's default PSCI `SYSTEM_OFF` makes the EC hard-cut the battery and reset the RTC to `2000-01-01` (requiring a charger to boot again). Calling UEFI `ResetSystem(EfiResetShutdown)` avoids this — so `HibernateMode=shutdown` fails cleanly on battery unless shutdown goes through UEFI `ResetSystem`.
7. **Unified Memory (64–128 GB) + `PreserveVideoMemoryAllocations=1` Swap Pressure**:
   - GPU memory is unified system RAM; preserving active GPU allocations to `/var/tmp` or swap during `PM_HIBERNATION_PREPARE` requires massive free swap/RAM headroom and easily hits `ENOMEM` during `swsusp` preallocation.
8. **Ubuntu Secure Boot Lockdown + Cold-Boot Hardware Restore**:
   - Ubuntu's kernel disables hibernation under UEFI Secure Boot (`efi-secure-boot-lockdown`). Even with Secure Boot disabled, N1X's out-of-tree `power_wrap` / `sspm_ci` / `pci-mtk-pwrap` / `mt8901` SoundWire drivers were engineered for `s2idle` rather than cold-boot S4 restore of SSPM, SMMUv3, and GSP state.

---

## 5. Summary Checklist for Our Custom Surface Laptop Ultra + N1X Linux Driver Stack

If we build a custom Linux kernel + driver stack for **Surface Laptop Ultra (`Surface_Laptop_Ultra_2115`)**, here is the exact set of fixes required for rock-solid sleep and hibernation:

| Layer | Required Fix |
| --- | --- |
| **Kernel Boot / ACPI** | Set `mem_sleep_default=s2idle` (or patch `power_wrap` `1113`), `acpi_osi="!Windows 2022"` (or DMI quirk `1106`), **do NOT** use `pcie_aspm.policy=powersupersave` (use targeted NVMe L1.2 quirk `1024` + Surface `NVME_QUIRK_SIMPLE_SUSPEND` `1119`), disable Secure Boot if testing S4. |
| **ACPI Idle / Power Wrap** | Include `1021` (LPI `->enter_s2idle`), `1023` (N1X DRIPS `6610 µs` wake latency), `29a55d74f9` (LPI hotplug refcount), `10e489d244` / `1111` (ARM64 LPS0 `_DSM` `11e00d56...`), `024550ca5a` (hardened PCI power wrap). |
| **Watchdog / Wakeups / Buses** | Include `05fc603fc3` + `b3a16b09a9` (MediaTek `sbsa_gwdt` parking + ping-worker stop), `a9aca83a90` (MT8901 EINT wake mask), `71f756a26b` (`xhci-plat` `GpioInt` wake), `1080`/`1081`/`1085` (USB4 routers awake in sleep), and Surface `MSHW0084` `surface_aggregator` over `NVDA0240` (`COM3`). |
| **NVIDIA Open GPU Driver** | Use **`620.85.02+`** (fixes `#1577` `0x56`), add Surface Laptop Ultra carveout memmap (`#1458`) + avoid early runtime D3 (`#1669`), and apply PRs **`#1412`** (`nv_pci_shutdown` hibernate deadlock), **`#1464`** (`suspend_count` balance on thaw/poweroff), and a **`PM_RESTORE_PREPARE`** handler (`#1343`) for hibernation. |
| **Userspace Power Knobs** | Keep CPU0 online (`nvidia-spark-power-knobs-cpu0-online.sh`), reapply CPPC `auto_select`/EPP & BT wakeup on `post` sleep, and enable `nvidia-suspend`/`resume`/`hibernate` services with `NVreg_PreserveVideoMemoryAllocations=1`. |

---

## 6. Real-Hardware Verification on Surface Laptop Ultra (Boots #6–#25) & Complete S4 Hibernation Solution

Direct hardware testing on our **Microsoft Surface Laptop Ultra (`2115`, `7.0.14-slu-n1x` + patched `nvidia-open 620.73.04`)** uncovered and resolved the complete stack of kernel, platform, and GPU driver bugs required for 100% working `s2idle`, Hybrid Sleep, and cold-boot S4 Hibernation:

1. **Deep Standby-DRIPS `s2idle` Works Without `PEPD.ELST(1)` (Boots #7 & #9)**:
   - Mapping SPM SYSRAM (`0x0012F000`: `DRIPS` residency at `+0x1A0`, entry count at `+0x1A8`, abort reasons at `+0x470/+0x474`) proved that Patch `0001` (`+6610 µs` `_LPI` exit latency) alone enters genuine hardware Standby-DRIPS: **32.142951 s hardware DRIPS during a 35 s wall sleep (`+1` single entry, `abort=0x0/0x0`)**, cleanly surviving past the 17 s `sbsa_gwdt` watchdog window.
   - Calling `pm_report_hw_sleep_time()` / `pm_report_max_hw_sleep()` from `power_wrap_lps0.c` (Patch `0019`) surfaces this residency natively in `/sys/power/suspend_stats/{last,max,total}_hw_sleep`.
   - Open-lid spacebar (`MSHW0794:00`), lid-reopen (`PNP0C0D:00`), and power-button (`MSHW0040:00`) wakes all restore `nvidia-smi` (`Disp.A = On`), SoundWire 3/3 codecs (`mtk_sdw_resume()` re-applying 8 mA `PinFunction` + AMP LDOs), and CPPC cleanly.
2. **Hybrid Sleep (`disk=suspend`) & In-Place `disk=test_resume` (Boots #10 & #24–#25)**:
   - Routing warm-DRAM GB20B transitions (`s2idle`, `disk=suspend`, `disk=test_resume`) through `NV_PM_ACTION_STANDBY` (`bootMode = 3 / SR_WITH_WPR_IN_SYSMEM`) with ARM64 PoC cache flushes (`dcache_clean_inval_poc`, Patch `0017`) bypasses `gpuResumeFromHibernate_IMPL()`'s warm `gpuRequiresCbcSrScrub_GB20B()` stall and restores `nvidia-drm` (`Disp.A = On`, `3270×2180`) cleanly.
3. **Four Upstream ARM64 / MT8901 Kernel Bugs Blocking Real S4 Restore (Boots #11–#23 — Patches `0020`–`0023`)**:
   - **SMMUv3 & PCIe ATS (`0020`)**: Upstream `arm-smmu-v3` lacked `.restore_noirq` (leaving `CMDQ`/`EVTQ` `PROD`/`CONS` desynchronized from restored RAM), and `pci_restore_ats_state()` re-asserted `PCI_ATS_CTRL_ENABLE` without toggling `1 -> 0 -> 1` to flush stale endpoint ATC translations.
   - **GICv3 & GICv4.1 ITS (`0021`)**: Upstream `irq-gic-v3` and `irq-gic-v3-its` had no syscore S4 restore callbacks, leaving LPI `PENDBASE`/`PROPBASE` and ITS `CBASER`/`BASER` tables pointing at the boot kernel's discarded memory and silencing all NVMe/GPU/Wi-Fi PCI MSI-X interrupts (the true root cause of `Deactivating swap /swapfile` hangs!).
   - **MT8901 `xhci-mtk-v2` IPPC `ip-sleep` (`0022`)**: Without exiting IPPC low-power sleep (`usb3_ippc_exit_lps`) before xHCI thaw/restore, all four `NVDA8000:00..04` controllers hit `xHCI wait clocks timeout` (`-110`) and aborted hibernation image load (`-108`).
   - **ARM64 Snapshot PoC Cache Maintenance (`0023`)**: Upstream `kernel/power/snapshot.c` only cleaned executable pages to PoC on ARM64, leaving restored data/DMA pages dirty in CPU caches while non-coherent DMA engines and GSP-RM RISC-V read stale DRAM.
4. **S4 Hibernation SSPM SCMI Device Allowlist (`0019`)**:
   - Unlike Modern Standby (`s2idle`) and Hybrid Sleep (`disk=suspend`), during real S4 hibernation SSPM SCMI device suspend/resume calls must be restricted to the 14 USB4/xHCI/tunneled-PCIe ACPI paths (`\_SB.UBF0..3`, `\_SB.USB0..5`, `\_SB.PCI[B-E].RP0`). Patch `0019` enforces this allowlist in `power_wrap.c` during S4 transitions while preserving full SCMI management during `s2idle`.
5. **Cold-Boot S4 Blackwell Zero-FB `GB20B` GSP-RM Architecture (`0017`, Verified Boot #25)**:
   - Across a real cold-boot S4 hibernate (`disk=reboot` / `disk=shutdown`), Surface UEFI cold-resets `GB20B` and re-carves WPR2 fresh in DRAM, wiping any pre-hibernate WPR2 GSP heap. In `open-gpu-kernel-modules`, `GB20B` is a Zero-FB architecture (`bGpuArchIsZeroFb = 1`, `PDB_PROP_GPU_SC7_SUPPORTED = 0`) whose `GspRmFmc` firmware implements **only `bootMode = 0` (cold WPR2 bootstrap) and `bootMode = 3` (`SR_WITH_WPR_IN_SYSMEM`)**, not `bootMode = 1` (`SR_SUSPEND` / `SR_RESUME`, which times out in `kgspBootstrap_GH100` with `status = 0x65, fmcErr = 0x0, nonZeroMeta = 0`).
   - Patch `0017` implements `nv_gb20b_cold_s4_park()` (during `PM_HIBERNATION_PREPARE`, calling `nvidia_modeset_remove` + `RmShutdownAdapter`, clearing stale `msix_entries`, and saving PCI Vendor-Specific Cap `[9c]` `0xa0..0xac` with `0xa0 = 0x80100000`) and `nv_gb20b_cold_s4_unpark()` (during `.restore()` + `PM_POST_HIBERNATION`, restoring Cap `[9c]` `0xa0 = 0x80100000` and calling `nvidia_modeset_probe` to allocate fresh MSI-X vectors on the restored GICv4.1 ITS, cold-bootstrap GSP-RM via `bootMode = 0` on UEFI's fresh WPR2, and re-register `card0`/`fb0`).
   - **Boot #25 Hardware Result (`20261213-141722`)**: Both `STAGE_3A_RESULT=PASS (S4_RC=0, SWAPOFF_RC=0)` and `STAGE_3B_RESULT=PASS (REAL_S4_RC=0, SWAPOFF_REAL_RC=0, NV3B_RC=0, EDP=connected)` succeeded hands-free across Surface UEFI → GRUB → `initramfs` `resume=`, with `nvidia-smi` reporting `38 °C / P0 / 2 W / Disp.A = On`, `card0-eDP-1 = connected/enabled` (`3270×2180`), SoundWire `3/3 Attached`, NVMe `swapoff = 0`, and `0` critical/oops/SMMU-fault lines.
