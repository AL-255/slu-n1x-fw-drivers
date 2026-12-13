#!/usr/bin/env bash
# Surface Laptop Ultra (2115) + NVIDIA N1X Linux Automated Bring-Up Test Suite
# Captures full kernel/hardware/power/SAM/audio/GPU/s2idle/S4 logs to BOTH:
#   1) /var/log/slu-n1x-test/<RUN_ID>/  (on ext4 rootfs)
#   2) /boot/efi/slu-n1x-logs/<RUN_ID>/ (on FAT32 ESP, directly readable in Windows!)
set -u

RUN_ID="$(date -u +%Y%m%d-%H%M%S)"
EXT4_OUT="/var/log/slu-n1x-test/${RUN_ID}"
ESP_MOUNT="/boot/efi"
ESP_OUT="${ESP_MOUNT}/slu-n1x-logs/${RUN_ID}"
CONF_FILE="/etc/slu-n1x-autotest.conf"
S4_PENDING_SENTINEL="/var/lib/slu-s4-real-pending"

# Defaults (override in /etc/slu-n1x-autotest.conf)
SETTLE_SEC=8
RUN_S4_NO_NVIDIA=0
RUN_LOAD_NVIDIA=1
RUN_HYBRID_SLEEP_TEST=0
RUN_S4_TEST_RESUME=1
RUN_S4_REAL_REBOOT=1
AUTO_REBOOT=1
AUTO_REBOOT_DELAY_SEC=8

[ -f "$CONF_FILE" ] && source "$CONF_FILE"

mkdir -p "$EXT4_OUT"

# Enable unlimited ELF core dumps straight into $EXT4_OUT + kernel PM/hang diagnostics
ulimit -c unlimited 2>/dev/null || true
echo "${EXT4_OUT}/core-%e-%p-%s-%t.dump" > /proc/sys/kernel/core_pattern 2>/dev/null || true
echo 1 > /proc/sys/kernel/core_uses_pid 2>/dev/null || true
echo 1 > /proc/sys/kernel/sysrq 2>/dev/null || true
echo 25 > /proc/sys/kernel/hung_task_timeout_secs 2>/dev/null || true
echo 20 > /proc/sys/kernel/hung_task_warnings 2>/dev/null || true
echo 1 > /sys/power/pm_print_times 2>/dev/null || true

LIVE_KMSG_PID=""
WATCHDOG_PID=""

sync_out_dir() {
    python3 - "$EXT4_OUT" <<'PYEOF' 2>/dev/null || sync
import os
import sys

d = sys.argv[1]
if os.path.isdir(d):
    for name in os.listdir(d):
        p = os.path.join(d, name)
        if os.path.isfile(p):
            try:
                fd = os.open(p, os.O_RDONLY)
                os.fsync(fd)
                os.close(fd)
            except Exception:
                pass
    try:
        dfd = os.open(d, os.O_RDONLY)
        os.fsync(dfd)
        os.close(dfd)
    except Exception:
        pass
PYEOF
}

start_live_kmsg_logger() {
    python3 - "$EXT4_OUT/LIVE-dmesg-stream.log" "$EXT4_OUT" <<'PYEOF' >/dev/null 2>&1 &
import os
import select
import sys
import time

out_path = sys.argv[1]
out_dir = sys.argv[2]

kfd = os.open("/dev/kmsg", os.O_RDONLY | os.O_NONBLOCK)
ofd = os.open(out_path, os.O_CREAT | os.O_WRONLY | os.O_APPEND, 0o644)
dfd = os.open(out_dir, os.O_RDONLY)
os.fsync(dfd)

last_sync = time.monotonic()
dirty = False

while True:
    r, _, _ = select.select([kfd], [], [], 0.5)
    if r:
        while True:
            try:
                chunk = os.read(kfd, 8192)
                if not chunk:
                    break
                os.write(ofd, chunk)
                dirty = True
            except BlockingIOError:
                break
            except OSError:
                break
    now = time.monotonic()
    if dirty and (now - last_sync >= 0.5):
        try:
            os.fsync(ofd)
            os.fsync(dfd)
        except OSError:
            pass
        dirty = False
        last_sync = now
PYEOF
    LIVE_KMSG_PID=$!
}

cleanup_daemons() {
    [ -n "${WATCHDOG_PID}" ] && kill "${WATCHDOG_PID}" 2>/dev/null || true
    [ -n "${LIVE_KMSG_PID}" ] && kill "${LIVE_KMSG_PID}" 2>/dev/null || true
    sync_out_dir
}
trap cleanup_daemons EXIT
start_live_kmsg_logger

say() {
    echo "[slu-n1x-autotest] $*" | tee -a "$EXT4_OUT/00-progress.log" > /dev/tty1 2>/dev/null || \
    echo "[slu-n1x-autotest] $*" | tee -a "$EXT4_OUT/00-progress.log"
    sync_out_dir
}

write_efi_s4_breadcrumb() {
    local stage="$1"
    grep -q ' /sys/firmware/efi/efivars efivarfs ' /proc/mounts 2>/dev/null || \
        mount -t efivarfs efivarfs /sys/firmware/efi/efivars 2>/dev/null || true
    python3 - "$stage" "${RUN_ID}" "$EXT4_OUT/efivar-breadcrumb.log" <<'PYEOF' 2>/dev/null || true
import os
import subprocess
import sys

stage = sys.argv[1]
run_id = sys.argv[2]
log_p = sys.argv[3]
efivar = "/sys/firmware/efi/efivars/SluS4Diag-cfd19031-9937-4c72-9871-9072d83a9660"
if not os.path.isdir("/sys/firmware/efi/efivars"):
    raise SystemExit(0)

edp = "?"
try:
    with open("/sys/class/drm/card0-eDP-1/enabled") as f:
        edp = f.read().strip()
except Exception:
    pass

nvsmi = ""
try:
    nvsmi = subprocess.run(["nvidia-smi", "-L"], capture_output=True, text=True, timeout=4).stdout.strip()
except Exception:
    nvsmi = "err/timeout"

dmesg_tail = ""
try:
    dm = subprocess.run(["dmesg"], capture_output=True, text=True, timeout=2).stdout.splitlines()
    dmesg_tail = "\n".join(dm[-35:])
except Exception:
    pass

payload = f"RUN={run_id} STAGE={stage} eDP={edp}\nNVSMI={nvsmi}\n---DMESG---\n{dmesg_tail}\n"
raw = b"\x07\x00\x00\x00" + payload.encode("utf-8", "replace")[-3200:]
try:
    if os.path.exists(efivar):
        subprocess.run(["chattr", "-i", efivar], capture_output=True)
        try:
            os.unlink(efivar)
        except Exception:
            pass
    with open(efivar, "wb") as f:
        f.write(raw)
    with open(log_p, "a") as lf:
        lf.write(f"OK stage={stage} bytes={len(raw)}\n")
except Exception as exc:
    with open(log_p, "a") as lf:
        lf.write(f"ERR stage={stage}: {exc}\n")
PYEOF
}

mount_esp() {
    mkdir -p "$ESP_MOUNT"
    if mountpoint -q "$ESP_MOUNT"; then
        return 0
    fi
    local esp_dev="/dev/nvme0n1p1"
    if [ ! -b "$esp_dev" ]; then
        esp_dev="$(blkid -t TYPE=vfat -o device 2>/dev/null | head -n 1)"
    fi
    [ -n "$esp_dev" ] && mount -t vfat -o rw,umask=0022 "$esp_dev" "$ESP_MOUNT" 2>/dev/null
}

mirror_to_esp() {
    local already_mounted=0
    if mountpoint -q "$ESP_MOUNT"; then
        already_mounted=1
    fi
    if mount_esp; then
        mkdir -p "$ESP_OUT"
        cp -rf "$EXT4_OUT/"* "$ESP_OUT/" 2>/dev/null || true
        [ -f "$EXT4_OUT/SUMMARY.md" ] && cp -f "$EXT4_OUT/SUMMARY.md" "${ESP_MOUNT}/slu-n1x-logs/LATEST-SUMMARY.md" 2>/dev/null || true
        sync
        if [ "$already_mounted" = "0" ]; then
            umount "$ESP_MOUNT" 2>/dev/null || true
        fi
        return 0
    fi
    return 1
}

update_grub_s4_cmdline() {
    local root_uuid="$1"
    local swap_offset="$2"
    local grub_timeout="$3"
    if ! mount_esp; then
        return 1
    fi
    local grub_cfg="${ESP_MOUNT}/EFI/slu-n1x/grub.cfg"
    if [ ! -f "$grub_cfg" ]; then
        umount "$ESP_MOUNT" 2>/dev/null || true
        return 1
    fi
    python3 - "$grub_cfg" "$root_uuid" "$swap_offset" "$grub_timeout" <<'PYEOF'
import re
import sys
from pathlib import Path

cfg_path = Path(sys.argv[1])
root_uuid = sys.argv[2]
swap_offset = sys.argv[3]
timeout_val = sys.argv[4]

lines = cfg_path.read_text().splitlines()
out = []
for line in lines:
    if line.strip().startswith("set timeout="):
        out.append(f"set timeout={timeout_val}")
    elif "/EFI/slu-n1x/vmlinuz" in line and "root=UUID=" in line:
        line = re.sub(r"\s+resume=\S+", "", line)
        line = re.sub(r"\s+resume_offset=\S+", "", line)
        if root_uuid and swap_offset:
            line = f"{line} resume=UUID={root_uuid} resume_offset={swap_offset}"
        out.append(line)
    else:
        out.append(line)
cfg_path.write_text("\n".join(out) + "\n")
PYEOF
    local py_rc=$?
    sync
    umount "$ESP_MOUNT" 2>/dev/null || true
    return $py_rc
}

# ---------------------------------------------------------------------------
# 0. Anti-Boot-Loop Guard for Real Cold-Boot S4 Hibernation (disk=reboot)
#    If S4 resume succeeds, execution resumes directly inside Phase 3b below
#    (NOT from the top of this script). Reaching here while S4_PENDING_SENTINEL
#    exists means the boot kernel booted fresh instead of resuming the image.
# ---------------------------------------------------------------------------
if [ -f "$S4_PENDING_SENTINEL" ]; then
    PREV_RUN="$(cat "$S4_PENDING_SENTINEL" 2>/dev/null || echo unknown)"
    rm -f "$S4_PENDING_SENTINEL"
    sync
    ROOT_UUID_CUR="$(findmnt -no UUID / 2>/dev/null || true)"
    SWAP_OFF_CUR="$(filefrag -v /swapfile 2>/dev/null | awk '$1=="0:" {gsub(/\.\./,"",$4); gsub(/\./,"",$4); print $4; exit}')"
    update_grub_s4_cmdline "$ROOT_UUID_CUR" "$SWAP_OFF_CUR" "5" || true
    say "WARNING: Fresh boot detected while S4 sentinel (${PREV_RUN}) was pending! Capturing diagnostics & returning to Windows..."
    {
        echo "=== S4 COLD-BOOT RESUME FALLBACK DIAGNOSTICS (prev_run=${PREV_RUN}) ==="
        echo "CMDLINE: $(cat /proc/cmdline)"
        echo "/sys/power/resume=$(cat /sys/power/resume 2>/dev/null) /sys/power/resume_offset=$(cat /sys/power/resume_offset 2>/dev/null)"
        echo "ROOT_UUID=${ROOT_UUID_CUR} SWAP_OFF=${SWAP_OFF_CUR}"
        if [ -n "$SWAP_OFF_CUR" ]; then
            ROOT_DEV_CUR="$(findmnt -no SOURCE / 2>/dev/null || true)"
            blkid -p -O $((SWAP_OFF_CUR * 4096)) "$ROOT_DEV_CUR" 2>&1 || true
        fi
        dmesg -T 2>&1 || dmesg 2>&1
    } > "$EXT4_OUT/09b-s4-real-freshboot-fallback.txt"
    {
        echo "# Surface Laptop Ultra + N1X S4 Fallback Diagnostic (${RUN_ID})"
        echo "- Previous S4 run \`${PREV_RUN}\` booted fresh instead of resuming; anti-loop guard triggered."
        echo "- Diagnostics saved in \`09b-s4-real-freshboot-fallback.txt\`."
    } > "$EXT4_OUT/SUMMARY.md"
    mirror_to_esp || true
    sleep 3
    systemctl reboot
    exit 0
fi

build_summary() {
    {
        echo "# Surface Laptop Ultra + N1X Boot Test Summary (${RUN_ID})"
        echo ""
        echo "- **Kernel**: \`$(uname -r)\` (\`$(uname -m)\`)"
        echo "- **Cmdline**: \`$(cat /proc/cmdline)\`"
        echo "- **CPUs online**: $(nproc)"
        echo "- **Total RAM visible**: $(awk '/MemTotal/ {printf "%.2f GiB", $2/1024/1024}' /proc/meminfo)"
        echo "- **mem_sleep**: \`$(cat /sys/power/mem_sleep 2>/dev/null || echo 'N/A')\`"
        echo "- **slu_n1x_carveout loaded**: $(lsmod | grep -q slu_n1x_carveout && echo 'YES' || echo 'NO')"
        echo "- **surface_aggregator devices**: $(ls /sys/bus/surface_aggregator/devices 2>/dev/null | wc -l)"
        echo "- **I2C buses**: $(ls /dev/i2c-* 2>/dev/null | wc -l) | **Input devices**: $(grep -c '^N: Name=' /proc/bus/input/devices 2>/dev/null || echo 0)"
        echo "- **SoundWire devices**: $(ls /sys/bus/soundwire/devices 2>/dev/null | wc -l) | **ALSA cards**: $(aplay -l 2>/dev/null | grep -c '^card ' || echo 0)"
        echo "- **Wi-Fi interfaces**: $(iw dev 2>/dev/null | grep -c 'Interface ' || echo 0) | **NVMe drives**: $(ls /dev/nvme*n1 2>/dev/null | wc -l)"
        echo "- **DRM connectors**: $(ls -d /sys/class/drm/card*-* 2>/dev/null | xargs -r -n1 basename | tr '\n' ' ')"
        echo "- **dmesg critical/oops/fault lines**: $(grep -ciE 'oops|bug:|call trace|smmu.*fault|xid ' "$EXT4_OUT/02-dmesg-full.log" || echo 0)"
        if [ -f "$EXT4_OUT/07a-s4-no-nvidia.txt" ]; then
            echo "- **S4 hibernate (test_resume WITHOUT nvidia)**: COMPLETED (see 07a-s4-no-nvidia.txt)"
        fi
        if [ -f "$EXT4_OUT/08-hybrid-sleep-test.txt" ]; then
            echo "- **Hybrid sleep (disk=suspend + nvidia + DRIPS)**: COMPLETED (see 08-hybrid-sleep-test.txt)"
        fi
        if [ -f "$EXT4_OUT/09a-s4-test-resume.txt" ]; then
            echo "- **S4 hibernate Stage 1 (disk=test_resume + nvidia + swapoff)**: $(grep -m1 '^STAGE_3A_RESULT=' "$EXT4_OUT/09a-s4-test-resume.txt" 2>/dev/null || echo 'COMPLETED') (see 09a-s4-test-resume.txt)"
        fi
        if [ -f "$EXT4_OUT/09b-s4-real-hibernate.txt" ]; then
            echo "- **S4 hibernate Stage 2 (REAL cold-boot disk=reboot + UEFI/GRUB/initramfs + nvidia + swapoff)**: $(grep -m1 '^STAGE_3B_RESULT=' "$EXT4_OUT/09b-s4-real-hibernate.txt" 2>/dev/null || echo 'COMPLETED') (see 09b-s4-real-hibernate.txt)"
        fi
        echo "- **suspend_stats hw_sleep**: last=$(cat /sys/power/suspend_stats/last_hw_sleep 2>/dev/null || echo 0) us, total=$(cat /sys/power/suspend_stats/total_hw_sleep 2>/dev/null || echo 0) us, max=$(cat /sys/power/suspend_stats/max_hw_sleep 2>/dev/null || echo 0) us"
    } > "$EXT4_OUT/SUMMARY.md"
}

say "Starting Surface Laptop Ultra + N1X bring-up test run: ${RUN_ID}"
say "Waiting ${SETTLE_SEC}s for late driver probes..."
sleep "${SETTLE_SEC}"

# ---------------------------------------------------------------------------
# 1. System, Boot, Memory, EFI & CPU
# ---------------------------------------------------------------------------
say "Collecting system, CPU, memory & EFI info..."
{
    echo "=== DATE (UTC) ==="; date -u
    echo "=== UNAME ==="; uname -a
    echo "=== CMDLINE ==="; cat /proc/cmdline
    echo "=== DMI ==="
    for f in /sys/class/dmi/id/*; do
        [ -r "$f" ] && [ -f "$f" ] && printf "%-26s: %s\n" "$(basename "$f")" "$(cat "$f" 2>/dev/null | tr '\n' ' ')"
    done
    echo "=== LSCPU ==="; lscpu 2>&1
    echo "=== MEMINFO (top 25) ==="; head -n 25 /proc/meminfo
    echo "=== IOMEM ==="; cat /proc/iomem 2>&1
    echo "=== LSBLK ==="; lsblk -f 2>&1
    echo "=== LSMOD ==="; lsmod 2>&1
    echo "=== EFIBOOTMGR ==="; efibootmgr -v 2>&1 || efibootmgr 2>&1 || true
} > "$EXT4_OUT/01-system.txt"

# ---------------------------------------------------------------------------
# 2. Full dmesg + filtered error/subsystem excerpts
# ---------------------------------------------------------------------------
say "Capturing dmesg..."
dmesg -T > "$EXT4_OUT/02-dmesg-full.log" 2>&1 || dmesg > "$EXT4_OUT/02-dmesg-full.log" 2>&1
{
    echo "=== ERRORS / WARNINGS / OOPS / FAULTS ==="
    grep -iE 'error|fail|warn|oops|bug:|call trace|smmu|fault|xid|timeout|deadlock|taint' "$EXT4_OUT/02-dmesg-full.log" | head -n 300
    echo ""
    echo "=== N1X / MT8901 / SURFACE / CARVEOUT / POWER_WRAP / WATCHDOG / SAM ==="
    grep -iE 'slu_n1x|carveout|nvda|mt8901|power_wrap|sspm|scmi|sbsa_gwdt|surface|ssam|mshw|drips|lps0|lpi|xhci|thunderbolt|nvme|soundwire|rt721|rt1320|mt7925|btusb|nvidia' "$EXT4_OUT/02-dmesg-full.log" | head -n 400
} > "$EXT4_OUT/02-dmesg-highlights.txt"

# ---------------------------------------------------------------------------
# 3. PCI, USB, ACPI Devices & IOMMU Groups
# ---------------------------------------------------------------------------
say "Collecting PCI, USB, ACPI & IOMMU inventory..."
{
    echo "=== LSPCI -NNK ==="; lspci -nnk 2>&1
    echo "=== LSPCI -VVNN ==="; lspci -vvnn 2>&1
} > "$EXT4_OUT/03-pci.txt"

{
    echo "=== LSUSB -T ==="; lsusb -t 2>&1
    echo "=== LSUSB ==="; lsusb 2>&1
    echo "=== ACPI DEVICES (_HID / status / path) ==="
    for d in /sys/bus/acpi/devices/*; do
        [ -d "$d" ] || continue
        hid="$(cat "$d/hid" 2>/dev/null || echo '-')"
        sta="$(cat "$d/status" 2>/dev/null || echo '-')"
        pth="$(cat "$d/path" 2>/dev/null || echo '-')"
        mod="$(cat "$d/modalias" 2>/dev/null || echo '-')"
        printf "%-24s | HID=%-12s | STA=%-4s | PATH=%-24s | %s\n" "$(basename "$d")" "$hid" "$sta" "$pth" "$mod"
    done | grep -E 'NVDA|MSHW|OVTI|SMO|MSFW|PNP0A08|ACPI000E|LGD|INT' || true
    echo "=== IOMMU GROUPS ==="
    for g in /sys/kernel/iommu_groups/*/devices/*; do
        [ -e "$g" ] && echo "Group $(basename "$(dirname "$(dirname "$g")")"): $(basename "$g")"
    done | sort -V
} > "$EXT4_OUT/03-usb-acpi-iommu.txt"

# ---------------------------------------------------------------------------
# 4. Power Management, CPUFreq, CPUIdle LPI, Wakeups, Watchdog
# ---------------------------------------------------------------------------
say "Collecting power, cpufreq, LPI idle & wakeup state..."
{
    echo "=== /sys/power ==="
    for f in state mem_sleep disk pm_async wakeup_count; do
        [ -r "/sys/power/$f" ] && echo "$f: $(cat "/sys/power/$f")"
    done
    echo "=== suspend_stats ==="
    grep . /sys/power/suspend_stats/* 2>/dev/null || true
    echo "=== /proc/acpi/wakeup ==="
    cat /proc/acpi/wakeup 2>/dev/null || true
    echo "=== CPUFREQ POLICIES ==="
    for p in /sys/devices/system/cpu/cpufreq/policy*; do
        [ -d "$p" ] || continue
        echo "--- $(basename "$p") ---"
        for k in related_cpus scaling_driver scaling_governor scaling_min_freq scaling_max_freq scaling_cur_freq auto_select energy_performance_preference energy_performance_preference_val; do
            [ -r "$p/$k" ] && printf "  %-36s = %s\n" "$k" "$(cat "$p/$k" 2>/dev/null)"
        done
    done
    echo "=== CPUIDLE STATES (CPU0) ==="
    for s in /sys/devices/system/cpu/cpu0/cpuidle/state*; do
        [ -d "$s" ] || continue
        printf "  %s: name=%s desc=%s latency=%s residency=%s usage=%s time=%s s2idle_usage=%s\n" \
            "$(basename "$s")" \
            "$(cat "$s/name" 2>/dev/null)" \
            "$(cat "$s/desc" 2>/dev/null)" \
            "$(cat "$s/latency" 2>/dev/null)" \
            "$(cat "$s/residency" 2>/dev/null)" \
            "$(cat "$s/usage" 2>/dev/null)" \
            "$(cat "$s/time" 2>/dev/null)" \
            "$(cat "$s/s2idle/usage" 2>/dev/null || echo '-')"
    done
    echo "=== WATCHDOG ==="
    ls -la /dev/watchdog* /sys/class/watchdog/* 2>/dev/null || true
    echo "=== POWER_WRAP / SCMI / NVME ASPM ==="
    ls -la /sys/devices/platform/NVDA6210* /sys/bus/scmi_protocol/devices/* 2>/dev/null || true
    cat /sys/module/pcie_aspm/parameters/policy 2>/dev/null || true
    nvme list 2>&1 || true
} > "$EXT4_OUT/04-power-cpufreq-idle.txt"

# ---------------------------------------------------------------------------
# 5. Surface SAM EC, Battery, Sensors, Thermal, Input, Backlight, Buses
# ---------------------------------------------------------------------------
say "Collecting Surface SAM, sensors, thermal, input & bus status..."
{
    echo "=== SURFACE AGGREGATOR / SERIAL HUB ==="
    ls -la /sys/bus/surface_aggregator/devices/ 2>/dev/null || echo "(no surface_aggregator bus)"
    echo "=== POWER SUPPLY ==="
    for ps in /sys/class/power_supply/*; do
        [ -d "$ps" ] || continue
        echo "--- $(basename "$ps") ---"
        grep . "$ps"/* 2>/dev/null | head -n 30 || true
    done
    echo "=== THERMAL ZONES ==="
    for tz in /sys/class/thermal/thermal_zone*; do
        [ -d "$tz" ] || continue
        printf "  %-16s type=%-24s temp=%s\n" "$(basename "$tz")" "$(cat "$tz/type" 2>/dev/null)" "$(cat "$tz/temp" 2>/dev/null)"
    done
    echo "=== HWMON ==="
    for hw in /sys/class/hwmon/hwmon*; do
        [ -d "$hw" ] || continue
        echo "--- $(basename "$hw"): $(cat "$hw/name" 2>/dev/null) ---"
        grep . "$hw"/temp*_input "$hw"/fan*_input "$hw"/power*_input "$hw"/in*_input 2>/dev/null | head -n 20 || true
    done
    echo "=== BACKLIGHT ==="
    ls -la /sys/class/backlight/ 2>/dev/null || true
    echo "=== I2C / SPI / SERIAL / GPIO ==="
    ls -la /dev/i2c-* /dev/spidev* /dev/ttyS* /dev/gpiochip* /dev/tpm* 2>/dev/null || true
    echo "=== INPUT DEVICES ==="
    cat /proc/bus/input/devices 2>/dev/null || true
} > "$EXT4_OUT/05-surface-sam-input.txt"

# ---------------------------------------------------------------------------
# 6. Audio, Network, Bluetooth, GPU & DRM
# ---------------------------------------------------------------------------
say "Collecting Audio, Wi-Fi, Bluetooth, GPU & DRM status..."
{
    echo "=== SOUNDWIRE BUS ==="
    ls -la /sys/bus/soundwire/devices/ 2>/dev/null || echo "(no soundwire devices)"
    echo "=== ALSA PLAYBACK / CAPTURE ==="
    aplay -l 2>&1 || true
    arecord -l 2>&1 || true
    echo "=== NETWORK ==="
    ip -br addr 2>&1 || true
    iw dev 2>&1 || true
    rfkill list 2>&1 || true
    echo "=== BLUETOOTH ==="
    ls -la /sys/class/bluetooth/ 2>/dev/null || true
    echo "=== DRM / DISPLAY ==="
    for c in /sys/class/drm/card*-*; do
        [ -d "$c" ] || continue
        printf "  %-28s status=%-12s enabled=%s\n" "$(basename "$c")" "$(cat "$c/status" 2>/dev/null)" "$(cat "$c/enabled" 2>/dev/null)"
    done
    echo "=== NVIDIA GPU ==="
    nvidia-smi 2>&1 || echo "(nvidia-smi not available or module not loaded)"
    cat /proc/driver/nvidia/version 2>/dev/null || true
} > "$EXT4_OUT/06-audio-net-gpu.txt"

# ---------------------------------------------------------------------------
# 6c. Phase 1b: Silent SoundWire Link 0 Status Check (no audible tone)
# ---------------------------------------------------------------------------
mountpoint -q /sys/kernel/debug 2>/dev/null || mount -t debugfs none /sys/kernel/debug 2>/dev/null || true
say "Phase 1b: Checking SoundWire Link 0 attach status (silent)..."
{
    echo "=== SOUNDWIRE SLAVE STATUS ==="
    for s in /sys/bus/soundwire/devices/sdw:*; do
        [ -d "$s" ] || continue
        printf "  %-32s status=%-12s\n" "$(basename "$s")" "$(cat "$s/status" 2>/dev/null || echo ?)"
    done
    echo "=== SOUNDWIRE REGS ==="
    cat /sys/kernel/debug/NVDA9100:00/regs 2>&1 | grep -E 'SDW_TOP_CON|MCP_SLAVESTAT|MCP_INTSTAT|MCP_STAT' || true
} > "$EXT4_OUT/06c-soundwire-status.txt" 2>&1

build_summary
say "Phase 1 complete: flushing base/SAM/audio/carveout logs to ESP..."
if mirror_to_esp; then
    say "Phase 1 logs safely mirrored to ESP: \\slu-n1x-logs\\${RUN_ID}\\"
else
    say "WARNING: Could not mount ESP after Phase 1; logs in ${EXT4_OUT}"
fi

# ---------------------------------------------------------------------------
# 6a. Optional Phase 1c: S4 Hibernation (test_resume) BEFORE Loading NVIDIA
# ---------------------------------------------------------------------------
if [ "${RUN_S4_NO_NVIDIA:-0}" = "1" ]; then
    say "Phase 1c: Automated S4 test_resume WITHOUT nvidia..."
    {
        echo "=== PHASE 1c: S4 HIBERNATION (disk=test_resume, NO NVIDIA) ==="
        if [ ! -f /swapfile ] || [ "$(stat -c %s /swapfile 2>/dev/null || echo 0)" -lt 4000000000 ]; then
            dd if=/dev/zero of=/swapfile bs=16M count=256 status=none 2>&1 || true
            chmod 600 /swapfile
            mkswap /swapfile 2>&1 || true
        fi
        swapon /swapfile 2>&1 || true
        ROOT_DEV="$(findmnt -no SOURCE / 2>/dev/null || echo /dev/nvme0n1p4)"
        DEV_MAJ_MIN="$(lsblk -no MAJ:MIN "${ROOT_DEV}" 2>/dev/null | head -n 1 | tr -d ' ')"
        SWAP_OFFSET="$(filefrag -v /swapfile 2>/dev/null | awk '$1=="0:" {gsub(/\.\./,"",$4); gsub(/\./,"",$4); print $4; exit}')"
        echo "ROOT_DEV=${ROOT_DEV} MAJ:MIN=${DEV_MAJ_MIN} SWAP_OFFSET=${SWAP_OFFSET}"
        if [ -n "${DEV_MAJ_MIN}" ] && [ -n "${SWAP_OFFSET}" ]; then
            echo "${SWAP_OFFSET}" > /sys/power/resume_offset 2>&1 || true
            echo "${DEV_MAJ_MIN}" > /sys/power/resume 2>&1 || true
            DMESG_PRE_S4N=$(dmesg | wc -l)
            echo none > /sys/power/pm_test 2>/dev/null || true
            echo test_resume > /sys/power/disk 2>&1 || true
            sync
            echo disk > /sys/power/state 2>&1
            S4N_RC=$?
            echo "S4 test_resume (no nvidia) exit code: ${S4N_RC}"
            sleep 2
            dmesg -T 2>/dev/null | tail -n +$((DMESG_PRE_S4N + 1)) || dmesg | tail -n 250
        fi
    } > "$EXT4_OUT/07a-s4-no-nvidia.txt" 2>&1
    dmesg -T > "$EXT4_OUT/02-dmesg-post-test.log" 2>&1 || true
    build_summary
    mirror_to_esp || true
fi

# ---------------------------------------------------------------------------
# 6b. Phase 2: Staged NVIDIA Blackwell (GB20B 0x2E03) nvidia-open Bring-Up
# ---------------------------------------------------------------------------
if [ "${RUN_LOAD_NVIDIA:-1}" = "1" ] && modinfo nvidia >/dev/null 2>&1; then
    say "Phase 2: Loading nvidia-open (after slu_n1x_carveout)..."
    DMESG_PRE_NV=$(dmesg | wc -l)
    {
        echo "=== PRE-NVIDIA MODINFO ==="
        modinfo nvidia | grep -E '^(filename|version|vermagic):' || true
        echo "=== LOADING nvidia, nvidia-modeset, nvidia-drm ==="
        modprobe nvidia 2>&1 || echo "modprobe nvidia exited $?"
        sleep 2
        modprobe nvidia-modeset 2>&1 || echo "modprobe nvidia-modeset exited $?"
        sleep 1
        modprobe nvidia-drm modeset=1 fbdev=1 2>&1 || echo "modprobe nvidia-drm exited $?"
        sleep 2
        echo "=== LSPCI GPU BINDING ==="
        lspci -nnk -s 000f:01:00.0 2>&1 || lspci -nnk | grep -i -A 4 nvidia || true
        echo "=== /proc/driver/nvidia/version ==="
        cat /proc/driver/nvidia/version 2>&1 || true
        echo "=== NVIDIA-SMI ==="
        timeout 15 nvidia-smi 2>&1 || true
        echo "=== DRM CONNECTORS (POST-NVIDIA) ==="
        for c in /sys/class/drm/card*-*; do
            [ -d "$c" ] || continue
            printf "  %-28s status=%-12s enabled=%s\n" "$(basename "$c")" "$(cat "$c/status" 2>/dev/null)" "$(cat "$c/enabled" 2>/dev/null)"
        done
        echo "=== NVIDIA DMESG DELTA ==="
        dmesg -T 2>/dev/null | tail -n +$((DMESG_PRE_NV + 1)) || dmesg | tail -n 120
    } > "$EXT4_OUT/06b-nvidia-gpu-test.txt" 2>&1
    dmesg -T > "$EXT4_OUT/02-dmesg-post-nvidia.log" 2>&1 || true
    build_summary
    say "Phase 2 complete: flushing NVIDIA GPU logs to ESP..."
    mirror_to_esp || true
fi

dump_deep_system_state() {
    local tag="$1"
    local out_file="$EXT4_OUT/state-${tag}.txt"
    {
        echo "=================================================================="
        echo "=== DEEP SYSTEM STATE SNAPSHOT: ${tag} ($(date -u)) ==="
        echo "=================================================================="

        echo "--- [1] KERNEL /sys/power & WAKEUP STATE ---"
        for pf in /sys/power/state /sys/power/disk /sys/power/mem_sleep /sys/power/resume /sys/power/resume_offset /sys/power/image_size /sys/power/pm_print_times /sys/power/suspend_stats/*; do
            [ -r "$pf" ] && echo "$pf = $(cat "$pf" 2>/dev/null | tr '\n' ' ')"
        done
        if [ -r /sys/kernel/debug/wakeup_sources ]; then
            echo "--- Active / Top Wakeup Sources ---"
            head -n 1 /sys/kernel/debug/wakeup_sources 2>/dev/null || true
            awk 'NR>1 && ($6 != "0" || $3 != "0") {print}' /sys/kernel/debug/wakeup_sources 2>/dev/null | head -n 40 || true
        fi

        echo "--- [2] NVIDIA GB20B (000f:01:00.0) PCI CONFIG, DRIVER & DRM/BACKLIGHT ---"
        timeout 4 lspci -vvvxxx -s 000f:01:00.0 2>&1 || true
        grep . /sys/bus/pci/devices/000f:01:00.0/{power_state,enable,irq,current_link_speed,current_link_width} 2>/dev/null || true
        grep . /proc/driver/nvidia/gpus/*/information /proc/driver/nvidia/params 2>/dev/null || true
        for c in /sys/class/drm/card*-*; do
            [ -d "$c" ] || continue
            echo "DRM $(basename "$c"): status=$(cat "$c/status" 2>/dev/null) enabled=$(cat "$c/enabled" 2>/dev/null) dpms=$(cat "$c/dpms" 2>/dev/null)"
        done
        grep . /sys/class/backlight/*/{brightness,max_brightness,bl_power,actual_brightness} 2>/dev/null || true

        echo "--- [3] USB / xHCI (NVDA8000) & USB4 (NVDA8100) PM STATE ---"
        grep . /sys/bus/platform/devices/NVDA8000:*/power/{runtime_status,control,wakeup} 2>/dev/null || true
        grep . /sys/bus/usb/devices/usb*/power/{runtime_status,control,wakeup} 2>/dev/null || true
        timeout 3 lsusb -t 2>&1 || true

        echo "--- [4] NVMe, SWAP, MEMORY & CORE FILES ---"
        timeout 3 lspci -vvv -s 0002:01:00.0 2>&1 || true
        grep . /sys/class/nvme/nvme*/{state,model,firmware_rev,queue_count} 2>/dev/null || true
        cat /proc/swaps 2>/dev/null || true
        grep -E 'MemTotal|MemFree|MemAvailable|Cached|SwapCached|SwapTotal|SwapFree|Dirty|Writeback|AnonPages|Mapped|Slab' /proc/meminfo 2>/dev/null || true
        ls -lh "$EXT4_OUT"/core-* 2>/dev/null || echo "No core dumps."

        echo "--- [5] GICv3 / GICv4.1 ITS /proc/interrupts ---"
        cat /proc/interrupts 2>/dev/null || true

        echo "--- [6] SoC POWER WRAP, SOUNDWIRE & SURFACE SAM ---"
        cat /sys/devices/platform/NVDA6210:00/pwrap_drips_stats 2>/dev/null || true
        grep . /sys/bus/soundwire/devices/*/status 2>/dev/null || true
        grep . /sys/kernel/debug/mtk-soundwire/*/* 2>/dev/null || true
        grep . /sys/class/power_supply/*/{status,online,capacity,energy_now,power_now} 2>/dev/null || true
        grep . /sys/class/hwmon/hwmon*/{name,temp*_input,fan*_input} 2>/dev/null || true

        echo "--- [7] BLOCKED (D-STATE) & KEY KERNEL/DRIVER TASK STACKS ---"
        python3 - <<'PYEOF' 2>/dev/null || true
import glob
import os

for stat_p in sorted(glob.glob("/proc/[0-9]*/stat")):
    pid = stat_p.split("/")[2]
    try:
        st = open(stat_p).read()
        rparen = st.rfind(")")
        comm = st[st.find("(") + 1 : rparen]
        state = st[rparen + 2 : rparen + 3]
        if state == "D" or any(k in comm for k in ("nvidia", "nv_", "nvkms", "xhci", "nvme", "swapoff", "modprobe", "systemd-sleep")):
            wchan = open(f"/proc/{pid}/wchan").read().strip() if os.path.exists(f"/proc/{pid}/wchan") else "?"
            print(f"PID={pid} COMM={comm} STATE={state} WCHAN={wchan}")
            if state == "D" or wchan not in ("0", "do_select", "ep_poll", "poll_schedule_timeout", "rescuer_thread", "worker_thread", "kthreadd", "smpboot_thread_fn"):
                stk = open(f"/proc/{pid}/stack").read().strip() if os.path.exists(f"/proc/{pid}/stack") else ""
                if stk:
                    for line in stk.splitlines():
                        print(f"    {line}")
    except Exception:
        pass
PYEOF
    } > "$out_file" 2>&1 || true
    sync_out_dir
}

arm_hang_watchdog() {
    local stage_name="$1"
    local timeout_sec="$2"
    disarm_hang_watchdog
    (
        sleep "$timeout_sec"
        {
            echo "=================================================================="
            echo "=== WATCHDOG FIRED AFTER ${timeout_sec}s IN ${stage_name} ($(date -u)) ==="
            echo "=================================================================="
        } >> "$EXT4_OUT/99-watchdog-hang-dump.txt" 2>&1
        echo w > /proc/sysrq-trigger 2>/dev/null || true
        echo l > /proc/sysrq-trigger 2>/dev/null || true
        sleep 1
        dump_deep_system_state "99-watchdog-${stage_name}"
        dmesg -T 2>/dev/null | tail -n 400 >> "$EXT4_OUT/99-watchdog-hang-dump.txt" 2>&1 || true
        ps auxf >> "$EXT4_OUT/99-watchdog-hang-dump.txt" 2>&1 || true
        write_efi_s4_breadcrumb "WATCHDOG_${stage_name}"
        efibootmgr -N >/dev/null 2>&1 || true
        ROOT_UUID_WD="$(findmnt -no UUID / 2>/dev/null || true)"
        update_grub_s4_cmdline "$ROOT_UUID_WD" "" "5" || true
        build_summary || true
        sync_out_dir
        mirror_to_esp || true
        sync
        echo s > /proc/sysrq-trigger 2>/dev/null || true
        echo u > /proc/sysrq-trigger 2>/dev/null || true
        sleep 1
        reboot -f -f 2>/dev/null || echo b > /proc/sysrq-trigger 2>/dev/null || true
    ) >/dev/null 2>&1 &
    WATCHDOG_PID=$!
}

disarm_hang_watchdog() {
    if [ -n "${WATCHDOG_PID}" ]; then
        kill "${WATCHDOG_PID}" 2>/dev/null || true
        wait "${WATCHDOG_PID}" 2>/dev/null || true
        WATCHDOG_PID=""
    fi
}

dump_deep_system_state "01-post-nvidia"
mirror_to_esp || true

dump_sleep_snapshot() {
    local label="$1"
    echo "=== ${label} ==="
    date -u
    echo "LID: $(cat /proc/acpi/button/lid/*/state 2>/dev/null || echo N/A)"
    echo "ADP1 online: $(cat /sys/class/power_supply/ADP1/online 2>/dev/null || echo N/A)"
    echo "BAT1: status=$(cat /sys/class/power_supply/BAT1/status 2>/dev/null || echo ?) energy=$(cat /sys/class/power_supply/BAT1/energy_now 2>/dev/null || echo ?) power=$(cat /sys/class/power_supply/BAT1/power_now 2>/dev/null || echo ?) cap=$(cat /sys/class/power_supply/BAT1/capacity 2>/dev/null || echo ?)%"
    echo "FAN rpm: $(cat /sys/class/hwmon/hwmon*/fan1_input 2>/dev/null || echo N/A)"
    for p in policy0 policy15; do
        local d="/sys/devices/system/cpu/cpufreq/${p}"
        [ -d "$d" ] && echo "CPPC ${p}: auto_select=$(cat "$d/auto_select" 2>/dev/null || echo -) epp=$(cat "$d/energy_performance_preference_val" 2>/dev/null || echo -) cur=$(cat "$d/scaling_cur_freq" 2>/dev/null || echo -)"
    done
    grep . /sys/power/suspend_stats/success /sys/power/suspend_stats/fail /sys/power/suspend_stats/last_hw_sleep /sys/power/suspend_stats/max_hw_sleep /sys/power/suspend_stats/total_hw_sleep 2>/dev/null || true
    for s in /sys/bus/soundwire/devices/sdw:*; do
        [ -d "$s" ] && printf "  SDW %-28s %s\n" "$(basename "$s")" "$(cat "$s/status" 2>/dev/null || echo ?)"
    done
    for c in /sys/class/drm/card*-*; do
        [ -d "$c" ] && printf "  DRM %-28s status=%-12s enabled=%s\n" "$(basename "$c")" "$(cat "$c/status" 2>/dev/null)" "$(cat "$c/enabled" 2>/dev/null)"
    done
    if [ -r /sys/devices/platform/NVDA6210:00/pwrap_drips_stats ]; then
        grep -E 'cpu_wakeup|DSUOFF|PGKSL|PGKLL|DRIPS|ABORT|DVFSRC' /sys/devices/platform/NVDA6210:00/pwrap_drips_stats 2>/dev/null || true
    fi
}

# Enable wakeup on Lid, Power button, I2C Keyboard & I2C Touchpad
LID_STATE_FILE="$(ls /proc/acpi/button/lid/*/state 2>/dev/null | head -n 1)"
for w in /sys/bus/acpi/devices/PNP0C0D:00/power/wakeup \
         /sys/bus/acpi/devices/MSHW0040:00/power/wakeup \
         /sys/devices/platform/NVDA0200:03/i2c-3/i2c-MSHW0794:00/power/wakeup \
         /sys/devices/platform/NVDA0200:03/i2c-3/i2c-MSHW0734:00/power/wakeup; do
    [ -w "$w" ] && echo enabled > "$w" 2>/dev/null || true
done

# Prepare 4 GiB /swapfile and permanently configure grub.cfg resume= parameters
SWAP_READY=0
ROOT_DEV="$(findmnt -no SOURCE / 2>/dev/null || echo /dev/nvme0n1p4)"
ROOT_UUID="$(findmnt -no UUID / 2>/dev/null || true)"
DEV_MAJ_MIN="$(lsblk -no MAJ:MIN "${ROOT_DEV}" 2>/dev/null | head -n 1 | tr -d ' ')"
SWAP_OFFSET=""

prepare_swapfile() {
    if [ ! -f /swapfile ] || [ "$(stat -c %s /swapfile 2>/dev/null || echo 0)" -lt 4000000000 ]; then
        dd if=/dev/zero of=/swapfile bs=16M count=256 status=none 2>/dev/null || true
        chmod 600 /swapfile
        mkswap /swapfile >/dev/null 2>&1 || true
    fi
    swapon /swapfile >/dev/null 2>&1 || true
    SWAP_OFFSET="$(filefrag -v /swapfile 2>/dev/null | awk '$1=="0:" {gsub(/\.\./,"",$4); gsub(/\./,"",$4); print $4; exit}')"
    if [ -n "${DEV_MAJ_MIN}" ] && [ -n "${SWAP_OFFSET}" ]; then
        echo "${SWAP_OFFSET}" > /sys/power/resume_offset 2>/dev/null || true
        echo "${DEV_MAJ_MIN}" > /sys/power/resume 2>/dev/null || true
        SWAP_READY=1
        return 0
    fi
    SWAP_READY=0
    return 1
}

if [ "${RUN_HYBRID_SLEEP_TEST:-0}" = "1" ] || [ "${RUN_S4_TEST_RESUME:-1}" = "1" ] || [ "${RUN_S4_REAL_REBOOT:-1}" = "1" ]; then
    say "Preparing 4 GiB /swapfile for S4 Hibernation..."
    if prepare_swapfile && [ -n "${ROOT_UUID}" ]; then
        update_grub_s4_cmdline "${ROOT_UUID}" "${SWAP_OFFSET}" "5" || true
    fi
fi

# ---------------------------------------------------------------------------
# 7. Optional Interactive HYBRID SLEEP (disk=suspend -> S4 image + DRIPS s2idle)
# ---------------------------------------------------------------------------
if [ "${RUN_HYBRID_SLEEP_TEST:-0}" = "1" ] && [ "${SWAP_READY}" = "1" ] && [ -r "${LID_STATE_FILE}" ]; then
    {
        echo ""
        echo "================================================================"
        echo "  HYBRID SLEEP TEST (S4 image + GB20B STANDBY + DRIPS s2idle)"
        echo "================================================================"
        echo "  CLOSE THE LAPTOP LID (~15s), then REOPEN to wake!"
        echo "================================================================"
        echo ""
    } | tee -a "$EXT4_OUT/00-progress.log" > /dev/tty1 2>/dev/null || true

    LID_CLOSED=0
    for _ in $(seq 1 180); do
        if grep -qi 'closed' "${LID_STATE_FILE}" 2>/dev/null; then
            LID_CLOSED=1
            break
        fi
        sleep 0.25
    done

    {
        echo "=== HYBRID SLEEP (disk=suspend -> S4 image + DRIPS s2idle) ==="
        echo "ROOT_DEV=${ROOT_DEV} MAJ:MIN=${DEV_MAJ_MIN} SWAP_OFFSET=${SWAP_OFFSET}"
        if [ "${LID_CLOSED}" = "1" ]; then
            T_START=$(date +%s)
            dump_sleep_snapshot "BEFORE HYBRID SLEEP"
            DMESG_PRE_HYB=$(dmesg | wc -l)
            echo none > /sys/power/pm_test 2>/dev/null || true
            echo s2idle > /sys/power/mem_sleep 2>/dev/null || true
            echo suspend > /sys/power/disk 2>&1 || true
            sync
            echo disk > /sys/power/state 2>&1
            HYB_RC=$?
            T_END=$(date +%s)
            echo "Hybrid sleep exit code: ${HYB_RC}, wall elapsed: $((T_END - T_START))s"
            sleep 2
            dump_sleep_snapshot "AFTER HYBRID SLEEP ($((T_END - T_START))s)"
            nvidia-smi 2>&1 || true
            dmesg -T 2>/dev/null | tail -n +$((DMESG_PRE_HYB + 1)) || dmesg | tail -n 200
        fi
    } > "$EXT4_OUT/08-hybrid-sleep-test.txt" 2>&1
    dmesg -T > "$EXT4_OUT/02-dmesg-post-test.log" 2>&1 || true
    build_summary
    mirror_to_esp || true
fi

# ---------------------------------------------------------------------------
# 7b. Phase 3a: Automated S4 Hibernation (disk=test_resume) WITH NVIDIA Loaded
# ---------------------------------------------------------------------------
S4_STAGE3A_OK=0
if [ "${RUN_S4_TEST_RESUME:-1}" = "1" ] && [ "${SWAP_READY}" = "1" ]; then
    {
        echo ""
        echo "================================================================"
        echo "  PHASE 3a: S4 HIBERNATION test_resume (WITH NVIDIA + GICv4.1)"
        echo "================================================================"
        echo "  Hands-free test starting in 2s. Screen will go dark ~15-20s"
        echo "  while saving & restoring RAM — DO NOT PRESS ANY BUTTONS!"
        echo "================================================================"
        echo ""
    } | tee -a "$EXT4_OUT/00-progress.log" > /dev/tty1 2>/dev/null || true
    sleep 2

    say "Phase 3a: Running automated S4 hibernation test_resume (NVIDIA + SMMUv3 + GICv4.1 ITS)..."
    dump_deep_system_state "02-pre-s4-3a"
    S4_RC=99
    SWAPOFF_RC=99
    {
        echo "=== PHASE 3a: S4 HIBERNATION (disk=test_resume + NVIDIA) ==="
        echo "ROOT_DEV=${ROOT_DEV} ROOT_UUID=${ROOT_UUID} MAJ:MIN=${DEV_MAJ_MIN} SWAP_OFFSET=${SWAP_OFFSET}"
        echo "/sys/power/resume=$(cat /sys/power/resume 2>/dev/null) /sys/power/resume_offset=$(cat /sys/power/resume_offset 2>/dev/null)"
        dump_sleep_snapshot "BEFORE S4 test_resume"
        DMESG_PRE_S4=$(dmesg | wc -l)
        T0=$(date +%s)

        echo none > /sys/power/pm_test 2>/dev/null || true
        echo test_resume > /sys/power/disk 2>&1 || true
        WIFI_UP_LIST=""
        for wdev in /sys/class/net/wl*; do
            [ -e "$wdev" ] || continue
            wif="$(basename "$wdev")"
            if ip link show "$wif" 2>/dev/null | grep -q "<.*UP.*>"; then
                WIFI_UP_LIST="${WIFI_UP_LIST} ${wif}"
                ip link set "$wif" down 2>/dev/null || true
            fi
        done
        sync_out_dir
        sync
        echo "Entering S4 test_resume (echo disk > /sys/power/state)..."
        echo disk > /sys/power/state 2>&1
        S4_RC=$?
        T1=$(date +%s)
        arm_hang_watchdog "post-3a" 75
        for wif in ${WIFI_UP_LIST}; do
            ip link set "$wif" up 2>/dev/null || true
        done
        echo "S4 test_resume exit code: ${S4_RC}, elapsed: $((T1 - T0))s"
        sync_out_dir
        write_efi_s4_breadcrumb "3A_POST_STATE_rc${S4_RC}"
        echo ">>> PHASE 3a S4 test_resume WOKE UP (rc=${S4_RC}, $((T1 - T0))s)! Verifying GPU/Audio/NVMe... <<<" > /dev/tty1 2>/dev/null || true
        sleep 2

        dump_sleep_snapshot "AFTER S4 test_resume ($((T1 - T0))s)"
        dump_deep_system_state "03-post-s4-3a"
        echo "=== POST-S4-3A NVIDIA-SMI ==="
        timeout 12 nvidia-smi 2>&1 || true
        sync_out_dir
        echo "=== POST-S4-3A NETWORK & NVME ==="
        ip -br addr 2>&1 || true
        nvme list 2>&1 || true

        echo "=== POST-S4-3A SWAPOFF / SWAPON VERIFICATION ==="
        SWAPOFF_RC=0
        timeout 15 swapoff /swapfile 2>&1 || SWAPOFF_RC=$?
        echo "swapoff /swapfile exit code: ${SWAPOFF_RC}"
        sync_out_dir
        if [ "${SWAPOFF_RC}" -eq 0 ]; then
            prepare_swapfile || true
            echo "Re-enabled /swapfile: SWAP_OFFSET=${SWAP_OFFSET} resume=$(cat /sys/power/resume 2>/dev/null) offset=$(cat /sys/power/resume_offset 2>/dev/null)"
        else
            echo "swapoff timed out/failed — capturing sysrq-w:"
            echo w > /proc/sysrq-trigger 2>/dev/null || true
            sleep 1
        fi

        if [ "${S4_RC}" -eq 0 ] && [ "${SWAPOFF_RC}" -eq 0 ]; then
            echo "STAGE_3A_RESULT=PASS (S4_RC=0, SWAPOFF_RC=0)"
            write_efi_s4_breadcrumb "3A_PASS"
        else
            echo "STAGE_3A_RESULT=FAIL (S4_RC=${S4_RC}, SWAPOFF_RC=${SWAPOFF_RC})"
            write_efi_s4_breadcrumb "3A_FAIL_s4_${S4_RC}_sw_${SWAPOFF_RC}"
        fi

        echo "=== POST-S4-3A DMESG DELTA ==="
        dmesg -T 2>/dev/null | tail -n +$((DMESG_PRE_S4 + 1)) || dmesg | tail -n 300
    } > "$EXT4_OUT/09a-s4-test-resume.txt" 2>&1
    disarm_hang_watchdog
    sync_out_dir

    if grep -q '^STAGE_3A_RESULT=PASS' "$EXT4_OUT/09a-s4-test-resume.txt" 2>/dev/null; then
        S4_STAGE3A_OK=1
    fi

    dmesg -T > "$EXT4_OUT/02-dmesg-post-test.log" 2>&1 || true
    build_summary
    say "Phase 3a (S4 test_resume) complete (OK=${S4_STAGE3A_OK})! Flushing logs to ESP..."
    mirror_to_esp || true

    if grep -q 'swapoff /swapfile exit code: [^0]' "$EXT4_OUT/09a-s4-test-resume.txt" 2>/dev/null; then
        say "swapoff blocked in Phase 3a; forcing direct kernel reboot back to Windows (skipping systemd swapoff)..."
        sync_out_dir
        sync
        echo s > /proc/sysrq-trigger 2>/dev/null || true
        echo u > /proc/sysrq-trigger 2>/dev/null || true
        sleep 1
        reboot -f -f 2>/dev/null || echo b > /proc/sysrq-trigger 2>/dev/null || true
        exit 0
    fi
fi

# ---------------------------------------------------------------------------
# 7c. Phase 3b: Automated REAL Cold-Reset S4 Hibernation (disk=reboot)
#     Reboots through Surface UEFI -> GRUB -> initramfs local-premount/resume ->
#     swsusp_arch_resume(), wakes right here, verifies GPU/Audio/NVMe swapoff,
#     saves logs to ESP, and reboots back to Windows!
# ---------------------------------------------------------------------------
if [ "${RUN_S4_REAL_REBOOT:-1}" = "1" ] && [ "${SWAP_READY}" = "1" ] && \
   { [ "${RUN_S4_TEST_RESUME:-1}" = "0" ] || [ "${S4_STAGE3A_OK}" = "1" ]; }; then

    prepare_swapfile || true
    LINUX_BOOTNUM="$(python3 - <<'PYEOF'
import re
import subprocess

out = ""
for cmd in (["efibootmgr", "-v"], ["efibootmgr"]):
    try:
        res = subprocess.run(cmd, capture_output=True, text=True)
        if res.stdout:
            out = res.stdout
            break
    except Exception:
        pass

for line in out.splitlines():
    m = re.match(r"^Boot([0-9A-Fa-f]{4})\*?\s+(.*)$", line)
    if m and re.search(r"grubaa64\.efi|slu-n1x|Surface Laptop Ultra Linux", m.group(2), re.I):
        print(m.group(1))
        break
PYEOF
)"

    GRUB_OK=0
    if [ -n "${ROOT_UUID}" ] && [ -n "${SWAP_OFFSET}" ] && update_grub_s4_cmdline "${ROOT_UUID}" "${SWAP_OFFSET}" "1"; then
        GRUB_OK=1
    fi

    BOOTNEXT_OK=0
    if [ "${GRUB_OK}" = "1" ] && [ -n "${LINUX_BOOTNUM}" ]; then
        if efibootmgr -n "${LINUX_BOOTNUM}" >/dev/null 2>&1; then
            if efibootmgr 2>/dev/null | grep -qi "BootNext: ${LINUX_BOOTNUM}"; then
                BOOTNEXT_OK=1
            fi
        fi
    fi

    if [ "${BOOTNEXT_OK}" = "1" ]; then
        {
            echo ""
            echo "================================================================"
            echo "  PHASE 3b: REAL COLD-RESET S4 HIBERNATION (disk=reboot)"
            echo "================================================================"
            echo "  BootNext=${LINUX_BOOTNUM} | resume=UUID=${ROOT_UUID} offset=${SWAP_OFFSET}"
            echo "  Laptop will save RAM, REBOOT through Surface UEFI, auto-resume"
            echo "  into Linux, verify GPU/Audio/NVMe, and reboot to Windows."
            echo "  >>> HANDS-FREE: DO NOT PRESS ANY BUTTONS! <<<"
            echo "================================================================"
            echo ""
        } | tee -a "$EXT4_OUT/00-progress.log" > /dev/tty1 2>/dev/null || true
        sleep 2

        dump_deep_system_state "04-pre-s4-3b"
        mirror_to_esp || true
        echo "${RUN_ID}" > "$S4_PENDING_SENTINEL"
        # Ensure ESP is completely unmounted before snapshot!
        if mountpoint -q "$ESP_MOUNT"; then
            umount "$ESP_MOUNT" 2>/dev/null || true
        fi
        sync_out_dir
        sync

        {
            echo "=== PHASE 3b: REAL COLD-RESET S4 HIBERNATION (disk=reboot + UEFI/GRUB/initramfs) ==="
            echo "LINUX_BOOTNUM=${LINUX_BOOTNUM} ROOT_DEV=${ROOT_DEV} ROOT_UUID=${ROOT_UUID} MAJ:MIN=${DEV_MAJ_MIN} SWAP_OFFSET=${SWAP_OFFSET}"
            efibootmgr 2>&1 || true
            dump_sleep_snapshot "BEFORE REAL COLD-BOOT S4 HIBERNATE"
            DMESG_PRE_REAL=$(dmesg | wc -l)
            T_REAL0=$(date +%s)

            echo none > /sys/power/pm_test 2>/dev/null || true
            echo reboot > /sys/power/disk 2>&1 || true
            WIFI_REAL_UP_LIST=""
            for wdev in /sys/class/net/wl*; do
                [ -e "$wdev" ] || continue
                wif="$(basename "$wdev")"
                if ip link show "$wif" 2>/dev/null | grep -q "<.*UP.*>"; then
                    WIFI_REAL_UP_LIST="${WIFI_REAL_UP_LIST} ${wif}"
                    ip link set "$wif" down 2>/dev/null || true
                fi
            done
            echo "Entering REAL S4 Hibernation (disk=reboot)..."
            sync_out_dir
            sync
            echo disk > /sys/power/state 2>&1
            REAL_S4_RC=$?
            T_REAL1=$(date +%s)

            # Control returns right here after UEFI -> GRUB -> initramfs -> swsusp_arch_resume()!
            arm_hang_watchdog "post-3b" 75
            for wif in ${WIFI_REAL_UP_LIST}; do
                ip link set "$wif" up 2>/dev/null || true
            done
            rm -f "$S4_PENDING_SENTINEL"
            if [ "${REAL_S4_RC}" -ne 0 ]; then
                efibootmgr -N >/dev/null 2>&1 || true
            fi
            echo "REAL cold-boot S4 hibernate exit code: ${REAL_S4_RC}, wall elapsed across UEFI reboot: $((T_REAL1 - T_REAL0))s"
            sync_out_dir
            write_efi_s4_breadcrumb "3B_POST_COLD_RESUME_rc${REAL_S4_RC}"
            sync

            printf '\033[2J\033[H' > /dev/tty1 2>/dev/null || true
            echo ">>> PHASE 3b REAL COLD-BOOT S4 RESUMED (rc=${REAL_S4_RC}, $((T_REAL1 - T_REAL0))s)! Verifying GPU/Audio/NVMe... <<<" > /dev/tty1 2>/dev/null || true
            sleep 2

            dump_sleep_snapshot "AFTER REAL COLD-BOOT S4 RESUME ($((T_REAL1 - T_REAL0))s)"
            dump_deep_system_state "05-post-s4-3b"
            echo "=== POST-S4-3B NVIDIA-SMI ==="
            NV3B_RC=0
            NV3B_OUT="$(timeout 12 nvidia-smi 2>&1)" || NV3B_RC=$?
            echo "${NV3B_OUT}"
            if printf '%s\n' "${NV3B_OUT}" | grep -q 'ERR!'; then
                NV3B_RC=99
            fi
            EDP3B_STATUS="$(cat /sys/class/drm/card0-eDP-1/status 2>/dev/null || echo unknown)"
            EDP3B_ENABLED="$(cat /sys/class/drm/card0-eDP-1/enabled 2>/dev/null || echo unknown)"
            echo "POST-S4-3B GPU CHECK: NV3B_RC=${NV3B_RC} card0-eDP-1=${EDP3B_STATUS}/${EDP3B_ENABLED}"
            {
                echo "================================================================"
                echo "  PHASE 3b COLD-BOOT S4 RESUME GPU & DISPLAY VERIFICATION"
                echo "  card0-eDP-1: status=${EDP3B_STATUS} enabled=${EDP3B_ENABLED} | nvidia-smi rc=${NV3B_RC}"
                echo "================================================================"
                printf '%s\n' "${NV3B_OUT}" | head -n 16
            } > /dev/tty1 2>/dev/null || true
            sync_out_dir
            echo "=== POST-S4-3B NETWORK & NVME ==="
            ip -br addr 2>&1 || true
            nvme list 2>&1 || true

            echo "=== POST-S4-3B SWAPOFF / SWAPON VERIFICATION ==="
            SWAPOFF_REAL_RC=0
            timeout 15 swapoff /swapfile 2>&1 || SWAPOFF_REAL_RC=$?
            echo "swapoff /swapfile exit code: ${SWAPOFF_REAL_RC}"
            sync_out_dir
            if [ "${SWAPOFF_REAL_RC}" -eq 0 ]; then
                prepare_swapfile || true
                echo "Re-enabled /swapfile ready for future systemctl hibernate: SWAP_OFFSET=${SWAP_OFFSET}"
            else
                echo "swapoff timed out/failed — capturing sysrq-w:"
                echo w > /proc/sysrq-trigger 2>/dev/null || true
                sleep 1
            fi

            if [ "${REAL_S4_RC}" -eq 0 ] && [ "${SWAPOFF_REAL_RC}" -eq 0 ] && \
               [ "${NV3B_RC}" -eq 0 ] && [ "${EDP3B_STATUS}" = "connected" ]; then
                echo "STAGE_3B_RESULT=PASS (REAL_S4_RC=0, SWAPOFF_REAL_RC=0, NV3B_RC=0, EDP=${EDP3B_STATUS})"
                write_efi_s4_breadcrumb "3B_PASS_ALL_DONE"
            else
                echo "STAGE_3B_RESULT=FAIL (REAL_S4_RC=${REAL_S4_RC}, SWAPOFF_REAL_RC=${SWAPOFF_REAL_RC}, NV3B_RC=${NV3B_RC}, EDP=${EDP3B_STATUS})"
                write_efi_s4_breadcrumb "3B_FAIL_s4_${REAL_S4_RC}_sw_${SWAPOFF_REAL_RC}_nv_${NV3B_RC}"
            fi

            echo "=== POST-S4-3B DMESG DELTA ==="
            dmesg -T 2>/dev/null | tail -n +$((DMESG_PRE_REAL + 1)) || dmesg | tail -n 350
        } > "$EXT4_OUT/09b-s4-real-hibernate.txt" 2>&1
        disarm_hang_watchdog
        journalctl -b -p warning..emerg --no-pager > "$EXT4_OUT/10-warnings-and-errors.log" 2>&1 || true
        sync_out_dir

        rm -f "$S4_PENDING_SENTINEL"
        update_grub_s4_cmdline "${ROOT_UUID}" "${SWAP_OFFSET}" "5" || true
        dmesg -T > "$EXT4_OUT/02-dmesg-post-test.log" 2>&1 || true
        build_summary
        say "Phase 3b (REAL cold-boot S4 hibernate + UEFI resume) COMPLETE! Flushing logs to ESP..."
        mirror_to_esp || true
    else
        {
            echo "=== PHASE 3b SKIPPED: Could not stage BootNext / grub.cfg ==="
            echo "GRUB_OK=${GRUB_OK} LINUX_BOOTNUM=${LINUX_BOOTNUM} BOOTNEXT_OK=${BOOTNEXT_OK}"
            efibootmgr -v 2>&1 || efibootmgr 2>&1 || true
            echo "STAGE_3B_RESULT=SKIPPED_BOOTNEXT"
        } > "$EXT4_OUT/09b-s4-real-hibernate.txt" 2>&1
        update_grub_s4_cmdline "${ROOT_UUID}" "${SWAP_OFFSET}" "5" || true
        build_summary
        mirror_to_esp || true
    fi
fi

# ---------------------------------------------------------------------------
# 8. Build Final SUMMARY.md Scorecard & Mirror to ESP
# ---------------------------------------------------------------------------
build_summary
say "Copying final logs to ESP (${ESP_OUT})..."
if mirror_to_esp; then
    say "Final logs mirrored cleanly to ESP: \\slu-n1x-logs\\${RUN_ID}\\"
else
    say "WARNING: Could not mount ESP; logs remain in ${EXT4_OUT}"
fi

cat "$EXT4_OUT/SUMMARY.md" > /dev/tty1 2>/dev/null || cat "$EXT4_OUT/SUMMARY.md"
say "Test run ${RUN_ID} complete!"

if [ "${AUTO_REBOOT}" = "1" ]; then
    say "Auto-rebooting back to Windows in ${AUTO_REBOOT_DELAY_SEC}s (Ctrl+C or touch /run/no-autoreboot to stay in Linux)..."
    sleep "${AUTO_REBOOT_DELAY_SEC}"
    if [ ! -e /run/no-autoreboot ]; then
        sync
        systemctl reboot
    fi
fi
