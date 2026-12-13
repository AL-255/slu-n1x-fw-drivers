# Installs staged GRUB ARM64 + kernel + initrd onto Disk 0 Partition 1 (ESP)
# and registers a safe UEFI boot entry with one-shot bootsequence so the next
# reboot boots Linux once, and any subsequent reboot returns to Windows.
# Run elevated via: sudo powershell -NoProfile -ExecutionPolicy Bypass -File install-esp-and-bootnext.ps1
param(
    [string]$StageDir = (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'n1x-ubuntu-src\esp-stage\EFI\slu-n1x'),
    [string]$LogPath = ''
)
$ErrorActionPreference = 'Stop'

if ($LogPath) {
    Start-Transcript -Path $LogPath -Force | Out-Null
}

try {
    $stage = $StageDir
    if (-not (Test-Path (Join-Path $stage 'grubaa64.efi'))) {
        throw "Staged grubaa64.efi not found in $stage. Run build first."
    }

    Write-Host "Mounting ESP to S:..."
    mountvol S: /S
    try {
        $dest = 'S:\EFI\slu-n1x'
        New-Item -ItemType Directory -Path $dest -Force | Out-Null
        New-Item -ItemType Directory -Path 'S:\slu-n1x-logs' -Force | Out-Null
        Copy-Item -Path (Join-Path $stage '*') -Destination $dest -Force
        Get-ChildItem $dest | Format-Table Name, Length -AutoSize
        $espVol = Get-Volume -DriveLetter S -ErrorAction SilentlyContinue
        if ($espVol) {
            Write-Host ("ESP Free Space after copy: {0:N1} MB / {1:N1} MB" -f ($espVol.SizeRemaining/1MB), ($espVol.Size/1MB))
        }
    } finally {
        mountvol S: /D
    }

    # Create or reuse UEFI Firmware Application boot entry for \EFI\slu-n1x\grubaa64.efi
    $fwOut = (bcdedit /enum firmware) -join "`n"
    $existingGuid = $null
    if ($fwOut -match '(?s)identifier\s+(\{[0-9a-fA-F-]+\}).*?path\s+\\EFI\\slu-n1x\\grubaa64\.efi') {
        $existingGuid = $Matches[1]
    }
    if (-not $existingGuid) {
        $copyOut = (bcdedit /copy '{bootmgr}' /d 'Surface Laptop Ultra Linux (N1X)') -join "`n"
        if ($copyOut -match '(\{[0-9a-fA-F-]+\})') {
            $existingGuid = $Matches[1]
        } else {
            throw "Failed to create UEFI boot entry: $copyOut"
        }
        bcdedit /set $existingGuid path '\EFI\slu-n1x\grubaa64.efi' | Out-Null
    }
    Write-Host "Linux UEFI boot entry: $existingGuid"
    bcdedit /set '{fwbootmgr}' bootsequence $existingGuid
    Write-Host "Set one-shot bootsequence -> $existingGuid (Windows remains permanent default)."
    bcdedit /enum '{fwbootmgr}'
    Write-Host "=== ESP + BOOTSEQUENCE INSTALL SUCCESS ==="
} catch {
    Write-Host "ERROR: $_"
    if ($LogPath) { Stop-Transcript | Out-Null }
    exit 1
}

if ($LogPath) {
    Stop-Transcript | Out-Null
}
