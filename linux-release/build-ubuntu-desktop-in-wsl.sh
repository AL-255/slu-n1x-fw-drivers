#!/usr/bin/env bash
# End-to-end reproducible Ubuntu 26.04 ARM64 Desktop builder for Surface Laptop Ultra (2115) + NVIDIA N1X.
# Run inside the ephemeral WSL2 ARM64 builder (`slu-n1x-builder`):
#   LINUX_USER=myuser LINUX_PASS='MyPassword' bash /mnt/c/Users/<winuser>/github/slu-n1x-fw-drivers/linux-release/build-ubuntu-desktop-in-wsl.sh
#
# What this builds (staged under $WIN_WORK for deploy-ubuntu-and-grub.ps1):
#   - Linux 7.0.14-slu-n1x with all 30 active N1X/Surface kernel patches (0001-0033, zero-fuzz) +
#     Ubuntu 26.04 baseline kernel features (full iptables/ip6tables/nftables/conntrack/NAT,
#     containers/cgroups/namespaces, WireGuard/VPN, SquashFS/FUSE/exFAT/NTFS3/Btrfs/dm-crypt/ZRAM,
#     AppArmor/Landlock/Yama, KVM, UDMABUF, USB4 platform NHI, SAM HID UCSI, SCP0/SPI-HID sensor hub,
#     HID_HAPTIC, HDA ACPI HDMI/DP audio, SoundWire Link 0, TER16x32 2x HiDPI console font)
#   - Out-of-tree slu_n1x_carveout.ko + patched nvidia-open 620.73.04 (0017 + 0030, auto-loaded after carveout)
#   - Complete MT8901 SoundWire Link 0 ALSA UCM2 profile (quad speakers, headphones, calibrated studio mics)
#     + GB20B Wayland/EGL/udev/CPPC anti-stutter & power-management configuration + first-boot S4 /swapfile
#   - 12 GiB ext4 Ubuntu 26.04.1 ARM64 Desktop image (auto-expands online to full partition on first boot)
#   - Standalone ARM64 GRUB (grubaa64.efi + grub.cfg without Plymouth `splash`, with `exit` for Windows Boot Manager)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="${REPO:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
WIN_WORK="${WIN_WORK:-$(cd "${REPO}/.." && pwd)/n1x-ubuntu-src}"
UBUNTU_TAR="${WIN_WORK}/ubuntu-base-26.04.1-base-arm64.tar.gz"
KERNEL_TAR="${WIN_WORK}/nv-kernels-26.04-bos.tar.gz"
STAGE="${WIN_WORK}/esp-stage/EFI/slu-n1x"
WIN_IMG="${WIN_WORK}/slu-rootfs.img"

LINUX_USER="${LINUX_USER:-ubuntu}"
LINUX_PASS="${LINUX_PASS:-ubuntu}"
LINUX_HOSTNAME="${LINUX_HOSTNAME:-slu-n1x-ubuntu}"
IMG_SIZE="${IMG_SIZE:-12G}"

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

echo "=== [2/9] Extracting NVIDIA/NV-Kernels (26.04_linux-nvidia-bos) & applying patches 0001-0034 ==="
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
    if ! patch -p1 -R --dry-run -f < "$p" >/dev/null 2>&1; then
        patch -p1 --fuzz=0 --forward --batch < "$p"
    else
        echo "  (already applied: $(basename "$p"))"
    fi
done

echo "=== [3/9] Configuring kernel (7.0.14-slu-n1x + Ubuntu 26.04 baseline + full peripheral set) ==="
if [ ! -f .config ] || ! grep -q '^CONFIG_DEVICE_PRIVATE=y' .config; then
    make defconfig
fi
scripts/config --set-str LOCALVERSION "-slu-n1x"

# Core Surface Laptop Ultra + N1X hardware, USB4/UCSI, Audio, Sensor Hub & Wayland dmabuf options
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
    --enable UDMABUF \
    --enable AUTOFS_FS \
    --enable TMPFS_POSIX_ACL \
    --enable TMPFS_XATTR \
    --enable EXT4_FS \
    --enable EXT4_FS_POSIX_ACL \
    --enable EXT4_FS_SECURITY \
    --enable EXT4_ENCRYPTION \
    --enable VFAT_FS \
    --enable NLS_CODEPAGE_437 \
    --enable NLS_ISO8859_1 \
    --enable NLS_UTF8 \
    --enable FW_LOADER_COMPRESS \
    --enable FW_LOADER_COMPRESS_ZSTD \
    --enable DRM \
    --enable DRM_SIMPLEDRM \
    --disable DRM_V3D \
    --disable DRM_MEDIATEK \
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
    --module TYPEC_TCPM \
    --module TYPEC_UCSI \
    --module UCSI_ACPI \
    --module UCSI_SURFACE_HID \
    --module TYPEC_DP_ALTMODE \
    --enable HIDRAW \
    --enable HID_GENERIC \
    --enable HID_HAPTIC \
    --enable I2C_HID \
    --enable I2C_HID_ACPI \
    --module SPI_HID \
    --module SPI_HID_ACPI \
    --enable IIO \
    --enable IIO_BUFFER \
    --enable IIO_TRIGGER \
    --module IIO_KFIFO_BUF \
    --module IIO_TRIGGERED_BUFFER \
    --module HID_SENSOR_HUB \
    --module HID_SENSOR_CUSTOM_SENSOR \
    --module HID_SENSOR_IIO_COMMON \
    --module HID_SENSOR_IIO_TRIGGER \
    --module HID_SENSOR_ALS \
    --module HID_SENSOR_PROX \
    --module HID_SENSOR_ACCEL_3D \
    --module HID_SENSOR_GYRO_3D \
    --module HID_SENSOR_MAGNETOMETER_3D \
    --module HID_SENSOR_INCLINOMETER_3D \
    --module HID_SENSOR_DEVICE_ROTATION \
    --module HID_MULTITOUCH \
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
    --module BT_RFCOMM \
    --enable BT_RFCOMM_TTY \
    --module BT_BNEP \
    --module BT_HIDP \
    --enable MMC \
    --enable MMC_BLOCK \
    --module MISC_RTSX_PCI \
    --module MMC_REALTEK_PCI \
    --enable SOUND \
    --enable SND \
    --enable SND_SOC \
    --module SND_HRTIMER \
    --module SND_HDA_INTEL \
    --module SND_HDA_ACPI \
    --module SND_HDA_CODEC_HDMI \
    --module SND_HDA_CODEC_HDMI_NVIDIA \
    --module SND_HDA_GENERIC \
    --module SND_HDA_TEGRA \
    --module SOUNDWIRE \
    --module SOUNDWIRE_MTK \
    --module SOUNDWIRE_MTK_MT8901_CLK \
    --module SND_SOC_MT8901 \
    --module SND_SOC_MT8901_LEGACY_SDW_MACH \
    --module SND_SOC_RT721_SDCA_SDW \
    --module SND_SOC_RT1320_SDW

# Ubuntu 26.04 Baseline: Netfilter, iptables (nft + legacy), ip6tables, nftables, conntrack, NAT, ipset, IPVS
scripts/config \
    --enable NETFILTER \
    --enable NETFILTER_ADVANCED \
    --enable NETFILTER_INGRESS \
    --enable NETFILTER_EGRESS \
    --enable NETFILTER_SKIP_EGRESS \
    --enable NETFILTER_FAMILY_BRIDGE \
    --enable NETFILTER_FAMILY_ARP \
    --module NETFILTER_NETLINK \
    --module NETFILTER_NETLINK_HOOK \
    --module NETFILTER_NETLINK_ACCT \
    --module NETFILTER_NETLINK_QUEUE \
    --module NETFILTER_NETLINK_LOG \
    --module NETFILTER_NETLINK_OSF \
    --module NF_CONNTRACK \
    --enable NF_CONNTRACK_MARK \
    --enable NF_CONNTRACK_ZONES \
    --enable NF_CONNTRACK_PROCFS \
    --enable NF_CONNTRACK_EVENTS \
    --enable NF_CONNTRACK_TIMEOUT \
    --enable NF_CONNTRACK_TIMESTAMP \
    --enable NF_CONNTRACK_LABELS \
    --module NF_CONNTRACK_FTP \
    --module NF_CONNTRACK_TFTP \
    --module NF_CONNTRACK_PPTP \
    --module NF_CONNTRACK_SIP \
    --module NF_NAT \
    --enable NF_NAT_REDIRECT \
    --enable NF_NAT_MASQUERADE \
    --module NF_TABLES \
    --enable NF_TABLES_INET \
    --enable NF_TABLES_NETDEV \
    --enable NF_TABLES_IPV4 \
    --enable NF_TABLES_ARP \
    --enable NF_TABLES_IPV6 \
    --module NF_TABLES_BRIDGE \
    --module NFT_NUMGEN \
    --module NFT_CT \
    --module NFT_CONNLIMIT \
    --module NFT_LOG \
    --module NFT_LIMIT \
    --module NFT_MASQ \
    --module NFT_REDIR \
    --module NFT_NAT \
    --module NFT_TUNNEL \
    --module NFT_QUOTA \
    --module NFT_REJECT \
    --module NFT_REJECT_INET \
    --module NFT_COMPAT \
    --module NFT_HASH \
    --module NFT_FIB \
    --module NFT_FIB_INET \
    --module NFT_FIB_IPV4 \
    --module NFT_FIB_IPV6 \
    --module NFT_SOCKET \
    --module NFT_TPROXY \
    --module NFT_SYNPROXY \
    --module NETFILTER_XTABLES \
    --enable NETFILTER_XTABLES_COMPAT \
    --module NETFILTER_XT_MARK \
    --module NETFILTER_XT_CONNMARK \
    --module NETFILTER_XT_SET \
    --module NETFILTER_XT_TARGET_CHECKSUM \
    --module NETFILTER_XT_TARGET_CLASSIFY \
    --module NETFILTER_XT_TARGET_CONNMARK \
    --module NETFILTER_XT_TARGET_CT \
    --module NETFILTER_XT_TARGET_DSCP \
    --module NETFILTER_XT_TARGET_HL \
    --module NETFILTER_XT_TARGET_HMARK \
    --module NETFILTER_XT_TARGET_IDLETIMER \
    --module NETFILTER_XT_TARGET_LOG \
    --module NETFILTER_XT_TARGET_MARK \
    --module NETFILTER_XT_TARGET_NETMAP \
    --module NETFILTER_XT_TARGET_NFLOG \
    --module NETFILTER_XT_TARGET_NFQUEUE \
    --module NETFILTER_XT_TARGET_NOTRACK \
    --module NETFILTER_XT_TARGET_RATEEST \
    --module NETFILTER_XT_TARGET_REDIRECT \
    --module NETFILTER_XT_TARGET_MASQUERADE \
    --module NETFILTER_XT_TARGET_TEE \
    --module NETFILTER_XT_TARGET_TPROXY \
    --module NETFILTER_XT_TARGET_TRACE \
    --module NETFILTER_XT_TARGET_TCPMSS \
    --module NETFILTER_XT_MATCH_ADDRTYPE \
    --module NETFILTER_XT_MATCH_BPF \
    --module NETFILTER_XT_MATCH_CGROUP \
    --module NETFILTER_XT_MATCH_COMMENT \
    --module NETFILTER_XT_MATCH_CONNBYTES \
    --module NETFILTER_XT_MATCH_CONNLABEL \
    --module NETFILTER_XT_MATCH_CONNLIMIT \
    --module NETFILTER_XT_MATCH_CONNMARK \
    --module NETFILTER_XT_MATCH_CONNTRACK \
    --module NETFILTER_XT_MATCH_CPU \
    --module NETFILTER_XT_MATCH_DSCP \
    --module NETFILTER_XT_MATCH_ECN \
    --module NETFILTER_XT_MATCH_ESP \
    --module NETFILTER_XT_MATCH_HASHLIMIT \
    --module NETFILTER_XT_MATCH_HELPER \
    --module NETFILTER_XT_MATCH_HL \
    --module NETFILTER_XT_MATCH_IPCOMP \
    --module NETFILTER_XT_MATCH_IPRANGE \
    --module NETFILTER_XT_MATCH_IPVS \
    --module NETFILTER_XT_MATCH_L2TP \
    --module NETFILTER_XT_MATCH_LENGTH \
    --module NETFILTER_XT_MATCH_LIMIT \
    --module NETFILTER_XT_MATCH_MAC \
    --module NETFILTER_XT_MATCH_MARK \
    --module NETFILTER_XT_MATCH_MULTIPORT \
    --module NETFILTER_XT_MATCH_NFACCT \
    --module NETFILTER_XT_MATCH_OSF \
    --module NETFILTER_XT_MATCH_OWNER \
    --module NETFILTER_XT_MATCH_POLICY \
    --module NETFILTER_XT_MATCH_PHYSDEV \
    --module NETFILTER_XT_MATCH_PKTTYPE \
    --module NETFILTER_XT_MATCH_QUOTA \
    --module NETFILTER_XT_MATCH_RATEEST \
    --module NETFILTER_XT_MATCH_REALM \
    --module NETFILTER_XT_MATCH_RECENT \
    --module NETFILTER_XT_MATCH_SOCKET \
    --module NETFILTER_XT_MATCH_STATE \
    --module NETFILTER_XT_MATCH_STATISTIC \
    --module NETFILTER_XT_MATCH_STRING \
    --module NETFILTER_XT_MATCH_TCPMSS \
    --module NETFILTER_XT_MATCH_TIME \
    --module NETFILTER_XT_MATCH_U32 \
    --module IP_NF_IPTABLES \
    --module IP_NF_IPTABLES_LEGACY \
    --module IP_NF_MATCH_AH \
    --module IP_NF_MATCH_ECN \
    --module IP_NF_MATCH_RPFILTER \
    --module IP_NF_MATCH_TTL \
    --module IP_NF_FILTER \
    --module IP_NF_TARGET_REJECT \
    --module IP_NF_TARGET_SYNPROXY \
    --module IP_NF_NAT \
    --module IP_NF_TARGET_MASQUERADE \
    --module IP_NF_TARGET_NETMAP \
    --module IP_NF_TARGET_REDIRECT \
    --module IP_NF_MANGLE \
    --module IP_NF_RAW \
    --module IP_NF_SECURITY \
    --module IP_NF_ARPTABLES \
    --module IP_NF_ARPFILTER \
    --module IP_NF_ARP_MANGLE \
    --module IP6_NF_IPTABLES \
    --module IP6_NF_IPTABLES_LEGACY \
    --module IP6_NF_MATCH_AH \
    --module IP6_NF_MATCH_EUI64 \
    --module IP6_NF_MATCH_FRAG \
    --module IP6_NF_MATCH_OPTS \
    --module IP6_NF_MATCH_HL \
    --module IP6_NF_MATCH_IPV6HEADER \
    --module IP6_NF_MATCH_MH \
    --module IP6_NF_MATCH_RPFILTER \
    --module IP6_NF_MATCH_RT \
    --module IP6_NF_MATCH_SRH \
    --module IP6_NF_TARGET_HL \
    --module IP6_NF_FILTER \
    --module IP6_NF_TARGET_REJECT \
    --module IP6_NF_TARGET_SYNPROXY \
    --module IP6_NF_MANGLE \
    --module IP6_NF_RAW \
    --module IP6_NF_SECURITY \
    --module IP6_NF_NAT \
    --module IP6_NF_TARGET_MASQUERADE \
    --module IP6_NF_TARGET_NPT \
    --module BRIDGE_NETFILTER \
    --module BRIDGE_NF_EBTABLES \
    --module BRIDGE_EBT_T_FILTER \
    --module BRIDGE_EBT_T_NAT \
    --module IP_SET \
    --module IP_SET_HASH_IP \
    --module IP_SET_HASH_NET \
    --module IP_SET_HASH_IPPORT \
    --module IP_VS \
    --enable IP_VS_IPV6 \
    --enable IP_VS_PROTO_TCP \
    --enable IP_VS_PROTO_UDP \
    --module IP_VS_RR \
    --enable IP_VS_NFCT

# Ubuntu 26.04 Baseline: Containers, Cgroups, Namespaces, VPN, Networking, TC, BPF, IPSec
scripts/config \
    --enable NAMESPACES \
    --enable NET_NS \
    --enable PID_NS \
    --enable IPC_NS \
    --enable UTS_NS \
    --enable TIME_NS \
    --enable USER_NS \
    --enable CGROUPS \
    --enable MEMCG \
    --enable BLK_CGROUP \
    --enable CGROUP_PIDS \
    --enable CGROUP_FREEZER \
    --enable CGROUP_HUGETLB \
    --enable CPUSETS \
    --enable CGROUP_DEVICE \
    --enable CGROUP_CPUACCT \
    --enable CGROUP_PERF \
    --enable CGROUP_SCHED \
    --enable FAIR_GROUP_SCHED \
    --enable CFS_BANDWIDTH \
    --enable CGROUP_BPF \
    --module NET_CLS_CGROUP \
    --enable CGROUP_NET_PRIO \
    --enable CGROUP_NET_CLASSID \
    --enable BPF_SYSCALL \
    --enable BPF_JIT \
    --enable BPF_STREAM_PARSER \
    --enable OVERLAY_FS \
    --enable SECCOMP \
    --enable SECCOMP_FILTER \
    --module BRIDGE \
    --module VLAN_8021Q \
    --module VETH \
    --module VXLAN \
    --module MACVLAN \
    --module IPVLAN \
    --module DUMMY \
    --module BONDING \
    --module TUN \
    --module TAP \
    --module WIREGUARD \
    --enable IPV6 \
    --enable IP_ADVANCED_ROUTER \
    --enable IP_MULTIPLE_TABLES \
    --enable IP_ROUTE_MULTIPATH \
    --enable IP_ROUTE_VERBOSE \
    --enable IPV6_MULTIPLE_TABLES \
    --enable IPV6_SUBTREES \
    --enable NET_SCHED \
    --module NET_SCH_FQ_CODEL \
    --module NET_SCH_FQ \
    --module NET_SCH_HTB \
    --module NET_SCH_INGRESS \
    --module NET_CLS_BPF \
    --module NET_CLS_U32 \
    --module NET_CLS_FLOWER \
    --module NET_ACT_BPF \
    --module NET_ACT_MIRRED \
    --module XFRM_USER \
    --module INET_ESP \
    --module INET_AH \
    --module INET6_ESP \
    --module INET6_AH \
    --module PPP \
    --module PPP_BSDCOMP \
    --module PPP_DEFLATE \
    --module PPP_MPPE \
    --module PPPOE

# Ubuntu 26.04 Baseline: Filesystems, Storage, DM/LUKS, ZRAM, Security/LSM, Virtualization, USB/Peripherals
scripts/config \
    --enable SQUASHFS \
    --enable SQUASHFS_XZ \
    --enable SQUASHFS_ZSTD \
    --enable SQUASHFS_LZ4 \
    --enable FUSE_FS \
    --module EXFAT_FS \
    --module NTFS3_FS \
    --module BTRFS_FS \
    --module XFS_FS \
    --module ISO9660_FS \
    --module UDF_FS \
    --module CIFS \
    --module NFS_FS \
    --enable NFS_V4 \
    --enable BLK_DEV_LOOP \
    --enable BLK_DEV_DM \
    --module DM_CRYPT \
    --module DM_THIN_PROVISIONING \
    --module DM_SNAPSHOT \
    --module DM_MIRROR \
    --module DM_ZERO \
    --module ZRAM \
    --enable ZSWAP \
    --module CRYPTO_USER_API_HASH \
    --module CRYPTO_USER_API_SKCIPHER \
    --module CRYPTO_USER_API_AEAD \
    --enable CRYPTO_XTS \
    --enable CRYPTO_AES \
    --enable CRYPTO_SHA256 \
    --enable CRYPTO_SHA512 \
    --enable SECURITY \
    --enable SECURITY_LANDLOCK \
    --enable SECURITY_YAMA \
    --enable SECURITY_NETWORK \
    --enable NETWORK_SECMARK \
    --enable SECURITY_APPARMOR \
    --enable AUDIT \
    --enable AUDITSYSCALL \
    --enable INOTIFY_USER \
    --enable FANOTIFY \
    --enable PSI \
    --enable SCHED_AUTOGROUP \
    --enable KVM \
    --module VHOST_NET \
    --module VHOST_VSOCK \
    --module UHID \
    --module INPUT_UINPUT \
    --module INPUT_JOYDEV \
    --module HID_APPLE \
    --module HID_LOGITECH \
    --module HID_LOGITECH_DJ \
    --module HID_LOGITECH_HIDPP \
    --module HID_SONY \
    --module HID_MICROSOFT \
    --module USB_STORAGE \
    --module USB_UAS \
    --module USB_ACM \
    --module USB_SERIAL \
    --module USB_SERIAL_FTDI_SIO \
    --module USB_SERIAL_CP210X \
    --module USB_SERIAL_CH341 \
    --module USB_SERIAL_PL2303 \
    --enable USB_NET_DRIVERS \
    --module USB_USBNET \
    --module USB_NET_AX8817X \
    --module USB_NET_AX88179_178A \
    --module USB_NET_CDCETHER \
    --module USB_NET_CDC_NCM \
    --module USB_NET_RNDIS_HOST \
    --module USB_RTL8152 \
    --module SND_USB_AUDIO \
    --enable MEDIA_SUPPORT \
    --enable MEDIA_USB_SUPPORT \
    --module USB_VIDEO_CLASS \
    --enable RFKILL \
    --enable NEW_LEDS \
    --enable LEDS_CLASS \
    --enable LEDS_TRIGGERS \
    --enable BACKLIGHT_CLASS_DEVICE \
    --module JOYSTICK_XPAD \
    --disable DEBUG_INFO \
    --enable DEBUG_INFO_NONE \
    --disable DEBUG_INFO_BTF

make olddefconfig
if grep -q "CONFIG_SECURITY_APPARMOR=y" .config; then
    scripts/config --set-str LSM "landlock,lockdown,yama,loadpin,safesetid,apparmor,ipe,bpf"
fi
# Note: scripts/config ignores lowercase 'x' in FONT_TER16x32; set directly in .config!
sed -i 's/# CONFIG_FONT_TER16x32 is not set/CONFIG_FONT_TER16x32=y/' .config
make olddefconfig

for sym in \
    CONFIG_HIBERNATION=y \
    CONFIG_DEVICE_PRIVATE=y \
    CONFIG_ZONE_DEVICE=y \
    CONFIG_UDMABUF=y \
    CONFIG_FONT_TER16x32=y \
    CONFIG_PINCTRL_MT8901=y \
    CONFIG_MTK_POWER_WRAP=y \
    CONFIG_MTK_SCP_ACPI=y \
    CONFIG_BLK_DEV_NVME=y \
    CONFIG_NETFILTER=y \
    CONFIG_HID_HAPTIC=y \
    CONFIG_IPV6=y \
    CONFIG_KVM=y \
    CONFIG_SND_HDA_ACPI=m \
    CONFIG_SPI_HID_ACPI=m \
    CONFIG_USB4_PLATFORM_NHI=m \
    CONFIG_HIDRAW=y \
    CONFIG_UCSI_SURFACE_HID=m \
    CONFIG_HID_MICROSOFT=m \
    CONFIG_MMC_REALTEK_PCI=m
do
    grep -q "^${sym}$" .config || { echo "FATAL: Missing required Kconfig ${sym}" >&2; exit 1; }
done

echo "=== [4/9] Building kernel Image & modules (-j${JOBS}) ==="
make -j"${JOBS}" Image modules
KREL="$(cat include/config/kernel.release)"
echo "Built kernel release: ${KREL}"

echo "=== [5/9] Building dynamic IORT RMR carveout module (slu_n1x_carveout.ko) ==="
rm -rf "${CARVEOUT_DIR}"
mkdir -p "${CARVEOUT_DIR}"
tr -d '\015' < "${REPO}/linux-release/modules/slu_n1x_carveout.c" > "${CARVEOUT_DIR}/slu_n1x_carveout.c"
tr -d '\015' < "${REPO}/linux-release/modules/Makefile" > "${CARVEOUT_DIR}/Makefile"
make -C "${KSRC}" M="${CARVEOUT_DIR}" modules

echo "=== [6/9] Patching & building nvidia-open 620.73.04 for GB20B (0x2E03) ==="
rm -rf "${NVSRC}"
cp -a /usr/src/nvidia-620.73.04 "${NVSRC}"
rm -f "${NVSRC}/nvidia/nv-kernel.o"
patch -d "${NVSRC}" -p1 --fuzz=0 --forward --batch < "${REPO}/linux-release/patches/0017-nvidia-620-gb20b-suspend-and-shutdown.patch"
patch -d "${NVSRC}" -p1 --fuzz=0 --forward --batch < "${REPO}/linux-release/patches/0030-nvidia-620-drm-usbc-dp-hotplug-and-oled-backlight.patch"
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

echo "=== [7/9] Building ${IMG_SIZE} ext4 rootfs image & populating Ubuntu 26.04.1 ARM64 Desktop ==="
rm -f "${IMG}"
truncate -s "${IMG_SIZE}" "${IMG}"
mkfs.ext4 -F -L SLU-N1X-LINUX -O ^orphan_file,^metadata_csum_seed "${IMG}"
ROOT_UUID="$(blkid -s UUID -o value "${IMG}")"
LOOP_DEV="$(losetup -f --show "${IMG}")"
mount "${LOOP_DEV}" "${MNT}"

tar -xzf "${UBUNTU_TAR}" -C "${MNT}"
mkdir -p "${MNT}/boot" "${MNT}/boot/efi" \
         "${MNT}/lib/modules/${KREL}/extra/nvidia" \
         "${MNT}/lib/firmware/nvidia/620.73.04"
cp -f "${KSRC}/arch/arm64/boot/Image" "${MNT}/boot/vmlinuz-${KREL}"
cp -f "${KSRC}/.config" "${MNT}/boot/config-${KREL}"
cp -f "${KSRC}/System.map" "${MNT}/boot/System.map-${KREL}"
make -C "${KSRC}" INSTALL_MOD_PATH="${MNT}" INSTALL_MOD_STRIP=1 modules_install >/dev/null
cp -f "${CARVEOUT_DIR}/slu_n1x_carveout.ko" "${MNT}/lib/modules/${KREL}/extra/"
cp -f "${NVSRC}"/*.ko "${MNT}/lib/modules/${KREL}/extra/nvidia/"
cp -f /lib/firmware/nvidia/620.73.04/* "${MNT}/lib/firmware/nvidia/620.73.04/"

echo "${LINUX_HOSTNAME}" > "${MNT}/etc/hostname"
cat > "${MNT}/etc/hosts" <<EOF
127.0.0.1 localhost
127.0.1.1 ${LINUX_HOSTNAME}
::1 localhost ip6-localhost ip6-loopback
EOF
cat > "${MNT}/etc/fstab" <<EOF
UUID=${ROOT_UUID} / ext4 errors=remount-ro 0 1
/dev/nvme0n1p1 /boot/efi vfat umask=0077,nofail 0 2
EOF

mkdir -p "${MNT}/etc/netplan"
cat > "${MNT}/etc/netplan/01-network-manager-all.yaml" <<'EOF'
network:
  version: 2
  renderer: NetworkManager
EOF
chmod 0600 "${MNT}/etc/netplan/01-network-manager-all.yaml"

cp -f /etc/resolv.conf "${MNT}/etc/resolv.conf"
if [ -f "${MNT}/etc/apt/sources.list.d/ubuntu.sources" ]; then
    sed -i 's/^Components: main$/Components: main restricted universe multiverse/' "${MNT}/etc/apt/sources.list.d/ubuntu.sources" || true
fi
for d in dev dev/pts proc sys run; do
    mkdir -p "${MNT}/${d}"
    mount --bind "/${d}" "${MNT}/${d}"
done

chroot "${MNT}" /usr/bin/env DEBIAN_FRONTEND=noninteractive INITRD=No KREL="${KREL}" \
    LINUX_USER="${LINUX_USER}" LINUX_PASS="${LINUX_PASS}" bash -euxo pipefail <<'CHROOT_EOF'
printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d
chmod +x /usr/sbin/policy-rc.d
apt-get update -qq
dpkg-divert --local --rename --add /usr/sbin/update-initramfs
ln -sf /bin/true /usr/sbin/update-initramfs

apt-get install -y -qq --no-install-recommends \
    systemd-sysv systemd-timesyncd systemd-resolved udev dbus initramfs-tools kmod sudo e2fsprogs dosfstools \
    network-manager network-manager-gnome iproute2 iw wireless-regdb wpasupplicant rfkill \
    bluez gnome-bluetooth-sendto \
    iptables nftables ufw \
    openssh-server ca-certificates curl locales tzdata \
    pciutils usbutils acpica-tools nvme-cli util-linux efibootmgr \
    evtest i2c-tools dmidecode linux-firmware \
    pipewire-audio wireplumber alsa-utils alsa-ucm-conf \
    power-profiles-daemon upower iio-sensor-proxy fwupd bolt \
    nvidia-kernel-common-620 \
    nvidia-utils-620 libnvidia-gl-620 libnvidia-egl-wayland1 \
    xserver-xorg-video-nvidia-620 \
    libnvidia-compute-620 nvidia-compute-utils-620 \
    libnvidia-decode-620 libnvidia-encode-620 libnvidia-fbc1-620 \
    libnvidia-extra-620 libnvidia-cfg1-620 \
    nvidia-settings nvidia-prime \
    mesa-utils vulkan-tools wayland-utils python3-minimal \
    python3-gi python3-gi-cairo gir1.2-adw-1 gir1.2-gtk-4.0

# Install Ubuntu 26.04 Desktop (GNOME/Wayland) while excluding unpatched DKMS/driver overrides
apt-get install -y -qq \
    ubuntu-desktop-minimal gdm3 gnome-shell ubuntu-session gnome-control-center \
    dracut- cloud-init- kdump-tools- snapd- whoopsie- apport- apport-gtk- brltty- \
    nvidia-dkms-620-open- nvidia-driver-620-open-

rm -f /usr/sbin/policy-rc.d
rm -f /usr/sbin/update-initramfs
dpkg-divert --local --rename --remove /usr/sbin/update-initramfs

locale-gen en_US.UTF-8 || true
update-locale LANG=en_US.UTF-8 || true

if ! id -u "${LINUX_USER}" >/dev/null 2>&1; then
    useradd -m -s /bin/bash "${LINUX_USER}"
fi
for grp in sudo adm dialout cdrom dip audio video plugdev netdev render input bluetooth lpadmin; do
    getent group "$grp" >/dev/null 2>&1 && usermod -aG "$grp" "${LINUX_USER}" || true
done
printf '%s:%s\n' "${LINUX_USER}" "${LINUX_PASS}" | chpasswd
passwd -l root || true

install -d -m 0755 -o "${LINUX_USER}" -g "${LINUX_USER}" "/home/${LINUX_USER}/.config"
printf 'yes\n' > "/home/${LINUX_USER}/.config/gnome-initial-setup-done"
chown "${LINUX_USER}:${LINUX_USER}" "/home/${LINUX_USER}/.config/gnome-initial-setup-done"

apt-get clean
rm -rf /var/lib/apt/lists/*
CHROOT_EOF

# Re-install patched kernel modules after apt-get to guarantee nothing overwrote them
cp -f "${CARVEOUT_DIR}/slu_n1x_carveout.ko" "${MNT}/lib/modules/${KREL}/extra/"
cp -f "${NVSRC}"/*.ko "${MNT}/lib/modules/${KREL}/extra/nvidia/"

# Configure NVIDIA GB20B Wayland/GDM, SoundWire Link 0 UCM2, Peripherals, CPPC Power & First-Boot S4 Swap
mkdir -p "${MNT}/etc/modules-load.d" "${MNT}/etc/modprobe.d" \
         "${MNT}/etc/libinput" "${MNT}/etc/nvidia" "${MNT}/etc/udev/rules.d" \
         "${MNT}/etc/systemd/sleep.conf.d" \
         "${MNT}/etc/systemd/system/gdm.service.d" \
         "${MNT}/etc/systemd/system/gdm3.service.d" \
         "${MNT}/lib/systemd/system-sleep" \
         "${MNT}/usr/local/sbin" \
         "${MNT}/usr/share/glib-2.0/schemas" \
         "${MNT}/usr/share/alsa/ucm2/MediaTek/mt8901-soundwir" \
         "${MNT}/usr/share/alsa/ucm2/conf.d/mt8901-soundwir" \
         "${MNT}/usr/share/alsa/ucm2/conf.d/hda-acpi" \
         "${MNT}/usr/share/alsa/ucm2/conf.virt.d" \
         "${MNT}/etc/initramfs-tools/scripts/local-premount"

[ -d "${MNT}/etc/bluetooth" ] && chmod 0555 "${MNT}/etc/bluetooth" || true

# 1. Load slu_n1x_carveout strictly before nvidia, plus Surface SAM, Audio, USB4/UCSI, Sensor Hub & SD
cat > "${MNT}/etc/modules-load.d/00-slu-n1x.conf" <<'EOF'
slu_n1x_carveout
nvidia
nvidia_modeset
nvidia_drm
nvidia_uvm
snd_hda_acpi
surface_aggregator
surface_aggregator_registry
surface_aggregator_hub
surface_aggregator_cdev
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
spi_hid
spi_hid_acpi
hid_sensor_hub
hid_sensor_iio_common
hid_sensor_trigger
hid_sensor_als
hid_sensor_accel_3d
hid_sensor_gyro_3d
hid_sensor_magn_3d
hid_sensor_incl_3d
hid_sensor_rotation
hid_sensor_custom
rtsx_pci_sdmmc
uhid
uinput
EOF

cat > "${MNT}/etc/modprobe.d/99-slu-n1x-nvidia.conf" <<'EOF'
softdep nvidia pre: slu_n1x_carveout
blacklist nouveau
blacklist nova
blacklist nova_core
options nvidia NVreg_OpenRmEnableUnsupportedGpus=1 NVreg_UseKernelSuspendNotifiers=1 NVreg_PreserveVideoMemoryAllocations=1 NVreg_TemporaryFilePath=/var/tmp NVreg_RegistryDwords="RMSkipACPIBattCap=1"
options nvidia_drm modeset=1 fbdev=1
EOF

# N1X mixed-coherency GLX application profile
cat > "${MNT}/etc/nvidia/nvidia-application-profiles-rc" <<'EOF'
{
    "rules": [
        {
            "pattern": {
                "feature": "dso",
                "matches": "libGLX.so.0"
            },
            "profile": "UseNonATSGpuInMixedCoherencySystems"
        }
    ]
}
EOF

# 2. Udev rules: keep GB20B PCI power/control=on (prevents runtime PM frame stutter), seat-tag DRM, arm wakeups
cat > "${MNT}/etc/udev/rules.d/99-slu-n1x-desktop.rules" <<'EOF'
SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{device}=="0x2e03", TEST=="power/control", ATTR{power/control}="on"
SUBSYSTEM=="drm", KERNEL=="card[0-9]*", TAG+="seat", TAG+="master-of-seat"
SUBSYSTEM=="acpi", KERNEL=="PNP0C0D:00", TEST=="power/wakeup", ATTR{power/wakeup}="enabled"
SUBSYSTEM=="acpi", KERNEL=="MSHW0040:00", TEST=="power/wakeup", ATTR{power/wakeup}="enabled"
SUBSYSTEM=="i2c", KERNEL=="i2c-MSHW0794:00", TEST=="power/wakeup", ATTR{power/wakeup}="enabled"
SUBSYSTEM=="i2c", KERNEL=="i2c-MSHW0734:00", TEST=="power/wakeup", ATTR{power/wakeup}="enabled"
SUBSYSTEM=="usb", ATTR{idVendor}=="13d3", ATTR{idProduct}=="3609", TEST=="power/wakeup", ATTR{power/wakeup}="enabled"
EOF

# 3. Elan haptic touchpad (04F3:3358) pressurepad quirk & internal keyboard pairing for libinput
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

# 4. GDM3 Wayland ordering, break nvidia-persistenced <-> systemd-backlight cycle, and Touchpad UX defaults
cat > "${MNT}/etc/systemd/system/gdm.service.d/10-slu-after-nvidia.conf" <<'EOF'
[Unit]
After=systemd-modules-load.service slu-n1x-audio-init.service
EOF
cp -f "${MNT}/etc/systemd/system/gdm.service.d/10-slu-after-nvidia.conf" \
      "${MNT}/etc/systemd/system/gdm3.service.d/10-slu-after-nvidia.conf"

cat > "${MNT}/etc/systemd/system/nvidia-persistenced.service" <<'EOF'
[Unit]
Description=NVIDIA Persistence Daemon
Wants=syslog.target
ConditionPathExists=/usr/bin/nvidia-persistenced
StopWhenUnneeded=true

[Service]
Type=forking
ExecStart=/usr/bin/nvidia-persistenced --user nvidia-persistenced --no-persistence-mode --verbose
ExecStopPost=/bin/rm -rf /var/run/nvidia-persistenced
EOF

cat > "${MNT}/usr/share/glib-2.0/schemas/99_slu_peripherals.gschema.override" <<'EOF'
[org.gnome.desktop.peripherals.touchpad]
tap-to-click=true
two-finger-scrolling-enabled=true
natural-scroll=true
click-method='fingers'
EOF

if [ -f "${MNT}/etc/gdm3/custom.conf" ]; then
    sed -i 's/^#WaylandEnable=.*/WaylandEnable=true/' "${MNT}/etc/gdm3/custom.conf" || true
    sed -i 's/^WaylandEnable=false/WaylandEnable=true/' "${MNT}/etc/gdm3/custom.conf" || true
fi

# 5. Surface Laptop Ultra (2115) MT8901 SoundWire Link 0 ALSA UCM2 profile & first-boot mixer routing
cat > "${MNT}/usr/share/alsa/ucm2/MediaTek/mt8901-soundwir/mt8901-soundwir.conf" <<'EOF'
Syntax 4
Comment "Surface Laptop Ultra MT8901 SoundWire Audio"

If.virtual {
	Condition {
		Type String
		Empty "${CardNumber}"
	}
	True.Define.Card "0"
	False.Define.Card "${CardId}"
}

SectionUseCase."HiFi" {
	File "/MediaTek/mt8901-soundwir/HiFi-slu-rt1320x2-rt721.conf"
	Comment "Play and capture HiFi quality audio"
}
EOF

cat > "${MNT}/usr/share/alsa/ucm2/MediaTek/mt8901-soundwir/HiFi-slu-rt1320x2-rt721.conf" <<'EOF'
SectionVerb {
	EnableSequence [
		cset "name='PDI2 Demux' DP2"
		cset "name='PDI3 Demux' DP3"
		cset "name='PDI7 Mux' DP7"
		cset "name='PDI8 Mux' DP8"
		cset "name='rt1320-1 RX Channel Select' 'L,L'"
		cset "name='rt1320-2 RX Channel Select' 'R,R'"
		cset "name='rt1320-1 FU21 Playback Volume' 78,78"
		cset "name='rt1320-2 FU21 Playback Volume' 78,78"
		cset "name='rt721 FU05 Playback Volume' 68,68"
		cset "name='rt721 FU06 Playback Volume' 87,87"
	]
	Value {
		TQ "HiFi"
	}
}

SectionDevice."Speaker" {
	Comment "Speakers"
	ConflictingDevice [
		"Headphones"
	]
	EnableSequence [
		cset "name='O152 I032 Switch' 0"
		cset "name='O153 I033 Switch' 0"
		cset "name='O150 I032 Switch' 1"
		cset "name='O151 I033 Switch' 1"
		cset "name='PDI2 Demux' DP2"
		cset "name='Speaker Switch' 1"
		cset "name='rt1320-1 OT23 L Switch' 1"
		cset "name='rt1320-1 OT23 R Switch' 1"
		cset "name='rt1320-2 OT23 L Switch' 1"
		cset "name='rt1320-2 OT23 R Switch' 1"
	]
	DisableSequence [
		cset "name='rt1320-1 OT23 L Switch' 0"
		cset "name='rt1320-1 OT23 R Switch' 0"
		cset "name='rt1320-2 OT23 L Switch' 0"
		cset "name='rt1320-2 OT23 R Switch' 0"
		cset "name='Speaker Switch' 0"
		cset "name='O150 I032 Switch' 0"
		cset "name='O151 I033 Switch' 0"
	]
	Value {
		PlaybackPriority 100
		PlaybackPCM "hw:${var:Card},0"
		PlaybackChannels 2
		PlaybackSwitch "Speaker Switch"
	}
}

SectionDevice."Headphones" {
	Comment "Headphones"
	ConflictingDevice [
		"Speaker"
	]
	EnableSequence [
		cset "name='O150 I032 Switch' 0"
		cset "name='O151 I033 Switch' 0"
		cset "name='O152 I032 Switch' 1"
		cset "name='O153 I033 Switch' 1"
		cset "name='PDI3 Demux' DP3"
		cset "name='Headphone Switch' 1"
	]
	DisableSequence [
		cset "name='Headphone Switch' 0"
		cset "name='O152 I032 Switch' 0"
		cset "name='O153 I033 Switch' 0"
	]
	Value {
		PlaybackPriority 200
		PlaybackPCM "hw:${var:Card},0"
		PlaybackChannels 2
		PlaybackVolume "rt721 FU05 Playback Volume"
		PlaybackSwitch "Headphone Switch"
		JackControl "Headphone Jack"
	}
}

SectionDevice."Mic1" {
	Comment "Internal Microphone"
	ConflictingDevice [
		"Mic2"
	]
	EnableSequence [
		cset "name='PDI8 Mux' DP8"
		cset "name='O018 I170 Switch' 1"
		cset "name='O019 I171 Switch' 1"
		cset "name='rt721 ADC 08 L Mux' 'DMIC1 RE'"
		cset "name='rt721 ADC 08 R Mux' 'DMIC1 FE'"
		cset "name='rt721 FU15 Boost Volume' 1,1,1,1"
		cset "name='rt721 FU1E Capture Volume' 45,45,45,45"
		cset "name='rt721 FU1E Capture Switch' 1,1,1,1"
	]
	DisableSequence [
		cset "name='rt721 FU1E Capture Switch' 0,0,0,0"
		cset "name='O018 I170 Switch' 0"
		cset "name='O019 I171 Switch' 0"
	]
	Value {
		CapturePriority 100
		CapturePCM "hw:${var:Card},7"
		CaptureChannels 2
		CaptureMixerElem "rt721 FU1E"
	}
}

SectionDevice."Mic2" {
	Comment "Headset Microphone"
	ConflictingDevice [
		"Mic1"
	]
	EnableSequence [
		cset "name='PDI7 Mux' DP7"
		cset "name='O020 I168 Switch' 1"
		cset "name='O021 I169 Switch' 1"
		cset "name='rt721 ADC 09 Mux' MIC2"
		cset "name='Headset Mic Switch' 1"
		cset "name='rt721 FU33 Boost Volume' 6,6"
		cset "name='rt721 FU0F Capture Volume' 39,39"
		cset "name='rt721 FU0F Capture Switch' 1,1"
	]
	DisableSequence [
		cset "name='rt721 FU0F Capture Switch' 0,0"
		cset "name='Headset Mic Switch' 0"
		cset "name='O020 I168 Switch' 0"
		cset "name='O021 I169 Switch' 0"
	]
	Value {
		CapturePriority 200
		CapturePCM "hw:${var:Card},8"
		CaptureChannels 2
		CaptureMixerElem "rt721 FU0F"
		JackControl "Headset Mic Jack"
	}
}
EOF

ln -sf ../../MediaTek/mt8901-soundwir/mt8901-soundwir.conf \
    "${MNT}/usr/share/alsa/ucm2/conf.d/mt8901-soundwir/mt8901-soundwir.conf"
ln -sf ../MediaTek/mt8901-soundwir/mt8901-soundwir.conf \
    "${MNT}/usr/share/alsa/ucm2/conf.virt.d/mt8901-soundwir.conf"
if [ -f "${MNT}/usr/share/alsa/ucm2/conf.d/HDA-Intel/HDA-Intel.conf" ]; then
    ln -sf ../HDA-Intel/HDA-Intel.conf \
        "${MNT}/usr/share/alsa/ucm2/conf.d/hda-acpi/hda-acpi.conf"
fi

cat > "${MNT}/usr/local/sbin/slu-n1x-audio-init.sh" <<'EOF'
#!/usr/bin/env bash
for _ in $(seq 1 15); do
    if grep -q "mt8901" /proc/asound/cards 2>/dev/null; then
        break
    fi
    sleep 1
done
CARD="$(awk '/mt8901/{print $1; exit}' /proc/asound/cards 2>/dev/null || true)"
if [ -n "${CARD}" ] && [ ! -f /var/lib/slu-n1x-audio-initialized ]; then
    amixer -c "${CARD}" -q cset "name='O150 I032 Switch'" 1 || true
    amixer -c "${CARD}" -q cset "name='O151 I033 Switch'" 1 || true
    amixer -c "${CARD}" -q cset "name='PDI2 Demux'" DP2 || true
    amixer -c "${CARD}" -q cset "name='PDI3 Demux'" DP3 || true
    amixer -c "${CARD}" -q cset "name='PDI7 Mux'" DP7 || true
    amixer -c "${CARD}" -q cset "name='PDI8 Mux'" DP8 || true
    amixer -c "${CARD}" -q cset "name='O018 I170 Switch'" 1 || true
    amixer -c "${CARD}" -q cset "name='O019 I171 Switch'" 1 || true
    amixer -c "${CARD}" -q cset "name='Speaker Switch'" 1 || true
    amixer -c "${CARD}" -q cset "name='rt1320-1 OT23 L Switch'" 1 || true
    amixer -c "${CARD}" -q cset "name='rt1320-1 OT23 R Switch'" 1 || true
    amixer -c "${CARD}" -q cset "name='rt1320-2 OT23 L Switch'" 1 || true
    amixer -c "${CARD}" -q cset "name='rt1320-2 OT23 R Switch'" 1 || true
    amixer -c "${CARD}" -q cset "name='rt1320-1 RX Channel Select'" 'L,L' || true
    amixer -c "${CARD}" -q cset "name='rt1320-2 RX Channel Select'" 'R,R' || true
    amixer -c "${CARD}" -q cset "name='rt1320-1 FU21 Playback Volume'" 78,78 || true
    amixer -c "${CARD}" -q cset "name='rt1320-2 FU21 Playback Volume'" 78,78 || true
    amixer -c "${CARD}" -q cset "name='rt721 FU05 Playback Volume'" 68,68 || true
    amixer -c "${CARD}" -q cset "name='rt721 FU15 Boost Volume'" 1,1,1,1 || true
    amixer -c "${CARD}" -q cset "name='rt721 FU1E Capture Volume'" 45,45,45,45 || true
    amixer -c "${CARD}" -q cset "name='rt721 FU1E Capture Switch'" 1,1,1,1 || true
    alsactl store "${CARD}" >/dev/null 2>&1 || true
    touch /var/lib/slu-n1x-audio-initialized
fi
exit 0
EOF
chmod +x "${MNT}/usr/local/sbin/slu-n1x-audio-init.sh"

cat > "${MNT}/etc/systemd/system/slu-n1x-audio-init.service" <<'EOF'
[Unit]
Description=Initialize Surface Laptop Ultra MT8901 SoundWire Mixer Defaults
After=sound.target systemd-udev-settle.service
ConditionPathExists=!/var/lib/slu-n1x-audio-initialized

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/slu-n1x-audio-init.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

# 6. Sleep, CPPC 20-core full frequency unlock (prevents UI stutter), Wi-Fi S4 hook & Cold-S4 DRM refresh
cat > "${MNT}/etc/systemd/sleep.conf.d/10-slu-n1x-s2idle.conf" <<'EOF'
[Sleep]
MemorySleepMode=s2idle
EOF

cat > "${MNT}/usr/local/sbin/slu-n1x-power-knobs.sh" <<'EOF'
#!/usr/bin/env bash
for policy in /sys/devices/system/cpu/cpufreq/policy*; do
    [ -d "$policy" ] || continue
    drv="$(cat "$policy/scaling_driver" 2>/dev/null || true)"
    [ "$drv" = "cppc_cpufreq" ] || continue
    minf="$(cat "$policy/cpuinfo_min_freq" 2>/dev/null || true)"
    maxf="$(cat "$policy/cpuinfo_max_freq" 2>/dev/null || true)"
    [ -n "$minf" ] && [ -n "$maxf" ] || continue
    [ -w "$policy/auto_select" ] && echo 0 > "$policy/auto_select" 2>/dev/null || true
    [ -w "$policy/scaling_max_freq" ] && echo "$maxf" > "$policy/scaling_max_freq" 2>/dev/null || true
    [ -w "$policy/scaling_min_freq" ] && echo "$minf" > "$policy/scaling_min_freq" 2>/dev/null || true
    [ -w "$policy/auto_select" ] && echo 1 > "$policy/auto_select" 2>/dev/null || true
done
exit 0
EOF
chmod +x "${MNT}/usr/local/sbin/slu-n1x-power-knobs.sh"

cat > "${MNT}/etc/systemd/system/slu-n1x-power-knobs.service" <<'EOF'
[Unit]
Description=Configure NVIDIA N1X CPPC Full Frequency Range & Autonomous Selection
After=multi-user.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/slu-n1x-power-knobs.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

cat > "${MNT}/lib/systemd/system-sleep/10-slu-n1x-sleep" <<'EOF'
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
        /usr/local/sbin/slu-n1x-power-knobs.sh >/dev/null 2>&1 || true
        if [ "$2" = "hibernate" ]; then
            udevadm trigger --subsystem-match=drm --action=change >/dev/null 2>&1 || true
        fi
        ;;
    post/*)
        /usr/local/sbin/slu-n1x-power-knobs.sh >/dev/null 2>&1 || true
        ;;
esac
exit 0
EOF
chmod 0755 "${MNT}/lib/systemd/system-sleep/10-slu-n1x-sleep"

# 7. First-boot online ext4 expansion + adaptive S4 hibernate /swapfile setup
cat > "${MNT}/usr/local/sbin/slu-n1x-firstboot-storage.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

ROOT_DEV="$(findmnt -n -o SOURCE /)"
ROOT_UUID="$(findmnt -n -o UUID /)"

if [ -b "${ROOT_DEV}" ] && [ ! -f /var/lib/slu-n1x-resized ]; then
    if resize2fs "${ROOT_DEV}"; then
        touch /var/lib/slu-n1x-resized
    else
        echo "ERROR: resize2fs ${ROOT_DEV} failed; leaving /var/lib/slu-n1x-resized unset for retry after fsck." >&2
        exit 1
    fi
fi

AVAIL_MIB="$(df -BM --output=avail / | tail -n1 | tr -dc '0-9')"
SWAP_MIB=0
if [ "${AVAIL_MIB:-0}" -ge 24576 ]; then
    SWAP_MIB=16384
elif [ "${AVAIL_MIB:-0}" -ge 10240 ]; then
    SWAP_MIB=4096
fi

if [ ! -f /swapfile ] && [ "${SWAP_MIB}" -gt 0 ]; then
    dd if=/dev/zero of=/swapfile bs=1M count="${SWAP_MIB}" status=none
    chmod 0600 /swapfile
    mkswap /swapfile >/dev/null
fi

if [ -f /swapfile ]; then
    if ! grep -q '^/swapfile ' /etc/fstab; then
        echo "/swapfile none swap sw 0 0" >> /etc/fstab
    fi
    swapon /swapfile 2>/dev/null || true

    SWAP_OFFSET="$(filefrag -v /swapfile 2>/dev/null | awk '$1=="0:" {gsub(/\.\./,"",$4); print $4; exit}')"
    MAJ_MIN="$(lsblk -no MAJ:MIN "${ROOT_DEV}" 2>/dev/null | head -n1 | tr -d ' ')"

    if [ -n "${MAJ_MIN}" ] && [ -w /sys/power/resume ]; then
        echo "${MAJ_MIN}" > /sys/power/resume 2>/dev/null || true
    fi
    if [ -n "${SWAP_OFFSET}" ] && [ -w /sys/power/resume_offset ]; then
        echo "${SWAP_OFFSET}" > /sys/power/resume_offset 2>/dev/null || true
    fi

    if [ -n "${ROOT_UUID}" ] && [ -n "${SWAP_OFFSET}" ] && [ -f /boot/efi/EFI/slu-n1x/grub.cfg ]; then
        python3 - "${ROOT_UUID}" "${SWAP_OFFSET}" <<'PYEOF'
import re, sys
from pathlib import Path

uuid, offset = sys.argv[1], sys.argv[2]
p = Path("/boot/efi/EFI/slu-n1x/grub.cfg")
txt = p.read_text()
new_lines = []
for line in txt.splitlines():
    if line.lstrip().startswith("linux "):
        line = re.sub(r"\s+resume=\S+", "", line)
        line = re.sub(r"\s+resume_offset=\S+", "", line)
        line = f"{line} resume=UUID={uuid} resume_offset={offset}"
    new_lines.append(line)
p.write_text("\n".join(new_lines) + "\n")
PYEOF
        sync
    fi
fi

touch /var/lib/slu-n1x-storage-ready
EOF
chmod +x "${MNT}/usr/local/sbin/slu-n1x-firstboot-storage.sh"

cat > "${MNT}/etc/systemd/system/slu-n1x-firstboot-storage.service" <<'EOF'
[Unit]
Description=Expand Surface Laptop Ultra ext4 rootfs and configure S4 hibernation swapfile
After=local-fs.target boot-efi.mount
ConditionPathExists=!/var/lib/slu-n1x-storage-ready

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/slu-n1x-firstboot-storage.sh
RemainAfterExit=yes
TimeoutStartSec=300

[Install]
WantedBy=multi-user.target
EOF

# 8. Initramfs resume_offset helper (for cold-boot systemctl hibernate restore)
cat > "${MNT}/etc/initramfs-tools/scripts/local-premount/00-slu-resume-offset" <<'EOF'
#!/bin/sh
PREREQ=""
prereqs() { echo "$PREREQ"; }
case ${1:-} in
prereqs) prereqs; exit 0 ;;
esac
if [ -w /sys/power/resume_offset ]; then
    for x in $(cat /proc/cmdline); do
        case "$x" in
        resume_offset=*)
            echo "${x#resume_offset=}" > /sys/power/resume_offset 2>/dev/null || true
            ;;
        esac
    done
fi
exit 0
EOF
chmod +x "${MNT}/etc/initramfs-tools/scripts/local-premount/00-slu-resume-offset"

# 9. Install GNOME "Surface" hardware control application & daemon
if [ -f "${REPO}/linux-release/surface-app/install.sh" ]; then
    bash "${REPO}/linux-release/surface-app/install.sh" --root "${MNT}"
fi

chroot "${MNT}" /usr/bin/env DEBIAN_FRONTEND=noninteractive KREL="${KREL}" bash -euxo pipefail <<'CHROOT_EOF'
glib-compile-schemas --strict /usr/share/glib-2.0/schemas
command -v gtk-update-icon-cache >/dev/null 2>&1 && gtk-update-icon-cache -q -f /usr/share/icons/hicolor || true
command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database -q /usr/share/applications || true
sed -i 's/^COMPRESS=.*/COMPRESS=gzip/' /etc/initramfs-tools/initramfs.conf || true
systemctl set-default graphical.target
systemctl enable \
    NetworkManager.service \
    bluetooth.service \
    power-profiles-daemon.service \
    upower.service \
    ssh.service \
    gdm3.service \
    slu-n1x-firstboot-storage.service \
    slu-n1x-audio-init.service \
    slu-n1x-power-knobs.service \
    slu-surface-daemon.service || true
depmod -a "${KREL}"
/usr/sbin/update-initramfs -c -k "${KREL}"
rm -f /boot/initrd.img-*WSL2* || true
CHROOT_EOF

echo "=== [8/9] Generating standalone ARM64 GRUB EFI (preserving memdisk prefix) & grub.cfg ==="
cp -f "${MNT}/boot/vmlinuz-${KREL}" "${STAGE}/vmlinuz"
cp -f "${MNT}/boot/initrd.img-${KREL}" "${STAGE}/initrd.img"

# Important:
#   1. Do NOT pass `quiet splash` (Plymouth holds simpledrm in initramfs and clashes with nvidia_drm handover).
#   2. Use `loglevel=4` on the desktop entry (avoids synchronous 3270x2180 fbcon printk latency spikes).
#   3. Use `exit` for Windows Boot Manager (Surface ARM64 UEFI falls through cleanly to {bootmgr}).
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

menuentry "Ubuntu 26.04 Desktop (Linux ${KREL})" {
    search --no-floppy --file --set=esp /EFI/slu-n1x/vmlinuz
    echo "Loading Ubuntu 26.04 Desktop (Linux ${KREL})..."
    linux (\$esp)/EFI/slu-n1x/vmlinuz root=UUID=${ROOT_UUID} rw rootwait console=tty0 fbcon=font:TER16x32 mem_sleep_default=s2idle loglevel=4
    echo "Loading initial ramdisk..."
    initrd (\$esp)/EFI/slu-n1x/initrd.img
}

menuentry "Ubuntu 26.04 (Linux ${KREL} - Safe / No NVIDIA)" {
    search --no-floppy --file --set=esp /EFI/slu-n1x/vmlinuz
    echo "Loading Ubuntu 26.04 (Safe / No NVIDIA)..."
    linux (\$esp)/EFI/slu-n1x/vmlinuz root=UUID=${ROOT_UUID} rw rootwait console=tty0 fbcon=font:TER16x32 mem_sleep_default=s2idle module_blacklist=nvidia,nvidia_modeset,nvidia_drm,nvidia_uvm printk.always_kmsg_dump=1 pstore.compress=none loglevel=7
    echo "Loading initial ramdisk..."
    initrd (\$esp)/EFI/slu-n1x/initrd.img
}

menuentry "Windows Boot Manager (Return to Windows)" {
    exit
}

menuentry "UEFI Firmware Settings" {
    fwsetup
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
insmod efifwsetup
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
sync
for d in dev/pts dev proc sys run; do
    mountpoint -q "${MNT}/${d}" && umount "${MNT}/${d}"
done
umount "${MNT}"
losetup -d "${LOOP_DEV}"
LOOP_DEV=""

e2fsck -f -y "${IMG}" || true
cp -f --sparse=always "${IMG}" "${WIN_IMG}" 2>/dev/null || cp -f "${IMG}" "${WIN_IMG}"

echo "=== BUILD COMPLETE (ROOT_UUID=${ROOT_UUID}, KREL=${KREL}, USER=${LINUX_USER}) ==="
ls -lh "${STAGE}" "${WIN_IMG}"
