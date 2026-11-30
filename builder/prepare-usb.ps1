<#
.SYNOPSIS
    Prepare and verify a FAT32 WDMCH USB installer stick from Windows PowerShell.

.DESCRIPTION
    Copies the assembled WDMCH USB tree onto an already FAT32-formatted removable
    USB drive, optionally injects locally extracted WD vendor firmware blobs and
    your SSH authorized_keys, verifies exact 4,194,304-byte rescue initrd size,
    and validates SHA256SUMS.

.EXAMPLE
    .\builder\prepare-usb.ps1 -DriveLetter E -TreePath .\dist\usb-tree -VendorBlobsPath .\vendor-blobs -SshPubKey "$env:USERPROFILE\.ssh\id_ed25519.pub"
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^[A-Za-z]$')]
    [string]$DriveLetter,

    [Parameter(Mandatory = $true)]
    [string]$TreePath,

    [string]$VendorBlobsPath = "",
    [string]$ConfigPath = "",
    [string]$SshPubKey = ""
)

$ErrorActionPreference = "Stop"
$DriveRoot = "${DriveLetter}:\"

if (-not (Test-Path $DriveRoot)) {
    throw "Drive $DriveRoot does not exist."
}

$vol = Get-Volume -DriveLetter $DriveLetter
if ($vol.DriveType -ne 'Removable') {
    throw "SAFETY GUARD: Drive $DriveRoot is '$($vol.DriveType)', not a Removable USB drive. Refusing to write!"
}
if ($vol.FileSystem -ne 'FAT32') {
    throw "Drive $DriveRoot is formatted as '$($vol.FileSystem)'. Monarch U-Boot requires FAT32 (MBR, single primary partition #1)."
}
$part = Get-Partition -DriveLetter $DriveLetter -ErrorAction SilentlyContinue
if ($null -ne $part) {
    $usbDisk = Get-Disk -Number $part.DiskNumber -ErrorAction SilentlyContinue
    if ($null -ne $usbDisk -and $usbDisk.PartitionStyle -ne 'MBR') {
        throw "USB stick $DriveRoot uses '$($usbDisk.PartitionStyle)' partition style! Monarch U-Boot requires an MBR (msdos) partition table (NOT GPT or partitionless superfloppy). Convert to MBR + FAT32 first."
    }
    if ($part.PartitionNumber -ne 1) {
        throw "USB stick $DriveRoot is Partition #$($part.PartitionNumber), not Partition #1! Monarch U-Boot loads rescue files from MBR Partition #1."
    }
}
if (-not (Test-Path $TreePath)) {
    throw "TreePath not found: $TreePath"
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
    Copy-Item -Path $SshPubKey -Destination (Join-Path $DriveRoot "authorized_keys") -Force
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
