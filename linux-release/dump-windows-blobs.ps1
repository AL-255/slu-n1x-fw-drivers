# Comprehensive Windows firmware, driver, calibration, and ACPI/SMBIOS blob dumper
# for Microsoft Surface Laptop Ultra (2115) + NVIDIA N1X (MT89xx/MT8901).
#
# Run elevated on Windows ARM64:
#   sudo powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\linux-release\dump-windows-blobs.ps1
#
# Or customize output path / options:
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\linux-release\dump-windows-blobs.ps1 `
#       -OutDir C:\n1x-windows-blobs -IncludeLargeGpuDlls -Zip
#
# Outputs (default: ..\n1x-windows-blobs\ sibling to repo, outside git):
#   - driverstore\         Matched DriverStore packages preserving original layout (.inf/.sys/.bin/.img/...)
#   - blobs-by-subsystem\  Pure firmware/tuning/calibration blobs grouped by Linux subsystem
#   - extra-dirs\          Blobs from C:\Windows\Firmware, color ICC/ICM profiles, System32\drivers, ProgramData
#   - firmware-tables\     Raw ACPI tables (GetSystemFirmwareTable + HKLM\HARDWARE\ACPI all SSDTs) & SMBIOS
#   - registry\            Hardware Enum (NVDA*/MSHW*/MSFW*/OVTI*/SMO55*/SOUNDWIRE), Services, ESRT exports
#   - metadata\            PnP device/driver inventory, ESRT, INF firmware refs, SHA-256 manifest.json
#   - SUMMARY.md           Human-readable inventory of everything dumped

param(
    [string]$OutDir = (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'n1x-windows-blobs'),
    [switch]$IncludeLargeGpuDlls,
    [switch]$SkipPeDrivers,
    [switch]$SkipAcpiAndSmbios,
    [switch]$SkipRegistryDump,
    [switch]$Zip
)

$ErrorActionPreference = 'Stop'

# Pure-ASCII helper for clean directory creation
function Ensure-Dir {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
    }
}

function Sanitize-Name {
    param([string]$Name)
    if ([string]::IsNullOrEmpty($Name)) { return 'unnamed' }
    return ($Name -replace '[^A-Za-z0-9._\-]', '_')
}

function Format-Bytes {
    param([int64]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:N2} GiB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N2} MiB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N1} KiB' -f ($Bytes / 1KB)) }
    return ("$Bytes B")
}

# Extension sets
$FirmwareExts = @(
    '.bin', '.img', '.fw', '.mbn', '.elf', '.cap', '.rom', '.ucode',
    '.fls', '.dfu', '.tbin', '.fwp', '.pak', '.enc', '.sig', '.p7s',
    '.hex', '.s19', '.ihex', '.fwbin', '.b00', '.b01', '.b02', '.mdt'
)
$TuningDataExts = @(
    '.icm', '.icc', '.cal', '.lut', '.tun', '.tof', '.set', '.tbl',
    '.coef', '.apx', '.sfd', '.axml', '.pb', '.dat', '.cfg', '.ini',
    '.conf', '.json', '.xml', '.prof', '.txt', '.csv', '.reg'
)
$ManifestExts = @('.inf', '.cat', '.pnf')
$PeExts = @('.sys', '.dll', '.exe', '.efi')

$AllBlobExts = @()
$AllBlobExts += $FirmwareExts
$AllBlobExts += $TuningDataExts

function Classify-Subsystem {
    param(
        [string]$Name,
        [string]$InfText
    )
    $hay = ($Name + "`n" + $InfText).ToLowerInvariant()
    if ($hay -match 'nvda8200|msfw1111|scp0|mtk.?scp|sensor.?hub|sensor.?co|sensh') { return 'scp-sensors' }
    if ($hay -match 'nvda28[0-9a-f]{2}|nvccu|ovti02c1|ov02c10|smo55f1|vd55g1|isp8|mt8991|mt8971|mt6991|camera|camf|cami|seni|gce0|gce1|ccu0') { return 'camera-isp' }
    if ($hay -match 'nvda830[1-3]|nvda9022|nvda9100|nvda2014|rt1320|rt721|025d|soundwire|sdca|mt8901.?aud|adsp|hifi5|hifi1|dolby|realtek.?aud|rtkaud|waves|fortemedia|audio|hda') { return 'audio-dsp-sdw' }
    if ($hay -match 'nvda200a|dla0|nvda300|svp0|dev_2e03|gb20b|nv_disp|nvdm|nvlddmkm|gsp_|nvidia.?gpu|display.?driver|cuda|npu') { return 'gpu-npu-svp' }
    if ($hay -match 'mt7925|ven_14c3|vid_13d3|pid_3609|mt6639|mtkwl|mtkbt|wlan|wifi|bluetooth') { return 'wifi-bt' }
    if ($hay -match 'nvda8100|nvda800[01]|acpi0015|dev_22cf|usb4|retimer|tcpm|ucsi|thunderbolt|xhci') { return 'usb4-retimer' }
    if ($hay -match 'nvda860[01]|rot0|rot1|pluton|sroot|tpm2|ff-a') { return 'security-rot' }
    if ($hay -match 'mshw0084|mshw0733|mshw0734|mshw0735|mshw0794|mshw0040|mshw0380|mshw0800|04f3|3358|1fd2|4003|045e|0cc7|0c97|surface.?sam|surface.?hid|surface.?touch|surface.?kbd|elan|haptic|touchpad') { return 'surface-ec-input' }
    if ($hay -match 'lgd07cd|\.icm|\.icc|color.?profile|tcon|panel|edp') { return 'display-icc' }
    if ($hay -match 'uefi\\res_|firmware|capsule|surfaceuefi|esrt|nvme|rtsx|525a|1069') { return 'uefi-capsule-storage' }
    if ($hay -match 'nvda6210|nvda8400|nvda8810|nvda9221|nvda0200|nvda0210|nvda0240|sspm|pepd|mtel|pwrap|i2c|spi|uart|gpio|pinctrl|mt8901') { return 'soc-bus-power' }
    return 'other'
}

$swTotal = [System.Diagnostics.Stopwatch]::StartNew()
$errors = New-Object System.Collections.Generic.List[string]
$manifestEntries = New-Object System.Collections.Generic.List[object]
$copiedSubsysBlobs = New-Object System.Collections.Generic.List[object]

# Check elevation
$isAdmin = $false
try {
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    $isAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
} catch {
    $isAdmin = $false
}

Write-Host "========================================================================"
Write-Host " Surface Laptop Ultra (2115) + NVIDIA N1X Windows Blob Dumper"
Write-Host "========================================================================"
Write-Host "Output directory : $OutDir"
Write-Host "Elevated (Admin) : $isAdmin"
if (-not $isAdmin) {
    Write-Warning "Not running as Administrator! ACPI registry tables, FirmwareResources, and some DriverStore/Registry keys may be incomplete. Recommended: run via elevated PowerShell or 'sudo powershell.exe'."
}

Ensure-Dir $OutDir
$dirDriverStore = Join-Path $OutDir 'driverstore'
$dirBySubsys    = Join-Path $OutDir 'blobs-by-subsystem'
$dirExtra       = Join-Path $OutDir 'extra-dirs'
$dirFwTables    = Join-Path $OutDir 'firmware-tables'
$dirAcpiStatic  = Join-Path (Join-Path $dirFwTables 'acpi') 'static'
$dirAcpiReg     = Join-Path (Join-Path $dirFwTables 'acpi') 'registry'
$dirSmbios      = Join-Path $dirFwTables 'smbios'
$dirRegistry    = Join-Path $OutDir 'registry'
$dirMeta        = Join-Path $OutDir 'metadata'

foreach ($d in @($dirDriverStore, $dirBySubsys, $dirExtra, $dirAcpiStatic, $dirAcpiReg, $dirSmbios, $dirRegistry, $dirMeta)) {
    Ensure-Dir $d
}

$transcriptPath = Join-Path $dirMeta 'dump-log.txt'
Start-Transcript -Path $transcriptPath -Force | Out-Null

try {
    # =========================================================================
    # [1/6] System, PnP Device, Signed Driver, and ESRT Inventory
    # =========================================================================
    Write-Host "`n=== [1/6] Collecting system, PnP device, driver, and ESRT inventory ==="

    $sysInfo = [ordered]@{
        dumpedAtUtc = (Get-Date).ToUniversalTime().ToString('o')
        isAdmin     = $isAdmin
        computer    = $null
        bios        = $null
        os          = $null
    }
    try {
        $cs = Get-CimInstance Win32_ComputerSystem
        $sysInfo.computer = [ordered]@{
            Manufacturer = $cs.Manufacturer
            Model        = $cs.Model
            SystemSKUNumber = $cs.SystemSKUNumber
            TotalPhysicalMemory = $cs.TotalPhysicalMemory
        }
    } catch { $errors.Add("Win32_ComputerSystem: $_") }
    try {
        $bios = Get-CimInstance Win32_BIOS
        $sysInfo.bios = [ordered]@{
            Manufacturer      = $bios.Manufacturer
            SMBIOSBIOSVersion = $bios.SMBIOSBIOSVersion
            ReleaseDate       = [string]$bios.ReleaseDate
        }
    } catch { $errors.Add("Win32_BIOS: $_") }
    try {
        $os = Get-CimInstance Win32_OperatingSystem
        $sysInfo.os = [ordered]@{
            Caption        = $os.Caption
            Version        = $os.Version
            BuildNumber    = $os.BuildNumber
            OSArchitecture = $os.OSArchitecture
        }
    } catch { $errors.Add("Win32_OperatingSystem: $_") }

    $sysInfo | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $dirMeta 'system-info.json') -Encoding UTF8

    # pnputil /enum-drivers
    $pnpUtilOut = ''
    try {
        $pnpUtilOut = (pnputil.exe /enum-drivers 2>&1) -join "`r`n"
        Set-Content -LiteralPath (Join-Path $dirMeta 'pnputil-drivers.txt') -Value $pnpUtilOut -Encoding UTF8
    } catch {
        $errors.Add("pnputil /enum-drivers: $_")
    }

    # Parse OEM INF -> Original INF mapping from pnputil output
    $oemOrigInfNames = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($line in ($pnpUtilOut -split "`r?`n")) {
        if ($line -match 'Original Name\s*:\s*(\S+\.inf)') {
            [void]$oemOrigInfNames.Add($Matches[1])
        }
    }
    Write-Host "  Found $($oemOrigInfNames.Count) third-party OEM driver INF(s) via pnputil."

    # Active PnP signed drivers
    $signedDrivers = @()
    $matchedInfNames = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $matchedServices = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $hwMatchRegex = 'NVDA|MSHW|MSFW|OVTI|SMO55|VEN_10DE|VEN_14C3|VID_13D3|VEN_10EC|VEN_1C5C|MAN_025D|04F3|3358|1FD2|4003|045E|0CC7|0C97|LGD07CD|UEFI\\RES_|SOUNDWIRE|SDCA|ACPI0015|PNP0C51|SURFACE|MT89|RT721|RT1320'

    try {
        $rawSigned = @(Get-CimInstance Win32_PnPSignedDriver)
        foreach ($d in $rawSigned) {
            $inf = [string]$d.InfName
            $hwid = [string]$d.HardWareID
            $devId = [string]$d.DeviceID
            $prov = [string]$d.DriverProviderName
            $isInteresting = ($inf -like 'oem*.inf') -or ($hwid -match $hwMatchRegex) -or ($devId -match $hwMatchRegex) -or ($prov -match 'NVIDIA|MediaTek|Realtek|Elan|OmniVision|Dolby|Microsoft.*Surface')
            if ($isInteresting) {
                if ($inf) { [void]$matchedInfNames.Add($inf) }
                $signedDrivers += [ordered]@{
                    DeviceName         = $d.DeviceName
                    DeviceClass        = $d.DeviceClass
                    DeviceID           = $devId
                    HardWareID         = $hwid
                    InfName            = $inf
                    DriverProviderName = $prov
                    DriverVersion      = $d.DriverVersion
                    DriverDate         = [string]$d.DriverDate
                    Signer             = $d.Signer
                }
            }
        }
        $signedDrivers | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $dirMeta 'pnp-signed-drivers.json') -Encoding UTF8
        Write-Host "  Recorded $($signedDrivers.Count) relevant signed PnP driver binding(s)."
    } catch {
        $errors.Add("Win32_PnPSignedDriver: $_")
    }

    # Detailed PnP device properties for relevant devices
    $pnpList = @()
    try {
        $allPnp = @(Get-PnpDevice)
        foreach ($dev in $allPnp) {
            $inst = [string]$dev.InstanceId
            $cls  = [string]$dev.Class
            if (($inst -match $hwMatchRegex) -or ($cls -in @('Firmware', 'Camera', 'Sensor', 'MEDIA', 'AudioEndpoint', 'Display', 'Net', 'Bluetooth', 'USB', 'HIDClass', 'Biometric'))) {
                $props = @{}
                foreach ($key in @(
                    'DEVPKEY_Device_HardwareIds',
                    'DEVPKEY_Device_CompatibleIds',
                    'DEVPKEY_Device_Service',
                    'DEVPKEY_Device_DriverInfPath',
                    'DEVPKEY_Device_DriverProvider',
                    'DEVPKEY_Device_DriverVersion',
                    'DEVPKEY_Device_LocationInfo',
                    'DEVPKEY_Device_BiosDeviceName'
                )) {
                    try {
                        $val = (Get-PnpDeviceProperty -InstanceId $inst -KeyName $key -ErrorAction SilentlyContinue).Data
                        if ($null -ne $val) { $props[$key] = $val }
                    } catch { }
                }
                if ($props['DEVPKEY_Device_Service']) {
                    [void]$matchedServices.Add([string]$props['DEVPKEY_Device_Service'])
                }
                if ($props['DEVPKEY_Device_DriverInfPath']) {
                    [void]$matchedInfNames.Add([string]$props['DEVPKEY_Device_DriverInfPath'])
                }
                $pnpList += [ordered]@{
                    InstanceId   = $inst
                    FriendlyName = $dev.FriendlyName
                    Class        = $cls
                    Status       = $dev.Status
                    Problem      = $dev.Problem
                    Service      = $props['DEVPKEY_Device_Service']
                    DriverInf    = $props['DEVPKEY_Device_DriverInfPath']
                    Provider     = $props['DEVPKEY_Device_DriverProvider']
                    Version      = $props['DEVPKEY_Device_DriverVersion']
                    BiosName     = $props['DEVPKEY_Device_BiosDeviceName']
                    Location     = $props['DEVPKEY_Device_LocationInfo']
                    HardwareIds  = $props['DEVPKEY_Device_HardwareIds']
                    CompatIds    = $props['DEVPKEY_Device_CompatibleIds']
                }
            }
        }
        $pnpList | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $dirMeta 'pnp-devices.json') -Encoding UTF8
        Write-Host "  Recorded $($pnpList.Count) relevant PnP device(s) and $($matchedServices.Count) service(s)."
    } catch {
        $errors.Add("Get-PnpDevice: $_")
    }

    # UEFI ESRT firmware resources
    $esrtEntries = @()
    try {
        $fwResKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\FirmwareResources'
        if (Test-Path -LiteralPath $fwResKey) {
            foreach ($sub in (Get-ChildItem -LiteralPath $fwResKey -ErrorAction SilentlyContinue)) {
                $itemProps = Get-ItemProperty -LiteralPath $sub.PSPath -ErrorAction SilentlyContinue
                $entry = [ordered]@{ Guid = $sub.PSChildName }
                foreach ($p in $itemProps.PSObject.Properties) {
                    if ($p.Name -notlike 'PS*') { $entry[$p.Name] = $p.Value }
                }
                $esrtEntries += $entry
            }
        }
        $esrtEntries | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $dirMeta 'esrt-firmware.json') -Encoding UTF8
        Write-Host "  Recorded $($esrtEntries.Count) UEFI ESRT firmware resource(s)."
    } catch {
        $errors.Add("ESRT FirmwareResources: $_")
    }

    # =========================================================================
    # [2/6] Scan & Dump DriverStore Packages and Categorized Blobs
    # =========================================================================
    Write-Host "`n=== [2/6] Scanning C:\Windows\System32\DriverStore\FileRepository ==="

    $fileRepo = Join-Path $env:SystemRoot 'System32\DriverStore\FileRepository'
    if (-not (Test-Path -LiteralPath $fileRepo)) {
        throw "DriverStore FileRepository not found at $fileRepo"
    }

    # Map OEM INF -> exact DriverStore package folder via DriverDatabase (locale-independent)
    $oemPkgFolders = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    try {
        $drvInfDb = 'HKLM:\SYSTEM\DriverDatabase\DriverInfFiles'
        if (Test-Path -LiteralPath $drvInfDb) {
            foreach ($k in (Get-ChildItem -LiteralPath $drvInfDb -ErrorAction SilentlyContinue)) {
                if ($k.PSChildName -like 'oem*.inf') {
                    $defVal = $k.GetValue('')
                    if ($defVal) { [void]$oemPkgFolders.Add([string]$defVal) }
                }
            }
        }
    } catch { }

    $oemInfBasenames = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($n in $oemOrigInfNames) {
        [void]$oemInfBasenames.Add([System.IO.Path]::GetFileNameWithoutExtension($n))
    }

    $pkgNameRegex = '(?i)^(nv|mtk|mediatek|surface|mshw|msfw|rtk|realtek|rtsx|elan|ovti|ov02|vd55|smo55|isp|ccu|scp|dla|svp|adsp|sdw|sdca|soundwire|dolby|waves|fortemedia|mt7925|usb4|retimer|sam|pluton|sroot|lgd|cam|sen|haptic|touch|pep|sspm|pwrap|gce|hda)|nvda|mt89|mt69|rt721|rt1320|025d|2e03|7925|3609|04f3|3358|1fd2|0cc7|0c97|surface|mediatek|nvidia|realtek|elan|dolby|pluton|retimer'
    $inboxSkipRegex = '(?i)^(prn|c_|kbd|ntprint|msprint|fax|wpd|wdma|bthprint|megasas|lsi_|iaStor|amd|igdlh|iigd|qcom|qc)'

    $allPkgDirs = @(Get-ChildItem -LiteralPath $fileRepo -Directory -ErrorAction SilentlyContinue)
    $selectedPkgs = New-Object System.Collections.Generic.List[object]
    $selectedPkgPaths = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($pkg in $allPkgDirs) {
        $pkgName = $pkg.Name
        $reason = $null

        # Check 1: Matches an OEM driver package from DriverDatabase or pnputil
        $infPrefix = ($pkgName -split '\.inf_')[0]
        if ($oemPkgFolders.Contains($pkgName) -or $oemInfBasenames.Contains($infPrefix)) {
            $reason = 'oem-driver'
        }

        # Check 2: Matches known N1X / Surface / MediaTek / NVIDIA / Realtek / Elan / Camera / Audio package name
        if (-not $reason -and ($pkgName -match $pkgNameRegex)) {
            $reason = 'name-match'
        }

        # Check 3: Contains an INF referencing our hardware IDs
        $infs = @(Get-ChildItem -LiteralPath $pkg.FullName -Filter '*.inf' -File -ErrorAction SilentlyContinue)
        $infText = ''
        if ($infs.Count -gt 0) {
            try {
                $infText = (Get-Content -LiteralPath $infs[0].FullName -Raw -ErrorAction SilentlyContinue)
                if ($null -eq $infText) { $infText = '' }
            } catch { $infText = '' }
        }
        if (-not $reason -and $infText -and ($infText -match $hwMatchRegex)) {
            $reason = 'inf-hwid-match'
        }

        # Check 4: Catch-all - package contains any pure firmware blob extension (unless obvious unrelated inbox driver)
        if (-not $reason -and ($pkgName -notmatch $inboxSkipRegex)) {
            $fwFiles = @(Get-ChildItem -LiteralPath $pkg.FullName -Recurse -File -ErrorAction SilentlyContinue | Where-Object {
                $FirmwareExts -contains $_.Extension.ToLowerInvariant()
            })
            if ($fwFiles.Count -gt 0) {
                $reason = 'contains-fw-blob'
            }
        }

        if ($reason) {
            if ($selectedPkgPaths.Add($pkg.FullName)) {
                $subsys = Classify-Subsystem -Name $pkgName -InfText $infText
                $selectedPkgs.Add([pscustomobject]@{
                    Dir       = $pkg
                    Name      = $pkgName
                    Reason    = $reason
                    Subsystem = $subsys
                    InfText   = $infText
                })
            }
        }
    }

    Write-Host "  Matched $($selectedPkgs.Count) / $($allPkgDirs.Count) DriverStore packages."

    $infFwRefs = New-Object System.Collections.Generic.List[object]
    $pkgSummary = New-Object System.Collections.Generic.List[object]
    $fwRefRegex = '(?i)\b([A-Za-z0-9_\-\.]+\.(?:bin|img|fw|mbn|elf|cap|rom|ucode|dat|cal|lut|icm|icc|tun|sfd|xml|json|cfg|fls|dfu|fwp|pak))\b'
    $largeGpuThreshold = 15MB

    foreach ($pkgObj in $selectedPkgs) {
        $pkgDir  = $pkgObj.Dir
        $pkgName = $pkgObj.Name
        $subsys  = $pkgObj.Subsystem
        $dstPkg  = Join-Path $dirDriverStore $pkgName
        Ensure-Dir $dstPkg

        $pkgFiles = @(Get-ChildItem -LiteralPath $pkgDir.FullName -Recurse -File -ErrorAction SilentlyContinue)
        $pkgTotalSize = ($pkgFiles | Measure-Object -Property Length -Sum).Sum
        if ($null -eq $pkgTotalSize) { $pkgTotalSize = 0 }
        $isHugeGpuPkg = ($pkgTotalSize -gt 250MB) -and ($pkgName -match '(?i)^(nv_disp|nvdm|nvlt|nvmi|nv_)')

        $copiedCount = 0
        $skippedLargeCount = 0
        $copiedBytes = [int64]0
        $fwBlobCount = 0

        foreach ($f in $pkgFiles) {
            $ext = $f.Extension.ToLowerInvariant()
            $rel = $f.FullName.Substring($pkgDir.FullName.Length).TrimStart('\')

            # Decide whether to copy into driverstore\
            $shouldCopy = $true
            if ($SkipPeDrivers -and ($PeExts -contains $ext)) {
                $shouldCopy = $false
            } elseif ($isHugeGpuPkg -and (-not $IncludeLargeGpuDlls) -and ($ext -in @('.dll', '.exe')) -and ($f.Length -gt $largeGpuThreshold)) {
                $shouldCopy = $false
                $skippedLargeCount++
            }

            if ($shouldCopy) {
                $dstFile = Join-Path $dstPkg $rel
                Ensure-Dir (Split-Path -Parent $dstFile)
                try {
                    Copy-Item -LiteralPath $f.FullName -Destination $dstFile -Force
                    $copiedCount++
                    $copiedBytes += $f.Length
                } catch {
                    $errors.Add("Copy DriverStore file '$($f.FullName)': $_")
                }
            }

            # Mirror pure firmware & tuning/calibration files into blobs-by-subsystem\<subsystem>\
            if ($AllBlobExts -contains $ext) {
                $subDir = Join-Path $dirBySubsys $subsys
                Ensure-Dir $subDir
                $shortPkg = ($pkgName -split '_arm64_')[0]
                if ($shortPkg.Length -gt 40) { $shortPkg = $shortPkg.Substring(0, 40) }
                $flatName = Sanitize-Name ("{0}__{1}" -f $shortPkg, ($rel -replace '\\', '__'))
                if ($flatName.Length -gt 140) {
                    $hashSuffix = ($f.FullName.GetHashCode().ToString('x8'))
                    $flatName = $flatName.Substring(0, 120) + '_' + $hashSuffix + $ext
                }
                $subDst = Join-Path $subDir $flatName
                try {
                    Copy-Item -LiteralPath $f.FullName -Destination $subDst -Force
                    $isPureFw = ($FirmwareExts -contains $ext) -or ($ext -in @('.icm', '.icc'))
                    if ($isPureFw) { $fwBlobCount++ }
                    $copiedSubsysBlobs.Add([ordered]@{
                        Subsystem  = $subsys
                        Package    = $pkgName
                        FileName   = $f.Name
                        RelPath    = $rel
                        Extension  = $ext
                        Size       = $f.Length
                        IsPureFw   = $isPureFw
                        SourcePath = $f.FullName
                        DumpPath   = $subDst
                    })
                } catch {
                    $errors.Add("Copy subsystem blob '$($f.FullName)': $_")
                }
            }

            # Extract firmware file references from .inf files
            if ($ext -eq '.inf') {
                try {
                    $txt = Get-Content -LiteralPath $f.FullName -Raw -ErrorAction SilentlyContinue
                    if ($txt) {
                        $matchesFound = [regex]::Matches($txt, $fwRefRegex)
                        $refs = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
                        foreach ($m in $matchesFound) {
                            [void]$refs.Add($m.Groups[1].Value)
                        }
                        if ($refs.Count -gt 0) {
                            $infFwRefs.Add([ordered]@{
                                Package   = $pkgName
                                Subsystem = $subsys
                                InfFile   = $rel
                                Refs      = @($refs | Sort-Object)
                            })
                        }
                    }
                } catch { }
            }
        }

        $pkgSummary.Add([ordered]@{
            Package           = $pkgName
            Subsystem         = $subsys
            MatchReason       = $pkgObj.Reason
            TotalSourceBytes  = $pkgTotalSize
            CopiedFiles       = $copiedCount
            CopiedBytes       = $copiedBytes
            PureFwBlobs       = $fwBlobCount
            SkippedLargeDlls  = $skippedLargeCount
        })
    }

    $infFwRefs | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $dirMeta 'inf-firmware-refs.json') -Encoding UTF8
    $pkgSummary | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $dirMeta 'driverstore-packages.json') -Encoding UTF8
    Write-Host "  Dumped $($pkgSummary.Count) DriverStore packages and $($copiedSubsysBlobs.Count) firmware/tuning blobs."

    # =========================================================================
    # [3/6] Dump Non-DriverStore Firmware, Color Profiles, and OEM Calibration
    # =========================================================================
    Write-Host "`n=== [3/6] Scanning non-DriverStore firmware, color profiles, and OEM folders ==="

    $extraSources = @(
        @{ Label = 'windows-firmware';    Path = (Join-Path $env:SystemRoot 'Firmware');                        Exts = $null;            Subsys = 'uefi-capsule-storage' },
        @{ Label = 'color-profiles';      Path = (Join-Path $env:SystemRoot 'System32\spool\drivers\color');    Exts = @('.icm', '.icc'); Subsys = 'display-icc' },
        @{ Label = 'system32-drivers-fw'; Path = (Join-Path $env:SystemRoot 'System32\drivers');                Exts = $FirmwareExts;    Subsys = 'other' },
        @{ Label = 'programdata-surface'; Path = (Join-Path $env:ProgramData 'Microsoft\Surface');              Exts = $AllBlobExts;     Subsys = 'surface-ec-input' },
        @{ Label = 'programdata-realtek'; Path = (Join-Path $env:ProgramData 'Realtek');                        Exts = $AllBlobExts;     Subsys = 'audio-dsp-sdw' },
        @{ Label = 'programdata-dolby';   Path = (Join-Path $env:ProgramData 'Dolby');                          Exts = $AllBlobExts;     Subsys = 'audio-dsp-sdw' },
        @{ Label = 'programdata-mediatek';Path = (Join-Path $env:ProgramData 'MediaTek');                       Exts = $AllBlobExts;     Subsys = 'soc-bus-power' }
    )

    $extraCount = 0
    foreach ($src in $extraSources) {
        if (-not (Test-Path -LiteralPath $src.Path)) { continue }
        $dstRoot = Join-Path $dirExtra $src.Label
        $files = @(Get-ChildItem -LiteralPath $src.Path -Recurse -File -ErrorAction SilentlyContinue)
        foreach ($f in $files) {
            $ext = $f.Extension.ToLowerInvariant()
            if ($null -ne $src.Exts -and ($src.Exts -notcontains $ext)) { continue }
            $rel = $f.FullName.Substring($src.Path.Length).TrimStart('\')
            $dstFile = Join-Path $dstRoot $rel
            Ensure-Dir (Split-Path -Parent $dstFile)
            try {
                Copy-Item -LiteralPath $f.FullName -Destination $dstFile -Force
                $extraCount++
                $subDir = Join-Path $dirBySubsys $src.Subsys
                Ensure-Dir $subDir
                $flatExtra = Sanitize-Name ("{0}__{1}" -f $src.Label, ($rel -replace '\\', '__'))
                if ($flatExtra.Length -gt 140) {
                    $hashSuffix = ($f.FullName.GetHashCode().ToString('x8'))
                    $flatExtra = $flatExtra.Substring(0, 120) + '_' + $hashSuffix + $ext
                }
                $subDst = Join-Path $subDir $flatExtra
                Copy-Item -LiteralPath $f.FullName -Destination $subDst -Force
                $copiedSubsysBlobs.Add([ordered]@{
                    Subsystem  = $src.Subsys
                    Package    = $src.Label
                    FileName   = $f.Name
                    RelPath    = $rel
                    Extension  = $ext
                    Size       = $f.Length
                    IsPureFw   = ($FirmwareExts -contains $ext) -or ($ext -in @('.icm', '.icc'))
                    SourcePath = $f.FullName
                    DumpPath   = $subDst
                })
            } catch {
                $errors.Add("Copy extra file '$($f.FullName)': $_")
            }
        }
    }

    # Also grab any top-level firmware blobs matching nv*/mtk*/rtk*/surface* directly in System32
    try {
        $sys32 = Join-Path $env:SystemRoot 'System32'
        $sys32Blobs = @(Get-ChildItem -LiteralPath $sys32 -File -ErrorAction SilentlyContinue | Where-Object {
            ($FirmwareExts -contains $_.Extension.ToLowerInvariant()) -and
            ($_.Name -match '(?i)^(nv|mtk|rtk|surface|scp|ccu|isp|dla|adsp|sdw|elan|ovti|mt89|mt79)')
        })
        if ($sys32Blobs.Count -gt 0) {
            $dstRoot = Join-Path $dirExtra 'system32-fw'
            Ensure-Dir $dstRoot
            foreach ($f in $sys32Blobs) {
                $ext = $f.Extension.ToLowerInvariant()
                $dstFile = Join-Path $dstRoot $f.Name
                Copy-Item -LiteralPath $f.FullName -Destination $dstFile -Force
                $extraCount++
                $subsys = Classify-Subsystem -Name $f.Name -InfText ''
                $subDir = Join-Path $dirBySubsys $subsys
                Ensure-Dir $subDir
                $subDst = Join-Path $subDir (Sanitize-Name ("system32__{0}" -f $f.Name))
                Copy-Item -LiteralPath $f.FullName -Destination $subDst -Force
                $copiedSubsysBlobs.Add([ordered]@{
                    Subsystem  = $subsys
                    Package    = 'system32-fw'
                    FileName   = $f.Name
                    RelPath    = $f.Name
                    Extension  = $ext
                    Size       = $f.Length
                    IsPureFw   = $true
                    SourcePath = $f.FullName
                    DumpPath   = $subDst
                })
            }
        }
    } catch {
        $errors.Add("System32 firmware scan: $_")
    }
    Write-Host "  Dumped $extraCount file(s) from non-DriverStore firmware/color/OEM locations."

    # =========================================================================
    # [4/6] Dump Raw ACPI Tables (API + Registry all SSDTs) and SMBIOS
    # =========================================================================
    if (-not $SkipAcpiAndSmbios) {
        Write-Host "`n=== [4/6] Dumping ACPI tables (Win32 API + HKLM\HARDWARE\ACPI) & SMBIOS ==="

        if (-not ('Win32FirmwareTables' -as [type])) {
            $fwCode = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public static class Win32FirmwareTables {
    public const uint PROVIDER_ACPI = 0x41435049; // 'ACPI'
    public const uint PROVIDER_RSMB = 0x52534D42; // 'RSMB'

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern uint EnumSystemFirmwareTables(uint FirmwareTableProviderSignature, IntPtr pFirmwareTableEnumBuffer, uint BufferSize);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern uint GetSystemFirmwareTable(uint FirmwareTableProviderSignature, uint FirmwareTableID, IntPtr pFirmwareTableBuffer, uint BufferSize);

    public static uint[] EnumTables(uint provider) {
        uint needed = EnumSystemFirmwareTables(provider, IntPtr.Zero, 0);
        if (needed == 0) return new uint[0];
        IntPtr ptr = Marshal.AllocHGlobal((int)needed);
        try {
            uint written = EnumSystemFirmwareTables(provider, ptr, needed);
            int count = (int)(written / 4);
            uint[] ids = new uint[count];
            for (int i = 0; i < count; i++) {
                ids[i] = (uint)Marshal.ReadInt32(ptr, i * 4);
            }
            return ids;
        } finally {
            Marshal.FreeHGlobal(ptr);
        }
    }

    public static byte[] GetTable(uint provider, uint tableId) {
        uint needed = GetSystemFirmwareTable(provider, tableId, IntPtr.Zero, 0);
        if (needed == 0) return new byte[0];
        IntPtr ptr = Marshal.AllocHGlobal((int)needed);
        try {
            uint written = GetSystemFirmwareTable(provider, tableId, ptr, needed);
            byte[] data = new byte[written];
            Marshal.Copy(ptr, data, 0, (int)written);
            return data;
        } finally {
            Marshal.FreeHGlobal(ptr);
        }
    }
}
'@
            Add-Type -TypeDefinition $fwCode -Language CSharp
        }

        # Static ACPI tables via Win32 API
        $staticMeta = @()
        try {
            $ids = [Win32FirmwareTables]::EnumTables([Win32FirmwareTables]::PROVIDER_ACPI)
            $seenSig = @{}
            foreach ($id in $ids) {
                $sigBytes = [BitConverter]::GetBytes([uint32]$id)
                $sigStr = [System.Text.Encoding]::ASCII.GetString($sigBytes)
                $safeSig = Sanitize-Name $sigStr
                if ($seenSig.ContainsKey($safeSig)) {
                    $seenSig[$safeSig]++
                    $fileName = ('{0}_{1:D2}.bin' -f $safeSig, $seenSig[$safeSig])
                } else {
                    $seenSig[$safeSig] = 0
                    $fileName = "$safeSig.bin"
                }
                $bytes = [Win32FirmwareTables]::GetTable([Win32FirmwareTables]::PROVIDER_ACPI, $id)
                if ($bytes.Length -gt 0) {
                    $outPath = Join-Path $dirAcpiStatic $fileName
                    [System.IO.File]::WriteAllBytes($outPath, $bytes)
                    $trimChars = [char[]]@([char]0, [char]' ')
                    $oemId = if ($bytes.Length -ge 16) { ([System.Text.Encoding]::ASCII.GetString($bytes, 10, 6)).Trim($trimChars) } else { '' }
                    $oemTbl = if ($bytes.Length -ge 24) { ([System.Text.Encoding]::ASCII.GetString($bytes, 16, 8)).Trim($trimChars) } else { '' }
                    $staticMeta += [ordered]@{
                        file       = $fileName
                        signature  = $sigStr
                        oemId      = $oemId
                        oemTableId = $oemTbl
                        length     = $bytes.Length
                    }
                }
            }
            $staticMeta | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path (Join-Path $dirFwTables 'acpi') 'static-tables.json') -Encoding UTF8
            Write-Host "  Dumped $($staticMeta.Count) ACPI table(s) via GetSystemFirmwareTable."
        } catch {
            $errors.Add("ACPI GetSystemFirmwareTable: $_")
        }

        # All DSDT/SSDT/FADT tables from HKLM:\HARDWARE\ACPI
        $regAcpiMeta = @()
        try {
            $acpiRoot = 'HKLM:\HARDWARE\ACPI'
            if (Test-Path -LiteralPath $acpiRoot) {
                $idx = 0
                $allKeys = @(Get-ChildItem -LiteralPath $acpiRoot -Recurse -ErrorAction SilentlyContinue)
                foreach ($k in $allKeys) {
                    $props = Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue
                    if ($null -eq $props) { continue }
                    foreach ($p in $props.PSObject.Properties) {
                        if ($p.Name -like 'PS*') { continue }
                        if ($p.Value -is [byte[]] -and $p.Value.Length -ge 36) {
                            $b = [byte[]]$p.Value
                            $trimChars = [char[]]@([char]0, [char]' ')
                            $sig = ([System.Text.Encoding]::ASCII.GetString($b, 0, 4)).Trim($trimChars)
                            $oemId = ([System.Text.Encoding]::ASCII.GetString($b, 10, 6)).Trim($trimChars)
                            $oemTbl = ([System.Text.Encoding]::ASCII.GetString($b, 16, 8)).Trim($trimChars)
                            $ext = if ($sig -in @('DSDT', 'SSDT')) { '.aml' } else { '.bin' }
                            $tag = if ($oemTbl) { Sanitize-Name $oemTbl } elseif ($oemId) { Sanitize-Name $oemId } else { 'tbl' }
                            $fname = ('{0}_{1}_{2:D2}{3}' -f (Sanitize-Name $sig), $tag, $idx, $ext)
                            [System.IO.File]::WriteAllBytes((Join-Path $dirAcpiReg $fname), $b)
                            $relReg = $k.Name -replace '^HKEY_LOCAL_MACHINE\\HARDWARE\\ACPI\\', ''
                            $regAcpiMeta += [ordered]@{
                                file       = $fname
                                signature  = $sig
                                oemId      = $oemId
                                oemTableId = $oemTbl
                                length     = $b.Length
                                regPath    = $relReg
                            }
                            $idx++
                        }
                    }
                }
            }
            $regAcpiMeta | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path (Join-Path $dirFwTables 'acpi') 'registry-acpi-tables.json') -Encoding UTF8
            Write-Host "  Dumped $($regAcpiMeta.Count) ACPI table(s) from HKLM:\HARDWARE\ACPI (includes all SSDTs)."
        } catch {
            $errors.Add("ACPI Registry dump: $_")
        }

        # Raw SMBIOS
        try {
            $smbiosBytes = [Win32FirmwareTables]::GetTable([Win32FirmwareTables]::PROVIDER_RSMB, 0)
            if ($smbiosBytes.Length -gt 0) {
                [System.IO.File]::WriteAllBytes((Join-Path $dirSmbios 'SMBIOS.bin'), $smbiosBytes)
                Write-Host "  Dumped raw SMBIOS table ($($smbiosBytes.Length) bytes)."
            }
        } catch {
            $errors.Add("SMBIOS dump: $_")
        }
    }

    # =========================================================================
    # [5/6] Export Relevant Hardware & Service Registry Parameters
    # =========================================================================
    if (-not $SkipRegistryDump) {
        Write-Host "`n=== [5/6] Exporting relevant hardware Enum, Service, and ESRT registry keys ==="
        $regExportCount = 0

        # Export matching ACPI Enum keys (Device Parameters often hold calibration & FW paths)
        $enumAcpi = 'HKLM:\SYSTEM\CurrentControlSet\Enum\ACPI'
        if (Test-Path -LiteralPath $enumAcpi) {
            $enumOutDir = Join-Path $dirRegistry 'enum-acpi'
            Ensure-Dir $enumOutDir
            foreach ($sub in (Get-ChildItem -LiteralPath $enumAcpi -ErrorAction SilentlyContinue)) {
                if ($sub.PSChildName -match '^(NVDA|MSHW|MSFW|OVTI|SMO55|ACPI0015|PNP0C51)') {
                    $regNative = "HKLM\SYSTEM\CurrentControlSet\Enum\ACPI\$($sub.PSChildName)"
                    $outReg = Join-Path $enumOutDir ((Sanitize-Name $sub.PSChildName) + '.reg')
                    try {
                        & reg.exe export $regNative $outReg /y 2>&1 | Out-Null
                        if ($LASTEXITCODE -eq 0) { $regExportCount++ }
                    } catch {
                        $errors.Add("reg export ${regNative}: $_")
                    }
                }
            }
        }

        # Export SOUNDWIRE / SDCA Enum keys if present
        foreach ($busName in @('SOUNDWIRE', 'SDCA', 'UEFI')) {
            $busPath = "HKLM:\SYSTEM\CurrentControlSet\Enum\$busName"
            if (Test-Path -LiteralPath $busPath) {
                $outReg = Join-Path $dirRegistry ("enum-$($busName.ToLowerInvariant()).reg")
                try {
                    & reg.exe export "HKLM\SYSTEM\CurrentControlSet\Enum\$busName" $outReg /y 2>&1 | Out-Null
                    if ($LASTEXITCODE -eq 0) { $regExportCount++ }
                } catch {
                    $errors.Add("reg export Enum\${busName}: $_")
                }
            }
        }

        # Export FirmwareResources
        if (Test-Path -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\FirmwareResources') {
            $outReg = Join-Path $dirRegistry 'control-firmware-resources.reg'
            try {
                & reg.exe export 'HKLM\SYSTEM\CurrentControlSet\Control\FirmwareResources' $outReg /y 2>&1 | Out-Null
                if ($LASTEXITCODE -eq 0) { $regExportCount++ }
            } catch { }
        }

        # Export Services for matched devices
        $svcOutDir = Join-Path $dirRegistry 'services'
        Ensure-Dir $svcOutDir
        foreach ($svc in ($matchedServices | Sort-Object)) {
            $svcReg = "HKLM\SYSTEM\CurrentControlSet\Services\$svc"
            if (Test-Path -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Services\$svc") {
                $outReg = Join-Path $svcOutDir ((Sanitize-Name $svc) + '.reg')
                try {
                    & reg.exe export $svcReg $outReg /y 2>&1 | Out-Null
                    if ($LASTEXITCODE -eq 0) { $regExportCount++ }
                } catch { }
            }
        }

        Write-Host "  Exported $regExportCount registry hive file(s)."
    }

    # =========================================================================
    # [6/6] Build SHA-256 Manifest and SUMMARY.md
    # =========================================================================
    Write-Host "`n=== [6/6] Computing SHA-256 manifest and generating SUMMARY.md ==="

    $allOutFiles = @(Get-ChildItem -LiteralPath $OutDir -Recurse -File -ErrorAction SilentlyContinue | Where-Object {
        $_.FullName -ne $transcriptPath
    })
    $totalBytes = [int64]0

    foreach ($f in $allOutFiles) {
        $totalBytes += $f.Length
        $rel = $f.FullName.Substring($OutDir.Length).TrimStart('\')
        $sha = ''
        try {
            $sha = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        } catch {
            $sha = 'error'
        }
        $manifestEntries.Add([ordered]@{
            path   = $rel
            size   = $f.Length
            sha256 = $sha
        })
    }

    $manifestEntries | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $dirMeta 'manifest.json') -Encoding UTF8

    # Build SUMMARY.md
    $md = New-Object System.Collections.Generic.List[string]
    $md.Add('# Windows Blob Dump Summary - Surface Laptop Ultra (2115) + NVIDIA N1X')
    $md.Add('')
    $md.Add("- **Timestamp (UTC)**: $((Get-Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ssZ'))")
    $md.Add("- **Elevated (Admin)**: $isAdmin")
    if ($sysInfo.computer) {
        $md.Add("- **Hardware**: $($sysInfo.computer.Manufacturer) / $($sysInfo.computer.Model) (SKU: $($sysInfo.computer.SystemSKUNumber))")
    }
    if ($sysInfo.bios) {
        $md.Add("- **BIOS**: $($sysInfo.bios.SMBIOSBIOSVersion) ($($sysInfo.bios.ReleaseDate))")
    }
    if ($sysInfo.os) {
        $md.Add("- **Windows**: $($sysInfo.os.Caption) $($sysInfo.os.Version) (Build $($sysInfo.os.BuildNumber), $($sysInfo.os.OSArchitecture))")
    }
    $md.Add("- **Total Dumped**: $($allOutFiles.Count) files ($(Format-Bytes $totalBytes)) in $([math]::Round($swTotal.Elapsed.TotalSeconds, 1)) s")
    $md.Add("- **Non-Fatal Warnings/Errors**: $($errors.Count)")
    $md.Add('')
    $md.Add('## DriverStore Packages by Subsystem')
    $md.Add('')
    $md.Add('| Subsystem | Packages | Pure FW/ICC Blobs | Copied Size |')
    $md.Add('| --- | ---: | ---: | ---: |')

    $groupedPkgs = $pkgSummary | Group-Object -Property Subsystem | Sort-Object Name
    foreach ($g in $groupedPkgs) {
        $fwCnt = ($g.Group | Measure-Object -Property PureFwBlobs -Sum).Sum
        $szSum = ($g.Group | Measure-Object -Property CopiedBytes -Sum).Sum
        if ($null -eq $fwCnt) { $fwCnt = 0 }
        if ($null -eq $szSum) { $szSum = 0 }
        $md.Add("| ``$($g.Name)`` | $($g.Count) | $fwCnt | $(Format-Bytes $szSum) |")
    }

    $md.Add('')
    $md.Add('## Highlighted Pure Firmware & Calibration Blobs')
    $md.Add('')
    $md.Add('| Subsystem | File | Size | Package / Source |')
    $md.Add('| --- | --- | ---: | --- |')

    $pureFwList = @($copiedSubsysBlobs | Where-Object { $_.IsPureFw } | Sort-Object Subsystem, FileName)
    foreach ($b in $pureFwList) {
        $md.Add("| ``$($b.Subsystem)`` | ``$($b.FileName)`` | $(Format-Bytes $b.Size) | ``$($b.Package)`` |")
    }
    if ($pureFwList.Count -eq 0) {
        $md.Add('| *(none)* | - | 0 B | - |')
    }

    if ($errors.Count -gt 0) {
        $md.Add('')
        $md.Add('## Non-Fatal Errors / Warnings')
        $md.Add('')
        foreach ($e in $errors) {
            $md.Add("- $e")
        }
    }

    $md.Add('')
    $md.Add('## Accessing From Ubuntu Linux (Dual-Boot)')
    $md.Add('')
    $md.Add('Once booted back into Ubuntu, mount the Windows NTFS partition read-only to inspect these blobs:')
    $md.Add('')
    $md.Add('```bash')
    $md.Add('sudo mkdir -p /mnt/win')
    $md.Add('sudo mount -t ntfs3 -o ro /dev/nvme0n1p3 /mnt/win')
    $md.Add('ls -la /mnt/win/Users/*/github/n1x-windows-blobs/')
    $md.Add('```')

    $summaryPath = Join-Path $OutDir 'SUMMARY.md'
    $md | Set-Content -LiteralPath $summaryPath -Encoding UTF8

    if ($Zip) {
        $zipPath = "$OutDir.zip"
        Write-Host "Creating archive $zipPath ..."
        if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
        Compress-Archive -Path (Join-Path $OutDir '*') -DestinationPath $zipPath -CompressionLevel Fastest
        Write-Host "Archive created: $zipPath"
    }

    $swTotal.Stop()
    Write-Host ""
    Write-Host "========================================================================"
    Write-Host (" DUMP COMPLETE: {0} files ({1}) in {2:F1}s" -f $allOutFiles.Count, (Format-Bytes $totalBytes), $swTotal.Elapsed.TotalSeconds)
    Write-Host " Summary : $summaryPath"
    Write-Host " Blobs   : $dirBySubsys"
    Write-Host " Drivers : $dirDriverStore"
    Write-Host " ACPI    : $dirFwTables"
    if ($errors.Count -gt 0) {
        Write-Warning "Completed with $($errors.Count) non-fatal warning(s); see SUMMARY.md."
    }
    Write-Host "========================================================================"
} finally {
    try { Stop-Transcript | Out-Null } catch { }
}
