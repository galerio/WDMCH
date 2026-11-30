<#
.SYNOPSIS
    Direct-to-SSD WDMCH Provisioning Tool for Windows (via WSL2 raw disk mount).

.DESCRIPTION
    Prepares a SATA SSD connected to your Windows PC (e.g. via a USB-to-SATA
    adapter) so you can simply install it into a WD My Cloud Home and power on
    — NO WDMCH USB rescue stick required!

    Because Windows cannot natively create Linux ext4 filesystems or preserve
    POSIX rootfs ownership/permissions/symlinks, this script safely attaches the
    selected non-system physical disk to WSL2 (`wsl --mount --bare`), invokes
    `builder/flash-disk-direct.sh` inside WSL2, and detaches the disk cleanly
    on exit (even if an error occurs).

.EXAMPLE
    # List candidate external/non-system disks safely (read-only):
    .\builder\flash-disk-direct.ps1 -ListDisks

.EXAMPLE
    # Dry-run on PhysicalDrive2 (shows exact GPT & Over-Provisioning plan, writes NOTHING):
    .\builder\flash-disk-direct.ps1 -DiskNumber 2 -ConfigPath .\config\wdmch-install.conf -TreePath .\dist\usb-tree -VendorBlobsPath .\vendor-blobs -SshPubKey "$env:USERPROFILE\.ssh\id_ed25519.pub" -DryRun

.EXAMPLE
    # Flash PhysicalDrive2 directly (requires Administrator PowerShell + WSL2 distro):
    .\builder\flash-disk-direct.ps1 -DiskNumber 2 -ConfigPath .\config\wdmch-install.conf -TreePath .\dist\usb-tree -VendorBlobsPath .\vendor-blobs -SshPubKey "$env:USERPROFILE\.ssh\id_ed25519.pub"
#>
[CmdletBinding()]
param(
    [switch]$ListDisks,
    [int]$DiskNumber = -1,
    [string]$WslDistro = "",
    [string]$ConfigPath = ".\config\wdmch-install.conf",
    [string]$TreePath = ".\dist\usb-tree",
    [string]$VendorBlobsPath = "",
    [string]$SshPubKey = "",
    [switch]$DryRun,
    [switch]$Yes
)

$ErrorActionPreference = "Stop"

function Show-CandidateDisks {
    Write-Host "=== Candidate Non-System Disks ===" -ForegroundColor Cyan
    Get-Disk | Where-Object { -not $_.IsBoot -and -not $_.IsSystem } |
        Select-Object Number, FriendlyName, BusType, @{N='SizeGiB';E={[math]::Round($_.Size/1GB, 2)}}, PartitionStyle, OperationalStatus |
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
Write-Host "Target Disk : $physPath ($($disk.FriendlyName), $([math]::Round($disk.Size/1GB, 2)) GiB, Bus=$($disk.BusType))" -ForegroundColor Yellow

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
    $modeFlags = if ($DryRun) { "--dry-run" } else { "--yes" }

    $cmd = "sudo bash '$repoWsl/builder/flash-disk-direct.sh' --device '$wslDev' --config '$configWsl' --tree '$treeWsl' $blobsArg $keysArg $modeFlags"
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
