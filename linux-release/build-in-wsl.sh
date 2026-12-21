#!/usr/bin/env bash
# End-to-end reproducible Surface Laptop Ultra (2115) + NVIDIA N1X ARM64 Linux builder.
# Run inside the ephemeral WSL2 ARM64 builder (`slu-n1x-builder`):
#   wsl.exe -d slu-n1x-builder -- bash /mnt/c/Users/<user>/github/slu-n1x-fw-drivers/linux-release/build-in-wsl.sh
#
# Outputs (staged under $WIN_WORK for Windows flashing & ESP install):
#   - $WIN_WORK/slu-rootfs.img                       (4 GiB ext4 image; auto-expands to full partition on first boot)
#   - $WIN_WORK/esp-stage/EFI/slu-n1x/grubaa64.efi   (standalone ARM64 GRUB with embedded memdisk modules)
#   - $WIN_WORK/esp-stage/EFI/slu-n1x/grub.cfg       (boot menu with 2x TER16x32 font & Windows chainload)
#   - $WIN_WORK/esp-stage/EFI/slu-n1x/vmlinuz        (7.0.14-slu-n1x kernel Image)
#   - $WIN_WORK/esp-stage/EFI/slu-n1x/initrd.img     (initramfs for 7.0.14-slu-n1x)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="${REPO:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
WIN_WORK="${WIN_WORK:-$(cd "${REPO}/.." && pwd)/n1x-ubuntu-src}"
UBUNTU_TAR="${WIN_WORK}/ubuntu-base-26.04.1-base-arm64.tar.gz"
KERNEL_TAR="${WIN_WORK}/nv-kernels-26.04-bos.tar.gz"
STAGE="${WIN_WORK}/esp-stage/EFI/slu-n1x"
WIN_IMG="${WIN_WORK}/slu-rootfs.img"

BUILD_ROOT="/root/slu-build"
KSRC="${BUILD_ROOT}/linux-n1x"
CARVEOUT_DIR="${BUILD_ROOT}/carveout-mod"
NVSRC="${BUILD_ROOT}/nvidia-620.73.04"
IMG="${BUILD_ROOT}/slu-rootfs.img"
MNT="/mnt/slu-target"
JOBS="$(nproc)"
LOOP_DEV=""

cleanup() {
    set +e
    for d in dev/pts dev proc sys run; do
        mountpoint -q "${MNT}/${d}" && umount -lf "${MNT}/${d}"
    done
    mountpoint -q "${MNT}" && umount -lf "${MNT}"
    if [ -n "${LOOP_DEV}" ]; then
        losetup -d "${LOOP_DEV}" 2>/dev/null || true
    fi
}
trap cleanup EXIT

for f in "${UBUNTU_TAR}" "${KERNEL_TAR}"; do
    if [ ! -f "$f" ]; then
        echo "ERROR: Required archive missing: $f" >&2
        exit 1
    fi
done

echo "=== [1/9] Installing build dependencies inside WSL2 ARM64 builder ==="
export DEBIAN_FRONTEND=noninteractive
if [ -f /etc/apt/sources.list.d/ubuntu.sources ]; then
    sed -i 's/^Components: main$/Components: main restricted universe multiverse/' /etc/apt/sources.list.d/ubuntu.sources || true
fi
apt-get update -qq
apt-get install -y -qq --no-install-recommends \
    build-essential bc bison flex libssl-dev libelf-dev dwarves \
    python3 patch cpio kmod rsync ca-certificates \
    e2fsprogs dosfstools util-linux initramfs-tools \
    grub-efi-arm64-bin \
    nvidia-kernel-source-620-open nvidia-firmware-620-620.73.04

echo "=== [2/9] Extracting NVIDIA/NV-Kernels (26.04_linux-nvidia-bos) & applying patches 0001-0023 ==="
mkdir -p "${BUILD_ROOT}" "${MNT}" "${STAGE}"
if [ ! -d "${KSRC}/drivers" ]; then
    rm -rf "${KSRC}"
    mkdir -p "${KSRC}"
    tar -xzf "${KERNEL_TAR}" -C "${KSRC}" --strip-components=1
fi

cd "${KSRC}"
for p in "${REPO}"/linux-release/patches/00{01,02,03,04,05,06,07,08,09,10,12,13,14,15,16,18,19,20,21,22,23,24,25,26,27,28,29,31,32,33,34}-*.patch; do
    [ -f "$p" ] || continue
    echo "Applying $(basename "$p")..."
    patch -p1 --fuzz=0 --forward --batch --dry-run < "$p" >/dev/null 2>&1 && patch -p1 --fuzz=0 --forward --batch < "$p" || \
        echo "  (already applied: $(basename "$p"))"
done

# Ensure Microsoft Surface Laptop Ultra DMI entry exists in drivers/acpi/osi.c
python3 - <<'PYEOF'
from pathlib import Path
p = Path("/root/slu-build/linux-n1x/drivers/acpi/osi.c")
src = p.read_text()
if "Microsoft Surface Laptop Ultra" not in src:
    anchor = "static const struct dmi_system_id acpi_osi_dmi_table[] __initconst = {\n"
    entry = """\t{
\t.callback = dmi_disable_osi_win11_22h2,
\t.ident = "Microsoft Surface Laptop Ultra",
\t.matches = {
\t\tDMI_MATCH(DMI_SYS_VENDOR, "Microsoft Corporation"),
\t\tDMI_MATCH(DMI_PRODUCT_NAME, "Microsoft Surface Laptop Ultra"),
\t\t},
\t},
"""
    assert anchor in src, "acpi_osi_dmi_table anchor not found in drivers/acpi/osi.c"
    p.write_text(src.replace(anchor, anchor + entry, 1))
    print("Added Microsoft Surface Laptop Ultra DMI entry to drivers/acpi/osi.c")
PYEOF

echo "=== [3/9] Configuring kernel (7.0.14-slu-n1x) ==="
if [ ! -f .config ] || ! grep -q '^CONFIG_DEVICE_PRIVATE=y' .config; then
    make defconfig
fi
scripts/config --set-str LOCALVERSION "-slu-n1x"
scripts/config \
    --enable ARM64_4K_PAGES \
    --disable ARM64_64K_PAGES \
    --disable ARM64_16K_PAGES \
    --enable ACPI \
    --enable EFI \
    --enable EFI_STUB \
    --enable HIBERNATION \
    --enable PM_DEBUG \
    --enable EFI_VARS_PSTORE \
    --enable ACPI_TAD \
    --enable ARM_SMMU_V3 \
    --enable ARM_FFA_TRANSPORT \
    --enable TCG_TPM \
    --enable TCG_CRB \
    --enable TCG_CRB_FFA \
    --enable ARM_SBSA_WATCHDOG \
    --enable ARM_SCMI_PROTOCOL \
    --enable ARM_SCMI_POWER_DOMAIN \
    --enable ACPI_CPPC_CPUFREQ \
    --enable MEMORY_HOTPLUG \
    --enable MEMORY_HOTREMOVE \
    --enable SPARSEMEM_VMEMMAP \
    --enable ZONE_DEVICE \
    --enable DEVICE_PRIVATE \
    --enable AUTOFS_FS \
    --enable TMPFS_POSIX_ACL \
    --enable EXT4_FS \
    --enable VFAT_FS \
    --enable NLS_CODEPAGE_437 \
    --enable NLS_ISO8859_1 \
    --enable CGROUPS \
    --enable MEMCG \
    --enable BLK_CGROUP \
    --enable BPF_SYSCALL \
    --enable CGROUP_BPF \
    --enable USER_NS \
    --enable OVERLAY_FS \
    --enable SECCOMP \
    --enable FW_LOADER_COMPRESS \
    --enable FW_LOADER_COMPRESS_ZSTD \
    --enable DRM \
    --enable DRM_SIMPLEDRM \
    --disable DRM_V3D \
    --enable FB_EFI \
    --enable FRAMEBUFFER_CONSOLE \
    --enable FONTS \
    --enable SERIAL_8250 \
    --enable SERIAL_8250_CONSOLE \
    --enable SERIAL_8250_MT6577 \
    --enable SERIAL_DEV_BUS \
    --enable SERIAL_DEV_CTRL_TTYPORT \
    --enable I2C \
    --enable I2C_CHARDEV \
    --enable I2C_MT65XX \
    --enable SPI \
    --enable SPI_MT65XX \
    --enable PINCTRL_MT8901 \
    --enable MTK_SSPM_CI \
    --enable MTK_POWER_WRAP \
    --enable MTK_SCP_ACPI \
    --enable BLK_DEV_NVME \
    --enable NVME_CORE \
    --enable USB_XHCI_HCD \
    --enable USB_XHCI_PLATFORM \
    --enable USB_XHCI_MTK \
    --enable USB_XHCI_MTK_V2 \
    --enable USB4 \
    --module USB4_PLATFORM_NHI \
    --enable TYPEC \
    --enable TYPEC_UCSI \
    --enable UCSI_ACPI \
    --module UCSI_SURFACE_HID \
    --enable HIDRAW \
    --module SPI_HID \
    --module SPI_HID_ACPI \
    --enable HID_GENERIC \
    --enable HID_HAPTIC \
    --module HID_MICROSOFT \
    --enable I2C_HID \
    --enable I2C_HID_ACPI \
    --enable HID_MULTITOUCH \
    --enable INPUT_EVDEV \
    --enable SURFACE_PLATFORMS \
    --enable SURFACE_AGGREGATOR_BUS \
    --module SURFACE_AGGREGATOR \
    --module SURFACE_AGGREGATOR_REGISTRY \
    --module SURFACE_AGGREGATOR_HUB \
    --module SURFACE_AGGREGATOR_CDEV \
    --module SURFACE_AGGREGATOR_TABLET_SWITCH \
    --module SURFACE_PLATFORM_PROFILE \
    --module SURFACE_HOTPLUG \
    --module SURFACE_HID \
    --module SURFACE_KBD \
    --module BATTERY_SURFACE \
    --module CHARGER_SURFACE \
    --module SENSORS_SURFACE_FAN \
    --module SENSORS_SURFACE_TEMP \
    --module INPUT_SOC_BUTTON_ARRAY \
    --enable CFG80211 \
    --enable MAC80211 \
    --module MT76_CORE \
    --module MT7925E \
    --enable BT \
    --module BT_HCIBTUSB \
    --enable BT_HCIBTUSB_MTK \
    --module BT_MTK \
    --module MISC_RTSX_PCI \
    --module MMC_REALTEK_PCI \
    --enable SOUND \
    --enable SND \
    --enable SND_SOC \
    --module SOUNDWIRE \
    --module SOUNDWIRE_MTK \
    --module SOUNDWIRE_MTK_MT8901_CLK \
    --module SND_SOC_MT8901 \
    --module SND_SOC_MT8901_LEGACY_SDW_MACH \
    --module SND_SOC_RT721_SDCA_SDW \
    --module SND_SOC_RT1320_SDW \
    --module SND_HDA_TEGRA \
    --disable DEBUG_INFO \
    --enable DEBUG_INFO_NONE \
    --disable DEBUG_INFO_BTF
make olddefconfig

# Note: scripts/config ignores lowercase 'x' in FONT_TER16x32; set directly in .config!
sed -i 's/# CONFIG_FONT_TER16x32 is not set/CONFIG_FONT_TER16x32=y/' .config
make olddefconfig
for sym in CONFIG_HIBERNATION=y CONFIG_DEVICE_PRIVATE=y CONFIG_ZONE_DEVICE=y CONFIG_FONT_TER16x32=y CONFIG_PINCTRL_MT8901=y CONFIG_MTK_POWER_WRAP=y CONFIG_BLK_DEV_NVME=y CONFIG_HIDRAW=y CONFIG_UCSI_SURFACE_HID=m CONFIG_HID_MICROSOFT=m; do
    grep -q "^${sym}$" .config || { echo "FATAL: Missing required Kconfig ${sym}" >&2; exit 1; }
done
grep -E '^(CONFIG_HIBERNATION|CONFIG_FONTS|CONFIG_FONT_TER16x32|CONFIG_PM_DEBUG|CONFIG_DEVICE_PRIVATE|CONFIG_USB_XHCI_MTK_V2|CONFIG_SOUNDWIRE_MTK_MT8901_CLK)=' .config

echo "=== [4/9] Building kernel Image & modules (-j${JOBS}) ==="
make -j"${JOBS}" Image modules
KREL="$(cat include/config/kernel.release)"
echo "Built kernel release: ${KREL}"

echo "=== [5/9] Building dynamic IORT RMR carveout module (slu_n1x_carveout.ko) ==="
rm -rf "${CARVEOUT_DIR}"
mkdir -p "${CARVEOUT_DIR}"
cp -f "${REPO}/linux-release/modules/slu_n1x_carveout.c" "${CARVEOUT_DIR}/"
cp -f "${REPO}/linux-release/modules/Makefile" "${CARVEOUT_DIR}/"
sed -i 's/\r$//' "${CARVEOUT_DIR}/slu_n1x_carveout.c" "${CARVEOUT_DIR}/Makefile"
make -C "${KSRC}" M="${CARVEOUT_DIR}" modules

echo "=== [6/9] Patching & building nvidia-open 620.73.04 for GB20B (0x2E03) ==="
rm -rf "${NVSRC}"
cp -a /usr/src/nvidia-620.73.04 "${NVSRC}"
rm -f "${NVSRC}/nvidia/nv-kernel.o"
patch -d "${NVSRC}" -p1 --fuzz=0 --forward --batch < "${REPO}/linux-release/patches/0017-nvidia-620-gb20b-suspend-and-shutdown.patch"
patch -d "${NVSRC}" -p1 --fuzz=0 --forward --batch < "${REPO}/linux-release/patches/0030-nvidia-620-drm-usbc-dp-hotplug-and-oled-backlight.patch"
# Disable unused CXL conftest when CONFIG_CXL_BUS is not enabled
python3 - <<'PYEOF'
from pathlib import Path
p = Path("/root/slu-build/nvidia-620.73.04/conftest.sh")
src = p.read_text()
old = "        cxl_init_supported)\n"
new = "        cxl_init_supported)\n            echo '#undef NV_CXL_INIT_SUPPORTED'\n            return\n"
if "echo '#undef NV_CXL_INIT_SUPPORTED'" not in src and old in src:
    p.write_text(src.replace(old, new, 1))
PYEOF
make -C "${NVSRC}" -j"${JOBS}" \
    SYSSRC="${KSRC}" SYSOUT="${KSRC}" KERNEL_UNAME="${KREL}" \
    TARGET_ARCH=aarch64 NV_VERBOSE=0 modules

echo "=== [7/9] Building 4 GiB ext4 rootfs image & populating Ubuntu 26.04.1 ARM64 ==="
rm -f "${IMG}"
truncate -s 4G "${IMG}"
mkfs.ext4 -F -L SLU-N1X-LINUX -O ^orphan_file,^metadata_csum_seed "${IMG}"
ROOT_UUID="$(blkid -s UUID -o value "${IMG}")"
LOOP_DEV="$(losetup -f --show "${IMG}")"
mount "${LOOP_DEV}" "${MNT}"

tar -xzf "${UBUNTU_TAR}" -C "${MNT}"
mkdir -p "${MNT}/boot" "${MNT}/boot/efi" "${MNT}/lib/modules/${KREL}/extra/nvidia" "${MNT}/lib/firmware/nvidia/620.73.04"
cp -f "${KSRC}/arch/arm64/boot/Image" "${MNT}/boot/vmlinuz-${KREL}"
cp -f "${KSRC}/.config" "${MNT}/boot/config-${KREL}"
cp -f "${KSRC}/System.map" "${MNT}/boot/System.map-${KREL}"
make -C "${KSRC}" INSTALL_MOD_PATH="${MNT}" INSTALL_MOD_STRIP=1 modules_install >/dev/null
cp -f "${CARVEOUT_DIR}/slu_n1x_carveout.ko" "${MNT}/lib/modules/${KREL}/extra/"
cp -f "${NVSRC}"/*.ko "${MNT}/lib/modules/${KREL}/extra/nvidia/"
cp -f /lib/firmware/nvidia/620.73.04/* "${MNT}/lib/firmware/nvidia/620.73.04/"

echo "slu-n1x-linux" > "${MNT}/etc/hostname"
cat > "${MNT}/etc/hosts" <<'EOF'
127.0.0.1 localhost
127.0.1.1 slu-n1x-linux
::1 localhost ip6-localhost ip6-loopback
EOF
cat > "${MNT}/etc/fstab" <<EOF
UUID=${ROOT_UUID} / ext4 errors=remount-ro 0 1
/dev/nvme0n1p1 /boot/efi vfat umask=0077,nofail 0 2
EOF

mkdir -p "${MNT}/etc/modules-load.d" "${MNT}/etc/modprobe.d" \
         "${MNT}/etc/libinput" \
         "${MNT}/etc/systemd/sleep.conf.d" "${MNT}/etc/systemd/logind.conf.d" \
         "${MNT}/etc/systemd/system/getty@tty1.service.d" "${MNT}/usr/local/sbin"

# Elan haptic touchpad (04F3:3358) pressurepad quirk & internal keyboard pairing for libinput
cat > "${MNT}/etc/libinput/local-overrides.quirks" <<'EOF'
# Microsoft Surface Laptop Ultra (N1X) input quirks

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
EOF

# Break systemd ordering cycle between nvidia-persistenced and systemd-backlight@backlight:nvidia_0
cat > "${MNT}/etc/systemd/system/nvidia-persistenced.service" <<'EOF'
[Unit]
Description=NVIDIA Persistence Daemon
Wants=syslog.target
StopWhenUnneeded=true

[Service]
Type=forking
ExecStart=/usr/bin/nvidia-persistenced --user nvidia-persistenced --no-persistence-mode --verbose
ExecStopPost=/bin/rm -rf /var/run/nvidia-persistenced
EOF

cat > "${MNT}/etc/modules-load.d/slu-n1x.conf" <<'EOF'
slu_n1x_carveout
surface_aggregator
surface_aggregator_registry
surface_aggregator_hub
surface_hid
surface_kbd
surface_battery
surface_charger
surface_fan
surface_temp
surface_platform_profile
ucsi_surface_hid
thunderbolt_platform
hid_microsoft
EOF

cat > "${MNT}/etc/modprobe.d/slu-n1x-nvidia-stage.conf" <<'EOF'
blacklist nvidia
blacklist nvidia_modeset
blacklist nvidia_drm
blacklist nvidia_uvm
blacklist nouveau
EOF

cat > "${MNT}/etc/modprobe.d/slu-n1x-nvidia-opts.conf" <<'EOF'
options nvidia NVreg_OpenRmEnableUnsupportedGpus=1 NVreg_RegistryDwords="RMSkipACPIBattCap=1"
options nvidia_drm modeset=1 fbdev=1
EOF

cat > "${MNT}/etc/systemd/sleep.conf.d/10-slu-n1x-s2idle.conf" <<'EOF'
[Sleep]
MemorySleepMode=s2idle
EOF

mkdir -p "${MNT}/lib/systemd/system-sleep"
cat > "${MNT}/lib/systemd/system-sleep/10-slu-mt7925e" <<'EOF'
#!/bin/sh
case "$1/$2" in
    pre/hibernate|pre/hybrid-sleep)
        for dev in /sys/class/net/wl*; do
            [ -e "$dev" ] || continue
            iface="$(basename "$dev")"
            if ip link show "$iface" 2>/dev/null | grep -q "state UP\|<.*UP.*>"; then
                echo "$iface" > "/run/slu-wifi-was-up-${iface}"
                ip link set "$iface" down 2>/dev/null || true
            fi
        done
        ;;
    post/hibernate|post/hybrid-sleep)
        for f in /run/slu-wifi-was-up-*; do
            [ -f "$f" ] || continue
            iface="$(cat "$f" 2>/dev/null)"
            rm -f "$f"
            [ -n "$iface" ] && ip link set "$iface" up 2>/dev/null || true
        done
        ;;
esac
exit 0
EOF
chmod 0755 "${MNT}/lib/systemd/system-sleep/10-slu-mt7925e"

cat > "${MNT}/etc/systemd/logind.conf.d/10-slu-autotest.conf" <<'EOF'
[Login]
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
HandleLidSwitchDocked=ignore
EOF

cat > "${MNT}/etc/systemd/system/getty@tty1.service.d/noclear.conf" <<'EOF'
[Service]
TTYVTDisallocate=no
EOF

# Online ext4 rootfs expansion on first boot
cat > "${MNT}/usr/local/sbin/slu-n1x-resizefs.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
ROOT_DEV="$(findmnt -n -o SOURCE /)"
if [ -b "${ROOT_DEV}" ]; then
    resize2fs "${ROOT_DEV}" || true
    touch /var/lib/slu-n1x-resized
fi
EOF
chmod +x "${MNT}/usr/local/sbin/slu-n1x-resizefs.sh"

cat > "${MNT}/etc/systemd/system/slu-n1x-resizefs.service" <<'EOF'
[Unit]
Description=Expand Surface Laptop Ultra Linux ext4 rootfs to fill partition
DefaultDependencies=no
After=systemd-remount-fs.service
Before=local-fs.target slu-n1x-autotest.service
ConditionPathExists=!/var/lib/slu-n1x-resized

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/slu-n1x-resizefs.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

cp -f "${REPO}/linux-release/autotest/slu-n1x-autotest.sh" "${MNT}/usr/local/sbin/slu-n1x-autotest.sh"
cp -f "${REPO}/linux-release/autotest/slu-n1x-autotest.service" "${MNT}/etc/systemd/system/slu-n1x-autotest.service"
sed -i 's/\r$//' "${MNT}/usr/local/sbin/slu-n1x-autotest.sh" "${MNT}/etc/systemd/system/slu-n1x-autotest.service"
chmod +x "${MNT}/usr/local/sbin/slu-n1x-autotest.sh"
chmod 0644 "${MNT}/etc/systemd/system/slu-n1x-autotest.service"

cat > "${MNT}/etc/slu-n1x-autotest.conf" <<'EOF'
SETTLE_SEC=8
RUN_S4_NO_NVIDIA=0
RUN_LOAD_NVIDIA=1
RUN_HYBRID_SLEEP_TEST=0
RUN_S4_TEST_RESUME=1
RUN_S4_REAL_REBOOT=1
AUTO_REBOOT=1
AUTO_REBOOT_DELAY_SEC=8
EOF

mkdir -p "${MNT}/etc/initramfs-tools/scripts/local-premount"
cat > "${MNT}/etc/initramfs-tools/scripts/local-premount/00-slu-resume-offset" <<'EOF'
#!/bin/sh
PREREQ=""
prereqs()
{
    echo "$PREREQ"
}
case ${1:-} in
prereqs)
    prereqs
    exit 0
    ;;
esac

HAS_RESUME=0
if [ -w /sys/power/resume_offset ]; then
    for x in $(cat /proc/cmdline); do
        case "$x" in
        resume=*)
            HAS_RESUME=1
            ;;
        resume_offset=*)
            echo "${x#resume_offset=}" > /sys/power/resume_offset 2>/dev/null || true
            ;;
        esac
    done
fi

if [ "$HAS_RESUME" = "1" ] && [ -d /sys/firmware/efi/efivars ]; then
    grep -q ' /sys/firmware/efi/efivars efivarfs ' /proc/mounts 2>/dev/null || \
        mount -t efivarfs efivarfs /sys/firmware/efi/efivars 2>/dev/null || true
    EFIV="/sys/firmware/efi/efivars/SluInitrdPre-cfd19031-9937-4c72-9871-9072d83a9660"
    rm -f "$EFIV" 2>/dev/null || true
    {
        printf '\007\000\000\000'
        echo "STAGE=INITRD_PRE_RESUME"
        echo "CMDLINE=$(cat /proc/cmdline 2>/dev/null)"
        echo "RESUME=$(cat /sys/power/resume 2>/dev/null) OFFSET=$(cat /sys/power/resume_offset 2>/dev/null)"
        echo "GPU_PWR=$(cat /sys/bus/pci/devices/000f:01:00.0/power_state 2>/dev/null) EN=$(cat /sys/bus/pci/devices/000f:01:00.0/enable 2>/dev/null)"
        ls -l /dev/nvme* 2>/dev/null || true
        echo "---DMESG---"
        dmesg 2>/dev/null | tail -n 25 || true
    } | head -c 3200 > /run/slu-initrd-pre.bin 2>/dev/null || true
    dd if=/run/slu-initrd-pre.bin of="$EFIV" bs=4096 count=1 2>/dev/null || true
fi
exit 0
EOF
chmod +x "${MNT}/etc/initramfs-tools/scripts/local-premount/00-slu-resume-offset"

cat > "${MNT}/etc/initramfs-tools/scripts/local-premount/zz-slu-post-resume" <<'EOF'
#!/bin/sh
PREREQ="resume"
prereqs()
{
    echo "$PREREQ"
}
case ${1:-} in
prereqs)
    prereqs
    exit 0
    ;;
esac

if grep -q 'resume=' /proc/cmdline 2>/dev/null && [ -d /sys/firmware/efi/efivars ]; then
    grep -q ' /sys/firmware/efi/efivars efivarfs ' /proc/mounts 2>/dev/null || \
        mount -t efivarfs efivarfs /sys/firmware/efi/efivars 2>/dev/null || true
    EFIV="/sys/firmware/efi/efivars/SluInitrdFallback-cfd19031-9937-4c72-9871-9072d83a9660"
    rm -f "$EFIV" 2>/dev/null || true
    {
        printf '\007\000\000\000'
        echo "STAGE=INITRD_POST_RESUME_FALLBACK (software_resume did not jump)"
        echo "RESUME=$(cat /sys/power/resume 2>/dev/null) OFFSET=$(cat /sys/power/resume_offset 2>/dev/null)"
        echo "---DMESG---"
        dmesg 2>/dev/null | grep -iE 'hibernat|swsusp|PM:|nvme|resume' | tail -n 35 || dmesg 2>/dev/null | tail -n 30 || true
    } | head -c 3200 > /run/slu-initrd-post.bin 2>/dev/null || true
    dd if=/run/slu-initrd-post.bin of="$EFIV" bs=4096 count=1 2>/dev/null || true
fi
exit 0
EOF
chmod +x "${MNT}/etc/initramfs-tools/scripts/local-premount/zz-slu-post-resume"

cp -f /etc/resolv.conf "${MNT}/etc/resolv.conf"
if [ -f "${MNT}/etc/apt/sources.list.d/ubuntu.sources" ]; then
    sed -i 's/^Components: main$/Components: main restricted universe multiverse/' "${MNT}/etc/apt/sources.list.d/ubuntu.sources" || true
fi
for d in dev dev/pts proc sys run; do
    mkdir -p "${MNT}/${d}"
    mount --bind "/${d}" "${MNT}/${d}"
done

chroot "${MNT}" /usr/bin/env DEBIAN_FRONTEND=noninteractive INITRD=No KREL="${KREL}" bash -euxo pipefail <<'CHROOT_EOF'
apt-get update -qq
# Divert /usr/sbin/update-initramfs during apt-get so nvidia-kernel-common-620.postinst
# does not attempt to build an initrd for WSL2's host uname -r before initramfs-tools is configured.
dpkg-divert --local --rename --add /usr/sbin/update-initramfs
ln -sf /bin/true /usr/sbin/update-initramfs
apt-get install -y -qq --no-install-recommends \
    systemd-sysv udev dbus initramfs-tools kmod sudo e2fsprogs dosfstools \
    network-manager iproute2 iw wireless-regdb rfkill bluez \
    openssh-server ca-certificates curl \
    pciutils usbutils acpica-tools alsa-utils nvme-cli util-linux efibootmgr \
    evtest i2c-tools dmidecode linux-firmware nvidia-utils-620 python3-minimal
rm -f /usr/sbin/update-initramfs
dpkg-divert --local --rename --remove /usr/sbin/update-initramfs
echo "root:slu" | chpasswd
mkdir -p /etc/ssh/sshd_config.d
echo "PermitRootLogin yes" > /etc/ssh/sshd_config.d/99-slu-bringup.conf
sed -i 's/^COMPRESS=.*/COMPRESS=gzip/' /etc/initramfs-tools/initramfs.conf || true
systemctl enable NetworkManager.service ssh.service slu-n1x-resizefs.service slu-n1x-autotest.service || true
depmod -a "${KREL}"
/usr/sbin/update-initramfs -c -k "${KREL}"
rm -f /boot/initrd.img-*WSL2* || true
apt-get clean
rm -rf /var/lib/apt/lists/*
CHROOT_EOF

echo "=== [8/9] Generating standalone ARM64 GRUB EFI (preserving memdisk prefix) & grub.cfg ==="
cp -f "${MNT}/boot/vmlinuz-${KREL}" "${STAGE}/vmlinuz"
cp -f "${MNT}/boot/initrd.img-${KREL}" "${STAGE}/initrd.img"

cat > "${STAGE}/grub.cfg" <<EOF
set timeout=5
set default=0
insmod part_gpt
insmod fat
insmod ext2
insmod all_video
insmod efi_gop
insmod chain
terminal_output console

menuentry "Surface Laptop Ultra Linux (${KREL}) - Bring-Up + Auto-Test (2x TER16x32)" {
    search --no-floppy --file --set=esp /EFI/slu-n1x/vmlinuz
    echo "Loading Linux ${KREL} (Surface Laptop Ultra + N1X)..."
    linux (\$esp)/EFI/slu-n1x/vmlinuz root=UUID=${ROOT_UUID} rw rootwait console=tty0 fbcon=font:TER16x32 mem_sleep_default=s2idle thermal.off=1 printk.always_kmsg_dump=1 pstore.compress=none loglevel=7
    echo "Loading initial ramdisk..."
    initrd (\$esp)/EFI/slu-n1x/initrd.img
}

menuentry "Surface Laptop Ultra Linux (${KREL}) - With ACPI Thermal Enabled" {
    search --no-floppy --file --set=esp /EFI/slu-n1x/vmlinuz
    echo "Loading Linux ${KREL} (ACPI Thermal Enabled)..."
    linux (\$esp)/EFI/slu-n1x/vmlinuz root=UUID=${ROOT_UUID} rw rootwait console=tty0 fbcon=font:TER16x32 mem_sleep_default=s2idle printk.always_kmsg_dump=1 pstore.compress=none loglevel=7
    echo "Loading initial ramdisk..."
    initrd (\$esp)/EFI/slu-n1x/initrd.img
}

menuentry "Windows Boot Manager (Return to Windows)" {
    exit
}
EOF

cat > /tmp/embed-grub.cfg <<'EOF'
insmod part_gpt
insmod fat
insmod search
insmod search_fs_file
insmod normal
insmod configfile
insmod echo
insmod linux
insmod chain
insmod all_video
insmod efi_gop
search --no-floppy --file --set=esp /EFI/slu-n1x/grub.cfg
if [ -n "$esp" ]; then
    # Keep prefix=(memdisk)/boot/grub so all embedded arm64-efi/*.mod load from memdisk
    configfile ($esp)/EFI/slu-n1x/grub.cfg
else
    echo "ERROR: Could not locate /EFI/slu-n1x/grub.cfg"
    ls
    sleep 10
fi
EOF

grub-mkstandalone -O arm64-efi -o "${STAGE}/grubaa64.efi" "boot/grub/grub.cfg=/tmp/embed-grub.cfg"

echo "=== [9/9] Unmounting, fsck verifying & staging slu-rootfs.img to Windows ==="
for d in dev/pts dev proc sys run; do
    mountpoint -q "${MNT}/${d}" && umount "${MNT}/${d}"
done
umount "${MNT}"
losetup -d "${LOOP_DEV}"
LOOP_DEV=""

e2fsck -f -y "${IMG}" || true
cp -f "${IMG}" "${WIN_IMG}"

echo "=== BUILD COMPLETE (ROOT_UUID=${ROOT_UUID}, KREL=${KREL}) ==="
ls -lh "${STAGE}" "${WIN_IMG}"
