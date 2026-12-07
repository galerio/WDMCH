<#
.SYNOPSIS
    Prepare and verify a FAT32 WDMCH USB installer stick from Windows PowerShell.

.DESCRIPTION
    Copies the assembled WDMCH USB tree onto an already FAT32-formatted (MBR,
    Partition #1) removable USB drive. If dist\usb-tree does not exist locally,
    the prebuilt open-source kit is automatically downloaded and SHA-256
    verified from GitHub Releases (pass -NoAutoFetch to disable).

    Optionally injects locally extracted WD vendor firmware blobs and your SSH
    authorized_keys, verifies exact 4,194,304-byte rescue initrd size, and
    validates SHA256SUMS.

.EXAMPLE
    .\builder\prepare-usb.ps1 -DriveLetter E -ConfigPath .\config\wdmch-install.conf -SshPubKey "$env:USERPROFILE\.ssh\id_ed25519.pub"
    .\builder\prepare-usb.ps1 -DiskNumber 2 -Format -ConfigPath .\config\wdmch-install.conf -SshPubKey "$env:USERPROFILE\.ssh\id_ed25519.pub"
#>
[CmdletBinding()]
param(
    [ValidatePattern('^$|^[A-Za-z]$')]
    [string]$DriveLetter = "",

    [int]$DiskNumber = -1,
    [switch]$Format,
    [switch]$Yes,

    [string]$TreePath = ".\dist\usb-tree",
    [string]$KitTag = "",
    [string]$GitHubRepo = "galerio/WDMCH",
    [switch]$NoAutoFetch,

    [string]$VendorBlobsPath = "",
    [string]$ConfigPath = "",
    [string]$SshPubKey = ""
)

$ErrorActionPreference = "Stop"

function Ensure-WdmchKit([string]$TargetTree, [string]$Tag, [string]$Repo, [switch]$SkipFetch) {
    $uImage = Join-Path $TargetTree "sata.uImage"
    $sums   = Join-Path $TargetTree "SHA256SUMS"
    if ((Test-Path $uImage) -and (Test-Path $sums)) {
        return
    }
    $isDefault = ($TargetTree -eq ".\dist\usb-tree" -or $TargetTree -eq "dist\usb-tree" -or $TargetTree.EndsWith("\dist\usb-tree"))
    if ($SkipFetch -or -not $isDefault) {
        throw "Kit directory not found or incomplete: $TargetTree`nRun without -NoAutoFetch to auto-download from GitHub Releases, or extract wdmch-usb-kit-*.zip into $TargetTree."
    }

    Write-Host "[0/4] Local kit not found in $TargetTree — auto-downloading from GitHub Releases ($Repo)..." -ForegroundColor Cyan
    $apiUrl = if ($Tag -ne "") {
        "https://api.github.com/repos/$Repo/releases/tags/$Tag"
    } else {
        "https://api.github.com/repos/$Repo/releases?per_page=10"
    }
    try {
        $resp = Invoke-RestMethod -Uri $apiUrl -Headers @{ "Accept" = "application/vnd.github+json"; "User-Agent" = "WDMCH-Fetcher" }
    } catch {
        throw "Could not query GitHub Releases ($apiUrl): $($_.Exception.Message)`nCheck your Internet connection or download wdmch-usb-kit-*.zip manually into $TargetTree."
    }

    $releases = if ($resp -is [System.Array]) { $resp } else { @($resp) }
    $chosen = $null; $zipAsset = $null; $sumsAsset = $null
    foreach ($rel in $releases) {
        if ($rel.draft) { continue }
        $za = $rel.assets | Where-Object { $_.name -like "wdmch-usb-kit-*.zip" } | Select-Object -First 1
        if ($null -ne $za) {
            $chosen = $rel
            $zipAsset = $za
            $sumsAsset = $rel.assets | Where-Object { $_.name -eq "SHA256SUMS" } | Select-Object -First 1
            break
        }
    }
    if ($null -eq $zipAsset) {
        throw "No published WDMCH release with wdmch-usb-kit-*.zip found on $Repo.`nIf you are running before the first release, build the kit in WSL2/Linux with: make build-usb"
    }

    $tmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ("wdmch-kit-" + [System.Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null
    try {
        $zipPath = Join-Path $tmpDir $zipAsset.name
        Write-Host "      Downloading $($zipAsset.name) (release $($chosen.tag_name))..."
        Invoke-WebRequest -Uri $zipAsset.browser_download_url -OutFile $zipPath -UseBasicParsing

        if ($null -ne $sumsAsset) {
            $sumsPath = Join-Path $tmpDir "SHA256SUMS"
            Invoke-WebRequest -Uri $sumsAsset.browser_download_url -OutFile $sumsPath -UseBasicParsing
            $sumMatch = (Get-Content $sumsPath | Where-Object { $_ -match "^([0-9a-fA-F]{64})\s+\*?$([regex]::Escape($zipAsset.name))$" } | Select-Object -First 1)
            if ($null -eq $sumMatch -or -not ($sumMatch -match '^([0-9a-fA-F]{64})\s+')) {
                throw "Release SHA256SUMS does not contain an entry for $($zipAsset.name) (refusing unverified archive)."
            }
            $expectedZip = $Matches[1].ToLower()
            $actualZip = (Get-FileHash -Algorithm SHA256 -Path $zipPath).Hash.ToLower()
            if ($actualZip -ne $expectedZip) {
                throw "SHA-256 mismatch for $($zipAsset.name): expected $expectedZip, got $actualZip"
            }
            Write-Host "      Release archive SHA-256 verified OK."
        }

        $stageDir = Join-Path $tmpDir "extracted"
        Expand-Archive -Path $zipPath -DestinationPath $stageDir -Force
        $rescueImg = Get-Item (Join-Path $stageDir "rescue.root.sata.cpio.gz_pad.img") -ErrorAction Stop
        if ($rescueImg.Length -ne 4194304) {
            throw "Extracted rescue.root.sata.cpio.gz_pad.img is $($rescueImg.Length) bytes (expected exact 4194304)!"
        }
        foreach ($line in (Get-Content (Join-Path $stageDir "SHA256SUMS"))) {
            if ($line -match '^([0-9a-fA-F]{64})\s+(.+)$') {
                $exp = $Matches[1].ToLower()
                $fp  = Join-Path $stageDir ($Matches[2].Trim() -replace '/', '\')
                $act = (Get-FileHash -Algorithm SHA256 -Path $fp).Hash.ToLower()
                if ($act -ne $exp) { throw "Inner SHA-256 mismatch for $($Matches[2])" }
            }
        }

        $parentDir = Split-Path -Parent $TargetTree
        if (-not [string]::IsNullOrWhiteSpace($parentDir)) { New-Item -ItemType Directory -Force -Path $parentDir | Out-Null }
        if (Test-Path $TargetTree) { Remove-Item -Recurse -Force $TargetTree }
        Move-Item -Path $stageDir -Destination $TargetTree
        Write-Host "      Verified WDMCH kit ($($chosen.tag_name)) ready at $TargetTree" -ForegroundColor Green
    } finally {
        if (Test-Path $tmpDir) { Remove-Item -Recurse -Force $tmpDir -ErrorAction SilentlyContinue }
    }
}

if ([string]::IsNullOrWhiteSpace($DriveLetter) -and (-not $Format -or $DiskNumber -lt 0)) {
    throw "Specify either -DriveLetter <X> (existing MBR+FAT32 USB drive) OR -DiskNumber <N> -Format (to format a USB drive as MBR+FAT32)."
}

if ($Format -and $DiskNumber -ge 0) {
    $isAdmin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) {
        throw "Formatting a USB disk (-Format) requires an elevated (Administrator) PowerShell prompt."
    }

    $targetDisk = Get-Disk -Number $DiskNumber -ErrorAction Stop
    if ($targetDisk.IsBoot -or $targetDisk.IsSystem) {
        throw "SAFETY GUARD: Disk $DiskNumber ($($targetDisk.FriendlyName)) is a Windows Boot/System disk. REFUSING to format!"
    }
    if ($targetDisk.BusType -ne 'USB') {
        throw "SAFETY GUARD: Disk $DiskNumber ($($targetDisk.FriendlyName)) has BusType='$($targetDisk.BusType)' (only USB drives can be formatted by prepare-usb.ps1)."
    }
    if ($targetDisk.Size -le 0) {
        throw "SAFETY GUARD: Disk $DiskNumber reports Size=0 (no media inserted)."
    }
    $sysLetter = $env:SystemDrive.Substring(0, 1).ToUpperInvariant()
    $existingParts = Get-Partition -DiskNumber $DiskNumber -ErrorAction SilentlyContinue
    foreach ($ep in $existingParts) {
        if ($ep.DriveLetter -and ("$($ep.DriveLetter)".ToUpperInvariant() -eq $sysLetter)) {
            throw "SAFETY GUARD: Disk $DiskNumber hosts Windows system drive ${sysLetter}:. REFUSING to format!"
        }
    }

    if (-not $Yes) {
        Write-Host "WARNING: ALL DATA ON USB DISK $DiskNumber ($($targetDisk.FriendlyName)) WILL BE DESTROYED (MBR + FAT32)!" -ForegroundColor Red
        $ans = Read-Host "Type YES to format Disk $DiskNumber as MBR + FAT32"
        if ($ans -ne "YES") {
            throw "Aborted by user."
        }
    }

    Write-Host "[0/4] Formatting USB Disk $DiskNumber ($($targetDisk.FriendlyName)) as MBR + FAT32 (WDMCH_USB)..." -ForegroundColor Cyan
    Clear-Disk -Number $DiskNumber -RemoveData -RemoveOEM -Confirm:$false
    Initialize-Disk -Number $DiskNumber -PartitionStyle MBR
    # Windows Format-Volume FAT32 limit is 32 GiB; cap partition to 30 GiB on larger sticks
    # (also optimal for Monarch 2015 U-Boot compatibility).
    if ($targetDisk.Size -gt 34359738368) {
        Write-Host "      USB drive > 32 GiB: creating a 30 GiB FAT32 primary partition for U-Boot compatibility." -ForegroundColor Yellow
        $newPart = New-Partition -DiskNumber $DiskNumber -Size 32212254720 -AssignDriveLetter -IsActive
    } else {
        $newPart = New-Partition -DiskNumber $DiskNumber -UseMaximumSize -AssignDriveLetter -IsActive
    }
    Start-Sleep -Seconds 2
    Format-Volume -Partition $newPart -FileSystem FAT32 -NewFileSystemLabel "WDMCH_USB" -Confirm:$false | Out-Null
    $newPart = Get-Partition -DiskNumber $DiskNumber -PartitionNumber $newPart.PartitionNumber
    if (-not $newPart.DriveLetter) {
        throw "Formatted USB partition did not receive a Windows drive letter."
    }
    $DriveLetter = "$($newPart.DriveLetter)"
    Write-Host "      Formatted and mounted as ${DriveLetter}:\" -ForegroundColor Green
}

$DriveRoot = "${DriveLetter}:\"

if (-not (Test-Path $DriveRoot)) {
    throw "Drive $DriveRoot does not exist."
}

$vol = Get-Volume -DriveLetter $DriveLetter
if ($vol.DriveType -ne 'Removable') {
    $partCheck = Get-Partition -DriveLetter $DriveLetter -ErrorAction SilentlyContinue
    $diskCheck = if ($null -ne $partCheck) { Get-Disk -Number $partCheck.DiskNumber -ErrorAction SilentlyContinue } else { $null }
    if ($null -eq $diskCheck -or $diskCheck.BusType -ne 'USB' -or $diskCheck.IsBoot -or $diskCheck.IsSystem) {
        throw "SAFETY GUARD: Drive $DriveRoot is '$($vol.DriveType)' (not a non-system USB drive). Refusing to write!"
    }
}
if ($vol.FileSystem -ne 'FAT32') {
    throw "Drive $DriveRoot is formatted as '$($vol.FileSystem)'. Monarch U-Boot requires FAT32 (MBR, single primary partition #1)."
}
$part = Get-Partition -DriveLetter $DriveLetter -ErrorAction SilentlyContinue
if ($null -ne $part) {
    $usbDisk = Get-Disk -Number $part.DiskNumber -ErrorAction SilentlyContinue
    if ($null -ne $usbDisk -and ($usbDisk.IsBoot -or $usbDisk.IsSystem)) {
        throw "SAFETY GUARD: Drive $DriveRoot resides on a Windows Boot/System disk. Refusing to write!"
    }
    if ($null -ne $usbDisk -and $usbDisk.PartitionStyle -ne 'MBR') {
        throw "USB stick $DriveRoot uses '$($usbDisk.PartitionStyle)' partition style! Monarch U-Boot requires an MBR (msdos) partition table (NOT GPT or partitionless superfloppy). Convert to MBR + FAT32 first."
    }
    if ($part.PartitionNumber -ne 1) {
        throw "USB stick $DriveRoot is Partition #$($part.PartitionNumber), not Partition #1! Monarch U-Boot loads rescue files from MBR Partition #1."
    }
}
Ensure-WdmchKit -TargetTree $TreePath -Tag $KitTag -Repo $GitHubRepo -SkipFetch:$NoAutoFetch
if (-not (Test-Path $TreePath)) {
    throw "TreePath not found: $TreePath"
}

if (Test-Path (Join-Path $DriveRoot "boot")) {
    throw "Target $DriveRoot already contains a forbidden boot\ directory — remove it or pass -Format!"
}

Write-Host "[1/4] Copying USB installer tree to $DriveRoot ..."
Copy-Item -Path (Join-Path $TreePath "*") -Destination $DriveRoot -Recurse -Force

if ($VendorBlobsPath -ne "") {
    Write-Host "[2/4] Copying local vendor firmware blobs from $VendorBlobsPath ..."
    $destBlobs = Join-Path $DriveRoot "payload\vendor-blobs"
    New-Item -ItemType Directory -Force -Path $destBlobs | Out-Null
    $required = @("fwtable1.bin","7.img","9.img","10.img","11.img","12.img","13.img","14.img","15.img","16.img","17.img","18.img")
    foreach ($f in $required) {
        $src = Join-Path $VendorBlobsPath $f
        if (-not (Test-Path $src)) {
            throw "Missing required vendor blob: $src"
        }
        Copy-Item -Path $src -Destination (Join-Path $destBlobs $f) -Force
    }
} else {
    Write-Host "[2/4] Skipping extra vendor-blobs copy (using whatever is already in TreePath)."
}

if ($ConfigPath -ne "") {
    Copy-Item -Path $ConfigPath -Destination (Join-Path $DriveRoot "wdmch-install.conf") -Force
}
if ($SshPubKey -ne "") {
    $keyContent = (Get-Content -Raw -Path $SshPubKey) -replace "`r`n", "`n"
    [System.IO.File]::WriteAllText((Join-Path $DriveRoot "authorized_keys"), $keyContent, (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "      Installed SSH public key -> ${DriveRoot}authorized_keys"
}

Write-Host "[3/4] Checking U-Boot root layout and exact 4 MiB rescue initrd contract ..."
if (Test-Path (Join-Path $DriveRoot "boot")) {
    throw "Forbidden boot\ directory found on stick root!"
}
$rescueFile = Get-Item (Join-Path $DriveRoot "rescue.root.sata.cpio.gz_pad.img")
if ($rescueFile.Length -ne 4194304) {
    throw "rescue.root.sata.cpio.gz_pad.img is $($rescueFile.Length) bytes (must be exact 4194304)!"
}

Write-Host "[4/4] Verifying SHA256SUMS on $DriveRoot ..."
$sumLines = Get-Content (Join-Path $DriveRoot "SHA256SUMS")
foreach ($line in $sumLines) {
    if ($line -match '^([0-9a-fA-F]{64})\s+(.+)$') {
        $expected = $Matches[1].ToLower()
        $relPath  = $Matches[2].Trim() -replace '/', '\'
        $fullPath = Join-Path $DriveRoot $relPath
        if (-not (Test-Path $fullPath)) {
            throw "Missing file listed in SHA256SUMS: $relPath"
        }
        $actual = (Get-FileHash -Algorithm SHA256 -Path $fullPath).Hash.ToLower()
        if ($actual -ne $expected) {
            throw "SHA-256 MISMATCH for $relPath`n  expected: $expected`n  actual:   $actual"
        }
        Write-Host "  OK  $relPath"
    }
}

Write-Host ""
Write-Host "USB stick $DriveRoot is verified and ready! Safely eject before plugging into the WDMCH." -ForegroundColor Green
