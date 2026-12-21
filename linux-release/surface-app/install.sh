#!/usr/bin/env bash
# Install the GNOME "Surface" Hardware Control app and system daemon.
# Usage:
#   sudo ./install.sh               # Install & start on live Ubuntu system
#   ./install.sh --root /mnt/ubuntu # Install offline into target rootfs/chroot
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT=""
LIVE=1

while [ $# -gt 0 ]; do
    case "$1" in
        --root)
            ROOT="${2%/}"
            LIVE=0
            shift 2
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
    esac
done

PKG_DEST="${ROOT}/usr/local/lib/slu-surface"
BIN_DEST="${ROOT}/usr/local/bin"
LIBEXEC_DEST="${ROOT}/usr/local/libexec"
DBUS_DEST="${ROOT}/usr/share/dbus-1/system.d"
POLKIT_DEST="${ROOT}/usr/share/polkit-1/actions"
SYSTEMD_DEST="${ROOT}/etc/systemd/system"
SLEEP_DEST="${ROOT}/lib/systemd/system-sleep"
APP_DEST="${ROOT}/usr/share/applications"
ICON_DEST="${ROOT}/usr/share/icons/hicolor/scalable/apps"
MODLOAD_FILE="${ROOT}/etc/modules-load.d/00-slu-n1x.conf"

install -d \
    "${PKG_DEST}/slu_surface" \
    "${BIN_DEST}" \
    "${LIBEXEC_DEST}" \
    "${DBUS_DEST}" \
    "${POLKIT_DEST}" \
    "${SYSTEMD_DEST}" \
    "${SLEEP_DEST}" \
    "${APP_DEST}" \
    "${ICON_DEST}" \
    "${ROOT}/etc/slu-surface"

# Install Python package
rm -rf "${PKG_DEST}/slu_surface/__pycache__"
cp -f "${SCRIPT_DIR}"/slu_surface/*.py "${PKG_DEST}/slu_surface/"
chmod 0644 "${PKG_DEST}"/slu_surface/*.py

# Entrypoint wrappers
cat > "${BIN_DEST}/slu-surface" <<'EOF'
#!/usr/bin/env python3
import os
import sys
os.environ.setdefault("GSK_RENDERER", "gl")
sys.path.insert(0, "/usr/local/lib/slu-surface")
from slu_surface.app import main
sys.exit(main())
EOF
chmod 0755 "${BIN_DEST}/slu-surface"

cat > "${LIBEXEC_DEST}/slu-surface-daemon" <<'EOF'
#!/usr/bin/env python3
import sys
sys.path.insert(0, "/usr/local/lib/slu-surface")
from slu_surface.daemon import main
sys.exit(main())
EOF
chmod 0755 "${LIBEXEC_DEST}/slu-surface-daemon"

# D-Bus, Polkit, systemd, sleep hook, desktop launcher & icon
install -m 0644 "${SCRIPT_DIR}/data/io.github.slu_n1x.SurfaceControl.conf" "${DBUS_DEST}/io.github.slu_n1x.SurfaceControl.conf"
install -m 0644 "${SCRIPT_DIR}/data/io.github.slu_n1x.SurfaceControl.policy" "${POLKIT_DEST}/io.github.slu_n1x.SurfaceControl.policy"
install -m 0644 "${SCRIPT_DIR}/data/slu-surface-daemon.service" "${SYSTEMD_DEST}/slu-surface-daemon.service"
install -m 0755 "${SCRIPT_DIR}/data/20-slu-surface-restore" "${SLEEP_DEST}/20-slu-surface-restore"
install -m 0644 "${SCRIPT_DIR}/data/io.github.slu_n1x.Surface.desktop" "${APP_DEST}/io.github.slu_n1x.Surface.desktop"
install -m 0644 "${SCRIPT_DIR}/data/io.github.slu_n1x.Surface.svg" "${ICON_DEST}/io.github.slu_n1x.Surface.svg"

# Ensure surface_aggregator_cdev is loaded on boot for SAM EC firmware/fan tier access
if [ -f "${MODLOAD_FILE}" ]; then
    grep -qx 'surface_aggregator_cdev' "${MODLOAD_FILE}" || echo 'surface_aggregator_cdev' >> "${MODLOAD_FILE}"
fi

# Enable systemd unit (symlink works both live and offline)
install -d "${SYSTEMD_DEST}/multi-user.target.wants"
ln -sf /etc/systemd/system/slu-surface-daemon.service \
    "${SYSTEMD_DEST}/multi-user.target.wants/slu-surface-daemon.service"

if [ "${LIVE}" -eq 1 ]; then
    # Ensure GTK4/Libadwaita/PyCairo bindings exist on live Ubuntu systems
    if ! python3 -c "import gi, cairo; gi.require_version('Gtk','4.0'); gi.require_version('Adw','1'); from gi.repository import Gtk, Adw" 2>/dev/null || \
       ! dpkg -s python3-gi-cairo >/dev/null 2>&1; then
        apt-get update -qq && apt-get install -y -qq --no-install-recommends \
            python3-gi python3-gi-cairo gir1.2-gtk-4.0 gir1.2-adw-1
    fi
    modprobe surface_aggregator_cdev 2>/dev/null || true
    systemctl daemon-reload
    systemctl reload dbus.service 2>/dev/null || true
    systemctl restart slu-surface-daemon.service
    systemctl enable slu-surface-daemon.service >/dev/null 2>&1 || true
    command -v gtk-update-icon-cache >/dev/null 2>&1 && \
        gtk-update-icon-cache -q -f /usr/share/icons/hicolor 2>/dev/null || true
    command -v update-desktop-database >/dev/null 2>&1 && \
        update-desktop-database -q /usr/share/applications 2>/dev/null || true
    echo "Installed and started GNOME Surface app + slu-surface-daemon.service"
else
    echo "Installed GNOME Surface app into ${ROOT}"
fi
