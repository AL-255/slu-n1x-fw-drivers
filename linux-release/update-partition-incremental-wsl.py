#!/usr/bin/env python3
"""
In-place WSL2 /dev/nbd0 incremental kernel, module, and initramfs updater for
Surface Laptop Ultra (2115) + NVIDIA N1X Ubuntu Desktop partitions.

Preserves all user data, home directories, systemd/libinput overrides, and
hibernation /swapfile block offsets.
"""
import fcntl
import os
import pathlib
import secrets
import shutil
import socket
import struct
import subprocess
import sys
import time

NBD_SET_SOCK = 0xAB00
NBD_SET_BLKSIZE = 0xAB01
NBD_DO_IT = 0xAB03
NBD_CLEAR_SOCK = 0xAB04
NBD_CLEAR_QUE = 0xAB05
NBD_SET_SIZE_BLOCKS = 0xAB07
NBD_DISCONNECT = 0xAB08
NBD_SET_TIMEOUT = 0xAB09
NBD_SET_FLAGS = 0xAB0A

NBD_FLAG_HAS_FLAGS = 1 << 0
NBD_FLAG_SEND_FLUSH = 1 << 2

KSRC = pathlib.Path("/root/slu-build/linux-n1x")
CARVEOUT_KO = pathlib.Path("/root/slu-build/carveout-mod/slu_n1x_carveout.ko")
NVSRC = pathlib.Path("/root/slu-build/nvidia-620.73.04")


def recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError("unexpected EOF on NBD socket")
        buf.extend(chunk)
    return bytes(buf)


def apply_incremental_update(nbd_dev: str, stage_dir: pathlib.Path):
    fstype = subprocess.run(
        ["blkid", "-s", "TYPE", "-o", "value", nbd_dev],
        capture_output=True, text=True, check=True,
    ).stdout.strip()
    uuid = subprocess.run(
        ["blkid", "-s", "UUID", "-o", "value", nbd_dev],
        capture_output=True, text=True, check=True,
    ).stdout.strip()
    if fstype != "ext4":
        raise RuntimeError(f"Refusing to mount non-ext4 partition (TYPE={fstype})")

    krel = (KSRC / "include/config/kernel.release").read_text().strip()
    print(f"[incremental] Updating ext4 UUID={uuid} to kernel {krel}...", flush=True)

    mnt = pathlib.Path("/mnt/slu-live")
    mnt.mkdir(parents=True, exist_ok=True)
    subprocess.run(["mount", "-t", "ext4", "-o", "noatime", nbd_dev, str(mnt)], check=True)
    mounted_binds = []
    try:
        shutil.copy2(KSRC / "arch/arm64/boot/Image", mnt / f"boot/vmlinuz-{krel}")
        shutil.copy2(KSRC / ".config", mnt / f"boot/config-{krel}")
        shutil.copy2(KSRC / "System.map", mnt / f"boot/System.map-{krel}")

        subprocess.run(
            ["make", "-C", str(KSRC), f"INSTALL_MOD_PATH={mnt}", "INSTALL_MOD_STRIP=1", "modules_install"],
            stdout=subprocess.DEVNULL,
            check=True,
        )
        extra_dir = mnt / f"lib/modules/{krel}/extra"
        nv_extra_dir = extra_dir / "nvidia"
        nv_extra_dir.mkdir(parents=True, exist_ok=True)
        if CARVEOUT_KO.exists():
            shutil.copy2(CARVEOUT_KO, extra_dir / "slu_n1x_carveout.ko")
        if NVSRC.exists():
            for ko in sorted(NVSRC.glob("*.ko")):
                shutil.copy2(ko, nv_extra_dir / ko.name)

        modload = mnt / "etc/modules-load.d/00-slu-n1x.conf"
        if modload.exists():
            lines = modload.read_text().splitlines()
            existing = {line.strip() for line in lines if line.strip() and not line.strip().startswith("#")}
            added = []
            for mod_name in ("ucsi_surface_hid", "thunderbolt_platform", "hid_microsoft"):
                if mod_name not in existing:
                    lines.append(mod_name)
                    added.append(mod_name)
            if added:
                modload.write_text("\n".join(lines) + "\n")

        for b in ("dev", "dev/pts", "proc", "sys", "run"):
            target = mnt / b
            target.mkdir(parents=True, exist_ok=True)
            subprocess.run(["mount", "--bind", f"/{b}", str(target)], check=True)
            mounted_binds.append(target)

        subprocess.run(["chroot", str(mnt), "depmod", "-a", krel], check=True)
        subprocess.run(["chroot", str(mnt), "/usr/sbin/update-initramfs", "-u", "-k", krel], check=True)

        stage_dir.mkdir(parents=True, exist_ok=True)
        shutil.copy2(mnt / f"boot/vmlinuz-{krel}", stage_dir / "vmlinuz")
        shutil.copy2(mnt / f"boot/initrd.img-{krel}", stage_dir / "initrd.img")
        subprocess.run(["sync"], check=True)
    finally:
        for target in reversed(mounted_binds):
            subprocess.run(["umount", str(target)], check=False)
        subprocess.run(["sync"], check=True)
        subprocess.run(["umount", str(mnt)], check=True)

    subprocess.run(["e2fsck", "-fn", nbd_dev], check=True)
    print("[incremental] Partition update and read-only e2fsck verification succeeded.", flush=True)


def main():
    if len(sys.argv) < 2:
        raise SystemExit("Usage: update-partition-incremental-wsl.py <stage_dir>")
    stage_dir = pathlib.Path(sys.argv[1])
    stage_dir.mkdir(parents=True, exist_ok=True)
    endpoint_file = stage_dir / "nbd-endpoint.txt"

    subprocess.run(["modprobe", "nbd"], check=True)
    nbd_dev = "/dev/nbd0"

    token = secrets.token_hex(8)
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("0.0.0.0", 0))
    srv.listen(1)
    srv.settimeout(60)
    port = srv.getsockname()[1]

    wsl_ips = subprocess.run(["hostname", "-I"], capture_output=True, text=True).stdout.split()
    wsl_ip = wsl_ips[0] if wsl_ips else "127.0.0.1"
    endpoint_file.write_text(f"{port} {token} {wsl_ip}\n")

    conn, _ = srv.accept()
    srv.close()
    conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)

    hdr = recv_exact(conn, 24)
    rx_token = hdr[:16].decode("ascii", errors="replace")
    (size_bytes,) = struct.unpack(">Q", hdr[16:24])
    if rx_token != token or size_bytes < 16 * 1024 * 1024 or (size_bytes % 4096) != 0:
        conn.close()
        raise RuntimeError("NBD handshake validation failed")
    conn.sendall(b"OK\n")

    nbd_fd = os.open(nbd_dev, os.O_RDWR)
    for clear_op in (NBD_CLEAR_QUE, NBD_CLEAR_SOCK):
        try:
            fcntl.ioctl(nbd_fd, clear_op)
        except OSError:
            pass

    fcntl.ioctl(nbd_fd, NBD_SET_BLKSIZE, 4096)
    fcntl.ioctl(nbd_fd, NBD_SET_SIZE_BLOCKS, size_bytes // 4096)
    fcntl.ioctl(nbd_fd, NBD_SET_FLAGS, NBD_FLAG_HAS_FLAGS | NBD_FLAG_SEND_FLUSH)
    fcntl.ioctl(nbd_fd, NBD_SET_TIMEOUT, 300)
    fcntl.ioctl(nbd_fd, NBD_SET_SOCK, conn.fileno())

    pid = os.fork()
    if pid == 0:
        try:
            fcntl.ioctl(nbd_fd, NBD_DO_IT)
        except OSError:
            pass
        for clear_op in (NBD_CLEAR_QUE, NBD_CLEAR_SOCK):
            try:
                fcntl.ioctl(nbd_fd, clear_op)
            except OSError:
                pass
        os.close(nbd_fd)
        conn.close()
        os._exit(0)

    conn.close()
    try:
        for _ in range(50):
            if int(pathlib.Path("/sys/block/nbd0/size").read_text().strip()) > 0:
                break
            time.sleep(0.1)
        else:
            raise RuntimeError("/dev/nbd0 did not become ready")
        apply_incremental_update(nbd_dev, stage_dir)
    finally:
        try:
            fcntl.ioctl(nbd_fd, NBD_DISCONNECT)
        except OSError:
            pass
        os.close(nbd_fd)
        os.waitpid(pid, 0)
        if endpoint_file.exists():
            endpoint_file.unlink()


if __name__ == "__main__":
    main()
