<#
.SYNOPSIS
    Applies an incremental in-place kernel, module, and initramfs update from WSL2
    (slu-n1x-builder) to the Disk 0 Linux ext4 partition and ESP (\EFI\slu-n1x\),
    preserving all existing user files, customizations, swapfile offsets, and grub.cfg.

.DESCRIPTION
    Because Windows cannot attach the active OS boot NVMe disk (\\.\PHYSICALDRIVE0) to
    WSL2 via `wsl --mount` (ERROR_SHARING_VIOLATION), this script bridges the raw GPT
    Linux partition (\\.\GLOBALROOT\Device\Harddisk0\PartitionN) over an authenticated
    local NBD session to `/dev/nbd0` in `slu-n1x-builder`, updates `/boot` and
    `/lib/modules/<krel>`, regenerates `initramfs`, runs `e2fsck -fn`, and updates
    `vmlinuz` and `initrd.img` on the ESP without touching `grub.cfg`.
#>
param(
    [string]$Distro = 'slu-n1x-builder',
    [switch]$ElevatedWorker,
    [string]$StageDir = ''
)

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

if (-not $StageDir) {
    $StageDir = Join-Path $env:TEMP 'slu-n1x-incremental-stage'
}

if (-not $ElevatedWorker) {
    Remove-Item $StageDir -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Path $StageDir -Force | Out-Null

    $wslStage = (wsl.exe -d $Distro -u root -- wslpath -a ($StageDir -replace '\\','/')).Trim()
    $wslPy = (wsl.exe -d $Distro -u root -- wslpath -a (($scriptDir + '\update-partition-incremental-wsl.py') -replace '\\','/')).Trim()
    $endpointFile = Join-Path $StageDir 'nbd-endpoint.txt'
    $doneFile = Join-Path $StageDir 'worker.done'
    $logFile = Join-Path $StageDir 'worker.log'

    $wslProc = Start-Process -FilePath wsl.exe -ArgumentList @('-d', $Distro, '-u', 'root', '--', 'python3', '-u', $wslPy, $wslStage) `
        -NoNewWindow -PassThru -RedirectStandardOutput (Join-Path $StageDir 'wsl-out.txt') -RedirectStandardError (Join-Path $StageDir 'wsl-err.txt')

    for ($i = 0; $i -lt 100; $i++) {
        if (Test-Path $endpointFile) { break }
        Start-Sleep -Milliseconds 100
    }
    if (-not (Test-Path $endpointFile)) {
        throw "Timed out waiting for WSL2 NBD listener ($endpointFile)"
    }

    sudo powershell.exe -NoProfile -ExecutionPolicy Bypass -File $MyInvocation.MyCommand.Path -ElevatedWorker -StageDir $StageDir
    for ($t = 0; $t -lt 300; $t++) {
        if (Test-Path $doneFile) { break }
        Start-Sleep -Seconds 1
    }
    $wslProc.WaitForExit(15000) | Out-Null
    Get-Content (Join-Path $StageDir 'wsl-out.txt') -ErrorAction SilentlyContinue
    Get-Content (Join-Path $StageDir 'wsl-err.txt') -ErrorAction SilentlyContinue
    Get-Content $logFile -ErrorAction SilentlyContinue
    exit 0
}

$csCode = @"
using System;
using System.IO;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

public class Slun1xNbdServer {
    [DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    static extern SafeFileHandle CreateFileW(
        string lpFileName, uint dwDesiredAccess, uint dwShareMode,
        IntPtr lpSecurityAttributes, uint dwCreationDisposition,
        uint dwFlagsAndAttributes, IntPtr hTemplateFile);

    static void ReadExact(Stream s, byte[] buf, int offset, int count) {
        int got = 0;
        while (got < count) {
            int n = s.Read(buf, offset + got, count - got);
            if (n <= 0) throw new EndOfStreamException("Unexpected EOF");
            got += n;
        }
    }

    static uint ReadBE32(byte[] b, int o) {
        return ((uint)b[o] << 24) | ((uint)b[o+1] << 16) | ((uint)b[o+2] << 8) | (uint)b[o+3];
    }
    static ulong ReadBE64(byte[] b, int o) {
        return ((ulong)ReadBE32(b, o) << 32) | (ulong)ReadBE32(b, o + 4);
    }
    static void WriteBE32(byte[] b, int o, uint v) {
        b[o] = (byte)(v >> 24); b[o+1] = (byte)(v >> 16); b[o+2] = (byte)(v >> 8); b[o+3] = (byte)v;
    }
    static void WriteBE64(byte[] b, int o, ulong v) {
        WriteBE32(b, o, (uint)(v >> 32)); WriteBE32(b, o + 4, (uint)(v & 0xFFFFFFFFUL));
    }

    public static string Serve(string devPath, long totalBytes, string host1, string host2, int port, string token) {
        long alignedBytes = totalBytes - (totalBytes % 4096L);
        SafeFileHandle h = CreateFileW(devPath, 0xC0000000U, 3U, IntPtr.Zero, 3U, 0U, IntPtr.Zero);
        if (h.IsInvalid) throw new IOException("CreateFileW failed err=" + Marshal.GetLastWin32Error());

        using (var disk = new FileStream(h, FileAccess.ReadWrite, 4096, false)) {
            TcpClient tcp = null;
            try { tcp = new TcpClient(host1, port); } catch { tcp = new TcpClient(host2, port); }
            using (tcp) {
                tcp.NoDelay = true;
                NetworkStream ns = tcp.GetStream();
                byte[] hello = new byte[24];
                Buffer.BlockCopy(Encoding.ASCII.GetBytes(token), 0, hello, 0, 16);
                WriteBE64(hello, 16, (ulong)alignedBytes);
                ns.Write(hello, 0, 24);
                byte[] ok = new byte[3];
                ReadExact(ns, ok, 0, 3);
                if (Encoding.ASCII.GetString(ok) != "OK\n") throw new IOException("Handshake failed");

                byte[] req = new byte[28];
                byte[] rep = new byte[16];
                byte[] ioBuf = new byte[1024 * 1024];
                while (true) {
                    try { ReadExact(ns, req, 0, 28); } catch (EndOfStreamException) { break; }
                    if (ReadBE32(req, 0) != 0x25609513U) throw new IOException("Invalid NBD magic");
                    uint tf = ReadBE32(req, 4);
                    ushort cmd = (ushort)(tf & 0xFFFFU);
                    ushort flags = (ushort)(tf >> 16);
                    ulong from = ReadBE64(req, 16);
                    uint len = ReadBE32(req, 24);
                    if (cmd == 2) { disk.Flush(true); break; }
                    uint err = 0;
                    if (cmd == 0) {
                        if ((long)from + len > alignedBytes) err = 5;
                        else {
                            if (ioBuf.Length < (int)len) ioBuf = new byte[(int)len];
                            disk.Seek((long)from, SeekOrigin.Begin);
                            ReadExact(disk, ioBuf, 0, (int)len);
                        }
                        WriteBE32(rep, 0, 0x67446698U); WriteBE32(rep, 4, err);
                        Buffer.BlockCopy(req, 8, rep, 8, 8);
                        ns.Write(rep, 0, 16);
                        if (err == 0 && len > 0) ns.Write(ioBuf, 0, (int)len);
                    } else if (cmd == 1) {
                        if (ioBuf.Length < (int)len) ioBuf = new byte[(int)len];
                        ReadExact(ns, ioBuf, 0, (int)len);
                        if ((long)from + len > alignedBytes) err = 5;
                        else {
                            disk.Seek((long)from, SeekOrigin.Begin);
                            disk.Write(ioBuf, 0, (int)len);
                            if ((flags & 1) != 0) disk.Flush(true);
                        }
                        WriteBE32(rep, 0, 0x67446698U); WriteBE32(rep, 4, err);
                        Buffer.BlockCopy(req, 8, rep, 8, 8);
                        ns.Write(rep, 0, 16);
                    } else if (cmd == 3) {
                        disk.Flush(true);
                        WriteBE32(rep, 0, 0x67446698U); WriteBE32(rep, 4, 0U);
                        Buffer.BlockCopy(req, 8, rep, 8, 8);
                        ns.Write(rep, 0, 16);
                    } else {
                        WriteBE32(rep, 0, 0x67446698U); WriteBE32(rep, 4, 22U);
                        Buffer.BlockCopy(req, 8, rep, 8, 8);
                        ns.Write(rep, 0, 16);
                    }
                }
                disk.Flush(true);
            }
        }
        return "NBD update session completed cleanly.";
    }
}
"@

Add-Type -TypeDefinition $csCode -ErrorAction Stop
$log = New-Object System.Text.StringBuilder
$endpointFile = Join-Path $StageDir 'nbd-endpoint.txt'
$logFile = Join-Path $StageDir 'worker.log'
$doneFile = Join-Path $StageDir 'worker.done'

try {
    $parts = (Get-Content $endpointFile -Raw).Trim() -split '\s+'
    $port = [int]$parts[0]
    $token = $parts[1]
    $wslIp = $parts[2]

    $expectedGpt = '{0fc63daf-8483-4772-8e79-3d69d8477de4}'
    $part = Get-Partition -DiskNumber 0 | Where-Object { $_.GptType -eq $expectedGpt } | Select-Object -First 1
    if (-not $part) { throw "No Linux GPT partition found on Disk 0" }

    $devPath = "\\.\GLOBALROOT\Device\Harddisk0\Partition$($part.PartitionNumber)"
    [void]$log.AppendLine([Slun1xNbdServer]::Serve($devPath, [long]$part.Size, $wslIp, '127.0.0.1', $port, $token))

    mountvol S: /S | Out-Null
    try {
        Copy-Item -Path (Join-Path $StageDir 'vmlinuz') -Destination 'S:\EFI\slu-n1x\vmlinuz' -Force
        Copy-Item -Path (Join-Path $StageDir 'initrd.img') -Destination 'S:\EFI\slu-n1x\initrd.img' -Force
        [void]$log.AppendLine("Updated S:\EFI\slu-n1x\vmlinuz and S:\EFI\slu-n1x\initrd.img (grub.cfg preserved).")
    } finally {
        mountvol S: /D | Out-Null
    }
    [void]$log.AppendLine("STATUS=SUCCESS")
} catch {
    [void]$log.AppendLine("STATUS=ERROR: $($_.Exception.ToString())")
}
[System.IO.File]::WriteAllText($logFile, $log.ToString())
[System.IO.File]::WriteAllText($doneFile, "DONE")
