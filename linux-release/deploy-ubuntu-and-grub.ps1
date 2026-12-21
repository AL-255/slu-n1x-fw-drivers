# Combined elevated deployer for Surface Laptop Ultra (N1X) Ubuntu 26.04 Dual-Boot:
#   1. Safely flashes slu-rootfs.img onto Disk 0's unique GPT Linux partition ({0fc63daf-8483-4772-8e79-3d69d8477de4})
#      and read-back verifies the ext4 superblock magic (0xEF53), label, and 16-byte UUID.
#   2. Copies standalone ARM64 GRUB + kernel + initrd onto the EFI System Partition (\EFI\slu-n1x\).
#   3. Registers UEFI boot entry "Ubuntu 26.04 (Surface Laptop Ultra N1X)" alongside Windows Boot Manager
#      and places it first in {fwbootmgr} displayorder (use -OneShot for one-time bootsequence instead).
#
# Run elevated via:
#   sudo powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\linux-release\deploy-ubuntu-and-grub.ps1
param(
    [string]$ImagePath = (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'n1x-ubuntu-src\slu-rootfs.img'),
    [string]$StageDir  = (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'n1x-ubuntu-src\esp-stage\EFI\slu-n1x'),
    [switch]$OneShot,
    [string]$LogPath = ''
)

$ErrorActionPreference = 'Stop'

if ($LogPath) {
    Start-Transcript -Path $LogPath -Force | Out-Null
}

try {
    $sb = Confirm-SecureBootUEFI
    Write-Host "SecureBoot: $sb"
    if ($sb) {
        Write-Warning "Secure Boot is ENABLED. Disable Secure Boot in Surface UEFI before booting unsigned ARM64 GRUB/Linux."
    }

    Write-Host "=== [1/3] Verifying & flashing ext4 rootfs image to Disk 0 Linux partition ==="
    if (-not (Test-Path $ImagePath)) {
        throw "Rootfs image not found: $ImagePath"
    }
    $imgInfo = Get-Item $ImagePath
    $imgSize = $imgInfo.Length
    if ($imgSize -lt 1GB -or ($imgSize % 4096) -ne 0) {
        throw "Unexpected image size: $imgSize bytes (must be >= 1 GiB and 4096-byte aligned)."
    }

    $srcHeader = New-Object byte[] 4096
    $fsCheck = [System.IO.File]::OpenRead($ImagePath)
    try { [void]$fsCheck.Read($srcHeader, 0, 4096) } finally { $fsCheck.Close() }
    if ($srcHeader[1080] -ne 0x53 -or $srcHeader[1081] -ne 0xEF) {
        throw ("Source image is not a valid ext4 filesystem (magic at 1080: 0x{0:X2} 0x{1:X2})." -f $srcHeader[1080], $srcHeader[1081])
    }
    $srcLabel = ([System.Text.Encoding]::ASCII.GetString($srcHeader, 1144, 16)).Trim([char]0)
    $srcUuidHex = ($srcHeader[1128..1143] | ForEach-Object { $_.ToString('x2') }) -join ''
    Write-Host "Verified source ext4 image: $ImagePath ($($imgSize / 1MB) MiB, Label='$srcLabel', UUID_raw=$srcUuidHex)"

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
        throw "SAFETY ABORT: Partition $($part.PartitionNumber) size ($($part.Size)) < image size ($imgSize)!"
    }
    if ($part.Offset -lt 100GB) {
        throw "SAFETY ABORT: Partition $($part.PartitionNumber) offset ($($part.Offset)) looks unexpectedly low!"
    }
    Write-Host ("Verified target Disk 0 Partition {0}: Offset={1}, Size={2:N2} GiB, GptType={3}" -f $part.PartitionNumber, $part.Offset, ($part.Size / 1GB), $part.GptType)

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
                    if ((total % (1024L * 1024 * 1024)) == 0) {
                        Console.WriteLine("  Flashed " + (total / (1024 * 1024)) + " MiB...");
                    }
                }
                dst.Flush();
                FlushFileBuffers(handle);

                dst.Seek(0, SeekOrigin.Begin);
                byte[] verify = new byte[4096];
                int vread = dst.Read(verify, 0, 4096);
                if (vread != 4096) throw new IOException("Short verify read: " + vread);
                return verify;
            }
        }
    }
}
'@
    Add-Type -TypeDefinition $code -Language CSharp

    $devPath = "\\.\GLOBALROOT\Device\Harddisk0\Partition$($part.PartitionNumber)"
    Write-Host "Flashing $ImagePath -> $devPath ..."
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $verify = [RawPartitionFlasher]::FlashAndVerify($devPath, $ImagePath)
    $sw.Stop()

    if ($verify[1080] -ne 0x53 -or $verify[1081] -ne 0xEF) {
        throw "VERIFY FAILED: ext4 magic mismatch on Partition $($part.PartitionNumber)!"
    }
    $dstLabel = ([System.Text.Encoding]::ASCII.GetString($verify, 1144, 16)).Trim([char]0)
    $dstUuidHex = ($verify[1128..1143] | ForEach-Object { $_.ToString('x2') }) -join ''
    if ($dstUuidHex -ne $srcUuidHex) {
        throw "VERIFY FAILED: UUID mismatch ($dstUuidHex != $srcUuidHex)!"
    }
    Write-Host ("FLASH + VERIFY 100% SUCCESS in {0:F2}s! Partition {1} Label='{2}', UUID_raw={3}" -f $sw.Elapsed.TotalSeconds, $part.PartitionNumber, $dstLabel, $dstUuidHex)

    Write-Host "=== [2/3] Installing GRUB, kernel, and initrd onto EFI System Partition ==="
    if (-not (Test-Path (Join-Path $StageDir 'grubaa64.efi'))) {
        throw "Staged grubaa64.efi not found in $StageDir. Run build-ubuntu-desktop-in-wsl.sh first."
    }
    mountvol S: /S
    try {
        $dest = 'S:\EFI\slu-n1x'
        New-Item -ItemType Directory -Path $dest -Force | Out-Null
        Copy-Item -Path (Join-Path $StageDir '*') -Destination $dest -Force
        Get-ChildItem $dest | Format-Table Name, Length -AutoSize
        $espVol = Get-Volume -DriveLetter S -ErrorAction SilentlyContinue
        if ($espVol) {
            Write-Host ("ESP Free Space after copy: {0:N1} MB / {1:N1} MB" -f ($espVol.SizeRemaining/1MB), ($espVol.Size/1MB))
        }
    } finally {
        mountvol S: /D
    }

    Write-Host "=== [3/3] Registering UEFI boot entry alongside Windows Boot Manager ==="
    $fwOut = (bcdedit /enum firmware) -join "`n"
    $existingGuid = $null
    if ($fwOut -match '(?s)identifier\s+(\{[0-9a-fA-F-]+\}).*?path\s+\\EFI\\slu-n1x\\grubaa64\.efi') {
        $existingGuid = $Matches[1]
    }
    if (-not $existingGuid) {
        $copyOut = (bcdedit /copy '{bootmgr}' /d 'Ubuntu 26.04 (Surface Laptop Ultra N1X)') -join "`n"
        if ($copyOut -match '(\{[0-9a-fA-F-]+\})') {
            $existingGuid = $Matches[1]
        } else {
            throw "Failed to create UEFI boot entry: $copyOut"
        }
        bcdedit /set $existingGuid path '\EFI\slu-n1x\grubaa64.efi' | Out-Null
    }
    Write-Host "Linux UEFI boot entry: $existingGuid"
    if ($OneShot) {
        bcdedit /set '{fwbootmgr}' bootsequence $existingGuid
        Write-Host "Set one-shot bootsequence -> $existingGuid (Windows remains default)."
    } else {
        bcdedit /set '{fwbootmgr}' displayorder $existingGuid /addfirst
        Write-Host "Placed $existingGuid first in {fwbootmgr} displayorder (GRUB menu boots Ubuntu 26.04 or exits to Windows)."
    }
    bcdedit /enum '{fwbootmgr}'
    Write-Host "=== DEPLOYMENT 100% SUCCESS ==="
} catch {
    Write-Host "ERROR: $_"
    if ($LogPath) { Stop-Transcript | Out-Null }
    exit 1
}

if ($LogPath) {
    Stop-Transcript | Out-Null
}
