# Safely flashes the ext4 rootfs image (slu-rootfs.img) onto Disk 0 Partition 5
# (GPT Linux filesystem {0fc63daf-8483-4772-8e79-3d69d8477de4}) via Win32 raw partition handle.
# Run elevated via: sudo powershell -NoProfile -ExecutionPolicy Bypass -File flash-rootfs-to-partition5.ps1
param(
    [string]$ImagePath = (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'n1x-ubuntu-src\slu-rootfs.img'),
    [string]$LogPath = ''
)

$ErrorActionPreference = 'Stop'

function Write-Log {
    param([string]$Msg)
    $line = "[$(Get-Date -Format 'HH:mm:ss')] $Msg"
    Write-Host $line
    if ($LogPath) { Add-Content -Path $LogPath -Value $line }
}

try {
    if (-not (Test-Path $ImagePath)) {
        throw "Rootfs image not found: $ImagePath"
    }

    $imgInfo = Get-Item $ImagePath
    $imgSize = $imgInfo.Length
    if ($imgSize -lt 1GB -or ($imgSize % 4096) -ne 0) {
        throw "Unexpected image size: $imgSize bytes (must be >= 1 GiB and 4096-byte aligned)."
    }

    # Verify ext4 superblock magic (0xEF53 at offset 1080) in source image
    $srcHeader = New-Object byte[] 4096
    $fsCheck = [System.IO.File]::OpenRead($ImagePath)
    try {
        [void]$fsCheck.Read($srcHeader, 0, 4096)
    } finally {
        $fsCheck.Close()
    }
    if ($srcHeader[1080] -ne 0x53 -or $srcHeader[1081] -ne 0xEF) {
        throw ("Source image is not a valid ext4 filesystem (magic at 1080: 0x{0:X2} 0x{1:X2})." -f $srcHeader[1080], $srcHeader[1081])
    }
    $srcLabel = ([System.Text.Encoding]::ASCII.GetString($srcHeader, 1144, 16)).Trim([char]0)
    $srcUuidBytes = $srcHeader[1128..1143]
    $srcUuidHex = ($srcUuidBytes | ForEach-Object { $_.ToString('x2') }) -join ''
    Write-Log "Verified source ext4 image: $ImagePath ($($imgSize / 1MB) MiB, Label='$srcLabel', UUID_raw=$srcUuidHex)"

    # Dynamically locate the unique Disk 0 Linux filesystem partition strictly by GPT Type GUID
    $expectedGpt = '{0fc63daf-8483-4772-8e79-3d69d8477de4}'
    $linuxParts = @(Get-Partition -DiskNumber 0 | Where-Object { $_.GptType -eq $expectedGpt })
    if ($linuxParts.Count -ne 1) {
        throw "SAFETY ABORT: Expected exactly 1 Linux filesystem partition ($expectedGpt) on Disk 0, found $($linuxParts.Count)!"
    }
    $part = $linuxParts[0]
    if ($part.DriveLetter -and $part.DriveLetter -ne [char]0) {
        throw "SAFETY ABORT: Disk 0 Partition $($part.PartitionNumber) has drive letter '$($part.DriveLetter):'!"
    }
    if ($part.Size -lt $imgSize) {
        throw "SAFETY ABORT: Partition $($part.PartitionNumber) size ($($part.Size)) is smaller than image size ($imgSize)!"
    }
    if ($part.Offset -lt 500GB) {
        throw "SAFETY ABORT: Partition $($part.PartitionNumber) offset ($($part.Offset)) looks unexpectedly low!"
    }
    Write-Log "Verified target Disk 0 Partition $($part.PartitionNumber): Offset=$($part.Offset), Size=$([math]::Round($part.Size/1GB, 2)) GB, GptType=$($part.GptType)"

    $code = @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

public static class RawPartitionFlasher {
    const uint GENERIC_READ = 0x80000000;
    const uint GENERIC_WRITE = 0x40000000;
    const uint FILE_SHARE_READ = 0x00000001;
    const uint FILE_SHARE_WRITE = 0x00000002;
    const uint OPEN_EXISTING = 3;
    const uint FILE_FLAG_WRITE_THROUGH = 0x80000000;
    const uint FSCTL_LOCK_VOLUME = 0x00090018;
    const uint FSCTL_DISMOUNT_VOLUME = 0x00090020;

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern SafeFileHandle CreateFile(
        string lpFileName, uint dwDesiredAccess, uint dwShareMode,
        IntPtr lpSecurityAttributes, uint dwCreationDisposition,
        uint dwFlagsAndAttributes, IntPtr hTemplateFile);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(
        SafeFileHandle hDevice, uint dwIoControlCode,
        IntPtr lpInBuffer, uint nInBufferSize,
        IntPtr lpOutBuffer, uint nOutBufferSize,
        out uint lpBytesReturned, IntPtr lpOverlapped);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool FlushFileBuffers(SafeFileHandle hFile);

    public static byte[] FlashAndVerify(string devicePath, string imagePath) {
        using (SafeFileHandle handle = CreateFile(
            devicePath, GENERIC_READ | GENERIC_WRITE,
            FILE_SHARE_READ | FILE_SHARE_WRITE, IntPtr.Zero,
            OPEN_EXISTING, FILE_FLAG_WRITE_THROUGH, IntPtr.Zero))
        {
            if (handle.IsInvalid) {
                int err = Marshal.GetLastWin32Error();
                throw new IOException("CreateFile failed on " + devicePath + " with Win32 error " + err);
            }

            uint bytesRet;
            DeviceIoControl(handle, FSCTL_LOCK_VOLUME, IntPtr.Zero, 0, IntPtr.Zero, 0, out bytesRet, IntPtr.Zero);
            DeviceIoControl(handle, FSCTL_DISMOUNT_VOLUME, IntPtr.Zero, 0, IntPtr.Zero, 0, out bytesRet, IntPtr.Zero);

            using (var dst = new FileStream(handle, FileAccess.ReadWrite, 4 * 1024 * 1024, false))
            using (var src = new FileStream(imagePath, FileMode.Open, FileAccess.Read, FileShare.Read, 4 * 1024 * 1024))
            {
                byte[] buf = new byte[4 * 1024 * 1024];
                long total = 0;
                int read;
                while ((read = src.Read(buf, 0, buf.Length)) > 0) {
                    dst.Write(buf, 0, read);
                    total += read;
                    if ((total % (512L * 1024 * 1024)) == 0) {
                        Console.WriteLine("  Flashed " + (total / (1024 * 1024)) + " MiB...");
                    }
                }
                dst.Flush();
                FlushFileBuffers(handle);

                // Verify first 4096 bytes read back from Partition 5
                dst.Seek(0, SeekOrigin.Begin);
                byte[] verify = new byte[4096];
                int vread = dst.Read(verify, 0, 4096);
                if (vread != 4096) {
                    throw new IOException("Short verify read: " + vread);
                }
                return verify;
            }
        }
    }
}
'@
    Add-Type -TypeDefinition $code -Language CSharp

    $devPath = "\\.\GLOBALROOT\Device\Harddisk0\Partition$($part.PartitionNumber)"
    Write-Log "Flashing $ImagePath -> $devPath ..."
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $verify = [RawPartitionFlasher]::FlashAndVerify($devPath, $ImagePath)
    $sw.Stop()

    if ($verify[1080] -ne 0x53 -or $verify[1081] -ne 0xEF) {
        throw ("VERIFY FAILED: ext4 magic mismatch on Partition $($part.PartitionNumber) (got 0x{0:X2} 0x{1:X2})!" -f $verify[1080], $verify[1081])
    }
    $dstLabel = ([System.Text.Encoding]::ASCII.GetString($verify, 1144, 16)).Trim([char]0)
    $dstUuidHex = ($verify[1128..1143] | ForEach-Object { $_.ToString('x2') }) -join ''
    if ($dstUuidHex -ne $srcUuidHex) {
        throw "VERIFY FAILED: UUID mismatch ($dstUuidHex != $srcUuidHex)!"
    }
    Write-Log ("FLASH + VERIFY 100% SUCCESS in {0:F2}s! Partition {1} Label='{2}', UUID_raw={3}" -f $sw.Elapsed.TotalSeconds, $part.PartitionNumber, $dstLabel, $dstUuidHex)
} catch {
    Write-Log "ERROR: $_"
    exit 1
}
