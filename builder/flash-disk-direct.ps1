<#
.SYNOPSIS
    Direct-to-Disk WDMCH Provisioning Tool for Windows (via WSL2 raw disk mount).

.DESCRIPTION
    Prepares a SATA SSD or mechanical NAS HDD connected to your Windows PC (via
    a USB-to-SATA adapter/12V dock or internal SATA port) so you can simply
    install it into a WD My Cloud Home and power on — NO WDMCH USB rescue stick
    required!

    Automatically passes Windows Get-PhysicalDisk MediaType (SSD vs HDD) as a
    hint into WSL2 so Over-Provisioning, blkdiscard, and fstrim adapt properly
    even behind Hyper-V virtual SCSI passthrough.

    Because Windows cannot natively create Linux ext4 filesystems or preserve
    POSIX rootfs ownership/permissions/symlinks, this script safely attaches the
    selected non-system physical disk to WSL2 (`wsl --mount --bare`), invokes
    `builder/flash-disk-direct.sh` inside WSL2, and detaches the disk cleanly
    on exit (even if an error occurs).

.EXAMPLE
    # List candidate external/non-system disks safely (read-only, includes SSD/HDD MediaType):
    .\builder\flash-disk-direct.ps1 -ListDisks

.EXAMPLE
    # Dry-run on PhysicalDrive2 (shows exact GPT & Over-Provisioning plan, writes NOTHING):
    .\builder\flash-disk-direct.ps1 -DiskNumber 2 -ConfigPath .\config\wdmch-install.conf -TreePath .\dist\usb-tree -SshPubKey "$env:USERPROFILE\.ssh\id_ed25519.pub" -DryRun

.EXAMPLE
    # Flash a 4 TB mechanical NAS HDD directly (explicit -DiskType hdd optional if MediaType=HDD):
    .\builder\flash-disk-direct.ps1 -DiskNumber 2 -DiskType hdd -ConfigPath .\config\wdmch-install.conf -TreePath .\dist\usb-tree -SshPubKey "$env:USERPROFILE\.ssh\id_ed25519.pub"
#>
[CmdletBinding()]
param(
    [switch]$ListDisks,
    [int]$DiskNumber = -1,
    [ValidateSet('', 'auto', 'ssd', 'hdd')]
    [string]$DiskType = "",
    [string]$WslDistro = "",
    [string]$ConfigPath = ".\config\wdmch-install.conf",
    [string]$TreePath = ".\dist\usb-tree",
    [string]$VendorBlobsPath = "",
    [string]$SshPubKey = "",
    [switch]$DryRun,
    [switch]$Yes
)

$ErrorActionPreference = "Stop"

function Get-DiskMediaType([int]$Num) {
    try {
        $pd = Get-PhysicalDisk -ErrorAction Stop | Where-Object { $_.DeviceId -eq "$Num" } | Select-Object -First 1
        if ($null -ne $pd -and -not [string]::IsNullOrWhiteSpace($pd.MediaType)) {
            return "$($pd.MediaType)"
        }
    } catch {
        # Storage WMI may be restricted on some non-elevated sessions
    }
    return "Unspecified"
}

function Show-CandidateDisks {
    Write-Host "=== Candidate Non-System Disks ===" -ForegroundColor Cyan
    Get-Disk | Where-Object { -not $_.IsBoot -and -not $_.IsSystem } |
        Select-Object Number, FriendlyName, @{N='MediaType';E={Get-DiskMediaType $_.Number}}, BusType, LogicalSectorSize, @{N='SizeGiB';E={[math]::Round($_.Size/1GB, 2)}}, PartitionStyle, OperationalStatus |
        Format-Table -AutoSize
}

if ($ListDisks) {
    Show-CandidateDisks
    exit 0
}

# Verify Administrator privileges (required by wsl --mount)
$isAdmin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    throw "This tool requires an elevated (Administrator) PowerShell prompt for WSL2 raw disk passthrough."
}

# Verify WSL2 is available with at least one installed Linux distribution
$wslCheck = & wsl.exe -l -q 2>&1
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace(($wslCheck -join ""))) {
    throw "No WSL2 Linux distribution detected. Install one first with:`n  wsl --install -d Debian`nThen re-run this script."
}

if ($DiskNumber -lt 0) {
    Show-CandidateDisks
    throw "Specify -DiskNumber <N> from the candidate non-system disks above."
}

$disk = Get-Disk -Number $DiskNumber -ErrorAction Stop
if ($disk.IsBoot -or $disk.IsSystem) {
    throw "SAFETY GUARD: Disk $DiskNumber ($($disk.FriendlyName)) is a Windows Boot/System disk. REFUSING to touch it!"
}
if ($disk.LogicalSectorSize -gt 0 -and $disk.LogicalSectorSize -ne 512) {
    throw "SAFETY GUARD: Disk $DiskNumber reports LogicalSectorSize=$($disk.LogicalSectorSize) bytes (native 4Kn is unsupported by Monarch U-Boot; use a 512n or 512e drive)."
}
$mediaType = Get-DiskMediaType $DiskNumber

$RepoRootWin = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$ConfigWin   = (Resolve-Path $ConfigPath).Path
$TreeWin     = (Resolve-Path $TreePath).Path
$BlobsWin    = if ($VendorBlobsPath -ne "") { (Resolve-Path $VendorBlobsPath).Path } else { "" }
$KeysWin     = if ($SshPubKey -ne "") { (Resolve-Path $SshPubKey).Path } else { "" }

function Convert-ToWslPath([string]$WinPath) {
    $wslArgs = @()
    if ($WslDistro -ne "") { $wslArgs += @("-d", $WslDistro) }
    $wslArgs += @("--", "wslpath", "-a", "-u", $WinPath)
    $res = (& wsl.exe @wslArgs).Trim()
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($res)) {
        throw "Failed to translate Windows path '$WinPath' into WSL path."
    }
    return $res
}

$physPath = "\\.\PhysicalDrive$DiskNumber"
Write-Host ""
Write-Host "Target Disk : $physPath ($($disk.FriendlyName), MediaType=$mediaType, $([math]::Round($disk.Size/1GB, 2)) GiB, Bus=$($disk.BusType), Sector=$($disk.LogicalSectorSize)B)" -ForegroundColor Yellow

if (-not $DryRun -and -not $Yes) {
    Write-Host "WARNING: ALL DATA ON DISK $DiskNumber WILL BE PERMANENTLY DESTROYED!" -ForegroundColor Red
    $confirm = Read-Host "Type YES to attach $physPath to WSL2 and flash WDMCH Linux"
    if ($confirm -ne "YES") {
        Write-Host "Aborted by user."
        exit 1
    }
}

$wslPrefix = @()
if ($WslDistro -ne "") { $wslPrefix += @("-d", $WslDistro) }

# Snapshot existing block devices inside WSL2 before attaching the disk
$beforeDevs = (& wsl.exe @wslPrefix -- sh -c "lsblk -dn -o NAME") | Where-Object { $_ -ne "" }

Write-Host "[1/3] Attaching $physPath to WSL2 (bare mode)..."
& wsl.exe --mount $physPath --bare
if ($LASTEXITCODE -ne 0) {
    throw "wsl --mount $physPath --bare failed."
}

try {
    Start-Sleep -Seconds 2
    $afterDevs = (& wsl.exe @wslPrefix -- sh -c "lsblk -dn -o NAME") | Where-Object { $_ -ne "" }
    $newDevs = $afterDevs | Where-Object { $beforeDevs -notcontains $_ }

    if ($newDevs.Count -ne 1) {
        throw "Expected exactly 1 newly attached disk in WSL2, found: $($newDevs -join ', '). Aborting safely."
    }
    $wslDev = "/dev/$($newDevs[0].Trim())"
    Write-Host "[2/3] Attached as $wslDev inside WSL2. Running flash-disk-direct.sh..."

    $repoWsl   = Convert-ToWslPath $RepoRootWin
    $configWsl = Convert-ToWslPath $ConfigWin
    $treeWsl   = Convert-ToWslPath $TreeWin
    $blobsArg  = ""
    if ($BlobsWin -ne "") {
        $blobsWsl = Convert-ToWslPath $BlobsWin
        $blobsArg = "--vendor-blobs '$blobsWsl'"
    }
    $keysArg   = ""
    if ($KeysWin -ne "") {
        $keysWsl = Convert-ToWslPath $KeysWin
        $keysArg = "--ssh-keys '$keysWsl'"
    }
    $diskTypeArg = ""
    if ($DiskType -ne "") {
        $diskTypeArg = "--disk-type '$DiskType'"
    } elseif ($mediaType -eq "SSD") {
        $diskTypeArg = "--disk-type-hint ssd"
    } elseif ($mediaType -eq "HDD") {
        $diskTypeArg = "--disk-type-hint hdd"
    }
    $modeFlags = if ($DryRun) { "--dry-run" } else { "--yes" }

    $cmd = "sudo bash '$repoWsl/builder/flash-disk-direct.sh' --device '$wslDev' --config '$configWsl' --tree '$treeWsl' $diskTypeArg $blobsArg $keysArg $modeFlags"
    & wsl.exe @wslPrefix -- bash -c $cmd
    if ($LASTEXITCODE -ne 0) {
        throw "flash-disk-direct.sh exited with status $LASTEXITCODE"
    }
}
finally {
    Write-Host "[3/3] Detaching $physPath from WSL2..."
    & wsl.exe --unmount $physPath | Out-Null
}

Write-Host ""
if ($DryRun) {
    Write-Host "Dry-run completed cleanly. Nothing was written to Disk $DiskNumber." -ForegroundColor Green
} else {
    Write-Host "Disk $DiskNumber is flashed and ready! Safely disconnect it, install it in your WDMCH, and power on." -ForegroundColor Green
}
