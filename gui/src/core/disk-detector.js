'use strict';

const { execFile } = require('node:child_process');
const { promisify } = require('node:util');
const execFileAsync = promisify(execFile);

const GIB_BYTES = 1024 ** 3;
const MIN_DIRECT_BYTES = 8 * GIB_BYTES;
const MIN_USB_BYTES = 1 * GIB_BYTES;
const FAT32_WIN_LIMIT_BYTES = 32 * GIB_BYTES;

const CRITICAL_LINUX_MOUNTPOINTS = new Set([
  '/',
  '/boot',
  '/boot/efi',
  '/home',
  '/var',
  '/usr',
  '/opt',
  '/nix',
]);

function normalizeBus(rawBus) {
  const s = String(rawBus || '').trim().toUpperCase();
  if (!s) return 'UNKNOWN';
  if (s === 'ATA' || s === 'SATA' || s === 'AHCI') return 'SATA';
  if (s === 'USB') return 'USB';
  if (s === 'NVME') return 'NVME';
  if (s === 'RAID') return 'RAID';
  if (s === 'SAS') return 'SAS';
  return s;
}

function classifyDiskCompatibility({ disk, mode }) {
  const isSystemDisk = Boolean(disk.isSystemDisk);
  const sizeBytes = Number(disk.sizeBytes || 0);
  const logSec = Number(disk.logicalSectorSize || 512);
  const bus = normalizeBus(disk.busType);

  let incompatible4Kn = false;
  let tooSmall = false;
  let excludedReason = null;
  let selectable = true;

  if (sizeBytes <= 0 || disk.noMedia) {
    selectable = false;
    excludedReason = 'no_media';
  } else if (isSystemDisk) {
    selectable = false;
    excludedReason = 'system_disk';
  } else if (mode === 'usb') {
    if (bus !== 'USB') {
      selectable = false;
      excludedReason = 'not_usb';
    } else if (sizeBytes < MIN_USB_BYTES) {
      selectable = false;
      tooSmall = true;
      excludedReason = 'too_small_usb';
    }
  } else {
    // direct mode
    if (bus !== 'USB' && bus !== 'SATA') {
      selectable = false;
      excludedReason = 'unsupported_bus';
    } else if (logSec > 0 && logSec !== 512) {
      selectable = false;
      incompatible4Kn = true;
      excludedReason = 'incompatible_4kn';
    } else if (sizeBytes < MIN_DIRECT_BYTES) {
      selectable = false;
      tooSmall = true;
      excludedReason = 'too_small_direct';
    }
  }

  return {
    ...disk,
    busType: bus,
    isSystemDisk,
    incompatible4Kn,
    tooSmall,
    excludedReason,
    selectable,
  };
}

function parseWindowsProbeOutput(rawJson, mode = 'direct') {
  const payload = typeof rawJson === 'string' ? JSON.parse(rawJson) : rawJson;
  const sysLetter = String(payload?.systemDriveLetter || 'C').replace(':', '').trim().toUpperCase();
  const pagefileLetters = new Set(
    (payload?.pagefileLetters || []).map((x) => String(x || '').replace(':', '').trim().toUpperCase()).filter(Boolean)
  );
  const disks = Array.isArray(payload?.disks) ? payload.disks : payload?.disks ? [payload.disks] : [];
  const physList = Array.isArray(payload?.physicalDisks)
    ? payload.physicalDisks
    : payload?.physicalDisks
      ? [payload.physicalDisks]
      : [];
  const partsList = Array.isArray(payload?.partitions)
    ? payload.partitions
    : payload?.partitions
      ? [payload.partitions]
      : [];
  const volsList = Array.isArray(payload?.volumes)
    ? payload.volumes
    : payload?.volumes
      ? [payload.volumes]
      : [];

  const physById = new Map();
  for (const pd of physList) {
    physById.set(String(pd.DeviceId), pd);
  }

  const volByLetter = new Map();
  for (const v of volsList) {
    if (v.DriveLetter) {
      volByLetter.set(String(v.DriveLetter).toUpperCase(), v);
    }
  }

  const partsByDisk = new Map();
  for (const p of partsList) {
    const num = Number(p.DiskNumber);
    if (!partsByDisk.has(num)) partsByDisk.set(num, []);
    partsByDisk.get(num).push(p);
  }

  const result = [];
  for (const d of disks) {
    const num = Number(d.Number);
    const sizeBytes = Number(d.Size || 0);
    const opStatus = String(d.OperationalStatus || '');
    if (sizeBytes <= 0 || opStatus === 'No Media' || d.IsOffline === true) {
      continue;
    }

    const diskParts = partsByDisk.get(num) || [];
    let hostsSystemDrive = false;
    let hostsPagefile = false;
    let hostsEfiSystem = false;
    const driveLetters = [];

    for (const p of diskParts) {
      const letter = p.DriveLetter ? String(p.DriveLetter).toUpperCase() : '';
      if (letter) {
        driveLetters.push(letter);
        if (letter === sysLetter) hostsSystemDrive = true;
        if (pagefileLetters.has(letter)) hostsPagefile = true;
      }
      const gptType = String(p.GptType || '').toLowerCase();
      if (gptType === '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}' && (d.IsBoot || d.IsSystem)) {
        hostsEfiSystem = true;
      }
    }

    const isSystemDisk = Boolean(d.IsBoot || d.IsSystem || hostsSystemDrive || hostsPagefile || hostsEfiSystem);
    const pd = physById.get(String(num));
    const rawMedia = String(pd?.MediaType || 'Unspecified');
    const detectedMediaType = rawMedia === 'SSD' ? 'ssd' : rawMedia === 'HDD' ? 'hdd' : 'unknown';

    const bus = normalizeBus(d.BusType);
    const part1 = diskParts.find((p) => Number(p.PartitionNumber) === 1);
    const part1Letter = part1?.DriveLetter ? String(part1.DriveLetter).toUpperCase() : '';
    const part1Vol = part1Letter ? volByLetter.get(part1Letter) : null;

    let usbState = null;
    let primaryDriveLetter = part1Letter || driveLetters[0] || '';
    if (bus === 'USB') {
      const isMbr = String(d.PartitionStyle || '').toUpperCase() === 'MBR';
      const isFat32 = String(part1Vol?.FileSystem || '').toUpperCase() === 'FAT32';
      const isRemovable =
        part1Vol?.DriveType === 'Removable' ||
        part1Vol?.DriveType === 2 ||
        d.IsRemovable === true;
      usbState = {
        readyFat32Mbr: Boolean(isMbr && part1 && isFat32 && part1Letter),
        partitionStyle: String(d.PartitionStyle || 'RAW'),
        fileSystem: String(part1Vol?.FileSystem || 'NONE'),
        driveLetter: primaryDriveLetter,
        isRemovable: Boolean(isRemovable),
        oversizedFat32Note: sizeBytes > FAT32_WIN_LIMIT_BYTES,
      };
    }

    const item = classifyDiskCompatibility({
      disk: {
        id: `win-disk-${num}`,
        diskNumber: num,
        devicePath: `\\\\.\\PhysicalDrive${num}`,
        model: String(d.FriendlyName || `Disk ${num}`).trim(),
        serial: String(d.SerialNumber || '').trim(),
        sizeBytes,
        sizeGiB: Number((sizeBytes / GIB_BYTES).toFixed(2)),
        busType: bus,
        detectedMediaType,
        detectedMediaSource: detectedMediaType !== 'unknown' ? `Windows MediaType=${rawMedia}` : 'Unspecified',
        logicalSectorSize: Number(d.LogicalSectorSize || 512),
        physicalSectorSize: Number(d.PhysicalSectorSize || d.LogicalSectorSize || 512),
        partitionStyle: String(d.PartitionStyle || 'RAW'),
        isSystemDisk,
        isInternalSata: bus === 'SATA' && !isSystemDisk,
        driveLetters,
        primaryDriveLetter,
        usbState,
        platform: 'win32',
      },
      mode,
    });
    result.push(item);
  }

  return result;
}

function collectLinuxChildren(node, outMountpoints, outPartitions) {
  if (!node) return;
  const mps = Array.isArray(node.mountpoints)
    ? node.mountpoints
    : node.mountpoint
      ? [node.mountpoint]
      : [];
  for (const mp of mps) {
    if (mp) outMountpoints.push(String(mp));
  }
  if (node.type === 'part') {
    outPartitions.push(node);
  }
  if (Array.isArray(node.children)) {
    for (const child of node.children) {
      collectLinuxChildren(child, outMountpoints, outPartitions);
    }
  }
}

function parseLinuxProbeOutput(rawLsblkJson, mode = 'direct', rawFindmntJson = null) {
  const lsblk = typeof rawLsblkJson === 'string' ? JSON.parse(rawLsblkJson) : rawLsblkJson;
  const devices = Array.isArray(lsblk?.blockdevices) ? lsblk.blockdevices : [];

  const criticalSources = new Set();
  if (rawFindmntJson) {
    const fm = typeof rawFindmntJson === 'string' ? JSON.parse(rawFindmntJson) : rawFindmntJson;
    for (const fsEntry of fm?.filesystems || []) {
      if (CRITICAL_LINUX_MOUNTPOINTS.has(fsEntry.target) && fsEntry.source) {
        criticalSources.add(String(fsEntry.source).replace(/\[.*\]$/, ''));
      }
    }
  }

  const result = [];
  for (const dev of devices) {
    if (dev.type !== 'disk') continue;
    const name = String(dev.name || '');
    if (name.startsWith('loop') || name.startsWith('zram') || name.startsWith('sr') || name.startsWith('ram')) {
      continue;
    }
    const sizeBytes = Number(dev.size || 0);
    if (sizeBytes <= 0) continue;

    const mountpoints = [];
    const partitions = [];
    collectLinuxChildren(dev, mountpoints, partitions);

    let isSystemDisk = mountpoints.some((mp) => CRITICAL_LINUX_MOUNTPOINTS.has(mp));
    if (!isSystemDisk && criticalSources.size > 0) {
      const allPaths = new Set([dev.path || `/dev/${name}`]);
      const collectPaths = (n) => {
        if (!n) return;
        if (n.path) allPaths.add(n.path);
        if (n.name) allPaths.add(`/dev/${n.name}`);
        for (const c of n.children || []) collectPaths(c);
      };
      collectPaths(dev);
      for (const src of criticalSources) {
        if (allPaths.has(src)) {
          isSystemDisk = true;
          break;
        }
      }
    }

    const bus = normalizeBus(dev.tran);
    const isRemovable = dev.rm === true || dev.rm === 1 || dev.rm === '1';
    const rota = dev.rota === true || dev.rota === 1 || dev.rota === '1' ? 1 : dev.rota === false || dev.rota === 0 || dev.rota === '0' ? 0 : null;
    const detectedMediaType = rota === 0 ? 'ssd' : rota === 1 ? 'hdd' : 'unknown';
    const part1 =
      partitions.find((p) => /(?:[^0-9]|p)1$/.test(String(p.name || p.path || ''))) ||
      partitions[0] ||
      null;
    const part1Mps = part1
      ? (Array.isArray(part1.mountpoints) ? part1.mountpoints : part1.mountpoint ? [part1.mountpoint] : []).filter(Boolean)
      : [];

    let usbState = null;
    if (bus === 'USB') {
      const isMbr = String(dev.pttype || '').toLowerCase() === 'dos';
      const isFat32 = String(part1?.fstype || '').toLowerCase() === 'vfat';
      usbState = {
        readyFat32Mbr: Boolean(isMbr && part1 && isFat32 && part1Mps.length > 0),
        partitionStyle: String(dev.pttype || 'raw').toUpperCase(),
        fileSystem: String(part1?.fstype || 'none').toUpperCase(),
        mountPoint: part1Mps[0] || '',
        isRemovable,
        oversizedFat32Note: false,
      };
    }

    const item = classifyDiskCompatibility({
      disk: {
        id: `linux-${name}`,
        devicePath: dev.path || `/dev/${name}`,
        model: [dev.vendor, dev.model].filter(Boolean).join(' ').trim() || name,
        serial: String(dev.serial || '').trim(),
        sizeBytes,
        sizeGiB: Number((sizeBytes / GIB_BYTES).toFixed(2)),
        busType: bus,
        detectedMediaType,
        detectedMediaSource: rota !== null ? `rotational=${rota}` : 'unavailable',
        logicalSectorSize: Number(dev['log-sec'] || 512),
        physicalSectorSize: Number(dev['phy-sec'] || dev['log-sec'] || 512),
        partitionStyle: String(dev.pttype || 'raw').toUpperCase(),
        isSystemDisk,
        isInternalSata: bus === 'SATA' && !isSystemDisk,
        isRemovable,
        mountpoints: mountpoints.filter(Boolean),
        usbState,
        platform: 'linux',
      },
      mode,
    });
    result.push(item);
  }

  return result;
}

// Minimal, zero-dependency XML plist parser for macOS `diskutil -plist` outputs.
function decodeXmlEntities(str) {
  return str
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&amp;/g, '&')
    .replace(/&apos;/g, "'")
    .replace(/&quot;/g, '"');
}

function parseMacosPlist(xml) {
  const clean = String(xml || '').replace(/<\?[\s\S]*?\?>/g, '').replace(/<!DOCTYPE[\s\S]*?>/g, '');
  const tokens = [];
  const tagRe = /<(\/?[a-zA-Z0-9_:-]+)(\s*\/)?>|([^<]+)/g;
  let m;
  while ((m = tagRe.exec(clean)) !== null) {
    if (m[1]) {
      tokens.push({ type: 'tag', name: m[1], selfClose: Boolean(m[2]) });
    } else if (m[3] && m[3].trim()) {
      tokens.push({ type: 'text', value: decodeXmlEntities(m[3].trim()) });
    }
  }

  let idx = 0;
  function readValue() {
    while (idx < tokens.length && tokens[idx].type === 'text') idx += 1;
    if (idx >= tokens.length) return null;
    const tok = tokens[idx++];
    if (tok.type !== 'tag') return null;
    const name = tok.name;
    if (name === 'true') return true;
    if (name === 'false') return false;
    if (tok.selfClose) return '';

    if (name === 'string' || name === 'date' || name === 'data') {
      let text = '';
      while (idx < tokens.length && !(tokens[idx].type === 'tag' && tokens[idx].name === `/${name}`)) {
        if (tokens[idx].type === 'text') text += tokens[idx].value;
        idx += 1;
      }
      idx += 1;
      return text;
    }
    if (name === 'integer' || name === 'real') {
      let text = '';
      while (idx < tokens.length && !(tokens[idx].type === 'tag' && tokens[idx].name === `/${name}`)) {
        if (tokens[idx].type === 'text') text += tokens[idx].value;
        idx += 1;
      }
      idx += 1;
      return Number(text);
    }
    if (name === 'array') {
      const arr = [];
      while (idx < tokens.length) {
        while (idx < tokens.length && tokens[idx].type === 'text') idx += 1;
        if (idx >= tokens.length) break;
        if (tokens[idx].type === 'tag' && tokens[idx].name === '/array') {
          idx += 1;
          break;
        }
        arr.push(readValue());
      }
      return arr;
    }
    if (name === 'dict') {
      const obj = {};
      while (idx < tokens.length) {
        while (idx < tokens.length && tokens[idx].type === 'text') idx += 1;
        if (idx >= tokens.length) break;
        if (tokens[idx].type === 'tag' && tokens[idx].name === '/dict') {
          idx += 1;
          break;
        }
        if (tokens[idx].type === 'tag' && tokens[idx].name === 'key') {
          idx += 1;
          let keyName = '';
          while (idx < tokens.length && !(tokens[idx].type === 'tag' && tokens[idx].name === '/key')) {
            if (tokens[idx].type === 'text') keyName += tokens[idx].value;
            idx += 1;
          }
          idx += 1;
          obj[keyName] = readValue();
        } else {
          readValue();
        }
      }
      return obj;
    }
    if (name === 'plist') {
      return readValue();
    }
    return null;
  }

  return readValue();
}

function parseMacosDisks({ listPlist, infoByDiskId, rootInfoPlist, apfsPhysicalStores = [] }, mode = 'usb') {
  const listObj = typeof listPlist === 'string' ? parseMacosPlist(listPlist) : listPlist;
  const rootInfo = typeof rootInfoPlist === 'string' ? parseMacosPlist(rootInfoPlist) : rootInfoPlist;
  const wholeDisks = Array.isArray(listObj?.WholeDisks) ? listObj.WholeDisks : [];
  const disksAndParts = Array.isArray(listObj?.AllDisksAndPartitions) ? listObj.AllDisksAndPartitions : [];

  const protectedIds = new Set();
  if (rootInfo?.ParentWholeDisk) protectedIds.add(String(rootInfo.ParentWholeDisk));
  for (const st of apfsPhysicalStores) {
    const whole = String(st).replace(/s\d+$/, '');
    if (whole) protectedIds.add(whole);
  }

  const partsMap = new Map();
  for (const entry of disksAndParts) {
    if (entry?.DeviceIdentifier) {
      partsMap.set(entry.DeviceIdentifier, entry);
    }
  }

  const result = [];
  for (const diskId of wholeDisks) {
    const rawInfo = infoByDiskId?.[diskId];
    const info = typeof rawInfo === 'string' ? parseMacosPlist(rawInfo) : rawInfo;
    if (!info) continue;

    // Skip virtual APFS synthesized containers and empty drives
    if (info.VirtualOrPhysical === 'Virtual' && info.Internal !== true && info.BusProtocol !== 'USB') {
      continue;
    }
    const sizeBytes = Number(info.TotalSize || info.Size || 0);
    if (sizeBytes <= 0) continue;

    const isInternal = info.Internal === true || info.DeviceLocation === 'Internal';
    const isSystemDisk = Boolean(isInternal || protectedIds.has(diskId));
    const bus = normalizeBus(info.BusProtocol);
    const entry = partsMap.get(diskId);
    const part1 = Array.isArray(entry?.Partitions) ? entry.Partitions[0] : null;
    const part1Content = String(part1?.Content || '');
    const part1Mount = String(part1?.MountPoint || '');
    const isMbr = String(entry?.Content || info.Content || '') === 'FDisk_partition_scheme';
    const isFat32 = part1Content === 'DOS_FAT_32' || part1Content === 'Windows_FAT_32';

    let usbState = null;
    if (bus === 'USB') {
      usbState = {
        readyFat32Mbr: Boolean(isMbr && isFat32 && part1Mount),
        partitionStyle: isMbr ? 'MBR' : String(entry?.Content || info.Content || 'RAW'),
        fileSystem: isFat32 ? 'FAT32' : part1Content || 'NONE',
        mountPoint: part1Mount,
        isRemovable: Boolean(info.RemovableMedia || info.Ejectable),
        oversizedFat32Note: false,
      };
    }

    const item = classifyDiskCompatibility({
      disk: {
        id: `mac-${diskId}`,
        devicePath: `/dev/${diskId}`,
        model: String(info.MediaName || info.IORegistryEntryName || diskId).trim(),
        serial: '',
        sizeBytes,
        sizeGiB: Number((sizeBytes / GIB_BYTES).toFixed(2)),
        busType: bus,
        detectedMediaType: info.SolidState === true ? 'ssd' : info.SolidState === false ? 'hdd' : 'unknown',
        detectedMediaSource: typeof info.SolidState === 'boolean' ? `SolidState=${info.SolidState}` : 'macOS',
        logicalSectorSize: Number(info.DeviceBlockSize || 512),
        physicalSectorSize: Number(info.DeviceBlockSize || 512),
        partitionStyle: isMbr ? 'MBR' : String(entry?.Content || info.Content || 'RAW'),
        isSystemDisk,
        isInternalSata: false,
        usbState,
        platform: 'darwin',
      },
      mode,
    });
    result.push(item);
  }
  return result;
}

function assertSafeTarget(freshDisks, targetId, mode) {
  const target = (freshDisks || []).find((d) => d.id === targetId || d.devicePath === targetId);
  if (!target) {
    const err = new Error('Target disk not found during pre-flight safety check');
    err.code = 'target_not_found';
    throw err;
  }
  if (target.isSystemDisk) {
    const err = new Error(`SAFETY GUARD: Refusing to touch system disk ${target.devicePath}`);
    err.code = 'system_disk_blocked';
    throw err;
  }
  if (target.incompatible4Kn) {
    const err = new Error(`SAFETY GUARD: ${target.devicePath} is native 4Kn and unsupported by WDMCH U-Boot`);
    err.code = 'incompatible_4kn';
    throw err;
  }
  if (target.tooSmall) {
    const err = new Error(`SAFETY GUARD: ${target.devicePath} is smaller than required capacity`);
    err.code = 'too_small';
    throw err;
  }
  if (!target.selectable) {
    const err = new Error(`SAFETY GUARD: ${target.devicePath} is not eligible for ${mode} mode (${target.excludedReason})`);
    err.code = target.excludedReason || 'not_selectable';
    throw err;
  }
  return target;
}

async function detectWindowsDisks(mode = 'direct') {
  const psScript = `
$ErrorActionPreference = 'Stop'
$sysDrive = $env:SystemDrive.Substring(0,1).ToUpperInvariant()
$pageFiles = @()
try {
  $pf = Get-CimInstance -ClassName Win32_PageFileUsage -ErrorAction SilentlyContinue
  foreach ($p in $pf) {
    if ($p.Name -and $p.Name.Length -ge 2) { $pageFiles += $p.Name.Substring(0,1).ToUpperInvariant() }
  }
} catch {}
$disks = @(Get-Disk | Select-Object Number, FriendlyName, SerialNumber, Size, BusType, LogicalSectorSize, PhysicalSectorSize, PartitionStyle, OperationalStatus, IsBoot, IsSystem, IsOffline)
$pds = @()
try { $pds = @(Get-PhysicalDisk | Select-Object DeviceId, MediaType) } catch {}
$parts = @(Get-Partition | Select-Object DiskNumber, PartitionNumber, DriveLetter, GptType, MbrType, Size)
$vols = @(Get-Volume | Select-Object DriveLetter, FileSystem, DriveType, SizeRemaining, Size)
@{
  systemDriveLetter = $sysDrive
  pagefileLetters = $pageFiles
  disks = $disks
  physicalDisks = $pds
  partitions = $parts
  volumes = $vols
} | ConvertTo-Json -Depth 5
`;
  const { stdout } = await execFileAsync(
    'powershell.exe',
    ['-NoProfile', '-NonInteractive', '-Command', psScript],
    { windowsHide: true, timeout: 15000, maxBuffer: 4 * 1024 * 1024 }
  );
  return parseWindowsProbeOutput(stdout, mode);
}

async function detectLinuxDisks(mode = 'direct') {
  const colsModern = 'NAME,PATH,SIZE,TYPE,TRAN,RM,ROTA,MODEL,SERIAL,VENDOR,LOG-SEC,PHY-SEC,MOUNTPOINTS,FSTYPE,PTTYPE,HOTPLUG';
  const colsLegacy = 'NAME,PATH,SIZE,TYPE,TRAN,RM,ROTA,MODEL,SERIAL,VENDOR,LOG-SEC,PHY-SEC,MOUNTPOINT,FSTYPE,PTTYPE,HOTPLUG';
  const lsblkPromise = execFileAsync('lsblk', ['-J', '-b', '-o', colsModern], {
    timeout: 10000,
    maxBuffer: 4 * 1024 * 1024,
  }).catch(() =>
    execFileAsync('lsblk', ['-J', '-b', '-o', colsLegacy], {
      timeout: 10000,
      maxBuffer: 4 * 1024 * 1024,
    })
  );
  const [{ stdout: lsblkOut }, fmRes] = await Promise.all([
    lsblkPromise,
    execFileAsync('findmnt', ['-J', '-o', 'TARGET,SOURCE'], { timeout: 5000 }).catch(() => ({ stdout: null })),
  ]);
  return parseLinuxProbeOutput(lsblkOut, mode, fmRes.stdout);
}

async function detectMacosDisks(mode = 'usb') {
  const [{ stdout: listXml }, { stdout: rootXml }, apfsText] = await Promise.all([
    execFileAsync('diskutil', ['list', '-plist'], { timeout: 10000 }),
    execFileAsync('diskutil', ['info', '-plist', '/'], { timeout: 10000 }),
    execFileAsync('diskutil', ['apfs', 'list'], { timeout: 10000 }).then((r) => r.stdout).catch(() => ''),
  ]);
  const listObj = parseMacosPlist(listXml);
  const wholeDisks = Array.isArray(listObj?.WholeDisks) ? listObj.WholeDisks : [];
  const infoByDiskId = {};
  await Promise.all(
    wholeDisks.map(async (id) => {
      try {
        const { stdout } = await execFileAsync('diskutil', ['info', '-plist', id], { timeout: 8000 });
        infoByDiskId[id] = stdout;
      } catch {
        // Ignore transient ejects
      }
    })
  );
  const apfsStores = [];
  for (const line of String(apfsText).split('\n')) {
    const m = line.match(/APFS Physical Store Disk:\s*(disk\d+s\d+)/);
    if (m) apfsStores.push(m[1]);
  }
  return parseMacosDisks({ listPlist: listObj, infoByDiskId, rootInfoPlist: rootXml, apfsPhysicalStores: apfsStores }, mode);
}

async function detectDisks(mode = 'direct') {
  if (process.platform === 'win32') return detectWindowsDisks(mode);
  if (process.platform === 'linux') return detectLinuxDisks(mode);
  if (process.platform === 'darwin') return detectMacosDisks(mode);
  throw new Error(`Unsupported OS platform: ${process.platform}`);
}

async function checkEnvironment() {
  const platform = process.platform;
  const arch = process.arch;
  if (platform === 'win32') {
    let isAdmin = false;
    try {
      const { stdout } = await execFileAsync(
        'powershell.exe',
        [
          '-NoProfile',
          '-NonInteractive',
          '-Command',
          '([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)',
        ],
        { windowsHide: true, timeout: 6000 }
      );
      isAdmin = stdout.trim().toLowerCase() === 'true';
    } catch {
      isAdmin = false;
    }

    let wslInstalled = false;
    let wslDistros = [];
    try {
      const { stdout } = await execFileAsync('wsl.exe', ['-l', '-q'], {
        windowsHide: true,
        timeout: 6000,
        encoding: 'utf16le',
      });
      wslDistros = stdout
        .split(/\r?\n/)
        .map((s) => s.replace(/\0/g, '').trim())
        .filter(Boolean);
      wslInstalled = wslDistros.length > 0;
    } catch {
      wslInstalled = false;
    }

    return {
      platform,
      arch,
      isAdmin,
      usbSupported: true,
      directSupported: wslInstalled,
      wslInstalled,
      wslDistros,
      directReason: wslInstalled ? 'ready' : 'wsl_missing',
    };
  }

  if (platform === 'linux') {
    const isRoot = typeof process.getuid === 'function' && process.getuid() === 0;
    let hasPkexec = false;
    try {
      await execFileAsync('which', ['pkexec'], { timeout: 3000 });
      hasPkexec = true;
    } catch {
      hasPkexec = false;
    }
    return {
      platform,
      arch,
      isAdmin: isRoot,
      usbSupported: true,
      directSupported: true,
      hasPkexec,
      directReason: 'ready',
    };
  }

  if (platform === 'darwin') {
    const isRoot = typeof process.getuid === 'function' && process.getuid() === 0;
    return {
      platform,
      arch,
      isAdmin: isRoot,
      usbSupported: true,
      directSupported: false,
      directReason: 'macos_no_ext4_raw',
    };
  }

  return {
    platform,
    arch,
    isAdmin: false,
    usbSupported: false,
    directSupported: false,
    directReason: 'unsupported_os',
  };
}

module.exports = {
  GIB_BYTES,
  MIN_DIRECT_BYTES,
  MIN_USB_BYTES,
  FAT32_WIN_LIMIT_BYTES,
  classifyDiskCompatibility,
  parseWindowsProbeOutput,
  parseLinuxProbeOutput,
  parseMacosPlist,
  parseMacosDisks,
  assertSafeTarget,
  detectDisks,
  checkEnvironment,
};
